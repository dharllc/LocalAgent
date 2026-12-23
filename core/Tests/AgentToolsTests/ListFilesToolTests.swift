import AppCore
import Foundation
import Testing

@testable import AgentTools

@Suite("list_files")
struct ListFilesToolTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("README.md", "readme")
        try sandbox.write("Sources/App/main.swift", "main")
        try sandbox.write("Sources/App/Deep/Deeper/Deepest/leaf.swift", "leaf")
        try sandbox.write("Sources/Lib/lib.swift", "lib")
        try sandbox.makeFolder("empty")
    }

    @Test("Lists a folder's own entries in sorted order, folders marked with a slash")
    func listsOneLevel() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("list_files")
        #expect(result.isError == false)
        #expect(result.callID == "call-1")
        #expect(result.toolName == "list_files")
        #expect(result.lines == ["README.md", "Sources/", "empty/"])

        let nested = await session.run("list_files", ["path": "Sources"])
        #expect(nested.lines == ["Sources/App/", "Sources/Lib/"])
        // The paths are relative to the working folder however the folder was named.
        let absolute = await session.run("list_files", ["path": .string(sandbox.work + "/Sources/")])
        #expect(absolute.lines == nested.lines)
    }

    @Test("A recursive listing goes three levels deep unless told otherwise")
    func listsRecursively() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("list_files", ["recursive": true])
        #expect(
            result.lines == [
                "README.md",
                "Sources/",
                "Sources/App/",
                "Sources/App/Deep/",
                "Sources/App/main.swift",
                "Sources/Lib/",
                "Sources/Lib/lib.swift",
                "empty/",
            ]
        )

        let shallow = await session.run("list_files", ["recursive": true, "max_depth": 2])
        #expect(shallow.lines == ["README.md", "Sources/", "Sources/App/", "Sources/Lib/", "empty/"])

        let deep = await session.run("list_files", ["path": "Sources/App", "max_depth": 10])
        #expect(
            deep.lines == [
                "Sources/App/Deep/",
                "Sources/App/Deep/Deeper/",
                "Sources/App/Deep/Deeper/Deepest/",
                "Sources/App/Deep/Deeper/Deepest/leaf.swift",
                "Sources/App/main.swift",
            ]
        )
    }

    @Test("Asking for a depth is asking for a recursive listing, unless recursion is turned off")
    func depthImpliesRecursion() async throws {
        let session = try ToolSession.make(in: sandbox)
        let implied = await session.run("list_files", ["max_depth": 2])
        #expect(implied.lines.contains("Sources/App/"))
        let refused = await session.run("list_files", ["max_depth": 2, "recursive": false])
        #expect(refused.lines == ["README.md", "Sources/", "empty/"])
    }

    @Test("Version-control internals and dependency folders are named but not opened")
    func skipsNoise() async throws {
        try sandbox.write(".git/HEAD", "ref")
        try sandbox.write(".git/objects/ab/cdef", "blob")
        try sandbox.write("node_modules/pkg/index.js", "js")
        try sandbox.write(".DS_Store", "finder")
        try sandbox.write("Sources/.DS_Store", "finder")
        try sandbox.write(".gitignore", "build")
        let session = try ToolSession.make(in: sandbox)

        let flat = await session.run("list_files")
        #expect(flat.lines == [".git/", ".gitignore", "README.md", "Sources/", "empty/", "node_modules/"])

        let recursive = await session.run("list_files", ["recursive": true, "max_depth": 1])
        #expect(recursive.lines.contains(".git/ (contents not listed)"))
        #expect(recursive.lines.contains("node_modules/ (contents not listed)"))
        let deep = await session.run("list_files", ["recursive": true])
        #expect(!deep.content.contains("HEAD"))
        #expect(!deep.content.contains("index.js"))
        #expect(!deep.content.contains(".DS_Store"))

        // Naming one of them is a request to look inside it.
        let inside = await session.run("list_files", ["path": ".git"])
        #expect(inside.lines == [".git/HEAD", ".git/objects/"])
    }

    @Test("Links are shown with where they point and are never followed")
    func showsLinks() async throws {
        try sandbox.write("secret.txt", "secret", in: sandbox.outside)
        try sandbox.link("out", to: sandbox.outside)
        try sandbox.link("readme-link", to: "README.md")
        let session = try ToolSession.make(in: sandbox)

        let result = await session.run("list_files", ["recursive": true])
        #expect(result.lines.contains("out -> \(sandbox.outside)"))
        #expect(result.lines.contains("readme-link -> README.md"))
        #expect(!result.content.contains("secret.txt"))
    }

    @Test("A pipe is listed like a file")
    func listsSpecialFiles() async throws {
        #expect(mkfifo(sandbox.work + "/pipe", 0o600) == 0)
        let session = try ToolSession.make(in: sandbox)
        #expect(await session.run("list_files").lines.contains("pipe"))
    }

    @Test("An empty folder says so")
    func emptyFolder() async throws {
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("list_files", ["path": "empty"])
        #expect(result.content == "empty is an empty folder.")
        #expect(result.isError == false)
    }

    @Test("A long listing stops at the limit and says there is more")
    func stopsAtTheLimit() async throws {
        var limits = ToolLimits()
        limits.listMaxEntries = 3
        let session = try ToolSession.make(in: sandbox, limits: limits)

        let result = await session.run("list_files", ["recursive": true])
        #expect(result.lines.count == 4)
        #expect(result.lines.prefix(3) == ["README.md", "Sources/", "Sources/App/"])
        #expect(result.lines[3].hasPrefix("[Stopped after 3 entries; there are more."))

        // Exactly at the limit there is nothing more to mention.
        let exact = await session.run("list_files")
        #expect(exact.lines == ["README.md", "Sources/", "empty/"])
    }

    @Test("A folder inside the listing that cannot be read is listed as a folder with nothing in it")
    func unreadableSubfolder() async throws {
        #expect(chmod(sandbox.work + "/Sources/Lib", 0o000) == 0)
        let session = try ToolSession.make(in: sandbox)
        let result = await session.run("list_files", ["path": "Sources", "recursive": true])
        #expect(result.lines.contains("Sources/Lib/"))
        #expect(!result.content.contains("lib.swift"))
    }

    @Test("What cannot be listed is an error the model can act on")
    func errors() async throws {
        let session = try ToolSession.make(in: sandbox)

        let missing = await session.run("list_files", ["path": "nope"])
        #expect(missing.isError)
        #expect(missing.content == "No such folder: nope.")

        let file = await session.run("list_files", ["path": "README.md"])
        #expect(file.isError)
        #expect(file.content == "README.md is a file, not a folder. Use read_file to read it.")

        #expect(chmod(sandbox.work + "/empty", 0o000) == 0)
        let unreadable = await session.run("list_files", ["path": "empty"])
        #expect(unreadable.isError)
        #expect(unreadable.content.hasPrefix("Could not list empty: "))

        let outside = await session.run("list_files", ["path": ".."])
        #expect(outside.isError)
        #expect(outside.content.contains("outside the working folder"))
    }

    @Test("A listing that is stopped part way is a stopped call, not a short listing")
    func stops() throws {
        let folder = try sandbox.folder
        var asked = 0
        #expect(throws: ToolFailure.stopped) {
            try ListFilesTool.run(
                path: ".",
                recursive: true,
                maxDepth: nil,
                in: folder,
                limits: ToolLimits(),
                shouldStop: {
                    asked += 1
                    return asked == 3
                }
            )
        }
        #expect(asked == 3)
    }
}
