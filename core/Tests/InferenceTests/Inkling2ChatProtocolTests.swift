import AppCore
import Foundation
import Testing

@testable import Inference

/// Replies as Inkling 2 writes them.
private enum Sample {
    static let thinking = "<|message_model|><|content_thinking|>The capital of France.<|end_message|>"
    static let answer = "<|message_model|><|content_text|>Paris.<|end_message|>"
    static let call =
        #"<|message_model|>get_weather<|content_invoke_tool_json|>{"name":"get_weather","args":{"city":"Paris","days":2}}<|end_message|>"#
}

@Suite struct Inkling2ResponseDecoderTests {
    typealias Piece = Inkling2ResponseDecoder.Piece

    /// What the decoder makes of `raw`, fed in chunks of `size` characters, with pieces of
    /// the same kind joined, so that the result can be compared whatever the chunking.
    private func decode(_ raw: String, chunk size: Int? = nil, tools: Set<String>? = nil) -> [Piece] {
        var decoder = Inkling2ResponseDecoder(declaredTools: tools)
        var pieces: [Piece] = []
        var rest = Substring(raw)
        while !rest.isEmpty {
            let chunk = rest.prefix(size ?? rest.count)
            rest = rest.dropFirst(chunk.count)
            pieces += decoder.consume(String(chunk))
        }
        pieces += decoder.finish()
        return pieces.reduce(into: []) { joined, piece in
            switch (joined.last, piece) {
            case (.thinking(let before), .thinking(let more)): joined[joined.count - 1] = .thinking(before + more)
            case (.text(let before), .text(let more)): joined[joined.count - 1] = .text(before + more)
            case (.loose(let before), .loose(let more)): joined[joined.count - 1] = .loose(before + more)
            default: joined.append(piece)
            }
        }
    }

    /// Calls with their identifiers set aside: every call gets a fresh one.
    private func comparable(_ pieces: [Piece]) -> [Piece] {
        pieces.map { piece in
            switch piece {
            case .toolCall(let call): .toolCall(ToolCall(id: "", name: call.name, arguments: call.arguments))
            case .rejectedToolCall(let rejection):
                .rejectedToolCall(RejectedToolCall(id: "", reason: rejection.reason, toolName: rejection.toolName))
            default: piece
            }
        }
    }

    @Test func separatesThinkingAnswerAndToolCall() {
        let pieces = comparable(decode(Sample.thinking + Sample.answer + Sample.call))

        #expect(
            pieces == [
                .thinking("The capital of France."),
                .text("Paris."),
                .toolCall(
                    ToolCall(id: "", name: "get_weather", arguments: ["city": .string("Paris"), "days": .int(2)])
                ),
            ]
        )
    }

    /// A marker cut in two by the stream is held until it is whole.
    @Test(arguments: [1, 2, 3, 5, 7, 16, 40])
    func doesNotDependOnHowTheTextIsCut(size: Int) {
        let raw = Sample.thinking + Sample.answer + Sample.call + "<|content_model_end_sampling|>"
        #expect(comparable(decode(raw, chunk: size)) == comparable(decode(raw)))
    }

    /// Text streams out while its message is still open, except what might be a marker.
    @Test func streamsContentAsItArrives() {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil)

        #expect(decoder.consume("<|message_model|><|content_text|>Par") == [.text("Par")])
        #expect(decoder.consume("is is <") == [.text("is is ")])
        #expect(decoder.consume("3 and <|end") == [.text("<3 and ")])
        #expect(decoder.consume("_message|>") == [])
        #expect(decoder.finish() == [])
    }

    @Test func treatsTheOtherTextContentKindsAsAnswer() {
        let raw =
            "<|message_model|><|content_tool_error|>No such tool.<|end_message|>"
            + "<|message_model|>run<|content_invoke_tool_text|>ls<|end_message|>"
        #expect(decode(raw) == [.text("No such tool.ls")])
    }

    /// A reply that ends mid-message yields what it had; one that ends inside a call says
    /// so.
    @Test func reportsWhatAnInterruptedReplyHad() {
        #expect(decode("<|message_model|><|content_thinking|>Let me th") == [.thinking("Let me th")])
        #expect(decode("<|message_model|><|content_text|>Par<|end") == [.text("Par<|end")])
        #expect(
            comparable(decode(#"<|message_model|>get_weather<|content_invoke_tool_json|>{"name":"get_wea"#))
                == [.rejectedToolCall(RejectedToolCall(id: "", reason: .incomplete, toolName: "get_weather"))]
        )
        #expect(decode("<|message_model|>") == [])
    }

    /// Text outside any message is not something the model writes. It is kept, apart.
    @Test(arguments: [1, 4, 100])
    func keepsLooseTextApart(size: Int) {
        #expect(decode("Paris.", chunk: size) == [.loose("Paris.")])
        #expect(decode("<think>Hm.</think>Paris.", chunk: size) == [.loose("<think>Hm.</think>Paris.")])
        #expect(
            decode("Well. " + Sample.answer + " Yes.", chunk: size) == [
                .loose("Well. "), .text("Paris."), .loose(" Yes."),
            ]
        )
        // A header is only dropped when content follows it.
        #expect(decode("<|message_model|>stray<|end_message|>", chunk: size) == [.loose("stray")])
        #expect(decode("<|message_model|>stray", chunk: size) == [.loose("stray")])
    }

    /// The model's other special tokens are not its to write. If it writes one anyway, the
    /// marker is taken out like the rest, and the text around it is kept.
    @Test(arguments: [1, 4, 100])
    func takesOutMarkersTheModelShouldNotWrite(size: Int) {
        let raw =
            "<|begin_of_text|><|message_model|><|content_text|>One.<|message_user|>you<|content_text|>Two."
            + "<|content_xml|>Three.<|endoftext|>Four.<|message_tool|>f<|content_image|>Five.<|message_system|>"
        #expect(decode(raw, chunk: size) == [.text("One.Two.Three."), .loose("Four."), .text("Five.")])
    }

    /// The header of one message is not taken for the name of a later call.
    @Test func doesNotCarryAHeaderOverToALaterCall() {
        let raw =
            "<|message_model|>get_weather<|content_invoke_tool_json|>{}<|end_message|>"
            + "<|content_invoke_tool_json|>{}<|end_message|>"
        let pieces = comparable(decode(raw))
        #expect(
            pieces == [
                .toolCall(ToolCall(id: "", name: "get_weather", arguments: [:])),
                .rejectedToolCall(RejectedToolCall(id: "", reason: .missingName, toolName: nil)),
            ]
        )
    }

    @Test func refusesCallsItCannotUse() {
        func rejection(_ json: String, header: String = "", tools: Set<String>? = nil) -> [Piece] {
            comparable(
                decode("<|message_model|>\(header)<|content_invoke_tool_json|>\(json)<|end_message|>", tools: tools)
            )
        }
        func rejected(_ reason: RejectedToolCall.Reason, _ name: String? = nil) -> [Piece] {
            [.rejectedToolCall(RejectedToolCall(id: "", reason: reason, toolName: name))]
        }

        #expect(
            rejection(#"{"name":"get_weather","args":"#, header: "get_weather") == rejected(.malformed, "get_weather")
        )
        #expect(rejection(#"{"name":"get_weather","args":[1]}"#) == rejected(.malformed))
        #expect(rejection(#"{"args":{}}"#) == rejected(.missingName))
        #expect(rejection(#"{"name":" ","args":{}}"#) == rejected(.missingName))
        #expect(rejection(#"{"name":"rm","args":{}}"#, tools: ["get_weather"]) == rejected(.unknownTool, "rm"))
    }

    /// A call's name is the one in its JSON, or else the one in its header, and a call
    /// without arguments has none.
    @Test func readsACallsNameAndArguments() {
        let named = comparable(
            decode("<|message_model|> list_files <|content_invoke_tool_json|>{}<|end_message|>", tools: ["list_files"])
        )
        #expect(named == [.toolCall(ToolCall(id: "", name: "list_files", arguments: [:]))])

        let nested = comparable(
            decode(#"<|content_invoke_tool_json|>{"name":"f","args":{"a":{"b":[1,null,true,1.5]}}}<|end_message|>"#)
        )
        #expect(
            nested == [
                .toolCall(
                    ToolCall(
                        id: "",
                        name: "f",
                        arguments: ["a": .object(["b": .array([.int(1), .null, .bool(true), .double(1.5)])])]
                    )
                )
            ]
        )
    }
}

@Suite struct Inkling2ResponseTranslatorTests {
    typealias Event = Inkling2ResponseTranslator.Event

    private func text(_ events: [Event]) -> String {
        events.reduce(into: "") { text, event in
            if case .text(let part) = event { text += part }
        }
    }

    /// Thinking comes out in the tags the rest of the app splits on.
    @Test func wrapsThinkingInTags() {
        var translator = Inkling2ResponseTranslator(declaredTools: nil)
        var events = translator.consume("<|message_model|><|content_thinking|>The capital")
        events += translator.consume(" of France.<|end_message|><|message_model|><|content_text|>Paris.")
        events += translator.consume("<|end_message|>")
        events += translator.finish()

        #expect(text(events) == "<think>The capital of France.</think>Paris.")
        let split = ThinkingSplitter.split(text(events))
        #expect(split.thinking == "The capital of France.")
        #expect(split.text == "Paris.")
    }

    @Test func reportsCallsAndRefusalsInOrder() {
        var translator = Inkling2ResponseTranslator(declaredTools: ["get_weather"])
        let rm = #"<|message_model|>rm<|content_invoke_tool_json|>{"name":"rm","args":{}}<|end_message|>"#
        let events = translator.consume(Sample.thinking + Sample.call + rm) + translator.finish()

        #expect(events.count == 5)
        #expect(Array(events.prefix(3)) == [.text("<think>"), .text("The capital of France."), .text("</think>")])
        guard case .toolCall(let call) = events[3], case .rejectedToolCall(let rejection) = events[4] else {
            Issue.record("expected a call and a refusal, got \(events)")
            return
        }
        #expect(call.name == "get_weather")
        #expect(call.arguments == ["city": .string("Paris"), "days": .int(2)])
        #expect(rejection.reason == .unknownTool)
        #expect(rejection.toolName == "rm")
    }

    /// A reply cut off while thinking leaves its tag open, which the splitter reads as
    /// thinking.
    @Test func leavesAnInterruptedThoughtOpen() {
        var translator = Inkling2ResponseTranslator(declaredTools: nil)
        let events = translator.consume("<|message_model|><|content_thinking|>Let me") + translator.finish()

        #expect(text(events) == "<think>Let me")
        #expect(ThinkingSplitter.split(text(events)).thinking == "Let me")
    }

    @Test func passesLooseTextThrough() {
        var translator = Inkling2ResponseTranslator(declaredTools: nil)
        #expect(translator.consume("Paris.") + translator.finish() == [.text("Paris.")])
    }
}

/// A call is reported while the model writes it, so that the chat can show it at once.
@Suite struct Inkling2CallDraftTests {
    typealias Piece = Inkling2ResponseDecoder.Piece

    private func draft(_ name: String, _ arguments: [String: JSONValue] = [:]) -> Piece {
        .toolCallDraft(ToolCallDraft(name: name, arguments: arguments))
    }

    /// The pieces with each call's identifier set aside: every call gets a fresh one.
    private func comparable(_ pieces: [Piece]) -> [Piece] {
        pieces.map { piece in
            guard case .toolCall(let call) = piece else { return piece }
            return .toolCall(ToolCall(id: "", name: call.name, arguments: call.arguments))
        }
    }

    @Test func reportsACallFromTheMomentItStartsAndAsItGrows() {
        var decoder = Inkling2ResponseDecoder(declaredTools: ["generate_image"], reportsDrafts: true)

        #expect(
            decoder.consume("<|message_model|><|content_text|>Here it is.<|end_message|>") == [.text("Here it is.")]
        )
        #expect(decoder.consume("<|message_model|>generate_image") == [])
        // The header has named the tool: the call is shown before any of its JSON.
        #expect(decoder.consume("<|content_invoke_tool_json|>") == [draft("generate_image")])
        #expect(decoder.consume(#"{"name":"generate_image","args":{"#) == [])
        #expect(
            decoder.consume(#""prompt":"A red"#) == [draft("generate_image", ["prompt": "A red"])]
        )
        #expect(decoder.consume(" kite") == [draft("generate_image", ["prompt": "A red kite"])])
        // What changes nothing that is shown is not reported again.
        #expect(decoder.consume(#"","#) == [])
        #expect(
            decoder.consume(#""shape":"land"#)
                == [draft("generate_image", ["prompt": "A red kite", "shape": "land"])]
        )
        // The start of the marker that ends the call is not taken for JSON.
        #expect(
            decoder.consume(#"scape"}}<|end_mes"#)
                == [draft("generate_image", ["prompt": "A red kite", "shape": "landscape"])]
        )
        #expect(
            comparable(decoder.consume("sage|><|content_model_end_sampling|>")) == [
                .toolCall(
                    ToolCall(id: "", name: "generate_image", arguments: ["prompt": "A red kite", "shape": "landscape"])
                )
            ]
        )
        #expect(decoder.finish() == [])
    }

    /// However the text is cut, the same call is made, and every draft of it is a
    /// beginning of the call: its strings begin the call's, and what else it has is the
    /// call's. Written a character at a time, as a model writes, the last draft is the call.
    @Test(arguments: [1, 2, 3, 7, 16])
    func theCallIsTheSameHoweverTheTextIsCut(size: Int) throws {
        let raw = Sample.thinking + Sample.answer + Sample.call + "<|content_model_end_sampling|>"
        var decoder = Inkling2ResponseDecoder(declaredTools: nil, reportsDrafts: true)
        var pieces: [Piece] = []
        var rest = Substring(raw)
        while !rest.isEmpty {
            let chunk = rest.prefix(size)
            rest = rest.dropFirst(chunk.count)
            pieces += decoder.consume(String(chunk))
        }
        pieces += decoder.finish()

        var plain = Inkling2ResponseDecoder(declaredTools: nil)
        let whole = plain.consume(raw) + plain.finish()
        let calls = comparable(pieces).filter { if case .toolCall = $0 { true } else { false } }
        #expect(calls == comparable(whole).filter { if case .toolCall = $0 { true } else { false } })

        let drafts = pieces.compactMap { piece -> ToolCallDraft? in
            if case .toolCallDraft(let draft) = piece { draft } else { nil }
        }
        let arguments: [String: JSONValue] = ["city": "Paris", "days": 2]
        #expect(drafts.first == ToolCallDraft(name: "get_weather"))
        for draft in drafts {
            #expect(draft.name == "get_weather")
            for (key, value) in draft.arguments {
                if case .string(let written) = value, case .string(let whole)? = arguments[key] {
                    #expect(whole.hasPrefix(written))
                } else {
                    #expect(value == arguments[key])
                }
            }
        }
        if size == 1 { #expect(drafts.last?.arguments == arguments) }
        // Drafts come only between the start of the call and the call.
        let firstDraft = try #require(pieces.firstIndex { if case .toolCallDraft = $0 { true } else { false } })
        let call = try #require(pieces.firstIndex { if case .toolCall = $0 { true } else { false } })
        #expect(firstDraft < call)
        #expect(!pieces[call...].contains { if case .toolCallDraft = $0 { true } else { false } })
    }

    /// Each call of a reply has drafts of its own, also when it begins as the last one ended.
    @Test func everyCallHasDraftsOfItsOwn() {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil, reportsDrafts: true)
        let start = "<|message_model|>list_files<|content_invoke_tool_json|>"

        #expect(decoder.consume(start) == [draft("list_files")])
        #expect(comparable(decoder.consume("{}<|end_message|>")) == [.toolCall(ToolCall(id: "", name: "list_files"))])
        #expect(decoder.consume(start) == [draft("list_files")])
    }

    /// The name comes from the message's header, which the model writes first. A call
    /// without one is shown once it is complete, as before.
    @Test func aCallWithoutAHeaderIsNotShownUntilItIsComplete() {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil, reportsDrafts: true)

        #expect(decoder.consume(#"<|content_invoke_tool_json|>{"name":"f","args":{"a":"b"#) == [])
        #expect(
            comparable(decoder.consume(#""}}<|end_message|>"#)) == [
                .toolCall(ToolCall(id: "", name: "f", arguments: ["a": "b"]))
            ]
        )
    }

    /// A reply that ends inside a call says the call was incomplete, as without drafts.
    @Test func aReplyCutOffInsideACallEndsItsDrafts() {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil, reportsDrafts: true)

        #expect(
            decoder.consume(#"<|message_model|>f<|content_invoke_tool_json|>{"args":{"a":"b"#) == [
                draft("f", ["a": "b"])
            ]
        )
        let ending = decoder.finish()
        #expect(ending.count == 1)
        guard case .rejectedToolCall(let rejection) = ending.first else {
            Issue.record("expected a refusal, got \(ending)")
            return
        }
        #expect(rejection.reason == .incomplete)
        #expect(rejection.toolName == "f")
    }

    /// Without `reportsDrafts`, as the history is read, a call is only ever reported whole.
    @Test func withoutDraftsACallIsOnlyReportedWhole() {
        var decoder = Inkling2ResponseDecoder(declaredTools: nil)
        #expect(decoder.consume(#"<|message_model|>f<|content_invoke_tool_json|>{"args":{"a":"b"#) == [])
    }

    /// The translator hands drafts on, and closes the thinking before the first of them.
    @Test func theTranslatorHandsDraftsOn() {
        var translator = Inkling2ResponseTranslator(declaredTools: nil, reportsDrafts: true)
        let events = translator.consume(
            #"<|message_model|><|content_thinking|>Hm.<|end_message|><|message_model|>f<|content_invoke_tool_json|>{"args":{"a":"b"#
        )
        let tag = Inkling2ResponseTranslator.thinkingTag
        #expect(
            events == [
                .text(tag.open), .text("Hm."), .text(tag.close),
                .toolCallDraft(ToolCallDraft(name: "f", arguments: ["a": "b"])),
            ]
        )
    }
}

@Suite struct Inkling2ReplyTests {
    /// As the model wrote it: every part is kept exactly, so that the chat template
    /// renders the tokens the model produced.
    @Test func takesApartAReplyAsTheModelWroteIt() {
        let reply = Inkling2Reply(
            parsing: "<|message_model|><|content_thinking|> Hm. \n<|end_message|>" + Sample.answer + Sample.call
        )

        #expect(reply.reasoning == " Hm. \n")
        #expect(reply.text == "Paris.")
        #expect(reply.toolCalls.map(\.name) == ["get_weather"])
        #expect(reply.toolCalls.first?.arguments == ["city": .string("Paris"), "days": .int(2)])
    }

    /// As the engine reported it, with thinking in tags, and as the app's history has it.
    @Test func takesApartTheOtherFormsOfAReply() {
        let tagged = Inkling2Reply(parsing: "<think>The capital of France.</think>Paris.")
        #expect(tagged.reasoning == "The capital of France.")
        #expect(tagged.text == "Paris.")
        #expect(tagged.toolCalls.isEmpty)

        let plain = Inkling2Reply(parsing: "Paris.")
        #expect(plain.reasoning.isEmpty)
        #expect(plain.text == "Paris.")

        #expect(Inkling2Reply(parsing: "") == Inkling2Reply(parsing: "<|message_model|>"))
    }

    /// A call the model got wrong is not shown to it again as a call.
    @Test func leavesOutCallsThatCouldNotBeRead() {
        let reply = Inkling2Reply(
            parsing: Sample.answer + "<|message_model|>f<|content_invoke_tool_json|>{oops<|end_message|>"
        )
        #expect(reply.text == "Paris.")
        #expect(reply.toolCalls.isEmpty)
    }
}

@Suite struct Inkling2CheckpointTests {
    @Test(arguments: [
        ("model.layers.0.mlp.experts.w13.global_scale", true, true),
        ("model.embed.weight", true, true),
        ("lm_head.scales", true, true),
        // The tower is kept by a model that has one, and dropped by one that has not.
        ("vision_tower.backbone.layers.0.self_attn.q_proj.weight", true, false),
        ("vision_tower.proj_in.weight", true, false),
        // The draft head never.
        ("mtp.blocks.0.weight", false, false),
    ])
    func saysWhichTensorsAreKeptInMemory(key: String, withTower: Bool, withoutTower: Bool) {
        #expect(Inkling2Checkpoint.isLoaded(key, hasVisionTower: true) == withTower)
        #expect(Inkling2Checkpoint.isLoaded(key, hasVisionTower: false) == withoutTower)
    }

    private func model(type: String? = "inkling2_loop", directory: URL?) -> ModelDescriptor {
        ModelDescriptor(
            ref: ModelRef(sourceFolder: "/models", repoID: "org/model", revision: ""),
            directory: directory,
            format: .mlx,
            availability: .available,
            sizeOnDisk: 1000,
            modelType: type
        )
    }

    /// The language model and the vision tower are counted; the draft head, a file the
    /// index does not name, is not. A checkpoint whose config describes no tower keeps
    /// none, whatever its weight files hold.
    @Test func addsUpTheTensorsThatAreKept() throws {
        let directory = try SafetensorsFixture.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func tensor(_ name: String, bytes: Int) -> SafetensorsFixture.Tensor {
            .init(name: name, dtype: "F32", shape: [bytes / 4], bytes: Array(repeating: 0, count: bytes))
        }
        try SafetensorsFixture.file([
            tensor("model.embed.weight", bytes: 400),
            tensor("lm_head.weight", bytes: 240),
            tensor("vision_tower.proj_in.weight", bytes: 80),
        ]).write(to: directory.appending(path: "model-00001-of-00001.safetensors"))
        try SafetensorsFixture.file([tensor("mtp.blocks.0.weight", bytes: 8000)])
            .write(to: directory.appending(path: "mtp.safetensors"))
        try JSONSerialization.data(withJSONObject: [
            "weight_map": ["model.embed.weight": "model-00001-of-00001.safetensors"]
        ]).write(to: directory.appending(path: "model.safetensors.index.json"))

        // No config at all, one that cannot be read, and one without a tower.
        let config = directory.appending(path: "config.json")
        #expect(!Inkling2Checkpoint.hasVisionTower(in: directory))
        #expect(Inkling2Checkpoint.bytesInMemory(of: model(directory: directory)) == 640)
        try Data("{".utf8).write(to: config)
        #expect(!Inkling2Checkpoint.hasVisionTower(in: directory))
        try Data(#"{"model_type": "inkling2_loop", "vision_config": null}"#.utf8).write(to: config)
        #expect(!Inkling2Checkpoint.hasVisionTower(in: directory))
        #expect(Inkling2Checkpoint.bytesInMemory(of: model(directory: directory)) == 640)
        #expect(MLXSupport.memoryBytes(of: model(directory: directory)) == 640)

        // With a tower, as the released checkpoints are: described, and in the weights.
        let vision = #"{"hidden_size": 1024, "num_hidden_layers": 23, "num_attention_heads": 16}"#
        try Data(#"{"model_type": "inkling2_loop", "vision_config": \#(vision)}"#.utf8).write(to: config)
        #expect(Inkling2Checkpoint.hasVisionTower(in: directory))
        #expect(Inkling2Checkpoint.bytesInMemory(of: model(directory: directory)) == 720)
        #expect(MLXSupport.memoryBytes(of: model(directory: directory)) == 720)

        #expect(Inkling2Checkpoint.bytesInMemory(of: model(type: "llama", directory: directory)) == nil)
        #expect(Inkling2Checkpoint.bytesInMemory(of: model(directory: nil)) == nil)
        #expect(MLXSupport.memoryBytes(of: model(type: "llama", directory: directory)) == nil)
    }

    @Test func isAnArchitectureTheAppImplements() async {
        #expect(await MLXSupport.isArchitectureSupported("inkling2_loop"))
        // The larger, unlooped Inkling 2 is not implemented.
        #expect(await MLXSupport.isArchitectureSupported("inkling2") == false)
    }
}
