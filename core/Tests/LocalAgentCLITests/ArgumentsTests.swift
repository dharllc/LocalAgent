import Testing

@testable import LocalAgentCLI

@Suite("A command's arguments")
struct ArgumentsTests {
    static let options: [Option] = [
        .flag("dry-run"), .flag("help"), .value("model"), .value("file"), .optionalValue("watch"),
    ]

    private func read(_ arguments: String...) throws -> Arguments {
        try Arguments(arguments, options: Self.options)
    }

    /// The sentence a mistake is answered with, or `nil` when the arguments are read.
    private func mistake(_ arguments: String...) -> String? {
        do {
            _ = try Arguments(arguments, options: Self.options)
            return nil
        } catch {
            return error.message
        }
    }

    @Test("No arguments are no options")
    func none() throws {
        let arguments = try read()
        #expect(!arguments.has("dry-run"))
        #expect(arguments.value("model") == nil)
        #expect(arguments.all("file").isEmpty)
    }

    @Test("A flag is there or it is not, and has no value")
    func flag() throws {
        let arguments = try read("--dry-run")
        #expect(arguments.has("dry-run"))
        #expect(!arguments.has("help"))
        #expect(arguments.value("dry-run") == nil)
        #expect(arguments.all("dry-run").isEmpty)
    }

    @Test("-h is --help")
    func shortHelp() throws {
        #expect(try read("-h").has("help"))
        #expect(try read("--dry-run", "-h") == read("--dry-run", "--help"))
    }

    @Test("An option's value is the next argument, or follows an equals sign")
    func value() throws {
        #expect(try read("--model", "org/vision").value("model") == "org/vision")
        #expect(try read("--model=org/vision").value("model") == "org/vision")
        #expect(try read("--model", "org/vision") == read("--model=org/vision"))
        // Only the first equals sign divides the name from the value.
        #expect(try read("--model=a=b").value("model") == "a=b")
        // Nothing after the sign is an empty value, which is still a value.
        #expect(try read("--model=").value("model") == "")
    }

    @Test("The next argument is the value whatever it looks like")
    func valueThatLooksLikeAnOption() throws {
        let arguments = try read("--model", "--dry-run")
        #expect(arguments.value("model") == "--dry-run")
        #expect(!arguments.has("dry-run"))
    }

    @Test("An option given twice keeps every value, and the last is its value")
    func repeated() throws {
        let arguments = try read("--file", "a.png", "--file=b.png", "--model", "one", "--model", "two")
        #expect(arguments.all("file") == ["a.png", "b.png"])
        #expect(arguments.value("file") == "b.png")
        #expect(arguments.value("model") == "two")
    }

    @Test("An option that may take a value takes the next argument unless it begins with a hyphen")
    func optionalValue() throws {
        let alone = try read("--watch")
        #expect(alone.has("watch"))
        #expect(alone.value("watch") == nil)

        #expect(try read("--watch", "Desktop").value("watch") == "Desktop")
        #expect(try read("--watch=Desktop").value("watch") == "Desktop")

        let followed = try read("--watch", "--dry-run")
        #expect(followed.has("watch"))
        #expect(followed.value("watch") == nil)
        #expect(followed.has("dry-run"))
        // A folder whose name begins with a hyphen is given after the equals sign.
        #expect(try read("--watch=-old").value("watch") == "-old")
    }

    @Test("Anything that is not an option or an option's value is refused")
    func bareArgument() {
        #expect(mistake("Desktop") == "Unexpected argument: Desktop. Put a path with spaces in quotes.")
        // A path with a space that was not quoted: its second half is a bare argument.
        #expect(
            mistake("--file", "/tmp/My", "Picture.png")
                == "Unexpected argument: Picture.png. Put a path with spaces in quotes."
        )
        #expect(mistake("--") == "Unexpected argument: --. Put a path with spaces in quotes.")
        #expect(mistake("-x") == "Unexpected argument: -x. Put a path with spaces in quotes.")
        #expect(mistake("") == "Unexpected argument: . Put a path with spaces in quotes.")
    }

    @Test("An option the command does not take is refused by name")
    func unknownOption() {
        #expect(mistake("--force") == "Unknown option: --force.")
        #expect(mistake("--force=yes") == "Unknown option: --force.")
        #expect(mistake("--dry-run", "--Model", "x") == "Unknown option: --Model.")
    }

    @Test("A flag given a value, and a value left out, are refused")
    func wrongShape() {
        #expect(mistake("--dry-run=yes") == "--dry-run takes no value.")
        #expect(mistake("--model") == "--model needs a value.")
        #expect(mistake("--dry-run", "--file") == "--file needs a value.")
    }

    @Test("Good arguments are read", arguments: [["--dry-run"], ["--model", "x"], ["--watch"], []])
    func noMistake(_ arguments: [String]) throws {
        _ = try Arguments(arguments, options: Self.options)
    }
}
