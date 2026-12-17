import Foundation
import XCTest
import TerminalDeckNativeCore

/// 15 Dec (CPU snapshot of 0.23.6.15): `parseJSON` builds each object in one field array instead of one `setting`
/// per key. The answer must stay exactly what the old per-key `setting` built: same keys, same order, a repeated key
/// at its first position with its last value and its later spelling, nesting, `__proto__` and `$bytes` as before.
final class R12RPCValueConvertTests: XCTestCase {
    /// The old conversion, kept here as the reference: one `setting` per key.
    private func reference(_ value: OrderedJSON, decodeBytes: Bool) -> NativeRPCValue {
        switch value {
        case .null: return .null
        case .bool(let value): return .bool(value)
        case .number(let value): return .number(value)
        case .string(let value): return .string(value)
        case .array(let value): return .array(value.map { reference($0, decodeBytes: decodeBytes) })
        case .object(let fields):
            if decodeBytes, fields.count == 1, fields[0].key == "$bytes", let text = fields[0].value.string, let bytes = Data(base64Encoded: text) {
                return .bytes(bytes)
            }
            var result = NativeRPCValue.object([])
            for field in fields where !decodeBytes || field.key != "__proto__" {
                result = result.setting(field.key, reference(field.value, decodeBytes: decodeBytes))
            }
            return result
        }
    }

    private func assertSameAsBefore(_ text: String, decodeBytes: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
        let data = Data(text.utf8)
        let parsed = try NativeRPCValue.parseJSON(data, decodeBytes: decodeBytes)
        let ordered = try XCTUnwrap(OrderedJSON.parse(data), file: file, line: line)
        let expected = reference(ordered, decodeBytes: decodeBytes)
        XCTAssertEqual(parsed, expected, file: file, line: line)
        // Byte for byte, so a key's spelling counts too (String equality alone treats é and e + accent as one key).
        XCTAssertEqual(try parsed.encodedJSON(), try expected.encodedJSON(), file: file, line: line)
        XCTAssertEqual(try parsed.encodedJSON(pretty: true), try expected.encodedJSON(pretty: true), file: file, line: line)
    }

    func testManyKeysWithRepeatsKeepFirstPlaceAndLastValue() throws {
        var parts = (0..<600).map { #""k\#($0)":\#($0)"# }
        parts.insert(#""k3":"again""#, at: 300)
        parts.append(#""k599":{"inner":true}"#)
        parts.append(#""k0":null"#)
        let text = "{" + parts.joined(separator: ",") + "}"
        try assertSameAsBefore(text)
        let parsed = try NativeRPCValue.parseJSON(Data(text.utf8))
        let fields = try XCTUnwrap(parsed.fields)
        XCTAssertEqual(fields.count, 600)
        XCTAssertEqual(fields.map(\.key), (0..<600).map { "k\($0)" })
        XCTAssertEqual(parsed["k3"], .string("again"))
        XCTAssertEqual(parsed["k0"], .null)
        XCTAssertEqual(parsed["k599"]["inner"], .bool(true))
        XCTAssertEqual(parsed["k42"], .number(42))
    }

    func testSmallObjectsWithRepeatsAndNesting() throws {
        let text = #"{"a":1,"b":[{"x":1,"y":2,"x":3},{"z":{"deep":{"deeper":[1,{"q":"r","q":"s"}]}}}],"a":{"c":true},"d":"e"}"#
        try assertSameAsBefore(text)
        let parsed = try NativeRPCValue.parseJSON(Data(text.utf8))
        XCTAssertEqual(parsed.fields?.map(\.key), ["a", "b", "d"])
        XCTAssertEqual(parsed["a"], .object([.init("c", .bool(true))]))
        XCTAssertEqual(parsed["b"].elements?.first, .object([.init("x", .number(3)), .init("y", .number(2))]))
        XCTAssertEqual(parsed["b"].elements?.last?["z"]["deep"]["deeper"].elements?.last, .object([.init("q", .string("s"))]))
    }

    func testEquivalentKeySpellingsBehaveAsBeforeInSmallAndLargeObjects() throws {
        let composed = "\u{00E9}", decomposed = "e\u{0301}"
        let small = "{\"\(composed)\":1,\"x\":2,\"\(decomposed)\":3}"
        try assertSameAsBefore(small)
        let large = "{\"\(composed)\":1," + (0..<40).map { "\"k\($0)\":\($0)" }.joined(separator: ",") + ",\"\(decomposed)\":3}"
        try assertSameAsBefore(large)
    }

    func testLargeNestedDocumentLikeAnAccountFile() throws {
        let projects = (0..<120).map { index in
            "\"/Users/someone/project-\(index)\":{\"allowedTools\":[],\"history\":[\(index)],\"mcpServers\":{},\"hasTrustDialogAccepted\":true,\"lastCost\":\(index).5,\"lastCost\":\(index)}"
        }.joined(separator: ",")
        let options = (0..<30).map { "{\"value\":\"claude-model-\($0)\",\"label\":\"Model \($0)\",\"description\":\"Model \($0) · fast\"}" }.joined(separator: ",")
        let text = "{\"numStartups\":9,\"projects\":{\(projects)},\"additionalModelOptionsCache\":[\(options)],\"numStartups\":10}"
        try assertSameAsBefore(text)
        let parsed = try NativeRPCValue.parseJSON(Data(text.utf8))
        XCTAssertEqual(parsed.fields?.map(\.key), ["numStartups", "projects", "additionalModelOptionsCache"])
        XCTAssertEqual(parsed["numStartups"], .number(10))
        XCTAssertEqual(parsed["projects"].fields?.count, 120)
        XCTAssertEqual(parsed["projects"]["/Users/someone/project-7"]["lastCost"], .number(7))
        XCTAssertEqual(parsed["additionalModelOptionsCache"].elements?.count, 30)
    }

    func testDecodeBytesStillDropsProtoAndOpensBytes() throws {
        let many = (0..<20).map { "\"f\($0)\":{\"$bytes\":\"AQID\"}" }.joined(separator: ",")
        let text = "{\"__proto__\":{\"bad\":1},\"keep\":{\"$bytes\":\"AQID\"},\(many),\"__proto__\":2,\"keep\":{\"__proto__\":3,\"ok\":4}}"
        try assertSameAsBefore(text, decodeBytes: true)
        try assertSameAsBefore(text, decodeBytes: false)
        let parsed = try NativeRPCValue.parseJSON(Data(text.utf8), decodeBytes: true)
        XCTAssertFalse(parsed.has("__proto__"))
        XCTAssertEqual(parsed["f3"], .bytes(Data([1, 2, 3])))
        XCTAssertEqual(parsed["keep"], .object([.init("ok", .number(4))]))
        XCTAssertEqual(parsed.fields?.first?.key, "keep")
    }
}
