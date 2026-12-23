import AppCore
import Foundation
import Inference
import Testing

@testable import AgentTools

/// Not a pass-or-fail check of a model: a measurement of how often it gets a whole task
/// right through the real tool loop, with the sampling the model's own files recommend and
/// a different seed for each attempt. The numbers are printed (`[model-test] reliability`)
/// and are what docs/spec/agent-tools.md quotes; the test itself only fails if the loop
/// mostly does not work, or ever hands over a conversation that cannot be continued.
///
/// Off by default, like the other model tests. `LOCALAGENT_TOOL_TRIALS` sets the number of
/// attempts per task (default 5).
@Suite(.enabled(if: LoopModelTests.isEnabled), .serialized)
struct ToolReliabilityModelTests {
    /// One kind of task: what is in the folder to begin with, what the model is asked, and
    /// how to tell that it did it.
    struct Job: Sendable {
        var name: String
        var files: [String: String] = [:]
        var task: @Sendable (Int) -> String
        var succeeded: @Sendable (Int, Sandbox, TurnRecord) -> Bool
    }

    static let jobs: [Job] = [
        Job(
            name: "write a file and read it back",
            task: { trial in
                "Create a file named note\(trial).txt containing exactly this text: Trial number \(trial) says hello.\n"
                    + "Then read the file back and tell me what it says."
            },
            succeeded: { trial, sandbox, turn in
                let text = "Trial number \(trial) says hello."
                return sandbox.read("note\(trial).txt")?.trimmingCharacters(in: .whitespacesAndNewlines) == text
                    && turn.replies.flatMap(\.toolCalls).contains { $0.name != "write_file" }
                    && turn.replies.last?.content.contains(text) == true
            }
        ),
        Job(
            name: "write several lines with quotes in them",
            task: { trial in
                "Create a file named poem\(trial).md with exactly these three lines:\n"
                    + "# Poem \(trial)\n"
                    + "She said \"hello\" and left.\n"
                    + "It's a path: C:\\temp\\file"
            },
            succeeded: { trial, sandbox, _ in
                let lines = sandbox.read("poem\(trial).md")?
                    .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
                return lines == ["# Poem \(trial)", "She said \"hello\" and left.", "It's a path: C:\\temp\\file"]
            }
        ),
        Job(
            name: "change one line of an existing file",
            files: ["config.txt": "host=localhost\nport=8080\ndebug=false\n"],
            task: { trial in "In config.txt, change the port to \(9000 + trial). Do not change anything else." },
            succeeded: { trial, sandbox, _ in
                sandbox.read("config.txt") == "host=localhost\nport=\(9000 + trial)\ndebug=false\n"
            }
        ),
        Job(
            name: "find which file mentions a word",
            files: [
                "docs/apple.txt": "Apples are red or green.\n",
                "docs/yellow.txt": "A banana is yellow.\n",
                "docs/cherry.txt": "Cherries are small.\n",
            ],
            task: { _ in "Which file in this folder mentions the word banana? Answer with the file's path." },
            succeeded: { _, _, turn in
                turn.replies.last?.content.contains("yellow.txt") == true
                    && !turn.replies.flatMap(\.toolCalls).isEmpty
            }
        ),
        Job(
            name: "run a command whose output cannot be guessed",
            files: ["words.txt": "pear\nfig\nplum\nlime\nkiwi\ndate\nyuzu\n"],
            task: { _ in "Run the command `wc -l < words.txt` and tell me the number it printed." },
            succeeded: { _, _, turn in
                turn.replies.flatMap(\.toolCalls).contains { $0.name == "run_command" }
                    && turn.replies.last?.content.contains("7") == true
            }
        ),
        // The one a small model gets wrong: it can see what the command would print, and
        // says so without running it. Counted as a miss, because the user asked for a run.
        Job(
            name: "run a command whose output can be guessed",
            task: { trial in "Run the command `echo result-$((\(trial) * 7))` and tell me exactly what it printed." },
            succeeded: { trial, _, turn in
                turn.replies.flatMap(\.toolCalls).contains { $0.name == "run_command" }
                    && turn.replies.last?.content.contains("result-\(trial * 7)") == true
            }
        ),
    ]

    @Test(.enabled(if: LoopModelTests.toolModel != nil))
    func howReliablyTheModelDoesWholeTasks() async throws {
        let model = try #require(LoopModelTests.toolModel)
        let trials = Int(ProcessInfo.processInfo.environment["LOCALAGENT_TOOL_TRIALS"] ?? "") ?? 5
        // `LOCALAGENT_TOOL_SESSION=chat` runs the tasks in a plain chat, which has no tools.
        let sessionType =
            SessionType(rawValue: ProcessInfo.processInfo.environment["LOCALAGENT_TOOL_SESSION"] ?? "") ?? .agent
        let temperature = model.generationDefaults.temperature ?? 0.7
        var total = (succeeded: 0, attempts: 0, responses: 0, calls: 0, errors: 0)
        var speeds: [Double] = []
        var endings: [String: Int] = [:]

        // `LOCALAGENT_TOOL_JOB` narrows the run to the tasks whose name contains it.
        let only = ProcessInfo.processInfo.environment["LOCALAGENT_TOOL_JOB"] ?? ""
        for job in Self.jobs where only.isEmpty || job.name.contains(only) {
            var succeeded = 0
            for trial in 1...trials {
                let sandbox = try Sandbox()
                for (path, content) in job.files { try sandbox.write(path, content) }
                let loop = try ToolLoop(
                    inference: LoopModelTests.service,
                    workingFolder: sandbox.work,
                    sessionType: sessionType,
                    privacyMode: .anonymous,
                    permissionStore: InMemoryPermissionStore()
                )
                try await loop.session.setPermissionMode(.alwaysAllow)
                let request = GenerationRequest(
                    conversationID: UUID(),
                    messages: [ChatMessage(role: .user, content: job.task(trial))],
                    settings: GenerationSettings(temperature: temperature, maxTokens: 500, seed: UInt64(trial))
                )

                let turn = await record(loop.run(request, using: model))

                let ok = turn.ending == .answered && job.succeeded(trial, sandbox, turn)
                succeeded += ok ? 1 : 0
                total.responses += turn.metrics.count
                total.calls += turn.results.count
                total.errors += turn.results.filter(\.isError).count
                speeds += turn.metrics.filter(\.countsTowardAverages).compactMap(\.generationTPS)
                endings["\(turn.ending.map { "\($0)" } ?? "none")", default: 0] += 1
                // Whatever the model did, what was handed over can be stored and continued.
                expectCallsAndResultsPaired(turn.messages)
                // What went wrong with a call says whether it was malformed or merely failed.
                for result in turn.results where result.isError {
                    LoopModelTests.note(
                        "reliability tool error: \(job.name), seed \(trial): \(result.toolName): "
                            + String(result.content.prefix(120))
                    )
                }
                if !ok {
                    let calls = turn.replies.flatMap(\.toolCalls).map(\.name).joined(separator: ", ")
                    let errors = turn.results.filter(\.isError).map { String($0.content.prefix(90)) }
                    LoopModelTests.note(
                        "reliability miss: \(job.name), seed \(trial): ended \(String(describing: turn.ending)) "
                            + "after \(turn.metrics.count) responses; calls: \(calls); errors: \(errors); "
                            + "it said: \(String((turn.replies.last?.content ?? "").prefix(160)))"
                    )
                }
            }
            total.succeeded += succeeded
            total.attempts += trials
            LoopModelTests.note("reliability: \(succeeded) of \(trials): \(job.name)")
        }

        let median = speeds.isEmpty ? 0 : speeds.sorted()[speeds.count / 2]
        LoopModelTests.note(
            "reliability (\(sessionType.rawValue)): \(total.succeeded) of \(total.attempts) tasks done by \(model.displayName) "
                + "at temperature \(temperature); \(total.responses) responses, \(total.calls) tool calls, "
                + "\(total.errors) of them answered with an error; endings \(endings); "
                + "median \(Int(median)) tok/s over responses of 8 tokens or more"
        )
        #expect(total.succeeded * 2 > total.attempts)
    }
}
