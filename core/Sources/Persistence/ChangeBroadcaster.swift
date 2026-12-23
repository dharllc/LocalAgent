import Foundation
import Synchronization

/// Fans a "this may have changed" signal out to any number of subscribers. The database
/// has one for each thing that is watched: the chat list, the stored metrics, the folder
/// permissions, the MCP servers, and their tools' permissions.
///
/// Each subscriber's stream buffers at most one pending signal, so a burst of writes
/// costs a slow subscriber one refresh, not one per write.
final class ChangeBroadcaster: Sendable {
    private let continuations = Mutex<[UUID: AsyncStream<Void>.Continuation]>([:])

    /// A new subscription. It ends when the consumer stops iterating or its task is
    /// cancelled, or when the broadcaster is released.
    func stream() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        continuations.withLock { $0[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.continuations.withLock { $0[id] = nil }
        }
        return stream
    }

    func notify() {
        for continuation in continuations.withLock({ Array($0.values) }) {
            continuation.yield()
        }
    }

    var subscriberCount: Int {
        continuations.withLock { $0.count }
    }

    deinit {
        for continuation in continuations.withLock({ Array($0.values) }) {
            continuation.finish()
        }
    }
}
