import Foundation
import Testing

@testable import Inference

/// Inkling 2's tools travel to the chat template in the template context, round the
/// library's reading of the reply, and are taken out again before the template renders.
@Suite struct Inkling2ToolRouteTests {
    private let tools: [[String: any Sendable]] = [
        ["type": "function", "function": ["name": "generate_image"] as [String: any Sendable]]
    ]

    private func names(_ tools: [[String: any Sendable]]?) -> [String]? {
        tools?.compactMap { ($0["function"] as? [String: any Sendable])?["name"] as? String }
    }

    @Test func theToolsComeBackOutAsTheyWentIn() {
        let carried = Inkling2ToolRoute.context(carrying: tools)
        #expect(carried?.keys.sorted() == [Inkling2ToolRoute.key])

        let (back, rest) = Inkling2ToolRoute.split(carried)
        #expect(names(back) == ["generate_image"])
        // The session had no context of its own, so the template is given none.
        #expect(rest == nil)
    }

    @Test func whatElseTheContextHoldsIsLeftAsItWas() {
        let carried = Inkling2ToolRoute.context(carrying: tools, with: ["reasoning_effort": 0.5])
        #expect(carried?.keys.sorted() == [Inkling2ToolRoute.key, "reasoning_effort"])

        let (back, rest) = Inkling2ToolRoute.split(carried)
        #expect(names(back) == ["generate_image"])
        #expect(rest?.keys.sorted() == ["reasoning_effort"])
        #expect(rest?["reasoning_effort"] as? Double == 0.5)
    }

    /// A request without tools carries none, and one that carries none (a count of a
    /// prompt's tokens, which gives the template its tools directly) is left as it is.
    @Test func withoutToolsNothingIsCarried() {
        #expect(Inkling2ToolRoute.context(carrying: nil) == nil)
        #expect(Inkling2ToolRoute.context(carrying: nil, with: ["a": 1])?.keys.sorted() == ["a"])

        let none = Inkling2ToolRoute.split(nil)
        #expect(none.tools == nil)
        #expect(none.context == nil)
        let other = Inkling2ToolRoute.split(["a": 1])
        #expect(other.tools == nil)
        #expect(other.context?.keys.sorted() == ["a"])
    }
}
