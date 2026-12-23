import Foundation

/// How an Inkling 2 request's tools reach the model's chat template without reaching the
/// library's reading of the reply. See docs/spec/inference.md, "Inkling 2".
///
/// A chat session of `mlx-swift-lm` hands its `tools` to two places: the chat template,
/// which describes them to the model, and its reading of the reply (`ToolCallProcessor`).
/// With tools declared, that reading holds back every JSON value, quoted string and
/// bracketed list in the reply until it is closed, so as not to take data for a call in
/// another dialect. For a model whose calls the library reads, that is the price of
/// reading them. Inkling 2's calls the app reads itself (`Inkling2ResponseDecoder`), so for
/// it the library's reading does nothing but delay: the JSON of a call reached the app only
/// once it was complete, and the call could not be shown while the model wrote it.
///
/// So the engine gives an Inkling 2 session no tools of its own, and carries them in the
/// session's additional template context under ``key`` instead. The model's input processor
/// takes them out again (``split(_:)``) and hands them to the chat template as its tools,
/// where they were. The prompt is the same, token for token.
enum Inkling2ToolRoute {
    /// The key the tools travel under. The template never sees it: the processor takes it
    /// out before it renders.
    static let key = "localagent_inkling2_tools"

    /// The additional context that carries `tools`, with what `context` already held.
    /// Without tools, `context` as it is.
    static func context(
        carrying tools: [[String: any Sendable]]?,
        with context: [String: any Sendable]? = nil
    ) -> [String: any Sendable]? {
        guard let tools else { return context }
        var carrying = context ?? [:]
        carrying[key] = tools
        return carrying
    }

    /// The tools `context` carries, and the context without them: `nil` when nothing else
    /// is left, as when the session had none. Tools are `nil` when it carries none.
    static func split(
        _ context: [String: any Sendable]?
    ) -> (tools: [[String: any Sendable]]?, context: [String: any Sendable]?) {
        guard var rest = context, let tools = rest[key] as? [[String: any Sendable]] else { return (nil, context) }
        rest[key] = nil
        return (tools, rest.isEmpty ? nil : rest)
    }
}
