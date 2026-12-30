import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s31 (26 Dec 2026): the canonical form is what is hashed, signed and compared between devices of every version, so the
/// quick way must give exactly the bytes of the long way (`encodeByValues`, `canonicalByValues`: the code before it).
final class CloudCanonicalBytesTests: XCTestCase {
  private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var z = state
      z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
      return z ^ (z >> 31)
    }
  }
  private static let texts = ["", "plain", "a/b\\/c", "line\nnext\r\tq\"uote", "\u{0}\u{1}\u{8}\u{b}\u{c}\u{1f}\u{7f}\u{80}\u{9f}", "\u{2028}\u{2029}\u{FFFD}\u{FFFF}",
    "é e\u{301} \u{C7A5}\u{1112}\u{1161}\u{11AB}", "اردو خبر", "family 👨‍👩‍👧‍👦 \u{10FFFF}", "\\u0041 \\", "]}{[,:\"", "\"", "\\"]
  private static let names = ["a", "b", "ab", "a!", "a b", "A", "", "zz", "data", "data2", "$bytes", "__proto__", "é", "e\u{301}", "\u{FF5E}", "😀", "k\"q", "k\\q", "k/q", "k\n", "10", "9"]
  private static let numbers: [Double] = [0, -0.0, 1, -1, 10, -10, 0.1, -0.5, 1e-7, 1.5e-7, 123_456.789, 1e15, 999_999_999_999_999, -999_999_999_999_999, 9_007_199_254_740_991,
    9_007_199_254_740_993, 1e20, 1e21, 1.7976931348623157e308, 5e-324, 1e16, 123_456_789_012_345_680, 100, 1e2, 0.000001, 0.0000001]
  private func random(_ depth: Int, _ generator: inout Seeded) -> NativeRPCValue {
    switch Int.random(in: 0..<(depth == 0 ? 5 : 8), using: &generator) {
    case 0: return .null
    case 1: return .bool(.random(using: &generator))
    case 2: return .number(Bool.random(using: &generator) ? Self.numbers.randomElement(using: &generator)! : Double(Int64.random(in: -5_000_000_000...5_000_000_000, using: &generator)) / [1, 8, 1000].randomElement(using: &generator)!)
    case 3, 4:
      return .string((0..<Int.random(in: 0...3, using: &generator)).map { _ in Self.texts.randomElement(using: &generator)! }.joined())
    case 5: return .array((0..<Int.random(in: 0...4, using: &generator)).map { _ in random(depth - 1, &generator) })
    default:
      // Names equal to Swift (composed and decomposed) are one name; every value the app makes has each once.
      var seen = Set<String>(), fields: [NativeRPCValue.Field] = []
      for _ in 0..<Int.random(in: 0...7, using: &generator) {
        let name = Self.names.randomElement(using: &generator)!
        if seen.insert(name).inserted { fields.append(.init(name, random(depth - 1, &generator))) }
      }
      return .object(fields)
    }
  }
  func testEveryValueHasTheBytesOfTheLongWay() throws {
    var generator = Seeded(state: 20_261_226)
    for round in 0..<20_000 {
      let value = CloudValue(random(4, &generator))
      XCTAssertEqual(try CloudSyncCanonical.encode(value), try CloudSyncCanonical.encodeByValues(value), "sync, value \(round)")
      XCTAssertEqual(try CloudWire.canonical(value), try CloudWire.canonicalByValues(value), "wire, value \(round)")
    }
    for text in Self.texts { XCTAssertEqual(try CloudSyncCanonical.encode(text), try CloudSyncCanonical.encodeByValues(text)) }
    for number in Self.numbers { XCTAssertEqual(try CloudSyncCanonical.encode([number]), try CloudSyncCanonical.encodeByValues([number]), "\(number)") }
    for number in [Int64.min, .max, 0, -1, 999_999_999_999_999, 1_000_000_000_000_000] { XCTAssertEqual(try CloudSyncCanonical.encode([number]), try CloudSyncCanonical.encodeByValues([number]), "\(number)") }
  }
  func testAQuotedTextIsTheSameByRunsAndReadsBack() throws {
    for text in Self.texts + (0..<0x20).map({ "x" + String(Unicode.Scalar($0)!) + "y" }) {
      let quoted = OrderedJSON.quote(text)
      XCTAssertEqual(OrderedJSON.parse(Data(quoted.utf8))?.string.map { Array($0.utf8) }, Array(text.utf8))
      // The rule of the older versions, character by character.
      var old = "\""
      for scalar in text.unicodeScalars {
        switch scalar {
        case "\"": old += "\\\""
        case "\\": old += "\\\\"
        case "\n": old += "\\n"
        case "\r": old += "\\r"
        case "\t": old += "\\t"
        case "\u{08}": old += "\\b"
        case "\u{0C}": old += "\\f"
        default: if scalar.value < 0x20 { old += String(format: "\\u%04x", scalar.value) } else { old.unicodeScalars.append(scalar) }
        }
      }
      XCTAssertEqual(Array(quoted.utf8), Array((old + "\"").utf8))
    }
  }
  func testWhatWasRefusedIsStillRefused() {
    XCTAssertThrowsError(try CloudSyncCanonical.encode([Double.nan]))
    XCTAssertThrowsError(try CloudSyncCanonical.encode(CloudValue(.missing)))
    XCTAssertThrowsError(try CloudSyncCanonical.encode(CloudValue(.object([.init("a", .null), .init("a", .null)]))))
    var deep = NativeRPCValue.array([])
    for _ in 0..<66 { deep = .array([deep]) }
    XCTAssertThrowsError(try CloudSyncCanonical.encode(CloudValue(deep)))
    XCTAssertThrowsError(try CloudWire.canonical(CloudValue(deep)))
  }
}
