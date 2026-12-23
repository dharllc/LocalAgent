import AppCore
import Foundation
import Testing

@Suite struct JSONValueTests {
    /// One of everything, nested.
    static let sample: JSONValue = [
        "null": nil,
        "yes": true,
        "no": false,
        "count": 3,
        "ratio": 0.25,
        "name": "read_file",
        "list": [1, "two", [3.5, nil], ["k": "v"]],
        "nested": ["deeper": ["deepest": []]],
        "empty": [:],
    ]

    @Test func literalsBuildTheMatchingCases() {
        #expect((nil as JSONValue) == .null)
        #expect((true as JSONValue) == .bool(true))
        #expect((7 as JSONValue) == .int(7))
        #expect((7.5 as JSONValue) == .double(7.5))
        #expect(("x" as JSONValue) == .string("x"))
        #expect(([1, "a"] as JSONValue) == .array([.int(1), .string("a")]))
        #expect((["a": 1] as JSONValue) == .object(["a": .int(1)]))
        // A key written twice keeps its last value.
        #expect((["a": 1, "a": 2] as JSONValue) == .object(["a": .int(2)]))
    }

    @Test func roundTripsThroughJSON() throws {
        #expect(try roundTrip(Self.sample) == Self.sample)
        for value: JSONValue in [nil, true, false, 0, 1, -42, 1.5, "", "text", [], [:], .int(.max), .int(.min)] {
            #expect(try roundTrip(value) == value, "\(value)")
        }
    }

    @Test func decodesEachKindOfJSON() throws {
        #expect(try decode(JSONValue.self, from: "null") == .null)
        #expect(try decode(JSONValue.self, from: "true") == .bool(true))
        #expect(try decode(JSONValue.self, from: "12") == .int(12))
        #expect(try decode(JSONValue.self, from: "12.5") == .double(12.5))
        #expect(try decode(JSONValue.self, from: "1e40") == .double(1e40))
        #expect(try decode(JSONValue.self, from: "\"hi\"") == .string("hi"))
        #expect(try decode(JSONValue.self, from: "[1, [2]]") == [1, [2]])
        #expect(try decode(JSONValue.self, from: #"{"a": {"b": null}}"#) == ["a": ["b": nil]])
        #expect(throws: (any Error).self) { try decode(JSONValue.self, from: "{not json") }
    }

    /// Booleans and the numbers 0 and 1 are different things, in both directions.
    @Test func booleansAndNumbersStayApart() throws {
        #expect(
            try decode(JSONValue.self, from: #"{"limit": 1, "flag": true, "zero": 0, "off": false}"#) == [
                "limit": 1, "flag": true, "zero": 0, "off": false,
            ]
        )
        #expect(JSONValue.int(1).jsonString() == "1")
        #expect(JSONValue.bool(true).jsonString() == "true")
        #expect(JSONValue.int(1) != .bool(true))
    }

    /// JSON has one number type: a whole-number double comes back as an integer. The
    /// accessors read either, so code that asks for a number is not caught out.
    @Test func wholeNumberDoublesComeBackAsIntegers() throws {
        #expect(try roundTrip(JSONValue.double(2)) == .int(2))
        #expect(JSONValue.double(2).intValue == 2)
        #expect(JSONValue.int(2).doubleValue == 2)
    }

    @Test func accessorsReadOnlyTheirOwnKind() {
        let all: [JSONValue] = [nil, true, 3, 2.5, "s", [1], ["k": 1]]
        #expect(all.map(\.isNull) == [true, false, false, false, false, false, false])
        #expect(all.map(\.boolValue) == [nil, true, nil, nil, nil, nil, nil])
        #expect(all.map(\.intValue) == [nil, nil, 3, nil, nil, nil, nil])
        #expect(all.map(\.doubleValue) == [nil, nil, 3, 2.5, nil, nil, nil])
        #expect(all.map(\.stringValue) == [nil, nil, nil, nil, "s", nil, nil])
        #expect(all.map(\.arrayValue) == [nil, nil, nil, nil, nil, [1], nil])
        #expect(all.map(\.objectValue) == [nil, nil, nil, nil, nil, nil, ["k": 1]])
        #expect(JSONValue.double(4).intValue == 4)
        #expect(JSONValue.double(.infinity).intValue == nil)
        #expect(JSONValue.double(1e300).intValue == nil)
    }

    @Test func writesTextWithSortedKeys() {
        let value: JSONValue = ["b": 1, "a": ["z": true, "y": nil], "c": "x/y"]
        #expect(value.jsonString() == #"{"a":{"y":null,"z":true},"b":1,"c":"x/y"}"#)
        #expect(
            value.jsonString(pretty: true) == """
                {
                  "a" : {
                    "y" : null,
                    "z" : true
                  },
                  "b" : 1,
                  "c" : "x/y"
                }
                """
        )
        #expect(JSONValue.string("line\nbreak \"quoted\"").jsonString() == #""line\nbreak \"quoted\"""#)
        // JSON has no way to write these.
        #expect(JSONValue.double(.nan).jsonString() == "null")
        #expect(JSONValue.array([.double(.infinity)]).jsonString() == "null")
    }

    @Test func parsesText() {
        #expect(JSONValue(jsonString: #"{"path": "a.txt", "start_line": 3}"#) == ["path": "a.txt", "start_line": 3])
        #expect(JSONValue(jsonString: "[]") == [])
        #expect(JSONValue(jsonString: "42") == 42)
        #expect(JSONValue(jsonString: "") == nil)
        #expect(JSONValue(jsonString: "{\"unfinished\": ") == nil)
        #expect(JSONValue(jsonString: Self.sample.jsonString()) == Self.sample)
        #expect(JSONValue(jsonString: Self.sample.jsonString(pretty: true)) == Self.sample)
    }

    @Test func isHashable() {
        let set: Set<JSONValue> = [1, 1, "1", [1], [1], ["a": 1], ["a": 1], nil, nil]
        #expect(set.count == 5)
    }
}
