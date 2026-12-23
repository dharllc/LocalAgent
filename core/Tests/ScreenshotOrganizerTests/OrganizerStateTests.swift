import Darwin
import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("What the organizer remembers")
struct OrganizerStateTests {
    let scratch = Scratch()

    private var store: StateStore { StateStore(file: scratch.path + "/data/state.json") }

    private func record(_ status: OrganizerState.FileRecord.Status = .organized, at seconds: TimeInterval = 0)
        -> OrganizerState.FileRecord
    {
        OrganizerState.FileRecord(size: 10, modified: 20, status: status, at: Date(timeIntervalSince1970: seconds))
    }

    @Test("Nothing is remembered before anything is written")
    func empty() {
        let state = store.read()
        #expect(state == OrganizerState())
        #expect(state.version == 1)
        #expect(state.since.isEmpty && state.files.isEmpty && state.pending.isEmpty)
        #expect(!scratch.exists("data"))
    }

    @Test("A change is written and read back, and what the change returns is returned")
    func roundTrip() throws {
        let since = Date(timeIntervalSince1970: 1_767_323_045)
        let failed = OrganizerState.FileRecord(
            size: 1,
            modified: 2,
            status: .failed,
            attempts: 2,
            retryable: true,
            at: since
        )
        let count = try store.update { state -> Int in
            state.since["/watched"] = since
            state.files["1:2"] = record()
            state.files["1:3"] = failed
            state.pending["1:4"] = OrganizerState.PendingMove(partial: "/d/.partial", destination: "/d/Name.png")
            state.pending["1:5"] = OrganizerState.PendingMove(partial: "/d/.partial-2")
            return state.files.count
        }
        #expect(count == 2)

        let state = store.read()
        #expect(state.since == ["/watched": since])
        #expect(state.files == ["1:2": record(), "1:3": failed])
        #expect(state.pending["1:4"]?.destination == "/d/Name.png")
        #expect(state.pending["1:5"] == OrganizerState.PendingMove(partial: "/d/.partial-2", destination: nil))
        #expect(scratch.names("data") == ["state.json", "state.json.lock"])
    }

    @Test("Changes build on each other")
    func accumulates() throws {
        try store.update { $0.files["1:2"] = record() }
        try store.update { $0.files["1:3"] = record(.left) }
        try store.update { $0.files["1:2"] = nil }
        #expect(store.read().files == ["1:3": record(.left)])
    }

    @Test("Nothing read from a screenshot is in the file: no name, no category, no path of a handled file")
    func holdsNoContent() throws {
        try store.update { $0.files["1:2"] = record() }
        let text = String(decoding: try #require(scratch.data("data/state.json")), as: UTF8.self)
        let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["version", "since", "files", "pending"])
        let file = try #require((object["files"] as? [String: [String: Any]])?["1:2"])
        #expect(Set(file.keys) == ["size", "modified", "status", "attempts", "retryable", "at"])
    }

    @Test("A state file that cannot be read as one is taken for no state")
    func corrupt() throws {
        scratch.file("data/state.json", Data("not json".utf8))
        #expect(store.read() == OrganizerState())

        try store.update { $0.files["1:2"] = record() }
        #expect(store.read().files.count == 1)
    }

    @Test("Only the newest handled files are kept beyond the limit")
    func prune() throws {
        var state = OrganizerState()
        for number in 0..<(OrganizerState.maxFiles + 10) {
            state.files["1:\(number)"] = record(at: TimeInterval(number))
        }
        state.prune()
        #expect(state.files.count == OrganizerState.maxFiles)
        #expect(state.files["1:9"] == nil)
        #expect(state.files["1:10"] != nil)

        var small = OrganizerState()
        small.files["1:1"] = record()
        small.prune()
        #expect(small.files.count == 1)
    }

    @Test("A state that cannot be written is an error, and the change is lost")
    func unavailable() {
        // The folder cannot be made: a file is where it would go.
        scratch.file("data", Data())
        #expect(throws: OrganizeFailure.stateUnavailable) { try store.update { $0.files["1:2"] = record() } }

        // The lock cannot be opened: the folder may not be written.
        let locked = scratch.folder("locked")
        chmod(locked, 0o555)
        defer { chmod(locked, 0o755) }
        let inLocked = StateStore(file: locked + "/state.json")
        #expect(throws: OrganizeFailure.stateUnavailable) { try inLocked.update { $0.files["1:2"] = record() } }

        // The file cannot be replaced.
        var files = FileSystem.system
        files.write = { _, _ in throw POSIXError(.ENOSPC) }
        let full = StateStore(file: scratch.path + "/full/state.json", fileSystem: files)
        #expect(throws: OrganizeFailure.stateUnavailable) { try full.update { $0.files["1:2"] = record() } }
        #expect(full.read() == OrganizerState())
    }

    @Test("Two writers at once lose none of each other's changes")
    func concurrentWriters() async throws {
        let store = store
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                group.addTask {
                    for number in 0..<25 {
                        _ = try? store.update {
                            $0.files["\(writer):\(number)"] = OrganizerState.FileRecord(
                                size: 1,
                                modified: 1,
                                status: .organized,
                                at: Date(timeIntervalSince1970: 0)
                            )
                        }
                    }
                }
            }
        }
        #expect(store.read().files.count == 200)
    }
}
