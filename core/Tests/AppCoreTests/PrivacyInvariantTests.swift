import AppCore
import Foundation
import Testing

/// Pins the shape of the only thing an anonymous chat may write to disk.
///
/// Why this exists: AGENTS.md hard rule 3 says an anonymous chat leaves nothing about the
/// conversation on disk except a content-free metrics row, and hard rule 4 says a metrics
/// row never contains or references content: no chat reference, and no text derived from a
/// conversation. docs/spec/privacy-and-storage.md relies on the type to enforce that: "The
/// only path from an anonymous chat to disk is the metrics recorder, whose input type has
/// no field that could carry text." `GenerationRecord` is that input type and
/// `GenerationMetrics` is nested inside it.
///
/// So the stored properties of both types are listed here, by name and type, and compared
/// with what reflection finds. Adding, renaming or retyping a field fails these tests on
/// purpose. If you are here because one failed, do not just update the list. First check
/// the new field against the rules:
///
/// - It must not hold conversation text or anything derived from it (a title, a prompt, a
///   response, a hash or length of either, a tool argument, a file path from a tool call).
/// - It must not identify or point to a chat or a message (no chat id, no message id, no
///   conversation id). The link is one-way: `messages.generation_id` points here.
/// - It needs a column in the table in docs/spec/analytics.md, added in the same commit.
///
/// A new `String` or `UUID` field deserves the most suspicion. The four strings allowed
/// today are identifiers of software and models, not of conversations.
///
/// The metrics for tools, images and quick ask added five fields: four counts and the
/// origin. They passed the check above because a count says how many and nothing else,
/// and the origin is an enumeration of two words. A field that named a tool, an MCP
/// server, a file or a folder would not pass: a name is content.
@Suite struct PrivacyInvariantTests {
    /// Stored properties of `GenerationRecord`, with their types.
    static let recordFields: [String: String] = [
        "id": "UUID",  // The row's own identity. Not a chat or message id.
        "createdAt": "Date",
        "modelRef": "String",  // `ModelRef.analyticsKey`: repository and revision.
        "engineVersion": "String",
        "quantization": "Optional<String>",
        "anonymous": "Bool",
        "metrics": "GenerationMetrics",
        "appVersion": "String",
    ]

    /// Stored properties of `GenerationMetrics`, with their types. Numbers and two enums.
    static let metricsFields: [String: String] = [
        "toolsOffered": "Int",  // How many tool definitions. Not which.
        "toolCalls": "Int",  // How many calls. Not which tools, and no arguments.
        "toolCallsRejected": "Int",
        "images": "Int",  // How many images. Nothing about any of them.
        "origin": "GenerationOrigin",  // `window`, `quick_ask` or `scheduled_task`.
        "promptTokens": "Int",
        "promptTokensCached": "Int",
        "outputTokens": "Int",
        "loadMs": "Optional<Double>",
        "ttftMs": "Optional<Double>",
        "promptMs": "Optional<Double>",
        "generationMs": "Double",
        "promptTPS": "Optional<Double>",
        "generationTPS": "Optional<Double>",
        "peakMemoryBytes": "Optional<Int64>",
        "stopReason": "StopReason",
        "contextWindow": "Optional<Int>",
    ]

    /// The `generations` columns listed in docs/spec/analytics.md, "What is measured".
    static let specColumns: Set<String> = [
        "id", "created_at", "model_ref", "engine_version", "quantization", "anonymous",
        "prompt_tokens", "prompt_tokens_cached", "output_tokens", "load_ms", "ttft_ms",
        "prompt_ms", "generation_ms", "prompt_tps", "generation_tps", "peak_memory_bytes",
        "stop_reason", "context_window", "app_version",
        "tools_offered", "tool_calls", "tool_calls_rejected", "images", "origin",
    ]

    /// Name and type of every stored property, by reflection.
    static func storedProperties(of value: Any) throws -> [String: String] {
        var result: [String: String] = [:]
        for child in Mirror(reflecting: value).children {
            let label = try #require(child.label)
            result[label] = String(describing: type(of: child.value))
        }
        return result
    }

    /// `promptTokensCached` becomes `prompt_tokens_cached`, and `promptTPS` becomes `prompt_tps`.
    static func columnName(_ property: String) -> String {
        var result = ""
        var previousWasLowercase = false
        for character in property {
            if character.isUppercase && previousWasLowercase { result.append("_") }
            result.append(contentsOf: character.lowercased())
            previousWasLowercase = character.isLowercase
        }
        return result
    }

    @Test func generationRecordHasExactlyTheContentFreeFields() throws {
        #expect(try Self.storedProperties(of: Fixture.record) == Self.recordFields)
        #expect(Mirror(reflecting: Fixture.record).children.count == Self.recordFields.count)
    }

    @Test func generationMetricsHasExactlyTheContentFreeFields() throws {
        #expect(try Self.storedProperties(of: Fixture.metrics) == Self.metricsFields)
        #expect(Mirror(reflecting: Fixture.metrics).children.count == Self.metricsFields.count)
    }

    /// The enum stored in a metrics row has a fixed vocabulary, so it cannot carry text either.
    @Test func stopReasonHasAFixedVocabulary() {
        #expect(Set(StopReason.allCases.map(\.rawValue)) == ["end", "max_tokens", "cancelled", "error"])
    }

    /// So has the origin: three words that name parts of the app. It is an enumeration and
    /// not a string, so nothing else can be put in it, and a word outside the vocabulary
    /// does not decode.
    @Test func originHasAFixedVocabulary() throws {
        #expect(GenerationOrigin.allCases.map(\.rawValue) == ["window", "quick_ask", "scheduled_task"])
        #expect(GenerationOrigin(rawValue: "a chat's title") == nil)
        #expect(try jsonObject(Fixture.metrics)["origin"] as? String == "quick_ask")
        // The request carries the same type, so nothing wider can reach the metrics.
        let request = GenerationRequest(conversationID: UUID(), messages: [], settings: GenerationSettings())
        #expect(request.origin == .window)
        #expect(String(describing: type(of: request.origin)) == "GenerationOrigin")
    }

    /// Every field of the metrics is a number or one of the two enumerations. There is no
    /// string, no identifier, no collection and no nested value that could hold one.
    @Test func everyMetricsFieldIsANumberOrAFixedWord() throws {
        let allowed: Set<String> = [
            "Int", "Double", "Optional<Int>", "Optional<Double>", "Optional<Int64>", "StopReason", "GenerationOrigin",
        ]
        for (name, type) in try Self.storedProperties(of: Fixture.metrics) {
            #expect(allowed.contains(type), "\(name) is a \(type)")
        }
    }

    /// The fields about tools and images are counts. A field that is named after a tool or
    /// an image and is anything but a whole number would be saying more than how many.
    @Test func theToolAndImageFieldsAreCounts() throws {
        let metrics = try Self.storedProperties(of: Fixture.metrics)
        let about = metrics.filter { name, _ in
            let words = Self.columnName(name).split(separator: "_")
            return words.contains { ["tool", "tools", "call", "calls", "image", "images"].contains($0) }
        }
        #expect(Set(about.keys) == ["toolsOffered", "toolCalls", "toolCallsRejected", "images"])
        #expect(about.values.allSatisfy { $0 == "Int" })
        // And nothing in the record itself is about them.
        let record = try Self.storedProperties(of: Fixture.record)
        #expect(!record.keys.contains { $0.lowercased().contains("tool") || $0.lowercased().contains("image") })
    }

    /// What is encoded is exactly what is stored: no custom coding adds a key that
    /// reflection would not see.
    @Test func encodedKeysMatchTheStoredProperties() throws {
        let record = try jsonObject(Fixture.record)
        #expect(Set(record.keys) == Set(Self.recordFields.keys))

        let metrics = try #require(record["metrics"] as? [String: Any])
        #expect(Set(metrics.keys) == Set(Self.metricsFields.keys))
    }

    /// A row is the record's own fields plus the metrics flattened in. That set is exactly
    /// the column list in the spec, so the type, the table and the spec cannot drift apart.
    @Test func fieldsAreExactlyTheColumnsInTheSpec() {
        let properties = Self.recordFields.keys.filter { $0 != "metrics" } + Self.metricsFields.keys
        let columns = properties.map(Self.columnName)

        #expect(columns.count == Self.specColumns.count)
        #expect(Set(columns) == Self.specColumns)
    }

    /// No field is named after a conversation or its text. This reads the live types, so a
    /// new `chatID` or `title` fails here with a pointed message as well as in the exact
    /// lists above. Names are compared word by word: `contextWindow` is fine, `text` is not.
    @Test func noFieldIsNamedAfterAChatOrItsContent() throws {
        // The second line is what a field about tools or files must never be: a name, an
        // argument, a result, or where something is.
        let forbidden: Set<String> = [
            "chat", "message", "conversation", "content", "text", "title", "response", "summary", "hash",
            "name", "names", "server", "argument", "arguments", "result", "file", "folder", "path", "attachment",
        ]
        let record = try Self.storedProperties(of: Fixture.record)
        let metrics = try Self.storedProperties(of: Fixture.metrics)

        for name in Array(record.keys) + metrics.keys {
            let words = Set(Self.columnName(name).split(separator: "_").map(String.init))
            #expect(words.isDisjoint(with: forbidden), "\(name) looks like it refers to a conversation")
        }
    }

    /// The only free-form text in a row identifies software and the model, and the only
    /// identifier is the row's own. This reads the live types rather than the lists above.
    @Test func theOnlyTextFieldsAreModelAndVersionIdentifiers() throws {
        let record = try Self.storedProperties(of: Fixture.record)
        let metrics = try Self.storedProperties(of: Fixture.metrics)

        let textFields = record.filter { $0.value.contains("String") }.keys
        #expect(Set(textFields) == ["modelRef", "engineVersion", "quantization", "appVersion"])
        #expect(metrics.values.allSatisfy { !$0.contains("String") })

        let identifiers = record.filter { $0.value.contains("UUID") }.keys
        #expect(Set(identifiers) == ["id"])
        #expect(metrics.values.allSatisfy { !$0.contains("UUID") })
    }

    @Test func columnNameConvertsCamelCaseAndAcronyms() {
        #expect(Self.columnName("id") == "id")
        #expect(Self.columnName("promptTokensCached") == "prompt_tokens_cached")
        #expect(Self.columnName("promptTPS") == "prompt_tps")
        #expect(Self.columnName("ttftMs") == "ttft_ms")
    }
}
