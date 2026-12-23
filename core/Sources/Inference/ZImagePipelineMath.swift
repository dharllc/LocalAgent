import Foundation

// The arithmetic of the Z-Image pipeline that is not the network's: the noise schedule, the
// prompt as the text encoder reads it, and where each token of the transformer's sequence is.
//
// Derived from diffusers (Apache-2.0: `ZImagePipeline.__call__`, `get_default_z_image_sigmas`,
// `FlowMatchEulerDiscreteScheduler.set_timesteps` and `ZImageTransformer2DModel
// .patchify_and_embed`), cross-read with mflux (github.com/filipstrand/mflux, MIT:
// `ZImageTransformer._patchify` and `PromptEncoder`). The chat format is that of the
// checkpoint's own template (Qwen3, Apache-2.0).

/// The sigmas and timesteps of one generation.
///
/// A sigma is the share of noise in the latents: 1 at the start, 0 at the end. They start
/// evenly spaced from 1 down to `1 / steps` and are then moved towards 1 by the scheduler's
/// shift, the same for every size of image.
///
/// The arithmetic is in 32-bit floats, in diffusers' order: `torch.linspace`, which counts
/// the first half of the points up from the start and the second half down from the end,
/// then the shift. `ZImageScheduleTests` holds diffusers' own numbers.
struct ZImageSchedule: Equatable, Sendable {
    /// One for each step, then 0.
    var sigmas: [Float]
    /// The step's sigma, scaled: what diffusers calls the timestep.
    var timesteps: [Float]

    var steps: Int { timesteps.count }

    init(steps: Int, shift: Double, trainTimesteps: Int = 1000) {
        let start: Float = 1
        let end = Float(1 / Double(steps))
        let step = steps > 1 ? (end - start) / Float(steps - 1) : 0
        let shift = Float(shift)
        var shifted: [Float] = []
        for index in 0..<steps {
            let sigma = index < steps / 2 ? start + step * Float(index) : end - step * Float(steps - index - 1)
            shifted.append(shift * sigma / (1 + (shift - 1) * sigma))
        }
        sigmas = shifted + [0]
        timesteps = shifted.map { $0 * Float(trainTimesteps) }
    }

    /// What the transformer is told the time is at a step, between 0 (all noise) and 1:
    /// `(1000 - timestep) / 1000`, as diffusers' pipeline computes it.
    func time(_ step: Int) -> Float {
        (1000 - timesteps[step]) / 1000
    }

    /// What one Euler step multiplies the velocity by: the fall in sigma, which is negative.
    func stepSize(_ step: Int) -> Float {
        sigmas[step + 1] - sigmas[step]
    }
}

/// The text encoder is a chat model, and reads the prompt as one: a single user message,
/// then the start of a reply. It never writes the reply; what is used is what its layers
/// make of the conversation so far.
enum ZImagePrompt {
    /// The prompt as the conversation the text encoder reads.
    ///
    /// This is what the checkpoint's chat template (in `tokenizer/tokenizer_config.json`)
    /// writes for one user message with a generation prompt and `enable_thinking` true, which
    /// is how diffusers' pipeline calls it: unlike FLUX.2 klein's, with no empty thinking
    /// block. The template is not run: `ZImagePromptTests` holds the released template's own
    /// output for several prompts, and this is checked against it.
    static func formatted(_ prompt: String) -> String {
        "<|im_start|>user\n\(prompt)<|im_end|>\n<|im_start|>assistant\n"
    }

    /// A prompt's tokens, cut to the most that are read. Nothing is padded: only the real
    /// tokens' features are used, and the encoder is causal, so tokens after them would
    /// change nothing.
    static func truncated(_ ids: [Int], to length: Int) -> [Int32] {
        ids.prefix(length).map(Int32.init)
    }
}

/// Where each token of the transformer's sequence is: the image's, then the caption's, each
/// padded to a multiple of 32 tokens.
///
/// Each token has three coordinates. A caption token's first is its place in the caption,
/// counting from 1, and its others 0. An image token's first is one more than the padded
/// caption's length, and its others its row and column. A padding token of the image is at
/// 0, 0, 0; padding of the caption carries on counting. That is diffusers' and mflux's layout.
struct ZImageSequence: Equatable, Sendable {
    let captionTokens: Int
    let rows: Int
    let columns: Int
    let multiple: Int

    init(captionTokens: Int, rows: Int, columns: Int, multiple: Int = 32) {
        self.captionTokens = captionTokens
        self.rows = rows
        self.columns = columns
        self.multiple = multiple
    }

    var imageTokens: Int { rows * columns }

    /// Tokens added to make a count a multiple of `multiple`.
    func padding(of count: Int) -> Int {
        (multiple - count % multiple) % multiple
    }

    var paddedCaptionTokens: Int { captionTokens + padding(of: captionTokens) }
    var paddedImageTokens: Int { imageTokens + padding(of: imageTokens) }

    /// Three numbers a token, for every image token, padding included, row by row.
    var imagePositions: [Int32] {
        let first = Int32(paddedCaptionTokens + 1)
        var positions: [Int32] = []
        positions.reserveCapacity(paddedImageTokens * 3)
        for row in 0..<rows {
            for column in 0..<columns {
                positions += [first, Int32(row), Int32(column)]
            }
        }
        return positions + Array(repeating: 0, count: padding(of: imageTokens) * 3)
    }

    /// Three numbers a token, for every caption token, padding included.
    var captionPositions: [Int32] {
        (0..<paddedCaptionTokens).flatMap { [Int32($0 + 1), 0, 0] }
    }
}
