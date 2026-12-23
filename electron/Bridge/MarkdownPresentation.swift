import Foundation

/// The Chromium renderer takes presentation data from the Swift Markdown parser.
/// No Markdown or HTML produced by the model ever becomes markup in the privileged UI.
final class ElectronMarkdown {
    private var activeDocument: MarkdownDocument?

    func blocks(_ source: String, streaming: Bool, html: Bool = false) -> [[String: Any]] {
        if html { return HTMLBlocks.parse(source).map(Self.block) }
        if streaming {
            let document = activeDocument ?? MarkdownDocument()
            activeDocument = document
            return document.update(source, isStreaming: true).map(Self.block)
        }
        activeDocument = nil
        return BlockParser.parse(source).map(Self.block)
    }

    private static func block(_ block: MarkdownBlock) -> [String: Any] {
        switch block.kind {
        case .paragraph(let text):
            return ["kind": "paragraph", "runs": runs(text)]
        case .heading(let level, let text):
            return ["kind": "heading", "level": level, "runs": runs(text)]
        case .quote(let children):
            return ["kind": "quote", "blocks": children.map(Self.block)]
        case .thematicBreak:
            return ["kind": "rule"]
        case .table(let table):
            return ["kind": "table", "header": table.header.map(cell), "rows": table.rows.map { $0.cells.map(cell) }]
        case .list(let list):
            let items: [[String: Any]] = list.items.map { item in
                let marker: String
                switch item.marker {
                case .bullet: marker = "•"
                case .ordered(let number): marker = "\(number)."
                case .task(let checked): marker = checked ? "☑" : "☐"
                }
                return ["marker": marker, "blocks": item.blocks.map(Self.block)]
            }
            return ["kind": "list", "items": items]
        case .code(let code):
            let chunks = code.chunks.map { chunk in
                chunk.tokens.map { ["kind": String(describing: $0.kind), "text": $0.text] }
            }
            return [
                "kind": "code", "language": code.language, "chunks": chunks, "html": HTMLBlocks.isHTML(code),
                "open": code.isOpen, "waitForEnd": HTMLBlocks.waitsForTheEnd(code),
            ]
        }
    }

    private static func cell(_ cell: TableCell) -> [String: Any] {
        let align: String
        switch cell.alignment {
        case .leading: align = "left"
        case .trailing: align = "right"
        case .center: align = "center"
        }
        return ["align": align, "runs": runs(cell.text)]
    }

    private static func runs(_ text: InlineText) -> [[String: Any]] {
        text.runs.map { run in
            var result: [String: Any] = ["text": run.text, "traits": Int(run.traits.rawValue)]
            if let link = run.link.flatMap(InlineText.clickableURL(_:)) { result["link"] = link.absoluteString }
            return result
        }
    }
}
