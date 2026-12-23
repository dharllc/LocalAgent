import AppCore
import Foundation
import Synchronization

/// What arrives from a server.
public enum MCPTransportEvent: Hashable, Sendable {
    /// One line of the server's output, without its line ending.
    case line(String)
    /// A line longer than the limit. It was dropped, whatever it was.
    case oversizedLine
}

/// A channel to one server: lines out, lines in.
///
/// The client's protocol logic knows only this, so every test of it runs against a
/// scripted transport in memory. The app's transport is ``ProcessTransport``.
public protocol MCPTransport: Sendable {
    /// What the server sends, in order. The stream ends when the server closes its
    /// output or its process ends. It is read by one consumer.
    var events: AsyncStream<MCPTransportEvent> { get }

    /// Queues one message for the server. `line` holds no line break; the transport adds
    /// the line ending. It does not wait for the server to read it, and it does not fail:
    /// a line for a server that has gone is dropped, and the end of ``events`` is what
    /// says the server has gone.
    func send(_ line: String)

    /// Sends a request whose caller may stop it before the first byte leaves the app.
    /// A transport that queues writes must override this and make its first nonblocking
    /// write through `delivery`. The default is for transports that deliver synchronously.
    func send(_ line: String, tracking delivery: MCPRequestDelivery)

    /// Shuts the server down and returns when it has gone. Safe to call more than once,
    /// and after the server ended by itself.
    func close() async

    /// The end of what the server wrote to its error stream, for showing why a server
    /// failed. Held in memory only.
    var errorOutput: String { get }
}

public extension MCPTransport {
    func send(_ line: String, tracking delivery: MCPRequestDelivery) {
        delivery.write {
            send(line)
            return line.utf8.count + 1
        }
    }
}

/// Arbitrates the first byte of a request against withdrawal by Stop or a timeout.
/// Once a byte is in the pipe, the writer finishes the line to preserve message framing.
public final class MCPRequestDelivery: Sendable {
    private enum State { case pending, started, withdrawn }
    private let state = Mutex(State.pending)

    /// Performs a nonblocking write. A positive byte count commits the request. A
    /// withdrawn request returns zero without performing the write.
    @discardableResult
    public func write(_ body: () -> Int) -> Int {
        state.withLock { state in
            guard state != .withdrawn else { return 0 }
            let count = body()
            if count > 0 { state = .started }
            return count
        }
    }

    /// True if no byte reached the server and the writer can no longer send any.
    @discardableResult
    func withdraw() -> Bool {
        state.withLock { state in
            guard state != .started else { return false }
            state = .withdrawn
            return true
        }
    }
}

/// Makes a transport to the server a configuration describes, starting it.
public protocol MCPServerLaunching: Sendable {
    func launch(_ configuration: MCPServerConfiguration) throws(MCPError) -> any MCPTransport
}

/// Splits a stream of bytes into lines, refusing to hold a line longer than a limit.
struct LineBuffer {
    private let limit: Int
    private var pending: [UInt8] = []
    /// Inside a line that was already found too long: its bytes are dropped until it ends.
    private var isDiscarding = false

    init(limit: Int) {
        self.limit = limit
    }

    /// Takes more bytes and returns what they complete: lines, and one notice for each
    /// line that was too long. Empty lines are skipped. A line may end in `\n` or `\r\n`.
    mutating func append(_ bytes: some Sequence<UInt8>) -> [MCPTransportEvent] {
        var events: [MCPTransportEvent] = []
        for byte in bytes {
            if byte == UInt8(ascii: "\n") {
                if !isDiscarding, let line = takeLine() { events.append(.line(line)) }
                isDiscarding = false
                pending.removeAll(keepingCapacity: true)
            } else if !isDiscarding {
                pending.append(byte)
                if pending.count > limit {
                    isDiscarding = true
                    pending = []
                    events.append(.oversizedLine)
                }
            }
        }
        return events
    }

    /// The line collected so far, or `nil` when it is empty. Bytes that are not UTF-8
    /// become replacement characters.
    private func takeLine() -> String? {
        var line = ArraySlice(pending)
        if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
        return line.isEmpty ? nil : String(decoding: line, as: UTF8.self)
    }
}

/// The end of a stream of bytes: the last `limit` of them.
struct TailBuffer {
    private let limit: Int
    private var bytes: [UInt8] = []

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ more: some Sequence<UInt8>) {
        bytes.append(contentsOf: more)
        if bytes.count > limit { bytes.removeFirst(bytes.count - limit) }
    }

    /// Bytes that are not UTF-8, such as a character cut in half at the start, become
    /// replacement characters.
    var text: String { String(decoding: bytes, as: UTF8.self) }
}
