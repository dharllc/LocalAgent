import AppCore
import Foundation

/// Why a screenshot was not organized, or a run could not start. Each has a plain sentence
/// for the run's record and the terminal. None carries anything read from a screenshot.
public enum OrganizeFailure: Error, Hashable, Sendable {
    /// The file was moved or deleted before it could be organized.
    case vanished
    /// The file kept changing for as long as it was watched.
    case stillChanging
    /// The run was stopped.
    case cancelled
    /// The file could not be read. `permission` when the system did not allow it.
    case unreadable(permission: Bool)
    case tooLarge(bytes: Int, limit: Int)
    /// The bytes are not an image the system can open, or are damaged.
    case notAnImage
    /// An image in a format that is not taken. `format` names it when the system can.
    case unsupportedImage(format: String?)
    case imageTooLarge(pixels: Int, limit: Int)
    /// No model can be used. The sentence says why, and what to do.
    case modelUnavailable(String)
    /// The model was asked and failed.
    case inference(InferenceError)
    /// The model answered with something that cannot be used.
    case malformedAnswer(ClassificationProblem)
    case cannotCreateFolder(permission: Bool)
    /// The system refused the move. `code` is its error number.
    case moveFailed(code: Int32)
    /// The copy to another volume failed. `permission` when the system did not allow it.
    case copyFailed(permission: Bool)
    /// The copy on the other volume was not the same as the original.
    case copyMismatch
    /// Every name that was tried in the category folder is taken.
    case noFreeName
    /// The organizer's own record of what it has handled could not be written.
    case stateUnavailable
    /// The watched folder could not be listed.
    case folderUnreadable(path: String, permission: Bool)
    /// The settings cannot be used as they are. The sentence says what is wrong.
    case invalidSettings(String)
    /// The launch agent could not be installed or removed. The sentence says what
    /// `launchctl` answered.
    case launchAgent(String)
    case removalFailed

    /// How to let the tool into a folder macOS protects.
    public static let privacyAdvice =
        "Allow LocalAgent under System Settings > Privacy & Security > Files and Folders, then try again."

    public var message: String {
        switch self {
        case .vanished:
            return "It was moved or deleted before it could be organized."
        case .stillChanging:
            return "It was still being written. It stays where it is and is tried again."
        case .cancelled:
            return "The run was stopped before it was organized."
        case .unreadable(let permission):
            return permission
                ? "macOS did not allow reading it. \(Self.privacyAdvice)" : "It could not be read."
        case .tooLarge(let bytes, let limit):
            return "It is too large to classify (\(Self.size(bytes)); the limit is \(Self.size(limit)))."
        case .notAnImage:
            return "It could not be opened as an image. It may be damaged."
        case .unsupportedImage(let format):
            let kind = format.map { " (\($0))" } ?? ""
            return "It is an image in a format that cannot be classified\(kind)."
        case .imageTooLarge(let pixels, let limit):
            return "It has too many pixels to classify "
                + "(\((pixels + 999_999) / 1_000_000) megapixels; the limit is \(limit / 1_000_000))."
        case .modelUnavailable(let reason):
            return reason
        case .inference(let error):
            return "The model could not classify it: \(error.userMessage)"
        case .malformedAnswer(let problem):
            return "The model's answer could not be used (\(problem.message))."
        case .cannotCreateFolder(let permission):
            return permission
                ? "macOS did not allow making the category folder. \(Self.privacyAdvice)"
                : "The category folder could not be made."
        case .moveFailed(let code):
            return "It could not be moved (\(String(cString: strerror(code))))."
        case .copyFailed(let permission):
            return permission
                ? "macOS did not allow copying it to the destination. \(Self.privacyAdvice)"
                : "It could not be copied to the destination's volume. The original is untouched."
        case .copyMismatch:
            return "The copy on the destination's volume did not match the original, so it was removed. "
                + "The original is untouched."
        case .noFreeName:
            return "Every name tried in the category folder is taken."
        case .stateUnavailable:
            return "The organizer's record of handled files could not be written, so nothing was moved."
        case .folderUnreadable(let path, let permission):
            return permission
                ? "macOS did not allow reading \(path). \(Self.privacyAdvice)"
                : "\(path) could not be read. Check that the folder exists."
        case .invalidSettings(let reason):
            return reason
        case .removalFailed:
            return "The screenshot organizer’s files could not be deleted."
        case .launchAgent(let reason):
            return reason
        }
    }

    /// Whether trying again later, with nothing changed about the file, could succeed. A
    /// file that is not an image never becomes one; a model that is not installed may be.
    public var isRetryable: Bool {
        switch self {
        case .tooLarge, .notAnImage, .unsupportedImage, .imageTooLarge, .noFreeName, .invalidSettings:
            false
        default:
            true
        }
    }

    /// Whether the failure is remembered against the file. One that says nothing about the
    /// file (it went away, the run was stopped) is not.
    public var isRecorded: Bool {
        self != .vanished && self != .cancelled
    }

    private static func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }
}
