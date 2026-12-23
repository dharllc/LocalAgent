import AppCore
import Foundation
import Inference

/// What the app says about a model that is a tight fit for this Mac's memory, or too large
/// for it. See docs/spec/inference.md, "Memory check before loading".
///
/// The same warning is shown in two places: as one line under the model in the picker, and
/// as a question before the model is first loaded. Both give the two numbers that matter,
/// in the binary units macOS uses for installed memory (16 GiB reads as 16 GB).
struct MemoryWarning: Hashable {
    static let cancelTitle = "Cancel"

    var model: ModelRef
    /// `.tight` or `.tooLarge`. There is no warning for a model that fits.
    var fit: MemoryFit
    /// One line for the picker and the composer.
    var summary: String
    /// The question asked before loading.
    var title: String
    var message: String
    /// "Load" for a tight fit; "Load Anyway" for a model the service would refuse.
    var confirmTitle: String
    /// The SF Symbol shown beside the warning.
    var symbolName: String

    /// - Returns: `nil` when the model fits.
    init?(_ assessment: MemoryAssessment, model: ModelDescriptor, formatter: StatsFormatter) {
        let need = formatter.memory(assessment.modelBytes)
        let have = formatter.memory(assessment.physicalMemoryBytes)
        let numbers = "needs about \(need) of memory and this Mac has \(have)"
        switch assessment.fit {
        case .fits:
            return nil
        case .tight:
            summary = "Tight fit: \(numbers)."
            title = "This model is a tight fit for this Mac"
            message =
                "\(model.displayName) \(numbers). It should load, but the Mac may slow down while it is in use."
            confirmTitle = "Load"
            symbolName = "exclamationmark.triangle.fill"
        case .tooLarge:
            summary = "Too large: \(numbers)."
            title = "This model is too large for this Mac"
            message =
                "\(model.displayName) \(numbers). Loading it is likely to fail, or to leave the Mac unresponsive."
            confirmTitle = "Load Anyway"
            symbolName = "exclamationmark.octagon.fill"
        }
        self.model = model.ref
        fit = assessment.fit
    }
}

/// A memory warning waiting for the user's answer, and what each answer does.
struct PendingLoad {
    var warning: MemoryWarning
    /// Carries on with what the warning interrupted. Runs after the user agrees.
    var proceed: @MainActor () -> Void
    /// Undoes what little was done. Runs if the user cancels or picks another model.
    var abandon: @MainActor () -> Void
    /// Whether the question is asked for the message queue (Resume), and not for a message
    /// of its own. Such a question goes away with the queue's last message.
    var isForQueue: Bool
}

/// The models the user has agreed to load despite a memory warning.
///
/// Held in memory only and shared by every window, so the question is asked once per model
/// per run of the app. It is deliberately not saved: the answer depends on what else the
/// Mac is doing, and a warning that was dismissed once should come back after a relaunch.
@MainActor
public final class MemoryConsent {
    private var models: Set<ModelRef> = []

    public nonisolated init() {}

    func contains(_ model: ModelRef) -> Bool {
        models.contains(model)
    }

    func grant(_ model: ModelRef) {
        models.insert(model)
    }
}
