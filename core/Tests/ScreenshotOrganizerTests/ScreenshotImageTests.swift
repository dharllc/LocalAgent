import AppCore
import Darwin
import Foundation
import ImageTestSupport
import Testing
import UniformTypeIdentifiers

@testable import ScreenshotOrganizer

@Suite("Reading a screenshot as the image a model is shown")
struct ScreenshotImageTests {
    let scratch = Scratch()

    private func attachment(
        _ path: String,
        limits: AttachmentLimits = .standard,
        fileSystem: FileSystem = .system
    ) throws(OrganizeFailure) -> AppCore.Attachment {
        try ScreenshotImage.attachment(at: path, fileSystem: fileSystem, limits: limits)
    }

    private func failure(_ path: String, limits: AttachmentLimits = .standard) -> OrganizeFailure? {
        do {
            _ = try attachment(path, limits: limits)
            return nil
        } catch {
            return error
        }
    }

    private func limits(fileBytes: Int = 50_000_000, pixels: Int = 100_000_000) -> AttachmentLimits {
        AttachmentLimits(
            maxFileBytes: fileBytes,
            maxTextBytes: 1_000_000,
            maxAttachmentsPerMessage: 10,
            maxImagePixels: pixels
        )
    }

    @Test("A PNG becomes the app's own copy of it, named for what it is and not for its file")
    func png() throws {
        let file = scratch.file("Screenshot 2026-12-19 at 10.15.30.png", TestImage.file(.png, width: 40, height: 20))
        let attachment = try attachment(file)

        #expect(attachment.kind == .image)
        #expect(attachment.fileName == "screenshot.png")
        #expect(attachment.mediaType == "image/png")
        #expect(attachment.byteCount == attachment.data?.count)
        #expect(TestImage.size(of: try #require(attachment.data)) == [40, 20])
    }

    @Test("A photograph's format is kept as a JPEG, and its metadata is not passed on")
    func jpeg() throws {
        let file = scratch.file("Screenshot.jpeg", TestImage.photographWithMetadata(.jpeg))
        let attachment = try attachment(file)

        #expect(attachment.fileName == "screenshot.jpg")
        #expect(attachment.mediaType == "image/jpeg")
        let data = try #require(attachment.data)
        for marker in TestImage.metadataMarkers {
            #expect(data.range(of: Data(marker.utf8)) == nil, "\(marker)")
        }
    }

    @Test("A file that is not there, or may not be read, is unreadable")
    func unreadable() {
        #expect(failure(scratch.path + "/missing.png") == .unreadable(permission: false))

        let secret = scratch.file("Screenshot secret.png")
        chmod(secret, 0)
        defer { chmod(secret, 0o644) }
        #expect(failure(secret) == .unreadable(permission: true))
    }

    @Test("A file over the size limit is refused, and no more of it is read than the limit and one byte")
    func tooLarge() {
        let file = scratch.file("Screenshot big.png", Data(repeating: 7, count: 5000))
        #expect(failure(file, limits: limits(fileBytes: 100)) == .tooLarge(bytes: 101, limit: 100))
        #expect(failure(file, limits: limits(fileBytes: 5000)) == .notAnImage)
    }

    @Test("Bytes that are not an image, and an image cut short, are not one")
    func notAnImage() {
        #expect(failure(scratch.file("Screenshot words.png", Data("plain words".utf8))) == .notAnImage)
        #expect(failure(scratch.file("Screenshot empty.png", Data())) == .notAnImage)
        let cut = TestImage.file(.png, width: 200, height: 100).prefix(40)
        #expect(failure(scratch.file("Screenshot cut.png", Data(cut))) == .notAnImage)
    }

    @Test("An image in a format the app does not show a model is refused, with the format's name")
    func unsupportedFormat() throws {
        let type = try #require(UTType("com.adobe.photoshop-image"))
        let file = scratch.file("Screenshot layers.png", TestImage.file(type))
        #expect(failure(file) == .unsupportedImage(format: type.localizedDescription))
    }

    @Test("An image with more pixels than are opened is refused")
    func tooManyPixels() {
        let file = scratch.file("Screenshot wide.png", TestImage.file(.png, width: 40, height: 20))
        #expect(failure(file, limits: limits(pixels: 799)) == .imageTooLarge(pixels: 800, limit: 799))
    }
}
