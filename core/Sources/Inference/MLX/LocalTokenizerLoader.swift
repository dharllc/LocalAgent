import AppCore
import Foundation
import Hub
import MLXHuggingFace
import MLXLMCommon
import Tokenizers

/// Builds a model's tokenizer from the files in its folder, and from nothing else.
///
/// The usual way to get a tokenizer for `mlx-swift-lm` is `#huggingFaceTokenizerLoader()`,
/// which calls `AutoTokenizer.from(modelFolder:)` in `swift-transformers`. That function
/// also reads only local files, but it takes them through `HubApi.shared`, and creating
/// that object creates Hugging Face Hub clients and starts a network path monitor. The app
/// makes no network requests (AGENTS.md, hard rule 1), so it does not create a Hub client
/// at all: this loader reads the same files with `Data(contentsOf:)` and hands the parsed
/// values to `PreTrainedTokenizer`, which works purely in memory.
///
/// It follows `LanguageModelConfigurationFromHub.loadConfig(modelFolder:)` step for step.
/// The opt-in model tests check that it tokenizes identically to the library's loader.
/// Re-check both when upgrading `swift-transformers`.
struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        guard let tokenizerData = try Self.jsonObject(at: directory.appending(path: "tokenizer.json")) else {
            throw InferenceError.modelFilesMissing(detail: "tokenizer.json")
        }
        var tokenizerConfig = try Self.jsonObject(at: directory.appending(path: "tokenizer_config.json"))

        // The chat template may live in its own file. A .jinja file wins over a .json one.
        if let template = Self.chatTemplate(in: directory) {
            tokenizerConfig = (tokenizerConfig ?? [:]).merging(["chat_template": template]) { _, new in new }
        }
        guard var tokenizerConfig else {
            throw InferenceError.modelFilesMissing(detail: "tokenizer_config.json")
        }

        // A config that does not name its tokenizer class gets one guessed from the model
        // type, as the library does.
        if !(tokenizerConfig["tokenizer_class"] is String),
            let modelConfig = try Self.jsonObject(at: directory.appending(path: "config.json")),
            let modelType = modelConfig["model_type"] as? String
        {
            tokenizerConfig["tokenizer_class"] = "\(modelType.capitalized)Tokenizer"
        }

        let upstream = try PreTrainedTokenizer(
            tokenizerConfig: Config(tokenizerConfig),
            tokenizerData: Config(tokenizerData),
            strict: true
        )
        return #adaptHuggingFaceTokenizer(upstream)
    }

    /// The top-level object of a JSON file, or nil if the file does not exist.
    private static func jsonObject(at url: URL) throws -> [NSString: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        // JSON5 reading tolerates the trailing commas and NaN/Infinity literals that turn up
        // in real tokenizer files, as the library's own parser does.
        let object = try JSONSerialization.jsonObject(with: data, options: [.json5Allowed])
        guard let dictionary = object as? [NSString: Any] else {
            throw InferenceError.loadFailed(detail: "\(url.lastPathComponent) is not a JSON object")
        }
        return dictionary
    }

    private static func chatTemplate(in directory: URL) -> String? {
        let jinja = directory.appending(path: "chat_template.jinja")
        if FileManager.default.fileExists(atPath: jinja.path) {
            return try? String(contentsOf: jinja, encoding: .utf8)
        }
        let json = try? jsonObject(at: directory.appending(path: "chat_template.json"))
        return json?["chat_template"] as? String
    }
}
