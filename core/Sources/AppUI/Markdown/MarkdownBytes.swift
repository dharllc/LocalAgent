import Foundation

/// ASCII constants and byte helpers shared by the Markdown parsers and the highlighter.
///
/// The parsers work on UTF-8 bytes and only ever split at ASCII bytes, so every slice they
/// cut is itself valid UTF-8.
enum Ascii {
    static let tab: UInt8 = 0x09
    static let newline: UInt8 = 0x0A
    static let carriageReturn: UInt8 = 0x0D
    static let space: UInt8 = 0x20
    static let bang: UInt8 = 0x21
    static let doubleQuote: UInt8 = 0x22
    static let hash: UInt8 = 0x23
    static let dollar: UInt8 = 0x24
    static let ampersand: UInt8 = 0x26
    static let singleQuote: UInt8 = 0x27
    static let leftParen: UInt8 = 0x28
    static let rightParen: UInt8 = 0x29
    static let star: UInt8 = 0x2A
    static let plus: UInt8 = 0x2B
    static let minus: UInt8 = 0x2D
    static let dot: UInt8 = 0x2E
    static let slash: UInt8 = 0x2F
    static let zero: UInt8 = 0x30
    static let nine: UInt8 = 0x39
    static let colon: UInt8 = 0x3A
    static let lessThan: UInt8 = 0x3C
    static let greaterThan: UInt8 = 0x3E
    static let question: UInt8 = 0x3F
    static let leftBracket: UInt8 = 0x5B
    static let backslash: UInt8 = 0x5C
    static let rightBracket: UInt8 = 0x5D
    static let underscore: UInt8 = 0x5F
    static let backtick: UInt8 = 0x60
    static let lowerH: UInt8 = 0x68
    static let lowerX: UInt8 = 0x78
    static let pipe: UInt8 = 0x7C
    static let tilde: UInt8 = 0x7E

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == space || byte == newline || byte == tab
    }

    static func isDigit(_ byte: UInt8) -> Bool {
        byte >= zero && byte <= nine
    }

    static func isLetter(_ byte: UInt8) -> Bool {
        let lowered = byte | 0x20
        return lowered >= 0x61 && lowered <= 0x7A
    }

    static func isAlphanumeric(_ byte: UInt8) -> Bool {
        isLetter(byte) || isDigit(byte)
    }

    static func isPunctuation(_ byte: UInt8) -> Bool {
        byte > space && byte < 0x7F && !isAlphanumeric(byte)
    }

    static func lowercased(_ byte: UInt8) -> UInt8 {
        byte >= 0x41 && byte <= 0x5A ? byte | 0x20 : byte
    }
}

enum MarkdownBytes {
    /// Whether `bytes` begins with `prefix`. One `memcmp`, so it is cheap even for a long
    /// document.
    static func hasPrefix(_ bytes: [UInt8], _ prefix: [UInt8]) -> Bool {
        guard prefix.count <= bytes.count else { return false }
        return bytes.withUnsafeBytes { whole in
            prefix.withUnsafeBytes { part in
                part.count == 0 || memcmp(whole.baseAddress, part.baseAddress, part.count) == 0
            }
        }
    }

    /// Whether `needle` occurs in `bytes` at `index`.
    static func matches<Bytes: RandomAccessCollection<UInt8>>(
        _ bytes: Bytes,
        at index: Int,
        _ needle: [UInt8]
    ) -> Bool where Bytes.Index == Int {
        guard index + needle.count <= bytes.endIndex else { return false }
        for offset in needle.indices where bytes[index + offset] != needle[offset] { return false }
        return true
    }

    static func string<Bytes: Collection<UInt8>>(_ bytes: Bytes) -> String {
        String(decoding: bytes, as: UTF8.self)
    }
}
