import AppCore
import Foundation

/// Reads a screenshot file as the image a model is shown.
///
/// It is the copy a chat makes of an attached image (`ImageNormalizer`): decoded, scaled to
/// the app's limit and encoded again from the pixels alone, in memory. The file is read
/// once, and never more of it than the size limit and one byte; nothing is written.
enum ScreenshotImage {
    /// What the image is called to the model. The file's own name is not passed on: it
    /// says when the screenshot was taken and nothing about what it shows.
    static let promptName = "screenshot"

    static func attachment(
        at path: String,
        fileSystem: FileSystem,
        limits: AttachmentLimits
    ) throws(OrganizeFailure) -> Attachment {
        let data: Data
        do {
            data = try fileSystem.read(path, limits.maxFileBytes)
        } catch {
            throw .unreadable(permission: FileSystem.isPermission(error))
        }
        guard data.count <= limits.maxFileBytes else { throw .tooLarge(bytes: data.count, limit: limits.maxFileBytes) }
        switch ImageNormalizer(limits: limits).normalize(data) {
        case .success(let stored):
            return Attachment(
                kind: .image,
                fileName: "\(promptName).\(stored.fileExtension)",
                data: stored.data,
                mediaType: stored.mediaType,
                byteCount: stored.data.count
            )
        case .failure(.notAnImage), .failure(.unreadable):
            throw .notAnImage
        case .failure(.format(let format)):
            throw .unsupportedImage(format: format)
        case .failure(.tooLarge(let pixels)):
            throw .imageTooLarge(pixels: pixels, limit: limits.maxImagePixels)
        }
    }
}
