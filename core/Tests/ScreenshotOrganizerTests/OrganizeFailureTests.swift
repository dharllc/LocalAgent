import AppCore
import Darwin
import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Why a screenshot was not organized")
struct OrganizeFailureTests {
    static let all: [OrganizeFailure] = [
        .vanished, .stillChanging, .cancelled, .unreadable(permission: false), .unreadable(permission: true),
        .tooLarge(bytes: 60_000_000, limit: 50_000_000), .notAnImage, .unsupportedImage(format: "Photoshop image"),
        .unsupportedImage(format: nil), .imageTooLarge(pixels: 120_000_001, limit: 100_000_000),
        .modelUnavailable("No installed model takes images."), .inference(.imagesNotSupported),
        .malformedAnswer(.notJSON), .cannotCreateFolder(permission: false), .cannotCreateFolder(permission: true),
        .moveFailed(code: EROFS), .copyFailed(permission: false), .copyFailed(permission: true), .copyMismatch,
        .noFreeName, .stateUnavailable, .folderUnreadable(path: "/Users/someone/Desktop", permission: false),
        .folderUnreadable(path: "/Users/someone/Desktop", permission: true),
        .invalidSettings("The settings are wrong."),
        .launchAgent("launchctl said no."),
    ]

    @Test("Every failure has a sentence of its own")
    func messages() {
        let messages = Self.all.map(\.message)
        #expect(Set(messages).count == messages.count)
        for message in messages {
            #expect(message.hasSuffix(".") || message.hasSuffix(")."), "\(message)")
        }
    }

    @Test("The sentences say what happened and what to do")
    func wording() {
        #expect(OrganizeFailure.vanished.message == "It was moved or deleted before it could be organized.")
        #expect(OrganizeFailure.tooLarge(bytes: 60_000_000, limit: 50_000_000).message.contains("60 MB"))
        #expect(OrganizeFailure.tooLarge(bytes: 60_000_000, limit: 50_000_000).message.contains("50 MB"))
        #expect(
            OrganizeFailure.unsupportedImage(format: "Photoshop image").message
                == "It is an image in a format that cannot be classified (Photoshop image)."
        )
        #expect(
            OrganizeFailure.unsupportedImage(format: nil).message
                == "It is an image in a format that cannot be classified."
        )
        #expect(
            OrganizeFailure.imageTooLarge(pixels: 120_000_001, limit: 100_000_000).message.contains("121 megapixels")
        )
        #expect(OrganizeFailure.imageTooLarge(pixels: 120_000_001, limit: 100_000_000).message.contains("limit is 100"))
        #expect(
            OrganizeFailure.modelUnavailable("No installed model takes images.").message
                == "No installed model takes images."
        )
        #expect(
            OrganizeFailure.inference(.imagesNotSupported).message
                == "The model could not classify it: " + InferenceError.imagesNotSupported.userMessage
        )
        #expect(
            OrganizeFailure.malformedAnswer(.notJSON).message
                == "The model's answer could not be used (it was not a JSON object)."
        )
        #expect(OrganizeFailure.moveFailed(code: EROFS).message == "It could not be moved (Read-only file system).")
        #expect(OrganizeFailure.copyMismatch.message.contains("The original is untouched."))
        #expect(OrganizeFailure.copyFailed(permission: false).message.contains("The original is untouched."))
        #expect(
            OrganizeFailure.folderUnreadable(path: "/Users/someone/Desktop", permission: false).message
                == "/Users/someone/Desktop could not be read. Check that the folder exists."
        )
        #expect(OrganizeFailure.invalidSettings("The settings are wrong.").message == "The settings are wrong.")
        #expect(OrganizeFailure.launchAgent("launchctl said no.").message == "launchctl said no.")
    }

    @Test("A refusal by macOS says where to allow it")
    func privacyAdvice() {
        let refused: [OrganizeFailure] = [
            .unreadable(permission: true), .cannotCreateFolder(permission: true), .copyFailed(permission: true),
            .folderUnreadable(path: "/Users/someone/Desktop", permission: true),
        ]
        for failure in refused {
            #expect(failure.message.contains(OrganizeFailure.privacyAdvice), "\(failure)")
            #expect(failure.message.contains("macOS did not allow"), "\(failure)")
        }
        #expect(OrganizeFailure.privacyAdvice.contains("System Settings > Privacy & Security > Files and Folders"))
        #expect(!OrganizeFailure.unreadable(permission: false).message.contains(OrganizeFailure.privacyAdvice))
    }

    @Test("What can never succeed is not tried again, and everything else is")
    func retryable() {
        let never: [OrganizeFailure] = [
            .tooLarge(bytes: 2, limit: 1), .notAnImage, .unsupportedImage(format: nil),
            .imageTooLarge(pixels: 2, limit: 1),
            .noFreeName, .invalidSettings("x"),
        ]
        for failure in Self.all {
            #expect(failure.isRetryable == !never.contains { sameCase($0, failure) }, "\(failure)")
        }
        #expect(never.allSatisfy { !$0.isRetryable })
        #expect(OrganizeFailure.modelUnavailable("x").isRetryable)
        #expect(OrganizeFailure.malformedAnswer(.empty).isRetryable)
    }

    @Test("A failure that says nothing about the file is not remembered against it")
    func recorded() {
        #expect(!OrganizeFailure.vanished.isRecorded)
        #expect(!OrganizeFailure.cancelled.isRecorded)
        #expect(OrganizeFailure.stillChanging.isRecorded)
        #expect(OrganizeFailure.notAnImage.isRecorded)
    }

    /// Whether two failures are the same case, whatever they carry.
    private func sameCase(_ first: OrganizeFailure, _ second: OrganizeFailure) -> Bool {
        String(describing: first).prefix { $0 != "(" } == String(describing: second).prefix { $0 != "(" }
    }
}
