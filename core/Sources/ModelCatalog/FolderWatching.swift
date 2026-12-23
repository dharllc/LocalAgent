import CoreServices
import Foundation
import Synchronization

/// Reports changes under a set of folders. The catalog rescans in response.
///
/// Behind a protocol so the catalog's logic can be tested with a fake.
public protocol FolderWatching: Sendable {
    /// Starts watching `folders` and everything below them, replacing any set watched before.
    ///
    /// `onChange` is called, on an arbitrary thread, after something under one of the folders
    /// was created, changed, renamed or removed. It carries no detail, one call may stand for
    /// many changes, and a call with no real change behind it is allowed. It must not call
    /// back into the watcher synchronously.
    func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void)

    /// Stops watching. `onChange` is not called again after this returns. Safe to call twice.
    func stop()
}

/// Watches folders with FSEvents.
///
/// FSEvents reports changes at any depth below a watched folder, which is what the Hugging
/// Face cache needs: a finished download shows up as a new `snapshots/<revision>` directory
/// and a `refs/main` file several levels down. (A `DispatchSource` watches one directory
/// only, not its descendants.)
///
/// FSEvents says nothing about a folder that did not exist when the stream was created, which
/// is the state of the Hugging Face cache before the first download. So for each folder that
/// is missing, the watcher watches the nearest directory above it that does exist, and checks
/// on every change there whether the folder has appeared. When it has, the watcher reports a
/// change and starts watching the folder itself. A folder that is deleted goes back to being
/// watched for from above.
public final class FSEventsFolderWatcher: FolderWatching {
    private let streams: FolderEventStreams

    /// - Parameter latency: How long FSEvents gathers changes before reporting them as one.
    ///   Keep it short: the catalog does the real debouncing.
    public init(latency: Duration = .milliseconds(200)) {
        streams = FolderEventStreams(
            latency: Double(latency.components.seconds) + Double(latency.components.attoseconds) / 1e18
        )
    }

    deinit {
        // Not `stop()`: the last reference may go away on any thread, and waiting for the
        // queue from there could deadlock. The streams object stays alive until it has closed.
        streams.queue.async { [streams] in streams.replace(folders: [], onChange: nil) }
    }

    public func watch(_ folders: [URL], onChange: @escaping @Sendable () -> Void) {
        streams.queue.sync { streams.replace(folders: folders, onChange: onChange) }
    }

    public func stop() {
        streams.queue.sync { streams.replace(folders: [], onChange: nil) }
    }

    /// True while at least one stream is running. For tests.
    var isWatching: Bool {
        streams.isRunning
    }
}

/// The FSEvents streams behind a watcher, and what they are watching.
private final class FolderEventStreams: Sendable {
    private struct Watch {
        var folders: [URL] = []
        var onChange: (@Sendable () -> Void)?
        /// Which of `folders` existed when `streams` were created.
        var present: [URL] = []
        var streams: [FSEventStreamRef] = []
    }

    /// FSEvents callbacks arrive on this queue, and streams are created and torn down on it,
    /// so a stream is never released while one of its callbacks is running. The queue is
    /// always entered before `watch` is locked, never the other way round.
    let queue = DispatchQueue(label: "ModelCatalog.FSEventsFolderWatcher", qos: .utility)
    private let latency: CFTimeInterval
    private let watch = Mutex(Watch())

    init(latency: CFTimeInterval) {
        self.latency = latency
    }

    var isRunning: Bool {
        watch.withLock { !$0.streams.isEmpty }
    }

    /// Watches a new set of folders, or none. Runs on `queue`.
    func replace(folders: [URL], onChange: (@Sendable () -> Void)?) {
        watch.withLock { watch in
            watch.folders = folders
            watch.onChange = onChange
            rebuildStreams(&watch)
        }
    }

    /// Tears down the streams and creates new ones for the folders as they are on disk now.
    /// Runs on `queue`.
    private func rebuildStreams(_ watch: inout Watch) {
        watch.streams = watch.streams.flatMap { Self.close($0, isStarted: true) }
        watch.present = watch.folders.filter(Disk.isDirectory)
        guard let onChange = watch.onChange else { return }

        // Folders that exist: report every change, and notice if one is deleted.
        watch.streams += makeStream(paths: watch.present.map(\.path)) { [weak self] in
            onChange()
            self?.recheckFolders()
        }
        // Folders that do not exist yet: watch for them from the nearest directory that does.
        let missing = watch.folders.filter { !watch.present.contains($0) }
        watch.streams += makeStream(paths: Set(missing.map(Self.nearestExistingAncestor)).sorted()) { [weak self] in
            self?.recheckFolders()
        }
    }

    /// Called from a stream's callback. If a folder has appeared or disappeared since the
    /// streams were created, rebuilds them and reports a change. The work is put back on the
    /// queue so that no stream is torn down from inside its own callback.
    private func recheckFolders() {
        queue.async { [weak self] in
            let onChange = self?.watch.withLock { watch -> (@Sendable () -> Void)? in
                guard watch.folders.filter(Disk.isDirectory) != watch.present else { return nil }
                self?.rebuildStreams(&watch)
                return watch.onChange
            }
            onChange?()
        }
    }

    private static func nearestExistingAncestor(of folder: URL) -> String {
        var candidate = folder.deletingLastPathComponent()
        while !Disk.isDirectory(candidate), candidate.path != "/" {
            candidate = candidate.deletingLastPathComponent()
        }
        return candidate.path
    }

    // MARK: - FSEvents

    /// Carries a change handler through a stream's untyped context pointer. The stream
    /// retains it on creation and releases it when the stream is released.
    private final class Handler: Sendable {
        let onChange: @Sendable () -> Void

        init(_ onChange: @escaping @Sendable () -> Void) {
            self.onChange = onChange
        }
    }

    /// A started stream for `paths`, or nothing when there are no paths or FSEvents refuses.
    private func makeStream(paths: [String], onChange: @escaping @Sendable () -> Void) -> [FSEventStreamRef] {
        guard !paths.isEmpty else { return [] }
        // The stream retains the handler when it is created; keep it alive until then.
        let handler = Handler(onChange)
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { info in
                _ = Unmanaged<Handler>.fromOpaque(info!).retain()
                return info
            },
            release: { info in
                Unmanaged<Handler>.fromOpaque(info!).release()
            },
            copyDescription: nil
        )
        // WatchRoot also reports a watched folder itself being moved or deleted.
        let created = withExtendedLifetime(handler) {
            FSEventStreamCreate(
                kCFAllocatorDefault,
                { _, info, _, _, _, _ in
                    Unmanaged<Handler>.fromOpaque(info!).takeUnretainedValue().onChange()
                },
                &context,
                paths as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency,
                FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot)
            )
        }
        guard let created else { return [] }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else { return Self.close(created, isStarted: false) }
        return [created]
    }

    /// Stops and releases a stream. Returns no streams, to replace the reference with.
    private static func close(_ stream: FSEventStreamRef, isStarted: Bool) -> [FSEventStreamRef] {
        if isStarted { FSEventStreamStop(stream) }
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        return []
    }
}
