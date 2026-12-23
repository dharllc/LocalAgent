import AppKit
import Foundation
import Observation

/// The windows the Chromium renderer draws that are not a chat: Settings, Analytics and Tasks.
/// There is one of each, so their commands name the surface and never a chat window.
///
/// A surface is a window's view model with nothing drawn over it: `open` makes the model,
/// `snapshot` describes everything its window shows, one command stands for each control,
/// and `close` lets the model go.
@MainActor
final class ElectronSurfaces {
    typealias Emit = (String, [String: Any]) -> Void

    private let settings: ElectronSettings
    private let analytics: ElectronAnalytics
    private let tasks: ElectronTasks

    /// - Parameter openChat: Opens a saved chat in a window, or brings the window that
    ///   shows it forward: what clicking a run of a scheduled task does.
    init(session: AppSession, emit: @escaping Emit, openChat: @escaping @MainActor (UUID) -> Void) {
        settings = ElectronSettings(session: session, emit: emit)
        analytics = ElectronAnalytics(session: session, emit: emit)
        tasks = ElectronTasks(session: session, emit: emit, openChat: openChat)
    }

    static func handles(_ command: String) -> Bool {
        command.hasPrefix("settings.") || command.hasPrefix("analytics.") || command.hasPrefix("tasks.")
    }

    func handle(_ command: String, _ values: [String: Any]) async throws -> Any {
        // `<kind>.open` comes from the main process only (no renderer may send it), with
        // the window the surface is drawn in.
        let window = command.hasSuffix(".open") ? Self.window(values["viewHandle"]) : nil
        if let window {
            // As for a chat's window: AppKit keeps no state or picture of it, so nothing it
            // shows (an MCP server's environment while its sheet is open, say) is saved.
            window.isRestorable = false
            window.disableSnapshotRestoration()
        }
        let args = SurfaceArguments(values: values)
        if command.hasPrefix("settings.") {
            return try await settings.handle(command, args)
        }
        if command.hasPrefix("tasks.") { return try await tasks.handle(command, args) }
        return try await analytics.handle(command, args)
    }

    /// Electron documents the Darwin handle as an NSView*. Only the main process builds
    /// this address, from the BrowserWindow it has just made or shown.
    private static func window(_ value: Any?) -> NSWindow? {
        guard let hex = value as? String, let address = UInt(hex, radix: 16),
            let pointer = UnsafeRawPointer(bitPattern: address)
        else { return nil }
        return Unmanaged<NSView>.fromOpaque(pointer).takeUnretainedValue().window
    }
}

/// The snapshot of one surface, shared by every read between two changes.
///
/// A read subscribes to everything it looked at. The first change after it drops the
/// payload and tells the renderer once (`surfaceChanged`); nothing more is said until the
/// renderer has read again.
@MainActor
final class SurfaceSnapshots {
    private let surface: String
    private let emit: ElectronSurfaces.Emit
    private var cached: [String: Any]?
    /// Tells the subscription of the current payload from the ones before it.
    private var epoch = 0

    init(surface: String, emit: @escaping ElectronSurfaces.Emit) {
        self.surface = surface
        self.emit = emit
    }

    func read(_ make: () -> [String: Any]) -> [String: Any] {
        if let cached { return cached }
        let reading = epoch
        let snapshot = withObservationTracking(make) { [weak self] in
            // Called before the value changes. The notification follows the mutation, on
            // the same actor as the view models.
            Task { @MainActor in
                guard let self, self.epoch == reading else { return }
                self.changed()
            }
        }
        cached = snapshot
        return snapshot
    }

    /// Something the snapshot shows changed. Also called for what observation does not
    /// see: a panel of the bridge's own opening or closing.
    func changed() {
        guard cached != nil else { return }
        forget()
        emit("surfaceChanged", ["surface": surface])
    }

    /// The surface closed: its payload is dropped, and nobody is told.
    func forget() {
        cached = nil
        epoch += 1
    }
}

enum SurfaceError: Error {
    case closed, badArguments, unknownCommand
}

/// A command's arguments, as the main process sent them. Anything of the wrong type is
/// refused; an optional argument may be left out or be `null`.
struct SurfaceArguments {
    let values: [String: Any]

    private func present(_ key: String) -> Any? {
        guard let value = values[key], !(value is NSNull) else { return nil }
        return value
    }

    func string(_ key: String) throws -> String {
        guard let value = values[key] as? String else { throw SurfaceError.badArguments }
        return value
    }

    func optionalString(_ key: String) throws -> String? {
        guard let value = present(key) else { return nil }
        guard let text = value as? String else { throw SurfaceError.badArguments }
        return text
    }

    func bool(_ key: String) throws -> Bool {
        guard let value = values[key] as? Bool else { throw SurfaceError.badArguments }
        return value
    }

    func int(_ key: String) throws -> Int {
        guard let value = values[key] as? Int else { throw SurfaceError.badArguments }
        return value
    }

    func double(_ key: String) throws -> Double {
        guard let value = values[key] as? Double, value.isFinite else { throw SurfaceError.badArguments }
        return value
    }

    func uuid(_ key: String) throws -> UUID {
        guard let id = UUID(uuidString: try string(key)) else { throw SurfaceError.badArguments }
        return id
    }

    func optionalUUID(_ key: String) throws -> UUID? {
        guard let text = try optionalString(key) else { return nil }
        guard let id = UUID(uuidString: text) else { throw SurfaceError.badArguments }
        return id
    }

    /// An absolute path that only the main process supplies.
    func path(_ key: String) throws -> URL {
        let path = try string(key)
        guard path.hasPrefix("/") else { throw SurfaceError.badArguments }
        return URL(filePath: path)
    }
}

/// A number JSON can carry. Anything else is left out of the payload.
func surfaceNumber(_ value: Double?) -> Double? {
    guard let value, value.isFinite else { return nil }
    return value
}
