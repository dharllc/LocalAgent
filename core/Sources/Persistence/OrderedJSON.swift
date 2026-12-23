import Foundation

/// JSON read so that it can be written back as it was: an object's members keep the order
/// the text has them in, and a number keeps its digits. The servers file (`mcp.json`) is
/// read and rewritten through this, so that what the app does not understand in the file is
/// still there, in its place, after the app has changed something else.
///
/// It is standard JSON (RFC 8259) and nothing more: no comments and no trailing commas. A
/// name written twice in one object is refused, since no reading of it is the obvious one.
/// Names are compared as Swift compares strings.
enum OrderedJSON: Hashable, Sendable {
    struct Member: Hashable, Sendable {
        var name: String
        var value: OrderedJSON
    }

    /// Where the text stops being JSON, and why. Line and column count from 1; the column
    /// counts characters.
    struct Failure: Error, Hashable {
        var message: String
        var line: Int
        var column: Int
    }

    case null
    case bool(Bool)
    /// The number's text, exactly as written.
    case number(String)
    case string(String)
    case array([OrderedJSON])
    case object([Member])

    /// How deep arrays and objects may be nested. A file nested deeper is refused, so that
    /// reading one cannot exhaust the stack.
    static let maximumDepth = 64

    static func parse(_ text: String) throws(Failure) -> OrderedJSON {
        var bytes = Array(text.utf8)
        // A byte order mark, which some editors put at the start of a file.
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) }
        var reader = Reader(bytes: bytes)
        return try reader.document()
    }

    // MARK: Reading values

    /// The members of an object. `nil` for anything else.
    var members: [Member]? {
        if case .object(let members) = self { members } else { nil }
    }

    /// The value of an object's member. `nil` when there is none, when it is `null`, and
    /// for anything that is not an object.
    subscript(name: String) -> OrderedJSON? {
        guard let value = members?.first(where: { $0.name == name })?.value, value != .null else { return nil }
        return value
    }

    /// Sets an object's member, or removes it with `nil`. A member that is there keeps its
    /// place. A new one goes after the last member there is from `before`, the names that
    /// come ahead of it in the order the app writes them, or first when none of those is
    /// there.
    mutating func set(_ name: String, to value: OrderedJSON?, after before: [String] = []) {
        guard case .object(var members) = self else { return }
        let index = members.firstIndex { $0.name == name }
        if let index, let value {
            members[index].value = value
        } else if let index {
            members.remove(at: index)
        } else if let value {
            let previous = members.lastIndex { before.contains($0.name) }
            members.insert(Member(name: name, value: value), at: previous.map { $0 + 1 } ?? 0)
        }
        self = .object(members)
    }

    // MARK: Writing

    /// The value as indented text: two spaces a level, one member or element a line,
    /// members in their own order, and a line break at the end. `/` and characters outside
    /// ASCII are written as they are.
    func serialized() -> String {
        var text = ""
        write(to: &text, indent: 0)
        text += "\n"
        return text
    }

    private func write(to text: inout String, indent: Int) {
        switch self {
        case .null: text += "null"
        case .bool(let flag): text += flag ? "true" : "false"
        case .number(let digits): text += digits
        case .string(let string): Self.write(string, to: &text)
        case .array(let elements):
            Self.write(elements, between: "[", and: "]", to: &text, indent: indent) { element, text in
                element.write(to: &text, indent: indent + 1)
            }
        case .object(let members):
            Self.write(members, between: "{", and: "}", to: &text, indent: indent) { member, text in
                Self.write(member.name, to: &text)
                text += ": "
                member.value.write(to: &text, indent: indent + 1)
            }
        }
    }

    private static func write<Item>(
        _ items: [Item],
        between open: String,
        and close: String,
        to text: inout String,
        indent: Int,
        item write: (Item, inout String) -> Void
    ) {
        text += open
        for (index, item) in items.enumerated() {
            text += (index == 0 ? "\n" : ",\n") + String(repeating: "  ", count: indent + 1)
            write(item, &text)
        }
        if !items.isEmpty { text += "\n" + String(repeating: "  ", count: indent) }
        text += close
    }

    private static let escapes: [Unicode.Scalar: String] = [
        "\"": "\\\"", "\\": "\\\\", "\n": "\\n", "\r": "\\r", "\t": "\\t", "\u{08}": "\\b", "\u{0C}": "\\f",
    ]

    private static func write(_ string: String, to text: inout String) {
        text += "\""
        for scalar in string.unicodeScalars {
            if let escape = escapes[scalar] {
                text += escape
            } else if scalar.value < 0x20 {
                text += "\\u00" + (scalar.value < 0x10 ? "0" : "") + String(scalar.value, radix: 16)
            } else {
                text.unicodeScalars.append(scalar)
            }
        }
        text += "\""
    }

    // MARK: Parsing

    private struct Reader {
        static let unfinished = "The text ends before the JSON is complete."
        static let badEscape = "An escape in a string is not valid."
        /// What follows a backslash, and the byte it stands for.
        static let escapes: [UInt8: UInt8] = [
            UInt8(ascii: "\""): UInt8(ascii: "\""), UInt8(ascii: "\\"): UInt8(ascii: "\\"),
            UInt8(ascii: "/"): UInt8(ascii: "/"), UInt8(ascii: "b"): 0x08, UInt8(ascii: "f"): 0x0C,
            UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09,
        ]

        let bytes: [UInt8]
        var index = 0
        var depth = 0

        var current: UInt8? { index < bytes.count ? bytes[index] : nil }

        /// A failure at `offset`, or where the reader is.
        func failure(_ message: String, at offset: Int? = nil) -> Failure {
            let offset = offset ?? index
            let before = bytes[..<offset]
            let lineStart = before.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            return Failure(
                message: message,
                line: before.count { $0 == 0x0A } + 1,
                column: String(decoding: bytes[lineStart..<offset], as: UTF8.self).count + 1
            )
        }

        /// A failure where the reader is: `message`, or that the text has ended.
        func expected(_ message: String) -> Failure {
            failure(current == nil ? Self.unfinished : message)
        }

        mutating func skipWhitespace() {
            while let byte = current, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { index += 1 }
        }

        mutating func document() throws(Failure) -> OrderedJSON {
            let value = try value()
            skipWhitespace()
            guard current == nil else { throw failure("There is text after the end of the JSON.") }
            return value
        }

        mutating func value() throws(Failure) -> OrderedJSON {
            skipWhitespace()
            switch current {
            case UInt8(ascii: "{"): return try object()
            case UInt8(ascii: "["): return try array()
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): return try literal("true", .bool(true))
            case UInt8(ascii: "f"): return try literal("false", .bool(false))
            case UInt8(ascii: "n"): return try literal("null", .null)
            case UInt8(ascii: "-"): return try number()
            case let digit? where (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(digit): return try number()
            default: throw expected("A value was expected here.")
            }
        }

        mutating func literal(_ word: String, _ value: OrderedJSON) throws(Failure) -> OrderedJSON {
            guard bytes[index...].starts(with: word.utf8) else { throw failure("A value was expected here.") }
            index += word.utf8.count
            return value
        }

        /// Moves past a run of digits and says how many there were.
        mutating func skipDigits() -> Int {
            let start = index
            while let byte = current, byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") { index += 1 }
            return index - start
        }

        mutating func number() throws(Failure) -> OrderedJSON {
            let start = index
            if current == UInt8(ascii: "-") { index += 1 }
            let firstDigit = current
            let digits = skipDigits()
            // A whole part, with no zero in front of other digits.
            var isValid = digits == 1 || (digits > 1 && firstDigit != UInt8(ascii: "0"))
            if current == UInt8(ascii: ".") {
                index += 1
                isValid = skipDigits() > 0 && isValid
            }
            if current == UInt8(ascii: "e") || current == UInt8(ascii: "E") {
                index += 1
                if current == UInt8(ascii: "+") || current == UInt8(ascii: "-") { index += 1 }
                isValid = skipDigits() > 0 && isValid
            }
            guard isValid else { throw failure("A number is not written correctly.", at: start) }
            return .number(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        mutating func string() throws(Failure) -> String {
            let start = index
            index += 1
            var decoded: [UInt8] = []
            while let byte = current {
                index += 1
                if byte == UInt8(ascii: "\"") {
                    return String(decoding: decoded, as: UTF8.self)
                } else if byte == UInt8(ascii: "\\") {
                    try escape(into: &decoded)
                } else if byte < 0x20 {
                    throw failure(
                        "A string has a line break or a control character in it. Close the string, or write the "
                            + "character as an escape such as \\n.",
                        at: index - 1
                    )
                } else {
                    decoded.append(byte)
                }
            }
            throw failure("A string is not closed.", at: start)
        }

        /// Reads what follows a backslash. The reader is just past the backslash.
        mutating func escape(into decoded: inout [UInt8]) throws(Failure) {
            let start = index - 1
            let byte = current
            index += 1
            if let byte, let plain = Self.escapes[byte] {
                decoded.append(plain)
                return
            }
            guard byte == UInt8(ascii: "u"), let unit = hexUnit() else { throw failure(Self.badEscape, at: start) }
            var code = unit
            if (0xD800...0xDBFF).contains(unit) {
                // The first half of a pair: the second must follow, as an escape too.
                guard bytes[index...].starts(with: "\\u".utf8) else { throw failure(Self.badEscape, at: start) }
                index += 2
                guard let low = hexUnit(), (0xDC00...0xDFFF).contains(low) else {
                    throw failure(Self.badEscape, at: start)
                }
                code = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
            }
            // `nil` for the second half of a pair with no first half.
            guard let scalar = Unicode.Scalar(code) else { throw failure(Self.badEscape, at: start) }
            decoded.append(contentsOf: Array(String(scalar).utf8))
        }

        /// The four hexadecimal digits of a `\u` escape, as a number.
        mutating func hexUnit() -> UInt32? {
            let digits = bytes[index...].prefix(4)
            guard digits.count == 4, digits.allSatisfy({ Character(Unicode.Scalar($0)).isHexDigit }) else {
                return nil
            }
            index += 4
            return UInt32(String(decoding: digits, as: UTF8.self), radix: 16)
        }

        mutating func enter() throws(Failure) {
            depth += 1
            guard depth <= OrderedJSON.maximumDepth else { throw failure("The JSON is nested too deeply.") }
            index += 1
        }

        mutating func array() throws(Failure) -> OrderedJSON {
            try enter()
            defer { depth -= 1 }
            var elements: [OrderedJSON] = []
            skipWhitespace()
            while current != UInt8(ascii: "]") {
                guard elements.isEmpty || current == UInt8(ascii: ",") else {
                    throw expected("A comma or a closing bracket was expected here.")
                }
                if !elements.isEmpty {
                    index += 1
                    skipWhitespace()
                    guard current != UInt8(ascii: "]") else {
                        throw failure("A comma must be followed by another value. Remove the comma before the bracket.")
                    }
                }
                elements.append(try value())
                skipWhitespace()
            }
            index += 1
            return .array(elements)
        }

        mutating func object() throws(Failure) -> OrderedJSON {
            try enter()
            defer { depth -= 1 }
            var members: [Member] = []
            var names: Set<String> = []
            skipWhitespace()
            while current != UInt8(ascii: "}") {
                guard members.isEmpty || current == UInt8(ascii: ",") else {
                    throw expected("A comma or a closing brace was expected here.")
                }
                if !members.isEmpty {
                    index += 1
                    skipWhitespace()
                    guard current != UInt8(ascii: "}") else {
                        throw failure("A comma must be followed by another name. Remove the comma before the brace.")
                    }
                }
                let nameStart = index
                guard current == UInt8(ascii: "\"") else { throw expected("A name in quotes was expected here.") }
                let name = try string()
                guard names.insert(name).inserted else {
                    throw failure("The name \"\(name)\" is written twice in one object.", at: nameStart)
                }
                skipWhitespace()
                guard current == UInt8(ascii: ":") else { throw expected("A colon was expected after the name.") }
                index += 1
                members.append(Member(name: name, value: try value()))
                skipWhitespace()
            }
            index += 1
            return .object(members)
        }
    }
}
