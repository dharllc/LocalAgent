import AppCore
import Foundation
import Testing

@testable import AppUI

/// The JSON a trace is written in: keys in the order they were set, and text escaped so
/// that every value stays on its line. See docs/spec/trace-export.md, "The format".
@Suite("Trace JSON", .hangBackstop)
struct TraceJSONTests {
    static func written(_ value: TraceJSON) -> String {
        var writer = TraceWriter()
        writer.line(value)
        return String(decoding: writer.bytes, as: UTF8.self)
    }

    @Test("An object keeps its keys in the order they were set; setting nil removes one")
    func objectOrder() {
        var object: TraceObject = ["b": "first", "a": .int(2), "gone": nil]
        object["c"] = .null
        object["b"] = "replaced"
        #expect(object["b"].map(Self.written) == #""replaced""# + "\n")
        #expect(object["gone"] == nil)
        object["a"] = nil
        object["absent"] = nil
        #expect(Self.written(.object(object)) == #"{"b":"replaced","c":null}"# + "\n")
    }

    @Test("Every kind of value is written as JSON")
    func values() {
        let value: TraceJSON = .array([
            .null, true, false, .int(-12), .unsigned(.max), .number(0.25), .number(.nan), .number(-.infinity), "text",
            .array([]), .object([:]),
        ])
        #expect(
            Self.written(value) == #"[null,true,false,-12,18446744073709551615,0.25,null,null,"text",[],{}]"# + "\n"
        )
    }

    @Test("A tool's arguments are written with their keys sorted, every kind of value kept")
    func arguments() {
        let arguments: JSONValue = [
            "z": [1, 2.5, nil, true, "s"],
            "a": ["inner": "value", "list": []],
        ]
        #expect(
            Self.written(TraceJSON(arguments))
                == #"{"a":{"inner":"value","list":[]},"z":[1,2.5,null,true,"s"]}"# + "\n"
        )
    }
}
