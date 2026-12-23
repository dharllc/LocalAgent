import AppCore
import Foundation
import Testing

@testable import AppUI

/// A file that is not what it said it was by the time it is read. The reader opens a file
/// once, asks the open file its size and reads at most the limit and one byte more, so
/// what it holds in memory cannot pass the limit whatever the file does meanwhile.
/// See docs/spec/attachments.md, "Limits".
@Suite("AttachmentReader: a file that changes while it is read", .hangBackstop)
struct AttachmentBoundedReadTests {
    /// A stand-in for a file: it says it is `reportedSize` bytes, and holds `content`.
    final class FakeFile: @unchecked Sendable {
        let reportedSize: Int
        let content: Data
        var lookKind: AttachmentFileAccess.Kind? = .file
        var openKind: AttachmentFileAccess.Kind? = .file
        var opens = true
        var failsReading = false
        /// How many bytes more than asked for a read hands back.
        var overdelivery = 0
        /// How many times the open file says what it is before it stops answering.
        var statusAnswers = Int.max

        private(set) var position = 0
        /// What each read was asked for.
        private(set) var requests: [Int] = []
        private(set) var opened = 0
        private(set) var closed = 0
        /// Every byte handed to the reader.
        private(set) var delivered = 0

        init(reportedSize: Int, content: Data) {
            self.reportedSize = reportedSize
            self.content = content
        }

        var access: AttachmentFileAccess {
            AttachmentFileAccess(
                kind: { _ in self.lookKind },
                open: { _ in
                    guard self.opens else { return nil }
                    self.opened += 1
                    return AttachmentFileAccess.Handle(
                        status: {
                            guard self.statusAnswers > 0 else { return nil }
                            self.statusAnswers -= 1
                            return self.openKind.map { ($0, self.reportedSize) }
                        },
                        read: { count in
                            self.requests.append(count)
                            guard !self.failsReading else { return nil }
                            let end = min(self.content.count, self.position + count + self.overdelivery)
                            let chunk = self.content.subdata(in: self.position..<end)
                            self.position = end
                            self.delivered += chunk.count
                            return chunk
                        },
                        close: { self.closed += 1 }
                    )
                }
            )
        }
    }

    private static let limits = AttachmentLimits(maxFileBytes: 100, maxTextBytes: 40, maxAttachmentsPerMessage: 10)

    private func read(
        _ file: FakeFile,
        name: String = "notes.txt",
        limits: AttachmentLimits = AttachmentBoundedReadTests.limits
    ) -> Result<Attachment, AttachmentRefusal> {
        AttachmentReader(limits: limits, files: file.access).attachment(from: URL(filePath: "/nowhere/\(name)"))
    }

    @Test("A file that grew after its size was asked is refused, and no more than the limit and one byte was read")
    func fileThatGrew() {
        // It said 60 bytes, which is within the limit of 100, and holds 5,000.
        let file = FakeFile(reportedSize: 60, content: Data(repeating: UInt8(ascii: "a"), count: 5_000))

        let result = read(file)

        #expect(result == .failure(.tooLarge(name: "notes.txt", bytes: 101, limit: 100)))
        #expect(file.requests.reduce(0, +) <= 101, "Never asked for more than the limit and one byte")
        #expect(file.delivered == 101)
        #expect(file.opened == 1 && file.closed == 1, "One opening, closed again")

        // The size in the refusal is the larger of what was read and what the file says now;
        // a file that can no longer be asked is as large as what was read.
        let silent = FakeFile(reportedSize: 60, content: Data(repeating: UInt8(ascii: "a"), count: 5_000))
        silent.statusAnswers = 1
        #expect(read(silent) == .failure(.tooLarge(name: "notes.txt", bytes: 101, limit: 100)))
    }

    @Test(
        "The PDF and image routes are bounded by the same read: neither is handed the file's address",
        arguments: ["report.pdf", "photo.png", "notes.txt", "noextension"]
    )
    func everyRouteIsBounded(name: String) {
        var content = Data("%PDF-1.7\n".utf8)
        content.append(Data(repeating: UInt8(ascii: "x"), count: 10_000))
        let file = FakeFile(reportedSize: 100, content: content)

        #expect(read(file, name: name) == .failure(.tooLarge(name: name, bytes: 101, limit: 100)))
        #expect(file.delivered == 101)
        #expect(file.closed == 1)
    }

    @Test("What was read is what is checked: the kind, the text limit and the size are those of the bytes read")
    func whatWasReadIsWhatIsChecked() throws {
        // It said 5 bytes and holds 30 of text: within both limits, and taken as 30.
        let text = String(repeating: "é", count: 15)
        let grown = FakeFile(reportedSize: 5, content: Data(text.utf8))
        let attachment = try read(grown).get()
        #expect(attachment.kind == .text)
        #expect(attachment.text == text)
        #expect(attachment.byteCount == 30, "The size is that of what was read, not what the file said")

        // It said 5 bytes and holds 60 of text: the text limit is applied to the 60.
        let long = FakeFile(reportedSize: 5, content: Data(String(repeating: "b", count: 60).utf8))
        #expect(read(long) == .failure(.textTooLong(name: "notes.txt", bytes: 60, limit: 40)))

        // It said 50 bytes and holds none: empty.
        let emptied = FakeFile(reportedSize: 50, content: Data())
        #expect(read(emptied) == .failure(.empty(name: "notes.txt")))

        // It said 50 bytes of text and holds bytes that are not text.
        let swapped = FakeFile(reportedSize: 50, content: Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00]))
        #expect(read(swapped) == .failure(.notText(name: "notes.txt")))

        // A PDF's text is extracted from the bytes read, whatever size the file said.
        let pdf = ScratchFiles.pdf(pages: ["Read from memory"])
        let limits = AttachmentLimits(maxFileBytes: pdf.count, maxTextBytes: 1_000, maxAttachmentsPerMessage: 10)
        let document = FakeFile(reportedSize: 1, content: pdf)
        let read = try read(document, name: "report.pdf", limits: limits).get()
        #expect(read.kind == .pdf && read.text == "Read from memory" && read.byteCount == pdf.count)

        // Exactly at the limit is taken; one byte over is not.
        let hundred = AttachmentLimits(maxFileBytes: 100, maxTextBytes: 1_000, maxAttachmentsPerMessage: 10)
        let atLimit = FakeFile(reportedSize: 1, content: Data(repeating: UInt8(ascii: "a"), count: 100))
        #expect(try self.read(atLimit, limits: hundred).get().byteCount == 100)
        let over = FakeFile(reportedSize: 1, content: Data(repeating: UInt8(ascii: "a"), count: 101))
        #expect(self.read(over, limits: hundred) == .failure(.tooLarge(name: "notes.txt", bytes: 101, limit: 100)))
    }

    @Test("An image is decoded from the bytes read, and one that grew past the limit is never decoded")
    func imageRoute() throws {
        let picture = TestImage.file(.png)
        let limits = AttachmentLimits(maxFileBytes: picture.count, maxTextBytes: 40, maxAttachmentsPerMessage: 10)
        let image = FakeFile(reportedSize: 1, content: picture)
        #expect(try read(image, name: "photo.png", limits: limits).get().kind == .image)

        let tight = AttachmentLimits(maxFileBytes: picture.count - 1, maxTextBytes: 40, maxAttachmentsPerMessage: 10)
        let grown = FakeFile(reportedSize: 1, content: picture)
        #expect(
            read(grown, name: "photo.png", limits: tight)
                == .failure(.tooLarge(name: "photo.png", bytes: picture.count, limit: picture.count - 1))
        )
    }

    @Test("A file that says it is too large is not read at all")
    func tooLargeIsNotRead() {
        let file = FakeFile(reportedSize: 101, content: Data(repeating: 1, count: 101))
        #expect(read(file) == .failure(.tooLarge(name: "notes.txt", bytes: 101, limit: 100)))
        #expect(file.requests.isEmpty)
        #expect(file.closed == 1)
    }

    @Test("A file that hands back more than it was asked for is cut to what was asked")
    func overdelivery() throws {
        let file = FakeFile(reportedSize: 10, content: Data(repeating: UInt8(ascii: "a"), count: 5_000))
        file.overdelivery = 1_000
        let handle = try #require(file.access.open("/nowhere/notes.txt"))
        #expect(AttachmentReader.bytes(of: handle, limit: 100)?.count == 101)

        let again = FakeFile(reportedSize: 10, content: Data(repeating: UInt8(ascii: "a"), count: 5_000))
        again.overdelivery = 1_000
        #expect(read(again) == .failure(.tooLarge(name: "notes.txt", bytes: 101, limit: 100)))
    }

    @Test("A large file is read a chunk at a time, and never asked for more than is still wanted")
    func chunks() throws {
        let chunk = AttachmentReader.readChunkBytes
        let size = chunk * 2 + 500
        let content = Data(repeating: UInt8(ascii: "a"), count: size)
        let limits = AttachmentLimits(maxFileBytes: chunk * 3, maxTextBytes: chunk * 3, maxAttachmentsPerMessage: 10)

        let file = FakeFile(reportedSize: size, content: content)
        #expect(try read(file, limits: limits).get().byteCount == size)
        // Two whole chunks, the rest, and the read that finds the end.
        #expect(file.requests == [chunk, chunk, chunk, chunk - 500 + 1])

        // With a limit inside the second chunk, the last request is what is left to the
        // limit and one byte.
        let tight = AttachmentLimits(maxFileBytes: chunk + 10, maxTextBytes: chunk * 3, maxAttachmentsPerMessage: 10)
        let grown = FakeFile(reportedSize: 10, content: content)
        #expect(
            read(grown, limits: tight) == .failure(.tooLarge(name: "notes.txt", bytes: chunk + 11, limit: chunk + 10))
        )
        #expect(grown.requests == [chunk, 11])
        #expect(grown.delivered == chunk + 11)
    }

    @Test("A file that cannot be opened, asked or read is unreadable, and is closed if it was opened")
    func failures() {
        func file() -> FakeFile { FakeFile(reportedSize: 5, content: Data("hello".utf8)) }
        let unreadable = Result<Attachment, AttachmentRefusal>.failure(.unreadable(name: "notes.txt"))

        let missing = file()
        missing.lookKind = nil
        #expect(read(missing) == unreadable)
        #expect(missing.opened == 0, "Nothing is opened that is not there")

        let pipe = file()
        pipe.lookKind = .other
        #expect(read(pipe) == unreadable)
        #expect(pipe.opened == 0, "A pipe or a device is never opened")

        let folder = file()
        folder.lookKind = .folder
        #expect(read(folder) == .failure(.folder(name: "notes.txt")))
        #expect(folder.opened == 0)

        let refused = file()
        refused.opens = false
        #expect(read(refused) == unreadable)

        // What the path leads to changed between the look and the opening: the open file
        // is what counts.
        for kind in [AttachmentFileAccess.Kind.other, .folder, nil] {
            let replaced = file()
            replaced.openKind = kind
            #expect(read(replaced) == unreadable)
            #expect(replaced.requests.isEmpty, "Nothing is read from what is not a file")
            #expect(replaced.opened == 1 && replaced.closed == 1)
        }

        let failing = file()
        failing.failsReading = true
        #expect(read(failing) == unreadable)
        #expect(failing.closed == 1)
    }

    @Test("The file system: one opening, asked for what it is, and read no further than asked")
    func system() throws {
        let files = try ScratchFiles()
        let system = AttachmentFileAccess.system
        let url = try files.write("notes.txt", "0123456789")

        #expect(system.kind(url.path) == .file)
        #expect(system.kind(files.path) == .folder)
        #expect(system.kind("/dev/null") == .other)
        #expect(system.kind(files.url("missing.txt").path) == nil)
        #expect(system.open(files.url("missing.txt").path) == nil)

        let file = try #require(system.open(url.path))
        #expect(file.status()?.kind == .file)
        #expect(file.status()?.size == 10)
        #expect(file.read(4) == Data("0123".utf8))
        #expect(file.read(100) == Data("456789".utf8))
        #expect(file.read(100) == Data(), "Nothing after the end")
        file.close()
        #expect(file.status() == nil, "A closed file cannot be asked")

        // A folder can be opened and cannot be read.
        let folder = try #require(system.open(files.path))
        #expect(folder.status()?.kind == .folder)
        #expect(folder.read(10) == nil)
        folder.close()

        // A pipe that took a file's place is opened without waiting for a writer, and
        // says what it is.
        let pipePath = files.url("pipe.txt").path
        #expect(mkfifo(pipePath, 0o600) == 0)
        let pipe = try #require(system.open(pipePath))
        #expect(pipe.status()?.kind == .other)
        pipe.close()
    }

    @Test("A real file that is appended to after its size was asked is refused, not read whole")
    func realFileThatGrows() throws {
        let files = try ScratchFiles()
        let url = try files.write("growing.log", String(repeating: "a", count: 60))
        let delivered = Counter()
        // The file system, with one difference: the first time the open file is asked its
        // size, 5,000 bytes are appended to it, as a program writing a log would.
        let system = AttachmentFileAccess.system
        let growing = AttachmentFileAccess(
            kind: system.kind,
            open: { path in
                guard let file = system.open(path) else { return nil }
                var hasGrown = false
                return AttachmentFileAccess.Handle(
                    status: {
                        let status = file.status()
                        if !hasGrown, let writer = FileHandle(forWritingAtPath: path) {
                            hasGrown = true
                            _ = try? writer.seekToEnd()
                            try? writer.write(contentsOf: Data(repeating: UInt8(ascii: "b"), count: 5_000))
                            try? writer.close()
                        }
                        return status
                    },
                    read: { count in
                        let chunk = file.read(count)
                        delivered.add(chunk?.count ?? 0)
                        return chunk
                    },
                    close: file.close
                )
            }
        )
        let reader = AttachmentReader(limits: Self.limits, files: growing)

        // The refusal gives the size the file has by now.
        #expect(reader.attachment(from: url) == .failure(.tooLarge(name: "growing.log", bytes: 5_060, limit: 100)))
        #expect(delivered.value == 101, "The limit and one byte, of the 5,060 the file holds")
        #expect(try Data(contentsOf: url).count == 5_060)
    }

    final class Counter: @unchecked Sendable {
        private(set) var value = 0
        func add(_ count: Int) { value += count }
    }
}
