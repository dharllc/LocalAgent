import Foundation

// The noise schedule of FLUX.2 [klein]: how much noise is left before each denoising step.
//
// Derived from mflux (github.com/filipstrand/mflux, MIT:
// `FlowMatchEulerDiscreteScheduler.get_timesteps_and_sigmas` and `_compute_empirical_mu` in
// `src/mflux/models/common/schedulers/flow_match_euler_discrete_scheduler.py`), which follow
// diffusers (Apache-2.0: `compute_empirical_mu` in `pipeline_flux2_klein.py` and
// `FlowMatchEulerDiscreteScheduler` with dynamic, exponential shifting).

/// The sigmas and timesteps of one generation.
///
/// A sigma is the share of noise in the latents: 1 at the start, 0 at the end. They start
/// evenly spaced from 1 down to `1 / steps` and are then shifted towards 1, by more for a
/// larger image, so that a large image spends more of its steps on its overall layout.
///
/// The arithmetic is in 32-bit floats, in the reference's order. The reference does it on
/// the GPU, whose `exp` is not always rounded as the processor's is, so a sigma can differ
/// from the reference's in its last bit (`Flux2SchedulerTests`).
struct Flux2Schedule: Equatable, Sendable {
    /// One for each step, then 0.
    var sigmas: [Float]
    /// What the transformer is told the time is at each step: the step's sigma, scaled.
    var timesteps: [Float]

    var steps: Int { timesteps.count }

    /// - Parameters:
    ///   - imageTokens: The tokens the image is denoised as: one for every 16 by 16 pixels.
    ///   - trainTimesteps: The scheduler config's `num_train_timesteps`.
    init(steps: Int, imageTokens: Int, trainTimesteps: Int = 1000) {
        let shift = Float(Foundation.exp(Double(Float(Self.empiricalMu(imageTokens: imageTokens, steps: steps)))))
        let last = Float(1 / Double(steps))
        var shifted: [Float] = []
        for index in 0..<steps {
            // MLX's `linspace`: a weighted mean of the two ends, not a running sum.
            let position = steps == 1 ? 0 : Float(index) / Float(steps - 1)
            let sigma = (1 - position) * 1 + position * last
            shifted.append(shift / (shift + (1 / sigma - 1)))
        }
        sigmas = shifted + [0]
        timesteps = shifted.map { $0 * Float(trainTimesteps) }
    }

    /// How far the schedule is shifted, as the exponent of the shift.
    ///
    /// A line through the image's size, fitted by Black Forest Labs for 10 steps and for
    /// 200 and interpolated between them; past 4,300 tokens the line for 200 steps alone.
    static func empiricalMu(imageTokens: Int, steps: Int) -> Double {
        let (a1, b1) = (8.73809524e-05, 1.89833333)
        let (a2, b2) = (0.00016927, 0.45666666)
        let tokens = Double(imageTokens)
        if imageTokens > 4300 {
            return a2 * tokens + b2
        }
        let at200 = a2 * tokens + b2
        let at10 = a1 * tokens + b1
        let slope = (at200 - at10) / 190.0
        let intercept = at200 - 200.0 * slope
        return slope * Double(steps) + intercept
    }

    /// What one Euler step multiplies the predicted velocity by: the fall in sigma, which
    /// is negative.
    func stepSize(_ step: Int) -> Float {
        sigmas[step + 1] - sigmas[step]
    }
}
