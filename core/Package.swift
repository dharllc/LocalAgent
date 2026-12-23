// swift-tools-version: 6.2
import PackageDescription

// The Swift package that holds the app's logic: inference, storage, tools, MCP, the view
// models and the native panels. The Electron app's native module links it (electron/Bridge,
// built by electron/project.yml). Module rules are in docs/spec/architecture.md. Module names
// must not collide with a dependency's (swift-transformers already owns Models, Hub,
// Generation, Tokenizers).

let swiftSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6)
]

let package = Package(
    name: "LocalAgent",
    platforms: [.macOS("27.0")],
    products: [
        // The Electron main process's native module links these. It compiles the AppUI
        // sources into itself, beside the bridge, so it is not a product.
        .library(
            name: "LocalAgentCore",
            targets: [
                "AppCore", "Inference", "ModelCatalog", "Persistence", "AgentTools", "MCPClient", "ScreenshotOrganizer",
            ]
        ),
        // The command-line tool inside the app's bundle links this (electron/CLI, built by
        // electron/project.yml): the commands, over the same inference and catalog modules.
        .library(name: "LocalAgentCommandLine", targets: ["LocalAgentCLI"]),
    ],
    dependencies: [
        // Pinned to a minor version: main is ahead of the release and its API differs.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", .upToNextMinor(from: "3.32.3")),
        // Already brought in by mlx-swift-lm at this version; named here because the MLX
        // adapter imports MLX directly (token counting, peak memory).
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.32.3")),
        .package(url: "https://github.com/huggingface/swift-transformers", .upToNextMinor(from: "1.4.0")),
        .package(url: "https://github.com/groue/GRDB.swift", .upToNextMinor(from: "7.12.0")),
    ],
    targets: [
        .target(name: "AppCore", swiftSettings: swiftSettings),
        .target(
            name: "Inference",
            dependencies: [
                "AppCore",
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                // The library's vision models and their image processors (M7).
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
                // Config type used by the local tokenizer loader. The Hub client itself is never used.
                .product(name: "Hub", package: "swift-transformers"),
            ],
            swiftSettings: swiftSettings
        ),
        .target(name: "ModelCatalog", dependencies: ["AppCore"], swiftSettings: swiftSettings),
        .target(
            name: "Persistence",
            dependencies: ["AppCore", .product(name: "GRDB", package: "GRDB.swift")],
            swiftSettings: swiftSettings
        ),
        // The client for local MCP servers (docs/spec/mcp.md). No dependency of its own: the
        // official SDK is deliberately not used (docs/decisions.md, 0009).
        .target(name: "MCPClient", dependencies: ["AppCore"], swiftSettings: swiftSettings),
        // The tool session calls a server's tool through the permission gate, so it is the
        // one module besides the UI that uses the client.
        .target(
            name: "AgentTools",
            dependencies: ["AppCore", "Inference", "MCPClient"],
            swiftSettings: swiftSettings
        ),
        // The screenshot organizer (docs/spec/screenshot-organizer.md): classifying a
        // screenshot with a local vision model through the inference service, and filing it.
        // The app's Tasks window and the command-line tool both use it.
        .target(
            name: "ScreenshotOrganizer",
            dependencies: ["AppCore", "Inference", "ModelCatalog"],
            swiftSettings: swiftSettings
        ),
        // The command-line tool's commands (docs/spec/command-line.md). Its entry point,
        // which names the MLX engine, is electron/CLI/main.swift.
        .target(
            name: "LocalAgentCLI",
            dependencies: ["AppCore", "Inference", "ModelCatalog", "ScreenshotOrganizer"],
            swiftSettings: swiftSettings
        ),
        .target(
            name: "AppUI",
            dependencies: [
                "AppCore", "Inference", "ModelCatalog", "Persistence", "AgentTools", "MCPClient", "ScreenshotOrganizer",
            ],
            swiftSettings: swiftSettings
        ),
        // A scripted MCP server for the tests of the modules that use the client: a
        // transport with no process behind it, and a clock moved by hand.
        .target(
            name: "MCPTestSupport",
            dependencies: ["MCPClient"],
            path: "Tests/MCPTestSupport",
            swiftSettings: swiftSettings
        ),
        // Pictures drawn in memory for the tests of the modules that handle images, and ways
        // of looking at what was made of them.
        .target(
            name: "ImageTestSupport",
            dependencies: ["AppCore"],
            path: "Tests/ImageTestSupport",
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "AppCoreTests",
            dependencies: ["AppCore", "ImageTestSupport"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "InferenceTests",
            // MLX is named for the tests that run small fixture models against their
            // reference answers, and for the opt-in real-model tests. ModelCatalog is named
            // only for the opt-in vision test, which takes its model from the catalog.
            dependencies: ["Inference", "ModelCatalog", .product(name: "MLX", package: "mlx-swift")],
            // Small random Qwen4-Exp and Inkling 2 models with their reference
            // implementations' answers.
            resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings
        ),
        .testTarget(name: "ModelCatalogTests", dependencies: ["ModelCatalog"], swiftSettings: swiftSettings),
        .testTarget(
            name: "AgentToolsTests",
            // The tool loop is tested through the real inference service and the scripted
            // engine. ModelCatalog and MLX are named only for the opt-in real-model tests,
            // which take their models from the catalog and point MLX at its shaders.
            // Persistence is named for the skill tools' tests, which run against the real
            // skills folder store.
            dependencies: [
                "AgentTools", "Inference", "ModelCatalog", "MCPClient", "MCPTestSupport", "Persistence",
                .product(name: "MLX", package: "mlx-swift"),
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(name: "PersistenceTests", dependencies: ["Persistence"], swiftSettings: swiftSettings),
        .testTarget(
            name: "ScreenshotOrganizerTests",
            dependencies: ["ScreenshotOrganizer", "Inference", "ImageTestSupport"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "LocalAgentCLITests",
            dependencies: ["LocalAgentCLI", "ScreenshotOrganizer", "Inference", "ImageTestSupport"],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "MCPClientTests",
            dependencies: ["MCPClient"],
            // A small MCP server written as a shell script, for the tests that start a
            // real child process.
            resources: [.copy("Fixtures")],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "AppUITests",
            dependencies: ["AppUI", "ScreenshotOrganizer", "MCPTestSupport", "ImageTestSupport"],
            swiftSettings: swiftSettings
        ),
    ]
)
