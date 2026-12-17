import CryptoKit
import CoreFoundation
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A format reader, not a source discoverer. Only a configuration owner chooses which fields
/// are paths or protected values. Original documents never pass through this writer for custody.
public enum ArrivalPortableDocumentCodec {
  public enum Format: String, Codable, Sendable { case json, toml, mcp, plist }
  public enum Failure: Error, Equatable, Sendable {
    case malformed, duplicateField, missingField, overlappingFields, incompatibleFormat
    case staleSpan, invalidDeclaration, readbackMismatch
  }

  /// Numbers retain their spelling/precision. Dates and binary plist data cannot turn into strings.
  public indirect enum Value: Codable, Equatable, Sendable {
    case string(String), atom(String, String), data(Data), date(Date)
    case array([Value]), object([String: Value])
  }
  public struct Span: Codable, Equatable, Sendable {
    public let documentHash: String
    public let pointer: String
    public let lower: Int
    public let upper: Int
    public let tokenHash: String
    fileprivate init(documentHash: String, pointer: String, range: Range<Int>, bytes: Data) {
      self.documentHash = documentHash
      self.pointer = pointer
      lower = range.lowerBound
      upper = range.upperBound
      tokenHash = hash(bytes.subdata(in: range))
    }
  }
  public struct Document: Sendable {
    public let format: Format
    public let original: Data
    public let value: Value
    public let spans: [String: Span]
    fileprivate let statements: [Statement]
    fileprivate let plistFormat: PropertyListSerialization.PropertyListFormat?

    public func value(at pointer: String) throws -> Value {
      try ArrivalPortableDocumentCodec.value(value, parts: components(pointer))
    }
    public func originalToken(at pointer: String) throws -> Data {
      guard let span = spans[pointer] else {
        // Binary plists share objects. The exact original document, not a re-encoding of one
        // shared object, is the indivisible raw parent retained by the protected custody owner.
        _ = try value(at: pointer)
        return original
      }
      return try checkedToken(span)
    }
    public func checkedToken(_ span: Span) throws -> Data {
      guard span.documentHash == hash(original), spans[span.pointer] == span,
        span.lower >= 0, span.upper >= span.lower, span.upper <= original.count else { throw Failure.staleSpan }
      let token = original.subdata(in: span.lower..<span.upper)
      guard hash(token) == span.tokenHash else { throw Failure.staleSpan }
      return token
    }
    /// Retained settings arrays are atomic TOML sections. Resolve their parser-issued
    /// statement ordinal against this independent immutable parse, never by a guessed name.
    public func statementPointer(section: String, binding: String) throws -> String {
      let parts = try components(binding)
      guard format == .toml, parts.count >= 3, parts[0] == "$statement",
        let ordinal = Int(parts[1]), String(ordinal) == parts[1], ordinal >= 0 else { throw Failure.invalidDeclaration }
      let candidates = statements.filter { $0.pointer.hasPrefix(section + "/") }
      guard candidates.indices.contains(ordinal) else { throw Failure.staleSpan }
      let statement = candidates[ordinal]
      let tail = Array(parts.dropFirst(2))
      guard tail.starts(with: statement.keys) else { throw Failure.staleSpan }
      let pointer = statement.pointer + ArrivalPortableDocumentCodec.pointer(Array(tail.dropFirst(statement.keys.count)))
      _ = try value(at: pointer)
      return pointer
    }
  }
  fileprivate struct Statement: Sendable {
    let pointer: String
    let keys: [String]
  }

  public static func hash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  public static func pointer(_ parts: [String]) -> String {
    parts.map { "/" + $0.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }.joined()
  }
  public static func components(_ pointer: String) throws -> [String] {
    if pointer.isEmpty { return [] }
    guard pointer.hasPrefix("/") else { throw Failure.invalidDeclaration }
    return try pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map {
      let text = String($0)
      guard text.range(of: #"~(?![01])"#, options: .regularExpression) == nil else { throw Failure.invalidDeclaration }
      return text.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
    }
  }
  private static func value(_ root: Value, parts: [String]) throws -> Value {
    guard let first = parts.first else { return root }
    let child: Value
    switch root {
    case .object(let fields):
      guard let found = fields[first] else { throw Failure.missingField }
      child = found
    case .array(let values):
      guard let index = Int(first), String(index) == first, values.indices.contains(index) else { throw Failure.missingField }
      child = values[index]
    default: throw Failure.missingField
    }
    return try value(child, parts: Array(parts.dropFirst()))
  }
  private static func setting(_ root: Value, parts: [String], value: Value, create: Bool = false) throws -> Value {
    guard let first = parts.first else { return value }
    let rest = Array(parts.dropFirst())
    switch root {
    case .object(var fields):
      guard let child = fields[first] ?? (create ? .object([:]) : nil) else { throw Failure.missingField }
      fields[first] = try setting(child, parts: rest, value: value, create: create)
      return .object(fields)
    case .array(var values):
      guard let index = Int(first), String(index) == first, values.indices.contains(index) else { throw Failure.missingField }
      values[index] = try setting(values[index], parts: rest, value: value, create: create)
      return .array(values)
    default: throw Failure.missingField
    }
  }

  public static func read(_ bytes: Data, format: Format) throws -> Document {
    let tree: Value
    var ranges: [String: Range<Int>] = [:]
    var statements: [Statement] = []
    var plistFormat: PropertyListSerialization.PropertyListFormat?
    do {
      switch format {
      case .json, .mcp:
        var reader = JSONReader(bytes: Array(bytes))
        tree = try reader.read(pointer: "")
        reader.space()
        guard reader.at == bytes.count else { throw Failure.malformed }
        if format == .mcp { guard case .object = tree else { throw Failure.malformed } }
        ranges = reader.ranges
      case .toml:
        var reader = TOMLReader(bytes: Array(bytes))
        tree = try reader.document()
        ranges = reader.ranges
        statements = reader.statements
      case .plist:
        if bytes.starts(with: Data("bplist00".utf8)) { try BinaryPlistKeys.validate(bytes) }
        else {
          let delegate = PlistKeys()
          let parser = XMLParser(data: bytes)
          parser.shouldResolveExternalEntities = false
          parser.delegate = delegate
          guard parser.parse() else { throw Failure.malformed }
          guard !delegate.invalid else { throw Failure.duplicateField }
        }
        var encoding = PropertyListSerialization.PropertyListFormat.xml
        let raw = try PropertyListSerialization.propertyList(from: bytes, options: [], format: &encoding)
        guard encoding == .xml || encoding == .binary else { throw Failure.incompatibleFormat }
        tree = try plistValue(raw)
        plistFormat = encoding
      }
    } catch let failure as Failure { throw failure }
    catch { throw Failure.malformed }
    let digest = hash(bytes)
    return Document(format: format, original: bytes, value: tree,
      spans: Dictionary(uniqueKeysWithValues: ranges.map { key, range in
        (key, Span(documentHash: digest, pointer: key, range: range, bytes: bytes))
      }), statements: statements, plistFormat: plistFormat)
  }

  public static func replacing(_ document: Document, values: [String: Value]) throws -> Data {
    let pointers = Array(values.keys)
    for pointer in pointers {
      _ = try document.value(at: pointer)
      guard !pointers.contains(where: { $0 != pointer && (pointer.isEmpty || $0.hasPrefix(pointer + "/")) }) else { throw Failure.overlappingFields }
    }
    var tree = document.value
    for (pointer, replacement) in values { tree = try setting(tree, parts: components(pointer), value: replacement) }
    if document.format == .plist {
      guard let format = document.plistFormat else { throw Failure.incompatibleFormat }
      let bytes = try PropertyListSerialization.data(fromPropertyList: foundation(tree), format: format, options: 0)
      guard try read(bytes, format: .plist).value == tree else { throw Failure.readbackMismatch }
      return bytes
    }
    var bytes = document.original
    var edits: [(Range<Int>, Data)] = []
    var tokens: [String: Value] = [:]
    func collect(_ pointer: String, _ replacement: Value) throws {
      if document.spans[pointer] != nil { tokens[pointer] = replacement
        return }
      // A TOML table has no value token of its own. Keep its structural headers and redact
      // every child through independently parsed token spans, without reinterpreting a span.
      guard document.format == .toml else { throw Failure.missingField }
      let old = try document.value(at: pointer)
      switch (old, replacement) {
      case (.object(let before), .object(let after)):
        guard Set(before.keys) == Set(after.keys) else { throw Failure.invalidDeclaration }
        for (key, child) in after { try collect(pointer + Self.pointer([key]), child) }
      case (.array(let before), .array(let after)):
        guard before.count == after.count else { throw Failure.invalidDeclaration }
        for (index, child) in after.enumerated() { try collect(pointer + "/" + String(index), child) }
      default: throw Failure.invalidDeclaration
      }
    }
    for (pointer, replacement) in values { try collect(pointer, replacement) }
    for (pointer, replacement) in tokens {
      guard let span = document.spans[pointer] else { throw Failure.missingField }
      _ = try document.checkedToken(span)
      let token: Data
      if document.format == .toml { token = try tomlToken(replacement) }
      else { token = try jsonToken(replacement) }
      edits.append((span.lower..<span.upper, token))
    }
    for (range, token) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { bytes.replaceSubrange(range, with: token) }
    guard try read(bytes, format: document.format).value == tree else { throw Failure.readbackMismatch }
    return bytes
  }
  private static func jsonToken(_ value: Value) throws -> Data {
    switch value {
    case .string(let text): return try JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    case .atom(let type, let text) where ["jsonNumber", "bool", "null"].contains(type): return Data(text.utf8)
    case .array(let values): return Data("[".utf8) + Data(try values.map(jsonToken).joined(separator: Data(",".utf8))) + Data("]".utf8)
    case .object(let fields):
      let rows = try fields.keys.sorted().map { key -> Data in
        guard let value = fields[key] else { throw Failure.malformed }
        return try jsonToken(.string(key)) + Data(":".utf8) + jsonToken(value)
      }
      return Data("{".utf8) + Data(rows.joined(separator: Data(",".utf8))) + Data("}".utf8)
    default: throw Failure.incompatibleFormat
    }
  }
  private static func tomlToken(_ value: Value) throws -> Data {
    switch value {
    case .string: return try jsonToken(value)
    case .atom("toml", let text): return Data(text.utf8)
    case .array(let values): return Data("[".utf8) + Data(try values.map(tomlToken).joined(separator: Data(", ".utf8))) + Data("]".utf8)
    case .object(let fields):
      let rows = try fields.keys.sorted().map { key -> Data in
        guard let value = fields[key] else { throw Failure.malformed }
        return try jsonToken(.string(key)) + Data(" = ".utf8) + tomlToken(value)
      }
      return Data("{ ".utf8) + Data(rows.joined(separator: Data(", ".utf8))) + Data(" }".utf8)
    default: throw Failure.incompatibleFormat
    }
  }
  /// A typed, deterministic digest; no raw byte equality is assumed after a format projection.
  public static func normalizedHash(_ bytes: Data, format: Format) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let document = try read(bytes, format: format)
    return hash(Data(("td-portable-document-1\n" + format.rawValue + "\n").utf8) + (try encoder.encode(document.value)))
  }
  public static func verifyReadback(_ bytes: Data, expected: Data, format: Format) throws {
    guard try normalizedHash(bytes, format: format) == normalizedHash(expected, format: format) else { throw Failure.readbackMismatch }
  }

  /// Parse the observed destination independently. Neither original raw hashes nor an incoming
  /// descriptor attest to a normalized file on disk; the actual owner supplies its readback bytes.
  public static func verify(readback: Data, expected: Data, format: Format) throws {
    let observed = try read(readback, format: format)
    let required = try read(expected, format: format)
    guard observed.value == required.value else { throw Failure.readbackMismatch }
  }

  public static func replacing(_ document: Document, strings: [String: String],
    expectedSpans: [String: Span] = [:]) throws -> Data {
    for (pointer, span) in expectedSpans {
      guard strings[pointer] != nil, pointer == span.pointer else { throw Failure.staleSpan }
      _ = try document.checkedToken(span)
    }
    return try replacing(document, values: strings.mapValues(Value.string))
  }

  private static func plistValue(_ raw: Any) throws -> Value {
    if let bytes = raw as? Data { return .data(bytes) }
    if let date = raw as? Date { return .date(date) }
    if let string = raw as? String { return .string(string) }
    if let number = raw as? NSNumber {
      if CFGetTypeID(number) == CFBooleanGetTypeID() { return .atom("bool", number.boolValue ? "true" : "false") }
      return .atom(String(cString: number.objCType).contains("f") || String(cString: number.objCType).contains("d") ? "real" : "integer", number.stringValue)
    }
    if let values = raw as? [Any] { return .array(try values.map(plistValue)) }
    if let fields = raw as? [String: Any] { return .object(try fields.mapValues(plistValue)) }
    throw Failure.malformed
  }
  private static func foundation(_ value: Value) throws -> Any {
    switch value {
    case .string(let text): return text
    case .data(let data): return data
    case .date(let date): return date
    case .array(let values): return try values.map(foundation)
    case .object(let fields): return try fields.mapValues(foundation)
    case .atom("bool", let text): return text == "true"
    case .atom("integer", let text):
      if let value = Int64(text) { return NSNumber(value: value) }
      if let value = UInt64(text) { return NSNumber(value: value) }
      throw Failure.malformed
    case .atom("real", let text):
      guard let value = Double(text) else { throw Failure.malformed }
      return NSNumber(value: value)
    case .atom: throw Failure.malformed
    }
  }

  private struct JSONReader {
    let bytes: [UInt8]
    var at = 0
    var ranges: [String: Range<Int>] = [:]
    mutating func space() { while at < bytes.count, [9, 10, 13, 32].contains(bytes[at]) { at += 1 } }
    mutating func take(_ byte: UInt8) throws {
      space()
      guard at < bytes.count, bytes[at] == byte else { throw Failure.malformed }
      at += 1
    }
    mutating func string() throws -> String {
      space()
      let start = at
      try take(34)
      while at < bytes.count {
        if bytes[at] == 92 { at += 2
          continue }
        if bytes[at] == 34 {
          at += 1
          let raw = Data(bytes[start..<at])
          guard let text = try JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed) as? String else { throw Failure.malformed }
          return text
        }
        guard bytes[at] >= 32 else { throw Failure.malformed }
        at += 1
      }
      throw Failure.malformed
    }
    mutating func read(pointer: String) throws -> Value {
      space()
      let start = at
      guard at < bytes.count else { throw Failure.malformed }
      let result: Value
      switch bytes[at] {
      case 123:
        at += 1
        var fields: [String: Value] = [:]
        space()
        if at < bytes.count, bytes[at] != 125 {
          while true {
            let key = try string()
            guard fields[key] == nil else { throw Failure.duplicateField }
            try take(58)
            fields[key] = try read(pointer: pointer + ArrivalPortableDocumentCodec.pointer([key]))
            space()
            if at < bytes.count, bytes[at] == 125 { break }
            try take(44)
          }
        }
        try take(125)
        result = .object(fields)
      case 91:
        at += 1
        var values: [Value] = []
        space()
        if at < bytes.count, bytes[at] != 93 {
          while true {
            values.append(try read(pointer: pointer + "/" + String(values.count)))
            space()
            if at < bytes.count, bytes[at] == 93 { break }
            try take(44)
          }
        }
        try take(93)
        result = .array(values)
      case 34: result = .string(try string())
      default:
        while at < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[at]) { at += 1 }
        guard at > start else { throw Failure.malformed }
        let text = String(decoding: bytes[start..<at], as: UTF8.self)
        switch text {
        case "true", "false": result = .atom("bool", text)
        case "null": result = .atom("null", text)
        default:
          guard text.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else { throw Failure.malformed }
          result = .atom("jsonNumber", Self.canonicalNumber(text))
        }
      }
      ranges[pointer] = start..<at
      return result
    }
    private static func canonicalNumber(_ text: String) -> String {
      let negative = text.hasPrefix("-")
      let unsigned = negative ? String(text.dropFirst()) : text
      let sections = unsigned.lowercased().split(separator: "e", omittingEmptySubsequences: false)
      let significand = String(sections[0])
      let fraction = significand.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first?.count ?? 0
      var digits = significand.filter { $0 != "." }
      while digits.first == "0" { digits.removeFirst() }
      if digits.isEmpty { return "0" }
      var trailing = 0
      while digits.last == "0" { digits.removeLast()
        trailing += 1 }
      let exponent = sections.count == 2 ? String(sections[1]) : "0"
      return (negative ? "-" : "") + digits + "e" + add(exponent, trailing - fraction)
    }
    /// Exponents need no machine-integer conversion (nor a precision/size cap).
    private static func add(_ exponent: String, _ offset: Int) -> String {
      func clean(_ text: String) -> String {
        let result = text.drop(while: { $0 == "0" })
        return result.isEmpty ? "0" : String(result)
      }
      let a = clean(exponent.trimmingCharacters(in: CharacterSet(charactersIn: "+-")))
      let b = String(offset.magnitude)
      let aNegative = exponent.hasPrefix("-") && a != "0", bNegative = offset < 0
      let left = Array(a.utf8.reversed()), right = Array(b.utf8.reversed())
      if aNegative == bNegative {
        var carry = 0, digits: [UInt8] = []
        for index in 0..<max(left.count, right.count) {
          let sum = (index < left.count ? Int(left[index] - 48) : 0) + (index < right.count ? Int(right[index] - 48) : 0) + carry
          digits.append(UInt8(sum % 10 + 48))
            carry = sum / 10
        }
        if carry > 0 { digits.append(UInt8(carry + 48)) }
        let result = clean(String(decoding: digits.reversed(), as: UTF8.self))
        return (aNegative && result != "0" ? "-" : "") + result
      }
      let aGreater = a.count != b.count ? a.count > b.count : a >= b
      let larger = aGreater ? left : right, smaller = aGreater ? right : left
      var borrow = 0, digits: [UInt8] = []
      for index in larger.indices {
        var digit = Int(larger[index] - 48) - (index < smaller.count ? Int(smaller[index] - 48) : 0) - borrow
        borrow = digit < 0 ? 1 : 0
        if digit < 0 { digit += 10 }
        digits.append(UInt8(digit + 48))
      }
      let result = clean(String(decoding: digits.reversed(), as: UTF8.self))
      return ((aGreater ? aNegative : bNegative) && result != "0" ? "-" : "") + result
    }
  }

  /// This parser is independent of BackendArrivalAISettingsFields' TOML renderer. Byte ranges
  /// are issued from one immutable parse, including dotted keys, inline tables and array tables.
  private struct TOMLReader {
    let bytes: [UInt8]
    var at = 0
    var ranges: [String: Range<Int>] = [:]
    var root = Value.object([:])
    var arrays: Set<String> = []
    var headers: Set<String> = []
    var assigned: Set<String> = []
    var dottedTables: Set<String> = []
    var statements: [Statement] = []
    mutating func horizontal() { while at < bytes.count, bytes[at] == 32 || bytes[at] == 9 { at += 1 } }
    mutating func trivia() {
      while at < bytes.count {
        if [9, 10, 13, 32].contains(bytes[at]) { at += 1 }
        else if bytes[at] == 35 { while at < bytes.count, bytes[at] != 10 { at += 1 } }
        else { break }
      }
    }
    mutating func endLine() throws {
      horizontal()
      if at < bytes.count, bytes[at] == 35 { while at < bytes.count, bytes[at] != 10 { at += 1 } }
      if at < bytes.count, bytes[at] == 13 { at += 1 }
      guard at == bytes.count || bytes[at] == 10 else { throw Failure.malformed }
      if at < bytes.count { at += 1 }
    }
    mutating func document() throws -> Value {
      guard String(bytes: bytes, encoding: .utf8) != nil else { throw Failure.malformed }
      for (index, byte) in bytes.enumerated() {
        guard byte != 127, byte >= 32 || [9, 10, 13].contains(byte) else { throw Failure.malformed }
        if byte == 13 { guard index + 1 < bytes.count, bytes[index + 1] == 10 else { throw Failure.malformed } }
      }
      var table: [String] = []
      trivia()
      while at < bytes.count {
        if bytes[at] == 91 {
          at += 1
          let array = at < bytes.count && bytes[at] == 91
          if array { at += 1 }
          let names = try keys(until: 93)
          guard at < bytes.count, bytes[at] == 93 else { throw Failure.malformed }
          at += 1
          if array {
            guard at < bytes.count, bytes[at] == 93 else { throw Failure.malformed }
            at += 1
          }
          table = try resolved(names)
          let tablePath = pointer(table)
          guard !assigned.contains(where: { tablePath == $0 || tablePath.hasPrefix($0 + "/") }),
            !dottedTables.contains(tablePath) else { throw Failure.duplicateField }
          if array {
            let path = pointer(table)
            let existing: [Value]
            if arrays.contains(path) {
              guard case .array(let values) = try value(root, parts: table) else { throw Failure.malformed }
              existing = values
            } else {
              guard !headers.contains(path), try lookup(table) == nil else { throw Failure.duplicateField }
              existing = []
              arrays.insert(path)
            }
            root = try setting(root, parts: table, value: .array(existing + [.object([:])]), create: true)
            table.append(String(existing.count))
          } else {
            let path = pointer(table)
            guard !headers.contains(path), !assigned.contains(path), !arrays.contains(path) else { throw Failure.duplicateField }
            // Preserve implicit tables already populated by a child header.
            let existing = try lookup(table) ?? .object([:])
            guard case .object = existing else { throw Failure.duplicateField }
            root = try setting(root, parts: table, value: existing, create: true)
            headers.insert(path)
          }
          try endLine()
        } else {
          let names = try keys(until: 61)
          guard at < bytes.count, bytes[at] == 61 else { throw Failure.malformed }
          at += 1
          horizontal()
          let parts = table + names
          let path = pointer(parts)
          guard try lookup(parts) == nil,
            !assigned.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) else { throw Failure.duplicateField }
          let item = try token(parts: parts)
          root = try setting(root, parts: parts, value: item, create: true)
          assigned.insert(path)
          for count in 1..<names.count { dottedTables.insert(pointer(table + Array(names.prefix(count)))) }
          statements.append(Statement(pointer: path, keys: names))
          try endLine()
        }
        trivia()
      }
      return root
    }
    func lookup(_ parts: [String]) throws -> Value? {
      var current = root
      for part in parts {
        switch current {
        case .object(let fields): guard let next = fields[part] else { return nil }
          current = next
        case .array(let values):
          guard let index = Int(part), String(index) == part, values.indices.contains(index) else { return nil }
          current = values[index]
        default: throw Failure.duplicateField
        }
      }
      return current
    }
    func resolved(_ names: [String]) throws -> [String] {
      var result: [String] = []
      for (index, name) in names.enumerated() {
        result.append(name)
        if index < names.count - 1, arrays.contains(pointer(result)) {
          guard case .array(let values) = try value(root, parts: result), !values.isEmpty else { throw Failure.malformed }
          result.append(String(values.count - 1))
        }
      }
      return result
    }
    mutating func keys(until delimiter: UInt8) throws -> [String] {
      var names: [String] = []
      while true {
        horizontal()
        guard at < bytes.count else { throw Failure.malformed }
        let name: String
        if bytes[at] == 34 || bytes[at] == 39 { name = try string(multilineAllowed: false) }
        else {
          let start = at
          while at < bytes.count, (48...57).contains(bytes[at]) || (65...90).contains(bytes[at]) || (97...122).contains(bytes[at]) || [45, 95].contains(bytes[at]) { at += 1 }
          guard at > start else { throw Failure.malformed }
          name = String(decoding: bytes[start..<at], as: UTF8.self)
        }
        names.append(name)
        horizontal()
        guard at < bytes.count else { throw Failure.malformed }
        if bytes[at] == delimiter { return names }
        guard bytes[at] == 46 else { throw Failure.malformed }
        at += 1
      }
    }
    mutating func string(multilineAllowed: Bool = true) throws -> String {
      let quote = bytes[at]
      let triple = at + 2 < bytes.count && bytes[at + 1] == quote && bytes[at + 2] == quote
      guard multilineAllowed || !triple else { throw Failure.malformed }
      at += triple ? 3 : 1
      if triple, at < bytes.count {
        if bytes[at] == 10 { at += 1 }
        else if bytes[at] == 13, at + 1 < bytes.count, bytes[at + 1] == 10 { at += 2 }
      }
      var output: [UInt8] = []
      while at < bytes.count {
        let byte = bytes[at]
        if byte == quote {
          var count = 1
          while at + count < bytes.count, bytes[at + count] == quote { count += 1 }
          if !triple { at += 1
            return String(decoding: output, as: UTF8.self) }
          if count >= 3 {
            guard count <= 5 else { throw Failure.malformed }
            output.append(contentsOf: repeatElement(quote, count: count - 3))
            at += count
            return String(decoding: output, as: UTF8.self)
          }
        }
        guard (byte >= 32 || byte == 9 || (triple && [10, 13].contains(byte))), byte != 127 else { throw Failure.malformed }
        at += 1
        if byte == 13 {
          guard triple, at < bytes.count, bytes[at] == 10 else { throw Failure.malformed }
          at += 1
            output.append(10)
            continue
        }
        if byte != 92 || quote == 39 { output.append(byte)
          continue }
        guard at < bytes.count else { throw Failure.malformed }
        if triple, [9, 10, 13, 32].contains(bytes[at]) {
          horizontal()
          guard at < bytes.count, [10, 13].contains(bytes[at]) else { throw Failure.malformed }
          while at < bytes.count, [9, 10, 13, 32].contains(bytes[at]) { at += 1 }
          continue
        }
        let escape = bytes[at]
          at += 1
        switch escape {
        case 34, 92: output.append(escape)
        case 98: output.append(8)
        case 116: output.append(9)
        case 110: output.append(10)
        case 102: output.append(12)
        case 114: output.append(13)
        case 117, 85:
          let count = escape == 117 ? 4 : 8
          guard at <= bytes.count - count, let scalar = UInt32(String(decoding: bytes[at..<(at + count)], as: UTF8.self), radix: 16),
            let unicode = UnicodeScalar(scalar) else { throw Failure.malformed }
          output.append(contentsOf: String(unicode).utf8)
            at += count
        default: throw Failure.malformed
        }
      }
      throw Failure.malformed
    }
    mutating func token(parts: [String]) throws -> Value {
      horizontal()
      let start = at
      guard at < bytes.count else { throw Failure.malformed }
      let result: Value
      switch bytes[at] {
      case 34, 39: result = .string(try string())
      case 91:
        at += 1
          trivia()
        var values: [Value] = []
        while at < bytes.count, bytes[at] != 93 {
          values.append(try token(parts: parts + [String(values.count)]))
          trivia()
          if at < bytes.count, bytes[at] == 93 { break }
          guard at < bytes.count, bytes[at] == 44 else { throw Failure.malformed }
          at += 1
            trivia()
        }
        guard at < bytes.count, bytes[at] == 93 else { throw Failure.malformed }
        at += 1
          result = .array(values)
      case 123:
        at += 1
          horizontal()
        var table = Value.object([:])
        var closed: Set<String> = []
        while at < bytes.count, bytes[at] != 125 {
          let keys = try keys(until: 61)
          let keyPath = pointer(keys)
          guard !closed.contains(where: { keyPath == $0 || keyPath.hasPrefix($0 + "/") }) else { throw Failure.duplicateField }
          at += 1
          // Inline tables are closed values; duplicate dotted keys must not replace a sibling.
          var child = table
          for (index, key) in keys.enumerated() {
            guard case .object(let fields) = child else { throw Failure.duplicateField }
            if let next = fields[key] {
              guard index < keys.count - 1 else { throw Failure.duplicateField }
              child = next
            } else { child = .object([:]) }
          }
          let value = try token(parts: parts + keys)
          table = try setting(table, parts: keys, value: value, create: true)
          closed.insert(keyPath)
          horizontal()
          if at < bytes.count, bytes[at] == 125 { break }
          guard at < bytes.count, bytes[at] == 44 else { throw Failure.malformed }
          at += 1
            horizontal()
          guard at < bytes.count, bytes[at] != 125 else { throw Failure.malformed }
        }
        guard at < bytes.count, bytes[at] == 125 else { throw Failure.malformed }
        at += 1
          result = table
      default:
        while at < bytes.count, ![9, 10, 13, 35, 44, 93, 125].contains(bytes[at]) { at += 1 }
        var end = at
        while end > start, bytes[end - 1] == 32 { end -= 1 }
        guard end > start else { throw Failure.malformed }
        let text = String(decoding: bytes[start..<end], as: UTF8.self)
        guard validAtom(text) else { throw Failure.malformed }
        result = .atom("toml", text)
        at = end
      }
      ranges[pointer(parts)] = start..<at
      return result
    }
    func validAtom(_ text: String) -> Bool {
      if ["true", "false", "inf", "+inf", "-inf", "nan", "+nan", "-nan"].contains(text) { return true }
      let digit = "[0-9](?:_?[0-9])*"
      let decimal = "(?:0|[1-9](?:_?[0-9])*)"
      let patterns = [
        "^[+-]?" + decimal + "(?:\\." + digit + ")?(?:[eE][+-]?" + digit + ")?$",
        "^0x[0-9a-fA-F](?:_?[0-9a-fA-F])*$", "^0o[0-7](?:_?[0-7])*$", "^0b[01](?:_?[01])*$",
        #"^[0-9]{4}-[0-9]{2}-[0-9]{2}(?:[Tt ][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})?)?$"#,
        #"^[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?$"#
      ]
      guard let index = patterns.firstIndex(where: { text.range(of: $0, options: .regularExpression) != nil }) else { return false }
      if index < 4 { return true }
      let characters = Array(text.utf8)
      func number(_ start: Int, _ count: Int) -> Int {
        characters[start..<(start + count)].reduce(0) { $0 * 10 + Int($1 - 48) }
      }
      let timeStart: Int
      if index == 4 {
        let year = number(0, 4), month = number(5, 2), day = number(8, 2)
        guard (1...12).contains(month) else { return false }
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...days[month - 1]).contains(day) else { return false }
        if characters.count == 10 { return true }
        timeStart = 11
      } else { timeStart = 0 }
      guard number(timeStart, 2) <= 23, number(timeStart + 3, 2) <= 59,
        number(timeStart + 6, 2) <= 60 else { return false }
      if let offset = characters[(timeStart + 8)...].firstIndex(where: { $0 == 43 || $0 == 45 }) {
        guard number(offset + 1, 2) <= 23, number(offset + 4, 2) <= 59 else { return false }
      }
      return true
    }
  }

  private final class PlistKeys: NSObject, XMLParserDelegate {
    private var dictionaries: [Set<String>?] = []
    private var key: String?
    var invalid = false
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
      if elementName == "dict" { dictionaries.append([]) }
      if elementName == "array" { dictionaries.append(nil) }
      if elementName == "key" { key = "" }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if key != nil { key?.append(string) } }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
      guard key != nil else { return }
      guard let string = String(data: CDATABlock, encoding: .utf8) else {
        invalid = true
        return
      }
      key?.append(string)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
      if elementName == "key" {
        guard let key, let index = dictionaries.indices.last, var keys = dictionaries[index] else { invalid = true
          return }
        if !keys.insert(key).inserted { invalid = true }
        dictionaries[index] = keys
        self.key = nil
      }
      if elementName == "dict" || elementName == "array" {
        guard !dictionaries.isEmpty else { invalid = true
          return }
        dictionaries.removeLast()
      }
    }
    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { invalid = true }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { invalid = true }
  }

  /// Foundation erases duplicate dictionary keys. Inspect the binary object's key-reference
  /// vectors before adopting its decoded tree, including dictionaries not at the top level.
  private enum BinaryPlistKeys {
    static func validate(_ data: Data) throws {
      let bytes = Array(data)
      guard bytes.count >= 40, String(decoding: bytes.prefix(8), as: UTF8.self) == "bplist00" else { throw Failure.malformed }
      func integer(_ start: Int, _ width: Int) throws -> Int {
        guard (1...8).contains(width), start >= 0, start <= bytes.count - width else { throw Failure.malformed }
        var value: UInt64 = 0
        for byte in bytes[start..<(start + width)] { value = (value << 8) | UInt64(byte) }
        guard value <= UInt64(Int.max) else { throw Failure.malformed }
        return Int(value)
      }
      let trailer = bytes.count - 32
      let offsetSize = Int(bytes[trailer + 6]), refSize = Int(bytes[trailer + 7])
      let count = try integer(trailer + 8, 8), table = try integer(trailer + 24, 8)
      guard count > 0, (1...8).contains(offsetSize), (1...8).contains(refSize), table >= 8,
        table <= trailer, count <= (trailer - table) / offsetSize else { throw Failure.malformed }
      var offsets: [Int] = []
      for index in 0..<count {
        let offset = try integer(table + index * offsetSize, offsetSize)
        guard offset >= 8, offset < table else { throw Failure.malformed }
        offsets.append(offset)
      }
      func size(_ offset: Int) throws -> (Int, Int) {
        let low = Int(bytes[offset] & 15)
        if low < 15 { return (low, offset + 1) }
        guard offset + 1 < table, bytes[offset + 1] >> 4 == 1, bytes[offset + 1] & 15 <= 3 else { throw Failure.malformed }
        let width = 1 << Int(bytes[offset + 1] & 15)
        guard offset + 2 <= table - width else { throw Failure.malformed }
        return (try integer(offset + 2, width), offset + 2 + width)
      }
      func string(_ reference: Int) throws -> String {
        guard offsets.indices.contains(reference) else { throw Failure.malformed }
        let offset = offsets[reference], kind = bytes[offset] >> 4
        let (length, start) = try size(offset)
        let width = kind == 6 ? 2 : 1
        guard kind == 5 || kind == 6 || kind == 7, start <= table, length <= (table - start) / width,
          let text = String(data: Data(bytes[start..<(start + length * width)]), encoding: kind == 6 ? .utf16BigEndian : .utf8) else { throw Failure.malformed }
        return text
      }
      for offset in offsets where bytes[offset] >> 4 == 13 {
        let (length, start) = try size(offset)
        guard start <= table, length <= (table - start) / refSize / 2 else { throw Failure.malformed }
        var keys: Set<String> = []
        for index in 0..<length {
          let key = try string(integer(start + index * refSize, refSize))
          guard keys.insert(key).inserted else { throw Failure.duplicateField }
        }
      }
    }
  }
}
