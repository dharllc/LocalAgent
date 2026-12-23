import AppCore
import Foundation
import Testing

@testable import AgentTools

@Suite("read_file")
struct ReadFileToolTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("five.txt", "one\ntwo\nthree\nfour\nfive\n")
    }

    @Test("Each line comes with its number and a tab")
    func numbersLines() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("read_file", ["path": "five.txt"])
        #expect(result.isError == false)
        #expect(result.toolName == "read_file")
        #expect(result.content == "1\tone\n2\ttwo\n3\tthree\n4\tfour\n5\tfive")
    }

    @Test("A last line without a line feed is a line; a final line feed is not an extra one")
    func lastLine() async throws {
        try sandbox.write("no-newline.txt", "a\nb")
        try sandbox.write("blank-lines.txt", "a\n\n\n")
        let session = try ToolSession.make(in: sandbox)
        #expect(await session.run("read_file", ["path": "no-newline.txt"]).content == "1\ta\n2\tb")
        #expect(await session.run("read_file", ["path": "blank-lines.txt"]).content == "1\ta\n2\t\n3\t")
    }

    @Test("Windows line endings are split at the line feed and keep their carriage return")
    func windowsLineEndings() async throws {
        try sandbox.write("crlf.txt", "a\r\nb\r\n")
        let session = try ToolSession.make(in: sandbox)
        #expect(await session.run("read_file", ["path": "crlf.txt"]).content == "1\ta\r\n2\tb\r")
    }

    @Test("A line range is returned with a note of what part it is")
    func lineRange() async throws {
        let session = try ToolSession.make(in: sandbox)

        let middle = await session.run("read_file", ["path": "five.txt", "start_line": 2, "end_line": 3])
        #expect(middle.content == "2\ttwo\n3\tthree\n[Showing lines 2-3 of 5.]")

        let tail = await session.run("read_file", ["path": "five.txt", "start_line": 4])
        #expect(tail.content == "4\tfour\n5\tfive\n[Showing lines 4-5 of 5.]")

        let head = await session.run("read_file", ["path": "five.txt", "end_line": 2])
        #expect(head.content == "1\tone\n2\ttwo\n[Showing lines 1-2 of 5.]")

        // An end past the last line is the last line, and then the whole file needs no note.
        let generous = await session.run("read_file", ["path": "five.txt", "end_line": 99])
        #expect(generous.content == "1\tone\n2\ttwo\n3\tthree\n4\tfour\n5\tfive")

        let single = await session.run("read_file", ["path": "five.txt", "start_line": 5, "end_line": 5])
        #expect(single.content == "5\tfive\n[Showing lines 5-5 of 5.]")
    }

    @Test("A start past the end of the file is an error that gives the file's length")
    func startPastTheEnd() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("read_file", ["path": "five.txt", "start_line": 6])
        #expect(result.isError)
        #expect(result.content == "start_line 6 is past the end of five.txt, which has 5 lines.")
    }

    @Test("A long file is cut off at the line limit with a note on how to go on")
    func lineLimit() async throws {
        var limits = ToolLimits()
        limits.readMaxLines = 2
        let session = try ToolSession.make(in: sandbox, limits: limits)

        let first = await session.run("read_file", ["path": "five.txt"])
        #expect(
            first.content
                == "1\tone\n2\ttwo\n[Showing lines 1-2 of 5. The rest did not fit:"
                + " call read_file with start_line 3 to continue.]"
        )
        let next = await session.run("read_file", ["path": "five.txt", "start_line": 3])
        #expect(next.content.hasPrefix("3\tthree\n4\tfour\n[Showing lines 3-4 of 5. The rest did not fit:"))
        let last = await session.run("read_file", ["path": "five.txt", "start_line": 5])
        #expect(last.content == "5\tfive\n[Showing lines 5-5 of 5.]")
    }

    @Test("A long file is cut off at the size limit, on a line boundary, and never returns nothing")
    func sizeLimit() async throws {
        var limits = ToolLimits()
        limits.readMaxBytes = 14
        let session = try ToolSession.make(in: sandbox, limits: limits)
        // "1\tone" and "2\ttwo" are 5 bytes each and a line feed; "3\tthree" would pass 14.
        let result = await session.run("read_file", ["path": "five.txt"])
        #expect(result.content.hasPrefix("1\tone\n2\ttwo\n[Showing lines 1-2 of 5. The rest did not fit:"))

        limits.readMaxBytes = 1
        let tiny = try ToolSession.make(in: sandbox, limits: limits)
        #expect(await tiny.run("read_file", ["path": "five.txt"]).content.hasPrefix("1\tone\n[Showing lines 1-1 of 5."))
    }

    @Test("A very long line is cut off and says how much is missing")
    func longLine() async throws {
        try sandbox.write("long.txt", String(repeating: "x", count: 50) + "\nshort\n")
        var limits = ToolLimits()
        limits.readMaxLineLength = 10
        let session = try ToolSession.make(in: sandbox, limits: limits)
        let result = await session.run("read_file", ["path": "long.txt"])
        #expect(result.content == "1\txxxxxxxxxx [line cut off: 40 more characters]\n2\tshort")
    }

    @Test("An empty file says so")
    func emptyFile() async throws {
        try sandbox.write("empty.txt", "")
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("read_file", ["path": "empty.txt"])
        #expect(result.content == "empty.txt is an empty file.")
        #expect(result.isError == false)
    }

    @Test("A binary file is refused with a message, not dumped")
    func binaryFiles() async throws {
        try sandbox.write("image.bin", Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02]))
        try sandbox.write("latin1.txt", Data([0x63, 0x61, 0x66, 0xE9]))
        let session = try ToolSession.make(in: sandbox)

        let image = await session.run("read_file", ["path": "image.bin"])
        #expect(image.isError)
        #expect(image.content == "image.bin is a binary file (7 bytes) and cannot be shown as text.")

        let latin1 = await session.run("read_file", ["path": "latin1.txt"])
        #expect(latin1.isError)
        #expect(latin1.content.contains("binary file (4 bytes)"))
    }

    @Test("A file over the size limit is refused before it is loaded")
    func tooLarge() async throws {
        var limits = ToolLimits()
        limits.readMaxFileBytes = 10
        let session = try ToolSession.make(in: sandbox, limits: limits)
        let result = await session.run("read_file", ["path": "five.txt"])
        #expect(result.isError)
        #expect(result.content.hasPrefix("five.txt is too large to read (24 bytes; the limit is 10)."))
    }

    @Test("What is not a readable file is an error that says what it is")
    func errors() async throws {
        try sandbox.makeFolder("folder")
        try sandbox.write("locked.txt", "x")
        #expect(chmod(sandbox.work + "/locked.txt", 0o000) == 0)
        #expect(mkfifo(sandbox.work + "/pipe", 0o600) == 0)
        let session = try ToolSession.make(in: sandbox)

        let missing = await session.run("read_file", ["path": "nope.txt"])
        #expect(missing.isError)
        #expect(missing.content == "No such file: nope.txt.")

        let folder = await session.run("read_file", ["path": "folder"])
        #expect(folder.isError)
        #expect(folder.content == "folder is a folder, not a file. Use list_files to see what is in it.")

        // Opening a pipe would wait for ever for someone to write to it.
        let pipe = await session.run("read_file", ["path": "pipe"])
        #expect(pipe.isError)
        #expect(pipe.content == "pipe is not a regular file and cannot be read.")

        let locked = await session.run("read_file", ["path": "locked.txt"])
        #expect(locked.isError)
        #expect(locked.content.hasPrefix("Could not read locked.txt: "))
    }

    @Test("Files outside the working folder cannot be read, directly or through a link")
    func outside() async throws {
        try sandbox.write("secret.txt", "TOP-SECRET", in: sandbox.outside)
        try sandbox.link("link", to: sandbox.outside + "/secret.txt")
        try sandbox.link("folder-link", to: "../outside")
        try sandbox.link("inside-link", to: "five.txt")
        let session = try ToolSession.make(in: sandbox)

        for path in ["../outside/secret.txt", sandbox.outside + "/secret.txt", "link", "folder-link/secret.txt"] {
            let result = await session.run("read_file", ["path": .string(path)])
            #expect(result.isError, "\(path)")
            #expect(result.content.contains("outside the working folder"), "\(path)")
            #expect(!result.content.contains("TOP-SECRET"), "\(path)")
        }
        // A link that stays inside reads the file it points at.
        #expect(await session.run("read_file", ["path": "inside-link"]).content.hasPrefix("1\tone\n"))
    }
}
