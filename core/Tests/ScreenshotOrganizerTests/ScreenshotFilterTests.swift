import Foundation
import Synchronization
import Testing

@testable import ScreenshotOrganizer

@Suite("Which files are screenshots to organize")
struct ScreenshotFilterTests {
    static func status(_ kind: FileStatus.Kind = .file) -> FileStatus {
        FileStatus(kind: kind, device: 1, inode: 2, size: 3, modified: 4, created: Date(timeIntervalSince1970: 0))
    }

    /// The verdict on a regular file of this name that macOS did not mark.
    private func verdict(
        _ name: String,
        _ filter: ScreenshotFilter = ScreenshotFilter(),
        status: FileStatus? = ScreenshotFilterTests.status(),
        marked: Bool = false
    ) -> ScreenshotFilter.Verdict {
        filter.verdict(name: name, status: status) { marked }
    }

    @Test(
        "A file named the way macOS names a screenshot is one",
        arguments: [
            "Screenshot 2026-12-19 at 10.15.30.png", "Screen Shot 2020-01-01 at 1.00.00 PM.png", "SCREENSHOT.JPG",
            "screenshot.heic",
        ]
    )
    func screenshotNames(name: String) {
        #expect(verdict(name) == .candidate)
    }

    @Test("A file macOS marked as a screen capture is one, whatever it is called")
    func marked() {
        #expect(verdict("Holiday.png", marked: true) == .candidate)
        #expect(verdict("Holiday.png", marked: false) == .ignored(.notAScreenshot))
    }

    @Test("With the option, every image is taken")
    func anyName() {
        let filter = ScreenshotFilter(acceptsAnyName: true)
        #expect(verdict("Holiday.png", filter) == .candidate)
        #expect(verdict("Notes.txt", filter) == .ignored(.notAnImage))
        #expect(verdict(".Holiday.png", filter) == .ignored(.hidden))
    }

    @Test("Every raster format the app can show a model is taken", arguments: ScreenshotFilter.imageExtensions.sorted())
    func imageExtensions(fileExtension: String) {
        #expect(verdict("Screenshot.\(fileExtension)") == .candidate)
        #expect(verdict("Screenshot.\(fileExtension.uppercased())") == .candidate)
    }

    @Test("Hidden files, which is what a screenshot still being written is, are left alone")
    func hidden() {
        #expect(verdict(".Screenshot 2026-12-19 at 10.15.30.png") == .ignored(.hidden))
        #expect(verdict(".DS_Store") == .ignored(.hidden))
    }

    @Test(
        "Temporary files are left alone",
        arguments: [
            "Screenshot.png.tmp", "Screenshot.png~", "Screenshot.crdownload", "Screenshot.png.download",
            "Screenshot.part", "Screenshot.TEMP", "Screenshot.swp", "Screenshot.partial",
        ]
    )
    func temporary(name: String) {
        #expect(verdict(name, marked: true) == .ignored(.temporary))
    }

    @Test(
        "Files that are not raster images are left alone",
        arguments: ["Screenshot.pdf", "Screenshot", "Screenshot.txt"]
    )
    func notImages(name: String) {
        #expect(verdict(name, marked: true) == .ignored(.notAnImage))
    }

    @Test("A folder, a link, or nothing at all under a screenshot's name is left alone")
    func notFiles() {
        for status in [Self.status(.folder), Self.status(.link), Self.status(.other), nil] {
            #expect(verdict("Screenshot.png", status: status, marked: true) == .ignored(.notAFile))
        }
    }

    @Test("The mark is looked for only when nothing else has decided")
    func markIsAskedLast() {
        let asked = Mutex(0)
        let ask = {
            asked.withLock { $0 += 1 }
            return true
        }
        let filter = ScreenshotFilter()
        _ = filter.verdict(name: ".Holiday.png", status: Self.status(), hasScreenCaptureMark: ask)
        _ = filter.verdict(name: "Holiday.tmp", status: Self.status(), hasScreenCaptureMark: ask)
        _ = filter.verdict(name: "Holiday.pdf", status: Self.status(), hasScreenCaptureMark: ask)
        _ = filter.verdict(name: "Holiday.png", status: Self.status(.folder), hasScreenCaptureMark: ask)
        _ = filter.verdict(name: "Screenshot.png", status: Self.status(), hasScreenCaptureMark: ask)
        _ = ScreenshotFilter(acceptsAnyName: true).verdict(
            name: "Holiday.png",
            status: Self.status(),
            hasScreenCaptureMark: ask
        )
        #expect(asked.withLock { $0 } == 0)

        #expect(filter.verdict(name: "Holiday.png", status: Self.status(), hasScreenCaptureMark: ask) == .candidate)
        #expect(asked.withLock { $0 } == 1)
    }

    @Test("A real file with the mark, in a real folder, is found by the system's check")
    func realMark() {
        let scratch = Scratch()
        let file = scratch.file("Holiday.png")
        let files = FileSystem.system
        #expect(
            ScreenshotFilter().verdict(name: "Holiday.png", status: files.status(file)) {
                files.hasScreenCaptureMark(file)
            } == .ignored(.notAScreenshot)
        )
        #expect(setxattr(file, FileSystem.screenCaptureAttribute, "1", 1, 0, 0) == 0)
        #expect(
            ScreenshotFilter().verdict(name: "Holiday.png", status: files.status(file)) {
                files.hasScreenCaptureMark(file)
            } == .candidate
        )
    }
}
