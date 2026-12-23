import AppCore
import AppKit
import Foundation
import Observation

/// The files attached to a message that has not been sent yet: the one in the composer, or
/// the one being edited. See docs/spec/attachments.md.
///
/// Held in memory only, like the draft beside it, in both privacy modes. A file is read
/// when it is added; what is kept is the snapshot, and nothing of where the file was.
@MainActor
@Observable
final class AttachmentTray {
    /// The attachments so far, in the order they were added.
    private(set) var items: [Attachment] = []
    /// Why files that were offered were not attached. Stays until the next change.
    private(set) var notice: String?
    /// Whether files are still being read.
    private(set) var isReading = false

    @ObservationIgnored private let reader: AttachmentReader
    @ObservationIgnored private(set) var readTask: Task<Void, Never>?
    /// How many batches of files are waiting to be read or being read.
    @ObservationIgnored private var batches = 0
    /// The tasks of those batches, and of any that were abandoned and have not noticed yet.
    @ObservationIgnored private var unfinished: [UUID: Task<Void, Never>] = [:]
    /// Changes whenever the list is replaced or reading is stopped, so a file still being
    /// read for the list as it was is not added to the list as it is.
    @ObservationIgnored private var generation = 0

    init(limits: AttachmentLimits = .standard) {
        reader = AttachmentReader(limits: limits)
    }

    var isEmpty: Bool { items.isEmpty }

    /// Something offered for attaching: a file, or image data that has no file.
    enum Source: Sendable {
        case file(URL)
        /// Image data from the clipboard, a screenshot for one.
        case pastedImage(Data)
    }

    /// Reads the files and adds the ones that can be attached, in order. A file that
    /// cannot gives its reason in `notice` and adds nothing. Files beyond the most a
    /// message may have are not read.
    func add(_ urls: [URL]) {
        add(urls.map(Source.file))
    }

    /// Adds image data that was pasted, as an image with a generic name. It is treated
    /// like an image file from there on: copied without metadata, bounded, or refused.
    func addPastedImage(_ data: Data) {
        add([.pastedImage(data)])
    }

    /// Adds the files a drop carries. A drop gives its files' addresses only when asked,
    /// and answers later, so the tray is reading from this moment on, before it knows of
    /// any file: a message cannot be sent, and leave the dropped file behind, while the
    /// addresses are still on their way. Anything in the drop that is not a file is
    /// ignored, and a drop with no file in it changes nothing.
    func addDropped(_ providers: [NSItemProvider]) {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(Self.fileURLType) }
        guard !files.isEmpty else { return }
        add { await Self.fileURLs(from: files).map(Source.file) }
    }

    /// Reads what was offered, one batch at a time, and adds what can be attached.
    private func add(_ sources: [Source]) {
        guard !sources.isEmpty else { return }
        add { sources }
    }

    /// Reads a batch whose contents are found out by `resolve`, which runs when the
    /// batch's turn comes. The tray is reading from now until the batch is done.
    private func add(_ resolve: @escaping @MainActor () async -> [Source]) {
        notice = nil
        isReading = true
        batches += 1
        let previous = readTask
        let generation = generation
        let id = UUID()
        let task = Task {
            // One batch at a time, so the files end up in the order they were offered.
            await previous?.value
            // A batch that was abandoned while it waited is not asked what it holds.
            let sources = generation == self.generation ? await resolve() : []
            var refusals: [AttachmentRefusal] = []
            for (index, source) in sources.enumerated() where generation == self.generation {
                guard items.count < reader.limits.maxAttachmentsPerMessage else {
                    let refusal = AttachmentRefusal.tooMany(limit: reader.limits.maxAttachmentsPerMessage)
                    refusals += Array(repeating: refusal, count: sources.count - index)
                    break
                }
                let result =
                    switch source {
                    case .file(let url): await reader.read(url)
                    case .pastedImage(let data): await reader.readPastedImage(data)
                    }
                switch result {
                case .success(let attachment):
                    if generation == self.generation { items.append(attachment) }
                case .failure(let refusal):
                    refusals.append(refusal)
                }
            }
            unfinished[id] = nil
            // A batch that was abandoned was taken off the count when it was.
            guard generation == self.generation else { return }
            batches -= 1
            isReading = batches > 0
            if let notice = Self.notice(for: refusals) {
                self.notice = notice
            }
        }
        unfinished[id] = task
        readTask = task
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        notice = nil
    }

    /// Stops reading. The files still being read, or waiting to be, are not attached, and
    /// nothing is said about them; what is attached already stays. The tray is done
    /// reading at once: a file in the middle of being read is let go of, and a long PDF
    /// stops at its next page (`AttachmentReader.pdfText`).
    func cancelReading() {
        generation += 1
        for task in unfinished.values {
            task.cancel()
        }
        batches = 0
        isReading = false
    }

    /// Replaces the list: with a message's own attachments when it is opened for editing,
    /// or with nothing once a message has been sent. Files still being read for the list
    /// as it was are abandoned.
    func replace(with attachments: [Attachment] = []) {
        cancelReading()
        items = attachments
        notice = nil
    }

    func dismissNotice() {
        notice = nil
    }

    /// One line for the files that were refused: the first one's reason, and how many more
    /// there were.
    static func notice(for refusals: [AttachmentRefusal]) -> String? {
        guard let first = refusals.first else { return nil }
        switch refusals.count - 1 {
        case 0: return first.userMessage
        case 1: return first.userMessage + " One other file was not attached either."
        case let others: return first.userMessage + " \(others) other files were not attached either."
        }
    }

    /// The files on a pasteboard: what the Finder puts there when files are copied. Only
    /// addresses of files, never of anything else.
    static func fileURLs(on pasteboard: NSPasteboard) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        // None when the pasteboard cannot be read. The system now answers an empty list for
        // a pasteboard with nothing on it, so that case has no line of its own.
        var urls: [URL] = []
        if let read = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] { urls = read }
        return urls
    }

    /// The pasteboard types image data is taken from, most faithful first. A screenshot
    /// is on the pasteboard as a PNG, and most apps put a copied picture there as TIFF.
    static let pastedImageTypes: [NSPasteboard.PasteboardType] =
        [.png, .tiff] + ["public.jpeg", "public.heic", "com.compuserve.gif", "org.webmproject.webp"].map { .init($0) }

    /// Image data on a pasteboard that holds a picture and no text: a screenshot, or a
    /// picture copied in an image editor. `nil` when the pasteboard also holds plain text,
    /// which is then what Paste means: some apps put a picture of copied text beside the
    /// text itself, and pasting that must not attach an image.
    ///
    /// The pasteboard is asked here, on the main actor: AppKit's pasteboard is not safe to
    /// use from another thread. Whether there is text is asked by type, without reading
    /// it, and the picture is handed over rather than copied (measured: 200 MB in 49 ms).
    /// Nothing is done with the bytes here. They are held to the size limit and decoded
    /// off the main actor (`AttachmentReader.readPastedImage`).
    static func imageData(on pasteboard: NSPasteboard) -> Data? {
        guard pasteboard.availableType(from: [.string]) == nil else { return nil }
        return pastedImageTypes.lazy.compactMap { pasteboard.data(forType: $0) }.first
    }

    /// The files a drop carries, in order. Only each file's address is asked of the drop:
    /// no copy of a file is made, and nothing that is not a file is taken.
    static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(fileURLType) {
            let address: Data? = await withCheckedContinuation { continuation in
                _ = provider.loadDataRepresentation(forTypeIdentifier: fileURLType) { data, _ in
                    continuation.resume(returning: data)
                }
            }
            let url = address.flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            urls += [url].compactMap { $0 }.filter(\.isFileURL)
        }
        return urls
    }

    private static let fileURLType = "public.file-url"
}

/// What an attachment's chip shows: its name, and its size on disk with roughly how many
/// tokens it adds to the prompt. The token count is an estimate (`approximateTokenCount`)
/// and is labelled as one; the real count needs the tokenizer of the model that reads it.
struct AttachmentChip: Identifiable, Hashable {
    let id: UUID
    let name: String
    /// An SF Symbol for the kind of file.
    let symbol: String
    /// "12 KB · about 3,100 tokens".
    let detail: String
    /// Said above the stored text, or the stored image, when the chip is opened: what it is.
    let note: String
    /// Whether the chip is an image's, and shows a small picture of it in place of a symbol.
    let isImage: Bool

    static let imageNote = "The image as it is stored: without the file's metadata, and scaled down if it was large."
    static let notShownNote = "Not shown to this model"

    /// - Parameter isShownToModel: `false` for an image in a sent message while the
    ///   selected model does not take images. The chip then says so.
    init(_ attachment: Attachment, isShownToModel: Bool = true, locale: Locale = .autoupdatingCurrent) {
        isImage = attachment.kind == .image
        id = attachment.id
        name = attachment.fileName
        let size = Int64(attachment.byteCount).formatted(.byteCount(style: .file).locale(locale))
        switch attachment.kind {
        case .text:
            symbol = "doc.text"
            detail = size + " · " + Self.tokens(attachment, locale)
            note = "The text of this file as it was when it was attached."
        case .pdf:
            symbol = "doc.richtext"
            detail = size + " · " + Self.tokens(attachment, locale)
            note = "The text that was read from this PDF when it was attached."
        case .image:
            symbol = "photo"
            detail = isShownToModel ? size : size + " · " + Self.notShownNote
            note = Self.imageNote
        case .video:
            // Only the video tool makes one, and its row shows it; a message never has one.
            symbol = "film"
            detail = size
            note = ""
        }
    }

    private static func tokens(_ attachment: Attachment, _ locale: Locale) -> String {
        "about \(attachment.approximateTokenCount.formatted(.number.locale(locale))) tokens"
    }
}
