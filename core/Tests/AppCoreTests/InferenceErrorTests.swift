import AppCore
import Foundation
import Testing

@Suite struct InferenceErrorTests {
    /// One of every case. `userMessageForEveryCase` switches over these exhaustively, so a
    /// new case does not compile until it has an expected message here.
    static let everyCase: [InferenceError] = [
        .modelFilesMissing(detail: "config.json"),
        .unsupportedArchitecture(modelType: "mamba"),
        .insufficientMemory(requiredBytes: 16 * gibibyte, availableBytes: 8 * gibibyte),
        .noChatTemplate,
        .modelUnavailable(reason: "GGUF models are not supported."),
        .loadFailed(detail: "weights are corrupt"),
        .generationFailed(detail: "the engine stopped"),
        .promptTooLong(promptTokens: 5200, limit: 3072),
        .toolsNotSupported,
        .imagesNotSupported,
        .singleImageOnly,
    ]

    static let gibibyte: Int64 = 1024 * 1024 * 1024

    /// Formats a byte count the way the memory message is specified to: binary units.
    static func memoryString(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: userMessage

    @Test(arguments: everyCase)
    func userMessageForEveryCase(error: InferenceError) {
        let expected: String
        switch error {
        case .modelFilesMissing:
            expected = "The model's files are missing or incomplete (config.json)."
        case .unsupportedArchitecture:
            expected = "This model's architecture (mamba) is not supported by MLX."
        case .insufficientMemory(let required, let available):
            let need = Self.memoryString(required)
            let have = Self.memoryString(available)
            expected = "Not enough memory to load this model: it needs about \(need) and this Mac has \(have)."
        case .noChatTemplate:
            expected = "This model has no chat template, so it cannot be used for chat."
        case .modelUnavailable:
            expected = "GGUF models are not supported."
        case .loadFailed:
            expected = "The model could not be loaded (weights are corrupt)."
        case .generationFailed:
            expected = "Generation stopped unexpectedly (the engine stopped)."
        case .promptTooLong:
            expected =
                "This message is too long for the model's context window: "
                + "it takes 5200 tokens and there is room for 3072."
        case .toolsNotSupported:
            expected =
                "This model cannot use tools: its chat template has no tool support. "
                + "Choose another model for an agent chat."
        case .imagesNotSupported:
            expected =
                "This model cannot take images. Remove the image from the message, "
                + "or choose a model marked Images."
        case .singleImageOnly:
            expected =
                "This model takes only one image in a conversation, and this one has more. "
                + "Start a new chat for another image, or choose another model."
        }
        #expect(error.userMessage == expected)
    }

    @Test func everyCaseListHasOneOfEachCase() {
        #expect(Self.everyCase.count == 11)
        #expect(Set(Self.everyCase.map(\.userMessage)).count == 11)
    }

    /// The catalog's reason is shown as is: no prefix, no added punctuation.
    @Test func modelUnavailableShowsTheReasonVerbatim() {
        let reason = "Still downloading: 3 of 7 files"
        #expect(InferenceError.modelUnavailable(reason: reason).userMessage == reason)
        #expect(InferenceError.modelUnavailable(reason: "").userMessage.isEmpty)
    }

    /// What the model needs comes first and what the Mac has second, and they are not swapped.
    @Test func insufficientMemoryNamesRequiredBeforeAvailable() throws {
        let need = Self.memoryString(16 * Self.gibibyte)
        let have = Self.memoryString(8 * Self.gibibyte)
        try #require(need != have)

        let message = InferenceError.insufficientMemory(
            requiredBytes: 16 * Self.gibibyte,
            availableBytes: 8 * Self.gibibyte
        ).userMessage
        #expect(message.contains("needs about \(need) "))
        #expect(message.hasSuffix("this Mac has \(have)."))
    }

    /// Memory is reported in binary units (16 GiB reads as 16 GB), matching how macOS
    /// describes installed memory. Decimal units would read as 17.18 GB.
    @Test func insufficientMemoryUsesBinaryUnits() {
        let decimal = ByteCountFormatter()
        decimal.countStyle = .file
        let decimalString = decimal.string(fromByteCount: 16 * Self.gibibyte)

        let message = InferenceError.insufficientMemory(
            requiredBytes: 16 * Self.gibibyte,
            availableBytes: 16 * Self.gibibyte
        ).userMessage
        #expect(message.contains(Self.memoryString(16 * Self.gibibyte)))
        #expect(!message.contains(decimalString))
    }

    @Test func detailChangesTheMessage() {
        #expect(
            InferenceError.modelFilesMissing(detail: "tokenizer.json").userMessage
                == "The model's files are missing or incomplete (tokenizer.json)."
        )
        #expect(
            InferenceError.unsupportedArchitecture(modelType: "rwkv").userMessage
                == "This model's architecture (rwkv) is not supported by MLX."
        )
    }

    // MARK: LocalizedError

    @Test(arguments: everyCase)
    func errorDescriptionIsTheUserMessage(error: InferenceError) {
        #expect(error.errorDescription == error.userMessage)
    }

    /// Code that only has an `any Error` still gets the plain explanation, not a generic
    /// "The operation couldn't be completed".
    @Test(arguments: everyCase)
    func localizedDescriptionIsTheUserMessage(error: InferenceError) {
        let erased: any Error = error
        #expect(erased.localizedDescription == error.userMessage)
    }

    @Test func canBeThrownAndCaughtAsItself() {
        #expect(throws: InferenceError.noChatTemplate) {
            throw InferenceError.noChatTemplate
        }
    }

    // MARK: Equality and coding

    @Test func equalityComparesAssociatedValues() {
        #expect(InferenceError.loadFailed(detail: "a") == .loadFailed(detail: "a"))
        #expect(InferenceError.loadFailed(detail: "a") != .loadFailed(detail: "b"))
        #expect(InferenceError.loadFailed(detail: "a") != .generationFailed(detail: "a"))
        #expect(
            InferenceError.insufficientMemory(requiredBytes: 2, availableBytes: 1)
                != .insufficientMemory(requiredBytes: 1, availableBytes: 2)
        )
        #expect(Set(Self.everyCase + Self.everyCase).count == 11)
        #expect(
            InferenceError.promptTooLong(promptTokens: 2, limit: 1) != .promptTooLong(promptTokens: 1, limit: 2)
        )
    }

    @Test(arguments: everyCase)
    func codableRoundTripPreservesTheCaseAndPayload(error: InferenceError) throws {
        #expect(try roundTrip(error) == error)
    }
}
