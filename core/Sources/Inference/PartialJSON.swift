import AppCore
import Foundation

/// Reads JSON that is still being written: as much of a value as the text so far holds.
///
/// `Inkling2ResponseDecoder` uses it to show a tool call while the model is writing it.
/// What it reads is for display only: the finished call is read by `JSONDecoder`.
///
/// - **A string** that the text stops inside is given as far as it goes. An escape that is
///   cut off at the end is left out until it is whole.
/// - **An object** has the members that have a value so far, the last of them perhaps a
///   cut-off string. A key whose value has not begun is left out, and so is a key that is
///   itself cut off. **An array** has its elements so far, in the same way.
/// - **A number**, or `true`, `false` or `null`, that the text stops inside is left out: it
///   is not known yet. A number is known once something follows it.
/// - **Text that is not JSON** ends the reading: what was read before it is kept.
///
/// Of a whole object or array it reads what `JSONValue`'s decoding reads: a number with no
/// fractional part is an `.int` when it fits, any other number a `.double`.
enum PartialJSON {
    /// The value at the start of `text`, as far as it has been written. `nil` when no value
    /// has begun, or it is a number or a literal that is not finished.
    static func value(of text: some StringProtocol) -> JSONValue? {
        var reader = Reader(Array(text.unicodeScalars))
        return reader.value()?.value
    }

    /// A value, and whether the text holds all of it.
    private struct Read {
        var value: JSONValue
        var isWhole: Bool
    }

    private struct Reader {
        let scalars: [Unicode.Scalar]
        var position = 0

        init(_ scalars: [Unicode.Scalar]) {
            self.scalars = scalars
        }

        private var next: Unicode.Scalar? {
            position < scalars.count ? scalars[position] : nil
        }

        mutating func value() -> Read? {
            skipWhitespace()
            switch next {
            case nil: return nil
            case "{": return object()
            case "[": return array()
            case "\"":
                let string = string()
                return Read(value: .string(string.text), isWhole: string.isWhole)
            case "t": return literal("true", is: .bool(true))
            case "f": return literal("false", is: .bool(false))
            case "n": return literal("null", is: .null)
            default: return number()
            }
        }

        private mutating func object() -> Read {
            position += 1
            var members: [String: JSONValue] = [:]
            skipWhitespace()
            if next == "}" {
                position += 1
                return Read(value: .object(members), isWhole: true)
            }
            while true {
                skipWhitespace()
                guard next == "\"" else { break }
                let key = string()
                skipWhitespace()
                guard key.isWhole, next == ":" else { break }
                position += 1
                guard let member = value() else { break }
                members[key.text] = member.value
                guard member.isWhole else { break }
                skipWhitespace()
                if next == "," {
                    position += 1
                } else {
                    guard next == "}" else { break }
                    position += 1
                    return Read(value: .object(members), isWhole: true)
                }
            }
            return Read(value: .object(members), isWhole: false)
        }

        private mutating func array() -> Read {
            position += 1
            var elements: [JSONValue] = []
            skipWhitespace()
            if next == "]" {
                position += 1
                return Read(value: .array(elements), isWhole: true)
            }
            while let element = value() {
                elements.append(element.value)
                guard element.isWhole else { break }
                skipWhitespace()
                if next == "," {
                    position += 1
                } else {
                    guard next == "]" else { break }
                    position += 1
                    return Read(value: .array(elements), isWhole: true)
                }
            }
            return Read(value: .array(elements), isWhole: false)
        }

        /// A string, from its opening quote: its text so far, and whether it was closed.
        /// An escape that is cut off or not JSON's ends it where it began.
        private mutating func string() -> (text: String, isWhole: Bool) {
            position += 1
            var text = String.UnicodeScalarView()
            while let scalar = next {
                position += 1
                switch scalar {
                case "\"":
                    return (String(text), true)
                case "\\":
                    guard let escaped = escape() else { return (String(text), false) }
                    text.append(escaped)
                default:
                    text.append(scalar)
                }
            }
            return (String(text), false)
        }

        /// What follows a backslash in a string. `nil` when the text ends first, or the
        /// escape is not one JSON has.
        private mutating func escape() -> Unicode.Scalar? {
            guard let letter = next else { return nil }
            position += 1
            switch letter {
            case "\"", "\\", "/": return letter
            case "b": return "\u{8}"
            case "f": return "\u{C}"
            case "n": return "\n"
            case "r": return "\r"
            case "t": return "\t"
            case "u": break
            default: return nil
            }
            guard let unit = hexUnit() else { return nil }
            if let scalar = Unicode.Scalar(unit) { return scalar }
            // A character outside the first 65,536 is written as two escapes: a high
            // surrogate, then a low one.
            guard (0xD800...0xDBFF).contains(unit), next == "\\" else { return nil }
            position += 1
            guard next == "u" else { return nil }
            position += 1
            guard let low = hexUnit(), (0xDC00...0xDFFF).contains(low) else { return nil }
            return Unicode.Scalar(0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00))
        }

        /// Four hexadecimal digits. `nil` when there are not four.
        private mutating func hexUnit() -> UInt16? {
            guard position + 4 <= scalars.count else { return nil }
            let digits = String(String.UnicodeScalarView(scalars[position..<position + 4]))
            guard let unit = UInt16(digits, radix: 16), digits.allSatisfy(\.isHexDigit) else { return nil }
            position += 4
            return unit
        }

        private mutating func literal(_ word: String, is value: JSONValue) -> Read? {
            let letters = Array(word.unicodeScalars)
            guard position + letters.count <= scalars.count,
                Array(scalars[position..<position + letters.count]) == letters
            else { return nil }
            position += letters.count
            return Read(value: value, isWhole: true)
        }

        /// A number, once something follows it: until then it may still grow.
        private mutating func number() -> Read? {
            let start = position
            while let scalar = next, Self.numberScalars.contains(scalar) { position += 1 }
            guard position > start, position < scalars.count else { return nil }
            let token = String(String.UnicodeScalarView(scalars[start..<position]))
            if let whole = Int(token) { return Read(value: .int(whole), isWhole: true) }
            guard let number = Double(token), number.isFinite else { return nil }
            if let whole = Int(exactly: number) { return Read(value: .int(whole), isWhole: true) }
            return Read(value: .double(number), isWhole: true)
        }

        private static let numberScalars = Set("-+0123456789.eE".unicodeScalars)

        private mutating func skipWhitespace() {
            while let scalar = next, scalar == " " || scalar == "\n" || scalar == "\t" || scalar == "\r" {
                position += 1
            }
        }
    }
}
