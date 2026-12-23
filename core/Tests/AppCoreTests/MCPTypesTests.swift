import AppCore
import Foundation
import Testing

@Suite struct MCPTypesTests {
    static let serverID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

    static let configuration = MCPServerConfiguration(
        id: serverID,
        name: "Files",
        command: "npx",
        arguments: ["-y", "a server", "--root=/tmp/x y"],
        environment: ["API_KEY": "secret"],
        isEnabled: false,
        disabledTools: ["delete_file"]
    )

    // MARK: MCPServerConfiguration

    @Test func configurationRoundTripsWithItsFieldNames() throws {
        #expect(try roundTrip(Self.configuration) == Self.configuration)
        let object = try jsonObject(Self.configuration)
        #expect(
            Set(object.keys) == ["id", "name", "command", "arguments", "environment", "isEnabled", "disabledTools"]
        )
        #expect(object["arguments"] as? [String] == ["-y", "a server", "--root=/tmp/x y"])
    }

    @Test func aConfigurationThatCannotBeStartedAsWrittenSaysWhy() {
        let good = MCPServerConfiguration(
            name: "Notes",
            command: "npx",
            arguments: ["-y", ""],
            environment: ["A_1": ""]
        )
        #expect(good.problem == nil)
        #expect(MCPServerConfiguration(name: " ", command: "x").problem == "The server has no name.")
        #expect(MCPServerConfiguration(name: "a", command: " \n").problem == "The command is empty.")
        #expect(
            MCPServerConfiguration(name: "a", command: "x", environment: ["": "1"]).problem
                == "An environment variable has no name."
        )
        #expect(
            MCPServerConfiguration(name: "a", command: "x", environment: ["A=B": "1"]).problem
                == "The environment variable name \"A=B\" has \"=\" in it."
        )
        let null = "A value has a null character in it, which a command cannot be given."
        #expect(MCPServerConfiguration(name: "a", command: "x\u{0}y").problem == null)
        #expect(MCPServerConfiguration(name: "a", command: "x", arguments: ["ok", "b\u{0}"]).problem == null)
        #expect(MCPServerConfiguration(name: "a", command: "x", environment: ["K": "v\u{0}"]).problem == null)
        #expect(MCPServerConfiguration(name: "a\u{0}", command: "x").problem == null)
    }

    @Test func theLaunchFingerprintFollowsWhatIsStartedAndNothingElse() {
        let base = MCPServerConfiguration(
            name: "Notes",
            command: "npx",
            arguments: ["a", "b"],
            environment: ["K": "v", "L": "w"]
        )
        var same = base
        same.name = "Other"
        same.id = UUID()
        same.isEnabled = false
        same.disabledTools = ["x"]
        #expect(same.launchFingerprint == base.launchFingerprint)
        #expect(base.launchFingerprint.count == 64)
        // A previously recorded, unambiguous launch keeps its grants after updating.
        #expect(base.launchFingerprint == "99bd472f292ac7238122a04ba488c9ef828894bc5274b5897851502017ad4511")
        var changed = base
        changed.command = "uvx"
        #expect(changed.launchFingerprint != base.launchFingerprint)
        changed = base
        changed.arguments = ["a b"]
        #expect(changed.launchFingerprint != base.launchFingerprint)
        changed = base
        changed.arguments = ["ab", ""]
        #expect(
            changed.launchFingerprint
                != MCPServerConfiguration(
                    name: "n",
                    command: "npx",
                    arguments: ["a", "b"],
                    environment: ["K": "v", "L": "w"]
                ).launchFingerprint
        )
        changed = base
        changed.environment["K"] = "other"
        #expect(changed.launchFingerprint != base.launchFingerprint)
        // The value is hashed, never kept.
        #expect(!base.launchFingerprint.contains("npx"))
        #expect(base.launchFingerprint == base.launchFingerprint)
    }

    @Test func configurationDefaultsAreAnEnabledServerWithNothingSwitchedOff() {
        let configuration = MCPServerConfiguration(name: "Time", command: "uvx")
        #expect(configuration.arguments.isEmpty)
        #expect(configuration.environment.isEmpty)
        #expect(configuration.isEnabled)
        #expect(configuration.disabledTools.isEmpty)
        // The name is the identity: the same name gives the same identifier, another name another.
        #expect(MCPServerConfiguration(name: "Time", command: "uvx").id == configuration.id)
        #expect(MCPServerConfiguration(name: "Clock", command: "uvx").id != configuration.id)
        #expect(configuration.id == MCPServerIdentity.id(forName: "Time"))
    }

    @Test func theLaunchFingerprintDistinguishesAnArgumentFromAnEnvironmentEntry() {
        let arguments = MCPServerConfiguration(name: "Test", command: "x", arguments: ["environment", "KEY"])
        let environment = MCPServerConfiguration(name: "Test", command: "x", environment: ["KEY": "environment"])
        #expect(arguments.launchFingerprint != environment.launchFingerprint)
        #expect(!arguments.launchesSameProcess(as: environment))
        let decomposed = MCPServerConfiguration(name: "Test", command: "x", arguments: ["e\u{301}"])
        let composed = MCPServerConfiguration(name: "Test", command: "x", arguments: ["é"])
        #expect(!decomposed.launchesSameProcess(as: composed))
    }

    /// Only what the process is started from decides whether it must be restarted.
    @Test func sameProcessIsDecidedByCommandArgumentsAndEnvironment() {
        let base = Self.configuration
        var renamed = base
        renamed.name = "Other"
        renamed.isEnabled = true
        renamed.disabledTools = []
        #expect(renamed.launchesSameProcess(as: base))

        var command = base
        command.command = "uvx"
        #expect(!command.launchesSameProcess(as: base))
        var arguments = base
        arguments.arguments.append("--verbose")
        #expect(!arguments.launchesSameProcess(as: base))
        var environment = base
        environment.environment["API_KEY"] = "other"
        #expect(!environment.launchesSameProcess(as: base))
    }

    // MARK: MCPToolDescriptor

    @Test func toolDescriptorRoundTripsAndIsIdentifiedByServerAndName() throws {
        let tool = MCPToolDescriptor(
            serverID: Self.serverID,
            name: "read",
            title: "Read a file",
            description: "Reads.",
            inputSchema: ["type": "object", "required": ["path"]],
            readOnlyHint: true,
            destructiveHint: false,
            idempotentHint: true,
            openWorldHint: false
        )
        #expect(try roundTrip(tool) == tool)
        #expect(tool.id == MCPToolDescriptor.ID(serverID: Self.serverID, name: "read"))
        #expect(tool.id != MCPToolDescriptor(serverID: UUID(), name: "read").id)
    }

    @Test func toolDescriptorDefaultsSayNothingTheServerDidNot() {
        let tool = MCPToolDescriptor(serverID: Self.serverID, name: "now")
        #expect(tool.title == nil)
        #expect(tool.description.isEmpty)
        #expect(tool.inputSchema == ["type": "object"])
        #expect(tool.readOnlyHint == nil)
        #expect(tool.destructiveHint == nil)
        #expect(tool.idempotentHint == nil)
        #expect(tool.openWorldHint == nil)
    }

    // MARK: MCPToolCallResult

    @Test func callResultRoundTripsAndCountsWhatTheModelWasNotGiven() throws {
        let result = MCPToolCallResult(
            text: "done",
            isError: true,
            imageCount: 1,
            audioCount: 2,
            binaryResourceCount: 3,
            resourceLinkCount: 4,
            unknownContentCount: 5
        )
        #expect(try roundTrip(result) == result)
        // A link is a line of text the model does get.
        #expect(result.omittedContentCount == 11)
        let plain = MCPToolCallResult(text: "ok")
        #expect(!plain.isError)
        #expect(plain.omittedContentCount == 0)
    }

    // MARK: MCPServerStatus

    @Test func statusRoundTripsAndKnowsWhenItIsRunning() throws {
        let statuses: [MCPServerStatus] = [
            .stopped,
            .starting,
            .running(toolCount: 3, era: .modern, protocolVersion: "2026-07-28"),
            .failed(reason: "The server's process ended unexpectedly."),
        ]
        for status in statuses { #expect(try roundTrip(status) == status) }
        #expect(statuses.map(\.isRunning) == [false, false, true, false])
        #expect(MCPProtocolEra.allCases.map(\.rawValue) == ["modern", "legacy"])
    }
}
