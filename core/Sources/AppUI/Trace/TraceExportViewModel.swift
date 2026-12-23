import AppCore
import AppKit
import Foundation
import Observation
import Persistence

/// Has no saved chat: where an environment reads traces from until it is given the
/// database, as the app's is (`AppEnvironment.live`).
public struct NoSavedTraces: ChatTraceReading {
    public init() {}

    public func traceSource(forChatID id: UUID) async throws -> ChatTraceSource? { nil }
}

/// Copy Trace in one window: the item of the sidebar's rows and of the Chat menu, and the
/// line that says how it went. See docs/spec/trace-export.md.
///
/// One click copies: there is no question first. Every request names its chat by id, as it
/// was when the user chose the item, and the trace is read from the database by that id
/// alone. Switching the window to another chat while a trace is made changes nothing about
/// which chat is copied, or which chat the line names.
@MainActor
@Observable
final class TraceExportViewModel {
    /// The line across the conversation that says how the last copy went.
    struct Notice: Equatable {
        enum Tone: String {
            case info, warning, error
        }

        var tone: Tone
        var text: String
    }

    /// A trace that was made, with the chat's title as it was read, for the line.
    private struct Made {
        let title: String
        let trace: ChatTrace
    }

    private(set) var notice: Notice?
    /// A trace is being made. The window's trace items are off meanwhile: one at a time.
    private(set) var isBusy = false

    @ObservationIgnored private let traces: any ChatTraceReading
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let isWorking: @MainActor (UUID) -> Bool
    @ObservationIgnored private let formatter = StatsFormatter(locale: .autoupdatingCurrent)

    /// - Parameters:
    ///   - pasteboard: Where Copy Trace puts the trace. The app passes the general pasteboard.
    ///   - isWorking: Whether a chat is answering, or waiting for permission, at the moment.
    init(
        traces: any ChatTraceReading,
        pasteboard: NSPasteboard,
        appVersion: String,
        now: @escaping @Sendable () -> Date,
        isWorking: @escaping @MainActor (UUID) -> Bool
    ) {
        self.traces = traces
        self.pasteboard = pasteboard
        self.appVersion = appVersion
        self.now = now
        self.isWorking = isWorking
    }

    // MARK: Intents

    /// Copy Trace: puts the chat's whole trace on the pasteboard as plain text, whatever its
    /// size.
    func copy(chatID: UUID) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        notice = Notice(tone: .info, text: "Preparing the trace…")
        guard let made = await make(chatID) else { return }
        pasteboard.clearContents()
        pasteboard.setString(String(decoding: made.trace.data, as: UTF8.self), forType: .string)
        let count = made.trace.messageCount
        let messages = count == 1 ? "1 message" : "\(count) messages"
        let size = formatter.fileSize(Int64(made.trace.data.count))
        notice = Notice(tone: .info, text: "Copied the trace of “\(made.title)”: \(messages), \(size).")
    }

    func dismissNotice() {
        notice = nil
    }

    // MARK: Private

    /// Reads the chat and makes its trace. `nil` when there is none to make, with the line
    /// saying why, or when the read was cancelled.
    private func make(_ chatID: UUID) async -> Made? {
        let context = TraceContext(exportedAt: now(), appVersion: appVersion, isWorking: isWorking(chatID))
        let source: ChatTraceSource?
        do {
            source = try await traces.traceSource(forChatID: chatID)
        } catch is CancellationError {
            notice = nil
            return nil
        } catch {
            notice = Notice(tone: .error, text: "The chat could not be read, so its trace was not made.")
            return nil
        }
        guard let source else {
            notice = Notice(
                tone: .warning,
                text:
                    "There is no saved conversation to make a trace of: the chat has no messages yet, or it was deleted."
            )
            return nil
        }
        let trace = await Self.build(source, context)
        let title = source.chat.title.isEmpty ? ChatViewModel.untitled : source.chat.title
        return Made(title: title, trace: trace)
    }

    /// Making the trace is off the main actor: a long run's can be tens of megabytes.
    @concurrent
    private nonisolated static func build(_ source: ChatTraceSource, _ context: TraceContext) async -> ChatTrace {
        ChatTrace(source: source, context: context)
    }
}
