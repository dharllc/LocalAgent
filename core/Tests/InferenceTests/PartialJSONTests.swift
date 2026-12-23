import AppCore
import Foundation
import Testing

@testable import Inference

@Suite("Reading JSON that is still being written")
struct PartialJSONTests {
    private func read(_ text: String) -> JSONValue? {
        PartialJSON.value(of: text)
    }

    /// JSON's escape for one UTF-16 unit: a backslash, `u` and its four hexadecimal digits.
    private func u(_ digits: String) -> String {
        #"\"# + "u" + digits
    }

    @Test("A string the text stops inside is given as far as it goes")
    func aCutOffStringGoesAsFarAsItGoes() {
        #expect(read(#"""#) == .string(""))
        #expect(read(#""A red ki"#) == .string("A red ki"))
        #expect(read(#"{"prompt": "A red ki"#) == ["prompt": "A red ki"])
        #expect(
            read(#"{"name":"generate_image","args":{"prompt":"A red kite over"#)
                == ["name": "generate_image", "args": ["prompt": "A red kite over"]]
        )
        #expect(read(#"["one", "tw"#) == ["one", "tw"])
    }

    @Test("A key, or a member with no value yet, is left out until its value begins")
    func aMemberWithoutAValueIsLeftOut() {
        #expect(read("{") == [:])
        #expect(read(#"{""#) == [:])
        #expect(read(#"{"pro"#) == [:])
        #expect(read(#"{"prompt""#) == [:])
        #expect(read(#"{"prompt" :"#) == [:])
        #expect(read(#"{"prompt": "a", "sha"#) == ["prompt": "a"])
        #expect(read(#"{"prompt": "a",  "#) == ["prompt": "a"])
        #expect(read("[") == [])
        #expect(read("[1, ") == [1])
    }

    @Test("A number or literal is left out until it is finished")
    func numbersAndLiteralsWaitUntilTheyAreFinished() {
        #expect(read(#"{"days": 1"#) == [:])
        #expect(read(#"{"days": 12,"#) == ["days": 12])
        #expect(read(#"{"days": 12}"#) == ["days": 12])
        #expect(read(#"{"on": tr"#) == [:])
        #expect(read(#"{"on": true"#) == ["on": true])
        #expect(read(#"{"on": fals"#) == [:])
        #expect(read(#"{"on": false, "off": nul"#) == ["on": false])
        #expect(read(#"{"off": null"#) == ["off": .null])
        #expect(read("12") == nil)
        #expect(read("tru") == nil)
    }

    @Test("An escape cut off at the end is left out until it is whole")
    func aCutOffEscapeWaits() {
        #expect(read(#""line\"#) == .string("line"))
        #expect(read(#""line\n"#) == .string("line\n"))
        #expect(read(#""caf\u00"#) == .string("caf"))
        #expect(read("\"caf" + u("00e9")) == .string("caf\u{E9}"))
        // A character beyond the first 65,536 is two escapes; half of it is not shown.
        #expect(read(#""smile \ud83d"#) == .string("smile "))
        #expect(read(#""smile \ud83d\"#) == .string("smile "))
        #expect(read(#""smile \ud83d\u"#) == .string("smile "))
        #expect(read(#""smile \ud83d\ude0"#) == .string("smile "))
        #expect(read("\"smile " + u("d83d") + u("de00")) == .string("smile \u{1F600}"))
    }

    @Test("Every escape JSON has is read")
    func readsEveryEscape() {
        #expect(read(#""\"\\\/\b\f\n\r\t""#) == .string("\"\\/\u{8}\u{C}\n\r\t"))
        #expect(read("\"" + u("0041") + u("00e9") + u("4e2d") + "\"") == .string("A\u{E9}\u{4E2D}"))
        #expect(read("\"emoji 😀 as is\"") == .string("emoji 😀 as is"))
    }

    @Test("Text that is not JSON ends the reading, and what came before it is kept")
    func whatIsNotJSONEndsTheReading() {
        #expect(read("") == nil)
        #expect(read("   ") == nil)
        #expect(read("}") == nil)
        #expect(read("-") == nil)
        #expect(read("-x") == nil)
        #expect(read("1e999 ") == nil)
        #expect(read(#"{"a": 1 "b": 2}"#) == ["a": 1])
        #expect(read(#"{"a": 1, 2}"#) == ["a": 1])
        #expect(read(#"{"a" 1}"#) == [:])
        #expect(read(#"{"a": }"#) == [:])
        #expect(read("[1 2]") == [1])
        #expect(read("[1, ]") == [1])
        #expect(read(#""bad \q escape""#) == .string("bad "))
        #expect(read(#""lone \udc00 low half""#) == .string("lone "))
        #expect(read(#""high \ud83d then text""#) == .string("high "))
        #expect(read(#""high \ud83d\n then a newline""#) == .string("high "))
        #expect(read("\"high " + u("d83d") + u("0041") + " then a letter\"") == .string("high "))
        #expect(read(#""not hex \u12g4""#) == .string("not hex "))
        #expect(read(#""signed \u+123""#) == .string("signed "))
        #expect(read(#"{"a": [1, {"b": "c"#) == ["a": [1, ["b": "c"]]])
    }

    @Test(
        "Whole JSON reads as the decoder reads it",
        arguments: [
            #"{"name":"get_weather","args":{"city":"Paris","days":2}}"#,
            #"{"a":{"b":[1,null,true,1.5,-3,2.5e2,1e-3,"x"]},"c":""# + #"\"# + #"u00e9\n","d":[],"e":{}}"#,
            "  {\n\t\"spaced\" : [ 1 , 2 ] ,\r\n \"out\" : false }  ",
            #"{"big":9007199254740993,"neg":-0,"exp":1E2,"frac":0.1}"#,
            #"["a", ["b", ["c"]], {"d": null}]"#,
        ]
    )
    func wholeJSONReadsAsTheDecoderReadsIt(text: String) {
        #expect(read(text) == JSONValue(jsonString: text))
    }

    @Test("Read a character at a time, a call's arguments only ever grow")
    func aCallGrowsAsItIsWritten() throws {
        let text = #"{"name":"generate_image","args":{"prompt":"A \"red\" kite\nover the sea","shape":"landscape"}}"#
        var readings: [String] = []
        for end in text.indices {
            let prompt = read(String(text[...end]))?.objectValue?["args"]?.objectValue?["prompt"]?.stringValue
            if let prompt, prompt != readings.last { readings.append(prompt) }
        }
        let whole = try #require(readings.last)
        #expect(whole == "A \"red\" kite\nover the sea")
        for (earlier, later) in zip(readings, readings.dropFirst()) {
            #expect(later.hasPrefix(earlier))
        }
        #expect(read(text) == JSONValue(jsonString: text))
    }
}
