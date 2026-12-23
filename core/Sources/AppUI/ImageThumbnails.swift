import AppCore
import CoreGraphics
import Foundation

/// The small pictures on the chips of image attachments, decoded once each and kept while
/// the chat is open.
///
/// A chip is drawn again whenever its row is, and decoding a stored image for each drawing
/// would be slow. So the first drawing decodes it at chip size and later ones reuse that.
/// Everything is held in memory only, by the chat it belongs to, and is let go with it:
/// nothing here writes a file, in either privacy mode.
@MainActor
final class ImageThumbnails {
    /// The longer side of a thumbnail in pixels: a chip's picture is 32 points across, on
    /// a display with two or three pixels to the point.
    static let side = 96

    private var decoded: [UUID: CGImage] = [:]

    /// How many thumbnails are held. For tests.
    var count: Int { decoded.count }

    /// The picture for an attachment's chip, or `nil` when the attachment is not an image
    /// or its bytes cannot be decoded.
    func thumbnail(for attachment: Attachment) -> CGImage? {
        if let known = decoded[attachment.id] { return known }
        guard attachment.kind == .image, let data = attachment.data,
            let image = ImageNormalizer.image(from: data, maxSide: Self.side)
        else { return nil }
        decoded[attachment.id] = image
        return image
    }

    /// Lets go of every picture: the chat was closed.
    func removeAll() {
        decoded.removeAll()
    }
}
