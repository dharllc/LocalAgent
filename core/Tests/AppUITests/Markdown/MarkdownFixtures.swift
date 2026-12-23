import Foundation

/// Sample Markdown shared by the renderer's tests. Written to look like model output.
enum MarkdownFixtures {
    /// One document with every block type and every inline style.
    static let everything = """
        # Sorting in Swift

        Here is a **quick** tour of _sorting_, with ~~bubble sort~~ `sorted()` and a
        [link](https://example.com/docs) plus a bare URL https://example.com/a_(b).

        ## Steps

        1. Pick a collection:
           ```swift
           // An array of numbers
           let numbers = [3, 1, 2]
           let sorted = numbers.sorted { $0 < $1 }
           ```
        2. Check the result
           - nested bullet with `code`
           - another, with *emphasis*
        3. Done

        - [x] Write the code
        - [ ] Write the tests

        > **Note:** stability matters.
        >
        > - quoted list
        > > nested quote

        | Algorithm | Best | Worst | Stable |
        |:----------|:----:|------:|--------|
        | Merge     | n log n | n log n | yes |
        | Quick     | n log n | n^2 | no<br>usually |

        ---

        ### Math and HTML

        The cost is \\(O(n \\log n)\\), or $n_1 * n_2 * 2$ for the naive case.

        \\[
        T(n) = 2T(n/2)
        + O(n)
        \\]

        <details><summary>Raw HTML</summary> is shown as text</details>

        ![diagram](https://example.com/diagram.png)

        ```python
        def fib(n):
            \"\"\"Return the nth Fibonacci number.\"\"\"
            return n if n < 2 else fib(n - 1) + fib(n - 2)  # slow
        ```

        ~~~
        plain fence
        ~~~

        ```lean
        theorem add_zero' (n : Nat) : n + 0 = n := by
          -- by simplification
          simp
        ```
        """

    /// One section of a long, realistic answer. `index` varies the text so sections differ.
    static func section(_ index: Int) -> String {
        """
        ## Section \(index): reading a file

        The function below reads a file **line by line** and counts the words in it. It uses
        `FileHandle` rather than loading everything, which matters for files over \(index) GB;
        see [the documentation](https://example.com/docs/\(index)) for the details.

        1. Open the file for reading.
        2. Read a chunk and split it:
           - on newlines first,
           - then on *whitespace*.
        3. Add the counts up.

        ```swift
        func countWords(at url: URL) throws -> Int {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var count = \(index)
            // Read in 64 KB chunks.
            while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
                count += String(decoding: chunk, as: UTF8.self).split(separator: " ").count
            }
            return count
        }
        ```

        | Input size | Time | Memory |
        |-----------:|-----:|-------:|
        | 1 MB | \(index) ms | 64 KB |
        | 1 GB | \(index * 1000) ms | 64 KB |

        > Note that the count is approximate when a word spans two chunks.

        The complexity is \\(O(n)\\) in the size of the file, and the memory use is constant.


        """
    }

    /// A long answer of roughly `bytes` bytes.
    static func longDocument(bytes: Int) -> String {
        var result = "# A long answer\n\n"
        var index = 1
        while result.utf8.count < bytes {
            result += section(index)
            index += 1
        }
        return result
    }

    /// Splits `text` into chunks of `size` characters, like tokens arriving from a model.
    static func chunks(of text: String, size: Int) -> [Substring] {
        var result: [Substring] = []
        var start = text.startIndex
        while start < text.endIndex {
            let end = text.index(start, offsetBy: size, limitedBy: text.endIndex) ?? text.endIndex
            result.append(text[start..<end])
            start = end
        }
        return result
    }
}
