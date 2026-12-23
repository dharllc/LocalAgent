import Foundation

/// Decides which files in a watched folder are screenshots to organize.
///
/// A file is one when all of these hold:
///
/// 1. its name does not begin with a dot (a hidden file, which is also what macOS calls a
///    screenshot while it is still writing it),
/// 2. it is not a temporary file,
/// 3. its extension is one of a raster image format the app can show a model,
/// 4. it is a regular file: not a folder, a link or anything else,
/// 5. and it is likely a macOS screenshot: macOS marked it as a screen capture, or it is
///    named the way macOS names one. With `acceptsAnyName` every image passes.
///
/// The rules are tried in that order and the first that fails is the reason given, so a
/// hidden file is never opened to look for a mark.
public struct ScreenshotFilter: Hashable, Sendable {
    public var acceptsAnyName: Bool

    public init(acceptsAnyName: Bool = false) {
        self.acceptsAnyName = acceptsAnyName
    }

    public enum Verdict: Hashable, Sendable {
        case candidate
        case ignored(Reason)
    }

    public enum Reason: Hashable, Sendable {
        case hidden
        case temporary
        case notAnImage
        case notAFile
        case notAScreenshot
    }

    /// The extensions of the raster formats the app decodes for a model
    /// (`ImageNormalizer.acceptedTypes`), in small letters. A PDF, which the screenshot
    /// tool can also save, is not a raster image and is left alone.
    public static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "gif", "webp", "avif", "bmp",
    ]

    /// Endings of files that are still being made: a download in progress, an editor's
    /// swap file, a file being saved safely.
    static let temporaryExtensions: Set<String> = [
        "tmp", "temp", "part", "partial", "download", "crdownload", "swp",
    ]

    /// How macOS begins a screenshot's name: "Screenshot 2026-12-19 at 10.15.30.png", and
    /// "Screen Shot …" before macOS 11.
    static let namePrefixes = ["screenshot", "screen shot"]

    public func verdict(name: String, status: FileStatus?, hasScreenCaptureMark: () -> Bool) -> Verdict {
        if name.hasPrefix(".") { return .ignored(.hidden) }
        if Self.isTemporary(name) { return .ignored(.temporary) }
        guard Self.imageExtensions.contains(Self.fileExtension(of: name)) else { return .ignored(.notAnImage) }
        guard status?.kind == .file else { return .ignored(.notAFile) }
        let isScreenshot = acceptsAnyName || Self.isScreenshotName(name) || hasScreenCaptureMark()
        return isScreenshot ? .candidate : .ignored(.notAScreenshot)
    }

    static func isScreenshotName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return namePrefixes.contains { lowered.hasPrefix($0) }
    }

    static func isTemporary(_ name: String) -> Bool {
        name.hasSuffix("~") || temporaryExtensions.contains(fileExtension(of: name))
    }

    /// The extension in small letters, or an empty string.
    static func fileExtension(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }
}
