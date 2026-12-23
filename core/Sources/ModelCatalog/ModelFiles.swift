import AppCore
import Foundation

// The few fields the catalog reads from a model's metadata files. Decoding is lenient field
// by field: a field with an unexpected type or value is treated as absent. Decoding fails as
// a whole only when the file is not a JSON object at all.

extension KeyedDecodingContainer {
    /// The value for `key`, or `nil` when the key is missing or holds another type.
    fileprivate func lenient<Value: Decodable>(_ type: Value.Type, _ key: Key) -> Value? {
        try? decode(type, forKey: key)
    }
}

/// `config.json`.
struct ConfigFile: Decodable, Equatable {
    /// `model_type`. `nil` when missing or empty.
    var modelType: String?
    /// True when there is a `quantization` object, which only an MLX conversion writes.
    var hasQuantization: Bool
    /// `quantization.bits`.
    var quantizationBits: Int?
    /// `max_position_embeddings`. A vision-language model's config states it for the
    /// language model, under `text_config`; that is used when the config has none of its own.
    /// A model without position embeddings (Inkling 2) states `model_max_length` there
    /// instead, which is used when neither has the first.
    var contextLength: Int?
    /// `hidden_size` and `num_hidden_layers`, of the language model under `text_config` when
    /// it is there: what tells Gemma 3 12B from its other sizes, for the video model's text
    /// encoder.
    var hiddenSize: Int?
    var layerCount: Int?

    private enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case quantization
        case contextLength = "max_position_embeddings"
        case textConfig = "text_config"
        case hiddenSize = "hidden_size"
        case layerCount = "num_hidden_layers"
    }

    private enum TextConfigKeys: String, CodingKey {
        case contextLength = "max_position_embeddings"
        case maxLength = "model_max_length"
        case hiddenSize = "hidden_size"
        case layerCount = "num_hidden_layers"
    }

    private enum QuantizationKeys: String, CodingKey {
        case bits
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelType = container.lenient(String.self, .modelType).flatMap { $0.isEmpty ? nil : $0 }
        let quantization = try? container.nestedContainer(keyedBy: QuantizationKeys.self, forKey: .quantization)
        hasQuantization = quantization != nil
        quantizationBits = quantization?.lenient(Int.self, .bits).flatMap { $0 > 0 ? $0 : nil }
        let textConfig = try? container.nestedContainer(keyedBy: TextConfigKeys.self, forKey: .textConfig)
        contextLength =
            (container.lenient(Int.self, .contextLength) ?? textConfig?.lenient(Int.self, .contextLength)
            ?? textConfig?.lenient(Int.self, .maxLength))
            .flatMap { $0 > 0 ? $0 : nil }
        hiddenSize = textConfig?.lenient(Int.self, .hiddenSize) ?? container.lenient(Int.self, .hiddenSize)
        layerCount = textConfig?.lenient(Int.self, .layerCount) ?? container.lenient(Int.self, .layerCount)
    }
}

/// `model_index.json`, which a diffusers pipeline folder has at its top: it names the
/// pipeline, and the part of it each subfolder holds.
struct ModelIndexFile: Decodable, Equatable {
    /// `_class_name`: the pipeline. `nil` when missing or empty.
    var pipeline: String?

    private enum CodingKeys: String, CodingKey {
        case pipeline = "_class_name"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pipeline = container.lenient(String.self, .pipeline).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// `tokenizer_config.json`.
struct TokenizerConfigFile: Decodable, Equatable {
    /// True when `chat_template` is a non-empty string, or a non-empty list of named templates.
    var hasChatTemplate: Bool
    /// The template a request with tools is rendered by: the string, or from a list of
    /// named templates the one called `tool_use`, or else `default`. That is the choice the
    /// tokenizer library makes. `nil` when there is none.
    var toolTemplate: String?

    private enum CodingKeys: String, CodingKey {
        case chatTemplate = "chat_template"
    }

    /// One entry of a list of named templates. An entry without both fields is skipped.
    private struct NamedTemplate: Decodable {
        var name: String?
        var template: String?
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let text = container.lenient(String.self, .chatTemplate) ?? ""
        let named = (try? container.nestedUnkeyedContainer(forKey: .chatTemplate))?.count ?? 0
        hasChatTemplate = !text.isEmpty || named > 0
        let templates = container.lenient([NamedTemplate].self, .chatTemplate) ?? []
        toolTemplate =
            text.isEmpty
            ? templates.first { $0.name == "tool_use" }?.template ?? templates.first { $0.name == "default" }?.template
            : text
    }
}

/// `chat_template.json`: a chat template kept in a file of its own.
struct ChatTemplateFile: Decodable, Equatable {
    var chatTemplate: String?

    private enum CodingKeys: String, CodingKey {
        case chatTemplate = "chat_template"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chatTemplate = container.lenient(String.self, .chatTemplate)
    }
}

/// What can be told about a model from the text of its chat template.
enum ChatTemplate {
    /// Whether a template can describe tools to the model: whether it uses the `tools`
    /// variable, which is where a request's tool definitions arrive.
    ///
    /// Every tool-capable template reads that variable (`{%- if tools %}`,
    /// `{%- for tool in tools %}`); one that never does leaves the tools out of the prompt
    /// without a word. A template can still render the tool calls of earlier turns
    /// (`message.tool_calls`) without it, as the first test model's does; that is not tool
    /// support, because the model is never told which tools exist.
    ///
    /// Only the template's own code is looked at: inside `{% %}` and `{{ }}`, outside
    /// string literals and comments. The word "tools" in the text a template writes into
    /// the prompt does not count, and neither does an attribute (`message.tools`).
    static func referencesTools(_ template: String) -> Bool {
        let text = Array(template.utf8)
        var index = 0
        while index + 1 < text.count {
            let kind = text[index + 1]
            guard text[index] == UInt8(ascii: "{"),
                [UInt8(ascii: "%"), UInt8(ascii: "{"), UInt8(ascii: "#")].contains(kind)
            else {
                index += 1
                continue
            }
            index += 2
            if tagReferencesTools(text, from: &index, closedBy: kind == UInt8(ascii: "{") ? UInt8(ascii: "}") : kind) {
                return true
            }
        }
        return false
    }

    /// Reads one tag, leaving `index` after it. `closer` is the character before the
    /// closing brace: `%`, `}` or, for a comment, `#`.
    private static func tagReferencesTools(_ text: [UInt8], from index: inout Int, closedBy closer: UInt8) -> Bool {
        let isComment = closer == UInt8(ascii: "#")
        var quote: UInt8?
        var previous = UInt8(ascii: " ")
        while index < text.count {
            let byte = text[index]
            if let open = quote {
                // Inside a string literal. A backslash takes the next character with it.
                index += byte == UInt8(ascii: "\\") ? 2 : 1
                if byte == open { quote = nil }
                continue
            }
            if byte == closer, index + 1 < text.count, text[index + 1] == UInt8(ascii: "}") {
                index += 2
                return false
            }
            if isComment {
                index += 1
            } else if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") {
                quote = byte
                previous = byte
                index += 1
            } else if isNameByte(byte) {
                let start = index
                while index < text.count, isNameByte(text[index]) { index += 1 }
                if text[start..<index].elementsEqual("tools".utf8), previous != UInt8(ascii: ".") { return true }
                previous = byte
            } else {
                if byte != UInt8(ascii: " ") { previous = byte }
                index += 1
            }
        }
        return false
    }

    /// A character of a name: a letter, a digit or an underscore.
    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"):
            true
        default:
            false
        }
    }
}

/// `generation_config.json`: the model's own sampling defaults.
///
/// Reads `temperature` (zero or more), `top_p` (above 0, at most 1), `top_k` (above 0) and
/// `repetition_penalty` (above 0). Values out of range or of the wrong type are ignored.
///
/// An explicit `do_sample: false` means greedy decoding: the result is a temperature of 0, and
/// the file's `temperature`, `top_p` and `top_k` are ignored, because they are inert under
/// greedy decoding. The repetition penalty still applies. A missing `do_sample` is not treated
/// as false (as `transformers` would): a file that lists sampling values means them.
///
/// Token limits (`max_new_tokens`, `max_length`) are deliberately not read. They are often
/// placeholders, and a response cut short by one would look like a bug.
struct GenerationConfigFile: Decodable, Equatable {
    var overrides: GenerationSettingsOverrides

    private enum CodingKeys: String, CodingKey {
        case doSample = "do_sample"
        case temperature
        case topP = "top_p"
        case topK = "top_k"
        case repetitionPenalty = "repetition_penalty"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var overrides = GenerationSettingsOverrides()
        if container.lenient(Bool.self, .doSample) == false {
            overrides.temperature = 0
        } else {
            overrides.temperature = container.lenient(Double.self, .temperature).flatMap { $0 >= 0 ? $0 : nil }
            overrides.topP = container.lenient(Double.self, .topP).flatMap { $0 > 0 && $0 <= 1 ? $0 : nil }
            overrides.topK = SettingOverride(container.lenient(Int.self, .topK).flatMap { $0 > 0 ? $0 : nil })
        }
        overrides.repetitionPenalty = SettingOverride(
            container.lenient(Double.self, .repetitionPenalty).flatMap { $0 > 0 ? $0 : nil }
        )
        self.overrides = overrides
    }
}

/// The JSON header at the start of a `.safetensors` file.
///
/// The file starts with the header's length as a little-endian 64-bit integer, then the
/// header itself. Its `__metadata__.format` says which framework wrote the weights: `mlx` for
/// an MLX conversion, `pt` for PyTorch. Only the header is read, never the weights.
struct SafetensorsHeader: Decodable, Equatable {
    var format: String?

    /// Headers are tens of kilobytes. A larger length means the file is not safetensors.
    static let maximumBytes = 64 << 20

    private enum CodingKeys: String, CodingKey {
        case metadata = "__metadata__"
    }

    private enum MetadataKeys: String, CodingKey {
        case format
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let metadata = try? container.nestedContainer(keyedBy: MetadataKeys.self, forKey: .metadata)
        format = metadata?.lenient(String.self, .format)
    }

    /// The format named in the file's header, or `nil` when there is none or the file is not
    /// a readable safetensors file.
    static func format(of file: URL, maximumBytes: Int = maximumBytes) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else { return nil }
        let length = prefix.reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        guard length > 0, length <= UInt64(maximumBytes) else { return nil }
        guard let header = try? handle.read(upToCount: Int(length)), header.count == Int(length) else { return nil }
        return (try? JSONDecoder().decode(SafetensorsHeader.self, from: header))?.format
    }
}

enum ModelFiles {
    /// Decodes a metadata file. `nil` when it is missing, unreadable, too large, or not a JSON
    /// object. Never throws and never logs: a broken file must not stop a scan.
    static func decode<Value: Decodable>(
        _ type: Value.Type,
        at file: URL,
        maximumBytes: Int64 = Disk.maximumJSONBytes
    ) -> Value? {
        guard let data = Disk.data(at: file, maximumBytes: maximumBytes) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
