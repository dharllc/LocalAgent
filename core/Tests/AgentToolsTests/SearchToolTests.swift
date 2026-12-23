import AppCore
import Foundation
import Testing

@testable import AgentTools

@Suite("search")
struct SearchToolTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("README.md", "# Project\nSee the TODO list.\n")
        try sandbox.write("Sources/App/main.swift", "import Foundation\n\nfunc main() {\n    // TODO: start\n}\n")
        try sandbox.write("Sources/Lib/Parser.swift", "struct Parser {\n    func parse() {}\n}\n")
        try sandbox.write("Sources/Lib/notes.txt", "todo: lower case\nnothing here\n")
        try sandbox.write("Tests/ParserTests.swift", "func testParse() {}\n")
    }

    // MARK: Files by name

    @Test("A pattern with no slash finds files by name in every folder")
    func findsFilesByName() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["glob": "*.swift"])
        #expect(result.isError == false)
        #expect(result.lines == ["Sources/App/main.swift", "Sources/Lib/Parser.swift", "Tests/ParserTests.swift"])

        #expect(
            await session.run("search", ["glob": "parser*"]).lines == [
                "Sources/Lib/Parser.swift", "Tests/ParserTests.swift",
            ]
        )
        #expect(await session.run("search", ["glob": "*.{md,txt}"]).lines == ["README.md", "Sources/Lib/notes.txt"])
    }

    @Test("A pattern with a slash is matched against the path from the working folder")
    func findsFilesByPath() async throws {
        let session = try ToolSession.make(in: sandbox)
        #expect(
            await session.run("search", ["glob": "Sources/**/*.swift"]).lines == [
                "Sources/App/main.swift", "Sources/Lib/Parser.swift",
            ]
        )
        #expect(await session.run("search", ["glob": "Sources/*/*.txt"]).lines == ["Sources/Lib/notes.txt"])
        #expect(await session.run("search", ["glob": "Sources/*.swift"]).content == "No matches.")
        #expect(await session.run("search", ["glob": "**/*.md"]).lines == ["README.md"])
        #expect(await session.run("search", ["glob": "./Tests/*"]).lines == ["Tests/ParserTests.swift"])
    }

    @Test("The search can be limited to a folder; folders themselves are not results")
    func searchesInAFolder() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["glob": "*", "path": "Sources/Lib"])
        #expect(result.lines == ["Sources/Lib/Parser.swift", "Sources/Lib/notes.txt"])
    }

    // MARK: Text

    @Test("A regular expression finds lines, reported as path:line: text")
    func findsText() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["regex": "TODO"])
        #expect(result.lines == ["README.md:2: See the TODO list.", "Sources/App/main.swift:4: // TODO: start"])

        let insensitive = await session.run("search", ["regex": "todo", "ignore_case": true])
        #expect(insensitive.lines.count == 3)
        #expect(insensitive.lines.contains("Sources/Lib/notes.txt:1: todo: lower case"))

        let anchored = await session.run("search", ["regex": #"^func \w+\("#])
        #expect(
            anchored.lines == [
                "Sources/App/main.swift:3: func main() {", "Tests/ParserTests.swift:1: func testParse() {}",
            ]
        )
    }

    @Test("With both, text is looked for only in files whose name matches")
    func findsTextInMatchingFiles() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["regex": "(?i)todo", "glob": "*.swift"])
        #expect(result.lines == ["Sources/App/main.swift:4: // TODO: start"])

        let single = await session.run("search", ["regex": "parse", "path": "Sources/Lib/Parser.swift"])
        #expect(single.lines == ["Sources/Lib/Parser.swift:2: func parse() {}"])
    }

    @Test("A line is reported once however often it matches, and a match over several lines by its first")
    func oneResultPerLine() async throws {
        try sandbox.write("repeats.txt", "aaa\nb\naXa\r\nend")
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["regex": "a", "path": "repeats.txt"])
        #expect(result.lines == ["repeats.txt:1: aaa", "repeats.txt:3: aXa"])

        let spanning = await session.run("search", ["regex": #"b\s+aXa\s+end"#, "path": "repeats.txt"])
        #expect(spanning.lines == ["repeats.txt:2: b"])
        let last = await session.run("search", ["regex": "end$", "path": "repeats.txt"])
        #expect(last.lines == ["repeats.txt:4: end"])
    }

    @Test("A long matching line is cut short")
    func clipsLongLines() async throws {
        try sandbox.write("long.txt", "    needle " + String(repeating: "x", count: 500) + "\n")
        var limits = ToolLimits()
        limits.searchMaxLineLength = 12
        let session = try ToolSession.make(in: sandbox, limits: limits)
        let result = await session.run("search", ["regex": "needle", "path": "long.txt"])
        #expect(result.content == "long.txt:1: needle xxxxx…")
    }

    // MARK: What is passed over

    @Test("Noise folders, binary files and oversized files are not searched")
    func skips() async throws {
        try sandbox.write(".git/config", "TODO in git\n")
        try sandbox.write("node_modules/pkg/index.swift", "TODO in a dependency\n")
        try sandbox.write("blob.bin", Data("TODO\u{0}binary".utf8))
        try sandbox.write("latin1.txt", Data([0x54, 0x4F, 0x44, 0x4F, 0xE9]))
        try sandbox.write("big.txt", "TODO " + String(repeating: "x", count: 2_000))
        var limits = ToolLimits()
        limits.searchMaxFileBytes = 1_000
        let session = try ToolSession.make(in: sandbox, limits: limits)

        let text = await session.run("search", ["regex": "TODO"])
        #expect(text.lines == ["README.md:2: See the TODO list.", "Sources/App/main.swift:4: // TODO: start"])
        let names = await session.run("search", ["glob": "*.swift"])
        #expect(!names.content.contains("node_modules"))

        // Naming a noise folder is a request to search it.
        let git = await session.run("search", ["regex": "TODO", "path": ".git"])
        #expect(git.lines == [".git/config:1: TODO in git"])
    }

    @Test("Links are not followed, so a search cannot read outside the working folder")
    func doesNotFollowLinks() async throws {
        try sandbox.write("secret.txt", "TODO: the secret\n", in: sandbox.outside)
        try sandbox.link("file-link.txt", to: sandbox.outside + "/secret.txt")
        try sandbox.link("folder-link", to: sandbox.outside)
        let session = try ToolSession.make(in: sandbox)

        let text = await session.run("search", ["regex": "secret"])
        #expect(text.content == "No matches.")
        let names = await session.run("search", ["glob": "*secret*"])
        #expect(names.content == "No matches.")
        let named = await session.run("search", ["glob": "*link*"])
        #expect(named.content == "No matches.")

        for path in ["folder-link", "file-link.txt", "../outside"] {
            let direct = await session.run("search", ["regex": "secret", "path": .string(path)])
            #expect(direct.isError, "\(path)")
            #expect(direct.content.contains("outside the working folder"), "\(path)")
        }
    }

    @Test("A file that cannot be read is passed over")
    func unreadableFile() async throws {
        try sandbox.write("locked.txt", "TODO locked\n")
        #expect(chmod(sandbox.work + "/locked.txt", 0o000) == 0)
        let session = try ToolSession.make(in: sandbox)
        #expect(await session.run("search", ["regex": "locked"]).content == "No matches.")
    }

    // MARK: Limits

    @Test("Results stop at the limit with a notice")
    func resultLimit() async throws {
        var limits = ToolLimits()
        limits.searchMaxResults = 2
        let session = try ToolSession.make(in: sandbox, limits: limits)

        let names = await session.run("search", ["glob": "*.swift"])
        #expect(names.lines.count == 3)
        #expect(names.lines.prefix(2) == ["Sources/App/main.swift", "Sources/Lib/Parser.swift"])
        #expect(names.lines[2].hasPrefix("[Stopped at 2 results; there may be more."))

        // The limit holds within one file and across files.
        try sandbox.write("many.txt", "x\nx\nx\nx\n")
        let within = await session.run("search", ["regex": "x", "path": "many.txt"])
        #expect(within.lines.prefix(2) == ["many.txt:1: x", "many.txt:2: x"])
        #expect(within.lines.count == 3)
        let across = await session.run("search", ["regex": "(?i)todo"])
        #expect(across.lines.count == 3)
        #expect(across.lines[2].hasPrefix("[Stopped at 2 results"))
    }

    @Test("A search past its time limit returns what it has, with a notice")
    func timeLimit() async throws {
        var limits = ToolLimits()
        limits.searchTimeLimit = .seconds(3)
        // The clock moves a second each time it is read: once for the deadline, then once
        // per look. The third look is at the deadline.
        let session = try ToolSession.make(in: sandbox, limits: limits, clock: TestClock(step: .seconds(1)))
        let result = await session.run("search", ["glob": "*"])
        #expect(result.isError == false)
        #expect(
            result.lines == [
                "README.md",
                "[Stopped at the time limit of 3 seconds; not everything was searched."
                    + " Narrow the search with glob or path.]",
            ]
        )

        // With nothing found yet, the notice is the whole answer: "no matches" would be a lie.
        limits.searchTimeLimit = .seconds(1)
        let hurried = try ToolSession.make(in: sandbox, limits: limits, clock: TestClock(step: .seconds(1)))
        let nothing = await hurried.run("search", ["regex": "TODO"])
        #expect(nothing.lines.count == 1)
        #expect(nothing.content.hasPrefix("[Stopped at the time limit of 1 seconds;"))
    }

    @Test("A search can be interrupted in the middle of a file")
    func interruptedWhileMatching() throws {
        try sandbox.write("many.txt", "x\nx\nx\nx\n")
        let folder = try sandbox.folder
        // Asked once before the file, then at every match and progress report.
        var asked = 0
        let result = try SearchTool.run(
            glob: nil,
            regex: "x",
            path: "many.txt",
            ignoreCase: false,
            in: folder,
            limits: ToolLimits(),
            interruption: {
                asked += 1
                return asked > 3 ? .timeLimit : nil
            }
        )
        let lines = result.components(separatedBy: "\n")
        #expect(lines.first == "many.txt:1: x")
        #expect(lines.count < 5)
        #expect(lines.last?.hasPrefix("[Stopped at the time limit") == true)
    }

    @Test("A stopped search is a stopped call, whatever it had found")
    func cancelled() throws {
        let folder = try sandbox.folder
        var asked = 0
        #expect(throws: ToolFailure.stopped) {
            try SearchTool.run(
                glob: "*",
                regex: nil,
                path: ".",
                ignoreCase: false,
                in: folder,
                limits: ToolLimits(),
                interruption: {
                    asked += 1
                    return asked > 2 ? .cancelled : nil
                }
            )
        }
    }

    // MARK: Errors

    @Test("Nothing found is an answer, not an error")
    func noMatches() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("search", ["regex": "no such text anywhere"])
        #expect(result.content == "No matches.")
        #expect(result.isError == false)
    }

    @Test("A bad pattern or place is an error the model can correct")
    func errors() async throws {
        #expect(mkfifo(sandbox.work + "/pipe", 0o600) == 0)
        let session = try ToolSession.make(in: sandbox)

        let regex = await session.run("search", ["regex": "(unclosed"])
        #expect(regex.isError)
        #expect(regex.content.hasPrefix("\"(unclosed\" is not a valid regular expression: "))

        let glob = await session.run("search", ["glob": "[z-a]"])
        #expect(glob.isError)
        #expect(glob.content.hasPrefix("\"[z-a]\" is not a valid file name pattern."))

        let missing = await session.run("search", ["glob": "*", "path": "nope"])
        #expect(missing.isError)
        #expect(missing.content == "No such file or folder: nope.")

        let pipe = await session.run("search", ["regex": "x", "path": "pipe"])
        #expect(pipe.isError)
        #expect(pipe.content == "pipe is not a regular file and cannot be searched.")
        // A pipe met during a search of a folder is simply not a file to search.
        #expect(await session.run("search", ["glob": "pipe"]).content == "No matches.")
    }
}

@Suite("File name patterns")
struct GlobTests {
    @Test(
        "Patterns translate to anchored regular expressions",
        arguments: [
            ("*.swift", #"^[^/]*\.swift$"#),
            ("a?c", "^a[^/]c$"),
            ("**/*.md", #"^(?:.*/)?[^/]*\.md$"#),
            ("src/**", #"^src\/.*$"#),
            ("a**b", "^a.*b$"),
            ("[abc].txt", #"^[abc]\.txt$"#),
            ("[!a-c]x", "^[^a-c]x$"),
            (#"[\d]"#, #"^[\\d]$"#),
            ("*.{ts,tsx}", #"^[^/]*\.(?:ts|tsx)$"#),
            ("a,b", "^a,b$"),
            ("a}b", #"^a\}b$"#),
            ("a{b", #"^a\{b$"#),
            ("a[b", #"^a\[b$"#),
            ("a[]b", #"^a\[]b$"#),
            ("a+b(c).d", #"^a\+b\(c\)\.d$"#),
            ("", "^$"),
        ]
    )
    func translation(pattern: String, expression: String) {
        #expect(Glob.regularExpression(for: pattern) == expression)
    }

    @Test("A pattern with no slash is matched against the name, one with a slash against the path")
    func nameOrPath() throws {
        let name = try Glob("*.swift")
        #expect(name.matches("main.swift"))
        #expect(name.matches("Sources/App/main.swift"))
        #expect(!name.matches("Sources/App/main.swift.orig"))
        #expect(!name.matches(""))

        let path = try Glob("Sources/*/main.swift")
        #expect(path.matches("Sources/App/main.swift"))
        #expect(!path.matches("Sources/App/Deep/main.swift"))
        #expect(!path.matches("main.swift"))

        let anywhere = try Glob("**/main.swift")
        #expect(anywhere.matches("main.swift"))
        #expect(anywhere.matches("a/b/main.swift"))
        #expect(!anywhere.matches("a/b/notmain.swift"))
    }

    @Test("Matching ignores case, and a leading ./ or / is dropped")
    func caseAndPrefix() throws {
        #expect(try Glob("*.MD").matches("readme.md"))
        #expect(try Glob("./src/*.c").matches("src/a.c"))
        #expect(try Glob("/src/*.c").matches("src/a.c"))
        #expect(try Glob("?.c").matches("é.c"))
        #expect(try Glob("a[]b").matches("a[]b"))
        #expect(try Glob("a{b").matches("a{b"))
    }

    @Test("A pattern that cannot be understood is refused")
    func invalid() {
        #expect(throws: ToolFailure.self) { try Glob("[z-a]") }
        #expect(throws: ToolFailure.self) { try Glob("{{}") }
    }
}
