import Foundation
import Testing

@testable import AppUI

@Suite("ModelTableSort", .hangBackstop)
struct ModelTableSortTests {
    private func summary(
        _ name: String,
        ref: String? = nil,
        generation: Double? = nil,
        prompt: Double? = nil,
        ttft: Double? = nil,
        responses: Int = 0,
        tokens: Int = 0,
        time: Double = 0,
        imagePrompt: Double? = nil,
        imageTTFT: Double? = nil,
        calls: Int = 0,
        rejected: Int = 0
    ) -> ModelSummary {
        ModelSummary(
            modelRef: ref ?? "org/\(name)@r1",
            name: name,
            medianGenerationTPS: generation,
            medianPromptTPS: prompt,
            medianTTFTMs: ttft,
            medianImagePromptTPS: imagePrompt,
            medianImageTTFTMs: imageTTFT,
            responses: responses,
            outputTokens: tokens,
            generationMs: time,
            toolCalls: calls,
            toolCallsRejected: rejected
        )
    }

    private var models: [ModelSummary] {
        [
            summary("Bravo", generation: 20, prompt: 900, ttft: 300, responses: 7, tokens: 50, time: 9000),
            summary("alpha", generation: 80, prompt: 100, ttft: 100, responses: 3, tokens: 900, time: 1000),
            summary("Delta", generation: nil, prompt: nil, ttft: nil, responses: 9, tokens: 10, time: 100),
            summary("charlie", generation: 50, prompt: 500, ttft: 200, responses: 5, tokens: 300, time: 5000),
        ]
    }

    private func order(_ column: ModelTableSort.Column, _ order: SortOrder) -> [String] {
        models.sorted(using: ModelTableSort(column: column, order: order)).map(\.name)
    }

    @Test("Every column sorts in both directions")
    func everyColumn() {
        #expect(order(.name, .forward) == ["alpha", "Bravo", "charlie", "Delta"])
        #expect(order(.name, .reverse) == ["Delta", "charlie", "Bravo", "alpha"])
        #expect(order(.responses, .forward) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.responses, .reverse) == ["Delta", "Bravo", "charlie", "alpha"])
        #expect(order(.outputTokens, .forward) == ["Delta", "Bravo", "charlie", "alpha"])
        #expect(order(.outputTokens, .reverse) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.generationTime, .forward) == ["Delta", "alpha", "charlie", "Bravo"])
        #expect(order(.generationTime, .reverse) == ["Bravo", "charlie", "alpha", "Delta"])
    }

    @Test("A model with no median goes last in both directions")
    func missingValuesLast() {
        #expect(order(.generationSpeed, .forward) == ["Bravo", "charlie", "alpha", "Delta"])
        #expect(order(.generationSpeed, .reverse) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.promptSpeed, .forward) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.promptSpeed, .reverse) == ["Bravo", "charlie", "alpha", "Delta"])
        #expect(order(.timeToFirstToken, .forward) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.timeToFirstToken, .reverse) == ["Bravo", "charlie", "alpha", "Delta"])
    }

    @Test("Ties are broken by name, then by reference, ascending whatever the direction")
    func ties() {
        let tied = [
            summary("zulu", generation: 10),
            summary("Same", ref: "org/Same@r2", generation: 10),
            summary("Same", ref: "org/Same@r1", generation: 10),
            summary("echo", generation: nil),
            summary("able", generation: nil),
        ]
        let expected = ["org/Same@r1", "org/Same@r2", "org/zulu@r1", "org/able@r1", "org/echo@r1"]
        for direction in [SortOrder.forward, .reverse] {
            let sorted = tied.sorted(using: ModelTableSort(column: .generationSpeed, order: direction))
            #expect(sorted.map(\.modelRef) == expected)
        }
        let one = tied[0]
        #expect(ModelTableSort(column: .generationSpeed).compare(one, one) == .orderedSame)
        #expect(ModelTableSort(column: .name, order: .reverse).compare(one, one) == .orderedSame)
    }

    @Test("Names sort the way Finder sorts them: case-blind, numbers by value")
    func names() {
        let named = [summary("Model-10B"), summary("model-2B"), summary("Model-1B")]
        #expect(
            named.sorted(using: ModelTableSort(column: .name)).map(\.name) == ["Model-1B", "model-2B", "Model-10B"]
        )
    }

    @Test(
        "A header's first click sorts names from A, waits from the quickest, rejections from the fewest, the rest from the largest"
    )
    func initialOrders() {
        for column in ModelTableSort.Column.allCases {
            let initial = ModelTableSort.initial(column)
            #expect(initial.column == column)
            switch column {
            case .name, .timeToFirstToken, .imageTimeToFirstToken, .toolRejectionRate:
                #expect(initial.order == .forward)
            default: #expect(initial.order == .reverse)
            }
        }
        #expect(ModelTableSort(column: .responses).order == .forward)
    }

    @Test("The columns for image turns and for rejected tool calls sort like the others, blanks last")
    func imageAndToolColumns() {
        // The image column shows two medians and sorts by the wait for the first token.
        let models = [
            summary("Bravo", imagePrompt: 300, imageTTFT: 4000, calls: 8, rejected: 2),
            summary("alpha", imagePrompt: 900, imageTTFT: 1500, calls: 10, rejected: 0),
            // No image turns and no tool calls: no value in any of the three.
            summary("Delta"),
            summary("charlie", imagePrompt: 600, imageTTFT: 2500, calls: 1, rejected: 1),
        ]
        func order(_ column: ModelTableSort.Column, _ order: SortOrder) -> [String] {
            models.sorted(using: ModelTableSort(column: column, order: order)).map(\.name)
        }
        #expect(order(.imageTimeToFirstToken, .forward) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(order(.imageTimeToFirstToken, .reverse) == ["Bravo", "charlie", "alpha", "Delta"])
        // Rates: alpha 0%, Bravo 20%, charlie 50%. The most reliable first by default.
        #expect(order(.toolRejectionRate, .forward) == ["alpha", "Bravo", "charlie", "Delta"])
        #expect(order(.toolRejectionRate, .reverse) == ["charlie", "Bravo", "alpha", "Delta"])
        #expect(
            models.sorted(using: ModelTableSort.initial(.toolRejectionRate)).map(\.name)
                == ["alpha", "Bravo", "charlie", "Delta"]
        )
    }

    @Test("The first comparator in the table's list decides; the direction can be flipped in place")
    func asTableSortOrder() {
        var sort = ModelTableSort.initial(.responses)
        #expect(models.sorted(using: [sort, .initial(.name)]).map(\.name) == ["Delta", "Bravo", "charlie", "alpha"])
        sort.order = .forward
        #expect(models.sorted(using: [sort, .initial(.name)]).map(\.name) == ["alpha", "charlie", "Bravo", "Delta"])
        #expect(sort != ModelTableSort.initial(.responses))
    }
}
