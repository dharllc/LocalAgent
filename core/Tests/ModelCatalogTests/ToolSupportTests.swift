import AppCore
import Foundation
import Testing

@testable import ModelCatalog

/// Whether a model can use tools, told from its chat template. See docs/spec/models.md,
/// "Tool support".
@Suite struct ChatTemplateTests {
    /// The shape of the tool-capable templates in practice (this is how Qwen's begins).
    static let withTools = """
        {%- if tools %}
            {{- '<|im_start|>system\\n' }}
            {{- "# Tools\\n\\nYou may call one or more functions.\\n<tools>" }}
            {%- for tool in tools %}
                {{- "\\n" }}
                {{- tool | tojson }}
            {%- endfor %}
        {%- endif %}
        {%- for message in messages %}{{- message.content }}{%- endfor %}
        """

    /// The shape of the first test model's template: it renders the tool calls of earlier
    /// turns and tool results, and is never told which tools exist.
    static let withoutTools = """
        {%- for message in messages %}
        {%- if message['role'] == 'assistant' and message['tool_calls'] is defined %}
        {%- for tool in message['tool_calls'] %}{{ tool['function']['name'] }}{%- endfor %}
        {%- endif %}
        {%- if message['role'] == 'tool' %}{{ '<tool_output>' + message['content'] }}{%- endif %}
        {%- endfor %}
        """

    @Test func aTemplateThatReadsTheToolsVariableSupportsTools() {
        #expect(ChatTemplate.referencesTools(Self.withTools))
        #expect(ChatTemplate.referencesTools("{% if tools %}x{% endif %}"))
        #expect(ChatTemplate.referencesTools("{{ tools | tojson }}"))
        #expect(ChatTemplate.referencesTools("{%- for t in tools -%}{{ t.name }}{%- endfor -%}"))
        #expect(ChatTemplate.referencesTools("{{ 'Tools: ' + tools|length|string }}"))
        #expect(ChatTemplate.referencesTools("{{ {\"offered\": tools} }}"))
        #expect(ChatTemplate.referencesTools("{% if tools is defined and tools is not none %}x{% endif %}"))
    }

    @Test func renderingToolCallsIsNotToolSupport() {
        #expect(!ChatTemplate.referencesTools(Self.withoutTools))
    }

    @Test func onlyTheTemplatesOwnCodeCounts() {
        // Text the template writes into the prompt.
        #expect(!ChatTemplate.referencesTools("You have tools. <tools></tools> {{ messages }}"))
        // String literals, with either quote, and with the other quote or an escape inside.
        #expect(!ChatTemplate.referencesTools("{{ \"use the tools\" }}"))
        #expect(!ChatTemplate.referencesTools("{{ 'the \"tools\" list' }}"))
        #expect(!ChatTemplate.referencesTools("{{ 'it\\'s tools' }}"))
        #expect(ChatTemplate.referencesTools("{{ 'it\\'s ' + tools }}"))
        // Comments.
        #expect(!ChatTemplate.referencesTools("{# tools are not supported #}{{ messages }}"))
        #expect(ChatTemplate.referencesTools("{# 'not a string #}{% if tools %}x{% endif %}"))
        // An attribute of something else, however it is spaced.
        #expect(!ChatTemplate.referencesTools("{{ message.tools }}"))
        #expect(!ChatTemplate.referencesTools("{{ message . tools }}"))
        // Other names that contain the word.
        for name in ["toolset", "my_tools", "tools_list", "tool_calls", "tool", "Tools", "tools2"] {
            #expect(!ChatTemplate.referencesTools("{% if \(name) %}x{% endif %}"), "\(name)")
        }
    }

    @Test func aBrokenTemplateIsReadAsFarAsItGoes() {
        #expect(!ChatTemplate.referencesTools(""))
        #expect(!ChatTemplate.referencesTools("{"))
        #expect(!ChatTemplate.referencesTools("{ tools }"))
        // A tag, a string or a comment that is never closed.
        #expect(!ChatTemplate.referencesTools("{% if messages"))
        #expect(ChatTemplate.referencesTools("{% if tools"))
        #expect(!ChatTemplate.referencesTools("{{ 'tools"))
        #expect(!ChatTemplate.referencesTools("{{ 'tools\\"))
        #expect(!ChatTemplate.referencesTools("{# tools"))
        // A closing marker of the wrong kind does not end a tag.
        #expect(ChatTemplate.referencesTools("{% set x = '}}' %}{% if tools %}x{% endif %}"))
        #expect(ChatTemplate.referencesTools("{{ x #} tools }}"))
    }
}

@Suite final class ToolSupportTests {
    let fixture: Fixture

    init() throws {
        fixture = try Fixture()
    }

    deinit {
        fixture.remove()
    }

    private func model(_ files: [String: Data?]) throws -> ModelDescriptor {
        try fixture.addHubModel("org/model", files: Sample.mlxModel().with(files))
        let models = ModelScanner().scan(folders: [fixture.root])
        try #require(models.count == 1)
        return models[0]
    }

    private static func template(_ text: String?) -> Data {
        Sample.tokenizerConfig(chatTemplate: text)
    }

    @Test func aTemplateInTheTokenizerConfigDecides() throws {
        let capable = try model(["tokenizer_config.json": Self.template(ChatTemplateTests.withTools)])
        #expect(capable.supportsTools)
        #expect(capable.hasChatTemplate)
        #expect(capable.availability == .available)
    }

    @Test func aTemplateThatNeverReadsTheToolsDoesNotSupportThem() throws {
        let model = try model(["tokenizer_config.json": Self.template(ChatTemplateTests.withoutTools)])
        #expect(!model.supportsTools)
        // It is still a chat model, and still selectable.
        #expect(model.hasChatTemplate)
        #expect(model.availability == .available)
    }

    @Test func aModelWithNoTemplateDoesNotSupportTools() throws {
        let model = try model(["tokenizer_config.json": Self.template(nil)])
        #expect(!model.supportsTools)
        #expect(!model.hasChatTemplate)
    }

    @Test(arguments: [
        // The template for tool use is the one a request with tools is rendered by.
        (["default": "{{ messages }}", "tool_use": "{% if tools %}x{% endif %}"], true),
        (["default": "{% if tools %}x{% endif %}", "tool_use": "{{ messages }}"], false),
        // With none for tool use, the default one is used.
        (["default": "{% if tools %}x{% endif %}"], true),
        (["default": "{{ messages }}", "rag": "{% if tools %}x{% endif %}"], false),
        // Neither of the two the tokenizer would pick.
        (["rag": "{% if tools %}x{% endif %}"], false),
    ])
    func namedTemplates(templates: [String: String], expected: Bool) throws {
        let named = templates.keys.sorted().map { ["name": $0, "template": templates[$0]!] }
        let model = try model(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: named)])
        #expect(model.supportsTools == expected)
        #expect(model.hasChatTemplate)
    }

    @Test func aNamedTemplateWithNoTextIsSkipped() throws {
        let named: [[String: Any]] = [
            ["name": "tool_use"], ["name": "default", "template": "{% if tools %}x{% endif %}"],
        ]
        let model = try model(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: named)])
        // The entry for tool use has no template, so it is not an entry: the default is used,
        // as the tokenizer library does.
        #expect(model.supportsTools)
        #expect(model.hasChatTemplate)

        let unusable: [[String: Any]] = [["name": "tool_use"], ["template": "{% if tools %}x{% endif %}"]]
        try fixture.addHubModel(
            "org/other",
            files: Sample.mlxModel().with(["tokenizer_config.json": Sample.tokenizerConfig(chatTemplate: unusable)])
        )
        let other = ModelScanner().scan(folders: [fixture.root]).first { $0.ref.repoID == "org/other" }
        #expect(other?.supportsTools == false)
    }

    /// The engine's tokenizer loader takes a template in a file of its own over the one in
    /// `tokenizer_config.json`, and a `.jinja` file over a `.json` one. So does the catalog.
    @Test func aTemplateFileOfItsOwnWins() throws {
        func text(_ capable: Bool) -> String {
            capable ? ChatTemplateTests.withTools : ChatTemplateTests.withoutTools
        }
        // Which of the three places holds a tool-capable template, and what is expected.
        let cases: [(name: String, jinja: Bool?, config: Bool, json: Bool?, expected: Bool)] = [
            ("jinja over the config", true, false, nil, true),
            ("jinja over the config, the other way", false, true, nil, false),
            ("json over the config", nil, false, true, true),
            ("json over the config, the other way", nil, true, false, false),
            ("jinja over json", true, false, false, true),
            ("jinja over json, the other way", false, true, true, false),
        ]
        for (index, entry) in cases.enumerated() {
            var files: [String: Data?] = ["tokenizer_config.json": Self.template(text(entry.config))]
            if let jinja = entry.jinja { files["chat_template.jinja"] = Data(text(jinja).utf8) }
            if let json = entry.json { files["chat_template.json"] = Sample.json(["chat_template": text(json)]) }
            try fixture.addHubModel("org/model-\(index)", files: Sample.mlxModel().with(files))
        }

        let models = ModelScanner().scan(folders: [fixture.root])

        #expect(models.count == cases.count)
        for (index, entry) in cases.enumerated() {
            let model = try #require(models.first { $0.ref.repoID == "org/model-\(index)" })
            #expect(model.supportsTools == entry.expected, "\(entry.name)")
        }
    }

    @Test func aTemplateFileThatCannotBeReadMeansNoToolSupport() throws {
        // `chat_template.json` exists but is not JSON, or has no template in it. The engine
        // would not find a tool-capable template there, so the model is not offered tools.
        for (index, contents) in [
            Data("{% if tools %}".utf8), Sample.json(["other": "x"]), Sample.json(["chat_template": 7]),
        ]
        .enumerated() {
            let files = Sample.mlxModel().with([
                "tokenizer_config.json": Self.template(ChatTemplateTests.withTools),
                "chat_template.json": contents,
            ])
            try fixture.addHubModel("org/model-\(index)", files: files)
        }
        let models = ModelScanner().scan(folders: [fixture.root])
        #expect(models.count == 3)
        #expect(models.allSatisfy { !$0.supportsTools && $0.hasChatTemplate })
    }

    @Test func toolSupportIsReportedForUnavailableModelsToo() throws {
        // No weights: unavailable, but its metadata is still read.
        let model = try model([
            "model.safetensors": nil,
            "tokenizer_config.json": Self.template(ChatTemplateTests.withTools),
        ])
        #expect(!model.availability.isAvailable)
        #expect(model.supportsTools)
    }
}
