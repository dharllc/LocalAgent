import Synchronization

/// How far the model has read its prompt, from the engine library's reports.
///
/// The library reads a long prompt in chunks and reports each one when it hands the chunk
/// to the GPU, before the GPU has read it (`PrefillParameters.progress`). MLX lets only a
/// little work wait behind what is running, so when a chunk is reported, the chunk before
/// it has been read, or nearly. Measured with Inkling 2 Mini reading chunks 0.95 s apart,
/// the report of the last chunk came 0.5 to 1.4 s before the report of the whole prompt
/// (docs/spec/inference.md, "Reading the prompt").
///
/// So each report stands for the chunk before it, and the first stands for nothing. The
/// library's report of the whole prompt comes once every chunk has been read, and stands
/// for itself. What is read never goes back.
///
/// One gauge for one response. The library calls it on its own thread.
final class PromptReadingGauge: Sendable {
    private struct State {
        /// The positions the library had handed to the GPU, as of its latest report.
        var handedOver = 0
        /// The positions last said to be read.
        var read = 0
    }

    private let state = Mutex(State())

    /// How many of the prompt's `total` positions have been read, given the library's
    /// report that it has handed `processed` of them to the GPU. `nil` when that says
    /// nothing new: nothing is known to be read yet, or no more than before.
    func read(processed: Int, total: Int) -> Int? {
        state.withLock { state in
            let read = processed >= total ? total : min(state.handedOver, total)
            state.handedOver = processed
            guard read > state.read else { return nil }
            state.read = read
            return read
        }
    }
}
