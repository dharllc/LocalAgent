import Darwin
import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("The system's file operations")
struct FileSystemTests {
    let scratch = Scratch()
    let files = FileSystem.system

    @Test("A path's status says what it is, which file it is, and how large and how recent")
    func status() throws {
        let made = Date(timeIntervalSince1970: 1_700_000_000)
        let file = scratch.file("picture.png", Data([1, 2, 3, 4, 5]), created: made)
        let folder = scratch.folder("Folder")
        let link = scratch.path + "/link.png"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: file)

        let status = try #require(files.status(file))
        #expect(status.kind == .file)
        #expect(status.size == 5)
        #expect(status.created == made)
        #expect(status.modified > 1_700_000_000 * 1_000_000_000)
        #expect(status.identity == "\(status.device):\(status.inode)")
        #expect(files.status(folder)?.kind == .folder)
        // A link is a link, whatever it points to.
        #expect(files.status(link)?.kind == .link)
        #expect(files.status("/dev/null")?.kind == .other)
        #expect(files.status(scratch.path + "/missing.png") == nil)
    }

    @Test("A rename keeps a file's identity, and a new file has another")
    func identity() throws {
        let file = scratch.file("a.png")
        let other = scratch.file("b.png")
        let before = try #require(files.status(file))
        try files.renameExclusive(file, scratch.path + "/c.png")

        #expect(files.status(scratch.path + "/c.png")?.identity == before.identity)
        #expect(files.status(other)?.identity != before.identity)
    }

    @Test("A folder's names are listed, and a folder that is not there is an error")
    func children() throws {
        scratch.file("one.png")
        scratch.folder("two")

        #expect(try files.children(scratch.path).sorted() == ["one.png", "two"])
        #expect(throws: (any Error).self) { try files.children(scratch.path + "/missing") }
    }

    @Test("The mark macOS puts on a screenshot is seen")
    func screenCaptureMark() {
        let marked = scratch.file("marked.png")
        let plain = scratch.file("plain.png")
        #expect(FileSystem.screenCaptureAttribute == "com.apple.metadata:kMDItemIsScreenCapture")
        #expect(setxattr(marked, FileSystem.screenCaptureAttribute, "1", 1, 0, 0) == 0)

        #expect(files.hasScreenCaptureMark(marked))
        #expect(!files.hasScreenCaptureMark(plain))
        #expect(!files.hasScreenCaptureMark(scratch.path + "/missing.png"))
    }

    @Test("A file is read whole within the limit, and one byte past it when it is longer")
    func read() throws {
        let file = scratch.file("ten.bin", Data(0..<10))
        let empty = scratch.file("empty.bin", Data())

        #expect(try files.read(file, 100) == Data(0..<10))
        #expect(try files.read(file, 10) == Data(0..<10))
        #expect(try files.read(file, 4) == Data(0..<5))
        #expect(try files.read(empty, 4) == Data())
        #expect(throws: (any Error).self) { try files.read(scratch.path + "/missing.bin", 4) }
    }

    @Test("A folder is made with the folders above it, and one that is there is left alone")
    func createFolder() throws {
        let folder = scratch.path + "/a/b/c"
        try files.createFolder(folder)
        scratch.file("a/b/c/kept.png")
        try files.createFolder(folder)

        #expect(files.status(folder)?.kind == .folder)
        #expect(scratch.exists("a/b/c/kept.png"))
    }

    @Test("A rename never replaces: a name that is taken is refused, and both files stay")
    func renameExclusive() throws {
        let source = scratch.file("source.png", Data([1]))
        let taken = scratch.file("taken.png", Data([2]))

        let refusal = #expect(throws: (any Error).self) { try files.renameExclusive(source, taken) }
        #expect(FileSystem.code(of: try #require(refusal)) == .EEXIST)
        #expect(scratch.data("source.png") == Data([1]))
        #expect(scratch.data("taken.png") == Data([2]))

        let missing = #expect(throws: (any Error).self) {
            try files.renameExclusive(scratch.path + "/missing.png", scratch.path + "/free.png")
        }
        #expect(FileSystem.code(of: try #require(missing)) == .ENOENT)

        try files.renameExclusive(source, scratch.path + "/free.png")
        #expect(!scratch.exists("source.png"))
        #expect(scratch.data("free.png") == Data([1]))
    }

    @Test("Files are copied, compared, replaced in one step and removed")
    func copyCompareWriteRemove() throws {
        let source = scratch.file("source.png", Data([1, 2, 3]))
        let copy = scratch.path + "/copy.png"
        try files.copy(source, copy)

        #expect(files.sameContents(source, copy))
        try files.write(Data([9]), copy)
        #expect(scratch.data("copy.png") == Data([9]))
        #expect(!files.sameContents(source, copy))
        #expect(!files.sameContents(source, scratch.path + "/missing.png"))

        try files.remove(copy)
        #expect(!scratch.exists("copy.png"))
        #expect(throws: (any Error).self) { try files.remove(copy) }
    }

    @Test("An error's system number is read from the error itself or from the one Foundation wrapped")
    func errorCodes() throws {
        #expect(FileSystem.code(of: POSIXError(.EXDEV)) == .EXDEV)
        #expect(FileSystem.code(of: NSError(domain: NSPOSIXErrorDomain, code: Int(EEXIST))) == .EEXIST)
        #expect(FileSystem.code(of: Boom()) == nil)
        #expect(FileSystem.code(of: CocoaError(.fileNoSuchFile)) == nil)

        // What Foundation throws for a folder that may not be read wraps the system's error.
        let locked = scratch.folder("locked")
        chmod(locked, 0)
        defer { chmod(locked, 0o755) }
        let refusal = try #require(#expect(throws: (any Error).self) { try files.children(locked) })
        #expect(FileSystem.code(of: refusal) == .EACCES)
        #expect(FileSystem.isPermission(refusal))
    }

    @Test("Only a refusal by the system counts as one of permission")
    func permission() {
        #expect(FileSystem.isPermission(POSIXError(.EPERM)))
        #expect(FileSystem.isPermission(POSIXError(.EACCES)))
        #expect(!FileSystem.isPermission(POSIXError(.ENOENT)))
        #expect(!FileSystem.isPermission(Boom()))
    }
}
