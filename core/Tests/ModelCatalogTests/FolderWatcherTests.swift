import Foundation
import Testing

@testable import ModelCatalog

/// The real FSEvents watcher against real directories. Timeouts are generous: FSEvents
/// delivers within a fraction of a second, but a busy machine can be slow.
@Suite final class FolderWatcherTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    @Test func reportsChangesDeepInsideAWatchedFolder() async throws {
        // An existing repository directory, as left by an interrupted download.
        let repository = fixture.repository("org/model")
        try fixture.write(Data("rev1".utf8), to: repository.appending(path: "refs/main"))
        let changes = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([fixture.root]) { changes.increment() }
        #expect(watcher.isWatching)
        // Let anything left over from building the fixture go by, then count from here.
        try await Task.sleep(for: .milliseconds(500))
        let before = changes.value

        // The download completes: a snapshot directory appears three levels down.
        let seen = try await changing { round in
            try fixture.write(Sample.config(), to: repository.appending(path: "snapshots/rev\(round)/config.json"))
        } until: {
            changes.value > before
        }
        #expect(seen)
        watcher.stop()
    }

    @Test func reportsAFolderThatDidNotExistWhenWatchingStarted() async throws {
        let folder = fixture.root.appending(path: "not-yet/hub")
        let changes = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([folder]) { changes.increment() }
        try await Task.sleep(for: .milliseconds(500))
        let before = changes.value
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        let seen = try await changing { round in
            try fixture.write(Data("rev1".utf8), to: folder.appending(path: "models--org--model/refs/main-\(round)"))
        } until: {
            changes.value > before
        }
        #expect(seen)

        // Once it exists it is watched in depth like any other folder.
        try await Task.sleep(for: .milliseconds(500))
        let beforeDeepChange = changes.value
        let seenInDepth = try await changing { round in
            try fixture.write(
                Data(),
                to: folder.appending(path: "models--org--model/snapshots/rev\(round)/config.json")
            )
        } until: {
            changes.value > beforeDeepChange
        }
        #expect(seenInDepth)
    }

    @Test func keepsWatchingAFolderThatIsDeletedAndCreatedAgain() async throws {
        let folder = try fixture.folder("hub")
        let changes = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([folder, fixture.root.appending(path: "never-created")]) { changes.increment() }
        try await Task.sleep(for: .milliseconds(500))

        // Deleting the folder is itself a change.
        let beforeDelete = changes.value
        try FileManager.default.removeItem(at: folder)
        #expect(await eventually(timeout: .seconds(30)) { changes.value > beforeDelete })

        // Let the watcher settle on the folder's absence, then bring it back with a model in it.
        try await Task.sleep(for: .milliseconds(500))
        let beforeCreate = changes.value
        let recreated = try await changing { round in
            try fixture.write(Data("rev1".utf8), to: folder.appending(path: "models--org--model/refs/main-\(round)"))
        } until: {
            changes.value > beforeCreate
        }
        #expect(recreated)
    }

    @Test func aReleasedWatcherStopsReporting() async throws {
        let changes = Counter()
        var watcher: FSEventsFolderWatcher? = FSEventsFolderWatcher(latency: .milliseconds(50))
        let handlerReleased: AsyncStream<Never>
        do {
            // The handler holds the only reference to `farewell` once this scope is left.
            let (released, farewell) = Farewell.make()
            handlerReleased = released
            watcher?.watch([fixture.root, fixture.root.appending(path: "missing")]) { [farewell] in
                _ = farewell
                changes.increment()
            }
        }
        try await Task.sleep(for: .milliseconds(300))

        watcher = nil
        // The streams close shortly after, on the watcher's own queue, and let go of the
        // handler. That is waited for, however long the queue takes to get to it; from
        // then on nothing is reported.
        for await _ in handlerReleased {}
        let countAfterRelease = changes.value
        for round in 0..<5 {
            try fixture.write(Data(), to: fixture.root.appending(path: "after-\(round)"))
            try fixture.write(Data(), to: fixture.root.appending(path: "missing/after-\(round)"))
        }
        try await Task.sleep(for: .milliseconds(800))
        #expect(changes.value == countAfterRelease)
    }

    @Test func stopsReportingAfterStop() async throws {
        let changes = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([fixture.root]) { changes.increment() }
        let seen = try await changing { round in
            try fixture.write(Data(), to: fixture.root.appending(path: "before-\(round)"))
        } until: {
            changes.value > 0
        }
        #expect(seen)

        watcher.stop()
        #expect(!watcher.isWatching)
        let countAtStop = changes.value
        for round in 0..<5 {
            try fixture.write(Data(), to: fixture.root.appending(path: "after-\(round)"))
        }
        try await Task.sleep(for: .milliseconds(800))
        #expect(changes.value == countAtStop)

        // Stopping twice is harmless.
        watcher.stop()
        #expect(!watcher.isWatching)
    }

    @Test func watchingANewSetReplacesTheOldOne() async throws {
        let first = try fixture.folder("first")
        let second = try fixture.folder("second")
        let firstChanges = Counter()
        let secondChanges = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([first]) { firstChanges.increment() }
        watcher.watch([second]) { secondChanges.increment() }
        try await Task.sleep(for: .milliseconds(500))
        let firstCountAtSwitch = firstChanges.value
        let secondCountAtSwitch = secondChanges.value

        let seen = try await changing { round in
            try fixture.write(Data(), to: first.appending(path: "file-\(round)"))
            try fixture.write(Data(), to: second.appending(path: "file-\(round)"))
        } until: {
            secondChanges.value > secondCountAtSwitch
        }
        #expect(seen)
        #expect(firstChanges.value == firstCountAtSwitch)
    }

    @Test func watchingNothingStartsNoStream() {
        let watcher = FSEventsFolderWatcher()
        watcher.watch([]) {}
        #expect(!watcher.isWatching)
        watcher.watch([fixture.root]) {}
        #expect(watcher.isWatching)
        watcher.watch([]) {}
        #expect(!watcher.isWatching)
    }

    @Test func watchesSeveralFoldersAtOnce() async throws {
        let first = try fixture.folder("first")
        let second = try fixture.folder("second")
        let changes = Counter()
        let watcher = FSEventsFolderWatcher(latency: .milliseconds(50))
        watcher.watch([first, second]) { changes.increment() }
        try await Task.sleep(for: .milliseconds(500))
        let before = changes.value

        let seen = try await changing { round in
            try fixture.write(Data(), to: second.appending(path: "nested/deeper/file-\(round)"))
        } until: {
            changes.value > before
        }
        #expect(seen)
    }
}
