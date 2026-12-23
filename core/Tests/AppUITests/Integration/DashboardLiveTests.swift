import AppCore
import Foundation
import Inference
import Persistence
import Testing

@testable import AppUI

/// The analytics dashboard over the live wiring: the real database, recorder, reader and
/// eraser, with a scripted engine. It must follow responses as they are recorded, and it
/// must never be a way for an anonymous conversation to be seen: what it shows, and what it
/// exports, are the content-free `generations` rows (AGENTS.md, hard rules 3 and 4).
@MainActor
@Suite("Analytics dashboard, end to end", .hangBackstop)
struct DashboardLiveTests {
    static let tag = "V7J2"
    static let persistedQuestion = "V7J2-PERSISTED-QUESTION how fast is this"
    static let persistedAnswer = "V7J2-PERSISTED-ANSWER"
    static let anonymousQuestion = "V7J2-ANON-QUESTION a private question"
    static let anonymousAnswer = "V7J2-ANON-ANSWER a private answer"

    @Test("The dashboard follows responses and deletions, and shows and exports only numbers")
    func followsTheDatabase() async throws {
        let sandbox = try LiveSandbox()
        let harness = try await LiveHarness(sandbox: sandbox)
        await harness.environment.applyPreferences()

        let dashboard = harness.session.makeDashboard()
        let following = Task { await dashboard.run() }
        await eventually { dashboard.state == .empty }
        #expect(!dashboard.canExport)

        // A persisted response, long enough to count toward medians.
        let persistedID = UUID()
        let window = await harness.openWindow(chatID: persistedID)
        let model = try await harness.selectChatModel(in: window.chat)
        await harness.exchange(
            in: window.chat,
            Self.persistedQuestion,
            reply: .reply(Self.persistedAnswer, " a", " b", " c", " d", " e", " f", " g", " h", promptTokens: 12)
        )
        await eventually { dashboard.totals.responses == 1 }
        #expect(dashboard.state == .content)
        #expect(dashboard.rows.map(\.modelRef) == [model.ref.analyticsKey])
        #expect(dashboard.rows.first?.name == "Fixture-Chat-1B-4bit")
        #expect(dashboard.totals.outputTokens == 9)
        #expect(dashboard.selectedModelRef == model.ref.analyticsKey)

        // An anonymous response with the same model: counted like any other, in the same
        // row, and nothing marks it out.
        let anonymous = await harness.openAnonymousWindow()
        let anonymousID = anonymous.chat.chat.id
        try await harness.selectChatModel(in: anonymous.chat)
        await harness.exchange(in: anonymous.chat, Self.anonymousQuestion, reply: .reply(Self.anonymousAnswer, "!"))
        await eventually { dashboard.totals.responses == 2 }
        #expect(dashboard.rows.count == 1)
        #expect(dashboard.rows.first?.responses == 2)
        #expect(dashboard.totals.outputTokens == 11)
        #expect(dashboard.totals.models == 1)
        #expect(dashboard.modelOptions.map(\.modelRef) == [model.ref.analyticsKey])

        // The picker shows the same median the dashboard does.
        await window.picker.reloadSpeeds()
        #expect(window.picker.speeds[model.ref.analyticsKey] == dashboard.rows.first?.medianGenerationTPS)

        // Everything the dashboard holds for display, flattened to text: no conversation.
        let shown = String(
            describing: [
                String(describing: dashboard.rows), String(describing: dashboard.modelOptions),
                String(describing: dashboard.tiles), String(describing: dashboard.speedPoints),
                String(describing: dashboard.versionChanges),
            ]
        )
        #expect(!shown.contains(Self.tag))
        #expect(!shown.contains(anonymousID.uuidString))

        // The export is the two rows as stored, and nothing else.
        dashboard.exportCSV()
        await dashboard.exportTask?.value
        let csv = String(decoding: try #require(dashboard.exportData), as: UTF8.self)
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines.count == 4, "A header, two rows, and the end of the last line")
        #expect(lines[0] == GenerationsCSV.columns.joined(separator: ","))
        #expect(lines[3].isEmpty)
        let stored = try sandbox.rows("SELECT hex(id), anonymous, output_tokens FROM generations ORDER BY created_at")
        #expect(stored.map { $0[1] } == ["0", "1"])
        for (line, row) in zip(lines[1...2], stored) {
            let fields = line.components(separatedBy: ",")
            #expect(fields.count == GenerationsCSV.columns.count)
            #expect(fields[0].replacingOccurrences(of: "-", with: "") == row[0])
            #expect(fields[2] == model.ref.analyticsKey)
            #expect(fields[5] == (row[1] == "1" ? "true" : "false"))
            #expect(fields[8] == row[2])
            #expect(fields[18] == LiveHarness.appVersion)
            // The counts and the origin come last: two plain chats, asked in windows.
            #expect(Array(fields[19...]) == ["0", "0", "0", "0", "window"])
        }
        #expect(lines[0].hasSuffix(",app_version,tools_offered,tool_calls,tool_calls_rejected,images,origin"))
        #expect(try sandbox.metricsProblems() == [])
        // Nothing was asked from the quick-ask panel, so that filter is not offered, and a
        // chat that offers no tools adds nothing about tools to the totals.
        #expect(!dashboard.hasSeveralOrigins)
        #expect(dashboard.tiles.map(\.label) == ["Responses", "Tokens generated", "Time generating", "Models"])
        #expect(!dashboard.showsToolColumn)
        #expect(!dashboard.showsImageColumn)
        #expect(!csv.contains(Self.tag))
        for id in [persistedID, anonymousID] {
            #expect(!csv.contains(id.uuidString), "A chat's id is not in the export")
        }
        dashboard.exportCancelled()

        // Deleting analytics in Settings empties the open dashboard.
        try await harness.environment.eraser.deleteAllAnalytics()
        await eventually { dashboard.state == .empty }
        #expect(dashboard.rows.isEmpty)
        #expect(!dashboard.canExport)

        following.cancel()
        await following.value
        await harness.endWindowTasks()
    }
}
