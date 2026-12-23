import AppCore
import Darwin
import Foundation
import ImageTestSupport
import Synchronization
import Testing

@testable import ScreenshotOrganizer

@Suite("Organizing one screenshot")
struct ScreenshotOrganizerTests {
    let library = Library()
    let maps = ScriptedClassifier(
        "Maps and Routes",
        "Portland Family Route",
        confidence: 0.92,
        reason: "A map with a route."
    )

    private var scratch: Scratch { library.scratch }
    private var route: String { library.destination + "/Maps and Routes/Portland Family Route.png" }

    private func bytes(_ path: String) -> Data? {
        FileManager.default.contents(atPath: path)
    }

    /// The one handled file the organizer remembers.
    private func record() throws -> OrganizerState.FileRecord {
        let files = library.state.read().files
        #expect(files.count == 1)
        return try #require(files.values.first)
    }

    // MARK: - Moving

    @Test("A screenshot is moved to its category, under the name the model gave it")
    func moved() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let identity = try #require(FileSystem.system.status(source)?.identity)

        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.source == Library.screenshotName)
        #expect(item.destination == route)
        #expect(item.category == "Maps and Routes")
        #expect(item.name == "Portland Family Route")
        #expect(item.confidence == 0.92)
        #expect(item.reason == "A map with a route.")
        #expect(item.message == nil)
        // Two waits of 400 milliseconds for the file to settle, on the test's clock.
        #expect(abs(try #require(item.seconds) - 0.8) < 0.001)

        #expect(!FileManager.default.fileExists(atPath: source))
        #expect(bytes(route) == original)
        #expect(library.filed() == ["Maps and Routes"])
        #expect(
            maps.calls == [
                ScriptedClassifier.Call(
                    imageName: "screenshot.png",
                    mediaType: "image/png",
                    sourceExtension: "png",
                    existingCategories: []
                )
            ]
        )

        let state = library.state.read()
        #expect(state.files[identity]?.status == .organized)
        #expect(state.files[identity]?.attempts == 0)
        #expect(state.pending.isEmpty)
        #expect(try record().retryable == false)
    }

    @Test("The file keeps its extension, as it was written")
    func extensionKept() async {
        let jpeg = library.screenshot("Screenshot one.jpeg", TestImage.file(.jpeg))
        let upper = library.screenshot("Screenshot two.PNG")
        let organizer = library.organizer()

        let first = await organizer.organize(jpeg, classifier: maps, dryRun: false)
        let second = await organizer.organize(upper, classifier: maps, dryRun: false)

        #expect(first.destination == library.destination + "/Maps and Routes/Portland Family Route.jpeg")
        #expect(second.destination == library.destination + "/Maps and Routes/Portland Family Route.PNG")
        #expect(maps.calls.map(\.sourceExtension) == ["jpeg", "PNG"])
        #expect(library.filed("Maps and Routes") == ["Portland Family Route.PNG", "Portland Family Route.jpeg"])
    }

    @Test("A category that exists is used as it is spelled, and no second folder is made beside it")
    func existingCategory() async {
        for folder in ["Maps and Routes", "Receipts", ".hidden", "Needs Review"] {
            scratch.folder("Desktop/Screenshots/" + folder)
        }
        scratch.file("Desktop/Screenshots/Loose.png")
        let classifier = ScriptedClassifier("maps and routes", "Portland Family Route")

        let item = await library.organizer().organize(library.screenshot(), classifier: classifier, dryRun: false)

        #expect(item.category == "Maps and Routes")
        #expect(item.destination == route)
        #expect(classifier.calls[0].existingCategories == ["Maps and Routes", "Receipts"])
        #expect(library.filed() == [".hidden", "Loose.png", "Maps and Routes", "Needs Review", "Receipts"])
    }

    @Test("A name that is taken gets a number, and nothing is replaced")
    func collision() async throws {
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", Data([1]))
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route 2.png", Data([2]))
        let source = library.screenshot()
        let original = try #require(bytes(source))

        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == library.destination + "/Maps and Routes/Portland Family Route 3.png")
        #expect(bytes(try #require(item.destination)) == original)
        #expect(bytes(route) == Data([1]))
        #expect(bytes(library.destination + "/Maps and Routes/Portland Family Route 2.png") == Data([2]))
    }

    @Test("A name taken between the look and the move is not replaced either: the next one is tried")
    func collisionAtTheMove() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let taken = Mutex(false)
        var files = FileSystem.system
        files.renameExclusive = { from, to in
            let isFirst = taken.withLock { taken in
                defer { taken = true }
                return !taken
            }
            // Another program saves a file under the name just as it was found free.
            if isFirst { FileManager.default.createFile(atPath: to, contents: Data([9])) }
            try FileSystem.system.renameExclusive(from, to)
        }

        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == library.destination + "/Maps and Routes/Portland Family Route 2.png")
        #expect(bytes(route) == Data([9]))
        #expect(bytes(try #require(item.destination)) == original)
    }

    // MARK: - Uncertain

    @Test("A screenshot the model was not sure of goes to Needs Review under its own name")
    func needsReview() async throws {
        scratch.folder("Desktop/Screenshots/Maps and Routes")
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let unsure = ScriptedClassifier("maps and routes", "Portland Family Route", confidence: 0.3)

        let item = await library.organizer().organize(source, classifier: unsure, dryRun: false)

        #expect(item.outcome == .review)
        #expect(item.destination == library.destination + "/Needs Review/" + Library.screenshotName)
        // The model's guess is in the record, and is not put on the file.
        #expect(item.category == "Maps and Routes")
        #expect(item.name == "Portland Family Route")
        #expect(item.confidence == 0.3)
        #expect(bytes(try #require(item.destination)) == original)
        #expect(!FileManager.default.fileExists(atPath: source))
        #expect(library.filed("Maps and Routes").isEmpty)
        #expect(try record().status == .review)
    }

    @Test("A confidence at the threshold is sure enough")
    func atTheThreshold() async {
        let classifier = ScriptedClassifier("Maps and Routes", "Portland Family Route", confidence: 0.6)
        let item = await library.organizer(minimumConfidence: 0.6).organize(
            library.screenshot(),
            classifier: classifier,
            dryRun: false
        )
        #expect(item.outcome == .organized)
    }

    @Test("With the setting to leave it, an uncertain screenshot is not touched, and is not asked about again")
    func left() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let unsure = ScriptedClassifier("Maps and Routes", "Portland Family Route", confidence: 0.3)
        let organizer = library.organizer(uncertain: .leave)

        let item = await organizer.organize(source, classifier: unsure, dryRun: false)

        #expect(item.outcome == .left)
        #expect(item.destination == nil)
        #expect(item.category == "Maps and Routes")
        #expect(bytes(source) == original)
        #expect(!scratch.exists("Desktop/Screenshots"))
        #expect(try record().status == .left)
        #expect(try organizer.candidates(.existing).isEmpty)
    }

    // MARK: - Dry run

    @Test("A dry run says where the file would go, and moves, makes and remembers nothing")
    func dryRun() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))

        let item = await library.organizer().organize(source, classifier: maps, dryRun: true)

        #expect(item.outcome == .planned)
        #expect(item.destination == route)
        #expect(item.category == "Maps and Routes")
        #expect(item.name == "Portland Family Route")
        #expect(bytes(source) == original)
        #expect(!scratch.exists("Desktop/Screenshots"))
        #expect(!scratch.exists("data"))
    }

    @Test("A dry run names the number a taken name would get")
    func dryRunCollision() async {
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", Data([1]))
        let item = await library.organizer().organize(library.screenshot(), classifier: maps, dryRun: true)
        #expect(item.destination == library.destination + "/Maps and Routes/Portland Family Route 2.png")
        #expect(library.filed("Maps and Routes") == ["Portland Family Route.png"])
    }

    @Test("A dry run of an uncertain screenshot says what would be done with it")
    func dryRunUncertain() async {
        let unsure = ScriptedClassifier("Maps and Routes", "Portland Family Route", confidence: 0.3)
        let source = library.screenshot()

        let review = await library.organizer().organize(source, classifier: unsure, dryRun: true)
        #expect(review.outcome == .planned)
        #expect(review.destination == library.destination + "/Needs Review/" + Library.screenshotName)

        let left = await library.organizer(uncertain: .leave).organize(source, classifier: unsure, dryRun: true)
        #expect(left.outcome == .left)
        #expect(left.destination == nil)
        #expect(!scratch.exists("data"))
        #expect(FileManager.default.fileExists(atPath: source))
    }

    @Test("A dry run that fails remembers nothing against the file")
    func dryRunFailure() async {
        let source = library.screenshot(Library.screenshotName, Data("plain words".utf8))
        let item = await library.organizer().organize(source, classifier: maps, dryRun: true)
        #expect(item.outcome == .failed)
        #expect(item.message == OrganizeFailure.notAnImage.message)
        #expect(!scratch.exists("data"))
    }

    // MARK: - Failures leave the original

    /// Organizes a new screenshot with a file system in which something goes wrong, and
    /// checks that the original is where it was, byte for byte, and nothing was filed.
    private func failing(
        _ files: FileSystem,
        classifier: ScriptedClassifier? = nil,
        stability: StabilityCheck = StabilityCheck()
    ) async throws -> TaskRun.Item {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let organizer = library.organizer(fileSystem: files, stability: stability)

        let item = await organizer.organize(source, classifier: classifier ?? maps, dryRun: false)

        #expect(item.outcome == .failed)
        #expect(item.destination == nil)
        #expect(bytes(source) == original)
        let filed = scratch.names("Desktop/Screenshots/Maps and Routes")
        #expect(filed.isEmpty, "\(filed)")
        return item
    }

    @Test("An answer that cannot be used leaves the screenshot where it is, to be tried again")
    func classificationFails() async throws {
        let item = try await failing(.system, classifier: ScriptedClassifier(failing: .malformedAnswer(.notJSON)))
        #expect(item.message == "The model's answer could not be used (it was not a JSON object).")
        #expect(item.category == nil && item.name == nil && item.confidence == nil)
        #expect(!scratch.exists("Desktop/Screenshots"))

        let record = try record()
        #expect(record.status == .failed)
        #expect(record.attempts == 1)
        #expect(record.retryable)
    }

    @Test("A file that is not an image is left where it is, and is not tried again")
    func notAnImage() async throws {
        let source = library.screenshot(Library.screenshotName, Data("plain words".utf8))
        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .failed)
        #expect(item.message == "It could not be opened as an image. It may be damaged.")
        #expect(bytes(source) == Data("plain words".utf8))
        #expect(maps.calls.isEmpty)
        #expect(try record().retryable == false)
    }

    @Test("A category folder that cannot be made leaves the screenshot where it is")
    func cannotMakeFolder() async throws {
        let destination = library.destination
        var files = FileSystem.system
        files.createFolder = { path in
            if path.hasPrefix(destination) { throw POSIXError(.EACCES) }
            try FileSystem.system.createFolder(path)
        }
        let item = try await failing(files)
        #expect(item.message == OrganizeFailure.cannotCreateFolder(permission: true).message)
        #expect(item.category == "Maps and Routes")
        #expect(try record().retryable)
    }

    @Test("A destination that is a file is not a folder to file into")
    func destinationIsAFile() async throws {
        scratch.file("Desktop/Screenshots", Data([1]))
        let item = try await failing(.system)
        #expect(item.message == "The category folder could not be made.")
        #expect(scratch.data("Desktop/Screenshots") == Data([1]))
    }

    @Test("A move the system refuses leaves the screenshot where it is, and says why")
    func moveRefused() async throws {
        var files = FileSystem.system
        files.renameExclusive = { _, _ in throw POSIXError(.EROFS) }
        #expect(try await failing(files).message == "It could not be moved (Read-only file system).")

        files.renameExclusive = { _, _ in throw Boom() }
        #expect(try await failing(files).message == "It could not be moved (Input/output error).")
    }

    @Test("A screenshot that goes away before it is moved is not a failure to remember")
    func vanishedAtTheMove() async {
        let source = library.screenshot()
        var files = FileSystem.system
        files.renameExclusive = { from, to in
            try FileSystem.system.remove(from)
            try FileSystem.system.renameExclusive(from, to)
        }
        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .failed)
        #expect(item.message == "It was moved or deleted before it could be organized.")
        #expect(library.state.read().files.isEmpty)
        #expect(library.filed("Maps and Routes").isEmpty)
    }

    @Test("A file that is not there has vanished, and nothing is asked or remembered")
    func missing() async {
        let item = await library.organizer().organize(
            library.watched + "/Screenshot gone.png",
            classifier: maps,
            dryRun: false
        )
        #expect(item.outcome == .failed)
        #expect(item.source == "Screenshot gone.png")
        #expect(item.message == OrganizeFailure.vanished.message)
        #expect(maps.calls.isEmpty)
        #expect(!scratch.exists("data"))
    }

    @Test("A file that is still being written is left for a later run")
    func stillChanging() async throws {
        let looks = Mutex<Int64>(0)
        var files = FileSystem.system
        files.status = { path in
            var status = FileSystem.system.status(path)
            if path.hasSuffix(Library.screenshotName) {
                status?.size += looks.withLock { looks in
                    looks += 1
                    return looks
                }
            }
            return status
        }
        let check = StabilityCheck(interval: .seconds(1), matches: 3, timeout: .seconds(2))
        let item = try await failing(files, stability: check)

        #expect(item.message == "It was still being written. It stays where it is and is tried again.")
        #expect(maps.calls.isEmpty)
        #expect(library.state.read().files.isEmpty)
    }

    @Test("When every name is taken the screenshot stays where it is, in a dry run too")
    func noFreeName() async throws {
        let folder = library.destination + "/Maps and Routes/"
        var files = FileSystem.system
        files.status = { path in
            path.hasPrefix(folder) ? ScreenshotFilterTests.status() : FileSystem.system.status(path)
        }
        let item = try await failing(files)
        #expect(item.message == "Every name tried in the category folder is taken.")
        #expect(try record().retryable == false)

        let source = library.screenshot("Screenshot other.png")
        let planned = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: true)
        #expect(planned.outcome == .failed)
        #expect(planned.message == OrganizeFailure.noFreeName.message)
        #expect(planned.destination == nil)
    }

    // MARK: - Another volume

    /// A file system in which the watched folder and the destination are on different
    /// volumes: only the hidden copy beside its destination can be renamed into place.
    static func acrossVolumes(_ base: FileSystem = .system) -> FileSystem {
        var files = base
        files.renameExclusive = { from, to in
            guard (from as NSString).lastPathComponent.hasPrefix(".localagent-partial-") else {
                throw POSIXError(.EXDEV)
            }
            try base.renameExclusive(from, to)
        }
        return files
    }

    @Test("To another volume the screenshot is copied, checked, put in place, and only then removed")
    func acrossVolumes() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let steps = Mutex<[String]>([])
        var files = Self.acrossVolumes()
        files.copy = { from, to in
            steps.withLock { $0.append("copy") }
            try FileSystem.system.copy(from, to)
        }
        files.sameContents = { first, second in
            steps.withLock { $0.append("compare") }
            return FileSystem.system.sameContents(first, second)
        }
        files.remove = { path in
            steps.withLock { $0.append("remove " + (path as NSString).lastPathComponent) }
            try FileSystem.system.remove(path)
        }

        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == route)
        #expect(item.message == nil)
        #expect(bytes(route) == original)
        #expect(!FileManager.default.fileExists(atPath: source))
        #expect(library.filed("Maps and Routes") == ["Portland Family Route.png"])
        #expect(steps.withLock { $0 } == ["copy", "compare", "remove " + Library.screenshotName])
        #expect(library.state.read().pending.isEmpty)
        #expect(try record().status == .organized)
    }

    @Test("On another volume too, a name that is taken gets a number")
    func acrossVolumesCollision() async throws {
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", Data([1]))
        let source = library.screenshot()
        let original = try #require(bytes(source))
        // The second name is taken just as the copy is about to be put there.
        let taken = Mutex(false)
        var files = FileSystem.system
        files.renameExclusive = { from, to in
            guard (from as NSString).lastPathComponent.hasPrefix(".localagent-partial-") else {
                throw POSIXError(.EXDEV)
            }
            let isFirst = taken.withLock { taken in
                defer { taken = true }
                return !taken
            }
            if isFirst { FileManager.default.createFile(atPath: to, contents: Data([2])) }
            try FileSystem.system.renameExclusive(from, to)
        }

        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == library.destination + "/Maps and Routes/Portland Family Route 3.png")
        #expect(bytes(try #require(item.destination)) == original)
        #expect(bytes(route) == Data([1]))
        #expect(bytes(library.destination + "/Maps and Routes/Portland Family Route 2.png") == Data([2]))
        #expect(library.filed("Maps and Routes").count == 3)
    }

    @Test("A copy that fails leaves the original, and nothing of the copy")
    func copyFails() async throws {
        var files = Self.acrossVolumes()
        files.copy = { from, to in
            // Part of the copy is written before it fails.
            try FileSystem.system.copy(from, to)
            throw POSIXError(.EACCES)
        }
        #expect(try await failing(files).message == OrganizeFailure.copyFailed(permission: true).message)

        files.copy = { _, _ in throw Boom() }
        let item = try await failing(files)
        #expect(item.message == "It could not be copied to the destination's volume. The original is untouched.")
        #expect(library.state.read().pending.isEmpty)
    }

    @Test("A copy that is not the same as the original is removed, and the original is kept")
    func copyMismatch() async throws {
        var files = Self.acrossVolumes()
        files.sameContents = { _, _ in false }
        let item = try await failing(files)
        #expect(item.message == OrganizeFailure.copyMismatch.message)
        #expect(try record().retryable)
    }

    @Test("A copy that cannot be put in place is removed, and the original is kept")
    func placeFails() async throws {
        var files = FileSystem.system
        files.renameExclusive = { from, _ in
            throw POSIXError((from as NSString).lastPathComponent.hasPrefix(".localagent-partial-") ? .EROFS : .EXDEV)
        }
        #expect(try await failing(files).message == "It could not be moved (Read-only file system).")

        files.renameExclusive = { from, _ in
            if (from as NSString).lastPathComponent.hasPrefix(".localagent-partial-") { throw Boom() }
            throw POSIXError(.EXDEV)
        }
        #expect(try await failing(files).message == "It could not be moved (Input/output error).")
    }

    @Test("When every name is taken by the time the copy is made, the copy is removed")
    func acrossVolumesNoFreeName() async throws {
        let folder = library.destination + "/Maps and Routes/"
        let copied = Mutex(false)
        var files = Self.acrossVolumes()
        files.copy = { from, to in
            try FileSystem.system.copy(from, to)
            copied.withLock { $0 = true }
        }
        files.status = { path in
            let taken = path.hasPrefix(folder) && copied.withLock { $0 }
            return taken ? ScreenshotFilterTests.status() : FileSystem.system.status(path)
        }
        #expect(try await failing(files).message == OrganizeFailure.noFreeName.message)
    }

    @Test("A copy that is in place and checked is kept even when the original cannot be removed")
    func originalCannotBeRemoved() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        var files = Self.acrossVolumes()
        files.remove = { path in
            if path == source { throw POSIXError(.EPERM) }
            try FileSystem.system.remove(path)
        }
        let organizer = library.organizer(fileSystem: files)

        let item = await organizer.organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == route)
        #expect(item.message == "It was copied to the destination's volume, but the original could not be removed.")
        #expect(bytes(route) == original)
        #expect(bytes(source) == original)
        // It is remembered as organized, so the original is not filed a second time.
        #expect(try organizer.candidates(.existing).isEmpty)
    }

    @Test("When the record of the move cannot be written, nothing is copied")
    func stateUnavailable() async throws {
        var files = Self.acrossVolumes()
        files.write = { _, _ in throw POSIXError(.ENOSPC) }
        let item = try await failing(files)
        #expect(item.message == "The organizer's record of handled files could not be written, so nothing was moved.")
    }

    // MARK: - A move that was cut short

    private func pending(_ source: String, partial: String, destination: String?) throws {
        let identity = try #require(FileSystem.system.status(source)?.identity)
        try library.state.update {
            $0.pending[identity] = OrganizerState.PendingMove(partial: partial, destination: destination)
        }
    }

    @Test("A move to another volume that was cut short after the copy was placed is finished, without asking again")
    func finishesInterruptedMove() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", original)
        try pending(source, partial: library.destination + "/Maps and Routes/.localagent-partial-A", destination: route)

        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.destination == route)
        #expect(item.message == "A move that was cut short was finished.")
        #expect(maps.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: source))
        #expect(bytes(route) == original)
        #expect(library.filed("Maps and Routes") == ["Portland Family Route.png"])
        #expect(library.state.read().pending.isEmpty)
        #expect(try record().status == .organized)
    }

    @Test("A finished move whose original cannot be removed says so")
    func finishesButCannotRemove() async throws {
        let source = library.screenshot()
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", try #require(bytes(source)))
        try pending(source, partial: library.destination + "/Maps and Routes/.localagent-partial-A", destination: route)
        var files = FileSystem.system
        files.remove = { _ in throw POSIXError(.EPERM) }

        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.message == ScreenshotOrganizer.finishedMoveNote(sourceRemoved: false))
        #expect(FileManager.default.fileExists(atPath: source))
    }

    @Test("A copy that was left unfinished is cleared away, and the screenshot is organized afresh")
    func clearsStalePartial() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        let partial = scratch.file(
            "Desktop/Screenshots/Maps and Routes/.localagent-partial-A",
            Data(original.prefix(10))
        )
        try pending(source, partial: partial, destination: nil)

        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(item.message == nil)
        #expect(maps.calls.count == 1)
        #expect(library.filed("Maps and Routes") == ["Portland Family Route.png"])
        #expect(bytes(route) == original)
        #expect(library.state.read().pending.isEmpty)
    }

    @Test("A file under the final name that is not the same picture is not taken for the copy")
    func placedFileIsAnother() async throws {
        let source = library.screenshot()
        let original = try #require(bytes(source))
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", Data([1]))
        try pending(source, partial: library.destination + "/Maps and Routes/.localagent-partial-A", destination: route)

        let item = await library.organizer().organize(source, classifier: maps, dryRun: false)

        #expect(item.destination == library.destination + "/Maps and Routes/Portland Family Route 2.png")
        #expect(bytes(route) == Data([1]))
        #expect(bytes(try #require(item.destination)) == original)
        #expect(library.state.read().pending.isEmpty)
    }

    @Test("A dry run does not finish a move")
    func dryRunLeavesPendingMove() async throws {
        let source = library.screenshot()
        scratch.file("Desktop/Screenshots/Maps and Routes/Portland Family Route.png", try #require(bytes(source)))
        try pending(source, partial: library.destination + "/Maps and Routes/.localagent-partial-A", destination: route)

        let item = await library.organizer().organize(source, classifier: maps, dryRun: true)

        #expect(item.outcome == .planned)
        #expect(FileManager.default.fileExists(atPath: source))
        #expect(library.state.read().pending.count == 1)
    }

    // MARK: - What is remembered

    @Test("Failures of the same file count up, and a file that changed starts again")
    func attemptsCount() async throws {
        let source = library.screenshot()
        let organizer = library.organizer()
        let failing = ScriptedClassifier(failing: .malformedAnswer(.empty))

        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        #expect(try record().attempts == 2)

        library.screenshot(Library.screenshotName, TestImage.file(.png, width: 60, height: 30))
        _ = await organizer.organize(source, classifier: failing, dryRun: false)
        #expect(try record().attempts == 1)

        _ = await organizer.organize(source, classifier: maps, dryRun: false)
        #expect(try record().status == .organized)
        #expect(try record().attempts == 0)
    }

    @Test("What cannot be written down does not stop the work")
    func rememberingIsBestEffort() async throws {
        let source = library.screenshot()
        var files = FileSystem.system
        files.write = { _, _ in throw POSIXError(.ENOSPC) }

        let item = await library.organizer(fileSystem: files).organize(source, classifier: maps, dryRun: false)

        #expect(item.outcome == .organized)
        #expect(FileManager.default.fileExists(atPath: route))
        #expect(library.state.read().files.isEmpty)
    }

    @Test("The notes on a finished move say whether the original is gone")
    func notes() {
        #expect(ScreenshotOrganizer.finishedMoveNote(sourceRemoved: true) == "A move that was cut short was finished.")
        #expect(
            ScreenshotOrganizer.finishedMoveNote(sourceRemoved: false).contains("the original could not be removed")
        )
    }
}
