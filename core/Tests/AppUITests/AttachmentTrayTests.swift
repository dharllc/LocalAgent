import AppCore
import AppKit
import Foundation
import Testing

@testable import AppUI

/// The files attached to a message that has not been sent: adding, refusing, removing, and
/// what each chip says. See docs/spec/attachments.md.
@MainActor
@Suite("AttachmentTray", .hangBackstop)
struct AttachmentTrayTests {
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles()
    }

    private func tray(maxAttachments: Int = 10) -> AttachmentTray {
        AttachmentTray(
            limits: AttachmentLimits(
                maxFileBytes: 10_000,
                maxTextBytes: 1_000,
                maxAttachmentsPerMessage: maxAttachments
            )
        )
    }

    // MARK: Adding

    @Test("Files are read when they are added, and kept in the order they were offered")
    func adding() async throws {
        let tray = tray()
        #expect(tray.isEmpty)
        #expect(!tray.isReading)

        tray.add([try files.write("b.txt", "B"), try files.write("a.md", "A")])
        // Reading happens off the main actor: nothing is there yet, and it says so.
        #expect(tray.isReading)
        #expect(tray.isEmpty)
        tray.add([try files.writePDF("c.pdf", pages: ["C"])])
        await tray.settle()

        #expect(!tray.isReading)
        #expect(tray.items.map(\.fileName) == ["b.txt", "a.md", "c.pdf"])
        #expect(tray.items.map(\.text) == ["B", "A", "C"])
        #expect(tray.items.map(\.kind) == [.text, .text, .pdf])
        #expect(tray.notice == nil)
        #expect(Set(tray.items.map(\.id)).count == 3)
    }

    @Test("What is kept is a snapshot: changing or deleting the file afterwards changes nothing")
    func snapshot() async throws {
        let tray = tray()
        let url = try files.write("notes.txt", "as it was")
        tray.add([url])
        await tray.settle()

        try files.write("notes.txt", "changed afterwards")
        #expect(tray.items.map(\.text) == ["as it was"])
        try FileManager.default.removeItem(at: url)
        #expect(tray.items.map(\.text) == ["as it was"])
        // The same file added again is another attachment, read again.
        try files.write("notes.txt", "a new version")
        tray.add([url])
        await tray.settle()
        #expect(tray.items.map(\.text) == ["as it was", "a new version"])
    }

    @Test("Adding nothing changes nothing")
    func addingNothing() async {
        let tray = tray()
        tray.add([])
        #expect(!tray.isReading)
        #expect(tray.readTask == nil)
    }

    // MARK: Refusing

    @Test("A refused file gives its reason and adds nothing; the others are attached")
    func refusing() async throws {
        let tray = tray()
        tray.add([
            try files.write("good.txt", "fine"),
            try files.write("photo.png", data: Data([1, 2, 3])),
            try files.write("also-good.txt", "fine too"),
        ])
        await tray.settle()

        #expect(tray.items.map(\.fileName) == ["good.txt", "also-good.txt"])
        #expect(tray.notice == "photo.png could not be opened as an image. It may be damaged.")

        // The reason stays until the next change, and a clean one clears it.
        tray.add([try files.write("more.txt", "more")])
        #expect(tray.notice == nil)
        await tray.settle()
        #expect(tray.notice == nil)
        #expect(tray.items.count == 3)
    }

    @Test("Several refusals give the first reason and how many more there were")
    func severalRefusals() async throws {
        let tray = tray()
        let zip = try files.write("a.zip", data: Data([0, 1]))
        let scan = try files.writePDF("scan.pdf", pages: [""])

        tray.add([zip, scan])
        await tray.settle()
        #expect(
            tray.notice
                == "a.zip is not a text file, a PDF or an image, so it cannot be attached. "
                + "One other file was not attached either."
        )

        tray.add([scan, zip, files.url("missing.txt")])
        await tray.settle()
        #expect(
            tray.notice
                == "scan.pdf has no text that can be read. It may be a scan. 2 other files were not attached either."
        )
        #expect(tray.isEmpty)
        tray.dismissNotice()
        #expect(tray.notice == nil)
        #expect(AttachmentTray.notice(for: []) == nil)
    }

    @Test("A message takes at most the limit; files beyond it are not read")
    func tooMany() async throws {
        let tray = tray(maxAttachments: 3)
        let urls = try (1...5).map { try files.write("\($0).txt", "file \($0)") }

        tray.add(urls)
        await tray.settle()

        #expect(tray.items.map(\.fileName) == ["1.txt", "2.txt", "3.txt"])
        #expect(
            tray.notice == "A message can have at most 3 attachments. One other file was not attached either."
        )
        // Full: one more is refused outright, and a missing file beyond the limit is not
        // even looked at.
        tray.add([files.url("missing.txt")])
        await tray.settle()
        #expect(tray.notice == "A message can have at most 3 attachments.")
        // Taking one off makes room again.
        tray.remove(tray.items[0].id)
        #expect(tray.notice == nil)
        tray.add([urls[4]])
        await tray.settle()
        #expect(tray.items.map(\.fileName) == ["2.txt", "3.txt", "5.txt"])
        #expect(tray.notice == nil)
    }

    @Test("A file over the size limit is refused with both sizes")
    func tooLarge() async throws {
        let tray = tray()
        tray.add([try files.write("big.txt", String(repeating: "x", count: 10_001))])
        await tray.settle()

        #expect(tray.isEmpty)
        #expect(tray.notice == AttachmentRefusal.tooLarge(name: "big.txt", bytes: 10_001, limit: 10_000).userMessage)
    }

    // MARK: Removing and replacing

    @Test("Removing takes one attachment off and leaves the rest in order")
    func removing() async throws {
        let tray = tray()
        tray.add([try files.write("a.txt", "A"), try files.write("b.txt", "B"), try files.write("c.txt", "C")])
        await tray.settle()

        tray.remove(tray.items[1].id)
        #expect(tray.items.map(\.fileName) == ["a.txt", "c.txt"])
        tray.remove(UUID())
        #expect(tray.items.map(\.fileName) == ["a.txt", "c.txt"])
    }

    @Test("Replacing the list drops what was there, and a file still being read for the old list")
    func replacing() async throws {
        let tray = tray()
        let kept = Attachment(kind: .text, fileName: "kept.txt", text: "K", byteCount: 1)
        tray.add([try files.write("a.txt", "A"), try files.write("photo.png", data: Data([1]))])

        // Replaced while the files are still being read: they belong to the old list.
        tray.replace(with: [kept])
        await tray.settle()

        #expect(tray.items == [kept])
        #expect(tray.notice == nil, "A refusal for the old list is not shown on the new one")
        #expect(!tray.isReading)

        tray.add([try files.write("b.txt", "B")])
        await tray.settle()
        #expect(tray.items.map(\.fileName) == ["kept.txt", "b.txt"])
        tray.replace()
        #expect(tray.isEmpty)
    }

    @Test("Reading can be stopped: what is still being read is not attached, and nothing is said about it")
    func stoppingReading() async throws {
        let tray = tray()
        tray.add([try files.write("a.txt", "A")])
        await tray.settle()

        // Two batches: one being read and one waiting, a file that would be refused among them.
        tray.add([try files.writePDF("long.pdf", pages: ["Page"]), try files.write("b.txt", "B")])
        tray.add([try files.write("photo.png", data: Data([1])), try files.write("c.txt", "C")])
        #expect(tray.isReading)
        let reading = try #require(tray.readTask)

        tray.cancelReading()
        // Done at once, so Send does not wait for a file nobody wants any more.
        #expect(!tray.isReading)
        #expect(reading.isCancelled, "A PDF being read stops at its next page")
        await reading.value
        #expect(tray.items.map(\.fileName) == ["a.txt"], "What was attached already stays")
        #expect(tray.notice == nil)
        #expect(!tray.isReading)

        // The tray goes on working: a file added afterwards is read and attached.
        tray.add([try files.write("d.txt", "D"), try files.write("empty.txt", "")])
        #expect(tray.isReading)
        await tray.settle()
        #expect(tray.items.map(\.fileName) == ["a.txt", "d.txt"])
        #expect(tray.notice == "empty.txt is empty.")
        #expect(!tray.isReading)

        // Stopping when nothing is being read changes nothing.
        tray.cancelReading()
        #expect(tray.items.map(\.fileName) == ["a.txt", "d.txt"])
        #expect(tray.notice == "empty.txt is empty.")
    }

    @Test("Replacing the list stops the reading for the old one, and the count of batches starts over")
    func replacingStopsReading() async throws {
        let tray = tray()
        tray.add([try files.writePDF("long.pdf", pages: ["Page"])])
        tray.add([try files.write("b.txt", "B")])
        let reading = try #require(tray.readTask)

        tray.replace()
        #expect(!tray.isReading)
        #expect(reading.isCancelled)

        // A batch added before the old ones have wound down is still counted rightly.
        tray.add([try files.write("c.txt", "C")])
        #expect(tray.isReading)
        await tray.settle()
        #expect(!tray.isReading)
        #expect(tray.items.map(\.fileName) == ["c.txt"])
    }

    // MARK: Chips

    @Test("A chip shows the name, the size on disk, and a token count marked as approximate")
    func chips() {
        let locale = Locale(identifier: "en_US")
        let text = Attachment(
            kind: .text,
            fileName: "notes.txt",
            text: String(repeating: "word ", count: 2_400),
            byteCount: 12_000
        )
        let chip = AttachmentChip(text, locale: locale)

        #expect(chip.id == text.id)
        #expect(chip.name == "notes.txt")
        #expect(chip.symbol == "doc.text")
        // 12,000 bytes of text and 44 of wrapping, a quarter of that in tokens.
        #expect(text.approximateTokenCount == 3_011)
        #expect(chip.detail == "12 kB · about 3,011 tokens")
        #expect(chip.note == "The text of this file as it was when it was attached.")

        let pdf = AttachmentChip(
            Attachment(kind: .pdf, fileName: "report.pdf", text: "Page one", byteCount: 2_400_000),
            locale: locale
        )
        #expect(pdf.symbol == "doc.richtext")
        #expect(pdf.detail == "2.4 MB · about 14 tokens")
        #expect(pdf.note == "The text that was read from this PDF when it was attached.")

        // An image has no text and so no token estimate.
        let image = AttachmentChip(
            Attachment(kind: .image, fileName: "photo.png", data: Data([1]), mediaType: "image/png", byteCount: 900),
            locale: locale
        )
        #expect(image.symbol == "photo")
        #expect(image.detail == "900 bytes")
        #expect(
            image.note == "The image as it is stored: without the file's metadata, and scaled down if it was large."
        )
        #expect(AttachmentChip(text).name == "notes.txt")
    }

    // MARK: Files from a pasteboard and from a drop

    @Test("Files copied in the Finder are found on the pasteboard; text and web addresses are not")
    func pasteboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(AttachmentTray.fileURLs(on: pasteboard).isEmpty)

        pasteboard.clearContents()
        pasteboard.setString("just text", forType: .string)
        #expect(AttachmentTray.fileURLs(on: pasteboard).isEmpty)

        pasteboard.clearContents()
        pasteboard.writeObjects([try #require(URL(string: "https://example.com/a.txt")) as NSURL])
        #expect(AttachmentTray.fileURLs(on: pasteboard).isEmpty)

        let first = try files.write("one.txt", "1")
        let second = try files.write("two.txt", "2")
        pasteboard.clearContents()
        pasteboard.writeObjects([first as NSURL, second as NSURL])
        #expect(
            AttachmentTray.fileURLs(on: pasteboard).map { $0.standardizedFileURL.path }
                == [first, second].map { $0.standardizedFileURL.path }
        )
    }

    @Test("A drop gives its files' addresses in order, and nothing that is not a file")
    func drop() async throws {
        let first = try files.write("one.txt", "1")
        let second = try files.write("two.txt", "2")
        let broken = NSItemProvider()
        broken.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            completion(nil, CocoaError(.fileReadUnknown))
            return nil
        }
        let notAnAddress = NSItemProvider()
        notAnAddress.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            completion(Data(), nil)
            return nil
        }
        let web = NSItemProvider()
        web.registerDataRepresentation(forTypeIdentifier: "public.file-url", visibility: .all) { completion in
            completion(Data("https://example.com/a.txt".utf8), nil)
            return nil
        }
        let providers = [
            NSItemProvider(object: first as NSURL),
            NSItemProvider(object: "some dragged text" as NSString),
            broken,
            notAnAddress,
            web,
            NSItemProvider(object: second as NSURL),
        ]

        let urls = await AttachmentTray.fileURLs(from: providers)

        #expect(urls.map { $0.standardizedFileURL.path } == [first, second].map { $0.standardizedFileURL.path })
        #expect(await AttachmentTray.fileURLs(from: []).isEmpty)
    }
}
