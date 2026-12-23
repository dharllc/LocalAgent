import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Making a name one safe path component")
struct PathComponentTests {
    /// A string of one character, by its number: a control or format character written
    /// out in a test would not be seen.
    static func character(_ value: UInt32) -> String {
        String(Character(Unicode.Scalar(value)!))
    }

    private func problem(_ raw: String) -> PathComponent.Problem? {
        do {
            _ = try PathComponent.make(raw)
            return nil
        } catch {
            return error
        }
    }

    @Test("A plain name is kept as it is")
    func plain() throws {
        #expect(try PathComponent.make("Maps and Routes") == "Maps and Routes")
        #expect(try PathComponent.make("Xcode 27.0.1 Notes") == "Xcode 27.0.1 Notes")
        #expect(try PathComponent.make("Café Menü – 2") == "Café Menü – 2")
    }

    @Test("Space around a name, runs of space inside it, and dots and spaces at its end are tidied away")
    func tidied() throws {
        #expect(try PathComponent.make("  Maps   and  Routes  ") == "Maps and Routes")
        // A no-break space is a space like any other.
        #expect(try PathComponent.make("Maps" + Self.character(0xA0) + "and Routes") == "Maps and Routes")
        #expect(try PathComponent.make("Notes. . ") == "Notes")
        #expect(try PathComponent.make("Error Messages...") == "Error Messages")
        #expect(try PathComponent.make("\nReceipts\n") == "Receipts")
    }

    @Test("A path separator is refused", arguments: ["a/b", "/etc/passwd", "a\\b", "a:b", "../x", "Maps/Routes"])
    func separators(raw: String) {
        #expect(problem(raw) == .separator)
    }

    @Test("A name that means another folder is refused", arguments: [".", "..", " .. ", " . "])
    func traversal(raw: String) {
        #expect(problem(raw) == .traversal)
    }

    @Test("A name beginning with a dot is refused", arguments: [".hidden", "..hidden", "...", ".ssh"])
    func hidden(raw: String) {
        #expect(problem(raw) == .hidden)
    }

    @Test("A control character, a line break inside the name, and a character that hides or reorders text are refused")
    func controlCharacters() {
        let characters: [UInt32] = [
            0x00, 0x07, 0x09, 0x0A, 0x0D, 0x1B, 0x7F, 0x85,
            // A zero-width space, a right-to-left override, a line and a paragraph separator.
            0x200B, 0x202E, 0x2028, 0x2029,
        ]
        for value in characters {
            #expect(
                problem("Maps" + Self.character(value) + "Routes") == .controlCharacter,
                "U+\(String(value, radix: 16))"
            )
        }
    }

    @Test("Nothing at all is refused", arguments: ["", " ", "\t\n  "])
    func empty(raw: String) {
        #expect(problem(raw) == .empty)
    }

    @Test(
        "A name some system reserves is refused, with an extension or without",
        arguments: ["CON", "con", "con.txt", "Prn", "AUX", "nul", "NUL.png", "COM1", "com9.dat", "Lpt1", "LPT9"]
    )
    func reserved(raw: String) {
        #expect(problem(raw) == .reserved)
    }

    @Test(
        "A name that only begins like a reserved one is kept",
        arguments: ["Console", "Auxiliary Notes", "com10", "lpt0", "Nullable"]
    )
    func notReserved(raw: String) throws {
        #expect(try PathComponent.make(raw) == raw)
    }

    @Test("A name that is too long is cut after the last word that fits")
    func cutAtAWord() throws {
        let words = Array(repeating: "Screenshot", count: 12).joined(separator: " ")
        let name = try PathComponent.make(words)
        #expect(name == Array(repeating: "Screenshot", count: 7).joined(separator: " "))
        #expect(name.count <= PathComponent.maxCharacters)
    }

    @Test("A single word that is too long is cut where the limit is")
    func cutInAWord() throws {
        let name = try PathComponent.make(String(repeating: "a", count: 200))
        #expect(name == String(repeating: "a", count: 80))
    }

    @Test("The limit in bytes holds for names whose characters take several")
    func cutByBytes() throws {
        // Seven words of ten characters, three bytes each: 76 characters and 216 bytes.
        let word = String(repeating: "語", count: 10)
        let name = try PathComponent.make(Array(repeating: word, count: 7).joined(separator: " "))
        #expect(name == Array(repeating: word, count: 6).joined(separator: " "))
        #expect(name.utf8.count <= PathComponent.maxBytes)

        // One word of 80 such characters is 240 bytes.
        let single = try PathComponent.make(String(repeating: "語", count: 80))
        #expect(single == String(repeating: "語", count: 66))
    }

    @Test("A name cut so that it ends in a dot or a space loses that too")
    func cutThenTidied() throws {
        let name = try PathComponent.make(String(repeating: "a", count: 79) + ". more words here")
        #expect(name == String(repeating: "a", count: 79))
    }

    @Test("Every problem says what it is")
    func messages() {
        let problems: [PathComponent.Problem] = [.empty, .separator, .traversal, .hidden, .controlCharacter, .reserved]
        #expect(Set(problems.map(\.message)).count == problems.count)
        #expect(PathComponent.Problem.separator.message == "it has a path separator")
    }
}
