import AppCore
import Foundation

// Tool definitions as a chat template is given them. Kept free of MLX so the conversion
// can be tested without a model; `MLXEngine` hands the result to the library unchanged.

extension JSONValue {
    /// The value as the plain values a chat template works with: `NSNull`, `Bool`, `Int`,
    /// `Double`, `String`, arrays and dictionaries of the same.
    var templateValue: any Sendable {
        switch self {
        case .null: NSNull()
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .array(let values): values.map(\.templateValue)
        case .object(let members): members.mapValues(\.templateValue)
        }
    }
}

extension ToolSpec {
    /// The tool in the function-calling form chat templates expect, as plain values:
    /// `["type": "function", "function": ["name": ..., "description": ..., "parameters": ...]]`.
    /// The same shape as ``AppCore/ToolSpec/functionSchema``; a test holds the two together.
    var templateSchema: [String: any Sendable] {
        let function: [String: any Sendable] = [
            "name": name,
            "description": description,
            "parameters": parameters.mapValues(\.templateValue),
        ]
        return ["type": "function", "function": function]
    }
}
