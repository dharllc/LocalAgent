import Foundation
import Testing

@testable import ScreenshotOrganizer

@Suite("Reading the model's answer")
struct ClassificationParserTests {
    static let good = Models.answer(
        "Maps and Routes",
        "Portland Family Route",
        confidence: 0.92,
        reason: "A map with a route."
    )

    private func parse(_ answer: String, sourceExtension: String = "png") throws(ClassificationProblem)
        -> Classification
    {
        try ClassificationParser.parse(answer, sourceExtension: sourceExtension)
    }

    private func problem(_ answer: String) -> ClassificationProblem? {
        do {
            _ = try parse(answer)
            return nil
        } catch {
            return error
        }
    }

    @Test("One JSON object with the four fields is read")
    func plain() throws {
        let classification = try parse(Self.good)
        #expect(
            classification
                == Classification(
                    category: "Maps and Routes",
                    filename: "Portland Family Route",
                    confidence: 0.92,
                    reason: "A map with a route."
                )
        )
    }

    @Test("The object may stand in one Markdown code fence, with space around it, and hold other keys")
    func fenced() throws {
        let expected = try parse(Self.good)
        #expect(try parse("```json\n\(Self.good)\n```") == expected)
        #expect(try parse("\n\n```\n\(Self.good)\n```  \n") == expected)
        #expect(try parse("  \(Self.good)\n") == expected)

        let extra =
            #"{"category": "Receipts", "filename": "Grocery Total", "confidence": 1, "reason": "", "tags": ["a"]}"#
        #expect(
            try parse(extra)
                == Classification(category: "Receipts", filename: "Grocery Total", confidence: 1, reason: "")
        )
    }

    @Test("No answer is no answer", arguments: ["", "  \n ", "```\n```", "```json\n\n```"])
    func empty(answer: String) {
        #expect(problem(answer) == .empty)
    }

    @Test(
        "Anything but one JSON object, alone or in one fence, is refused",
        arguments: [
            "Here you go: \(good)", "\(good) Hope that helps!", "[\(good)]", "{\"category\": }", "Maps and Routes",
            "``````", "```", "```json \(good)```", "\(good)\n\(good)", "{}trailing}",
        ]
    )
    func notJSON(answer: String) {
        #expect(problem(answer) == .notJSON)
    }

    @Test(
        "A field that is missing refuses the whole answer",
        arguments: ["category", "filename", "confidence", "reason"]
    )
    func missing(field: String) throws {
        var object: [String: Any] = ["category": "A", "filename": "B", "confidence": 0.5, "reason": "C"]
        object[field] = nil
        let answer = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        #expect(problem(answer) == .missing(field: field))
    }

    @Test("A field of another type refuses the whole answer")
    func wrongType() {
        #expect(
            problem(#"{"category": 3, "filename": "B", "confidence": 0.5, "reason": "C"}"#)
                == .wrongType(field: "category")
        )
        #expect(
            problem(#"{"category": "A", "filename": ["B"], "confidence": 0.5, "reason": "C"}"#)
                == .wrongType(field: "filename")
        )
        #expect(
            problem(#"{"category": "A", "filename": "B", "confidence": 0.5, "reason": null}"#)
                == .wrongType(field: "reason")
        )
        #expect(
            problem(#"{"category": "A", "filename": "B", "confidence": "0.5", "reason": "C"}"#)
                == .wrongType(field: "confidence")
        )
        // JSON's true is a number to Foundation. It is not a confidence.
        #expect(
            problem(#"{"category": "A", "filename": "B", "confidence": true, "reason": "C"}"#)
                == .wrongType(field: "confidence")
        )
        #expect(
            problem(#"{"category": "A", "filename": "B", "confidence": false, "reason": "C"}"#)
                == .wrongType(field: "confidence")
        )
    }

    @Test("A confidence outside 0 to 1 is refused, and the ends are taken")
    func confidenceRange() throws {
        for value in ["1.5", "-0.1", "92", "1e3"] {
            #expect(
                problem(#"{"category": "A", "filename": "B", "confidence": \#(value), "reason": "C"}"#)
                    == .confidenceOutOfRange
            )
        }
        #expect(try parse(#"{"category": "A", "filename": "B", "confidence": 0, "reason": "C"}"#).confidence == 0)
        #expect(try parse(#"{"category": "A", "filename": "B", "confidence": 1, "reason": "C"}"#).confidence == 1)
        #expect(try parse(#"{"category": "A", "filename": "B", "confidence": 1.0, "reason": "C"}"#).confidence == 1)
    }

    @Test("A category or a filename that is not one safe path component is refused, never repaired")
    func unsafeNames() {
        #expect(problem(Models.answer("Maps/Routes", "Route")) == .category(.separator))
        #expect(problem(Models.answer("..", "Route")) == .category(.traversal))
        #expect(problem(Models.answer("", "Route")) == .category(.empty))
        #expect(problem(Models.answer(".ssh", "Route")) == .category(.hidden))
        #expect(problem(Models.answer("CON", "Route")) == .category(.reserved))
        #expect(problem(Models.answer("Maps", "../../etc/passwd")) == .filename(.separator))
        #expect(problem(Models.answer("Maps", "..")) == .filename(.traversal))
        #expect(problem(Models.answer("Maps", ".bashrc")) == .filename(.hidden))
        #expect(problem(Models.answer("Maps", "a\\\\b")) == .filename(.separator))
        #expect(problem(Models.answer("Maps", "Line\\nBreak")) == .filename(.controlCharacter))
        #expect(problem(Models.answer("Maps\\u0007", "Route")) == .category(.controlCharacter))
    }

    @Test("The names are tidied, and the filename loses what it may not hold")
    func cleaned() throws {
        let classification = try parse(Models.answer("  Maps   and Routes ", "Screenshot of Portland Family Route.png"))
        #expect(classification.category == "Maps and Routes")
        #expect(classification.filename == "Portland Family Route")
        #expect(try parse(Models.answer("Unsorted", "screenshot 2026-12-19")).filename == "Unsorted Image")
        #expect(try parse(Models.answer("Photos", "Harbour.HEIC"), sourceExtension: "heic").filename == "Harbour")
    }

    @Test("The reason is kept on one line, without control characters, and no longer than the limit")
    func reason() throws {
        let long = String(repeating: "word ", count: 100)
        #expect(
            try parse(Models.answer("A", "B", reason: long)).reason.count == ClassificationParser.maxReasonCharacters
        )
        #expect(
            try parse(Models.answer("A", "B", reason: "First line.\\n\\tSecond\\u0000 line.")).reason
                == "First line. Second line."
        )
        #expect(ClassificationParser.oneLine("  spaced   out  ") == "spaced out")
    }

    @Test("Every problem says what it is")
    func messages() {
        let problems: [ClassificationProblem] = [
            .empty, .notJSON, .missing(field: "category"), .wrongType(field: "confidence"), .confidenceOutOfRange,
            .category(.separator), .filename(.empty),
        ]
        #expect(Set(problems.map(\.message)).count == problems.count)
        #expect(ClassificationProblem.missing(field: "category").message == "it has no \"category\"")
        #expect(
            ClassificationProblem.wrongType(field: "confidence").message == "its \"confidence\" is of the wrong type"
        )
        #expect(
            ClassificationProblem.category(.separator).message
                == "the category cannot be a folder name: it has a path separator"
        )
        #expect(ClassificationProblem.filename(.empty).message == "the filename cannot be a file name: it is empty")
    }

    @Test("What the model is told to answer when it cannot tell is fixed")
    func unsorted() {
        #expect(Classification.unsortedCategory == "Unsorted")
        #expect(Classification.unsortedName == "Unsorted Image")
    }
}

@Suite("What a filename may not hold")
struct FilenameRulesTests {
    private func cleaned(_ raw: String, _ sourceExtension: String = "png") -> String {
        FilenameRules.cleaned(raw, sourceExtension: sourceExtension)
    }

    @Test("A descriptive name is kept")
    func kept() {
        #expect(cleaned("Portland Family Route") == "Portland Family Route")
        #expect(cleaned("  Login   Screen ") == "Login Screen")
        #expect(cleaned("Screen Time Settings") == "Screen Time Settings")
    }

    @Test("The image's extension is dropped, whichever image format it names")
    func extensions() {
        #expect(cleaned("Portland Family Route.png") == "Portland Family Route")
        #expect(cleaned("Portland Family Route.PNG") == "Portland Family Route")
        #expect(cleaned("Portland Family Route.jpg") == "Portland Family Route")
        #expect(cleaned("Scan.XYZ", "xyz") == "Scan")
        // What follows a dot is not always an extension.
        #expect(cleaned("Release Notes v1.2") == "Release Notes v1.2")
        #expect(cleaned("Report.final") == "Report.final")
    }

    @Test("Words that say only that it is a screenshot are dropped, with what they leave dangling")
    func genericWords() {
        #expect(cleaned("Screenshot of Login Form") == "Login Form")
        #expect(cleaned("Screen Shot Budget Chart") == "Budget Chart")
        #expect(cleaned("screen capture - Error Dialog") == "Error Dialog")
        #expect(cleaned("Login Form Screenshot") == "Login Form")
        #expect(cleaned("Screengrab from Safari") == "Safari")
        #expect(cleaned("Screen-Shot Screencap Dashboard") == "Dashboard")
        #expect(cleaned("Budget Screen Grab") == "Budget")
    }

    @Test("A date is dropped, and a version number is not")
    func dates() {
        #expect(cleaned("Budget 2026-12-19 Chart") == "Budget Chart")
        #expect(cleaned("19.12.2026 Report") == "Report")
        #expect(cleaned("Report 12/19/26") == "Report")
        #expect(cleaned("Xcode 27.0.1 Notes") == "Xcode 27.0.1 Notes")

        #expect(FilenameRules.isDate("2026-12-19"))
        #expect(FilenameRules.isDate("19-12-2026"))
        #expect(FilenameRules.isDate("2026.12.19"))
        #expect(FilenameRules.isDate("1/2/3"))
        for word in [
            "27.0.1", "1-2-3", "2026-12", "2026-12-19-1", "a-b-c", "20261-12-19", "2026--19", "v1.2.3", "Chart",
        ] {
            #expect(!FilenameRules.isDate(word), "\(word)")
        }
    }

    @Test("A name with nothing left in it is the one for a picture that could not be made out")
    func nothingLeft() {
        #expect(cleaned("") == "Unsorted Image")
        #expect(cleaned("   ") == "Unsorted Image")
        #expect(cleaned("Screenshot") == "Unsorted Image")
        #expect(cleaned("Screenshot 2026-12-19.png") == "Unsorted Image")
        #expect(cleaned("screen shot of") == "Unsorted Image")
    }
}
