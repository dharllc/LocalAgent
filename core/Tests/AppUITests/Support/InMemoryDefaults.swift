import Foundation
import Synchronization

/// A `UserDefaults` that keeps its values in this process's memory, for tests.
///
/// A real suite (`UserDefaults(suiteName:)`) is a file in `~/Library/Preferences` that the
/// system's preferences service writes for the test, and that file stays when the suite is
/// emptied. A test run that makes thousands of them fills that folder, and makes the
/// service open more of them at once than it is allowed to, after which no app on the Mac
/// can save a preference. So tests pass this where the app takes a `UserDefaults`.
///
/// Suites are shared by name within the process, as real ones are: two of these with the
/// same name see the same values, which is how a test relaunches "the app" over what an
/// earlier launch saved. `removePersistentDomain(forName:)` empties a suite and
/// ``discard(suite:)`` forgets it.
///
/// What it does itself is what the app's code reaches: `object(forKey:)`,
/// `set(_:forKey:)` and `removeObject(forKey:)`, which every typed accessor
/// (`bool(forKey:)`, `string(forKey:)`, `stringArray(forKey:)`, `dictionary(forKey:)`,
/// `set(_: Bool, forKey:)` and the rest) goes through; the persistent domain, which tests
/// read to see what was saved; `dictionaryRepresentation()` and `synchronize()`. Values
/// are kept as binary property lists, so one that the real thing would refuse stops the
/// test here too, and what comes back has the types the real thing gives back.
/// `InMemoryDefaultsTests` holds it to the real `UserDefaults`.
///
/// Not done: registered defaults, key-value observing and `didChangeNotification`. The
/// app's code uses none of them on the defaults it is given.
final class InMemoryDefaults: UserDefaults {
    /// The name the superclass is given. Nothing is read or written through it, so there
    /// is never a file of this name.
    static let unusedSuiteName = "LocalAgentTests.InMemoryDefaults"

    /// Suite name, then key, then the value as a binary property list.
    private static let suites = Mutex<[String: [String: Data]]>([:])

    let suiteName: String

    init(suite suiteName: String) {
        self.suiteName = suiteName
        // Making a `UserDefaults` asks the preferences service for nothing; reading or
        // writing through it would, and everything that does is overridden below.
        super.init(suiteName: Self.unusedSuiteName)!
    }

    /// Forgets a suite and everything saved in it, when the test that made it is over.
    static func discard(suite name: String) {
        suites.withLock { $0[name] = nil }
    }

    // MARK: Values

    override func object(forKey defaultName: String) -> Any? {
        Self.suites.withLock { $0[suiteName]?[defaultName] }.map(Self.decode)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        let data = value.map(Self.encode)
        Self.suites.withLock { $0[suiteName, default: [:]][defaultName] = data }
    }

    override func removeObject(forKey defaultName: String) {
        Self.suites.withLock { $0[suiteName]?[defaultName] = nil }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        persistentDomain(forName: suiteName) ?? [:]
    }

    override func synchronize() -> Bool {
        true
    }

    // MARK: Domains

    /// Nothing for a suite that was never written, and an empty dictionary for one that was
    /// emptied, as the real thing answers.
    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        Self.suites.withLock { $0[domainName] }?.mapValues(Self.decode)
    }

    override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
        let encoded = domain.mapValues(Self.encode)
        Self.suites.withLock { $0[domainName] = encoded }
    }

    override func removePersistentDomain(forName domainName: String) {
        Self.suites.withLock { $0[domainName] = [:] }
    }

    // MARK: Property lists

    private static func encode(_ value: Any) -> Data {
        guard
            PropertyListSerialization.propertyList(value, isValidFor: .binary),
            let data = try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
        else {
            preconditionFailure("Not a property list value. UserDefaults refuses it too: \(type(of: value))")
        }
        return data
    }

    private static func decode(_ data: Data) -> Any {
        // Only `encode` writes these.
        try! PropertyListSerialization.propertyList(from: data, format: nil)
    }
}

/// A real preferences suite, for the few tests that are about the preferences service
/// itself. Everything else uses ``InMemoryDefaults``.
///
/// It is named by a path, which makes the service keep it at that path: in a folder of its
/// own under the temporary directory, and not in `~/Library/Preferences`. That is what lets
/// ``remove()`` leave nothing. Emptying a suite leaves its file, and the service writes
/// the file a moment after it is asked to, so a test that deleted the file from
/// `~/Library/Preferences` itself had it written again behind it. Here the folder goes,
/// and a late write has nowhere to land.
struct RealDefaultsSuite {
    let folder = FileManager.default.temporaryDirectory
        .appending(path: "AppUITests-RealDefaults-\(UUID().uuidString)", directoryHint: .isDirectory)

    /// The suite's name: the path of its file, without the extension.
    var name: String { folder.appending(path: "suite", directoryHint: .notDirectory).path(percentEncoded: false) }

    /// Where the preferences service keeps the suite.
    var file: URL { folder.appending(path: "suite.plist", directoryHint: .notDirectory) }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func open() -> UserDefaults {
        UserDefaults(suiteName: name)!
    }

    /// Removes the suite's folder, and its file with it.
    func remove() {
        try? FileManager.default.removeItem(at: folder)
    }
}
