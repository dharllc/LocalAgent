import Foundation

/// Where the app looks for models by default. See docs/spec/models.md, "Where the app looks".
public enum ModelFolders {
    /// The default model folders: the Hugging Face cache.
    ///
    /// `HF_HUB_CACHE` if set, else `$HF_HOME/hub` if `HF_HOME` is set, else
    /// `~/.cache/huggingface/hub`. An empty value counts as unset. A leading `~` is expanded
    /// against `homeDirectory`. A value that is still not an absolute path is ignored: an app
    /// launched from Finder has no meaningful working directory to resolve it against.
    ///
    /// Pure when both arguments are passed: it reads nothing from the process or the disk.
    public static func defaults(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        if let cache = directory(environment["HF_HUB_CACHE"], homeDirectory: homeDirectory) {
            return [cache]
        }
        if let home = directory(environment["HF_HOME"], homeDirectory: homeDirectory) {
            return [normalized(home.appending(path: "hub"))]
        }
        return [normalized(homeDirectory.appending(path: ".cache/huggingface/hub"))]
    }

    /// The folders in a canonical form (absolute, standardized, directory URLs), in the order
    /// given, without repeats. Two spellings of one folder, including through a link, count
    /// as the same folder; the first spelling wins.
    public static func unique(_ folders: [URL]) -> [URL] {
        var seen = Set<String>()
        return folders.map(normalized).filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
    }

    static func normalized(_ folder: URL) -> URL {
        URL(fileURLWithPath: folder.path, isDirectory: true).standardizedFileURL
    }

    private static func directory(_ value: String?, homeDirectory: URL) -> URL? {
        guard var path = value, !path.isEmpty else { return nil }
        if path == "~" {
            path = homeDirectory.path
        } else if path.hasPrefix("~/") {
            path = homeDirectory.path + path.dropFirst(1)
        }
        guard path.hasPrefix("/") else { return nil }
        return normalized(URL(fileURLWithPath: path, isDirectory: true))
    }
}
