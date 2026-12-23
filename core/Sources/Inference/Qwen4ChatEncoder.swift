import Foundation

/// The message forms LocalAgent sends, following Qwen's Apache-2.0
/// encoding_qwen4.py (Qwen4ChatEncoder). The released tokenizer renders a sequence
/// of controls and data separately. Flattening it into a string before tokenizing
/// would let a literal control in a message close a turn or add an image.
extension Qwen4Tokenizer {
    static let requiredControls = [
        "<|im_start|>", "<|im_end|>", "<think>", "</think>", "<tool_call>", "</tool_call>",
        "<|vision_start|>", "<|image_pad|>", "<|vision_end|>",
    ]

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        var ids: [Int] = []
        func control(_ name: String) {
            // Every control is validated when the vocabulary is loaded.
            ids.append(controls[name]!)
        }
        func data(_ text: String) {
            ids += encode(text: text, addSpecialTokens: false)
        }
        func start(_ role: String) {
            control("<|im_start|>")
            data(role + "\n")
        }
        func end() {
            control("<|im_end|>")
            data("\n")
        }

        // Qwen4 defaults to high reasoning effort. The model's own system turn
        // precedes any system message supplied by the conversation.
        start("system")
        data("Reasoning effort is set to high.")
        if let tools, !tools.isEmpty {
            data("\n\n")
            data(
                "# Tools\n\nYou may call one or more functions to assist with the user query.\n\n"
                    + "You are provided with function signatures within <tools></tools> XML tags:\n<tools>\n"
            )
            for tool in tools {
                data(try Self.json(tool))
                data("\n")
            }
            data("</tools>\n\nIf you choose to call a function, use exactly this format:\n")
            control("<tool_call>")
            data("\n")
            data(
                "<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n</parameter>\n</function>\n"
            )
            control("</tool_call>")
        }
        end()

        for message in messages {
            guard let role = message["role"] as? String, ["user", "system", "assistant", "tool"].contains(role)
            else { throw Failure.invalidMessage }
            start(role)
            if role == "assistant" {
                control("<think>")
                data((message["reasoning_content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                control("</think>")
                data((message["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
                for call in message["tool_calls"] as? [[String: Any]] ?? [] {
                    control("<tool_call>")
                    data("\n")
                    data(try Self.body(of: call))
                    control("</tool_call>")
                }
            } else if let parts = message["content"] as? [[String: String]] {
                for part in parts {
                    switch part["type"] {
                    case "image":
                        control("<|vision_start|>")
                        control("<|image_pad|>")
                        control("<|vision_end|>")
                    case "text": data(part["text"] ?? "")
                    default: throw Failure.invalidMessage
                    }
                }
            } else {
                data(message["content"] as? String ?? "")
            }
            if role == "tool" { data("\n") }
            end()
        }
        start("assistant")
        control("<think>")
        return ids
    }

    // A whole call body is one BPE segment. Keep the order deterministic when
    // replaying the dictionary of arguments or describing the same tools again.
    private static func body(of call: [String: Any]) throws -> String {
        guard let function = call["function"] as? [String: Any], let name = function["name"] as? String,
            let arguments = function["arguments"] as? [String: Any]
        else { throw Failure.invalidMessage }
        var body = "<function=\(name)>\n"
        for (key, value) in arguments.sorted(by: { $0.key < $1.key }) {
            let text = try (value as? String) ?? json(value)
            body += "<parameter=\(key)>\n\(text)\n</parameter>\n"
        }
        return body + "</function>\n"
    }

    private static func json(_ value: Any) throws -> String {
        let bytes = try JSONSerialization.data(
            withJSONObject: value,
            options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        )
        return String(decoding: bytes, as: UTF8.self)
    }
}
