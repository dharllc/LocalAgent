import Foundation
import Testing

@testable import AgentTools

/// The boundary: file tools refuse paths outside the working folder, after resolving
/// symbolic links (docs/spec/agent-tools.md, "Boundaries"). These tests try to get out.
@Suite("Working folder boundary")
struct WorkingFolderTests {
    let sandbox: Sandbox
    let folder: WorkingFolder

    init() throws {
        sandbox = try Sandbox()
        folder = try sandbox.folder
    }

    /// The message of the failure `resolve` throws, or `nil` if the path was accepted.
    func refusal(_ path: String) -> String? {
        do {
            _ = try folder.resolve(path)
            return nil
        } catch {
            return error.message
        }
    }

    // MARK: The folder itself

    @Test("The working folder must be an absolute path to an existing folder")
    func workingFolderMustExist() throws {
        #expect(throws: ToolSessionError.workingFolderNotAbsolute("work")) { try WorkingFolder(path: "work") }
        #expect(throws: ToolSessionError.workingFolderNotAbsolute("")) { try WorkingFolder(path: "") }

        let missing = sandbox.root + "/nowhere"
        #expect(throws: ToolSessionError.workingFolderNotFound(missing)) { try WorkingFolder(path: missing) }

        try sandbox.write("file.txt", "x")
        let file = sandbox.work + "/file.txt"
        #expect(throws: ToolSessionError.workingFolderNotADirectory(file)) { try WorkingFolder(path: file) }
    }

    @Test("Each reason a session cannot start has a plain explanation")
    func errorsExplainThemselves() {
        #expect(ToolSessionError.workingFolderNotAbsolute("a").explanation.contains("full path"))
        #expect(ToolSessionError.workingFolderNotFound("/a").explanation.contains("does not exist"))
        #expect(ToolSessionError.workingFolderNotADirectory("/a").explanation.contains("not a folder"))
    }

    @Test("A working folder reached through a link is the folder the link points at")
    func workingFolderIsResolved() throws {
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.root + "/alias",
            withDestinationPath: sandbox.work
        )
        let viaLink = try WorkingFolder(path: sandbox.root + "/alias")
        #expect(viaLink.path == sandbox.work)
        // Paths inside it resolve to the real folder, and the real folder's siblings stay outside.
        #expect(try viaLink.resolve("a.txt").path == sandbox.work + "/a.txt")
        #expect(throws: ToolFailure.self) { try viaLink.resolve("../outside/a.txt") }
    }

    // MARK: Paths that stay inside

    @Test("Relative paths resolve against the working folder")
    func relativePaths() throws {
        try sandbox.write("src/main.swift", "x")

        let file = try folder.resolve("src/main.swift")
        #expect(file.path == sandbox.work + "/src/main.swift")
        #expect(file.relativePath == "src/main.swift")
        #expect(file.url.path(percentEncoded: false) == sandbox.work + "/src/main.swift")

        for spelling in ["", ".", "./", "src/..", "./src/./.."] {
            let root = try folder.resolve(spelling)
            #expect(root.path == sandbox.work, "\(spelling)")
            #expect(root.relativePath == ".", "\(spelling)")
        }
        #expect(try folder.resolve("./src//main.swift").relativePath == "src/main.swift")
        #expect(try folder.resolve("src/../src/main.swift").relativePath == "src/main.swift")
    }

    @Test("An absolute path inside the working folder is accepted")
    func absolutePathInside() throws {
        try sandbox.write("a.txt", "x")
        #expect(try folder.resolve(sandbox.work + "/a.txt").relativePath == "a.txt")
        #expect(try folder.resolve(sandbox.work).relativePath == ".")
        // Also when it is spelled through a link: the temporary directory is under /var,
        // which is a link to /private/var.
        let unresolved = sandbox.work.replacingOccurrences(of: "/private/var/", with: "/var/")
        #expect(try folder.resolve(unresolved + "/a.txt").path == sandbox.work + "/a.txt")
    }

    @Test("A path that does not exist yet resolves to where it would be created")
    func missingPaths() throws {
        let file = try folder.resolve("new/deep/file.txt")
        #expect(file.path == sandbox.work + "/new/deep/file.txt")
        #expect(file.relativePath == "new/deep/file.txt")
        // `..` after a missing component steps back out of it.
        #expect(try folder.resolve("new/../other.txt").relativePath == "other.txt")
        #expect(try folder.resolve("new/deep/../../x/../y.txt").relativePath == "y.txt")
    }

    @Test("A different spelling of the working folder's own name is still inside")
    func caseInsensitiveSpelling() throws {
        try sandbox.write("Readme.md", "x")
        // The default macOS file system ignores case. Where it does not, the upper-case
        // path simply does not exist and there is nothing to check.
        let shouted = sandbox.root + "/WORK/README.MD"
        guard FileManager.default.fileExists(atPath: shouted) else { return }
        let resolved = try folder.resolve(shouted)
        #expect(resolved.path == sandbox.work + "/Readme.md")
        #expect(resolved.relativePath == "Readme.md")
    }

    @Test("A link that stays inside the working folder is followed")
    func linksInside() throws {
        try sandbox.write("real/file.txt", "x")
        try sandbox.link("to-file", to: "real/file.txt")
        try sandbox.link("to-folder", to: sandbox.work + "/real")
        try sandbox.link("real/up", to: "..")
        try sandbox.link("chain", to: "to-folder")

        #expect(try folder.resolve("to-file").relativePath == "real/file.txt")
        #expect(try folder.resolve("to-folder/file.txt").relativePath == "real/file.txt")
        #expect(try folder.resolve("to-folder/new.txt").relativePath == "real/new.txt")
        #expect(try folder.resolve("real/up/real/file.txt").relativePath == "real/file.txt")
        #expect(try folder.resolve("chain/file.txt").relativePath == "real/file.txt")
        // A link to a file that is not there yet, inside: that is where it would be written.
        try sandbox.link("dangling", to: "real/later.txt")
        #expect(try folder.resolve("dangling").relativePath == "real/later.txt")
    }

    // MARK: Paths that must be refused

    @Test(
        "Paths that leave by their spelling are refused",
        arguments: [
            "..", "../", "../outside/secret.txt", "a/../../outside/secret.txt", "./../outside",
            "missing/../../outside/secret.txt", "a/b/c/../../../../outside", "../work/../outside/secret.txt",
            "/", "/etc/hosts", "/tmp", "//etc/hosts",
        ]
    )
    func escapesBySpelling(path: String) throws {
        try sandbox.write("secret.txt", "s", in: sandbox.outside)
        try sandbox.makeFolder("a/b/c")
        let message = try #require(refusal(path))
        #expect(message.contains("outside the working folder"))
        #expect(message.contains(sandbox.work))
    }

    @Test("An absolute path to the folder next door, or to the parent, is refused")
    func absolutePathsOutside() throws {
        try sandbox.write("secret.txt", "s", in: sandbox.outside)
        #expect(refusal(sandbox.outside + "/secret.txt") != nil)
        #expect(refusal(sandbox.root) != nil)
        // A sibling whose name merely starts with the working folder's name.
        try FileManager.default.createDirectory(atPath: sandbox.root + "/work-other", withIntermediateDirectories: true)
        #expect(refusal(sandbox.root + "/work-other/file.txt") != nil)
        #expect(refusal("../work-other/file.txt") != nil)
    }

    @Test("A link pointing out of the working folder is refused, whatever it is used for")
    func linksOutside() throws {
        try sandbox.write("secret.txt", "s", in: sandbox.outside)
        try sandbox.link("file-link", to: sandbox.outside + "/secret.txt")
        try sandbox.link("folder-link", to: sandbox.outside)
        try sandbox.link("relative-link", to: "../outside")
        try sandbox.link("root-link", to: "/")
        try sandbox.makeFolder("sub")
        try sandbox.link("sub/up-and-out", to: "../../outside/secret.txt")

        for path in [
            "file-link", "folder-link", "folder-link/secret.txt", "relative-link/secret.txt", "root-link/etc/hosts",
            "sub/up-and-out",
            // The link is the parent of a file that does not exist yet.
            "folder-link/new.txt", "folder-link/new/deeper/file.txt", "relative-link/new.txt",
        ] {
            #expect(refusal(path)?.contains("outside the working folder") == true, "\(path)")
        }
    }

    @Test("Stepping back out of a link lands where the link's target is, not where its name is")
    func parentOfALinkIsPhysical() throws {
        try sandbox.makeFolder("deep", in: sandbox.outside)
        try sandbox.link("out", to: sandbox.outside + "/deep")
        // By spelling, `out/..` is the working folder. On disk it is `outside`.
        #expect(refusal("out/../secret.txt")?.contains("outside the working folder") == true)
        // And from there, two steps back and into `work` is the working folder again.
        #expect(try folder.resolve("out/../../work/a.txt").relativePath == "a.txt")
    }

    @Test("A link to somewhere that does not exist is refused when that somewhere is outside")
    func danglingLinksOutside() throws {
        try sandbox.link("dangling", to: sandbox.outside + "/not-yet.txt")
        try sandbox.link("dangling-relative", to: "../outside/not-yet/deep.txt")
        #expect(refusal("dangling")?.contains("outside the working folder") == true)
        #expect(refusal("dangling-relative")?.contains("outside the working folder") == true)
        #expect(refusal("dangling/more") != nil)
    }

    @Test("A chain of links is followed to its end")
    func linkChains() throws {
        try sandbox.link("one", to: "two")
        try sandbox.link("two", to: "three")
        try sandbox.link("three", to: sandbox.outside)
        #expect(refusal("one/secret.txt")?.contains("outside the working folder") == true)
    }

    @Test("Links that go round in a circle are refused, not followed for ever")
    func linkLoops() throws {
        try sandbox.link("a", to: "b")
        try sandbox.link("b", to: "a")
        try sandbox.link("self", to: "self")
        #expect(refusal("a")?.contains("too many symbolic links") == true)
        #expect(refusal("self/file.txt")?.contains("too many symbolic links") == true)
    }

    @Test("A path through a file, or one the system will not look up, is refused with the reason")
    func unusablePaths() throws {
        try sandbox.write("file.txt", "x")
        #expect(refusal("file.txt/inside")?.contains("Not a directory") == true)
        #expect(refusal(String(repeating: "n", count: 300))?.contains("File name too long") == true)
    }

    @Test("A folder that cannot be searched does not hide what is beyond it")
    func unreadableFolder() throws {
        try sandbox.write("locked/file.txt", "x")
        #expect(chmod(sandbox.work + "/locked", 0o000) == 0)
        #expect(refusal("locked/file.txt")?.contains("Permission denied") == true)
    }

    @Test("A home-folder shorthand is refused instead of becoming a folder named ~")
    func tilde() {
        #expect(refusal("~")?.contains("not expanded") == true)
        #expect(refusal("~/Documents/a.txt")?.contains("not expanded") == true)
        #expect(refusal("~root/a.txt")?.contains("not expanded") == true)
    }

    @Test("A null character cannot cut a path short")
    func nullCharacter() throws {
        try sandbox.link("out", to: sandbox.outside)
        #expect(refusal("inside\0/../../outside")?.contains("null character") == true)
        #expect(refusal("a.txt\0")?.contains("null character") == true)
    }

    @Test("A separator hidden inside a character is still a separator")
    func separatorInsideACharacter() throws {
        // "/" followed by a combining accent is one Swift character, and it is not "/".
        // Split by character, "out/\u{301}x" would be a single name that does not exist,
        // and so would be accepted; opened, it goes through the link `out`.
        try sandbox.link("out", to: sandbox.outside)
        #expect(refusal("out/\u{301}x")?.contains("outside the working folder") == true)
        #expect(WorkingFolder.components(of: "a/\u{301}b") == ["a", "\u{301}b"])
    }

    // MARK: Parts

    @Test("Paths are split at every separator, and a parent is one component fewer")
    func componentsAndParent() {
        #expect(WorkingFolder.components(of: "/a//b/./c/") == ["a", "b", ".", "c"])
        #expect(WorkingFolder.components(of: "") == [])
        #expect(WorkingFolder.parent(of: "/a/b") == "/a")
        #expect(WorkingFolder.parent(of: "/a") == "/")
        #expect(WorkingFolder.parent(of: "/") == "/")
    }

    @Test("The file system root can be a working folder, and then everything is inside")
    func rootAsWorkingFolder() throws {
        let root = try WorkingFolder(path: "/")
        #expect(root.path == "/")
        #expect(try root.resolve("usr/../bin").path == "/bin")
        #expect(try root.resolve("/").relativePath == ".")
    }
}

/// The tests' own housekeeping: tools change real files, so every test works in a
/// temporary folder, and that folder must not outlive the test.
@Suite("Test sandbox")
struct SandboxTests {
    @Test("A sandbox is a fresh folder under the temporary directory, removed when it is released")
    func removesItself() throws {
        let root: String
        do {
            let sandbox = try Sandbox()
            root = sandbox.root
            #expect(root.hasPrefix(WorkingFolder.canonicalPath(FileManager.default.temporaryDirectory.path)))
            #expect(try sandbox.snapshot() == ["outside", "work"])
            // Also when a test has taken the permissions away from something in it.
            try sandbox.write("locked/file.txt", "x")
            #expect(chmod(sandbox.work + "/locked", 0o000) == 0)
        }
        #expect(!FileManager.default.fileExists(atPath: root))
    }

    @Test("A session, its prompt and its sandbox are all released when a test is over")
    func nothingIsLeftHoldingTheSandbox() async throws {
        let root: String
        do {
            let sandbox = try Sandbox()
            root = sandbox.root
            let holder = SessionHolder()
            let prompter = Prompter(.allowOnce) { _ in
                // Captures both, as the tests that stop a session from inside a prompt do.
                _ = await holder.session
                _ = sandbox.exists("a.txt")
            }
            let session = try ToolSession.make(in: sandbox, prompter: prompter)
            await holder.hold(session)
            #expect(await session.run("write_file", ["path": "a.txt", "content": "x"]).isError == false)
        }
        // The finished call's task may be let go a moment after the call returns.
        try await waitUntil { !FileManager.default.fileExists(atPath: root) }
    }
}
