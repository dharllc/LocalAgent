import Foundation
import Testing

/// Static checks on the app's own source: every `.swift` file under `core/Sources/`,
/// `electron/Bridge/` and `electron/CLI/`, the Swift the app's native module and its
/// command-line tool are built from.
///
/// - Hard rule 1 (no network): no networking API is named and no web address is written.
/// - Hard rule 2 (never log conversation content): nothing logs at all.
///
/// These look at code and string literals, with comments removed, and they look for names,
/// so they are blunt: a use hidden behind a typealias or built from pieces would pass, and
/// they say nothing about what the dependencies do. The runtime checks (`NoNetworkTests`
/// here, and the opt-in engine test in Tests/InferenceTests/MLX/) cover that side.
///
/// A finding is only acceptable with an entry in the matching allow-list below, with its
/// reason. The network list has the few below; the logging list has one file, the
/// command-line tool's entry point, which is where a command's answer is written.
@Suite("Source scans", .hangBackstop)
struct SourceScanTests {
    // MARK: Hard rule 1

    /// Names that mean networking, matched anywhere in code or string literals.
    static let networkNames = [
        // Foundation and CFNetwork.
        "URLSession", "URLRequest", "NSURLConnection", "CFSocket", "CFStream", "CFHost", "NetService", "getaddrinfo",
        // Network.framework.
        "NWConnection", "NWListener", "NWBrowser", "NWPathMonitor",
        // Views that load remote content.
        "WKWebView", "AsyncImage",
        // Handoff, peer-to-peer and iCloud.
        "NSUserActivity", "MultipeerConnectivity", "MCSession", "CloudKit", "CKContainer",
        // The Hugging Face Hub clients the dependencies bring in, and the library entry
        // points that create one (docs/spec/architecture.md, "Dependencies"). The app loads
        // models from local folders with its own tokenizer loader and never names these.
        "HubApi", "HubClient", "AutoTokenizer", "LanguageModelConfigurationFromHub", "hubDownloader",
        "huggingFaceTokenizerLoader", "huggingFaceLoadModel", "huggingFaceLanguageModel",
        // Web addresses. `Data(contentsOf:)` and `String(contentsOf:)` fetch a remote URL as
        // readily as a file, and a scan cannot tell which a call is given, so the addresses
        // themselves are what is looked for.
        "http://", "https://", "ws://", "wss://", "ftp://",
    ]

    /// Modules that must not be imported. `Hub` (for its `Config` value type) and
    /// `MLXHuggingFace` (for the tokenizer adapter macro) are imported by the MLX adapter
    /// and are not listed; the names above are what keeps their clients out.
    static let networkModules = [
        "Network", "NetworkExtension", "CFNetwork", "WebKit", "MultipeerConnectivity", "CloudKit", "HuggingFace",
    ]

    /// Accepted findings for hard rule 1.
    static let networkAllowList: [SourceScan.Allowance] = [
        // The Markdown renderer recognises bare web addresses in a model's output so they
        // can be shown as links. It matches the prefixes as text and fetches nothing; a
        // link is only ever opened by the user clicking it, through the system.
        SourceScan.Allowance(
            file: "Sources/AppUI/Markdown/InlineParser.swift",
            rule: "http://",
            reason: "autolink detection: a prefix matched in text, never a request"
        ),
        SourceScan.Allowance(
            file: "Sources/AppUI/Markdown/InlineParser.swift",
            rule: "https://",
            reason: "autolink detection: a prefix matched in text, never a request"
        ),
        // A model's HTML is shown as a page in the system's web view, shut off from the
        // network on every side (docs/decisions.md, 0008; `HTMLPage`). This is
        // the one file that makes a web view. What keeps it from fetching is not this scan
        // but `NoNetworkTests.aPageReachesNothing`, which loads a page that tries every way
        // out beside a listener that must hear nothing.
        SourceScan.Allowance(
            file: "Sources/AppUI/Views/HTMLPageView.swift",
            rule: "WKWebView",
            reason: "the locked-down page view of decision 0008, held to no network by a runtime test"
        ),
        SourceScan.Allowance(
            file: "Sources/AppUI/Views/HTMLPageView.swift",
            rule: "import WebKit",
            reason: "the locked-down page view of decision 0008, held to no network by a runtime test"
        ),
    ]

    @Test("Hard rule 1: the app's sources name no networking API and no web address")
    func noNetworkingInSources() throws {
        let rules =
            Self.networkNames.map { SourceScan.Rule(name: $0, pattern: NSRegularExpression.escapedPattern(for: $0)) }
            + Self.networkModules.map { SourceScan.Rule(name: "import \($0)", pattern: SourceScan.importPattern($0)) }
        let files = try SourceScan.appSources()
        let outcome = try SourceScan.check(files, rules: rules, allowing: Self.networkAllowList)

        #expect(outcome.violations == [], "A networking API or a web address in the app's sources")
        #expect(outcome.unusedAllowances == [], "An allow-list entry that no longer matches anything")
    }

    // MARK: Hard rule 2

    /// Calls that write to the console, the unified log or a crash report's log lines.
    static let loggingCalls = [
        "print", "debugPrint", "dump", "NSLog", "NSLogv", "os_log", "os_signpost", "Logger", "OSLog", "fputs",
        // SwiftUI's view-update tracing, which prints property values.
        "_printChanges", "_logChanges",
    ]

    static let loggingModules = ["os", "OSLog", "Logging"]

    /// Accepted findings for hard rule 2. The rule is met by not logging at all, which is
    /// simpler to keep true than "logs, but never content", and nothing in the package or
    /// the bridge is excused.
    ///
    /// The command-line tool answers the person who ran it, in their terminal, and a tool
    /// that could not write there would be no tool. Its entry point is the one file that
    /// names the two streams, and it hands them to the package as plain closures
    /// (`CommandLineEnvironment.write`, `writeError`), so no module can write anywhere it
    /// was not given. That is an answer, not a log: nothing is kept, and under the launch
    /// agent neither stream goes to a file (docs/decisions.md, 0022).
    static let loggingAllowList: [SourceScan.Allowance] = [
        SourceScan.Allowance(
            file: "electron/CLI/main.swift",
            rule: "standard output",
            reason: "the command-line tool's answer to the person who ran it, written nowhere else"
        ),
        SourceScan.Allowance(
            file: "electron/CLI/main.swift",
            rule: "standard error",
            reason: "the command-line tool's failures, said to the person who ran it, written nowhere else"
        ),
    ]

    @Test("Hard rule 2: the app's sources make no logging calls at all")
    func noLoggingInSources() throws {
        let rules =
            Self.loggingCalls.map { SourceScan.Rule(name: "\($0)(", pattern: SourceScan.callPattern($0)) }
            + Self.loggingModules.map { SourceScan.Rule(name: "import \($0)", pattern: SourceScan.importPattern($0)) }
            + [
                SourceScan.Rule(name: "standard output", pattern: #"\bstandardOutput\b|\bstdout\b"#),
                SourceScan.Rule(name: "standard error", pattern: #"\bstandardError\b|\bstderr\b"#),
            ]
        let files = try SourceScan.appSources()
        let outcome = try SourceScan.check(files, rules: rules, allowing: Self.loggingAllowList)

        #expect(outcome.violations == [], "A logging call in the app's sources")
        #expect(outcome.unusedAllowances == [], "An allow-list entry that no longer matches anything")
    }

    @Test("The app registers no global hotkey and never watches the keyboard")
    func noGlobalHotKeys() throws {
        let rules = [
            SourceScan.Rule(name: "import Carbon", pattern: SourceScan.importPattern("Carbon")),
            SourceScan.Rule(name: "RegisterEventHotKey", pattern: #"\bRegisterEventHotKey\b"#),
            SourceScan.Rule(name: "global event monitor", pattern: #"\baddGlobalMonitorForEvents\b"#),
            SourceScan.Rule(name: "event tap", pattern: #"\bCGEvent\s*\.\s*tapCreate\b|\bCGEventTapCreate\b"#),
        ]
        let outcome = try SourceScan.check(try SourceScan.appSources(), rules: rules, allowing: [])
        #expect(outcome.violations == [])
    }

    // MARK: The scan itself

    @Test("The scan reads the real sources")
    func scansTheRealSources() throws {
        let files = try SourceScan.appSources()
        let paths = Set(files.map(\.path))
        #expect(files.count >= 50)
        #expect(paths.contains("electron/Bridge/Runtime.swift"))
        #expect(paths.contains("electron/CLI/main.swift"))
        #expect(paths.contains("Sources/AppUI/LiveEnvironment.swift"))
        #expect(paths.contains("Sources/Inference/MLX/MLXEngine.swift"))
        #expect(paths.contains("Sources/Persistence/AppDatabase.swift"))
        // The MCP client, which starts other programs and must itself connect to nothing,
        // the prompt Settings hands to a coding agent, which must hold no web address, and
        // the page view's own helpers are all among them, under the same rules.
        for scanned in [
            "Sources/MCPClient/MCPServerManager.swift", "Sources/MCPClient/ProcessTransport.swift",
            "Sources/MCPClient/MCPConnection.swift", "Sources/AgentTools/ServerToolCall.swift",
            "Sources/AppUI/AgentSetupPrompt.swift", "Sources/AppUI/ServerPaste.swift",
            "Sources/AppUI/HTMLPage.swift", "Sources/AppUI/Views/HTMLPageView.swift",
            "Sources/AppUI/MenuBarState.swift", "electron/Bridge/Auxiliary.swift",
        ] {
            #expect(paths.contains(scanned), "\(scanned) is not scanned")
        }
        // Every module of the package is scanned: none is left out by name.
        let modules = try FileManager.default.contentsOfDirectory(
            atPath: SourceScan.packageRoot.appending(path: "Sources").path
        ).filter { !$0.hasPrefix(".") }
        for module in modules {
            #expect(paths.contains { $0.hasPrefix("Sources/\(module)/") }, "\(module) is not scanned")
        }
        #expect(modules.contains("MCPClient"))
        #expect(files.allSatisfy { !$0.contents.isEmpty })
        // It can find things in them: a name that is certainly there.
        let outcome = try SourceScan.check(
            files,
            rules: [SourceScan.Rule(name: "live", pattern: #"static func live\("#)],
            allowing: []
        )
        #expect(
            outcome.violations.map(\.file) == [
                "Sources/AppUI/LiveEnvironment.swift", "Sources/LocalAgentCLI/CommandLineEnvironment.swift",
            ]
        )
    }

    /// Code that breaks both rules in every way the scans look for, next to comments and
    /// strings that only look as if they do.
    static let sample = ##"""
        // URLSession.shared is only mentioned here.
        import Foundation
        @preconcurrency import Network
        import struct WebKit.WKWebViewConfiguration
        import os
        /* A block comment: print("x") and https://commented.example
           /* inner block */ still a comment: NSLog("y") */
        let session = URLSession.shared  // trailing comment: debugPrint(1)
        let address = "https://literal.example/a"
        let nested = "a \(describe("http://interpolated.example", 1)) b // not a comment"
        let raw = #"quoted "ws://raw.example" // still the string"#
        let block = """
            text // not a comment
            ftp://block.example
            """
        print("hello")
        debugPrint (address)
        logger.dump(nested)
        fingerprint(raw)
        Logger(subsystem: "s", category: "c").info("x")
        FileHandle.standardError.write(data)
        """##

    @Test("The scan ignores comments, reads string literals, and finds every kind of use")
    func scanFindsWhatItLooksFor() throws {
        let stripped = SourceScan.strippingComments(Self.sample)
        #expect(stripped.split(separator: "\n", omittingEmptySubsequences: false).count == 21)
        for comment in [
            "only mentioned", "commented.example", "inner block", "NSLog", "trailing comment", "debugPrint(1)",
        ] {
            #expect(!stripped.contains(comment), "\(comment) is in a comment")
        }
        for kept in [
            "https://literal.example/a", "http://interpolated.example", "b // not a comment", "ws://raw.example",
            "// still the string", "text // not a comment", "ftp://block.example",
        ] {
            #expect(stripped.contains(kept), "\(kept) is in a string literal")
        }

        let file = SourceScan.File(path: "Sample.swift", contents: Self.sample)
        let network = try SourceScan.check(
            [file],
            rules: Self.networkNames.map {
                SourceScan.Rule(name: $0, pattern: NSRegularExpression.escapedPattern(for: $0))
            }
                + Self.networkModules.map {
                    SourceScan.Rule(name: "import \($0)", pattern: SourceScan.importPattern($0))
                },
            allowing: []
        )
        #expect(
            network.violations.map { "\($0.line) \($0.rule)" } == [
                "3 import Network", "4 WKWebView", "4 import WebKit", "8 URLSession", "9 https://", "10 http://",
                "11 ws://", "14 ftp://",
            ]
        )

        let logging = try SourceScan.check(
            [file],
            rules: Self.loggingCalls.map { SourceScan.Rule(name: "\($0)(", pattern: SourceScan.callPattern($0)) }
                + Self.loggingModules.map {
                    SourceScan.Rule(name: "import \($0)", pattern: SourceScan.importPattern($0))
                }
                + [SourceScan.Rule(name: "standard error", pattern: #"\bstandardError\b|\bstderr\b"#)],
            allowing: []
        )
        // `fingerprint(` is not `print(`.
        #expect(
            logging.violations.map { "\($0.line) \($0.rule)" } == [
                "5 import os", "16 print(", "17 debugPrint(", "18 dump(", "20 Logger(", "21 standard error",
            ]
        )

        // An allow-list entry excuses exactly its file and rule, and an entry that matches
        // nothing is reported.
        let allowed = try SourceScan.check(
            [file],
            rules: [SourceScan.Rule(name: "print(", pattern: SourceScan.callPattern("print"))],
            allowing: [
                SourceScan.Allowance(file: "Sample.swift", rule: "print(", reason: "the sample"),
                SourceScan.Allowance(file: "Other.swift", rule: "print(", reason: "stale"),
            ]
        )
        #expect(allowed.violations.isEmpty)
        #expect(allowed.unusedAllowances.map(\.file) == ["Other.swift"])
    }
}

/// A line-by-line search of Swift source with the comments taken out.
enum SourceScan {
    struct File {
        /// Relative to the repository root.
        var path: String
        var contents: String
    }

    struct Rule {
        /// What a finding is reported as, and what an allowance names.
        var name: String
        /// A regular expression, matched against each line of code.
        var pattern: String
    }

    struct Finding: Hashable, CustomStringConvertible {
        var file: String
        var line: Int
        var rule: String
        var text: String

        var description: String { "\(file):\(line): \(rule): \(text)" }
    }

    /// A finding that is accepted: every match of `rule` in `file`. `reason` is for the reader.
    struct Allowance: Hashable {
        var file: String
        var rule: String
        var reason: String
    }

    struct Outcome {
        var violations: [Finding]
        var unusedAllowances: [Allowance]
    }

    /// The Swift package, `core/`. This file is `core/Tests/AppUITests/Integration/SourceScanTests.swift`.
    static let packageRoot = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Every `.swift` file under the package's `Sources/`, named from the package
    /// (`Sources/…`), and under the bridge and the command-line tool's entry point,
    /// `electron/Bridge/` and `electron/CLI/`, named from the repository.
    static func appSources() throws -> [File] {
        let repository = packageRoot.deletingLastPathComponent()
        var files: [File] = []
        for (name, base) in [
            ("Sources", packageRoot.appending(path: "Sources", directoryHint: .isDirectory)),
            ("electron/Bridge", repository.appending(path: "electron/Bridge", directoryHint: .isDirectory)),
            ("electron/CLI", repository.appending(path: "electron/CLI", directoryHint: .isDirectory)),
        ] {
            for path in try FileManager.default.subpathsOfDirectory(atPath: base.path).sorted()
            where path.hasSuffix(".swift") {
                let contents = try String(contentsOf: base.appending(path: path), encoding: .utf8)
                files.append(File(path: "\(name)/\(path)", contents: contents))
            }
        }
        return files
    }

    /// Matches `import Module`, with attributes (`@preconcurrency`) and for a single
    /// declaration (`import struct Module.Name`).
    static func importPattern(_ module: String) -> String {
        #"^\s*(?:@\w+\s+)*import\s+(?:(?:struct|class|enum|protocol|typealias|func|let|var)\s+)?"#
            + NSRegularExpression.escapedPattern(for: module) + #"\b"#
    }

    /// Matches a call of `name`: the whole word, then `(`.
    static func callPattern(_ name: String) -> String {
        #"(?<![\w])"# + NSRegularExpression.escapedPattern(for: name) + #"\s*\("#
    }

    static func check(_ files: [File], rules: [Rule], allowing allowances: [Allowance]) throws -> Outcome {
        let compiled = try rules.map { ($0.name, try NSRegularExpression(pattern: $0.pattern)) }
        var violations: [Finding] = []
        var used = Set<Allowance>()
        for file in files {
            let lines = strippingComments(file.contents).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                let text = String(line)
                let range = NSRange(text.startIndex..., in: text)
                for (name, expression) in compiled where expression.firstMatch(in: text, range: range) != nil {
                    if let allowance = allowances.first(where: { $0.file == file.path && $0.rule == name }) {
                        used.insert(allowance)
                    } else {
                        let shown = text.trimmingCharacters(in: .whitespaces)
                        violations.append(Finding(file: file.path, line: index + 1, rule: name, text: shown))
                    }
                }
            }
        }
        // By line, then by rule name, so the report reads top to bottom.
        violations.sort { ($0.file, $0.line, $0.rule) < ($1.file, $1.line, $1.rule) }
        return Outcome(violations: violations, unusedAllowances: allowances.filter { !used.contains($0) })
    }

    /// The source with every comment removed and everything else, string literals
    /// included, left as it was. Line breaks inside block comments are kept, so line
    /// numbers do not move.
    ///
    /// It follows string literals (plain, multi-line and raw) and the code inside their
    /// interpolations, so that `//` in a string is not taken for a comment and a comment
    /// marker cannot hide code. Regular-expression literals are not followed.
    static func strippingComments(_ source: String) -> String {
        enum Context {
            /// Inside a string literal that `closing` ends and in which `escape` escapes.
            case string(closing: String, escape: String)
            /// Code inside `\( ... )`, with the number of parentheses still open.
            case interpolation(depth: Int)
        }

        let characters = Array(source)
        var output = ""
        var stack: [Context] = []
        var index = 0

        func matches(_ text: String, at start: Int) -> Bool {
            var position = start
            for wanted in text {
                guard position < characters.count, characters[position] == wanted else { return false }
                position += 1
            }
            return true
        }
        func take(_ count: Int) {
            output.append(contentsOf: characters[index..<min(index + count, characters.count)])
            index += count
        }

        while index < characters.count {
            let character = characters[index]

            if case .string(let closing, let escape) = stack.last {
                if matches(closing, at: index) {
                    take(closing.count)
                    stack.removeLast()
                } else if matches(escape, at: index) {
                    // An escape. `\(` opens an interpolation; anything else is one character.
                    take(escape.count)
                    if index < characters.count, characters[index] == "(" {
                        stack.append(.interpolation(depth: 1))
                    }
                    take(1)
                } else {
                    take(1)
                }
                continue
            }

            if matches("//", at: index) {
                while index < characters.count, !characters[index].isNewline { index += 1 }
            } else if matches("/*", at: index) {
                var depth = 1
                index += 2
                while index < characters.count, depth > 0 {
                    if matches("/*", at: index) {
                        depth += 1
                        index += 2
                    } else if matches("*/", at: index) {
                        depth -= 1
                        index += 2
                    } else {
                        if characters[index].isNewline { output.append(characters[index]) }
                        index += 1
                    }
                }
            } else if character == "\"" {
                var hashes = 0
                while index - hashes - 1 >= 0, characters[index - hashes - 1] == "#" { hashes += 1 }
                let quotes = matches("\"\"\"", at: index) ? "\"\"\"" : "\""
                let pounds = String(repeating: "#", count: hashes)
                take(quotes.count)
                stack.append(.string(closing: quotes + pounds, escape: "\\" + pounds))
            } else {
                if case .interpolation(let depth) = stack.last {
                    if character == "(" {
                        stack[stack.count - 1] = .interpolation(depth: depth + 1)
                    } else if character == ")" {
                        if depth == 1 {
                            stack.removeLast()
                        } else {
                            stack[stack.count - 1] = .interpolation(depth: depth - 1)
                        }
                    }
                }
                take(1)
            }
        }
        return output
    }
}
