import Testing

@testable import Inference

@Suite struct ThinkingSplitterTests {
    /// Raw model output, and the thinking and answer it must split into.
    static let cases: [(raw: String, thinking: String, text: String)] = [
        ("", "", ""),
        ("   ", "", ""),
        ("Hello world", "", "Hello world"),
        (" leading space kept", "", " leading space kept"),
        ("<think>plan</think>Answer", "plan", "Answer"),
        ("<think>\nplan\n</think>\n\nAnswer\n", "plan", "Answer\n"),
        ("  \n<think>a</think> b", "a", "b"),
        ("<think>a  b</think>c", "a  b", "c"),
        ("<think>a < b</think>ok", "a < b", "ok"),
        ("<thinking>x</thinking>y", "x", "y"),
        ("[THINK]x[/THINK]y", "x", "y"),
        // Several blocks before the answer are all thinking, set apart from each other.
        ("<think>a</think><think>b</think>c", "a\n\nb", "c"),
        ("<think>a</think>\n<think></think>\n<think>b</think>c", "a\n\nb", "c"),
        // Empty blocks leave nothing behind.
        ("<think></think>Answer", "", "Answer"),
        ("<think> </think> Answer", "", "Answer"),
        ("<think>x</think>\n", "x", ""),
        // The stream ended inside a block: cancelled, or out of tokens.
        ("<think>unfinished", "unfinished", ""),
        ("<think>unfinished \n", "unfinished", ""),
        ("<think>abc </thi", "abc </thi", ""),
        ("<think>", "", ""),
        // A tag that never completes is ordinary text.
        ("<thi", "", "<thi"),
        ("<b>bold</b>", "", "<b>bold</b>"),
        ("<think>a</think>  <thi", "a", "<thi"),
        // Once the answer has started, tags in it are left alone.
        ("The <think> tag</think> is literal", "", "The <think> tag</think> is literal"),
        ("<think>a</think>b<think>c</think>", "a", "b<think>c</think>"),
        (
            "<think>e\u{301}\r\n</think>\r\nRe\u{301}sume\u{301} \u{1F3F3}\u{FE0F}", "e\u{301}",
            "Re\u{301}sume\u{301} \u{1F3F3}\u{FE0F}"
        ),
    ]

    static func split(_ chunks: [String]) -> (thinking: String, text: String) {
        var splitter = ThinkingSplitter()
        var thinking = ""
        var text = ""
        for piece in chunks.flatMap({ splitter.consume($0) }) + splitter.finish() {
            switch piece {
            case .thinking(let part): thinking += part
            case .text(let part): text += part
            }
        }
        return (thinking, text)
    }

    @Test func splitsACompleteResponse() {
        for (raw, thinking, text) in Self.cases {
            let result = ThinkingSplitter.split(raw)
            #expect(result.thinking == thinking, "thinking of \(raw.debugDescription)")
            #expect(result.text == text, "text of \(raw.debugDescription)")
        }
    }

    /// The property that makes the splitter safe to stream through: however the text is
    /// cut into chunks, including through the middle of a tag or of a character, the result
    /// is the same.
    @Test func theResultDoesNotDependOnHowTheStreamIsChunked() {
        for (raw, thinking, text) in Self.cases {
            let scalars = Array(raw.unicodeScalars)
            func chunk(_ range: Range<Int>) -> String {
                var view = String.UnicodeScalarView()
                view.append(contentsOf: scalars[range])
                return String(view)
            }
            let oneAtATime = Self.split(scalars.indices.map { chunk($0..<($0 + 1)) })
            #expect(oneAtATime == (thinking, text), "one scalar at a time: \(raw.debugDescription)")

            for first in 0...scalars.count {
                for second in first...scalars.count {
                    let result = Self.split([chunk(0..<first), chunk(first..<second), chunk(second..<scalars.count)])
                    if result != (thinking, text) {
                        Issue.record("cut at \(first) and \(second): \(raw.debugDescription) gave \(result)")
                    }
                }
            }
        }
    }

    @Test func emitsTextAsSoonAsItCannotBeATag() {
        var splitter = ThinkingSplitter()
        // Could still become "<think>", so it is held.
        #expect(splitter.consume("<th") == [])
        #expect(splitter.consume("ink>") == [])
        #expect(splitter.consume("reason") == [.thinking("reason")])
        // The space may be the whitespace before a closing tag, so it waits.
        #expect(splitter.consume("ing ") == [.thinking("ing")])
        #expect(splitter.consume("more</") == [.thinking(" more")])
        #expect(splitter.consume("think>") == [])
        #expect(splitter.consume("\n\nThe ") == [.text("The ")])
        #expect(splitter.consume("answer") == [.text("answer")])
        #expect(splitter.finish() == [])
    }

    @Test func customTagsReplaceTheKnownOnes() {
        var splitter = ThinkingSplitter(tags: [ThinkingTag(open: "<<", close: ">>")])
        let pieces = splitter.consume("<<hmm>><think>no</think>") + splitter.finish()
        #expect(pieces == [.thinking("hmm"), .text("<think>no</think>")])
    }
}
