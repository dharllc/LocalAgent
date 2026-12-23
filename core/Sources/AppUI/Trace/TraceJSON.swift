import AppCore
import Foundation

/// One value of a trace line (docs/spec/trace-export.md, "The format"), written with an
/// object's keys in the order they were given, so that every line reads the same way and the
/// same chat always gives the same text.
enum TraceJSON: Sendable {
    case null
    case bool(Bool)
    case int(Int)
    /// A count that can be larger than `Int` holds: a seed.
    case unsigned(UInt64)
    /// Written as `null` when it is not finite, which JSON cannot spell.
    case number(Double)
    case string(String)
    case array([TraceJSON])
    case object(TraceObject)

    /// An argument a model gave a tool, as it was given. An object's keys are sorted, so a
    /// call reads the same however its arguments were held.
    init(_ value: JSONValue) {
        switch value {
        case .null: self = .null
        case .bool(let flag): self = .bool(flag)
        case .int(let number): self = .int(number)
        case .double(let number): self = .number(number)
        case .string(let text): self = .string(text)
        case .array(let items): self = .array(items.map(TraceJSON.init))
        case .object(let members):
            var object = TraceObject()
            object.members = members.sorted { $0.key < $1.key }.map { ($0.key, TraceJSON($0.value)) }
            self = .object(object)
        }
    }
}

extension TraceJSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral {
    init(stringLiteral value: String) {
        self = .string(value)
    }

    init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

/// A JSON object whose members stay in the order they were set. Setting `nil` leaves a key
/// out, which is how a trace says that a value is unknown.
struct TraceObject: Sendable {
    fileprivate(set) var members: [(key: String, value: TraceJSON)] = []

    subscript(key: String) -> TraceJSON? {
        get { members.first { $0.key == key }?.value }
        set {
            let index = members.firstIndex { $0.key == key }
            switch (index, newValue) {
            case (let index?, let value?): members[index].value = value
            case (let index?, nil): members.remove(at: index)
            case (nil, let value?): members.append((key, value))
            case (nil, nil): break
            }
        }
    }
}

extension TraceObject: ExpressibleByDictionaryLiteral {
    /// The members in the order written. A `nil` value leaves its key out.
    init(dictionaryLiteral elements: (String, TraceJSON?)...) {
        for (key, value) in elements {
            self[key] = value
        }
    }
}

/// Writes trace lines as UTF-8: JSON (RFC 8259), one value per line.
///
/// A string escapes `"` and `\`, every control character, and the two line separators
/// U+2028 and U+2029, which some readers of JSON Lines take for the end of a line. Nothing
/// else is escaped: `/` and non-ASCII text are written as they are.
struct TraceWriter {
    private(set) var bytes: [UInt8] = []

    /// The value, then a line feed.
    mutating func line(_ value: TraceJSON) {
        write(value)
        bytes.append(0x0A)
    }

    mutating func write(_ value: TraceJSON) {
        switch value {
        case .null: raw("null")
        case .bool(let flag): raw(flag ? "true" : "false")
        case .int(let number): raw(String(number))
        case .unsigned(let number): raw(String(number))
        case .number(let number): raw(number.isFinite ? String(number) : "null")
        case .string(let text): string(text)
        case .array(let items):
            bytes.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                write(item)
            }
            bytes.append(UInt8(ascii: "]"))
        case .object(let object):
            bytes.append(UInt8(ascii: "{"))
            for (index, member) in object.members.enumerated() {
                if index > 0 { bytes.append(UInt8(ascii: ",")) }
                string(member.key)
                bytes.append(UInt8(ascii: ":"))
                write(member.value)
            }
            bytes.append(UInt8(ascii: "}"))
        }
    }

    private mutating func raw(_ text: String) {
        bytes.append(contentsOf: text.utf8)
    }

    private static let hex = Array("0123456789abcdef".utf8)

    private mutating func string(_ text: String) {
        bytes.append(UInt8(ascii: "\""))
        let utf8 = Array(text.utf8)
        var start = 0
        var index = 0
        while index < utf8.count {
            // Most bytes are written as they are, which is decided here without a call.
            let byte = utf8[index]
            guard byte < 0x20 || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "\\") || byte == 0xE2,
                let (escape, width) = Self.escape(utf8, at: index)
            else {
                index += 1
                continue
            }
            bytes.append(contentsOf: utf8[start..<index])
            bytes.append(contentsOf: escape)
            index += width
            start = index
        }
        bytes.append(contentsOf: utf8[start...])
        bytes.append(UInt8(ascii: "\""))
    }

    /// What to write in place of the character that starts at this byte of a string's UTF-8,
    /// and how many bytes it is, or `nil` when it is written as it is. Asked only for a
    /// control character, `"`, `\`, and a byte E2.
    private static func escape(_ utf8: [UInt8], at index: Int) -> ([UInt8], Int)? {
        let byte = utf8[index]
        switch byte {
        case UInt8(ascii: "\""): return (Array("\\\"".utf8), 1)
        case UInt8(ascii: "\\"): return (Array("\\\\".utf8), 1)
        case 0x0A: return (Array("\\n".utf8), 1)
        case 0x0D: return (Array("\\r".utf8), 1)
        case 0x09: return (Array("\\t".utf8), 1)
        case 0..<0x20: return (Array("\\u00".utf8) + [hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]], 1)
        default:
            // E2: U+2028 and U+2029 are E2 80 A8 and E2 80 A9. A String's UTF-8 is whole, so
            // the two bytes after an E2 are there; the other characters that start with E2
            // (U+2000 to U+2FFF: dashes, arrows, an ellipsis) are written as they are.
            switch Array(utf8[(index + 1)...].prefix(2)) {
            case [0x80, 0xA8]: return (Array("\\u2028".utf8), 3)
            case [0x80, 0xA9]: return (Array("\\u2029".utf8), 3)
            default: return nil
            }
        }
    }
}
