import AppCore
import Foundation
import Testing

@Suite struct SystemPromptTests {
    static let defaultPrompt = "Answer briefly."
    static let modelPrompt = "You are a careful prover."
    static let chatPrompt = "Reply in French."

    // MARK: One layer

    @Test func aLayerInheritsWhenItsTextIsBlankAndItIsNotOff() {
        #expect(SystemPromptOverride().isInherited)
        #expect(SystemPromptOverride(text: "").isInherited)
        #expect(SystemPromptOverride(text: "  \n\t ").isInherited)
        #expect(!SystemPromptOverride(text: "Be brief.").isInherited)
        #expect(!SystemPromptOverride(text: "", isOff: true).isInherited)
        #expect(!SystemPromptOverride(text: "Be brief.", isOff: true).isInherited)
    }

    // MARK: Resolving

    @Test func withNothingSetThereIsNoSystemPrompt() {
        let resolved = SystemPromptLayers().resolved()
        #expect(resolved == ResolvedSystemPrompt(text: "", source: .appDefaults))
    }

    @Test func eachLayerWinsOverTheOnesBeforeIt() {
        var layers = SystemPromptLayers(userDefault: Self.defaultPrompt)
        #expect(layers.resolved() == ResolvedSystemPrompt(text: Self.defaultPrompt, source: .userDefaults))

        layers.perModel = SystemPromptOverride(text: Self.modelPrompt)
        #expect(layers.resolved() == ResolvedSystemPrompt(text: Self.modelPrompt, source: .perModel))

        layers.perChat = SystemPromptOverride(text: Self.chatPrompt)
        #expect(layers.resolved() == ResolvedSystemPrompt(text: Self.chatPrompt, source: .perChat))
    }

    /// An empty per-chat prompt means "inherit", and so does a blank one.
    @Test func aBlankLayerInherits() {
        var layers = SystemPromptLayers(
            userDefault: Self.defaultPrompt,
            perModel: SystemPromptOverride(text: Self.modelPrompt),
            perChat: SystemPromptOverride(text: "   ")
        )
        #expect(layers.resolved().text == Self.modelPrompt)
        #expect(layers.resolved().source == .perModel)

        layers.perModel = SystemPromptOverride(text: "\n")
        #expect(layers.resolved() == ResolvedSystemPrompt(text: Self.defaultPrompt, source: .userDefaults))

        layers.userDefault = " "
        #expect(layers.resolved() == ResolvedSystemPrompt(text: "", source: .appDefaults))
    }

    /// How a chat says "no system prompt here even though the model has a default".
    @Test func aLayerThatIsOffMeansNoPromptWhateverCameBefore() {
        var layers = SystemPromptLayers(
            userDefault: Self.defaultPrompt,
            perModel: SystemPromptOverride(text: Self.modelPrompt),
            perChat: SystemPromptOverride(isOff: true)
        )
        #expect(layers.resolved() == ResolvedSystemPrompt(text: "", source: .perChat))

        // Off wins over the layer's own text, which is kept for when it is turned back on.
        layers.perChat = SystemPromptOverride(text: Self.chatPrompt, isOff: true)
        #expect(layers.resolved() == ResolvedSystemPrompt(text: "", source: .perChat))
        #expect(layers.perChat.text == Self.chatPrompt)

        // A model can be off, and a chat can still bring a prompt back.
        layers.perModel.isOff = true
        layers.perChat = SystemPromptOverride()
        #expect(layers.resolved() == ResolvedSystemPrompt(text: "", source: .perModel))
        layers.perChat = SystemPromptOverride(text: Self.chatPrompt)
        #expect(layers.resolved() == ResolvedSystemPrompt(text: Self.chatPrompt, source: .perChat))
    }

    @Test func resolvingThroughALayerIgnoresTheLaterOnes() {
        let layers = SystemPromptLayers(
            userDefault: Self.defaultPrompt,
            perModel: SystemPromptOverride(text: Self.modelPrompt),
            perChat: SystemPromptOverride(text: Self.chatPrompt)
        )
        #expect(layers.resolved(through: .perChat).text == Self.chatPrompt)
        #expect(layers.resolved(through: .perModel).text == Self.modelPrompt)
        // Models ship no system prompt of their own, so their layer adds nothing.
        #expect(layers.resolved(through: .modelDefaults).text == Self.defaultPrompt)
        #expect(layers.resolved(through: .userDefaults).text == Self.defaultPrompt)
        #expect(layers.resolved(through: .appDefaults) == ResolvedSystemPrompt(text: "", source: .appDefaults))
    }

    /// The prompt is used as typed: only a blank one is treated specially.
    @Test func thePromptIsNotTrimmed() {
        let layers = SystemPromptLayers(perChat: SystemPromptOverride(text: "  Be brief.\n"))
        #expect(layers.resolved().text == "  Be brief.\n")
    }

    // MARK: The subscript

    @Test func theSubscriptReadsAndWritesTheLayersThatHaveAPrompt() {
        var layers = SystemPromptLayers()
        layers[.userDefaults] = SystemPromptOverride(text: Self.defaultPrompt)
        layers[.perModel] = SystemPromptOverride(text: Self.modelPrompt, isOff: true)
        layers[.perChat] = SystemPromptOverride(text: Self.chatPrompt)

        #expect(layers.userDefault == Self.defaultPrompt)
        #expect(layers[.userDefaults] == SystemPromptOverride(text: Self.defaultPrompt))
        #expect(layers[.perModel] == SystemPromptOverride(text: Self.modelPrompt, isOff: true))
        #expect(layers[.perChat] == SystemPromptOverride(text: Self.chatPrompt))
    }

    /// The user's default is a plain prompt: "off" has no meaning there and is dropped.
    @Test func theUserDefaultCannotBeOff() {
        var layers = SystemPromptLayers()
        layers[.userDefaults] = SystemPromptOverride(text: Self.defaultPrompt, isOff: true)
        #expect(layers[.userDefaults] == SystemPromptOverride(text: Self.defaultPrompt))
        #expect(layers.resolved().text == Self.defaultPrompt)
    }

    @Test(arguments: [GenerationSettingsLayer.appDefaults, .modelDefaults])
    func layersWithNoPromptOfTheirOwnReadAsInheritingAndIgnoreWrites(layer: GenerationSettingsLayer) {
        var layers = SystemPromptLayers(userDefault: Self.defaultPrompt)
        layers[layer] = SystemPromptOverride(text: Self.chatPrompt, isOff: true)
        #expect(layers == SystemPromptLayers(userDefault: Self.defaultPrompt))
        #expect(layers[layer].isInherited)
    }

    // MARK: A chat's layer

    @Test func aChatExposesItsPromptAsALayer() throws {
        var chat = Chat(systemPrompt: Self.chatPrompt)
        #expect(!chat.systemPromptOff)
        #expect(chat.systemPromptOverride == SystemPromptOverride(text: Self.chatPrompt))

        chat.systemPromptOverride = SystemPromptOverride(text: "Other", isOff: true)
        #expect(chat.systemPrompt == "Other")
        #expect(chat.systemPromptOff)
        #expect(try roundTrip(chat) == chat)

        #expect(Chat().systemPromptOverride.isInherited)
        #expect(Chat(systemPromptOff: true).systemPromptOverride == SystemPromptOverride(isOff: true))
    }
}

@Suite struct ModelSettingsTests {
    @Test func emptyByDefault() {
        let settings = ModelSettings()
        #expect(settings.generation.isEmpty)
        #expect(settings.systemPrompt.isEmpty)
        #expect(!settings.systemPromptOff)
        #expect(settings.isEmpty)
        #expect(settings.systemPromptOverride.isInherited)
    }

    @Test func anythingSavedMakesItNonEmpty() {
        #expect(!ModelSettings(generation: GenerationSettingsOverrides(temperature: 0.2)).isEmpty)
        #expect(!ModelSettings(systemPrompt: "Be brief.").isEmpty)
        #expect(!ModelSettings(systemPromptOff: true).isEmpty)
        // A blank prompt inherits, so there is nothing to keep.
        #expect(ModelSettings(systemPrompt: "  \n").isEmpty)

        var off = ModelSettings()
        off.generation.maxTokens = .off
        #expect(!off.isEmpty)
    }

    @Test func theSystemPromptIsALayer() {
        var settings = ModelSettings(systemPrompt: "Be brief.")
        #expect(settings.systemPromptOverride == SystemPromptOverride(text: "Be brief."))
        settings.systemPromptOverride = SystemPromptOverride(text: "Other", isOff: true)
        #expect(settings.systemPrompt == "Other")
        #expect(settings.systemPromptOff)
    }

    @Test func codableRoundTripPreservesEveryField() throws {
        var settings = ModelSettings(
            generation: GenerationSettingsOverrides(temperature: 0.3, maxTokens: 1024),
            systemPrompt: "Be brief.",
            systemPromptOff: true
        )
        settings.generation.seed = .off
        #expect(try roundTrip(settings) == settings)
        #expect(try roundTrip(ModelSettings()) == ModelSettings())

        let object = try jsonObject(settings)
        #expect(Set(object.keys) == ["generation", "systemPrompt", "systemPromptOff"])
    }

    /// Every key is optional when reading.
    @Test func missingKeysDecodeAsNothingSaved() throws {
        #expect(try decode(ModelSettings.self, from: "{}") == ModelSettings())
        #expect(
            try decode(ModelSettings.self, from: #"{"generation":{"maxTokens":256}}"#)
                == ModelSettings(generation: GenerationSettingsOverrides(maxTokens: 256))
        )
        #expect(
            try decode(ModelSettings.self, from: #"{"systemPrompt":"Be brief."}"#)
                == ModelSettings(systemPrompt: "Be brief.")
        )
        #expect(
            try decode(ModelSettings.self, from: #"{"systemPromptOff":true}"#) == ModelSettings(systemPromptOff: true)
        )
    }
}
