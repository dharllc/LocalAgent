import AppCore
import Foundation
import Testing

@testable import AgentTools

@Suite("write_file")
struct WriteFileTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("existing.txt", "one\ntwo\nthree\n")
    }

    /// The file change a permission request describes.
    func preview(_ request: PermissionRequest?) throws -> FileChangePreview {
        guard case .changeFile(let preview) = try #require(request).action else {
            throw Patch.Mismatch(description: "not a file change")
        }
        return preview
    }

    @Test("Creates a file and the folders above it, after showing the path and the diff")
    func createsAFile() async throws {
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.run("write_file", ["path": "notes/deep/a.txt", "content": "alpha\nbeta\n"])
        #expect(
            result.untimed
                == ToolResult(callID: "call-1", toolName: "write_file", content: "Created notes/deep/a.txt (2 lines).")
        )
        #expect(sandbox.read("notes/deep/a.txt") == "alpha\nbeta\n")

        #expect(prompter.requests.count == 1)
        let request = try #require(prompter.requests.first)
        #expect(request.callID == "call-1")
        #expect(request.id == "call-1")
        #expect(request.toolName == "write_file")
        #expect(request.workingFolder == sandbox.work)
        let preview = try preview(request)
        #expect(preview.path == "notes/deep/a.txt")
        #expect(preview.change == .created)
        #expect(preview.diff == "--- /dev/null\n+++ b/notes/deep/a.txt\n@@ -0,0 +1,2 @@\n+alpha\n+beta")
        #expect(preview.linesAdded == 2)
        #expect(preview.linesRemoved == 0)
        #expect(preview.isDiffTruncated == false)

        #expect(await session.changedFiles == [ChangedFile(path: "notes/deep/a.txt", change: .created)])
    }

    @Test("Overwrites a file after showing what changes, and keeps its permissions")
    func overwritesAFile() async throws {
        #expect(chmod(sandbox.work + "/existing.txt", 0o755) == 0)
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.run("write_file", ["path": "existing.txt", "content": "one\n2\nthree\n"])
        #expect(result.content == "Overwrote existing.txt (3 lines).")
        #expect(result.isError == false)
        #expect(sandbox.read("existing.txt") == "one\n2\nthree\n")
        let attributes = try FileManager.default.attributesOfItem(atPath: sandbox.work + "/existing.txt")
        #expect(attributes[.posixPermissions] as? Int == 0o755)

        let preview = try preview(prompter.requests.first)
        #expect(preview.change == .modified)
        #expect(preview.diff == "--- a/existing.txt\n+++ b/existing.txt\n@@ -1,3 +1,3 @@\n one\n-two\n+2\n three")
        #expect(preview.linesAdded == 1)
        #expect(preview.linesRemoved == 1)
        #expect(await session.changedFiles == [ChangedFile(path: "existing.txt", change: .modified)])
    }

    @Test("Denied: nothing is written, and the model is told")
    func denied() async throws {
        let prompter = Prompter(.deny)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let before = try sandbox.snapshot()

        let created = await session.run("write_file", ["path": "new.txt", "content": "x"])
        #expect(created.wasDenied)
        #expect(created.isError)
        #expect(created.content.hasPrefix("The user denied permission for this."))
        let overwritten = await session.run("write_file", ["path": "existing.txt", "content": "x"])
        #expect(overwritten.wasDenied)

        #expect(prompter.requests.count == 2)
        #expect(try sandbox.snapshot() == before)
        #expect(sandbox.read("existing.txt") == "one\ntwo\nthree\n")
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("Writing what is already there changes nothing and asks nothing")
    func unchanged() async throws {
        let prompter = Prompter()
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let result = await session.run("write_file", ["path": "existing.txt", "content": "one\ntwo\nthree\n"])
        #expect(result.content == "existing.txt already has exactly this content. Nothing was written.")
        #expect(result.isError == false)
        #expect(prompter.requests.isEmpty)
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("An empty file can be created")
    func emptyContent() async throws {
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce))
        let result = await session.run("write_file", ["path": "empty.txt", "content": ""])
        #expect(result.content == "Created empty.txt (0 lines).")
        #expect(sandbox.read("empty.txt") == "")
    }

    @Test("Replacing a binary file says so and shows the new content")
    func replacesBinary() async throws {
        try sandbox.write("data.bin", Data([0x00, 0x01, 0x02]))
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        _ = await session.run("write_file", ["path": "data.bin", "content": "text now\n"])

        let preview = try preview(prompter.requests.first)
        #expect(preview.change == .modified)
        #expect(
            preview.diff
                == "Binary file data.bin (3 bytes) will be replaced.\n--- a/data.bin\n+++ b/data.bin\n@@ -0,0 +1,1 @@\n+text now"
        )
        #expect(sandbox.read("data.bin") == "text now\n")
    }

    @Test("A very large new file is shown up to the diff limit, with the full count")
    func largeNewFile() async throws {
        var limits = ToolLimits()
        limits.diffMaxLines = 10
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, limits: limits, prompter: prompter)
        let content = (1...5_000).map { "row \($0)\n" }.joined()
        let result = await session.run("write_file", ["path": "big.txt", "content": .string(content)])
        #expect(result.content == "Created big.txt (5000 lines).")

        let preview = try preview(prompter.requests.first)
        #expect(preview.isDiffTruncated)
        #expect(preview.linesAdded == 5_000)
        #expect(preview.diff.components(separatedBy: "\n").count == 11)
        #expect(preview.diff.hasSuffix("[Diff cut off: 4993 more lines are not shown.]"))
        #expect(sandbox.read("big.txt") == content)
    }

    @Test("What cannot be written is an error before anyone is asked")
    func errorsBeforeAsking() async throws {
        try sandbox.makeFolder("folder")
        #expect(mkfifo(sandbox.work + "/pipe", 0o600) == 0)
        try sandbox.write("locked.txt", "x")
        #expect(chmod(sandbox.work + "/locked.txt", 0o000) == 0)
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let folder = await session.run("write_file", ["path": "folder", "content": "x"])
        #expect(folder.isError)
        #expect(folder.content == "folder is a folder, not a file.")

        let pipe = await session.run("write_file", ["path": "pipe", "content": "x"])
        #expect(pipe.isError)
        #expect(pipe.content == "pipe is not a regular file and cannot be written.")

        let locked = await session.run("write_file", ["path": "locked.txt", "content": "y"])
        #expect(locked.isError)
        #expect(locked.content.hasPrefix("Could not read locked.txt: "))

        #expect(prompter.requests.isEmpty)
    }

    @Test("A write the file system refuses is an error, and is not recorded as a change")
    func writeFails() async throws {
        try sandbox.makeFolder("readonly")
        #expect(chmod(sandbox.work + "/readonly", 0o555) == 0)
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce, .allowOnce))

        let direct = await session.run("write_file", ["path": "readonly/a.txt", "content": "x"])
        #expect(direct.isError)
        #expect(direct.wasDenied == false)
        #expect(direct.content.hasPrefix("Could not write readonly/a.txt: "))
        let nested = await session.run("write_file", ["path": "readonly/sub/a.txt", "content": "x"])
        #expect(nested.content.hasPrefix("Could not write readonly/sub/a.txt: "))
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("Nothing outside the working folder can be written, directly or through a link")
    func outside() async throws {
        try sandbox.write("victim.txt", "untouched", in: sandbox.outside)
        try sandbox.link("file-link", to: sandbox.outside + "/victim.txt")
        try sandbox.link("folder-link", to: "../outside")
        try sandbox.link("dangling", to: sandbox.outside + "/created-through-link.txt")
        let prompter = Prompter(.allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce, .allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let before = try sandbox.snapshot()

        for path in [
            "../outside/victim.txt", sandbox.outside + "/victim.txt", "file-link", "folder-link/victim.txt",
            "folder-link/new.txt", "dangling", "../outside/new/deep.txt",
        ] {
            let result = await session.run("write_file", ["path": .string(path), "content": "PWNED"])
            #expect(result.isError, "\(path)")
            #expect(result.content.contains("outside the working folder"), "\(path)")
        }
        // Refused before the gate: the user is never asked to approve an escape.
        #expect(prompter.requests.isEmpty)
        #expect(try sandbox.snapshot() == before)
        #expect(sandbox.read("victim.txt", in: sandbox.outside) == "untouched")
    }

    @Test("A link that stays inside is written through to the file it points at")
    func linkInside() async throws {
        try sandbox.link("alias.txt", to: "existing.txt")
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let result = await session.run("write_file", ["path": "alias.txt", "content": "via link\n"])
        #expect(result.content == "Overwrote existing.txt (1 lines).")
        #expect(sandbox.read("existing.txt") == "via link\n")
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.work + "/alias.txt") == "existing.txt"
        )
        #expect(try preview(prompter.requests.first).path == "existing.txt")
    }

    // MARK: While the user is deciding

    @Test("If the file changes while the user decides, the approved change is not written over it")
    func fileChangedWhileAsking() async throws {
        let sandbox = sandbox
        let prompter = Prompter(.allowOnce, .allowOnce) { request in
            // Someone else edits the file, or creates it, while the prompt is up.
            guard case .changeFile(let preview) = request.action else { return }
            try? sandbox.write(preview.path, "edited by someone else\n")
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let overwrite = await session.run("write_file", ["path": "existing.txt", "content": "from the model\n"])
        #expect(overwrite.isError)
        #expect(
            overwrite.content
                == "existing.txt changed while waiting for permission, so nothing was written. Read it again and retry."
        )
        #expect(sandbox.read("existing.txt") == "edited by someone else\n")

        let create = await session.run("write_file", ["path": "fresh.txt", "content": "from the model\n"])
        #expect(create.isError)
        #expect(sandbox.read("fresh.txt") == "edited by someone else\n")
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("If the path is turned into a way out while the user decides, nothing is written")
    func pathSwappedWhileAsking() async throws {
        let sandbox = sandbox
        try sandbox.makeFolder("sub")
        let prompter = Prompter(.allowOnce) { _ in
            // The folder the approved file was going into becomes a link to outside.
            try? FileManager.default.removeItem(atPath: sandbox.work + "/sub")
            try? sandbox.link("sub", to: sandbox.outside)
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.run("write_file", ["path": "sub/a.txt", "content": "PWNED"])
        #expect(result.isError)
        #expect(result.content.contains("outside the working folder"))
        #expect(!sandbox.exists("a.txt", in: sandbox.outside))
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("If the path now leads to another file inside, nothing is written either")
    func pathRedirectedWhileAsking() async throws {
        let sandbox = sandbox
        try sandbox.write("other.txt", "other\n")
        let prompter = Prompter(.allowOnce) { _ in
            try? sandbox.link("new.txt", to: "other.txt")
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.run("write_file", ["path": "new.txt", "content": "PWNED"])
        #expect(result.isError)
        #expect(result.content.hasPrefix("new.txt changed while waiting for permission"))
        #expect(sandbox.read("other.txt") == "other\n")
    }

    // MARK: The record of changed files

    @Test("Changed files are listed once each, in the order first touched; a created file stays created")
    func changedFiles() async throws {
        let prompter = Prompter(.allowOnce, .allowOnce, .allowOnce, .allowOnce, .deny)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        _ = await session.run("write_file", ["path": "b.txt", "content": "1"])
        _ = await session.run("write_file", ["path": "existing.txt", "content": "changed"])
        _ = await session.run("write_file", ["path": "./b.txt", "content": "2"])
        _ = await session.run("edit_file", ["path": "existing.txt", "old_text": "changed", "new_text": "again"])
        _ = await session.run("write_file", ["path": "denied.txt", "content": "x"])

        let changed = await session.changedFiles
        #expect(
            changed == [
                ChangedFile(path: "b.txt", change: .created), ChangedFile(path: "existing.txt", change: .modified),
            ]
        )
        #expect(changed.map(\.id) == ["b.txt", "existing.txt"])
    }
}

@Suite("edit_file")
struct EditFileTests {
    let sandbox: Sandbox

    init() throws {
        sandbox = try Sandbox()
        try sandbox.write("code.swift", "let a = 1\nlet b = 2\nlet c = a + b\n")
    }

    @Test("Replaces text that occurs exactly once, after showing the diff")
    func replacesUniqueText() async throws {
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let result = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let b = 2", "new_text": "let b = 20"]
        )
        #expect(
            result.untimed
                == ToolResult(
                    callID: "call-1",
                    toolName: "edit_file",
                    content: "Edited code.swift: replaced 1 occurrence."
                )
        )
        #expect(sandbox.read("code.swift") == "let a = 1\nlet b = 20\nlet c = a + b\n")

        let request = try #require(prompter.requests.first)
        #expect(request.toolName == "edit_file")
        #expect(
            request.action
                == .changeFile(
                    FileChangePreview(
                        path: "code.swift",
                        change: .modified,
                        diff:
                            "--- a/code.swift\n+++ b/code.swift\n@@ -1,3 +1,3 @@\n let a = 1\n-let b = 2\n+let b = 20\n let c = a + b",
                        linesAdded: 1,
                        linesRemoved: 1,
                        isDiffTruncated: false
                    )
                )
        )
        #expect(await session.changedFiles == [ChangedFile(path: "code.swift", change: .modified)])
    }

    @Test("Text can span lines, and can be deleted with an empty replacement")
    func multiLineAndDeletion() async throws {
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce, .allowOnce))
        _ = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let a = 1\nlet b = 2\n", "new_text": "let (a, b) = (1, 2)\n"]
        )
        #expect(sandbox.read("code.swift") == "let (a, b) = (1, 2)\nlet c = a + b\n")
        let deleted = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let c = a + b\n", "new_text": ""]
        )
        #expect(deleted.isError == false)
        #expect(sandbox.read("code.swift") == "let (a, b) = (1, 2)\n")
    }

    @Test("Text that is not there is an error that says how to get it right")
    func notFound() async throws {
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        for oldText in ["let d = 4", "let  b = 2", "Let b = 2", "2\tlet b = 2"] {
            let result = await session.run(
                "edit_file",
                ["path": "code.swift", "old_text": .string(oldText), "new_text": "x"]
            )
            #expect(result.isError, "\(oldText)")
            #expect(result.content.hasPrefix("old_text was not found in code.swift. It must match the file exactly"))
        }
        #expect(prompter.requests.isEmpty)
        #expect(sandbox.read("code.swift") == "let a = 1\nlet b = 2\nlet c = a + b\n")
    }

    @Test("Text that occurs more than once is an error unless every occurrence is wanted")
    func ambiguous() async throws {
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let refused = await session.run("edit_file", ["path": "code.swift", "old_text": "let ", "new_text": "var "])
        #expect(refused.isError)
        #expect(refused.content.hasPrefix("old_text occurs 3 times in code.swift."))
        #expect(refused.content.contains("replace_all"))
        #expect(prompter.requests.isEmpty)

        let all = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let ", "new_text": "var ", "replace_all": true]
        )
        #expect(all.content == "Edited code.swift: replaced 3 occurrences.")
        #expect(sandbox.read("code.swift") == "var a = 1\nvar b = 2\nvar c = a + b\n")
    }

    @Test("Occurrences are counted left to right without overlapping")
    func overlapping() async throws {
        try sandbox.write("a.txt", "aaaaa")
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce))
        let result = await session.run(
            "edit_file",
            ["path": "a.txt", "old_text": "aa", "new_text": "b", "replace_all": true]
        )
        #expect(result.content == "Edited a.txt: replaced 2 occurrences.")
        #expect(sandbox.read("a.txt") == "bba")
    }

    @Test("The match is exact: a different Unicode form of the same letters is not the same text")
    func exactBytes() async throws {
        try sandbox.write("menu.txt", "caf\u{E9}\n")
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce))
        let decomposed = await session.run(
            "edit_file",
            ["path": "menu.txt", "old_text": "cafe\u{301}", "new_text": "tea"]
        )
        #expect(decomposed.isError)
        let precomposed = await session.run(
            "edit_file",
            ["path": "menu.txt", "old_text": "caf\u{E9}", "new_text": "tea"]
        )
        #expect(precomposed.isError == false)
        #expect(sandbox.read("menu.txt") == "tea\n")
    }

    @Test("In a file with Windows line endings, text written with plain ones still matches, and the endings are kept")
    func windowsLineEndings() async throws {
        try sandbox.write("crlf.txt", "first\r\nsecond\r\nthird\r\n")
        let session = try ToolSession.make(in: sandbox, prompter: Prompter(.allowOnce, .allowOnce))

        let result = await session.run(
            "edit_file",
            ["path": "crlf.txt", "old_text": "first\nsecond\n", "new_text": "1\n2\n"]
        )
        #expect(result.content == "Edited crlf.txt: replaced 1 occurrence.")
        #expect(sandbox.read("crlf.txt") == "1\r\n2\r\nthird\r\n")

        // Text already written with the file's endings is used as it is.
        let exact = await session.run(
            "edit_file",
            ["path": "crlf.txt", "old_text": "2\r\nthird", "new_text": "2\r\n3"]
        )
        #expect(exact.isError == false)
        #expect(sandbox.read("crlf.txt") == "1\r\n2\r\n3\r\n")

        let missing = await session.run("edit_file", ["path": "crlf.txt", "old_text": "nope\nnope", "new_text": "x"])
        #expect(missing.isError)
        #expect(missing.content.hasPrefix("old_text was not found in crlf.txt."))
    }

    @Test("What cannot be edited is an error before anyone is asked")
    func errorsBeforeAsking() async throws {
        try sandbox.makeFolder("folder")
        try sandbox.write("data.bin", Data([0x00, 0x01]))
        let prompter = Prompter(.allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        let missing = await session.run("edit_file", ["path": "nope.txt", "old_text": "a", "new_text": "b"])
        #expect(missing.isError)
        #expect(missing.content == "No such file: nope.txt. Use write_file to create a new file.")

        let folder = await session.run("edit_file", ["path": "folder", "old_text": "a", "new_text": "b"])
        #expect(folder.content == "folder is a folder, not a file.")

        let binary = await session.run("edit_file", ["path": "data.bin", "old_text": "a", "new_text": "b"])
        #expect(binary.content == "data.bin is a binary file and cannot be edited as text.")

        #expect(prompter.requests.isEmpty)
    }

    @Test("Denied: the file is left as it was")
    func denied() async throws {
        let prompter = Prompter(.deny)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let result = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let b = 2", "new_text": "let b = 3"]
        )
        #expect(result.wasDenied)
        #expect(result.isError)
        #expect(prompter.requests.count == 1)
        #expect(sandbox.read("code.swift") == "let a = 1\nlet b = 2\nlet c = a + b\n")
        #expect(await session.changedFiles.isEmpty)
    }

    @Test("Nothing outside the working folder can be edited, directly or through a link")
    func outside() async throws {
        try sandbox.write("victim.txt", "untouched", in: sandbox.outside)
        try sandbox.link("link.txt", to: sandbox.outside + "/victim.txt")
        let prompter = Prompter(.allowOnce, .allowOnce)
        let session = try ToolSession.make(in: sandbox, prompter: prompter)

        for path in ["../outside/victim.txt", "link.txt"] {
            let result = await session.run(
                "edit_file",
                ["path": .string(path), "old_text": "untouched", "new_text": "PWNED"]
            )
            #expect(result.isError, "\(path)")
            #expect(result.content.contains("outside the working folder"), "\(path)")
        }
        #expect(prompter.requests.isEmpty)
        #expect(sandbox.read("victim.txt", in: sandbox.outside) == "untouched")
    }

    @Test("If the file changes while the user decides, the approved edit is not applied to it")
    func fileChangedWhileAsking() async throws {
        let sandbox = sandbox
        let prompter = Prompter(.allowOnce) { _ in
            try? sandbox.write("code.swift", "rewritten\n")
        }
        let session = try ToolSession.make(in: sandbox, prompter: prompter)
        let result = await session.run(
            "edit_file",
            ["path": "code.swift", "old_text": "let b = 2", "new_text": "let b = 3"]
        )
        #expect(result.isError)
        #expect(result.content.hasPrefix("code.swift changed while waiting for permission"))
        #expect(sandbox.read("code.swift") == "rewritten\n")
    }

    // MARK: Parts

    @Test("Occurrences and line-ending conversion work on bytes")
    func parts() {
        #expect(FileChange.occurrences(of: Data("ab".utf8), in: Data("abcabab".utf8)).map(\.lowerBound) == [0, 3, 5])
        #expect(FileChange.occurrences(of: Data("x".utf8), in: Data("abc".utf8)).isEmpty)
        #expect(FileChange.withCarriageReturns(Data("a\nb\r\nc\n".utf8)) == Data("a\r\nb\r\nc\r\n".utf8))
        #expect(FileChange.withCarriageReturns(Data("\n".utf8)) == Data("\r\n".utf8))
        #expect(FileChange.withCarriageReturns(Data()) == Data())
    }
}
