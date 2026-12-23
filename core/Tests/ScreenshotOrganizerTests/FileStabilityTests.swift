import Foundation
import Synchronization
import Testing

@testable import ScreenshotOrganizer

@Suite("Waiting for a file to stop changing")
struct FileStabilityTests {
    let clock = ManualClock()

    /// A file system whose answers about one path follow a script: one status for each
    /// look, the last one for every look after it.
    private func files(_ script: [FileStatus?]) -> FileSystem {
        let remaining = Mutex(script)
        var files = FileSystem.system
        files.status = { _ in
            remaining.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] }
        }
        return files
    }

    private func status(size: Int64, modified: Int64 = 1, kind: FileStatus.Kind = .file) -> FileStatus {
        FileStatus(kind: kind, device: 1, inode: 2, size: size, modified: modified, created: ManualClock.start)
    }

    private func settled(_ script: [FileStatus?], _ check: StabilityCheck = StabilityCheck())
        async throws(OrganizeFailure)
        -> FileStatus
    {
        try await check.settled("/watched/Screenshot.png", fileSystem: files(script), clock: clock.clock)
    }

    @Test("By default a file is looked at every 400 milliseconds, three times, for up to 30 seconds")
    func defaults() {
        let check = StabilityCheck()
        #expect(check.interval == .milliseconds(400))
        #expect(check.matches == 3)
        #expect(check.timeout == .seconds(30))
    }

    @Test("A file that does not change has settled at the third look")
    func unchanged() async throws {
        let status = try await settled([status(size: 10)])
        #expect(status.size == 10)
        #expect(clock.slept == [.milliseconds(400), .milliseconds(400)])
    }

    @Test("A file that grows is waited for until its size has stayed the same three times")
    func growing() async throws {
        let status = try await settled([status(size: 10), status(size: 20), status(size: 30)])
        #expect(status.size == 30)
        #expect(clock.slept.count == 4)
    }

    @Test("A change of the modification time alone starts the count again")
    func touched() async throws {
        let status = try await settled([status(size: 10), status(size: 10), status(size: 10, modified: 2)])
        #expect(status.modified == 2)
        #expect(clock.slept.count == 4)
    }

    @Test("An empty file never settles, and is given up on when the time is over")
    func empty() async {
        let check = StabilityCheck(interval: .seconds(1), matches: 2, timeout: .seconds(3))
        await #expect(throws: OrganizeFailure.stillChanging) { try await settled([status(size: 0)], check) }
        #expect(clock.slept == [.seconds(1), .seconds(1), .seconds(1)])
    }

    @Test("A file that keeps changing is given up on when the time is over")
    func neverSettles() async {
        let check = StabilityCheck(interval: .seconds(1), matches: 3, timeout: .seconds(2))
        let script = (1...10).map { status(size: $0) }
        await #expect(throws: OrganizeFailure.stillChanging) { try await settled(script, check) }
        #expect(clock.slept.count == 2)
    }

    @Test("A file that has gone, or is not a file, has vanished")
    func vanished() async {
        await #expect(throws: OrganizeFailure.vanished) { try await settled([nil]) }
        await #expect(throws: OrganizeFailure.vanished) { try await settled([status(size: 10, kind: .folder)]) }
        await #expect(throws: OrganizeFailure.vanished) { try await settled([status(size: 10), nil]) }
    }

    @Test("A wait that is cancelled ends the check")
    func cancelled() async {
        clock.cancelSleeps()
        await #expect(throws: OrganizeFailure.cancelled) { try await settled([status(size: 10)]) }
        #expect(clock.slept.count == 1)
    }

    @Test("A real file that is written while it is watched settles as it was last")
    func realFile() async throws {
        let scratch = Scratch()
        let file = scratch.file("Screenshot.png", Data([1, 2, 3]))
        // The file grows during the first wait and is left alone after it.
        clock.beforeSleep { count in
            if count == 1 { scratch.file("Screenshot.png", Data([1, 2, 3, 4, 5, 6])) }
        }
        let status = try await StabilityCheck().settled(file, fileSystem: .system, clock: clock.clock)
        #expect(status.size == 6)
        #expect(clock.slept.count == 3)
    }
}
