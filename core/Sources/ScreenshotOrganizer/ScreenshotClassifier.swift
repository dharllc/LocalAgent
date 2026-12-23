import AppCore
import Foundation
import Inference

/// Classifies one screenshot. The organizer talks to this, so its file handling is tested
/// with a classifier that answers from a script.
public protocol ScreenshotClassifying: Sendable {
    /// - Parameters:
    ///   - image: The screenshot, as the copy the app shows a model.
    ///   - sourceExtension: The file's extension, which a filename must not repeat.
    ///   - existingCategories: The category folders the destination already has.
    func classify(
        _ image: Attachment,
        sourceExtension: String,
        existingCategories: [String]
    ) async throws(OrganizeFailure) -> Classification
}

/// Classifies with a local vision model, through the app's inference service: the same
/// service, engine and image path a chat uses. Nothing here loads a model or touches MLX.
///
/// Each screenshot is a conversation of its own, discarded as soon as it is answered, so
/// no screenshot is in the prompt of the next and no prompt cache is kept.
public struct ModelClassifier: ScreenshotClassifying {
    public var inference: any InferenceServing
    public var model: ModelDescriptor
    /// The owner's own instructions, added to the system prompt.
    public var instructions: String
    /// The most tokens a reply may take, thinking included.
    public var maxTokens: Int
    /// How many times the model is asked before its answer is given up on.
    public var attempts: Int

    public init(
        inference: any InferenceServing,
        model: ModelDescriptor,
        instructions: String = "",
        maxTokens: Int = 2048,
        attempts: Int = 2
    ) {
        self.inference = inference
        self.model = model
        self.instructions = instructions
        self.maxTokens = maxTokens
        self.attempts = attempts
    }

    public func classify(
        _ image: Attachment,
        sourceExtension: String,
        existingCategories: [String]
    ) async throws(OrganizeFailure) -> Classification {
        var problem = ClassificationProblem.empty
        var classification: Classification?
        for attempt in 0..<attempts where classification == nil {
            let answer = try await answer(about: image, existingCategories: existingCategories, reminder: attempt > 0)
            do {
                classification = try ClassificationParser.parse(answer, sourceExtension: sourceExtension)
            } catch {
                problem = error
            }
        }
        guard let classification else { throw .malformedAnswer(problem) }
        return classification
    }

    /// The settings a classification is made with: the model's own defaults, since a model
    /// answers best the way its makers set it up, with a limit on the reply's length.
    var settings: GenerationSettings {
        var settings = GenerationSettings.resolve(modelDefaults: model.generationDefaults)
        settings.maxTokens = maxTokens
        return settings
    }

    /// The model's answer text, without its thinking.
    private func answer(
        about image: Attachment,
        existingCategories: [String],
        reminder: Bool
    ) async throws(OrganizeFailure) -> String {
        let conversation = UUID()
        let request = GenerationRequest(
            conversationID: conversation,
            messages: [
                ChatMessage(role: .system, content: ClassificationPrompt.system(instructions: instructions)),
                ChatMessage(
                    role: .user,
                    content: ClassificationPrompt.request(existingCategories: existingCategories, reminder: reminder),
                    attachments: [image]
                ),
            ],
            settings: settings
        )
        var text = ""
        var failure: InferenceError?
        for await event in inference.generate(request, using: model) {
            switch event {
            case .text(let piece): text += piece
            case .failed(let error, _): failure = error
            default: break
            }
        }
        await inference.discardConversation(conversation)
        if Task.isCancelled { throw .cancelled }
        if let failure { throw .inference(failure) }
        return text
    }
}
