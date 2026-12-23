import AppCore
import AppKit
import Foundation
import Testing
import UniformTypeIdentifiers

@testable import AppUI

/// Images on their way to becoming attachments: the reader, the tray that holds them before
/// a message is sent, what is taken from a pasteboard, and their chips. See
/// docs/spec/attachments.md, "Images".
@MainActor
@Suite("Image attachments", .hangBackstop)
struct ImageAttachmentTests {
    let files: ScratchFiles

    init() throws {
        files = try ScratchFiles(marker: "IMAGE-FOLDER-K3W9")
    }

    private func read(_ url: URL, limits: AttachmentLimits = .standard) -> Result<Attachment, AttachmentRefusal> {
        AttachmentReader(limits: limits).attachment(from: url)
    }

    private func refusal(_ url: URL, limits: AttachmentLimits = .standard) -> AttachmentRefusal? {
        if case .failure(let refusal) = read(url, limits: limits) { refusal } else { nil }
    }

    private func limits(side: Int = 2048, pixels: Int = 100_000_000, count: Int = 10) -> AttachmentLimits {
        AttachmentLimits(
            maxFileBytes: 50_000_000,
            maxTextBytes: 1_000_000,
            maxAttachmentsPerMessage: count,
            maxImageSide: side,
            maxImagePixels: pixels
        )
    }

    // MARK: The reader

    @Test("An image file becomes an image attachment: its name, the stored copy, and no text")
    func imageFile() throws {
        let source = TestImage.photographWithMetadata(.jpeg, width: 64, height: 48)
        let url = try files.write("holiday.jpg", data: source)

        let attachment = try read(url).get()

        #expect(attachment.kind == .image)
        #expect(attachment.fileName == "holiday.jpg")
        #expect(attachment.text.isEmpty)
        #expect(attachment.mediaType == "image/jpeg")
        let stored = try #require(attachment.data)
        #expect(attachment.byteCount == stored.count, "The size is the stored copy's")
        #expect(stored != source, "The file's own bytes are never kept")
        #expect(TestImage.size(of: stored) == [64, 48])
        for marker in TestImage.metadataMarkers {
            #expect(source.range(of: Data(marker.utf8)) != nil)
            #expect(stored.range(of: Data(marker.utf8)) == nil)
        }
        // Nothing of where the file was.
        #expect(!String(describing: attachment).contains(files.path))
        #expect(attachment.promptBlock == nil)
        #expect(attachment.approximateTokenCount == 0)
    }

    @Test("What a file is, is decided by its bytes: an image under any name, and under no name at all")
    func decidedByContent() throws {
        let png = TestImage.file(.png)
        for name in ["picture", "picture.dat", "picture.jpeg", "picture.txt"] {
            let attachment = try read(try files.write(name, data: png)).get()
            #expect(attachment.kind == .image, "\(name)")
            #expect(attachment.mediaType == "image/png", "\(name)")
            #expect(attachment.fileName == name)
        }
        // A HEIC photo keeps its name though the copy is a JPEG.
        let heic = try read(try files.writeImage("IMG_0042.HEIC", .heic)).get()
        #expect(heic.fileName == "IMG_0042.HEIC")
        #expect(heic.mediaType == "image/jpeg")
    }

    @Test("Text that begins the way an image format does is text")
    func textThatLooksLikeAnImage() throws {
        // The system takes both of these for images by their first bytes.
        let gif = "GIF89a is the name of a format\n"
        let pbm = "P3\n2 2\n255\n255 0 0 0 255 0 0 0 255 255 255 255\n"
        #expect(ImageNormalizer.imageType(of: Data(gif.utf8)) == .gif)
        #expect(ImageNormalizer.imageType(of: Data(pbm.utf8)) != nil)

        for (name, text) in [("about-gif.txt", gif), ("pixels", pbm)] {
            let attachment = try read(try files.write(name, text)).get()
            #expect(attachment.kind == .text)
            #expect(attachment.text == text)
        }
        // An SVG is an image and text at once, and is attached as the text it is.
        let svg = try read(try files.write("drawing.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"/>")).get()
        #expect(svg.kind == .text)
    }

    @Test("An image the app does not take, one that is damaged and one that is too large are refused with a reason")
    func refusals() throws {
        let photoshop = try #require(UTType("com.adobe.photoshop-image"))
        let psd = try files.write("layers.psd", data: TestImage.file(photoshop))
        #expect(refusal(psd) == .imageFormat(name: "layers.psd", format: photoshop.localizedDescription))
        // By its bytes, whatever it is called.
        let disguised = try files.write("layers.png", data: TestImage.file(photoshop))
        #expect(refusal(disguised) == .imageFormat(name: "layers.png", format: photoshop.localizedDescription))

        let cut = try files.write("cut.gif", data: TestImage.file(.gif).prefix(20))
        #expect(refusal(cut) == .unreadableImage(name: "cut.gif"))
        let noName = try files.write("cut", data: TestImage.file(.gif).prefix(20))
        #expect(refusal(noName) == .unreadableImage(name: "cut"))

        let poster = try files.writeImage("poster.png", width: 40, height: 20)
        #expect(
            refusal(poster, limits: limits(pixels: 500)) == .imageTooLarge(name: "poster.png", pixels: 800, limit: 500)
        )

        // Binary that is no image, under a name that claims nothing, is still "not text".
        let zip = try files.write("a.zip", data: Data([0x50, 0x4B, 3, 4, 0, 0xFF, 0xFE, 0]))
        #expect(refusal(zip) == .notText(name: "a.zip"))
    }

    @Test("A large image is stored scaled down, and the text limit does not apply to it")
    func bounded() throws {
        var small = limits(side: 32)
        small.maxTextBytes = 1
        let attachment = try read(try files.writeImage("wide.png", width: 320, height: 80), limits: small).get()
        #expect(TestImage.size(of: try #require(attachment.data)) == [32, 8])
    }

    @Test("Pasted image data becomes an image with a generic name, or says why not")
    func pastedData() async throws {
        let reader = AttachmentReader()

        let png = try await reader.readPastedImage(TestImage.file(.tiff)).get()
        #expect(png.kind == .image)
        #expect(png.fileName == "Pasted image.png")
        #expect(png.mediaType == "image/png")
        let jpeg = try await reader.readPastedImage(TestImage.file(.jpeg)).get()
        #expect(jpeg.fileName == "Pasted image.jpg")

        #expect(await reader.readPastedImage(Data([1, 2, 3])) == .failure(.unreadableImage(name: "The pasted image")))
        #expect(
            AttachmentRefusal.unreadableImage(name: AttachmentReader.pastedImageSubject).userMessage
                == "The pasted image could not be opened as an image. It may be damaged."
        )
        let tight = AttachmentReader(limits: limits(pixels: 10))
        #expect(
            await tight.readPastedImage(TestImage.file(.png))
                == .failure(.imageTooLarge(name: "The pasted image", pixels: 800, limit: 10))
        )
    }

    @Test("A pasted picture is held to the size limit of a file, before any of it is decoded")
    func pastedDataOverTheSizeLimit() async throws {
        let picture = TestImage.file(.tiff, width: 64, height: 64)
        var limits = limits()
        limits.maxFileBytes = picture.count
        // At the limit it is attached.
        #expect(try await AttachmentReader(limits: limits).readPastedImage(picture).get().kind == .image)

        // One byte over, it is refused for its size, as a file would be: not decoded and
        // found to be a fine small picture, and not measured in pixels either.
        limits.maxFileBytes = picture.count - 1
        limits.maxImagePixels = 1
        #expect(
            await AttachmentReader(limits: limits).readPastedImage(picture)
                == .failure(.tooLarge(name: "The pasted image", bytes: picture.count, limit: picture.count - 1))
        )
        // Bytes that are no picture at all are refused for their size too: nothing looked.
        let junk = Data(repeating: 0x5A, count: picture.count)
        #expect(
            await AttachmentReader(limits: limits).readPastedImage(junk)
                == .failure(.tooLarge(name: "The pasted image", bytes: picture.count, limit: picture.count - 1))
        )

        let tray = AttachmentTray(limits: limits)
        tray.addPastedImage(picture)
        await tray.settle()
        #expect(tray.isEmpty)
        #expect(
            tray.notice
                == AttachmentRefusal.tooLarge(name: "The pasted image", bytes: picture.count, limit: picture.count - 1)
                .userMessage
        )
        #expect(tray.notice?.hasPrefix("The pasted image is too large to attach (") == true)
    }

    @Test("Reading an image writes nothing: not beside the file and not in the temporary folder")
    func readingLeavesNoFiles() async throws {
        try files.write("Z8Q4-photo.jpg", data: TestImage.photographWithMetadata())
        try files.writeImage("Z8Q4-shot.png", width: 300, height: 200)
        try files.write("Z8Q4-broken.gif", data: TestImage.file(.gif).prefix(20))
        let before = try Set(FileManager.default.contentsOfDirectory(atPath: files.path))
        let temporaryBefore = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))

        for name in before {
            _ = await AttachmentReader().read(files.url(name))
        }
        _ = await AttachmentReader().readPastedImage(TestImage.file(.png))

        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: files.path)) == before)
        // The temporary folder is shared with everything else running; what is looked for
        // is anything new in it that carries one of these files' names.
        let added = try Set(FileManager.default.contentsOfDirectory(atPath: NSTemporaryDirectory()))
            .subtracting(temporaryBefore)
        #expect(!added.contains { $0.contains("Z8Q4") || $0.contains("Pasted image") })
    }

    // MARK: The tray

    @Test("Image files and pasted pictures join the tray in the order they were offered")
    func tray() async throws {
        let tray = AttachmentTray()

        tray.add([try files.writeImage("first.png"), try files.write("notes.txt", "milk")])
        tray.addPastedImage(TestImage.file(.tiff))
        #expect(tray.isReading)
        await tray.settle()

        #expect(tray.items.map(\.fileName) == ["first.png", "notes.txt", "Pasted image.png"])
        #expect(tray.items.map(\.kind) == [.image, .text, .image])
        #expect(tray.notice == nil)

        tray.addPastedImage(Data("not a picture".utf8))
        await tray.settle()
        #expect(tray.items.count == 3)
        #expect(tray.notice == "The pasted image could not be opened as an image. It may be damaged.")
    }

    @Test("A pasted picture counts toward the most a message may have")
    func trayLimit() async throws {
        let tray = AttachmentTray(limits: limits(count: 1))
        tray.addPastedImage(TestImage.file(.png))
        tray.addPastedImage(TestImage.file(.png))
        await tray.settle()
        #expect(tray.items.count == 1)
        #expect(tray.notice == "A message can have at most 1 attachments.")
    }

    // MARK: The pasteboard

    @Test("A picture on the pasteboard is taken when there is no text beside it")
    func pasteboard() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(AttachmentTray.imageData(on: pasteboard) == nil, "An empty pasteboard has no picture")

        // A screenshot: a PNG, and often the same picture as TIFF. The PNG is preferred.
        let png = TestImage.file(.png)
        pasteboard.clearContents()
        pasteboard.setData(TestImage.file(.tiff), forType: .tiff)
        pasteboard.setData(png, forType: .png)
        #expect(AttachmentTray.imageData(on: pasteboard) == png)

        // A JPEG copied from an editor that offers nothing else. The pasteboard itself
        // offers a picture it holds in the common formats too, so what comes back is the
        // same picture, not necessarily the same bytes.
        pasteboard.clearContents()
        pasteboard.setData(TestImage.file(.jpeg), forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier))
        #expect(AttachmentTray.imageData(on: pasteboard).map(TestImage.size) == [40, 20])

        // Text copied with a picture of itself beside it: Paste means the text.
        pasteboard.clearContents()
        pasteboard.setString("a table of numbers", forType: .string)
        pasteboard.setData(png, forType: .png)
        #expect(AttachmentTray.imageData(on: pasteboard) == nil)

        // Whether there is text is asked by its type, without reading it: text that is
        // promised and never delivered is still text beside the picture.
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, .png], owner: nil)
        pasteboard.setData(png, forType: .png)
        #expect(pasteboard.string(forType: .string) == nil)
        #expect(AttachmentTray.imageData(on: pasteboard) == nil)

        // Something that is neither.
        pasteboard.clearContents()
        pasteboard.setData(Data([1, 2]), forType: NSPasteboard.PasteboardType("com.example.private"))
        #expect(AttachmentTray.imageData(on: pasteboard) == nil)
        #expect(AttachmentTray.pastedImageTypes.first == .png)
    }

    // MARK: Chips and thumbnails

    @Test("An image's chip gives its name and the stored size, and says when a model is not shown it")
    func chip() throws {
        let image = try read(try files.writeImage("chart.png", width: 320, height: 200)).get()
        let locale = Locale(identifier: "en_US")
        let size = Int64(image.byteCount).formatted(.byteCount(style: .file).locale(locale))

        let chip = AttachmentChip(image, locale: locale)
        #expect(chip.name == "chart.png")
        #expect(chip.isImage)
        #expect(chip.symbol == "photo")
        #expect(chip.detail == size, "No token estimate: only the model's processor knows")
        #expect(chip.note == AttachmentChip.imageNote)

        let hidden = AttachmentChip(image, isShownToModel: false, locale: locale)
        #expect(hidden.detail == "\(size) · Not shown to this model")

        // Being shown or not means nothing for a file's text, which every model is sent.
        let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)
        #expect(!AttachmentChip(notes).isImage)
        #expect(AttachmentChip(notes, isShownToModel: false, locale: locale) == AttachmentChip(notes, locale: locale))
    }

    @Test("A chip's picture is decoded once, small, and let go when the chat closes")
    func thumbnails() throws {
        let image = try read(try files.writeImage("chart.png", width: 960, height: 480)).get()
        let thumbnails = ImageThumbnails()

        let first = try #require(thumbnails.thumbnail(for: image))
        #expect(first.size == [96, 48])
        #expect(thumbnails.count == 1)
        #expect(thumbnails.thumbnail(for: image) === first, "The second asking decodes nothing")
        #expect(thumbnails.count == 1)

        // Nothing to show for a file, for an image row without bytes, or for bytes that are no image.
        let notes = Attachment(kind: .text, fileName: "notes.txt", text: "milk", byteCount: 4)
        let empty = Attachment(kind: .image, fileName: "gone.png", byteCount: 0)
        let broken = Attachment(kind: .image, fileName: "bad.png", data: Data([1, 2, 3]), byteCount: 3)
        for attachment in [notes, empty, broken] {
            #expect(thumbnails.thumbnail(for: attachment) == nil)
        }
        #expect(thumbnails.count == 1)

        thumbnails.removeAll()
        #expect(thumbnails.count == 0)
    }
}
