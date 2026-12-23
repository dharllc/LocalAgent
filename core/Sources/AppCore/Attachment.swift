import Foundation

/// A file attached to a user message. See docs/spec/attachments.md.
///
/// An attachment is a snapshot: what was read from the file when it was attached, kept with
/// the message. Nothing here refers back to the file. In particular there is no path, only
/// the file's name, so nothing that holds an attachment can say where the file was.
public struct Attachment: Identifiable, Hashable, Codable, Sendable {
    /// What was attached. Raw values are the `message_attachments.kind` column values.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// A text file of any sort. `text` is the file's text.
        case text
        /// A PDF. `text` is the text extracted from it when it was attached.
        case pdf
        /// An image (M7): `data` holds it as it was stored, scaled to the limit and without
        /// its metadata, `mediaType` says how it is encoded, and there is no text.
        case image
        /// A video the video tool made (docs/spec/video-generation.md): `data` holds it as an
        /// MP4 (`video/mp4`), and there is no text. Never attached by the user, and never
        /// shown to a model.
        case video

        /// Whether an attachment of this kind is shown to the model as text.
        public var isTextual: Bool { self == .text || self == .pdf }
    }

    public var id: UUID
    public var kind: Kind
    /// The file's name: the last component of its path, and nothing more of the path.
    public var fileName: String
    /// The text the model is shown. Empty for a kind that is not textual.
    public var text: String
    /// The attachment's own bytes, for a kind that is not textual: an image, as the copy
    /// that was made of it when it was attached (never the original file's bytes). `nil` for
    /// text files and PDFs, whose bytes are not kept once their text has been read.
    public var data: Data?
    /// The media type of `data`: `image/png` or `image/jpeg`. `nil` when there is no `data`.
    public var mediaType: String?
    /// The size of the file when it was attached, in bytes. For an image, the size of the
    /// stored copy, which is what the app keeps and a model is shown.
    public var byteCount: Int
    /// Whether the user has hidden the picture: its row shows a gray box in its place until
    /// they show it again (docs/spec/image-generation.md, "Hiding an image"). Only an image
    /// the image tool made is ever hidden. It changes nothing of what a model is sent.
    public var isHidden: Bool

    public init(
        id: UUID = UUID(),
        kind: Kind,
        fileName: String,
        text: String = "",
        data: Data? = nil,
        mediaType: String? = nil,
        byteCount: Int,
        isHidden: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.text = text
        self.data = data
        self.mediaType = mediaType
        self.byteCount = byteCount
        self.isHidden = isHidden
    }
}

// MARK: - What the model is shown

extension Attachment {
    /// The attachment as the model is shown it, or `nil` for a kind that is not textual:
    ///
    ///     <attachment name="notes.txt">
    ///     the text
    ///     </attachment>
    ///
    /// The text is followed by a line feed unless it ends with one or is empty. So that a file cannot
    /// end its own block, `</attachment` in the text (in any letter case) is written
    /// `<\/attachment`, and text a tokenizer could come to read as `</attachment` has a
    /// backslash put after its `<` (``BlockEnd``). The name is written on one line, with `"`
    /// as `'`.
    ///
    /// The result depends only on the attachment, so a message renders the same every time,
    /// which is what lets the engine's prompt cache carry over from turn to turn.
    public var promptBlock: String? {
        guard kind.isTextual else { return nil }
        let body = Self.guarded(text)
        let ending = body.isEmpty || body.utf8.last == UInt8(ascii: "\n") ? "" : "\n"
        return "<attachment name=\"\(Self.promptName(fileName))\">\n" + body + ending + "</attachment>"
    }

    /// Roughly how many tokens the attachment adds to a prompt: one for every four bytes of
    /// `promptBlock` as UTF-8, rounded up. The real count depends on the model's tokenizer;
    /// this is for showing a size before a model has seen the text.
    public var approximateTokenCount: Int {
        ((promptBlock?.utf8.count ?? 0) + 3) / 4
    }

    /// `text` with every place that could end the block broken by a backslash.
    ///
    /// Written out as `</attachment` in plain letters of either case, it becomes
    /// `<\/attachment`, in small letters, as it always has. Anywhere else a tokenizer could
    /// come to read `</attachment` (``BlockEnd``), a backslash goes after the character that
    /// reads as `<` and nothing else is touched. Text with neither is returned as it is.
    private static func guarded(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var output = String.UnicodeScalarView()
        // Everything before `copied` is in `output` already.
        var copied = scalars.startIndex
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let opener = scalars[index]
            let next = scalars.index(after: index)
            guard BlockEnd.readsAsOpener(opener), let match = BlockEnd.match(in: scalars, from: next) else {
                index = next
                continue
            }
            if opener == "<", match.isPlain {
                output.append(contentsOf: scalars[copied..<index])
                output.append(contentsOf: BlockEnd.escaped)
                (copied, index) = (match.end, match.end)
            } else {
                output.append(contentsOf: scalars[copied..<next])
                output.append("\\")
                (copied, index) = (next, next)
            }
        }
        guard !output.isEmpty else { return text }
        output.append(contentsOf: scalars[copied...])
        return String(output)
    }

    /// A file name may hold a line break or a quotation mark. In the tag it is one line,
    /// inside double quotes: a quotation mark, or a character a tokenizer could come to
    /// read as one, is written `'`, and a control character or a line separator as a space.
    private static func promptName(_ name: String) -> String {
        let scalars = name.unicodeScalars.map { scalar -> Character in
            if BlockEnd.readsAsQuotationMark(scalar) { return "'" }
            return scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}"
                ? " " : Character(scalar)
        }
        return guarded(String(scalars))
    }
}

/// What could end an attachment's block from inside it: `</attachment`, as it is written
/// or as a tokenizer could come to read it. See docs/spec/attachments.md, "What the model
/// is shown".
///
/// A model is shown tokens, and a tokenizer may normalize text before it makes them. So
/// "the text holds no `</attachment`" has to be true of the text after that, not only of
/// the bytes. The normalizers of the tokenizer library the engine uses (swift-transformers:
/// NFC, NFD, NFKC, NFKD, Lowercase, StripAccents, Bert, Precompiled), alone or one after
/// another, can between them:
///
/// - change a letter's case;
/// - turn a character into the plain one it is a form of: a full-width or small `＜`, a
///   mathematical or circled letter, a letter with an accent (once its mark is dropped),
///   `≮` (which is `<` with a mark);
/// - drop a character altogether: a combining mark or variation selector, a format
///   character (zero-width joiner and non-joiner, zero-width space, soft hyphen, the tag
///   characters), a control character other than tab, line feed and carriage return, a
///   private-use or unassigned one, U+FFFD.
///
/// None of them takes a space, a tab or a line break out of the middle of a text, so a tag
/// broken by one of those stays broken. Text can therefore come to read as `</attachment`
/// only where, with every character that can be dropped left out and every other one
/// folded to its plain small form, it spells `</attachment`. That is what is looked for
/// here. The models the app is developed with do none of this to text, or only NFC, which
/// cannot make a `</attachment` that was not in the bytes; the rest is for a model whose
/// tokenizer does more.
///
/// What this cannot cover is a tokenizer with rules of its own beyond these: a `Replace`
/// rule in a model's tokenizer file can turn anything into anything.
enum BlockEnd {
    /// `<\/attachment`: what `</attachment` written in plain letters is replaced with.
    static let escaped = "<\\/attachment".unicodeScalars
    /// What has to follow a `<` for a block to end.
    private static let tail = Array("/attachment".unicodeScalars)

    /// Whether a tokenizer could come to read the scalar as `<`: `<` itself, `≮` (`<` and a
    /// combining mark), and the small and full-width forms `﹤` and `＜`. They are the only
    /// scalars whose folded form holds a `<`, which a test checks against the system's
    /// Unicode tables.
    static func readsAsOpener(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "<" || scalar == "\u{226E}" || scalar == "\u{FE64}" || scalar == "\u{FF1C}"
    }

    /// Whether a tokenizer could come to read the scalar as `"`: `"` itself and the
    /// full-width `＂`. The only two, which the same test checks.
    static func readsAsQuotationMark(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\"" || scalar == "\u{FF02}"
    }

    /// Whether what begins at `start` reads as `/attachment`, and where that ends.
    ///
    /// `isPlain` says it is written there in plain ASCII letters of either case with
    /// nothing in between, which is the one form the earlier rule looked for. `nil` when
    /// what begins at `start` does not read as `/attachment`.
    static func match(
        in scalars: String.UnicodeScalarView,
        from start: String.UnicodeScalarView.Index
    ) -> (end: String.UnicodeScalarView.Index, isPlain: Bool)? {
        var wanted = ArraySlice(tail)
        var isPlain = true
        var index = start
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if isDropped(scalar) {
                isPlain = false
            } else if scalar.isASCII {
                guard small(scalar) == wanted.first else { return nil }
                wanted.removeFirst()
            } else {
                isPlain = false
                for folded in fold(scalar) {
                    guard folded == wanted.first else { return nil }
                    wanted.removeFirst()
                    // A scalar may fold to more than is left to match ("℡" is "tel").
                    if wanted.isEmpty { break }
                }
            }
            if wanted.isEmpty { return (index, isPlain) }
        }
        return nil
    }

    /// Whether a normalizer may take the scalar out of the text altogether.
    static func isDropped(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark, .format, .privateUse, .unassigned:
            true
        case .control:
            // Tab, line feed and carriage return become a space at most.
            scalar != "\t" && scalar != "\n" && scalar != "\r"
        default:
            scalar == "\u{FFFD}"
        }
    }

    /// An ASCII capital as its small letter; any other scalar as it is.
    private static func small(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        ("A"..."Z").contains(scalar) ? Unicode.Scalar(UInt8(scalar.value) + 32) : scalar
    }

    /// The plain small form of a scalar that is not ASCII: taken apart as far as Unicode
    /// takes it (compatibility decomposition), in small letters, taken apart again, and
    /// without what can be dropped. `＜` is `<`, `Ａ` and `𝐚` are `a`, `é` is `e`.
    private static func fold(_ scalar: Unicode.Scalar) -> [Unicode.Scalar] {
        String(scalar).decomposedStringWithCompatibilityMapping.lowercased().decomposedStringWithCompatibilityMapping
            .unicodeScalars.filter { !isDropped($0) }
    }
}

extension ChatMessage {
    /// The text the model is shown for this message: each textual attachment as a named
    /// block, in order, and then what the user typed, all separated by an empty line.
    ///
    ///     <attachment name="notes.txt">
    ///     the text of the first file
    ///     </attachment>
    ///
    ///     <attachment name="report.pdf">
    ///     the text of the second
    ///     </attachment>
    ///
    ///     What do these have in common?
    ///
    /// A message with no textual attachment is its `content`, unchanged. With attachments
    /// and nothing typed, it is the blocks alone.
    ///
    /// This is the one place that decides it. Everything that needs "what the model sees"
    /// for a message uses it: the prompt handed to a chat template, the record the prompt
    /// cache is compared with, and every token count and bound.
    ///
    /// An image adds nothing to it. So the text is the same for every model, whether or not
    /// the model is shown the message's images: see ``promptImages`` and
    /// ``shown(toModelTakingImages:)``.
    public var promptText: String {
        let blocks = attachments.compactMap(\.promptBlock)
        guard !blocks.isEmpty else { return content }
        let typed = content.allSatisfy(\.isWhitespace) ? [] : [content]
        return (blocks + typed).joined(separator: "\n\n")
    }

    /// The images the model is shown with this message, in the order they were attached.
    /// They are handed to the model beside ``promptText``, never inside it.
    public var promptImages: [Attachment] {
        attachments.filter { $0.kind == .image }
    }

    /// The message as a model is sent it: whole for a model that takes images, and without
    /// its images for one that does not. Everything else about the message is unchanged,
    /// its text to the byte.
    ///
    /// This is the one place that decides which images a model sees. The inference service
    /// applies it to every message of a request before the engine is given it, so nothing
    /// below the service ever holds an image the model is not shown, and the transcript
    /// uses the same rule to say so on a chip (docs/spec/attachments.md, "Images").
    public func shown(toModelTakingImages takesImages: Bool) -> ChatMessage {
        guard !takesImages, !promptImages.isEmpty else { return self }
        var copy = self
        copy.attachments.removeAll { $0.kind == .image }
        return copy
    }
}

// MARK: - Limits and refusals

/// How much may be attached. See docs/spec/attachments.md, "Limits".
public struct AttachmentLimits: Hashable, Sendable {
    /// The largest file that is read at all, in bytes, and the most data a pasted picture
    /// may be.
    public var maxFileBytes: Int
    /// The most text one attachment may hold, in bytes of UTF-8. For a text file that is
    /// the text itself; for a PDF, the text extracted from it.
    public var maxTextBytes: Int
    /// The most attachments one message may have.
    public var maxAttachmentsPerMessage: Int
    /// The longer side of a stored image, in pixels. A larger image is scaled down to it.
    public var maxImageSide: Int
    /// The most pixels an image file may have and still be opened. Decoding takes memory
    /// in proportion to them, whatever the file's size.
    public var maxImagePixels: Int
    /// The most bytes a stored image may take as a PNG. An opaque image over it is stored
    /// as a JPEG instead.
    public var maxLosslessImageBytes: Int

    public init(
        maxFileBytes: Int,
        maxTextBytes: Int,
        maxAttachmentsPerMessage: Int,
        maxImageSide: Int = 2048,
        maxImagePixels: Int = 100_000_000,
        maxLosslessImageBytes: Int = 2_000_000
    ) {
        self.maxFileBytes = maxFileBytes
        self.maxTextBytes = maxTextBytes
        self.maxAttachmentsPerMessage = maxAttachmentsPerMessage
        self.maxImageSide = maxImageSide
        self.maxImagePixels = maxImagePixels
        self.maxLosslessImageBytes = maxLosslessImageBytes
    }

    /// What the app uses: files up to 50 MB, up to 1 MB of text each, ten to a message;
    /// images of up to 100 megapixels, stored at no more than 2,048 pixels on the longer
    /// side, as a PNG of no more than 2 MB or else as a JPEG.
    public static let standard = AttachmentLimits(
        maxFileBytes: 50_000_000,
        maxTextBytes: 1_000_000,
        maxAttachmentsPerMessage: 10
    )
}

/// Why a file was not attached. Each case carries the file's name, never its path.
public enum AttachmentRefusal: Error, Hashable, Sendable {
    /// Not a file on this Mac (a web address dragged from a browser, say). Nothing is fetched.
    case notAFile
    /// A folder, or a package the Finder shows as one file.
    case folder(name: String)
    /// Missing, not permitted, or not a regular file.
    case unreadable(name: String)
    case empty(name: String)
    case tooLarge(name: String, bytes: Int, limit: Int)
    /// An image in a format that is not attached (a camera's raw file, a Photoshop
    /// document). `format` names it when the system can.
    case imageFormat(name: String, format: String?)
    /// An image that could not be decoded: damaged, or not the image its name says it is.
    case unreadableImage(name: String)
    /// An image with more pixels than are opened.
    case imageTooLarge(name: String, pixels: Int, limit: Int)
    /// Neither text, a PDF nor an image.
    case notText(name: String)
    /// A PDF that could not be opened: damaged, or protected by a password.
    case unreadablePDF(name: String)
    /// A PDF with no text in it, which is what a scan is.
    case pdfWithoutText(name: String)
    /// More text than one attachment may hold. `bytes` is how much, for a text file, which
    /// is measured whole. For a PDF it is `nil`: its pages stop being read as soon as the
    /// limit is passed, so how much text the whole document has is never known.
    case textTooLong(name: String, bytes: Int?, limit: Int)
    /// The message already has as many attachments as it may.
    case tooMany(limit: Int)

    /// A plain explanation for the line above the composer.
    public var userMessage: String {
        switch self {
        case .notAFile:
            return "Only files on this Mac can be attached."
        case .folder(let name):
            return "\(name) is a folder. Attach the files in it instead."
        case .unreadable(let name):
            return "\(name) could not be read."
        case .empty(let name):
            return "\(name) is empty."
        case .tooLarge(let name, let bytes, let limit):
            return "\(name) is too large to attach (\(Self.size(bytes)); the limit is \(Self.size(limit)))."
        case .imageFormat(let name, let format):
            let kind = format.map { " (\($0))" } ?? ""
            return "\(name) is an image in a format that cannot be attached\(kind). "
                + "PNG, JPEG, HEIC, TIFF, GIF, WebP, AVIF and BMP images can."
        case .unreadableImage(let name):
            return "\(name) could not be opened as an image. It may be damaged."
        case .imageTooLarge(let name, let pixels, let limit):
            return "\(name) is too large to attach (\(Self.megapixels(pixels)) megapixels; "
                + "the limit is \(Self.megapixels(limit)))."
        case .notText(let name):
            return "\(name) is not a text file, a PDF or an image, so it cannot be attached."
        case .unreadablePDF(let name):
            return "\(name) could not be opened. It may be damaged or protected by a password."
        case .pdfWithoutText(let name):
            return "\(name) has no text that can be read. It may be a scan."
        case .textTooLong(let name, let bytes, let limit):
            let measured = bytes.map { "\(Self.size($0)); " } ?? ""
            return "\(name) has too much text to attach (\(measured)the limit is \(Self.size(limit)))."
        case .tooMany(let limit):
            return "A message can have at most \(limit) attachments."
        }
    }

    private static func size(_ bytes: Int) -> String {
        Int64(bytes).formatted(.byteCount(style: .file))
    }

    /// Whole megapixels, rounded up, so an image just over the limit does not read as at it.
    private static func megapixels(_ pixels: Int) -> String {
        ((pixels + 999_999) / 1_000_000).formatted()
    }
}
