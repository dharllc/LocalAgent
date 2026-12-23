import Foundation

/// Markdown as plain text: what the transcript shows, without the syntax. For "copy as plain
/// text", accessibility, and search. (Copying a message as Markdown needs no help: that is
/// the source string itself.)
enum MarkdownPlainText {
    static func string(from source: String) -> String {
        string(from: BlockParser.parse(source))
    }

    static func string(from blocks: [MarkdownBlock]) -> String {
        blocks.map(string(from:)).joined(separator: "\n\n")
    }

    private static func string(from block: MarkdownBlock) -> String {
        switch block.kind {
        case .paragraph(let text), .heading(_, let text):
            return text.plainText
        case .code(let code):
            return code.text
        case .quote(let blocks):
            return string(from: blocks)
        case .list(let list):
            return list.items.map(string(from:)).joined(separator: "\n")
        case .table(let table):
            return ([table.header] + table.rows.map(\.cells)).map(string(from:)).joined(separator: "\n")
        case .thematicBreak:
            return "---"
        }
    }

    private static func string(from item: ListItem) -> String {
        let marker: String
        switch item.marker {
        case .bullet: marker = "- "
        case .ordered(let number): marker = "\(number). "
        case .task(let checked): marker = checked ? "[x] " : "[ ] "
        }
        // Lines after the first are indented to sit under the item's text.
        let indent = String(repeating: " ", count: marker.count)
        let lines = string(from: item.blocks).split(separator: "\n", omittingEmptySubsequences: false)
        let indented = lines.enumerated().map {
            $0.offset == 0 || $0.element.isEmpty ? String($0.element) : indent + $0.element
        }
        return marker + indented.joined(separator: "\n")
    }

    private static func string(from cells: [TableCell]) -> String {
        cells.map(\.text.plainText).joined(separator: "\t")
    }
}
