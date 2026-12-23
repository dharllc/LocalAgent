import CryptoKit
import Foundation

// What the file of MCP server definitions (`mcp.json`) holds, as storage reports it and the
// UI shows it. See docs/spec/mcp.md, "Storage".

/// A server's identifier, made from its name. The file of servers has no identifiers: a
/// server is the entry under its name, so the name is the identity, and everything that
/// refers to a server by identifier (a tool's saved permission, a chat's servers, a call in
/// a transcript) is given the same one every time the file is read.
///
/// Renaming a server therefore makes it another server.
public enum MCPServerIdentity {
    /// Hashed in front of every name. It must never change: every saved permission and
    /// every chat's saved servers depend on the identifiers it gives.
    static let namespace = "mcp-server:"

    /// The identifier of the server with this name.
    ///
    /// The SHA-256 hash of the UTF-8 bytes of ``namespace`` followed by the name in Unicode
    /// normalization form C; its first 16 bytes, with the version set to 8 (the four high
    /// bits of byte 6 become `1000`) and the variant to the standard one (the two high bits
    /// of byte 8 become `10`), which makes it a UUID of the kind RFC 9562 keeps for values
    /// an application derives itself.
    ///
    /// Letter case matters: "Notes" and "notes" are two servers. Unicode forms do not: a
    /// name written with a precomposed "é" and the same name written with "e" and a
    /// combining accent are one name, as they are when Swift compares the two strings.
    public static func id(forName name: String) -> UUID {
        let text = namespace + name.precomposedStringWithCanonicalMapping
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }
}

/// One entry of the servers file: a name, and either a server the app can start or the
/// reason it cannot.
public struct MCPServerEntry: Identifiable, Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        /// A local server, ready to be handed to the server manager.
        case usable(MCPServerConfiguration)
        /// A server of a kind the app does not start: one reached at a web address. It
        /// stays in the file and is never started.
        case notSupported(reason: String)
        /// Not written as a server is: no command, or a value of the wrong type. It stays
        /// in the file and does not affect the other entries.
        case invalid(reason: String)
    }

    /// Why an entry that is not a local program is not started
    /// (docs/decisions.md, 0009).
    public static let notSupportedReason =
        "LocalAgent starts servers as local programs and does not connect to web addresses."

    /// ``MCPServerIdentity/id(forName:)`` of the name.
    public let id: UUID
    /// The entry's key in the file, exactly as written.
    public let name: String
    public let status: Status

    /// A usable entry. The configuration's identifier is replaced by the one its name gives.
    public init(_ configuration: MCPServerConfiguration) {
        var configuration = configuration
        configuration.id = MCPServerIdentity.id(forName: configuration.name)
        id = configuration.id
        name = configuration.name
        status = .usable(configuration)
    }

    /// An entry for a server the app does not start.
    public init(name: String, notSupported reason: String = MCPServerEntry.notSupportedReason) {
        id = MCPServerIdentity.id(forName: name)
        self.name = name
        status = .notSupported(reason: reason)
    }

    /// An entry that is not written as a server is.
    public init(name: String, invalid reason: String) {
        id = MCPServerIdentity.id(forName: name)
        self.name = name
        status = .invalid(reason: reason)
    }

    /// The server, when the entry is usable.
    public var configuration: MCPServerConfiguration? {
        if case .usable(let configuration) = status { configuration } else { nil }
    }

    public var isUsable: Bool { configuration != nil }

    /// Why the entry is not usable, in the app's words. `nil` for a usable one.
    public var reason: String? {
        switch status {
        case .usable: nil
        case .notSupported(let reason), .invalid(let reason): reason
        }
    }
}

/// Why the servers file could not be read. While there is one, the servers known from the
/// last good read stay in effect and the app does not write the file.
public struct MCPServerFileProblem: Error, Hashable, Sendable {
    /// What is wrong, in the app's words. It quotes nothing from the file but a name that
    /// is written twice.
    public var message: String
    /// Where the text stops being JSON, counted from 1. `nil` when the problem is not at
    /// one place: a file that cannot be opened, or JSON of another shape.
    public var line: Int?
    public var column: Int?

    public init(message: String, line: Int? = nil, column: Int? = nil) {
        self.message = message
        self.line = line
        self.column = column
    }

    /// The message, with the place in front of it when there is one: "Line 4, column 12: …".
    public var description: String {
        guard let line, let column else { return message }
        return "Line \(line), column \(column): \(message)"
    }
}

/// The servers file as last read: its entries in the file's order, and what is wrong with
/// the file if it could not be read.
public struct MCPServerList: Hashable, Sendable {
    /// Every entry, usable or not, in the order of the file. With a ``problem``, these are
    /// the entries of the last good read.
    public var entries: [MCPServerEntry]
    public var problem: MCPServerFileProblem?

    public init(entries: [MCPServerEntry] = [], problem: MCPServerFileProblem? = nil) {
        self.entries = entries
        self.problem = problem
    }

    /// The servers the app can start, in the order of the file.
    public var servers: [MCPServerConfiguration] {
        entries.compactMap(\.configuration)
    }
}

extension MCPServerConfiguration {
    /// What is wrong with the configuration, in the app's words, or `nil` when it can be
    /// started as written. The same check is made on every way a server reaches the file:
    /// the form, a paste, and an edit made outside the app.
    ///
    /// - A name and a command are needed.
    /// - An environment variable's name is not empty and has no `=` in it, which is how the
    ///   system tells a name from its value.
    /// - Nothing may hold a null character: the system would cut the text short there.
    public var problem: String? {
        if name.allSatisfy(\.isWhitespace) { return "The server has no name." }
        if command.allSatisfy(\.isWhitespace) { return "The command is empty." }
        for variable in environment.keys.sorted() {
            if variable.isEmpty { return "An environment variable has no name." }
            if variable.contains("=") { return "The environment variable name \"\(variable)\" has \"=\" in it." }
        }
        let texts = [name, command] + arguments + Array(environment.keys) + Array(environment.values)
        if texts.contains(where: { $0.contains("\0") }) {
            return "A value has a null character in it, which a command cannot be given."
        }
        return nil
    }

    /// A fingerprint of what starts the server: its command, arguments and environment.
    /// Two configurations with the same fingerprint start the same process.
    ///
    /// The app keeps the fingerprint each server had when it was last read, to notice that
    /// an entry now starts another program: "always allow" given to one program's tools
    /// must not pass to another's. It is the SHA-256 hash, in hexadecimal, of the parts
    /// each followed by a zero byte, the variables in the order of their names. When a
    /// value is itself the separator "environment", the argument count distinguishes the
    /// two lists. This keeps existing fingerprints whose encoding was already unambiguous.
    public var launchFingerprint: String {
        var parts = ["command", command, "arguments"] + arguments + ["environment"]
        for (name, value) in environment.sorted(by: { $0.key < $1.key }) {
            parts.append(name)
            parts.append(value)
        }
        // A launchable value cannot contain the zero byte between fields, but can equal
        // the word between the argument list and the environment pairs.
        if arguments.contains("environment") || environment.keys.contains("environment")
            || environment.values.contains("environment")
        {
            parts[2] = "arguments[\(arguments.count)]"
        }
        var bytes: [UInt8] = []
        for part in parts {
            bytes.append(contentsOf: part.utf8)
            bytes.append(0)
        }
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }
}
