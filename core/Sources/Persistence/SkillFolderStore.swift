import AppCore
import Foundation

/// The skills, kept as a folder of folders beside the database:
///
/// ```
/// skills/
///   release-notes/
///     SKILL.md
///   playwright-cli/
///     SKILL.md
///     references/…
/// ```
///
/// A skill is its folder, and the folder's name is the skill's name. There is no index and
/// no database row: what is in the folder is what there is, so a skill can be added,
/// edited or removed by hand or by a coding agent, as well as in the app. See
/// docs/spec/skills.md, "Storage".
///
/// The store reads the folder each time it is asked. Changes are made one at a time (it is
/// an actor), each from start to finish.
public actor SkillFolderStore: SkillStore {
    public nonisolated let folder: URL
    private let limits: SkillLimits
    private let broadcaster = ChangeBroadcaster()
    /// Whatever watches the folder for changes made outside the app, kept alive with the store.
    private var watcher: (any Sendable)?

    /// - Parameter folder: The skills folder. It need not exist: it is made when the first
    ///   skill is saved.
    public init(folder: URL, limits: SkillLimits = SkillLimits()) {
        self.folder = folder.standardizedFileURL
        self.limits = limits
    }

    /// Keeps `watcher` alive for as long as the store is.
    public func retain(_ watcher: any Sendable) {
        self.watcher = watcher
    }

    /// Something in the folder changed outside the app. Whoever shows skills reads them again.
    public func reload() {
        broadcaster.notify()
    }

    public nonisolated func changes() -> AsyncStream<Void> {
        broadcaster.stream()
    }

    // MARK: Reading

    public func skills() -> [SkillEntry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        return names.sorted().compactMap { name in
            // Hidden folders are the store's own (a copy under way) or the system's.
            guard !name.hasPrefix("."), Self.kind(of: folder.appending(path: name)) == .directory else { return nil }
            return entry(named: name)
        }
    }

    private func entry(named name: String) -> SkillEntry {
        let location = folder.appending(path: name, directoryHint: .isDirectory)
        var entry = SkillEntry(name: name, folderPath: location.path(percentEncoded: false))
        entry.files = Self.files(below: location).prefix(limits.maxListedFiles).map(\.path)
        do throws(SkillStoreError) {
            entry.text = try document(in: location)
            let document = try Self.parse(entry.text)
            guard document.name == name else {
                throw .invalid(
                    "SKILL.md names the skill \"\(document.name)\", but its folder is \"\(name)\". The two must be"
                        + " the same."
                )
            }
            entry.description = document.description
            entry.instructions = document.instructions
        } catch {
            entry.problem = error.message
        }
        return entry
    }

    /// The text of the `SKILL.md` in a folder.
    private func document(in location: URL) throws(SkillStoreError) -> String {
        let file = location.appending(path: SkillDocument.fileName, directoryHint: .notDirectory)
        guard case .file(let size) = Self.kind(of: file) else {
            throw .invalid("This folder has no SKILL.md file.")
        }
        guard size <= limits.maxDocumentBytes else {
            throw .invalid("SKILL.md is too large (\(size) bytes; the limit is \(limits.maxDocumentBytes)).")
        }
        guard let data = FileManager.default.contents(atPath: file.path(percentEncoded: false)),
            let text = String(data: data, encoding: .utf8)
        else {
            throw .invalid("SKILL.md could not be read as text.")
        }
        return text
    }

    private static func parse(_ text: String) throws(SkillStoreError) -> SkillDocument {
        do throws(SkillProblem) {
            return try SkillDocument(parsing: text)
        } catch {
            throw .invalid(error.message)
        }
    }

    /// The `SKILL.md` of the skill of this name as it is now, or `nil` when there is no
    /// such folder. A folder without a readable `SKILL.md` counts as an empty one.
    private func currentText(of name: String) -> String? {
        let location = folder.appending(path: name, directoryHint: .isDirectory)
        guard Self.kind(of: location) != .nothing else { return nil }
        return (try? document(in: location)) ?? ""
    }

    /// Refuses a change when what is there is not what the caller saw.
    private func expect(_ expected: String?, of name: String) throws(SkillStoreError) {
        let current = currentText(of: name)
        guard current != expected else { return }
        throw expected == nil ? .nameTaken(name) : .changedMeanwhile(name)
    }

    public func inspect(_ source: URL) throws(SkillStoreError) -> SkillSource {
        let source = source.standardizedFileURL
        guard Self.kind(of: source) == .directory else {
            throw .invalid("That is not a folder. A skill is a folder that holds a SKILL.md file.")
        }
        let text = try document(in: source)
        let document = try Self.parse(text)
        let files = Self.files(below: source)
        let totalBytes = files.reduce(text.utf8.count) { $0 + $1.size }
        guard files.count <= limits.maxImportFiles, totalBytes <= limits.maxImportBytes else {
            throw .invalid(
                "The folder is too large to add as a skill: \(files.count + 1) files, \(totalBytes) bytes. The"
                    + " limits are \(limits.maxImportFiles) files and \(limits.maxImportBytes) bytes."
            )
        }
        return SkillSource(name: document.name, text: text, files: files.map(\.path), totalBytes: totalBytes)
    }

    public func skillFolders(below folder: URL) -> [String] {
        // Where an installer's own copies, a package manager's or a build's would be found
        // a second time, or by the thousand.
        let skipped: Set<String> = [
            ".git", ".hg", ".svn", "node_modules", ".build", "DerivedData", "__pycache__", ".venv", "Pods",
        ]
        let root = folder.standardizedFileURL
        var found: [String] = []
        var level = [""]
        for _ in 0..<limits.maxSearchDepth {
            var next: [String] = []
            for directory in level {
                let here = directory.isEmpty ? root : root.appending(path: directory, directoryHint: .isDirectory)
                let names =
                    (try? FileManager.default.contentsOfDirectory(atPath: here.path(percentEncoded: false))) ?? []
                for name in names.sorted() where !skipped.contains(name) {
                    let path = directory.isEmpty ? name : directory + "/" + name
                    let location = root.appending(path: path, directoryHint: .isDirectory)
                    guard Self.kind(of: location) == .directory else { continue }
                    let document = location.appending(path: SkillDocument.fileName, directoryHint: .notDirectory)
                    if case .file = Self.kind(of: document) {
                        found.append(path)
                    } else {
                        next.append(path)
                    }
                }
            }
            level = next
        }
        return Array(found.sorted().prefix(limits.maxSearchResults))
    }

    // MARK: Changing

    @discardableResult
    public func save(_ text: String, replacing expected: String?) throws(SkillStoreError) -> String {
        let name = try Self.parse(text).name
        try expect(expected, of: name)
        let location = folder.appending(path: name, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true)
            try Data(text.utf8).write(
                to: location.appending(path: SkillDocument.fileName, directoryHint: .notDirectory),
                options: .atomic
            )
        } catch {
            throw .failed("The skill could not be written: \(error.localizedDescription)")
        }
        broadcaster.notify()
        return name
    }

    @discardableResult
    public func importSkill(from source: URL, replacing expected: String?) throws(SkillStoreError) -> String {
        let source = source.standardizedFileURL
        let found = try inspect(source)
        try expect(expected, of: found.name)
        let location = folder.appending(path: found.name, directoryHint: .isDirectory)
        // Copied whole beside its place, then moved there, so that a copy that fails half
        // way leaves the skill that was there as it was.
        let staging = folder.appending(path: ".adding-\(UUID().uuidString)", directoryHint: .isDirectory)
        let manager = FileManager.default
        do {
            for path in [SkillDocument.fileName] + found.files {
                let target = staging.appending(path: path, directoryHint: .notDirectory)
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: source.appending(path: path, directoryHint: .notDirectory), to: target)
            }
            if Self.kind(of: location) != .nothing { try manager.removeItem(at: location) }
            try manager.moveItem(at: staging, to: location)
        } catch {
            try? manager.removeItem(at: staging)
            throw .failed("The skill could not be copied: \(error.localizedDescription)")
        }
        broadcaster.notify()
        return found.name
    }

    public func remove(_ name: String) throws(SkillStoreError) {
        // One folder of the skills folder, and nothing a name could be made to mean besides.
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else {
            throw .invalid("\"\(name)\" is not a skill's folder.")
        }
        // Named without a closing slash, so that a link put there is removed as a link.
        try delete(folder.appending(path: name, directoryHint: .notDirectory))
        broadcaster.notify()
    }

    /// Removes what is in the skills folder and leaves the folder, which is being watched.
    public func removeAll() throws(SkillStoreError) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []
        for name in names {
            try delete(folder.appending(path: name))
        }
        broadcaster.notify()
    }

    private func delete(_ location: URL) throws(SkillStoreError) {
        guard Self.kind(of: location) != .nothing else { return }
        do {
            try FileManager.default.removeItem(at: location)
        } catch {
            throw .failed("The skill could not be removed: \(error.localizedDescription)")
        }
    }

    // MARK: Files

    private enum Kind: Hashable {
        case nothing
        case directory
        case file(size: Int)
        /// A symbolic link, or anything else that is neither a file nor a folder.
        case other
    }

    /// What is at a place, without following a symbolic link there. A path that ends in a
    /// slash would be followed through a link, so the slash is taken off first.
    private static func kind(of url: URL) -> Kind {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        var info = stat()
        guard lstat(path, &info) == 0 else { return .nothing }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file(size: Int(info.st_size))
        default: return .other
        }
    }

    /// The regular files below a skill's folder other than its `SKILL.md`, sorted by path.
    /// Symbolic links are neither listed nor followed, and what a version-control system
    /// or the Finder keeps there is left out.
    private static func files(below location: URL) -> [(path: String, size: Int)] {
        let skipped: Set<String> = [".git", ".hg", ".svn", ".DS_Store"]
        var found: [(path: String, size: Int)] = []
        var pending = [""]
        while let directory = pending.popLast() {
            let here = directory.isEmpty ? location : location.appending(path: directory, directoryHint: .isDirectory)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: here.path(percentEncoded: false))) ?? []
            for name in names where !skipped.contains(name) {
                let path = directory.isEmpty ? name : directory + "/" + name
                switch kind(of: location.appending(path: path)) {
                case .directory: pending.append(path)
                case .file(let size) where path != SkillDocument.fileName: found.append((path, size))
                default: break
                }
            }
        }
        return found.sorted { $0.path < $1.path }
    }
}
