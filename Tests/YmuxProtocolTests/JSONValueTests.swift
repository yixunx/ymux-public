import Foundation
import XCTest
@testable import YmuxProtocol

final class JSONValueTests: XCTestCase {
    /// `JSONSerialization` gives numbers and Booleans that cast to each other.
    func testNumbersAndBooleansFromJSONSerializationStayApart() throws {
        let json = #"{"zero": 0, "one": 1, "two": 2, "minus": -1, "oneAsFraction": 1.0, "half": 0.5, "yes": true, "no": false, "none": null, "text": "1", "list": [0, 1, true, false, {"deep": 1, "deepYes": true}]}"#
        let value = HostAPI.JSONValue(any: try JSONSerialization.jsonObject(with: Data(json.utf8)))
        let expected = HostAPI.JSONValue.object([
            "zero": .number(0), "one": .number(1), "two": .number(2), "minus": .number(-1), "oneAsFraction": .number(1), "half": .number(0.5),
            "yes": .bool(true), "no": .bool(false), "none": .null, "text": .string("1"),
            "list": .array([.number(0), .number(1), .bool(true), .bool(false), .object(["deep": .number(1), "deepYes": .bool(true)])]),
        ])
        XCTAssertEqual(value, expected)
        // The same as reading the JSON directly, and as a round trip through `any`.
        XCTAssertEqual(value, try JSONDecoder().decode(HostAPI.JSONValue.self, from: Data(json.utf8)))
        XCTAssertEqual(HostAPI.JSONValue(any: value.any), expected)
    }

    func testSwiftNumbersAndBooleansKeepTheirKind() {
        let values: [Any] = [0, 1, 1.0, Int64(1), UInt8(0), true, false, NSNumber(value: 1), NSNumber(value: true)]
        XCTAssertEqual(HostAPI.JSONValue(any: values),
                       .array([.number(0), .number(1), .number(1), .number(1), .number(0), .bool(true), .bool(false), .number(1), .bool(true)]))
    }
}
