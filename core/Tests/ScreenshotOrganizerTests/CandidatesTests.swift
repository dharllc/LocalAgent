import Darwin
import Foundation
import ImageTestSupport
import Testing

@testable import ScreenshotOrganizer

@Suite("Which screenshots a run takes")
struct CandidatesTests {
    let library = Library()

    private var scratch: Scratch { library.scratch }
    private var clock: ManualClock { library.clock }

    private func names(_ paths: [String]) -> [String] {
        paths.map { ($0 as NSString).lastPathComponent }
    }

    @Test("The defaults: three attempts, half a minute and then two minutes apart")
    func defaults() {
        #expect(ScreenshotOrganizer.maxAttempts == 3)
        #expect(ScreenshotOrganizer.retryDelay(afterAttempts: 1) == 30)
        #expect(ScreenshotOrganizer.retryDelay(afterAttempts: 2) == 120)
        #expect(ScreenshotOrganizer.retryDelay(afterAttempts: 3) == 480)
        #expect(ScreenshotOrganizer.retryDelay(afterAttempts: 0) == 30)

        let configuration = ScreenshotOrganizer.Configuration(watchedFolder: "/a", destinationFolder: "/b")
        #expect(configuration.minimumConfidence == 0.6)
        #expect(configuration.uncertain == .review)
        #expect(!configuration.acceptsAnyImageName)
    }

    @Test("Only screenshots directly in the watched folder are taken, oldest first")
    func filter() throws {
        let old = ManualClock.start.addingTimeInterval(-3600)
        library.screenshot("Screenshot b.png", created: old.addingTimeInterval(20))
        library.screenshot("Screenshot a.png", created: old.addingTimeInterval(20))
        library.screenshot("Screen Shot first.jpg", TestImage.file(.jpeg), created: old)
        // Left alone: hidden, temporary, not an image, a folder, a link, another picture,
        // and everything inside the destination.
        library.screenshot(".Screenshot hidden.png")
        library.screenshot("Screenshot temp.png.tmp")
        library.screenshot("Screenshot.pdf")
        library.screenshot("Holiday.png")
        scratch.folder("Desktop/Screenshot folder.png")
        try FileManager.default.createSymbolicLink(
            atPath: library.watched + "/Screenshot link.png",
            withDestinationPath: library.watched + "/Screenshot a.png"
        )
        scratch.file("Desktop/Screenshots/Maps and Routes/Screenshot filed.png")
        scratch.file("Desktop/Other/Screenshot nested.png")

        let found = try library.organizer().candidates(.existing)
        #expect(names(found) == ["Screen Shot first.jpg", "Screenshot a.png", "Screenshot b.png"])
        #expect(found.allSatisfy { $0.hasPrefix(library.watched + "/") })
    }

    @Test("A picture macOS marked as a screen capture is taken whatever its name, and with the option every image is")
    func marksAndAnyName() throws {
        let marked = library.screenshot("Renamed Capture.png")
        library.screenshot("Holiday.png")
        #expect(setxattr(marked, FileSystem.screenCaptureAttribute, "1", 1, 0, 0) == 0)

        #expect(names(try library.organizer().candidates(.existing)) == ["Renamed Capture.png"])
        #expect(
            names(try library.organizer(anyName: true).candidates(.existing)).sorted() == [
                "Holiday.png", "Renamed Capture.png",
            ]
        )
    }

    @Test("A folder that was never watched has nothing new in it, and everything existing")
    func neverWatched() throws {
        library.screenshot(created: clock.now.addingTimeInterval(-1))
        let organizer = library.organizer()

        #expect(try organizer.candidates(.new).isEmpty)
        #expect(names(try organizer.candidates(.existing)) == [Library.screenshotName])
        // Asking does not start the watch.
        #expect(library.state.read().since.isEmpty)
    }

    @Test("New means saved since the folder was first watched")
    func newSinceWatched() throws {
        let organizer = library.organizer()
        library.screenshot("Screenshot before.png", created: clock.now.addingTimeInterval(-60))
        try organizer.markWatched(reset: false)
        library.screenshot("Screenshot at.png", created: clock.now)
        library.screenshot("Screenshot after.png", created: clock.now.addingTimeInterval(60))

        #expect(library.state.read().since == [library.watched: clock.now])
        #expect(names(try organizer.candidates(.new)) == ["Screenshot at.png", "Screenshot after.png"])
        #expect(try organizer.candidates(.existing).count == 3)
    }

    @Test("The watch starts once, unless it is started again")
    func markWatched() throws {
        let organizer = library.organizer()
        let first = clock.now
        try organizer.markWatched(reset: false)
        clock.advance(by: 600)
        try organizer.markWatched(reset: false)
        #expect(library.state.read().since[library.watched] == first)

        try organizer.markWatched(reset: true)
        #expect(library.state.read().since[library.watched] == first.addingTimeInterval(600))

        // A screenshot from before the watch was started again is no longer new.
        library.screenshot("Screenshot between.png", created: first.addingTimeInterval(300))
        #expect(try organizer.candidates(.new).isEmpty)
    }

    @Test("Starting the watch fails when the record cannot be written")
    func markWatchedFails() {
        var files = FileSystem.system
        files.write = { _, _ in throw POSIXError(.ENOSPC) }
        #expect(throws: OrganizeFailure.stateUnavailable) {
            try library.organizer(fileSystem: files).markWatched(reset: false)
        }
    }

    @Test("A file that was handled is not taken again, until it changes")
    func handledOnce() async throws {
        let organizer = library.organizer(uncertain: .leave)
        try organizer.markWatched(reset: false)
        let source = library.screenshot()
        let unsure = ScriptedClassifier("Maps and Routes", "Portland Family Route", confidence: 0.1)
        _ = await organizer.organize(source, classifier: unsure, dryRun: false)

        #expect(try organizer.candidates(.new).isEmpty)
        #expect(try organizer.candidates(.existing).isEmpty)

        // The same file with other contents is another screenshot.
        try TestImage.file(.png, width: 60, height: 30).write(to: URL(fileURLWithPath: source))
        #expect(names(try organizer.candidates(.new)) == [Library.screenshotName])
        #expect(names(try organizer.candidates(.existing)) == [Library.screenshotName])
    }

    @Test("A renamed file is still the file that was handled")
    func renamedIsTheSame() async throws {
        let organizer = library.organizer(uncertain: .leave)
        let source = library.screenshot()
        let unsure = ScriptedClassifier("Maps and Routes", "Portland Family Route", confidence: 0.1)
        _ = await organizer.organize(source, classifier: unsure, dryRun: false)

        try FileManager.default.moveItem(atPath: source, toPath: library.watched + "/Screenshot renamed.png")
        #expect(try organizer.candidates(.existing).isEmpty)
    }

    @Test("A file that failed is tried again after half a minute, then two minutes, and then no more")
    func retries() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        let source = library.screenshot()
        let failing = ScriptedClassifier(failing: .malformedAnswer(.empty))
        #expect(organizer.nextRetry() == nil)

        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        #expect(try organizer.candidates(.new).isEmpty)
        let wait = try #require(organizer.nextRetry())
        #expect(wait > .seconds(28) && wait <= .seconds(30))
        clock.advance(by: 30)
        #expect(names(try organizer.candidates(.new)) == [Library.screenshotName])

        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        clock.advance(by: 100)
        #expect(try organizer.candidates(.new).isEmpty)
        clock.advance(by: 20)
        #expect(names(try organizer.candidates(.new)) == [Library.screenshotName])
        // Overdue: the wait is never less than a second.
        clock.advance(by: 1000)
        #expect(organizer.nextRetry() == .seconds(1))

        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        clock.advance(by: 100_000)
        #expect(try organizer.candidates(.new).isEmpty)
        #expect(organizer.nextRetry() == nil)
        // A person asking for everything gets it whatever its count.
        #expect(names(try organizer.candidates(.existing)) == [Library.screenshotName])
    }

    @Test("A failure that can never succeed is not tried again by itself")
    func neverRetried() async throws {
        let organizer = library.organizer()
        try organizer.markWatched(reset: false)
        let source = library.screenshot(Library.screenshotName, Data("plain words".utf8))
        _ = await organizer.organize(source, classifier: ScriptedClassifier("A", "B"), dryRun: false)

        clock.advance(by: 100_000)
        #expect(try organizer.candidates(.new).isEmpty)
        #expect(organizer.nextRetry() == nil)
        #expect(names(try organizer.candidates(.existing)) == [Library.screenshotName])
    }

    @Test("A failed file that is no longer there is forgotten, and nothing waits for it")
    func forgotten() async throws {
        let organizer = library.organizer()
        let source = library.screenshot()
        let kept = library.screenshot("Screenshot kept.png")
        let failing = ScriptedClassifier(failing: .malformedAnswer(.empty))
        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        _ = await organizer.organize(kept, classifier: ScriptedClassifier("A", "B", confidence: 0), dryRun: false)
        #expect(organizer.nextRetry() != nil)

        try FileManager.default.removeItem(atPath: source)
        #expect(try organizer.candidates(.new).isEmpty)

        #expect(organizer.nextRetry() == nil)
        // What was organized is still remembered: its file may come back to the folder.
        #expect(library.state.read().files.values.map(\.status) == [.review])
        // With nothing failed to forget, nothing is written.
        #expect(try organizer.candidates(.new).isEmpty)
    }

    @Test("A watched folder that is not there, or may not be read, is a failure that names it")
    func unreadableFolder() throws {
        let organizer = library.organizer()
        try FileManager.default.removeItem(atPath: library.watched)
        #expect(throws: OrganizeFailure.folderUnreadable(path: library.watched, permission: false)) {
            try organizer.candidates(.new)
        }

        scratch.folder("Desktop")
        chmod(library.watched, 0)
        defer { chmod(library.watched, 0o755) }
        #expect(throws: OrganizeFailure.folderUnreadable(path: library.watched, permission: true)) {
            try organizer.candidates(.existing)
        }
    }
}
