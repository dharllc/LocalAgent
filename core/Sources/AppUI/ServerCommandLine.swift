import Foundation

/// A command line split into words the way a POSIX shell splits one, for a server's command
/// field. See docs/spec/mcp.md, "Settings".
///
/// A server's command is one program, and its arguments are separate (docs/spec/mcp.md,
/// "Starting a server"). People paste a whole command line all the same, so Settings splits
/// what it is given:
///
/// - Words are separated by spaces, tabs and line breaks.
/// - Inside single quotes everything is itself.
/// - Inside double quotes a backslash before `"`, `\`, `$` or a backquote gives that
///   character, and a backslash before anything else is itself.
/// - Outside quotes a backslash makes the next character itself. A backslash at the very
///   end is itself.
/// - A backslash before a line break, outside single quotes, removes both: a command
///   written over several lines.
/// - `""` and `''` are a word with nothing in it.
///
/// Nothing is expanded: `$HOME`, `~`, `*` and `#` are plain characters, as they are when the
/// server is started.
enum ServerCommandLine {
    enum SplitError: Error, Hashable {
        /// A quote was opened and not closed.
        case unterminatedQuote(Character)
    }

    static func split(_ line: String) throws(SplitError) -> [String] {
        var words: [String] = []
        var word = ""
        // Whether a word has begun: `""` begins one and adds nothing to it.
        var isInWord = false
        var quote: Character?
        var characters = line.makeIterator()
        while let character = characters.next() {
            if let open = quote {
                if character == open {
                    quote = nil
                } else if open == "\"", character == "\\" {
                    word += escapedInDoubleQuotes(characters.next())
                } else {
                    word.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                isInWord = true
            } else if character == "\\" {
                let next = characters.next()
                if next?.isNewline != true {
                    word.append(next ?? "\\")
                    isInWord = true
                }
            } else if isSeparator(character) {
                if isInWord { words.append(word) }
                word = ""
                isInWord = false
            } else {
                word.append(character)
                isInWord = true
            }
        }
        if let quote { throw .unterminatedQuote(quote) }
        if isInWord { words.append(word) }
        return words
    }

    /// What a backslash and the character after it stand for inside double quotes.
    private static func escapedInDoubleQuotes(_ next: Character?) -> String {
        guard let next else { return "\\" }
        if next.isNewline { return "" }
        return "\"\\$`".contains(next) ? String(next) : "\\" + String(next)
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character == " " || character == "\t" || character.isNewline
    }

    /// A word written so that ``split(_:)`` gives it back as one word: as it is when it
    /// has nothing a shell would read, in single quotes otherwise. This is how a saved
    /// command is put back into the command field, so that saving it again does not split a
    /// path with a space in it.
    static func quoted(_ word: String) -> String {
        let isPlain = !word.isEmpty && !word.contains { isSeparator($0) || "'\"\\".contains($0) }
        return isPlain ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
