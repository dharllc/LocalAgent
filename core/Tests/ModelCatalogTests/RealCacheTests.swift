import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Opt-in: scans the real Hugging Face cache on this machine. Skipped unless
/// `LOCALAGENT_MODEL_TESTS=1` (`make test-model`). It requires no particular model: it checks
/// what must hold for any cache, and prints a content-free summary to read by eye.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LOCALAGENT_MODEL_TESTS"] == "1"))
struct RealCacheTests {
    @Test func scansTheRealCache() throws {
        let folders = ModelFolders.defaults()
        let started = ContinuousClock.now
        let models = ModelScanner().scan(folders: folders)
        let elapsed = ContinuousClock.now - started

        print("Scanned \(folders.map(\.path)) in \(elapsed): \(models.count) models")
        for model in models {
            let fields = [
                model.displayName,
                "format=\(model.format.rawValue)",
                "available=\(model.availability.isAvailable)",
                "reason=\(model.availability.unavailableReason ?? "-")",
                "revision=\(model.ref.revision.prefix(8))",
                "quantization=\(model.quantizationLabel ?? "-")",
                "size=\(model.sizeOnDisk)",
                "chatTemplate=\(model.hasChatTemplate)",
                "tools=\(model.supportsTools)",
                "context=\(model.contextLength.map(String.init) ?? "-")",
                "modelType=\(model.modelType ?? "-")",
                "generationDefaults=\(model.generationDefaults.isEmpty ? "-" : "\(model.generationDefaults)")",
            ]
            print("  " + fields.joined(separator: "  "))
        }

        #expect(models == ModelScanner.sorted(models))
        #expect(Set(models.map(\.id)).count == models.count)
        for model in models {
            #expect(model.ref.sourceFolder == folders[0].path)
            #expect(!model.ref.repoID.isEmpty)
            #expect(model.sizeOnDisk >= 0)
            if model.availability.isAvailable {
                #expect(model.format == .mlx || model.format == .safetensors)
                #expect(model.modelType != nil)
                #expect(model.sizeOnDisk > 0)
                let directory = try #require(model.directory)
                #expect(FileManager.default.fileExists(atPath: directory.appending(path: "config.json").path))
            } else {
                #expect(model.availability.unavailableReason?.isEmpty == false)
            }
            #expect((model.directory == nil) == model.ref.revision.isEmpty)
            // A model cannot use tools without a chat template to describe them.
            #expect(!model.supportsTools || model.hasChatTemplate)
        }
    }

    /// Tool support as read from the templates of the models the tool sessions were
    /// developed against. Each is checked only if it is in the cache.
    @Test func knowsWhichOfTheDevelopmentModelsCanUseTools() {
        let models = ModelScanner().scan(folders: ModelFolders.defaults())
        let expected = [
            // Its template is in `chat_template.jinja` and begins `{%- if tools %}`.
            "mlx-community/Qwen3-4B-Instruct-2507-4bit": true,
            // The same family's template, in `tokenizer_config.json`.
            "mlx-community/Qwen3-0.6B-4bit": true,
            // Renders the tool calls of earlier turns, but never reads the tools.
            "mlx-community/DeepSeek-Prover-V2-7B-8bit": false,
        ]
        for model in models {
            guard let supportsTools = expected[model.ref.repoID] else { continue }
            #expect(model.supportsTools == supportsTools, "\(model.ref.repoID)")
            #expect(model.hasChatTemplate)
        }
    }
}
