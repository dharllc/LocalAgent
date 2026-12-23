import Darwin
import Foundation

/// What the organizer remembers between runs, so that no file is handled twice. See
/// docs/spec/screenshot-organizer.md, "What is remembered".
///
/// A file is known by its identity (`FileStatus.identity`: the volume and the file's number
/// on it), which a rename keeps, with its size and modification time beside it. The same
/// identity with another size or time is a file that changed, and counts as new. Nothing
/// here is read from a screenshot: no name, no category, no path of a handled file.
public struct OrganizerState: Codable, Hashable, Sendable {
    public struct FileRecord: Codable, Hashable, Sendable {
        public enum Status: String, Codable, Sendable {
            /// Moved into a category.
            case organized
            /// Moved into "Needs Review".
            case review
            /// Left where it was, because the model was not sure and the setting says so.
            case left
            case failed
        }

        public var size: Int64
        public var modified: Int64
        public var status: Status
        /// How many times it has failed. 0 unless `status` is `failed`.
        public var attempts: Int
        /// Whether a failure might not happen again (`OrganizeFailure.isRetryable`).
        public var retryable: Bool
        /// When it was last handled.
        public var at: Date

        public init(size: Int64, modified: Int64, status: Status, attempts: Int = 0, retryable: Bool = false, at: Date)
        {
            self.size = size
            self.modified = modified
            self.status = status
            self.attempts = attempts
            self.retryable = retryable
            self.at = at
        }
    }

    /// A move to another volume that is under way: the copy's hidden name, and the final
    /// name once one is being tried. Kept only while the move lasts.
    public struct PendingMove: Codable, Hashable, Sendable {
        public var partial: String
        public var destination: String?

        public init(partial: String, destination: String? = nil) {
            self.partial = partial
            self.destination = destination
        }
    }

    public var version = 1
    /// For each watched folder, the moment from which a screenshot counts as new.
    public var since: [String: Date] = [:]
    /// The files that have been handled, by identity.
    public var files: [String: FileRecord] = [:]
    public var pending: [String: PendingMove] = [:]

    public init() {}

    /// The most handled files remembered. The oldest go first.
    public static let maxFiles = 5000

    mutating func prune() {
        if files.count > Self.maxFiles {
            let newest = files.sorted { $0.value.at > $1.value.at }.prefix(Self.maxFiles)
            files = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }
}

/// The state as a JSON file, shared by every process that organizes: the watcher, a
/// scheduled run, a run from the terminal, the app.
///
/// A change is read, made and written while an exclusive lock is held on a file beside it,
/// and the state file is replaced in one step, so two processes never lose each other's
/// changes and a reader never sees half a file. A state file that cannot be read as JSON is
/// taken for no state at all: the worst that follows is one screenshot handled again.
public struct StateStore: Sendable {
    public var file: String
    var fileSystem: FileSystem

    public init(file: String, fileSystem: FileSystem = .system) {
        self.file = file
        self.fileSystem = fileSystem
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public func read() -> OrganizerState {
        guard let data = try? fileSystem.read(file, Int.max - 1) else { return OrganizerState() }
        return (try? Self.decoder.decode(OrganizerState.self, from: data)) ?? OrganizerState()
    }

    /// Changes the state under the lock, and returns what the change returns.
    @discardableResult
    public func update<Result>(_ change: (inout OrganizerState) -> Result) throws(OrganizeFailure) -> Result {
        let folder = (file as NSString).deletingLastPathComponent
        guard (try? fileSystem.createFolder(folder)) != nil else { throw .stateUnavailable }
        let lock = open(file + ".lock", O_CREAT | O_RDWR, 0o600)
        guard lock >= 0 else { throw .stateUnavailable }
        defer { close(lock) }
        flock(lock, LOCK_EX)
        var state = read()
        let result = change(&state)
        state.prune()
        // Encoding a value of these plain types cannot fail.
        let data = try! Self.encoder.encode(state)
        guard (try? fileSystem.write(data, file)) != nil else { throw .stateUnavailable }
        return result
    }
}
