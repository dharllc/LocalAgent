import AppCore
import Foundation
import Testing

@testable import AppUI

/// Reading a file into an attachment: what is taken, and every reason a file is refused.
/// See docs/spec/attachments.md, "Attaching".
@Suite("AttachmentReader", .hangBackstop)
struct AttachmentReaderTests {
    let files: ScratchFiles
    let reader = AttachmentReader()

    init() throws {
        files = try ScratchFiles()
    }

    private func read(_ url: URL, limits: AttachmentLimits = .standard) -> Result<Attachment, AttachmentRefusal> {
        AttachmentReader(limits: limits).attachment(from: url)
    }

    private func refusal(_ url: URL, limits: AttachmentLimits = .standard) -> AttachmentRefusal? {
        if case .failure(let refusal) = read(url, limits: limits) { refusal } else { nil }
    }

    // MARK: Text files

    @Test("A text file is its name, its text and its size, and nothing of where it was")
    func textFile() throws {
        let text = "# Notes\n\nremember the milk\n\tand the eggs 🙂\n"
        let url = try files.write("notes.md", text)

        let attachment = try read(url).get()

        #expect(attachment.kind == .text)
        #expect(attachment.fileName == "notes.md")
        #expect(attachment.text == text)
        #expect(attachment.byteCount == text.utf8.count)
        #expect(attachment.data == nil)
        #expect(attachment.mediaType == nil)
        // No field holds the folder the file was in.
        let dump =
            String(describing: attachment) + String(decoding: try JSONEncoder().encode(attachment), as: UTF8.self)
        #expect(!dump.contains(files.folder.lastPathComponent))
        #expect(!dump.contains(files.path))
    }

    @Test(
        "Any file that is text is taken, whatever it is called",
        arguments: [
            "main.swift", "data.csv", "config.json", "server.log", "Makefile", "README", ".gitignore", "page.html",
            "letter.rtf", "weird.xyz", "drawing.svg", "script.sh", "名前.txt", "a b \"c\".txt",
        ]
    )
    func anyTextFile(name: String) throws {
        let url = try files.write(name, "line one\nline two\n")

        let attachment = try read(url).get()

        #expect(attachment.kind == .text)
        #expect(attachment.fileName == name)
        #expect(attachment.text == "line one\nline two\n")
    }

    @Test("The text is kept as it is: line endings, tabs and trailing spaces")
    func textIsNotNormalized() throws {
        let text = "one\r\ntwo\rthree \n\n\n"
        #expect(try read(try files.write("mixed.txt", text)).get().text == text)
    }

    @Test("A byte-order mark is not part of the text; UTF-16 that carries one is read")
    func encodings() throws {
        let text = "naïve café ☕\nsecond line\n"
        let withMark = Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        #expect(try read(try files.write("bom.txt", data: withMark)).get().text == text)
        #expect(try read(try files.write("bom.txt", data: withMark)).get().byteCount == withMark.count)

        let little = Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!
        let big = Data([0xFE, 0xFF]) + text.data(using: .utf16BigEndian)!
        #expect(try read(try files.write("little.txt", data: little)).get().text == text)
        #expect(try read(try files.write("big.txt", data: big)).get().text == text)
        #expect(try read(try files.write("big.txt", data: big)).get().kind == .text)
    }

    @Test("Bytes that are not text are refused as not text")
    func notText() throws {
        // A zero byte, bytes that are not UTF-8, UTF-16 with no mark, and a zero character
        // in UTF-16 that has one.
        let binaries: [(String, Data)] = [
            ("archive.zip", Data([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00, 0x08, 0x00])),
            ("latin1.txt", Data([0x63, 0x61, 0x66, 0xE9])),
            ("zero.txt", Data("valid text\u{0}with a zero byte".utf8)),
            ("late-zero.txt", Data((String(repeating: "x", count: 20_000) + "\u{0}").utf8)),
            ("unmarked.txt", "plain".data(using: .utf16LittleEndian)!),
            ("utf32.txt", Data([0xFF, 0xFE, 0x00, 0x00, 0x41, 0x00, 0x00, 0x00])),
            ("document.docx", Data([0x50, 0x4B, 0x03, 0x04, 0xFF, 0xFE])),
            ("noextension", Data([0xCA, 0xFE, 0xBA, 0xBE])),
        ]
        for (name, data) in binaries {
            let url = try files.write(name, data: data)
            #expect(refusal(url) == .notText(name: name), "\(name)")
        }
        #expect(
            AttachmentRefusal.notText(name: "archive.zip").userMessage.contains("not a text file, a PDF or an image")
        )
    }

    // MARK: PDFs

    @Test("A PDF's text is extracted, page by page")
    func pdfWithText() throws {
        let url = try files.writePDF("report.pdf", pages: ["Quarterly report\nSales rose by a tenth.", "Second page"])

        let attachment = try read(url).get()

        #expect(attachment.kind == .pdf)
        #expect(attachment.fileName == "report.pdf")
        #expect(attachment.text == "Quarterly report\nSales rose by a tenth.\n\nSecond page")
        #expect(attachment.byteCount == (try Data(contentsOf: url)).count)
        // The PDF's own bytes are not kept: only its text is.
        #expect(attachment.data == nil)
        #expect(attachment.mediaType == nil)
    }

    @Test("A PDF is known by how it begins, whatever it is called, and so is a file only called one")
    func pdfByContentOrName() throws {
        let data = ScratchFiles.pdf(pages: ["Hidden in plain sight"])
        let disguised = try read(try files.write("paper.txt", data: data)).get()
        #expect(disguised.kind == .pdf)
        #expect(disguised.text == "Hidden in plain sight")
        #expect(try read(try files.write("paper", data: data)).get().kind == .pdf)

        // Text that is only called a PDF cannot be opened as one.
        #expect(refusal(try files.write("fake.pdf", "just some text")) == .unreadablePDF(name: "fake.pdf"))
    }

    @Test("A PDF with no text, which is what a scan is, is refused with that reason")
    func pdfWithoutText() throws {
        let url = try files.writePDF("scan.pdf", pages: ["", ""])

        #expect(refusal(url) == .pdfWithoutText(name: "scan.pdf"))
        #expect(AttachmentRefusal.pdfWithoutText(name: "scan.pdf").userMessage.contains("It may be a scan"))
        // One page with text among scanned ones is enough.
        let mixed = try files.writePDF("mixed.pdf", pages: ["", "Only this page has text", ""])
        #expect(try read(mixed).get().text == "Only this page has text")
    }

    @Test("A PDF that cannot be opened is refused: damaged, or protected by a password")
    func unreadablePDF() throws {
        let damaged = try files.write("damaged.pdf", data: Data("%PDF-1.7\n".utf8) + Data([0xFF, 0x00, 0x12, 0x80]))
        #expect(refusal(damaged) == .unreadablePDF(name: "damaged.pdf"))

        let locked = try files.write("locked.pdf", data: try ScratchFiles.lockedPDF(pages: ["A secret"]))
        #expect(refusal(locked) == .unreadablePDF(name: "locked.pdf"))
    }

    // MARK: What is refused before it is read

    @Test("A file named as an image whose bytes are not one is refused as an image that cannot be opened")
    func imageInNameOnly() throws {
        for name in ["photo.png", "photo.JPG", "scan.heic", "anim.gif", "picture.tiff", "shot.webp"] {
            let url = try files.write(name, data: Data(repeating: 0x89, count: 64))
            #expect(refusal(url) == .unreadableImage(name: name), "\(name)")
        }
        // Not read as text either, though the bytes would pass for it: the name says image.
        #expect(refusal(try files.write("words.png", "just words")) == .unreadableImage(name: "words.png"))
        // The size limit and the empty check come first, as for any file.
        let limits = AttachmentLimits(maxFileBytes: 4, maxTextBytes: 4, maxAttachmentsPerMessage: 1)
        let large = try files.write("large.png", data: Data(repeating: 0x89, count: 64))
        #expect(refusal(large, limits: limits) == .tooLarge(name: "large.png", bytes: 64, limit: 4))
        #expect(refusal(try files.write("empty.png", data: Data())) == .empty(name: "empty.png"))
    }

    @Test("A folder is refused, a package included")
    func folder() throws {
        #expect(refusal(files.folder) == .folder(name: files.folder.lastPathComponent))
        let package = files.folder.appending(path: "Notes.rtfd", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        #expect(refusal(package) == .folder(name: "Notes.rtfd"))
    }

    @Test("A file that is missing, not permitted, or not a regular file is unreadable")
    func unreadable() throws {
        #expect(refusal(files.url("missing.txt")) == .unreadable(name: "missing.txt"))

        let forbidden = try files.write("forbidden.txt", "no entry")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: forbidden.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: forbidden.path) }
        #expect(refusal(forbidden) == .unreadable(name: "forbidden.txt"))

        // A device is never opened: reading one could block for ever.
        #expect(refusal(URL(filePath: "/dev/null")) == .unreadable(name: "null"))
        let pipe = files.url("pipe.txt")
        #expect(mkfifo(pipe.path, 0o600) == 0)
        #expect(refusal(pipe) == .unreadable(name: "pipe.txt"))
    }

    @Test("An address that is not a file's is refused without being asked for anything")
    func notAFile() throws {
        for address in ["https://example.com/notes.txt", "http://127.0.0.1:1/x.txt", "ftp://example.com/a", "data:,hi"]
        {
            #expect(refusal(try #require(URL(string: address))) == .notAFile, "\(address)")
        }
    }

    @Test("An empty file is refused")
    func empty() throws {
        #expect(refusal(try files.write("empty.txt", "")) == .empty(name: "empty.txt"))
        #expect(refusal(try files.write("empty.pdf", "")) == .empty(name: "empty.pdf"))
    }

    @Test("A symbolic link is followed, and the attachment is named for the link")
    func symbolicLink() throws {
        let target = try files.write("target.txt", "through the link")
        let link = files.url("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let attachment = try read(link).get()

        #expect(attachment.fileName == "link.txt")
        #expect(attachment.text == "through the link")
    }

    // MARK: Limits

    @Test("A file larger than the limit is not read; one at the limit is")
    func fileSizeLimit() throws {
        let limits = AttachmentLimits(maxFileBytes: 100, maxTextBytes: 1_000, maxAttachmentsPerMessage: 10)
        let atLimit = try files.write("at.txt", String(repeating: "a", count: 100))
        let over = try files.write("over.txt", String(repeating: "a", count: 101))

        #expect(try read(atLimit, limits: limits).get().byteCount == 100)
        #expect(refusal(over, limits: limits) == .tooLarge(name: "over.txt", bytes: 101, limit: 100))
        // The size is checked before the content: a large binary is "too large", not "not text".
        let binary = try files.write("big.bin", data: Data(repeating: 0, count: 500))
        #expect(refusal(binary, limits: limits) == .tooLarge(name: "big.bin", bytes: 500, limit: 100))
    }

    @Test("Text longer than the limit is refused, for a text file and for a PDF's extracted text")
    func textLengthLimit() throws {
        let limits = AttachmentLimits(maxFileBytes: 1_000_000, maxTextBytes: 20, maxAttachmentsPerMessage: 10)
        let atLimit = try files.write("at.txt", String(repeating: "é", count: 10))
        let over = try files.write("over.txt", String(repeating: "é", count: 10) + "!")
        #expect(try read(atLimit, limits: limits).get().text.utf8.count == 20)
        #expect(refusal(over, limits: limits) == .textTooLong(name: "over.txt", bytes: 21, limit: 20))

        // A PDF is far larger than its text, so it is the text that is measured.
        let short = try files.writePDF("short.pdf", pages: ["Twenty bytes of text"])
        let long = try files.writePDF("long.pdf", pages: ["Twenty bytes of text", "and a second page"])
        #expect(try read(short, limits: limits).get().text == "Twenty bytes of text")
        #expect(try Data(contentsOf: short).count > 20)
        // No size is given for a PDF: its pages stop being read once the limit is passed.
        #expect(refusal(long, limits: limits) == .textTooLong(name: "long.pdf", bytes: nil, limit: 20))
        // In UTF-16 the file is twice its text: the text is what counts.
        let wide = Data([0xFF, 0xFE]) + String(repeating: "a", count: 15).data(using: .utf16LittleEndian)!
        #expect(try read(try files.write("wide.txt", data: wide), limits: limits).get().text.count == 15)
    }

    // MARK: A PDF of very many pages

    /// How many pages of `pageBytes` of text each, with an empty line between them, it
    /// takes to pass `limit`.
    private func pagesToPass(_ limit: Int, pageBytes: Int) -> Int {
        (limit + 2) / (pageBytes + 2) + 1
    }

    @Test("A PDF's pages stop being read at the one that passes the text limit")
    func pdfStopsAtTheLimit() throws {
        // 10,000 pages in a file of 1.4 MB, holding 7.5 MB of text between them. Read
        // whole, as it used to be, that took twelve seconds and 1.4 GB.
        let data = ScratchFiles.manyPagePDF(pages: 10_000)
        #expect(data.count < 1_500_000)
        guard case .text(let page) = AttachmentReader.pdfText(in: ScratchFiles.manyPagePDF(pages: 1), limit: .max)
        else {
            Issue.record("One page could not be read")
            return
        }
        #expect(page.hasPrefix("Line 0 of filler text") && page.utf8.count > 700)

        // With a small limit: exactly the pages it takes to pass it were looked at, and
        // not one of the 9,986 after them.
        var pagesAsked = 0
        let small = AttachmentReader.pdfText(in: data, limit: 10_000) {
            pagesAsked += 1
            return false
        }
        let expected = pagesToPass(10_000, pageBytes: page.utf8.count)
        #expect(small == .tooLong(pagesRead: expected))
        #expect(pagesAsked == expected)
        #expect(expected == 14)

        // At the limit the app uses: a megabyte of text and one page more, about an
        // eighth of the document. The refusal gives no size, because none was measured.
        let standard = AttachmentReader.pdfText(in: data, limit: AttachmentLimits.standard.maxTextBytes)
        let pages = pagesToPass(1_000_000, pageBytes: page.utf8.count)
        #expect(standard == .tooLong(pagesRead: pages))
        #expect(pages < 1_400)
        #expect(pages > AttachmentReader.pagesPerOpening, "The document was opened more than once on the way")
        let url = try files.write("manual.pdf", data: data)
        let limits = AttachmentLimits(maxFileBytes: 50_000_000, maxTextBytes: 10_000, maxAttachmentsPerMessage: 10)
        #expect(refusal(url, limits: limits) == .textTooLong(name: "manual.pdf", bytes: nil, limit: 10_000))
        #expect(
            AttachmentRefusal.textTooLong(name: "manual.pdf", bytes: nil, limit: 1_000_000).userMessage
                == "manual.pdf has too much text to attach (the limit is \(Int64(1_000_000).formatted(.byteCount(style: .file))))."
        )
    }

    @Test("Text that fits is the same however many pages are read from one opening of the document")
    func pdfOpenedInParts() throws {
        let pages = ["One", "", "Three\nwith two lines", "Four", "", "Six", "Seven"]
        let data = ScratchFiles.pdf(pages: pages)
        let whole = AttachmentReader.pdfText(in: data, limit: 1_000)
        #expect(whole == .text("One\n\nThree\nwith two lines\n\nFour\n\nSix\n\nSeven"))
        for count in [1, 2, 3, 7, 100] {
            #expect(AttachmentReader.pdfText(in: data, limit: 1_000, pagesPerOpening: count) == whole)
        }
        // Text exactly at the limit is taken. With a limit one byte under it, reading stops
        // at the page that passes it, which is the fourth.
        let first = "One\n\nThree\nwith two lines\n\nFour"
        let four = ScratchFiles.pdf(pages: Array(pages.prefix(4)))
        #expect(AttachmentReader.pdfText(in: four, limit: first.utf8.count, pagesPerOpening: 2) == .text(first))
        #expect(
            AttachmentReader.pdfText(in: data, limit: first.utf8.count - 1, pagesPerOpening: 2)
                == .tooLong(pagesRead: 4)
        )
        // Pages without text count for nothing, and a scan is all such pages.
        #expect(AttachmentReader.pdfText(in: ScratchFiles.pdf(pages: ["", ""]), limit: 0) == .text(""))
        #expect(AttachmentReader.pdfText(in: Data("%PDF-1.7\n".utf8), limit: 1_000) == .unreadable)
        #expect(
            AttachmentReader.pdfText(in: try ScratchFiles.lockedPDF(pages: ["A secret"]), limit: 1_000) == .unreadable
        )
    }

    @Test("Reading a PDF can be cancelled between pages")
    func pdfCancelled() async throws {
        let data = ScratchFiles.manyPagePDF(pages: 2_000, lines: 1)
        var pagesAsked = 0
        let result = AttachmentReader.pdfText(in: data, limit: 1_000_000) {
            pagesAsked += 1
            return pagesAsked > 3
        }
        #expect(result == .cancelled)
        #expect(pagesAsked == 4, "Three pages were read, and the fourth was not begun")

        // Through the reader a cancelled read is a file that was not read, with no text.
        let url = try files.write("long.pdf", data: data)
        #expect(
            AttachmentReader().attachment(from: url, isCancelled: { true }) == .failure(.unreadable(name: "long.pdf"))
        )
        // And a task that is cancelled is what cancels it.
        let task = Task { () -> Result<Attachment, AttachmentRefusal> in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttachmentReader().read(url)
        }
        #expect(await task.value == .failure(.unreadable(name: "long.pdf")))
    }

    @Test("The standard limits are the documented ones, and a megabyte of text is taken")
    func standardLimits() throws {
        #expect(reader.limits == .standard)
        let text = String(repeating: "0123456789abcde\n", count: 62_500)
        #expect(text.utf8.count == 1_000_000)
        #expect(try read(try files.write("full.log", text)).get().text == text)
        #expect(
            refusal(try files.write("over.log", text + "x"))
                == .textTooLong(name: "over.log", bytes: 1_000_001, limit: 1_000_000)
        )
    }

    // MARK: Leaving nothing behind

    @Test("Reading writes nothing: not beside the file and not in the temporary folder")
    func readingLeavesNoFiles() async throws {
        // The temporary folder is shared with everything else running on the Mac, so the
        // files carry a tag nothing else uses, and what is looked for is anything new in
        // the folder that carries it.
        let names = ["J5T9-notes.txt", "J5T9-report.pdf", "J5T9-scan.pdf", "J5T9-photo.png"]
        try files.write(names[0], "some notes")
        try files.writePDF(names[1], pages: ["A report"])
        try files.writePDF(names[2], pages: [""])
        try files.write(names[3], data: Data([1, 2, 3]))
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: files.path))
        let temporaryBefore = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))

        for name in names {
            _ = await reader.read(files.url(name))
        }

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: files.path)) == before)
        let added = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))
            .subtracting(temporaryBefore)
        #expect(!added.contains { $0.contains("J5T9") })
    }

    @Test("The reader reads off the main actor and gives the same answer")
    func readsAsynchronously() async throws {
        let url = try files.write("notes.txt", "some notes")

        let attachment = try await reader.read(url).get()

        #expect(attachment.fileName == "notes.txt")
        #expect(attachment.text == "some notes")
        #expect(await reader.read(files.url("missing.txt")) == .failure(.unreadable(name: "missing.txt")))
    }
}
