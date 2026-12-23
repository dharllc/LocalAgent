import Darwin
import Foundation

/// What `lstat` says of a path: what it is, which file it is, and how large and how recent.
/// A symbolic link is reported as a link, never as what it points to.
public struct FileStatus: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case file
        case folder
        case link
        case other
    }

    public var kind: Kind
    public var device: UInt64
    public var inode: UInt64
    public var size: Int64
    /// When the contents last changed, in nanoseconds since 1970.
    public var modified: Int64
    /// When the file was made. A screenshot's is the moment it was taken, and a rename or a
    /// move on one volume keeps it.
    public var created: Date

    public init(kind: Kind, device: UInt64, inode: UInt64, size: Int64, modified: Int64, created: Date) {
        self.kind = kind
        self.device = device
        self.inode = inode
        self.size = size
        self.modified = modified
        self.created = created
    }

    /// Which file this is, whatever it is called: the volume and the file's number on it. A
    /// rename, and a move within one volume, keep it.
    public var identity: String { "\(device):\(inode)" }
}

/// The file operations the organizer needs, each replaceable. The system's in the app and
/// the command-line tool. Tests run the real ones in a temporary folder and replace one at
/// a time to make a failure happen: a move across volumes, a folder that may not be read.
public struct FileSystem: Sendable {
    /// `nil` when there is nothing at the path, or it may not be looked at.
    public var status: @Sendable (_ path: String) -> FileStatus?
    /// The names in a folder, in no order.
    public var children: @Sendable (_ folder: String) throws -> [String]
    /// Whether macOS marked the file as a screen capture when it saved it.
    public var hasScreenCaptureMark: @Sendable (_ path: String) -> Bool
    /// The file's bytes: all of them when there are no more than `limit`, and otherwise
    /// `limit` and one more, which is enough to know the file is over it.
    public var read: @Sendable (_ path: String, _ limit: Int) throws -> Data
    /// Makes a folder and the folders above it. One that is there already is left alone.
    public var createFolder: @Sendable (_ path: String) throws -> Void
    /// Renames, and fails with `EEXIST` when something is at `to`: nothing is ever
    /// replaced. Fails with `EXDEV` when the two are on different volumes.
    public var renameExclusive: @Sendable (_ from: String, _ to: String) throws -> Void
    public var copy: @Sendable (_ from: String, _ to: String) throws -> Void
    public var remove: @Sendable (_ path: String) throws -> Void
    /// Whether two files hold the same bytes.
    public var sameContents: @Sendable (_ first: String, _ second: String) -> Bool
    /// Replaces a file with `data` in one step: a reader sees the old file or the new one.
    public var write: @Sendable (_ data: Data, _ path: String) throws -> Void

    public init(
        status: @escaping @Sendable (String) -> FileStatus?,
        children: @escaping @Sendable (String) throws -> [String],
        hasScreenCaptureMark: @escaping @Sendable (String) -> Bool,
        read: @escaping @Sendable (String, Int) throws -> Data,
        createFolder: @escaping @Sendable (String) throws -> Void,
        renameExclusive: @escaping @Sendable (String, String) throws -> Void,
        copy: @escaping @Sendable (String, String) throws -> Void,
        remove: @escaping @Sendable (String) throws -> Void,
        sameContents: @escaping @Sendable (String, String) -> Bool,
        write: @escaping @Sendable (Data, String) throws -> Void
    ) {
        self.status = status
        self.children = children
        self.hasScreenCaptureMark = hasScreenCaptureMark
        self.read = read
        self.createFolder = createFolder
        self.renameExclusive = renameExclusive
        self.copy = copy
        self.remove = remove
        self.sameContents = sameContents
        self.write = write
    }

    /// The extended attribute macOS puts on a screenshot it saves. It stays with the file
    /// when it is renamed, and says nothing in any language.
    public static let screenCaptureAttribute = "com.apple.metadata:kMDItemIsScreenCapture"

    public static let system = FileSystem(
        status: { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            let kind: FileStatus.Kind =
                switch info.st_mode & S_IFMT {
                case S_IFREG: .file
                case S_IFDIR: .folder
                case S_IFLNK: .link
                default: .other
                }
            let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            let created =
                Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1_000_000_000
            return FileStatus(
                kind: kind,
                device: UInt64(UInt32(bitPattern: info.st_dev)),
                inode: UInt64(info.st_ino),
                size: Int64(info.st_size),
                modified: modified,
                created: Date(timeIntervalSince1970: created)
            )
        },
        children: { try FileManager.default.contentsOfDirectory(atPath: $0) },
        hasScreenCaptureMark: { getxattr($0, screenCaptureAttribute, nil, 0, 0, XATTR_NOFOLLOW) >= 0 },
        read: { path, limit in
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            return try handle.read(upToCount: limit + 1) ?? Data()
        },
        createFolder: { try FileManager.default.createDirectory(atPath: $0, withIntermediateDirectories: true) },
        renameExclusive: { from, to in
            guard renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        },
        copy: { try FileManager.default.copyItem(atPath: $0, toPath: $1) },
        remove: { try FileManager.default.removeItem(atPath: $0) },
        sameContents: { FileManager.default.contentsEqual(atPath: $0, andPath: $1) },
        write: { data, path in try data.write(to: URL(fileURLWithPath: path), options: .atomic) }
    )

    /// Cleanup can be retried after a partial deletion. Only missing files count as gone.
    func removeIfPresent(_ path: String) throws(OrganizeFailure) {
        do {
            try remove(path)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            throw .removalFailed
        }
    }

    /// The system's error number behind an error, when it has one: the error's own when it
    /// is the system's (a `POSIXError` is), or the one Foundation wrapped.
    public static func code(of error: any Error) -> POSIXErrorCode? {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return POSIXErrorCode(rawValue: Int32(error.code)) }
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        guard let underlying, underlying.domain == NSPOSIXErrorDomain else { return nil }
        return POSIXErrorCode(rawValue: Int32(underlying.code))
    }

    /// Whether an error says the system did not allow it: the file's permissions, or
    /// macOS's privacy protection of a folder such as the Desktop.
    public static func isPermission(_ error: any Error) -> Bool {
        let code = code(of: error)
        return code == .EPERM || code == .EACCES
    }
}
