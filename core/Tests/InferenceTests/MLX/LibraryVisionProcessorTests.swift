import Foundation
import MLX
import MLXLMCommon
import MLXVLM
import Synchronization
import Testing

@testable import Inference

/// What the engine library's vision input processors do with a conversation, found out by
/// running them: each processor in `LibraryVisionProcessors` is built by the library's own
/// registry and handed a conversation with a system prompt, an earlier turn and a tool,
/// with a tokenizer that records what it is asked. No model and no weights are involved: a
/// processor needs a tokenizer and its configuration, and for a conversation in words it
/// touches no image.
///
/// This is how the record is held to the library. It fails when a processor does something
/// other than what is recorded of it, and when the library is upgraded, until the record is
/// read again. What it cannot show is what a model then makes of the prompt: that needs
/// weights (`VisionModelTests`).
@Suite struct LibraryVisionProcessorTests {
    /// A tokenizer that records what it is asked to tokenize, and how.
    final class RecordingTokenizer: MLXLMCommon.Tokenizer {
        struct Asked: Sendable {
            /// Text tokenized as it is, with no chat template.
            var encoded: [String] = []
            /// The roles of the messages of each conversation rendered through the chat
            /// template.
            var templatedRoles: [[String]] = []
            /// How many tools each of those renderings was given.
            var templatedTools: [Int] = []
        }

        let asked = Mutex(Asked())

        func encode(text: String, addSpecialTokens: Bool) -> [Int] {
            asked.withLock { $0.encoded.append(text) }
            return text.split(separator: " ").map { _ in 7 }
        }

        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
            tokenIds.map { "\($0)" }.joined(separator: " ")
        }

        func convertTokenToId(_ token: String) -> Int? { nil }
        func convertIdToToken(_ id: Int) -> String? { nil }
        var bosToken: String? { nil }
        var eosToken: String? { nil }
        var unknownToken: String? { nil }

        func applyChatTemplate(
            messages: [[String: any Sendable]],
            tools: [[String: any Sendable]]?,
            additionalContext: [String: any Sendable]?
        ) throws -> [Int] {
            asked.withLock {
                $0.templatedRoles.append(messages.map { $0["role"] as? String ?? "?" })
                $0.templatedTools.append(tools?.count ?? 0)
            }
            return [1, 2, 3, 4, 5]
        }
    }

    enum ProbeError: Error {
        case noConfiguration(String)
    }

    /// Builds a processor through the library's registry. Its configuration is made up:
    /// the registry is asked with an empty one, and whatever it says is missing or of the
    /// wrong kind is filled in with a placeholder, until it is satisfied. The values do
    /// not matter here: they describe how an image is prepared, and no image is.
    static func makeProcessor(_ name: String, tokenizer: RecordingTokenizer) async throws -> any UserInputProcessor {
        // A prepared prompt is an MLX array, and MLX looks for its shaders when the first one is made.
        ModelTests.locateMetalLibrary()
        var root: [String: Any] = ["processor_class": name]
        for _ in 0..<96 {
            let data = try JSONSerialization.data(withJSONObject: root)
            do {
                return try await VLMProcessorTypeRegistry.shared.createModel(
                    configuration: data,
                    processorType: name,
                    tokenizer: tokenizer
                )
            } catch DecodingError.keyNotFound(let key, let context) {
                root = set(1, at: context.codingPath.map(Step.init) + [Step(key)], in: root) as? [String: Any] ?? root
            } catch DecodingError.typeMismatch(let type, let context) {
                let value = placeholder(for: type)
                root = set(value, at: context.codingPath.map(Step.init), in: root) as? [String: Any] ?? root
            } catch DecodingError.valueNotFound(let type, let context) {
                let value = placeholder(for: type)
                root = set(value, at: context.codingPath.map(Step.init), in: root) as? [String: Any] ?? root
            }
        }
        throw ProbeError.noConfiguration(name)
    }

    /// One step of a path into a JSON value: a key, or a place in a list.
    struct Step {
        var key: String
        var index: Int?

        init(_ key: any CodingKey) {
            self.key = key.stringValue
            index = key.intValue
        }
    }

    /// A value of the kind a decoder said it wanted.
    static func placeholder(for type: Any.Type) -> Any {
        let name = String(describing: type)
        if name.hasPrefix("Array") { return [1, 1, 1] }
        if name.hasPrefix("Dictionary") { return [String: Any]() }
        if name == "String" { return "x" }
        if name == "Bool" { return true }
        return 1
    }

    /// `json` with `value` at `path`, making the objects on the way.
    static func set(_ value: Any, at path: [Step], in json: Any) -> Any {
        guard let step = path.first else { return value }
        let rest = Array(path.dropFirst())
        if let index = step.index, var list = json as? [Any], list.indices.contains(index) {
            list[index] = set(value, at: rest, in: list[index])
            return list
        }
        var object = json as? [String: Any] ?? [:]
        object[step.key] = set(value, at: rest, in: object[step.key] ?? [String: Any]())
        return object
    }

    static let system = "SYSTEM-PROMPT stay in character"
    static let first = "FIRST-QUESTION about the weather"
    static let answer = "FIRST-ANSWER it rains"
    static let last = "LAST-QUESTION and tomorrow"
    static let tool: ToolSpec = [
        "type": "function",
        "function": ["name": "get_weather", "description": "The weather", "parameters": ["type": "object"]]
            as [String: any Sendable],
    ]

    /// A conversation as the app hands one to a processor on a follow-up turn in words: a
    /// system prompt, an earlier exchange, the new message, and a tool.
    static var conversation: UserInput {
        UserInput(
            chat: [.system(system), .user(first), .assistant(answer), .user(last)],
            processing: .init(),
            tools: [tool]
        )
    }

    /// What a processor did with the conversation.
    struct Observed: Equatable {
        var conversation: LibraryVisionProcessors.Conversation?
        /// Whether the prepared input carries an attention mask. `nil` when nothing was
        /// prepared.
        var hasMask: Bool?
        var refusedForLackOfAnImage = false
    }

    static func observe(_ name: String) async throws -> Observed {
        let tokenizer = RecordingTokenizer()
        let processor = try await makeProcessor(name, tokenizer: tokenizer)
        var observed = Observed()
        do {
            let prepared = try await processor.prepare(input: conversation)
            observed.hasMask = prepared.text.mask != nil
        } catch VLMError.imageRequired {
            observed.refusedForLackOfAnImage = true
        }
        let asked = tokenizer.asked.withLock { $0 }
        if asked.templatedRoles == [["system", "user", "assistant", "user"]], asked.templatedTools == [1],
            asked.encoded.isEmpty
        {
            // Every message went through the chat template, with the tool.
            observed.conversation = .whole
        } else if asked.templatedRoles.isEmpty, asked.encoded == [last] {
            // The last message's text was tokenized on its own, and nothing else was.
            observed.conversation = .lastMessageOnly
        }
        return observed
    }

    /// The finding, as it was reported, for the two processors it named: on a follow-up in
    /// words they tokenize the last message and nothing else. The system prompt, the
    /// earlier turn and the tool never reach the tokenizer, so they cannot reach the model.
    @Test(arguments: ["PixtralProcessor", "Idefics3Processor"])
    func pixtralAndIdefics3TokenizeTheLastMessageAlone(name: String) async throws {
        let tokenizer = RecordingTokenizer()
        let processor = try await Self.makeProcessor(name, tokenizer: tokenizer)

        let prepared = try await processor.prepare(input: Self.conversation)

        let asked = tokenizer.asked.withLock { $0 }
        #expect(asked.encoded == [Self.last])
        #expect(asked.templatedRoles.isEmpty, "The chat template is never applied")
        #expect(!asked.encoded.contains { $0.contains("SYSTEM-PROMPT") || $0.contains("FIRST-") })
        // The prompt is as long as the last message's three words, whatever came before it.
        #expect(prepared.text.tokens.size == 3)
    }

    /// Every processor does what is recorded of it.
    @Test(arguments: LibraryVisionProcessors.entries.map(\.processor))
    func everyProcessorDoesWhatIsRecordedOfIt(name: String) async throws {
        let entry = try #require(LibraryVisionProcessors.entry(for: name))
        let observed = try await Self.observe(name)

        if entry.images == .exactlyOne {
            // It takes no conversation in words at all: nothing is tokenized before it
            // refuses. That it uses the last message alone is from reading its source.
            #expect(observed.refusedForLackOfAnImage)
            #expect(entry.conversation == .lastMessageOnly)
            return
        }
        #expect(!observed.refusedForLackOfAnImage)
        #expect(observed.conversation == entry.conversation, "\(name)")
        // A conversation in words carries an attention mask only from a processor recorded
        // as always attaching one.
        #expect(observed.hasMask == (entry.attentionMask == .always), "\(name)")
    }

    /// The record is of the library version in use, names only processors the library has,
    /// and covers every vision model type the library has.
    @Test func theRecordIsOfThePinnedLibrary() async throws {
        #expect(LibraryVisionProcessors.libraryVersion == MLXSupport.engineVersion)

        let names = LibraryVisionProcessors.entries.map(\.processor)
        #expect(Set(names).count == names.count)
        #expect(names.count == 15)
        for name in names {
            // A name the registry does not have is refused as such, before its
            // configuration is looked at.
            await #expect(throws: DecodingError.self, "\(name)") {
                _ = try await VLMProcessorTypeRegistry.shared.createModel(
                    configuration: Data("[]".utf8),
                    processorType: name,
                    tokenizer: RecordingTokenizer()
                )
            }
        }
        await #expect(throws: ModelFactoryError.self) {
            _ = try await VLMProcessorTypeRegistry.shared.createModel(
                configuration: Data("{}".utf8),
                processorType: "NoSuchProcessor",
                tokenizer: RecordingTokenizer()
            )
        }

        // The 20 model types of the library's vision registry, each with a processor
        // recorded for it or known to have none of its own.
        let types =
            LibraryVisionProcessors.entries.flatMap(\.modelTypes)
            + LibraryVisionProcessors.modelTypesWithoutAProcessorOfTheirOwn
        #expect(Set(types).count == types.count)
        #expect(types.count == 20)
        for type in types {
            #expect(await VLMTypeRegistry.shared.contains(type), "\(type)")
        }
        for (type, processor) in LibraryVisionProcessors.forcedByModelType {
            #expect(LibraryVisionProcessors.entry(for: processor)?.modelTypes == [type])
        }
        // The processor the library makes up for a Qwen3.5 checkpoint with no processor
        // file is the one recorded.
        let qwen = Data(
            #"{"model_type": "qwen3_5", "text_config": {}, "vision_config": {"patch_size": 16}}"#.utf8
        )
        let madeUp = MLXSupport.visionLibrary.reconstructedProcessor("qwen3_5", qwen)
        #expect(madeUp == nil || madeUp == "Qwen3VLProcessor")
    }
}
