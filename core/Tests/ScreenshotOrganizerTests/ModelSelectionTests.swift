import AppCore
import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Choosing the model that classifies")
struct ModelSelectionTests {
    static let inkling = Models.vision("mlx-community/Inkling-2-Mini")
    static let qwen = Models.vision("mlx-community/Qwen4-35B")
    static let text = Models.text("mlx-community/Gemma-3-12B")

    private func failure(_ wanted: String?, _ models: [ModelDescriptor]) -> String? {
        do {
            _ = try ModelSelection.choose(wanted, from: models)
            return nil
        } catch {
            return error.message
        }
    }

    @Test("Only an available chat model that takes images can classify")
    func eligible() {
        var unavailable = Models.vision("org/broken")
        unavailable.availability = .unavailable(reason: "Its files are incomplete.")
        var completionOnly = Models.vision("org/base")
        completionOnly.hasChatTemplate = false

        let models = [Self.inkling, Self.text, unavailable, completionOnly, Self.qwen]
        #expect(ModelSelection.eligible(models) == [Self.inkling, Self.qwen])
    }

    @Test("A model is named by its repository or by the part after the organization, in any letter case")
    func named() throws {
        let models = [Self.text, Self.inkling, Self.qwen]
        #expect(try ModelSelection.choose("mlx-community/Qwen4-35B", from: models) == Self.qwen)
        #expect(try ModelSelection.choose("MLX-COMMUNITY/qwen4-35b", from: models) == Self.qwen)
        #expect(try ModelSelection.choose("inkling-2-mini", from: models) == Self.inkling)
    }

    @Test("With no name, the one model that takes images is used")
    func onlyOne() throws {
        #expect(try ModelSelection.choose(nil, from: [Self.text, Self.inkling]) == Self.inkling)
        #expect(try ModelSelection.choose("", from: [Self.inkling]) == Self.inkling)
    }

    @Test("With no name and several models that take images, one has to be chosen")
    func severalAndNoName() {
        #expect(
            failure(nil, [Self.inkling, Self.qwen, Self.text])
                == "Choose a model in the Tasks window, or with --model. Installed models that take images: "
                + "mlx-community/Inkling-2-Mini, mlx-community/Qwen4-35B."
        )
    }

    @Test("With no model that takes images, there is nothing to choose")
    func none() {
        let expected = "No installed model takes images. docs/adding-a-model.md says how to add one."
        #expect(failure(nil, [Self.text]) == expected)
        #expect(failure(nil, []) == expected)
        #expect(failure("org/missing", []) == "org/missing is not installed. " + expected)
    }

    @Test("A model that is not installed, cannot be used, takes no images or has no chat template is refused, and why")
    func refused() {
        var unavailable = Models.vision("org/broken")
        unavailable.availability = .unavailable(reason: "Its files are incomplete.")
        var completionOnly = Models.vision("org/base")
        completionOnly.hasChatTemplate = false
        let models = [Self.inkling, Self.text, unavailable, completionOnly]
        let listed = "Installed models that take images: mlx-community/Inkling-2-Mini."

        #expect(failure("org/missing", models) == "org/missing is not installed. \(listed)")
        #expect(failure("org/broken", models) == "org/broken cannot be used: Its files are incomplete. \(listed)")
        #expect(failure("Gemma-3-12B", models) == "mlx-community/Gemma-3-12B cannot take images. \(listed)")
        #expect(failure("org/base", models) == "org/base has no chat template, so it cannot be asked. \(listed)")
    }

    @Test("Of two models with one name, the one that can classify is taken")
    func sameShortName() throws {
        let other = Models.text("someone/Inkling-2-Mini")
        #expect(try ModelSelection.choose("Inkling-2-Mini", from: [other, Self.inkling]) == Self.inkling)
    }
}
