import Darwin
import Foundation
import Synchronization

// The no-network check (AGENTS.md, hard rule 1; docs/spec/privacy-and-storage.md, "Tests
// that must exist"). This file is duplicated, unchanged, in Tests/InferenceTests/MLX/:
// two test targets need it and a shared target is not worth one small file. Keep the two
// copies identical.

/// An open file descriptor of this process that shows networking was set up or used.
struct NetworkDescriptor: Hashable, Sendable, CustomStringConvertible {
    enum Kind: String, Hashable, Sendable {
        /// A socket in an internet address family (`AF_INET` or `AF_INET6`), whether or not
        /// it is connected yet.
        case internetSocket
        /// One of Network.framework's own descriptors: its policy session, or a user-space
        /// networking channel. `URLSession` and `NWConnection` are built on that framework.
        /// The policy session is opened on first use and kept for the life of the process,
        /// so it is still there after the connection that caused it has closed.
        case networkFramework
        /// A connection to the system's resolver: a host name is being, or was, looked up.
        case resolver
    }

    var kind: Kind
    var descriptor: Int32
    /// Address family, socket type and endpoints. Part of the value so that a descriptor
    /// number that was closed and reused does not pass for the socket that had it before.
    var detail: String

    var description: String { "\(kind.rawValue) (fd \(descriptor)) \(detail)" }
}

/// Lists the network descriptors this process has open, by asking the kernel for the
/// process's descriptor table (`proc_pidinfo`) and for each socket's details
/// (`proc_pidfdinfo`).
///
/// A test takes a snapshot before the work under test and more during and after it, and
/// fails on any descriptor that was not in the first. Comparing, instead of requiring an
/// empty table, keeps descriptors the test runner already had from failing the test.
///
/// What this can and cannot see is spelled out in docs/spec/privacy-and-storage.md.
enum NetworkProbe {
    /// Where the system resolver listens. `getaddrinfo` connects here.
    static let resolverPath = "/var/run/mDNSResponder"

    /// Every network descriptor open in this process right now.
    static func snapshot() -> Set<NetworkDescriptor> {
        var found = Set<NetworkDescriptor>()
        for entry in openDescriptors() {
            switch Int32(entry.proc_fdtype) {
            case PROX_FDTYPE_SOCKET:
                if let socket = socketDescriptor(entry.proc_fd) { found.insert(socket) }
            case PROX_FDTYPE_NETPOLICY:
                found.insert(NetworkDescriptor(kind: .networkFramework, descriptor: entry.proc_fd, detail: "policy"))
            case PROX_FDTYPE_CHANNEL, PROX_FDTYPE_NEXUS:
                found.insert(NetworkDescriptor(kind: .networkFramework, descriptor: entry.proc_fd, detail: "channel"))
            default:
                continue
            }
        }
        return found
    }

    /// The descriptors in `now` that were not in `baseline`, in a stable order.
    static func opened(in now: Set<NetworkDescriptor>, since baseline: Set<NetworkDescriptor>) -> [String] {
        now.subtracting(baseline).map(\.description).sorted()
    }

    // MARK: - The kernel's view

    private static func openDescriptors() -> [proc_fdinfo] {
        let pid = getpid()
        let stride = MemoryLayout<proc_fdinfo>.stride
        var capacity = 256
        while true {
            var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let used = buffer.withUnsafeMutableBytes { bytes in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, bytes.baseAddress, Int32(bytes.count))
            }
            let count = max(Int(used), 0) / stride
            // A full buffer may have been cut short: ask again with more room.
            if count < capacity { return Array(buffer.prefix(count)) }
            capacity *= 2
        }
    }

    private static func socketDescriptor(_ descriptor: Int32) -> NetworkDescriptor? {
        var info = socket_fdinfo()
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        // Fails when the descriptor was closed since the table was read: nothing to report.
        guard proc_pidfdinfo(getpid(), descriptor, PROC_PIDFDSOCKETINFO, &info, size) == size else { return nil }
        let socket = info.psi

        switch socket.soi_family {
        case AF_INET, AF_INET6:
            let family = socket.soi_family == AF_INET ? "AF_INET" : "AF_INET6"
            var detail = "\(family) \(typeName(socket.soi_type))"
            switch Int(socket.soi_kind) {
            case SOCKINFO_TCP: detail += " " + endpoints(socket.soi_proto.pri_tcp.tcpsi_ini)
            case SOCKINFO_IN: detail += " " + endpoints(socket.soi_proto.pri_in)
            default: break
            }
            return NetworkDescriptor(kind: .internetSocket, descriptor: descriptor, detail: detail)
        case AF_UNIX where Int(socket.soi_kind) == SOCKINFO_UN:
            let peer = withUnsafeBytes(of: socket.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path) { bytes in
                String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard peer == resolverPath else { return nil }
            return NetworkDescriptor(kind: .resolver, descriptor: descriptor, detail: peer)
        default:
            return nil
        }
    }

    private static func typeName(_ type: Int32) -> String {
        switch type {
        case SOCK_STREAM: "stream"
        case SOCK_DGRAM: "datagram"
        default: "type \(type)"
        }
    }

    /// `local -> remote`, numerically. An unconnected socket shows zeros.
    private static func endpoints(_ socket: in_sockinfo) -> String {
        let isIPv4 = Int32(socket.insi_vflag) & INI_IPV4 != 0
        let local = address(socket.insi_laddr, isIPv4: isIPv4) + ":\(port(socket.insi_lport))"
        let remote = address(socket.insi_faddr, isIPv4: isIPv4) + ":\(port(socket.insi_fport))"
        return "\(local) -> \(remote)"
    }

    /// The kernel reports ports in network byte order, in an `int`.
    private static func port(_ value: Int32) -> UInt16 {
        UInt16(bigEndian: UInt16(truncatingIfNeeded: value))
    }

    /// Formats one of `in_sockinfo`'s address unions: 16 bytes holding an IPv6 address, or
    /// an IPv4 address in the last four.
    private static func address<Address>(_ address: Address, isIPv4: Bool) -> String {
        withUnsafeBytes(of: address) { bytes in
            guard bytes.count == 16, let base = bytes.baseAddress else { return "?" }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let start = isIPv4 ? base + 12 : base
            guard inet_ntop(isIPv4 ? AF_INET : AF_INET6, start, &text, socklen_t(text.count)) != nil else { return "?" }
            return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
    }
}

/// Collects what the probe sees over a stretch of work. A socket only shows while it is
/// open, so the work under test is looked at as often as it allows: at every stage, and
/// for a streamed response at every chunk.
final class NetworkWatch: Sendable {
    /// What was open before the work began.
    let baseline: Set<NetworkDescriptor>
    private let seen: Mutex<Set<NetworkDescriptor>>

    init() {
        baseline = NetworkProbe.snapshot()
        seen = Mutex(baseline)
    }

    /// Records the network descriptors open right now.
    func look() {
        let now = NetworkProbe.snapshot()
        seen.withLock { $0.formUnion(now) }
    }

    /// Every network descriptor seen at any look that was not open at the start.
    var opened: [String] {
        NetworkProbe.opened(in: seen.withLock { $0 }, since: baseline)
    }
}

/// A TCP listener on 127.0.0.1, for showing that the probe sees a real connection.
/// Loopback only: nothing here leaves the machine or names another host.
struct LoopbackListener {
    struct Failure: Error {
        var call: String
        var code: Int32
    }

    let descriptor: Int32
    let port: UInt16

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure(call: "socket", code: errno) }
        var address = Self.loopback(port: 0)
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, size) }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw Failure(call: "bind/listen", code: code)
        }
        var chosen = sockaddr_in()
        var chosenSize = size
        _ = withUnsafeMutablePointer(to: &chosen) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &chosenSize) }
        }
        self.descriptor = descriptor
        port = UInt16(bigEndian: chosen.sin_port)
    }

    /// Opens a client socket and connects it to the listener. The caller closes it.
    func connectClient() throws -> Int32 {
        let client = socket(AF_INET, SOCK_STREAM, 0)
        guard client >= 0 else { throw Failure(call: "socket", code: errno) }
        var address = Self.loopback(port: port)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(client, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(client)
            throw Failure(call: "connect", code: code)
        }
        return client
    }

    /// Waits for the next incoming connection and returns its descriptor. Blocks a thread
    /// of its own, not the caller's.
    func accept() async throws -> Int32 {
        let descriptor = descriptor
        let accepted = await withCheckedContinuation { (continuation: CheckedContinuation<(Int32, Int32), Never>) in
            Thread.detachNewThread {
                let connection = Darwin.accept(descriptor, nil, nil)
                continuation.resume(returning: (connection, errno))
            }
        }
        guard accepted.0 >= 0 else { throw Failure(call: "accept", code: accepted.1) }
        return accepted.0
    }

    func close() {
        Darwin.close(descriptor)
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        address.sin_port = port.bigEndian
        return address
    }
}
