import Foundation
import Testing

@testable import AppUI

@Suite(.hangBackstop) struct MarkdownPlainTextTests {
    @Test func everyBlockTypeHasAPlainForm() {
        let source = """
            # Title

            Some **bold** text with a [link](https://a.b).

            - one
            - two
              continued

              second paragraph
            1. first
            2. second

            - [x] done
            - [ ] todo

            > quoted
            > text

            ```swift
            let a = 1
            ```

            | a | b |
            |---|---|
            | 1 | 2 |

            ---
            """
        let expected = """
            Title

            Some bold text with a link.

            - one
            - two
              continued

              second paragraph

            1. first
            2. second

            [x] done
            [ ] todo

            quoted
            text

            let a = 1

            a\tb
            1\t2

            ---
            """
        #expect(MarkdownPlainText.string(from: source) == expected)
    }

    @Test func emptyInput() {
        #expect(MarkdownPlainText.string(from: "") == "")
        #expect(MarkdownPlainText.string(from: []) == "")
    }
}
