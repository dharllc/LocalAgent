import AppCore
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// Reads a file the user chose into an `Attachment`, or says why not.
/// See docs/spec/attachments.md, "Attaching".
///
/// The file is read once, here, into memory. Nothing is written: no copy of the file, no
/// temporary or cache file, in either privacy mode. A PDF's text is extracted by PDFKit from
/// the bytes already in memory, and an image is decoded and encoded again there
/// (`ImageNormalizer`). The result holds the file's name and what was read from it, and
/// nothing of where the file was. For an image that is a copy without the file's metadata,
/// never the file's own bytes.
///
/// **What is held in memory never exceeds the size limit**, whatever happens to the file
/// while it is read. The file is opened once, its size is asked of the open file, and at
/// most the limit and one byte more are read from that same opening (`bytes(of:limit:)`).
/// A file that grows, or is replaced by a larger one, after its size was asked is refused
/// as too large when the extra byte arrives. The bytes that were read are the only thing
/// looked at from then on: the kind is told from them, the text limit is applied to them,
/// PDFKit and ImageIO are handed them and never the file's address.
///
/// Only a file on this Mac is ever opened. An address that is not a file's is refused
/// before anything is asked of it, so nothing here can make a network request.
struct AttachmentReader: Sendable {
    var limits: AttachmentLimits = .standard
    /// How files are got at. The system's, except in tests.
    var files: AttachmentFileAccess = .system

    /// The most that is asked of an open file at once.
    static let readChunkBytes = 1 << 20

    /// Reads off the caller's actor: a large PDF takes a moment to go through.
    @concurrent
    func read(_ url: URL) async -> Result<Attachment, AttachmentRefusal> {
        attachment(from: url)
    }

    /// - Parameter isCancelled: Asked between the pages of a PDF, which can be many. A read
    ///   that is cancelled says the file could not be read; whoever cancelled it has
    ///   stopped listening for the answer (`AttachmentTray.cancelReading`).
    func attachment(
        from url: URL,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> Result<Attachment, AttachmentRefusal> {
        guard url.isFileURL else { return .failure(.notAFile) }
        let name = url.lastPathComponent
        let path = url.path(percentEncoded: false)
        // What the path leads to, following symbolic links. A pipe or a device is never
        // opened: reading one can block for ever.
        switch files.kind(path) {
        case .file: break
        case .folder: return .failure(.folder(name: name))
        case .other, nil: return .failure(.unreadable(name: name))
        }
        // One opening. From here on the open file is what is asked and read, not the
        // path, which may lead somewhere else by now.
        guard let file = files.open(path) else { return .failure(.unreadable(name: name)) }
        defer { file.close() }
        guard let status = file.status(), status.kind == .file else { return .failure(.unreadable(name: name)) }
        // A file that says it is too large is not read at all.
        guard status.size <= limits.maxFileBytes else {
            return .failure(.tooLarge(name: name, bytes: status.size, limit: limits.maxFileBytes))
        }
        guard let data = Self.bytes(of: file, limit: limits.maxFileBytes) else {
            return .failure(.unreadable(name: name))
        }
        // The file had more in it than it said: it grew, or another took its place.
        // What was read decides, and the one byte over the limit is all that was taken.
        guard data.count <= limits.maxFileBytes else {
            let size = max(data.count, file.status()?.size ?? 0)
            return .failure(.tooLarge(name: name, bytes: size, limit: limits.maxFileBytes))
        }
        guard !data.isEmpty else { return .failure(.empty(name: name)) }

        // A type that is both an image and text (SVG) is text.
        let type = UTType(filenameExtension: url.pathExtension)
        let isNamedAsImage = type.map { $0.conforms(to: .image) && !$0.conforms(to: .text) } ?? false

        // What the file is: a PDF, text, or an image, by its bytes. Its name decides only
        // when it says PDF or image, and then the bytes have to bear it out. Text is
        // looked for before an image, because no image of an accepted format is also
        // valid text, while a text file can begin the way an image format does.
        let kind: Attachment.Kind
        let text: String
        if Self.isPDF(data) || type?.conforms(to: .pdf) == true {
            switch Self.pdfText(in: data, limit: limits.maxTextBytes, isCancelled: isCancelled) {
            case .text(let extracted):
                guard !extracted.isEmpty else { return .failure(.pdfWithoutText(name: name)) }
                (kind, text) = (.pdf, extracted)
            case .tooLong:
                // How much text the whole document has is not known: reading stopped.
                return .failure(.textTooLong(name: name, bytes: nil, limit: limits.maxTextBytes))
            case .unreadable:
                return .failure(.unreadablePDF(name: name))
            case .cancelled:
                return .failure(.unreadable(name: name))
            }
        } else if !isNamedAsImage, let decoded = Self.text(in: data) {
            (kind, text) = (.text, decoded)
        } else if isNamedAsImage || ImageNormalizer.imageType(of: data) != nil {
            return image(from: data, fileName: name)
        } else {
            return .failure(.notText(name: name))
        }
        guard text.utf8.count <= limits.maxTextBytes else {
            return .failure(.textTooLong(name: name, bytes: text.utf8.count, limit: limits.maxTextBytes))
        }
        return .success(Attachment(kind: kind, fileName: name, text: text, byteCount: data.count))
    }

    /// The bytes of an open file, from where it stands: all of them when there are no more
    /// than `limit`, and otherwise `limit` and one byte more, which is enough to know that
    /// the file is over the limit. `nil` when a read fails.
    ///
    /// Nothing the file does can make this hold more: it is asked for a chunk at a time,
    /// never for more than is still wanted, and what comes back is cut to that.
    static func bytes(of file: AttachmentFileAccess.Handle, limit: Int) -> Data? {
        var data = Data()
        while data.count <= limit {
            let wanted = min(readChunkBytes, limit + 1 - data.count)
            guard let chunk = file.read(wanted) else { return nil }
            if chunk.isEmpty { break }
            data.append(chunk.prefix(wanted))
        }
        return data
    }

    /// What an image that was pasted as data, and so has no file, is called: on its chip,
    /// with the extension of the copy that is kept ("Pasted image.png"), and in a refusal.
    static let pastedImageName = "Pasted image"
    static let pastedImageSubject = "The pasted image"

    /// Makes an attachment of image data that has no file: what a screenshot on the
    /// clipboard is. Off the caller's actor, like `read(_:)`, and held to the size limit
    /// of a file before any of it is decoded.
    @concurrent
    func readPastedImage(_ data: Data) async -> Result<Attachment, AttachmentRefusal> {
        guard data.count <= limits.maxFileBytes else {
            return .failure(.tooLarge(name: Self.pastedImageSubject, bytes: data.count, limit: limits.maxFileBytes))
        }
        return image(from: data, fileName: nil)
    }

    /// The image in `data` as an attachment: the copy `ImageNormalizer` makes of it, which
    /// is scaled to the limit and holds none of the file's metadata. The bytes in `data`
    /// are not kept. The attachment's size is the copy's.
    ///
    /// - Parameter fileName: The file's name, or `nil` for an image that has no file.
    func image(from data: Data, fileName: String?) -> Result<Attachment, AttachmentRefusal> {
        switch ImageNormalizer(limits: limits).normalize(data) {
        case .success(let stored):
            let attachment = Attachment(
                kind: .image,
                fileName: fileName ?? "\(Self.pastedImageName).\(stored.fileExtension)",
                data: stored.data,
                mediaType: stored.mediaType,
                byteCount: stored.data.count
            )
            return .success(attachment)
        case .failure(let failure):
            let name = fileName ?? Self.pastedImageSubject
            switch failure {
            case .notAnImage, .unreadable:
                return .failure(.unreadableImage(name: name))
            case .format(let format):
                return .failure(.imageFormat(name: name, format: format))
            case .tooLarge(let pixels):
                return .failure(.imageTooLarge(name: name, pixels: pixels, limit: limits.maxImagePixels))
            }
        }
    }

    /// The bytes as text, or `nil` when they are not text: UTF-8, or UTF-16 that says so
    /// with a byte-order mark, and no zero character. A byte-order mark is not part of the
    /// text. Nothing else about the text is changed, line endings included.
    static func text(in data: Data) -> String? {
        let marks: [(bytes: [UInt8], encoding: String.Encoding)] = [
            ([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
        ]
        let mark = marks.first { data.starts(with: $0.bytes) }
        let body = data.dropFirst(mark.map(\.bytes.count) ?? 0)
        guard let text = String(data: body, encoding: mark.map(\.encoding) ?? .utf8), !text.utf8.contains(0) else {
            return nil
        }
        return text
    }

    /// Whether the bytes begin as a PDF does, whatever the file is called.
    static func isPDF(_ data: Data) -> Bool {
        data.starts(with: Array("%PDF-".utf8))
    }

    /// What reading a PDF's text came to.
    enum PDFText: Equatable {
        /// The text of the pages, each trimmed of the space around it, with an empty line
        /// between pages. Empty when no page has any text (a scan).
        case text(String)
        /// More text than the limit. Reading stopped at the page that passed it, the
        /// `pagesRead`th: the pages after it were never looked at.
        case tooLong(pagesRead: Int)
        /// The bytes cannot be opened as a PDF, or need a password.
        case unreadable
        /// Reading was cancelled before the last page.
        case cancelled
    }

    /// How many pages are read from one opening of a PDF. PDFKit keeps what it worked out
    /// for every page it was asked for (measured: about 125 KB for a page of ten lines,
    /// 1.3 GB for 10,000 of them) and lets go of it only with the document. So the
    /// document is opened afresh every so many pages, which keeps the memory a read takes
    /// level however many pages there are.
    static let pagesPerOpening = 256

    /// Reads a PDF's text page by page. It stops as soon as there is more text than
    /// `limit` bytes of UTF-8, or when `isCancelled` says so, which is asked before every
    /// page.
    ///
    /// So a read is bounded in what it builds (the limit and one page more) and in the
    /// memory it takes, whatever the document's size, and a long one can be stopped. It is
    /// not bounded in time: a document of very many pages with next to no text on them is
    /// read to its end unless it is cancelled.
    static func pdfText(
        in data: Data,
        limit: Int,
        pagesPerOpening: Int = AttachmentReader.pagesPerOpening,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> PDFText {
        let pageCount = autoreleasepool { () -> Int in
            guard let document = PDFDocument(data: data), !document.isLocked else { return 0 }
            return document.pageCount
        }
        guard pageCount > 0 else { return .unreadable }
        var text = ""
        for first in stride(from: 0, to: pageCount, by: pagesPerOpening) {
            let stopped: PDFText? = autoreleasepool {
                guard let document = PDFDocument(data: data) else { return .unreadable }
                for index in first..<min(first + pagesPerOpening, pageCount) {
                    if isCancelled() { return .cancelled }
                    let page = autoreleasepool { Self.text(ofPage: index, in: document) }
                    guard !page.isEmpty else { continue }
                    text += text.isEmpty ? page : "\n\n" + page
                    if text.utf8.count > limit { return .tooLong(pagesRead: index + 1) }
                }
                return nil
            }
            if let stopped { return stopped }
        }
        return .text(text)
    }

    /// One page's text, without zero characters and trimmed of the space around it. Empty
    /// for a page with none.
    private static func text(ofPage index: Int, in document: PDFDocument) -> String {
        (document.page(at: index)?.string ?? "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// How `AttachmentReader` gets at a file: what a path leads to, and one opening of it.
///
/// It exists so that a test can hand the reader a file that is not what it said it was (one
/// that is larger by the time it is read than its size said), which a real file only is in a
/// race. The app uses `system`.
struct AttachmentFileAccess: Sendable {
    enum Kind: Equatable, Sendable {
        /// A regular file.
        case file
        case folder
        /// A pipe, a device, a socket.
        case other
    }

    /// One opening of a file. Everything is asked of the open file, so the answers are
    /// about the same file whatever its path comes to lead to.
    struct Handle {
        /// What is open and how large it says it is now, or `nil` when it cannot be asked.
        var status: () -> (kind: Kind, size: Int)?
        /// The next bytes, at most `count` of them: fewer at the end of the file, none
        /// after it. `nil` when reading fails.
        var read: (_ count: Int) -> Data?
        var close: () -> Void
    }

    /// What a path leads to, following symbolic links, without opening it. `nil` when
    /// nothing is there or it may not be looked at.
    var kind: @Sendable (_ path: String) -> Kind?
    /// Opens the file for reading, or `nil` when it cannot be.
    var open: @Sendable (_ path: String) -> Handle?

    /// The file system. A file is opened without waiting (`O_NONBLOCK`), so that a pipe
    /// that took a file's place between the look and the opening cannot hold the reader up;
    /// it is then refused by what the open file says it is.
    static let system = AttachmentFileAccess(
        kind: { path in
            var info = stat()
            return stat(path, &info) == 0 ? kind(of: info) : nil
        },
        open: { path in
            let descriptor = Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            return Handle(
                status: {
                    var info = stat()
                    return fstat(descriptor, &info) == 0 ? (kind(of: info), Int(info.st_size)) : nil
                },
                read: { count in try? handle.read(upToCount: count) ?? Data() },
                close: { try? handle.close() }
            )
        }
    )

    private static func kind(of info: stat) -> Kind {
        switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        default: .other
        }
    }
}
