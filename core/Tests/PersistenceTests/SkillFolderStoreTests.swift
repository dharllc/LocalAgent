import AppCore
import Foundation
import Persistence
import Testing

/// A temporary folder for one test: the skills folder inside it, and a place beside it for
/// folders that are added from outside.
final class SkillFixture: Sendable {
    let root: URL
    var skills: URL { root.appending(path: "skills", directoryHint: .isDirectory) }
    var outside: URL { root.appending(path: "outside", directoryHint: .isDirectory) }

    init() throws {
        let made = FileManager.default.temporaryDirectory
            .appending(path: "SkillTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        // `/var` is a link on macOS; the store names folders by their standardized path.
        root = made.resolvingSymlinksInPath()
    }

    deinit {
        if let paths = FileManager.default.enumerator(atPath: root.path)?.allObjects as? [String] {
            for path in paths { chmod(root.path + "/" + path, 0o700) }
        }
        try? FileManager.default.removeItem(at: root)
    }

    static func document(_ name: String, _ description: String = "Does a thing.", body: String = "Do the thing.")
        -> String
    {
        "---\nname: \(name)\ndescription: \(description)\n---\n\n\(body)\n"
    }

    /// Writes a file below the skills folder (or below `base`), making its folders.
    func write(_ path: String, _ text: String, in base: URL? = nil) throws {
        try write(path, Data(text.utf8), in: base)
    }

    func write(_ path: String, _ data: Data, in base: URL? = nil) throws {
        let url = (base ?? skills).appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    func read(_ path: String, in base: URL? = nil) -> String? {
        FileManager.default.contents(atPath: (base ?? skills).appending(path: path).path)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func exists(_ path: String, in base: URL? = nil) -> Bool {
        var info = stat()
        return lstat((base ?? skills).appending(path: path).path, &info) == 0
    }

    /// Everything below the skills folder, sorted.
    func listing() -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: skills.path)) ?? []).sorted()
    }
}

@Suite("The skills folder")
struct SkillFolderStoreTests {
    let fixture: SkillFixture
    let store: SkillFolderStore

    init() throws {
        fixture = try SkillFixture()
        store = SkillFolderStore(folder: fixture.skills)
    }

    /// The store's error for a change that must be refused, or `nil` when it went through.
    private func failure(_ work: () async throws -> Void) async -> SkillStoreError? {
        do {
            try await work()
            return nil
        } catch {
            return error as? SkillStoreError
        }
    }

    // MARK: Reading

    @Test("A folder that is not there holds no skills, and that is not a problem")
    func noFolder() async {
        #expect(await store.skills().isEmpty)
        #expect(store.folder == fixture.skills.standardizedFileURL)
        #expect(!fixture.exists(""))
    }

    @Test("Each folder with a SKILL.md is a skill, sorted by name, with its other files")
    func reading() async throws {
        try fixture.write("zeta/SKILL.md", SkillFixture.document("zeta", "The last."))
        try fixture.write("alpha/SKILL.md", SkillFixture.document("alpha", "The first.", body: "# Alpha\n\nGo."))
        try fixture.write("alpha/references/forms.md", "Forms")
        try fixture.write("alpha/scripts/run.sh", "echo hi")
        try fixture.write("alpha/.DS_Store", "x")
        try fixture.write("alpha/.git/config", "x")
        try FileManager.default.createSymbolicLink(
            at: fixture.skills.appending(path: "alpha/link.md"),
            withDestinationURL: fixture.skills.appending(path: "zeta/SKILL.md")
        )

        let skills = await store.skills()
        #expect(skills.map(\.name) == ["alpha", "zeta"])
        let alpha = skills[0]
        #expect(alpha.isUsable)
        #expect(
            alpha.folderPath
                == fixture.skills.appending(path: "alpha", directoryHint: .isDirectory).path(percentEncoded: false)
        )
        #expect(alpha.description == "The first.")
        #expect(alpha.instructions == "# Alpha\n\nGo.")
        #expect(alpha.text == SkillFixture.document("alpha", "The first.", body: "# Alpha\n\nGo."))
        // What a version-control system or the Finder keeps, and links, are left out.
        #expect(alpha.files == ["references/forms.md", "scripts/run.sh"])
        #expect(skills[1].files.isEmpty)
    }

    @Test("What is not a skill's folder is passed over: files, links and hidden folders")
    func notFolders() async throws {
        try fixture.write("good/SKILL.md", SkillFixture.document("good"))
        try fixture.write("README.md", "Not a skill.")
        try fixture.write(".hidden/SKILL.md", SkillFixture.document("hidden"))
        try fixture.write("elsewhere/SKILL.md", SkillFixture.document("linked"), in: fixture.outside)
        try FileManager.default.createSymbolicLink(
            at: fixture.skills.appending(path: "linked"),
            withDestinationURL: fixture.outside.appending(path: "elsewhere")
        )
        #expect(await store.skills().map(\.name) == ["good"])
    }

    @Test("A folder that cannot be used is listed with the reason")
    func problems() async throws {
        try fixture.write("empty/notes.txt", "No SKILL.md here.")
        try fixture.write("binary/SKILL.md", Data([0xFF, 0xFE, 0x00, 0x80]))
        try fixture.write("plain/SKILL.md", "# Only Markdown")
        try fixture.write("renamed/SKILL.md", SkillFixture.document("original"))
        try fixture.write("Bad Name/SKILL.md", SkillFixture.document("bad-name"))
        try fixture.write("huge/SKILL.md", SkillFixture.document("huge", body: String(repeating: "x", count: 400)))
        try FileManager.default.createDirectory(
            at: fixture.skills.appending(path: "folder/SKILL.md"),
            withIntermediateDirectories: true
        )
        var limits = SkillLimits()
        limits.maxDocumentBytes = 300
        let small = SkillFolderStore(folder: fixture.skills, limits: limits)

        let problems = Dictionary(uniqueKeysWithValues: await small.skills().map { ($0.name, $0) })
        #expect(problems["empty"]?.problem == "This folder has no SKILL.md file.")
        #expect(problems["empty"]?.files == ["notes.txt"])
        #expect(problems["folder"]?.problem == "This folder has no SKILL.md file.")
        #expect(problems["binary"]?.problem == "SKILL.md could not be read as text.")
        #expect(problems["plain"]?.problem?.hasPrefix("SKILL.md must begin with a line of three hyphens") == true)
        #expect(problems["plain"]?.text == "# Only Markdown")
        #expect(
            problems["renamed"]?.problem
                == "SKILL.md names the skill \"original\", but its folder is \"renamed\". The two must be the same."
        )
        #expect(problems["Bad Name"]?.problem?.hasPrefix("SKILL.md names the skill \"bad-name\"") == true)
        #expect(problems["huge"]?.problem?.hasPrefix("SKILL.md is too large (") == true)
        #expect(problems.values.allSatisfy { !$0.isUsable && $0.description.isEmpty && $0.instructions.isEmpty })
    }

    @Test("A folder inside a skill that cannot be opened is listed as holding nothing")
    func unreadableSubfolder() async throws {
        try fixture.write("notes/SKILL.md", SkillFixture.document("notes"))
        try fixture.write("notes/open/a.md", "A")
        try fixture.write("notes/locked/b.md", "B")
        chmod(fixture.skills.appending(path: "notes/locked").path, 0o000)
        let entry = try #require(await store.skills().first)
        #expect(entry.isUsable)
        #expect(entry.files == ["open/a.md"])
    }

    @Test("A long list of files is cut")
    func listedFiles() async throws {
        try fixture.write("many/SKILL.md", SkillFixture.document("many"))
        for number in 1...5 { try fixture.write("many/f\(number).txt", "x") }
        var limits = SkillLimits()
        limits.maxListedFiles = 3
        let entry = try #require(await SkillFolderStore(folder: fixture.skills, limits: limits).skills().first)
        #expect(entry.files == ["f1.txt", "f2.txt", "f3.txt"])
    }

    // MARK: Saving

    @Test("Saving a new skill makes its folder and its file, and says so to whoever follows")
    func saveNew() async throws {
        var changes = store.changes().makeAsyncIterator()
        let text = SkillFixture.document("release-notes", "Writes the notes.")
        #expect(try await store.save(text, replacing: nil) == "release-notes")
        #expect(fixture.read("release-notes/SKILL.md") == text)
        #expect(await store.skills().map(\.name) == ["release-notes"])
        await changes.next()
    }

    @Test("A skill is never written over unseen")
    func saveGuards() async throws {
        let first = SkillFixture.document("notes", "The first.")
        let second = SkillFixture.document("notes", "The second.")
        try await store.save(first, replacing: nil)

        // New, under a name that is taken.
        #expect(await failure { try await store.save(second, replacing: nil) } == .nameTaken("notes"))
        // An edit made from a file that is no longer what is there.
        #expect(
            await failure { try await store.save(second, replacing: "something else") } == .changedMeanwhile("notes")
        )
        // An edit of a skill that has gone meanwhile.
        #expect(
            await failure { try await store.save(SkillFixture.document("gone"), replacing: "was here") }
                == .changedMeanwhile("gone")
        )
        #expect(fixture.read("notes/SKILL.md") == first)

        // From what is there, it is replaced.
        try await store.save(second, replacing: first)
        #expect(fixture.read("notes/SKILL.md") == second)
    }

    @Test("A folder with no SKILL.md yet is given its first one as an edit of an empty file")
    func saveIntoBareFolder() async throws {
        try fixture.write("bare/notes.txt", "kept")
        let text = SkillFixture.document("bare")
        #expect(await failure { try await store.save(text, replacing: nil) } == .nameTaken("bare"))
        try await store.save(text, replacing: "")
        #expect(fixture.read("bare/SKILL.md") == text)
        #expect(fixture.read("bare/notes.txt") == "kept")
    }

    @Test("Text that is not a skill is not saved, and the reason is the reader's")
    func saveInvalid() async {
        let error = await failure { try await store.save("# Not a skill", replacing: nil) }
        guard case .invalid(let reason) = error else {
            Issue.record("Expected the text to be refused, got \(String(describing: error))")
            return
        }
        #expect(reason.hasPrefix("SKILL.md must begin with a line of three hyphens"))
        #expect(!fixture.exists(""))
    }

    @Test("A skills folder that cannot be written says so")
    func saveFails() async throws {
        // A file where the skills folder should be.
        try Data().write(to: fixture.skills)
        let error = await failure { try await store.save(SkillFixture.document("notes"), replacing: nil) }
        #expect(error?.message.hasPrefix("The skill could not be written: ") == true)
    }

    // MARK: Adding a folder

    private func makeSource(_ name: String = "playwright-cli") throws -> URL {
        let source = fixture.outside.appending(path: "project/.claude/skills/\(name)", directoryHint: .isDirectory)
        try fixture.write("SKILL.md", SkillFixture.document(name, "Automates the browser."), in: source)
        try fixture.write("references/tracing.md", "Tracing", in: source)
        try fixture.write("references/deep/more.md", "More", in: source)
        try fixture.write(".DS_Store", "x", in: source)
        try FileManager.default.createSymbolicLink(
            at: source.appending(path: "secrets"),
            withDestinationURL: URL(filePath: "/etc/hosts")
        )
        return source
    }

    @Test("Inspecting a folder says what would be copied, and changes nothing")
    func inspect() async throws {
        let source = try makeSource()
        let found = try await store.inspect(source)
        #expect(found.name == "playwright-cli")
        #expect(found.text == SkillFixture.document("playwright-cli", "Automates the browser."))
        #expect(found.files == ["references/deep/more.md", "references/tracing.md"])
        #expect(found.totalBytes == found.text.utf8.count + "Tracing".utf8.count + "More".utf8.count)
        #expect(!fixture.exists(""))
    }

    @Test("What is not a skill's folder cannot be added")
    func inspectRefuses() async throws {
        try fixture.write("file.md", "A file", in: fixture.outside)
        try fixture.write("bare/readme.md", "No SKILL.md", in: fixture.outside)
        try fixture.write("broken/SKILL.md", "---\nname: broken\n---\n", in: fixture.outside)
        let outside = fixture.outside
        #expect(
            await failure { _ = try await store.inspect(outside.appending(path: "file.md")) }
                == .invalid("That is not a folder. A skill is a folder that holds a SKILL.md file.")
        )
        #expect(
            await failure { _ = try await store.inspect(outside.appending(path: "nothing")) }
                == .invalid("That is not a folder. A skill is a folder that holds a SKILL.md file.")
        )
        #expect(
            await failure { _ = try await store.inspect(outside.appending(path: "bare")) }
                == .invalid("This folder has no SKILL.md file.")
        )
        let broken = await failure { _ = try await store.inspect(outside.appending(path: "broken")) }
        #expect(broken?.message.hasPrefix("SKILL.md has no description.") == true)
    }

    @Test("A folder with too many files, or too large, is refused whole")
    func inspectLimits() async throws {
        let source = try makeSource()
        var fewFiles = SkillLimits()
        fewFiles.maxImportFiles = 1
        var fewBytes = SkillLimits()
        fewBytes.maxImportBytes = 20
        for limits in [fewFiles, fewBytes] {
            let small = SkillFolderStore(folder: fixture.skills, limits: limits)
            let error = await failure { _ = try await small.inspect(source) }
            #expect(error?.message.hasPrefix("The folder is too large to add as a skill: 3 files, ") == true)
            #expect(await failure { try await small.importSkill(from: source, replacing: nil) } == error)
        }
        #expect(!fixture.exists(""))
    }

    @Test("A folder is copied in under its skill's name: files and folders, and no links")
    func importing() async throws {
        let source = try makeSource()
        var changes = store.changes().makeAsyncIterator()
        #expect(try await store.importSkill(from: source, replacing: nil) == "playwright-cli")
        await changes.next()
        #expect(
            fixture.listing() == [
                "playwright-cli", "playwright-cli/SKILL.md", "playwright-cli/references",
                "playwright-cli/references/deep", "playwright-cli/references/deep/more.md",
                "playwright-cli/references/tracing.md",
            ]
        )
        #expect(fixture.read("playwright-cli/references/tracing.md") == "Tracing")
        let entry = try #require(await store.skills().first)
        #expect(entry.isUsable)
        #expect(entry.files == ["references/deep/more.md", "references/tracing.md"])
        // The folder it came from is as it was.
        #expect(fixture.exists("secrets", in: source))
    }

    @Test("Adding a folder replaces the skill of that name only when that is what was seen")
    func importGuards() async throws {
        let source = try makeSource()
        let old = SkillFixture.document("playwright-cli", "An older one.")
        try fixture.write("playwright-cli/SKILL.md", old)
        try fixture.write("playwright-cli/old-file.md", "Old")

        #expect(
            await failure { try await store.importSkill(from: source, replacing: nil) } == .nameTaken("playwright-cli")
        )
        #expect(
            await failure { try await store.importSkill(from: source, replacing: "not this") }
                == .changedMeanwhile("playwright-cli")
        )
        #expect(fixture.read("playwright-cli/old-file.md") == "Old")

        try await store.importSkill(from: source, replacing: old)
        // The whole folder is replaced: what the old skill had is gone.
        #expect(!fixture.exists("playwright-cli/old-file.md"))
        #expect(
            fixture.read("playwright-cli/SKILL.md") == SkillFixture.document("playwright-cli", "Automates the browser.")
        )
        // Nothing of the copy under way is left behind.
        #expect(fixture.listing().allSatisfy { !$0.hasPrefix(".") })
    }

    @Test("A copy that fails leaves nothing half made")
    func importFails() async throws {
        let source = try makeSource()
        try Data().write(to: fixture.skills)
        let error = await failure { try await store.importSkill(from: source, replacing: nil) }
        #expect(error?.message.hasPrefix("The skill could not be copied: ") == true)
    }

    // MARK: Finding skills inside a folder

    @Test("The skills an installer left in a project are found, hidden folders included, and nothing is followed out")
    func skillFoldersBelow() async throws {
        let project = fixture.outside.appending(path: "project", directoryHint: .isDirectory)
        try fixture.write(".agents/skills/web-design/SKILL.md", SkillFixture.document("web-design"), in: project)
        // A skill's own folder is not looked into.
        try fixture.write(
            ".agents/skills/web-design/examples/inner/SKILL.md",
            SkillFixture.document("inner"),
            in: project
        )
        try fixture.write(".claude/skills/copied/SKILL.md", SkillFixture.document("copied"), in: project)
        try fixture.write("skills/plain/SKILL.md", SkillFixture.document("plain"), in: project)
        try fixture.write("src/SKILL.md/readme.txt", "A folder with that name is no skill", in: project)
        try fixture.write("node_modules/pkg/skills/vendored/SKILL.md", SkillFixture.document("vendored"), in: project)
        try fixture.write(".git/hooks/odd/SKILL.md", SkillFixture.document("odd"), in: project)
        try fixture.write("away/SKILL.md", SkillFixture.document("away"), in: fixture.outside)
        try FileManager.default.createSymbolicLink(
            at: project.appending(path: ".claude/skills/web-design"),
            withDestinationURL: project.appending(path: ".agents/skills/web-design")
        )
        try FileManager.default.createSymbolicLink(
            at: project.appending(path: "linked"),
            withDestinationURL: fixture.outside.appending(path: "away")
        )
        try fixture.write("locked/hidden/SKILL.md", SkillFixture.document("hidden"), in: project)
        chmod(project.appending(path: "locked").path, 0o000)

        #expect(
            await store.skillFolders(below: project)
                == [".agents/skills/web-design", ".claude/skills/copied", "skills/plain"]
        )
        #expect(await store.skillFolders(below: fixture.outside.appending(path: "nothing")).isEmpty)
        // The folder itself is not among them: it is a skill, or it is not.
        #expect(await store.skillFolders(below: project.appending(path: "skills/plain")).isEmpty)
    }

    @Test("The search is bounded in depth and in how many it returns")
    func skillFoldersLimits() async throws {
        let project = fixture.outside.appending(path: "deep", directoryHint: .isDirectory)
        try fixture.write("a/SKILL.md", SkillFixture.document("a"), in: project)
        try fixture.write("b/SKILL.md", SkillFixture.document("b"), in: project)
        try fixture.write("x/y/c/SKILL.md", SkillFixture.document("c"), in: project)
        try fixture.write("x/y/z/d/SKILL.md", SkillFixture.document("d"), in: project)
        var limits = SkillLimits()
        limits.maxSearchDepth = 3
        #expect(
            await SkillFolderStore(folder: fixture.skills, limits: limits).skillFolders(below: project) == [
                "a", "b", "x/y/c",
            ]
        )
        limits.maxSearchDepth = 6
        limits.maxSearchResults = 2
        #expect(
            await SkillFolderStore(folder: fixture.skills, limits: limits).skillFolders(below: project) == ["a", "b"]
        )
        #expect(SkillLimits().maxSearchDepth == 6 && SkillLimits().maxSearchResults == 50)
    }

    // MARK: Removing

    @Test("Removing a skill removes its folder and everything in it")
    func remove() async throws {
        try fixture.write("notes/SKILL.md", SkillFixture.document("notes"))
        try fixture.write("notes/references/a.md", "A")
        try fixture.write("Not Valid/readme.md", "Listed as not valid, and removable")
        try fixture.write("other/SKILL.md", SkillFixture.document("other"))
        var changes = store.changes().makeAsyncIterator()

        try await store.remove("notes")
        await changes.next()
        try await store.remove("Not Valid")
        // One that is not there is no failure.
        try await store.remove("never-was")
        #expect(fixture.listing() == ["other", "other/SKILL.md"])

        // A link someone put in the skills folder is removed as a link: what it points at stays.
        try fixture.write("elsewhere/SKILL.md", SkillFixture.document("elsewhere"), in: fixture.outside)
        try FileManager.default.createSymbolicLink(
            at: fixture.skills.appending(path: "linked"),
            withDestinationURL: fixture.outside.appending(path: "elsewhere")
        )
        try await store.remove("linked")
        #expect(!fixture.exists("linked"))
        #expect(fixture.read("elsewhere/SKILL.md", in: fixture.outside) != nil)
    }

    @Test(
        "Only a folder of the skills folder can be removed",
        arguments: ["", ".", "..", ".hidden", "a/b", "../outside"]
    )
    func removeRefuses(name: String) async throws {
        try fixture.write("keep/SKILL.md", SkillFixture.document("keep"))
        try fixture.write("x.txt", "outside", in: fixture.outside)
        #expect(await failure { try await store.remove(name) } == .invalid("\"\(name)\" is not a skill's folder."))
        #expect(fixture.exists("keep/SKILL.md"))
        #expect(fixture.exists("x.txt", in: fixture.outside))
    }

    @Test("A folder that cannot be removed says so")
    func removeFails() async throws {
        try fixture.write("locked/SKILL.md", SkillFixture.document("locked"))
        chmod(fixture.skills.path, 0o500)
        defer { chmod(fixture.skills.path, 0o700) }
        let error = await failure { try await store.remove("locked") }
        #expect(error?.message.hasPrefix("The skill could not be removed: ") == true)
        #expect(await failure { try await store.removeAll() } == error)
    }

    @Test("Removing everything empties the skills folder and leaves the folder")
    func removeAll() async throws {
        try fixture.write("notes/SKILL.md", SkillFixture.document("notes"))
        try fixture.write("other/references/a.md", "A")
        try fixture.write(".adding-left-over/SKILL.md", "x")
        try fixture.write("stray.txt", "x")
        var changes = store.changes().makeAsyncIterator()
        try await store.removeAll()
        await changes.next()
        #expect(fixture.exists(""))
        #expect(fixture.listing().isEmpty)
        // With no folder at all there is nothing to remove.
        try await SkillFolderStore(folder: fixture.outside.appending(path: "none")).removeAll()
    }

    // MARK: Following, and "Delete everything"

    @Test("A change made outside is passed on, and whatever watches the folder is kept")
    func reload() async {
        final class Watcher: Sendable {}
        weak var kept: Watcher?
        do {
            let watcher = Watcher()
            kept = watcher
            await store.retain(watcher)
        }
        #expect(kept != nil)
        var changes = store.changes().makeAsyncIterator()
        await store.reload()
        await changes.next()
    }

    @Test("Delete everything removes the skills with the rest; the other two commands leave them")
    func deleteEverything() async throws {
        let disk = try await DiskDatabase()
        try await store.save(SkillFixture.document("notes"), replacing: nil)
        let eraser = AppDataEraser(database: disk.database.eraser, servers: InMemoryMCPServerStore(), skills: store)
        try await eraser.deleteAllChats()
        try await eraser.deleteAllAnalytics()
        #expect(await store.skills().map(\.name) == ["notes"])
        try await eraser.deleteEverything()
        #expect(await store.skills().isEmpty)
        #expect(fixture.listing().isEmpty)
        // An eraser that was given no skills deletes the rest as before.
        try await AppDataEraser(database: disk.database.eraser, servers: InMemoryMCPServerStore()).deleteEverything()
    }
}
