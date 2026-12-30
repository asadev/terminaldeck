import Foundation
import JavaScriptCore

/// RFC 8785 needs ECMAScript's number formatting, including values between 1e-6 and 1e21.
/// The system formatter is shared under a lock; large imports must not create a VM for each hash.
public enum CloudSyncCanonical {
  private static let formatter = Formatter()
  public static func encode<T: Encodable>(_ value: T) throws -> Data {
    let json = try CloudCanonicalBytes.json(value)
    // s31: the encoder's bytes are put in order as they are; only what that does not cover goes the long way.
    if let bytes = try CloudCanonicalBytes.ordered(json, number: { try formatter.number($0) }) { return bytes }
    return try formatter.encode(NativeRPCValue.parseJSON(json))
  }
  /// Tests: the long way (every version before s31), which every answer of `encode` must equal byte for byte.
  static func encodeByValues<T: Encodable>(_ value: T) throws -> Data {
    try formatter.encode(NativeRPCValue.parseJSON(JSONEncoder().encode(value)))
  }
  private final class Formatter: @unchecked Sendable {
    private let lock = NSLock()
    private let context = JSContext()
    func number(_ number: Double) throws -> String {
      lock.lock()
      defer { lock.unlock() }
      return try autoreleasepool {
        guard number.isFinite, let context, let text = JSValue(double: number, in: context)?.toString() else { throw CloudFailure.invalidRequest }
        return text
      }
    }
    func encode(_ value: NativeRPCValue) throws -> Data {
      lock.lock()
      defer { lock.unlock() }
      guard let context else { throw CloudFailure.unavailable }
      return try autoreleasepool {
        func write(_ value: NativeRPCValue) throws -> String {
          switch value {
          case .null: return "null"
          case .bool(let bool): return bool ? "true" : "false"
          case .string(let string): return OrderedJSON.quote(string)
          case .number(let number):
            guard number.isFinite, let text = JSValue(double: number, in: context)?.toString() else { throw CloudFailure.invalidRequest }
            return text
          case .array(let array): return "[" + (try array.map(write)).joined(separator: ",") + "]"
          case .object(let fields):
            guard Set(fields.map(\.key)).count == fields.count else { throw CloudFailure.invalidRequest }
            return "{" + (try fields.sorted { $0.key.utf16.lexicographicallyPrecedes($1.key.utf16) }.map {
              OrderedJSON.quote($0.key) + ":" + (try write($0.value))
            }).joined(separator: ",") + "}"
          case .bytes, .missing: throw CloudFailure.invalidRequest
          }
        }
        return Data(try write(value).utf8)
      }
    }
  }
}

/// s31 (26 Dec 2026, measured): the canonical form of a 41 KB file piece was made by parsing the encoder's JSON twice into
/// values and writing it again character by character: 1.3 ms each time, about eight times per piece and as much again when
/// a pack was sealed and saved. That was two thirds of the processor time of sending. Here the encoder's bytes are copied
/// in one pass: fields are put in order, a text without escapes is copied whole.
enum CloudCanonicalBytes {
  static func json<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    return try encoder.encode(value)
  }
  /// nil: something only the long way answers (a field name that is not plain ASCII, a repeated name, a depth over 64,
  /// an escape the encoder does not write). `number` writes a number that is not a plain whole number of up to 15 digits.
  static func ordered(_ json: Data, number: (Double) throws -> String) throws -> Data? {
    guard json.count <= 67_108_864 else { return nil }
    return try json.withUnsafeBytes { raw -> Data? in
      guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
      var writer = Writer(base: base, count: raw.count)
      writer.out.reserveCapacity(raw.count + 16)
      guard try writer.value(depth: 0, number: number), writer.at == raw.count else { return nil }
      return Data(writer.out)
    }
  }
  private struct Writer {
    let base: UnsafePointer<UInt8>
    let count: Int
    var at = 0
    var out: [UInt8] = []
    init(base: UnsafePointer<UInt8>, count: Int) { self.base = base; self.count = count }

    mutating func copy(_ start: Int, _ end: Int) { out.append(contentsOf: UnsafeBufferPointer(start: base + start, count: end - start)) }

    mutating func value(depth: Int, number: (Double) throws -> String) throws -> Bool {
      guard depth <= 64, at < count else { return false }
      switch base[at] {
      case 0x22: return string()
      case 0x7B: return try object(depth: depth, number: number)
      case 0x5B:
        out.append(0x5B); at += 1
        if at < count, base[at] == 0x5D { out.append(0x5D); at += 1; return true }
        while true {
          guard try value(depth: depth + 1, number: number), at < count else { return false }
          let next = base[at]
          guard next == 0x2C || next == 0x5D else { return false }
          out.append(next); at += 1
          if next == 0x5D { return true }
        }
      case 0x74: return word("true")
      case 0x66: return word("false")
      case 0x6E: return word("null")
      default: return try digits(number)
      }
    }
    mutating func word(_ text: StaticString) -> Bool {
      let length = text.utf8CodeUnitCount
      guard at + length <= count, memcmp(base + at, text.utf8Start, length) == 0 else { return false }
      copy(at, at + length); at += length
      return true
    }
    mutating func digits(_ number: (Double) throws -> String) throws -> Bool {
      let start = at
      var whole = true
      while at < count {
        let byte = base[at]
        if byte >= 0x30, byte <= 0x39 { at += 1; continue }
        guard byte == 0x2D || byte == 0x2B || byte == 0x2E || byte == 0x65 || byte == 0x45 else { break }
        if byte != 0x2D || at != start { whole = false }
        at += 1
      }
      let first = start < at && base[start] == 0x2D ? start + 1 : start
      guard at > first else { return false }
      if whole, at - first <= 15, base[first] != 0x30 || (at - first == 1 && first == start) { copy(start, at); return true }
      guard let value = Double(String(decoding: UnsafeBufferPointer(start: base + start, count: at - start), as: UTF8.self)) else { return false }
      out.append(contentsOf: try number(value).utf8)
      return true
    }
    mutating func string() -> Bool {
      at += 1
      out.append(0x22)
      while at < count {
        guard let quote = memchr(base + at, 0x22, count - at) else { return false }
        let end = base.distance(to: quote.assumingMemoryBound(to: UInt8.self))
        guard let slash = memchr(base + at, 0x5C, end - at) else {
          copy(at, end); out.append(0x22); at = end + 1
          return true
        }
        let escape = base.distance(to: slash.assumingMemoryBound(to: UInt8.self))
        copy(at, escape)
        guard escape + 1 < count else { return false }
        at = escape + 2
        switch base[escape + 1] {
        case 0x22, 0x5C, 0x62, 0x66, 0x6E, 0x72, 0x74: copy(escape, escape + 2)
        case 0x2F: out.append(0x2F)
        case 0x75:
          // The encoder writes \u only for control characters; the canonical form has them in small letters.
          guard at + 4 <= count, base[at] == 0x30, base[at + 1] == 0x30, let high = Self.hex(base[at + 2]), let low = Self.hex(base[at + 3]) else { return false }
          let code = high << 4 | low
          guard code < 0x20, ![0x08, 0x09, 0x0A, 0x0C, 0x0D].contains(code) else { return false }
          copy(escape, escape + 4)
          out.append(Self.letters[Int(high)]); out.append(Self.letters[Int(low)])
          at += 4
        default: return false
        }
      }
      return false
    }
    static let letters = Array("0123456789abcdef".utf8)
    static func hex(_ byte: UInt8) -> UInt8? {
      switch byte {
      case 0x30...0x39: return byte - 0x30
      case 0x41...0x46: return byte - 0x37
      case 0x61...0x66: return byte - 0x57
      default: return nil
      }
    }
    private struct Field { let key: Int, keyEnd: Int, end: Int }
    mutating func object(depth: Int, number: (Double) throws -> String) throws -> Bool {
      out.append(0x7B); at += 1
      if at < count, base[at] == 0x7D { out.append(0x7D); at += 1; return true }
      let first = out.count
      var fields: [Field] = [], inOrder = true
      while true {
        guard at < count, base[at] == 0x22 else { return false }
        let key = out.count
        guard string() else { return false }
        let keyEnd = out.count
        // Field names are compared by UTF-16 units: the same as by bytes while they are plain ASCII.
        for index in (key + 1)..<(keyEnd - 1) where out[index] >= 0x80 || out[index] == 0x5C { return false }
        guard at < count, base[at] == 0x3A else { return false }
        out.append(0x3A); at += 1
        guard try value(depth: depth + 1, number: number), at < count else { return false }
        let field = Field(key: key, keyEnd: keyEnd, end: out.count)
        if let last = fields.last {
          let order = compare(last, field)
          if order == 0 { return false }
          if order > 0 { inOrder = false }
        }
        fields.append(field)
        let next = base[at]
        at += 1
        if next == 0x2C { out.append(0x2C); continue }
        guard next == 0x7D else { return false }
        break
      }
      if !inOrder {
        fields.sort { compare($0, $1) < 0 }
        for index in fields.indices.dropFirst() where compare(fields[index - 1], fields[index]) == 0 { return false }
        var arranged: [UInt8] = []
        arranged.reserveCapacity(out.count - first)
        for (index, field) in fields.enumerated() {
          if index > 0 { arranged.append(0x2C) }
          arranged.append(contentsOf: out[field.key..<field.end])
        }
        out.replaceSubrange(first..., with: arranged)
      }
      out.append(0x7D)
      return true
    }
    private func compare(_ a: Field, _ b: Field) -> Int {
      out.withUnsafeBufferPointer { bytes in
        // Without the closing quote: a name that begins another one comes first.
        let left = a.keyEnd - 1 - a.key, right = b.keyEnd - 1 - b.key
        let order = memcmp(bytes.baseAddress! + a.key, bytes.baseAddress! + b.key, min(left, right))
        return order != 0 ? Int(order) : left - right
      }
    }
  }
}
