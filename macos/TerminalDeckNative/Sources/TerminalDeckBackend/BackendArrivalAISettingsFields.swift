import Foundation
import TerminalDeckNativeCore

/// Format adapters keep unknown settings. TOML values are lossless tokens, not guessed JSON types.
public enum BackendArrivalAISettingsFields {
  public enum Format: String, Codable, Sendable { case json, toml, asset }
  public enum Failure: Error, Equatable, Sendable {
    case malformed, duplicateField, incompatibleFormat, invalidStamp, missingBinding, unsafeAuthentication
  }

  public struct Field: Codable, Equatable, Sendable {
    public var value: CloudValue
    public var changedAt: Int64
    public var by: String
    public var bindings: [Binding]
    /// A setting this device held and its file no longer has. It travels with its stamp so the
    /// newer change wins on every device, and it is never written into a file.
    public var removed: Bool?
    public var isRemoved: Bool { removed == true }
    public init(value: CloudValue, changedAt: Int64, by: String, bindings: [Binding] = []) {
      self.value = value
      self.changedAt = changedAt
      self.by = by
      self.bindings = bindings
    }
    public static func removal(changedAt: Int64, by: String) -> Field {
      var field = Field(value: CloudValue(.null), changedAt: changedAt, by: by)
      field.removed = true
      return field
    }
  }
  /// The values a file shows, and the settings it must leave out.
  public static func live(_ fields: [String: Field]) -> [String: CloudValue] {
    fields.filter { !$0.value.isRemoved }.mapValues(\.value)
  }
  public static func removed(_ fields: [String: Field]) -> Set<String> {
    Set(fields.filter { $0.value.isRemoved }.keys)
  }

  public struct Command: Codable, Equatable, Sendable {
    public let tool: ToolRef
    public let arguments: [PortableArg]
    public let syntax: PathField.Syntax
    public init(tool: ToolRef, arguments: [PortableArg], syntax: PathField.Syntax = .posixArgv) {
      self.tool = tool
      self.arguments = arguments
      self.syntax = syntax
    }
  }

  /// Pointers inside a field are relative JSON pointers; the empty pointer means the entire value.
  public enum Projection: Codable, Equatable, Sendable {
    case path(PortablePath)
    case command(Command)
    case secret(String)
    /// Only the hook lifecycle owner may produce this device's endpoint command.
    case instanceHook(String)
  }
  public struct Binding: Codable, Equatable, Sendable {
    public let pointer: String
    public let projection: Projection
    public init(pointer: String, projection: Projection) {
      self.pointer = pointer
      self.projection = projection
    }
  }

  public struct Parsed: Sendable {
    public let format: Format
    public let original: Data
    public let values: [String: CloudValue]
    fileprivate let slots: [Slot]
    fileprivate let headers: [Header]
  }
  fileprivate struct Header: Sendable {
    let name: [String]
    let start: Int
    let nameRange: Range<Int>
    let end: Int
  }
  fileprivate struct Slot: Sendable {
    let pointer: String
    let key: [String]
    let keyRange: Range<Int>
    let table: [String]
    let value: Range<Int>
    let statement: Range<Int>
  }

  public static func parse(_ bytes: Data, format: Format) throws -> Parsed {
    switch format {
    case .json:
      let root = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count).raw
      guard root.fields != nil else { throw Failure.malformed }
      var values: [String: CloudValue] = [:]
      flatten(root, pointer: "", into: &values)
      return Parsed(format: format, original: bytes, values: values, slots: [], headers: [])
    case .toml: return try parseTOML(bytes)
    case .asset: throw Failure.incompatibleFormat
    }
  }

  /// Objects merge by leaf. Arrays are one setting: merging indices could invent a new hook/permission list.
  private static func flatten(_ value: NativeRPCValue, pointer: String, into values: inout [String: CloudValue]) {
    if let fields = value.fields, !fields.isEmpty {
      for field in fields { flatten(field.value, pointer: pointer + "/" + escape(field.key), into: &values) }
    } else { values[pointer] = CloudValue(value) }
  }

  public static func merge(_ local: [String: Field], _ incoming: [String: Field]) throws -> [String: Field] {
    var result = local
    for (key, candidate) in incoming {
      try validate(candidate)
      if let current = result[key] {
        try validate(current)
        if candidate.changedAt < current.changedAt { continue }
        if candidate.changedAt == current.changedAt {
          if candidate.by.utf16.lexicographicallyPrecedes(current.by.utf16) { continue }
          if candidate.by == current.by {
            guard candidate == current else { throw CloudFailure.idReused }
            continue
          }
        }
      }
      result[key] = candidate
    }
    // An old scalar and a newer nested setting cannot coexist in one document. Keep the loser
    // in the caller's version store rather than silently dropping either field here.
    let keys = result.keys.filter { result[$0]?.isRemoved != true }.sorted()
    for key in keys where keys.contains(where: { $0 != key && $0.hasPrefix(key + "/") }) {
      if result[key]?.value.raw == .object([]) { result.removeValue(forKey: key) }
      else { throw CloudFailure.versionChanged }
    }
    return result
  }

  public static func validate(_ field: Field) throws {
    guard field.changedAt >= 0, field.changedAt <= 9_007_199_254_740_991, !field.by.isEmpty,
          Set(field.bindings.map(\.pointer)).count == field.bindings.count,
          field.removed != false, !field.isRemoved || (field.bindings.isEmpty && field.value == CloudValue(.null)) else { throw Failure.invalidStamp }
    _ = try CloudWire.canonical(field)
    for binding in field.bindings { _ = try components(binding.pointer) }
  }

  /// Render a union against this device's document, retaining TOML comments and opaque tokens.
  /// A field missing from a file is a removal only when this device held it; removed fields are left out.
  public static func render(_ parsed: Parsed, values: [String: CloudValue], omitted: Set<String> = []) throws -> Data {
    switch parsed.format {
    case .json:
      var tree = NativeRPCValue.object([])
      for key in values.keys.sorted() where !omitted.contains(key) {
        guard let value = values[key] else { throw Failure.malformed }
        tree = try setting(tree, pointer: key, value: value.raw, create: true)
      }
      return try CloudWire.canonical(CloudValue(tree))
    case .toml:
      var bytes = parsed.original
      var edits: [(Range<Int>, Data)] = []
      var prefix = Data(), suffix = Data()
      for slot in parsed.slots {
        if omitted.contains(slot.pointer) { edits.append((slot.statement, Data())) }
        else if let value = values[slot.pointer] {
          let wasSection = parsed.values[slot.pointer]?.raw["tomlSection"].string != nil
          let isSection = value.raw["tomlSection"].string != nil
          if wasSection && !isSection {
            edits.append((slot.statement, Data()))
            let key = try components(slot.pointer).map(tomlKey).joined(separator: ".")
            prefix += Data((key + " = ").utf8) + (try tomlBytes(value)) + Data("\n".utf8)
          } else if !wasSection && isSection {
            edits.append((slot.statement, Data()))
            suffix += Data("\n".utf8) + (try tomlBytes(value))
          } else {
            // A list of tables counts the line break above it as its own text. The other text may have none.
            let text = try tomlBytes(value)
            let joins = slot.value.lowerBound < slot.statement.lowerBound && text.first.map { $0 != 10 && $0 != 13 } ?? false
            edits.append((slot.value, joins ? Data([10]) + text : text))
          }
        }
      }
      for edit in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { bytes.replaceSubrange(edit.0, with: edit.1) }
      bytes = prefix + bytes + suffix
      let known = Set(parsed.slots.map(\.pointer))
      // Insert at the longest existing table prefix. Dotted keys also cover a missing table,
      // so neither an empty table nor an implicit table is accidentally redefined.
      let additions = values.keys.filter { !known.contains($0) && !omitted.contains($0) }.sorted()
      if !additions.isEmpty {
        let reparsed = try parseTOML(bytes)
        var groups: [[String]: [([String], CloudValue)]] = [:]
        for pointer in additions {
          let parts = try components(pointer)
          guard !parts.isEmpty, let value = values[pointer] else { throw Failure.malformed }
          if value.raw["tomlSection"].string != nil {
            bytes += Data("\n".utf8) + (try tomlBytes(value))
          } else {
            let parents = Array(parts.dropLast())
            let table = reparsed.headers.map(\.name).filter { parents.starts(with: $0) }.max(by: { $0.count < $1.count }) ?? []
            groups[table, default: []].append((Array(parts.dropFirst(table.count)), value))
          }
        }
        var insertions: [(Int, Data)] = []
        for (table, fields) in groups {
          let existing = reparsed.slots.filter { $0.table == table && reparsed.values[$0.pointer]?.raw["tomlSection"].string == nil }
          let offset = existing.last?.statement.upperBound ?? reparsed.headers.first(where: { $0.name == table })?.end ?? 0
          var text = "\n"
          for (key, value) in fields {
            text += try key.map(tomlKey).joined(separator: ".") + " = " + String(decoding: tomlBytes(value), as: UTF8.self) + "\n"
          }
          insertions.append((offset, Data(text.utf8)))
        }
        for insertion in insertions.sorted(by: { a, b in
          a.0 == b.0 ? a.1.lexicographicallyPrecedes(b.1) : a.0 > b.0
        }) { bytes.insert(contentsOf: insertion.1, at: insertion.0) }
      }
      _ = try parseTOML(bytes)
      return bytes
    case .asset: throw Failure.incompatibleFormat
    }
  }

  /// Renames setting names (TOML table headers and keys, JSON object keys) and changes nothing else in the file.
  /// `change` gets the whole name and answers the new one, the same one (nothing changes) or nil (the setting leaves
  /// the file). `written` is true for a line in exactly the form `render` adds, which no AI program writes itself.
  /// A new name the file already uses is never written twice: the setting that is there stays.
  static func renamingKeys(_ bytes: Data, format: Format, _ change: (_ name: [String], _ written: Bool) throws -> [String]?) throws -> Data {
    switch format {
    case .asset: throw Failure.incompatibleFormat
    case .json:
      let root = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count).raw
      var changed = false
      func walk(_ value: NativeRPCValue, _ path: [String]) throws -> NativeRPCValue {
        guard let fields = value.fields else { return value }
        let names = Set(fields.map(\.key))
        var output: [NativeRPCValue.Field] = [], used = Set<String>()
        for field in fields {
          guard let next = try change(path + [field.key], false)?.last else { changed = true; continue }
          if next != field.key {
            changed = true
            guard !names.contains(next), !used.contains(next) else { continue }
          }
          used.insert(next)
          output.append(.init(next, try walk(field.value, path + [field.key])))
        }
        return .object(output)
      }
      let renamed = try walk(root, [])
      return changed ? try CloudWire.canonical(CloudValue(renamed)) : bytes
    case .toml:
      let parsed = try parseTOML(bytes), b = Array(bytes)
      func written(_ slot: Slot) throws -> Bool {
        let line = String(decoding: b[slot.statement], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return try line == slot.key.map(tomlKey).joined(separator: ".") + " = " + String(decoding: b[slot.value], as: UTF8.self)
      }
      /// The name as the file writes it; only a changed part gets new text.
      func text(_ old: [String], _ new: [String], _ range: Range<Int>) throws -> Data {
        let pieces = try separators(Array(b[range]), delimiter: 46) + [range.count]
        guard pieces.count == old.count, new.count == old.count else { return Data(try new.map(tomlKey).joined(separator: ".").utf8) }
        var output: [String] = [], from = 0
        for (index, end) in pieces.enumerated() {
          let raw = String(decoding: b[(range.lowerBound + from)..<(range.lowerBound + end)], as: UTF8.self)
          output.append(try old[index] == new[index] ? raw : tomlKey(new[index])); from = end + 1
        }
        return Data(output.joined(separator: ".").utf8)
      }
      /// The tables a dotted key makes by itself: TOML refuses a header for one of them.
      func made(_ name: [String], below table: Int) -> [[String]] {
        name.count - 1 > table ? ((table + 1)...(name.count - 1)).map { Array(name.prefix($0)) } : []
      }
      var edits: [(Range<Int>, Data)] = []
      var tables = Set(parsed.headers.map(\.name)), taken = Set(parsed.slots.map(\.pointer))
      var dotted = Set(parsed.slots.flatMap { made($0.table + $0.key, below: $0.table.count) })
      var renamed: [[String]: [String]] = [:], dropped = Set<[String]>()
      for header in parsed.headers {
        let next = try change(header.name, false)
        if next == header.name { continue }
        if let next, !tables.contains(next), !dotted.contains(next) {
          tables.insert(next); renamed[header.name] = next
          edits.append((header.nameRange, try text(header.name, next, header.nameRange)))
        } else { dropped.insert(header.name); edits.append((header.start..<header.end, Data())) }
      }
      for slot in parsed.slots {
        if dropped.contains(slot.table) { edits.append((slot.statement, Data())); continue }
        let name = slot.table + slot.key
        guard let next = try change(name, written(slot)) else { edits.append((slot.statement, Data())); continue }
        // An array of tables is one setting with its header repeated inside: its name stays.
        guard next != name, parsed.values[slot.pointer]?.raw["tomlSection"].string == nil else { continue }
        let table = renamed[slot.table] ?? slot.table
        guard next.starts(with: table), next.count > table.count else { continue }
        let key = Array(next.dropFirst(table.count))
        if key == slot.key { continue }
        let parents = made(next, below: table.count)
        guard !taken.contains(pointer(next)), !parents.contains(where: tables.contains) else { edits.append((slot.statement, Data())); continue }
        taken.insert(pointer(next)); dotted.formUnion(parents)
        edits.append((slot.keyRange, try text(slot.key, key, slot.keyRange)))
      }
      guard !edits.isEmpty else { return bytes }
      var output = bytes
      for edit in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { output.replaceSubrange(edit.0, with: edit.1) }
      _ = try parseTOML(output)
      return output
    }
  }

  /// Projection happens only at declared leaves, including leaves inside atomic arrays.
  public static func setting(_ root: NativeRPCValue, pointer: String, value: NativeRPCValue, create: Bool = false) throws -> NativeRPCValue {
    try set(root, parts: components(pointer), value: value, create: create)
  }
  private static func set(_ root: NativeRPCValue, parts: [String], value: NativeRPCValue, create: Bool) throws -> NativeRPCValue {
    guard let first = parts.first else { return value }
    let rest = Array(parts.dropFirst())
    if var array = root.elements {
      guard let index = Int(first), String(index) == first, array.indices.contains(index) else { throw Failure.missingBinding }
      array[index] = try set(array[index], parts: rest, value: value, create: create)
      return .array(array)
    }
    guard root.fields != nil || (create && root == .missing) else { throw Failure.missingBinding }
    let child = root[first]
    guard create || child != .missing else { throw Failure.missingBinding }
    return try root.setting(first, set(child, parts: rest, value: value, create: create))
  }
  public static func components(_ pointer: String) throws -> [String] {
    if pointer.isEmpty { return [] }
    guard pointer.hasPrefix("/") else { throw Failure.malformed }
    return try pointer.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { piece in
      let text = String(piece)
      guard text.range(of: #"~(?![01])"#, options: .regularExpression) == nil else { throw Failure.malformed }
      return text.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
    }
  }
  public static func utf16Less(_ left: String, _ right: String) -> Bool { left.utf16.lexicographicallyPrecedes(right.utf16) }
  public static func escape(_ text: String) -> String { text.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1") }
  public static func pointer(_ parts: [String]) -> String { parts.isEmpty ? "" : "/" + parts.map(escape).joined(separator: "/") }

  public static func isRotatingAuthentication(_ key: String) -> Bool {
    let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
    return ["refreshtoken", "claudeaioauth", "oauthcreds"].contains(normalized)
  }
  public static func isStaticSecret(_ key: String) -> Bool {
    let normalized = key.lowercased().filter { $0.isLetter || $0.isNumber }
    return ["apikey", "token", "secret", "password", "passwd", "credential", "authorization", "bearer", "privatekey"].contains { normalized.contains($0) }
  }
  public static func tomlToken(_ raw: String) -> CloudValue { CloudValue(.object([.init("toml", .string(raw))])) }
  public static func tomlBytes(_ value: CloudValue) throws -> Data {
    guard let raw = value.raw["toml"].string ?? value.raw["tomlSection"].string else { throw Failure.malformed }
    return Data(raw.utf8)
  }
  public static func isStringToken(_ value: CloudValue) throws -> Bool {
    guard value.raw["tomlSection"].string == nil else { return false }
    let token = String(decoding: try tomlBytes(value), as: UTF8.self)
    return token.hasPrefix("\"") || token.hasPrefix("'")
  }
  public static func tomlString(_ value: CloudValue) throws -> String? {
    guard value.raw["tomlSection"].string == nil else { return nil }
    let token = String(decoding: try tomlBytes(value), as: UTF8.self)
    if token.hasPrefix("\""), !token.hasPrefix("\"\"\"") {
      do { return try CloudWire.decode(CloudValue.self, from: Data(token.utf8), maximumBytes: token.utf8.count).raw.string }
      catch { return nil } // TOML has escapes that JSON does not; an opaque value still travels losslessly.
    }
    if token.hasPrefix("'"), token.hasSuffix("'"), !token.hasPrefix("'''") { return String(token.dropFirst().dropLast()) }
    return nil
  }
  public static func stringToken(_ value: String) throws -> CloudValue {
    tomlToken(String(decoding: try CloudWire.canonical(CloudValue(.string(value))), as: UTF8.self))
  }
  /// A deliberately small argv reader. Shell programs (pipes, substitutions, assignments) require
  /// a declaration from their existing format owner; they are never guessed or executed here.
  public static func posixWords(_ text: String) throws -> [String] {
    var words: [String] = [], current = "", quote: Character? = nil, escaped = false, started = false
    for character in text {
      if escaped {
        if quote == "\"", !"\"\\$`\n".contains(character) { current.append("\\") }
        current.append(character); escaped = false; started = true; continue
      }
      if let q = quote {
        if (q == "'" && character == "$") || (q == "\"" && character == "`") { throw Failure.missingBinding }
        if character == q { quote = nil }
        else if character == "\\" && q == "\"" { escaped = true }
        else { current.append(character) }
        started = true
      } else if character == "'" || character == "\"" { quote = character; started = true }
      else if character == "\\" { escaped = true; started = true }
      else if character == " " || character == "\t" {
        if started { words.append(current); current = ""; started = false }
      } else {
        guard !";|&<>`#*?[\r\n".contains(character) else { throw Failure.missingBinding }
        current.append(character); started = true
      }
    }
    guard quote == nil, !escaped else { throw Failure.missingBinding }
    if started { words.append(current) }
    guard !words.isEmpty else { throw Failure.missingBinding }
    // A dynamic project argument is the sole supported expansion, projected by the owning adapter.
    for word in words where word.contains("$") {
      guard word.hasPrefix("${CLAUDE_PROJECT_DIR}/"), !word.dropFirst("${CLAUDE_PROJECT_DIR}/".count).contains("$") else { throw Failure.missingBinding }
    }
    return words
  }
  /// Only syntactic inline-table keys are credential names. Quoted prose and array strings
  /// mentioning a token assignment must never become authentication exclusions.
  public static func assignmentKeys(_ text: String) -> [String] {
    let bytes = Array(text.utf8)
    var i = 0, result: [String] = []
    while i < bytes.count {
      if bytes[i] == 35 { while i < bytes.count && bytes[i] != 10 { i += 1 }; continue }
      let start = i
      var candidate: String?
      if bytes[i] == 34 || bytes[i] == 39 {
        let q = bytes[i]
        let triple = i + 2 < bytes.count && bytes[i + 1] == q && bytes[i + 2] == q
        i += triple ? 3 : 1
        let content = i
        var escaped = false, closed = false
        while i < bytes.count {
          if escaped { escaped = false }
          else if bytes[i] == 92 && q == 34 { escaped = true }
          else if bytes[i] == q {
            if !triple { candidate = String(decoding: bytes[content..<i], as: UTF8.self); i += 1; closed = true; break }
            if i + 2 < bytes.count && bytes[i + 1] == q && bytes[i + 2] == q { i += 3; closed = true; break }
          }
          i += 1
        }
        if !closed { return result }
      } else if (65...90).contains(bytes[i]) || (97...122).contains(bytes[i]) || bytes[i] == 95 {
        while i < bytes.count && ((48...57).contains(bytes[i]) || (65...90).contains(bytes[i]) || (97...122).contains(bytes[i]) || [95, 45].contains(bytes[i])) { i += 1 }
        candidate = String(decoding: bytes[start..<i], as: UTF8.self)
      } else { i += 1; continue }
      var next = i
      while next < bytes.count && [9, 32, 13, 10].contains(bytes[next]) { next += 1 }
      if next < bytes.count && bytes[next] == 61, let candidate { result.append(candidate) }
    }
    return result
  }
  public struct TokenLeaf: Sendable {
    public let pointer: String
    public let keys: [String]
    public let value: CloudValue
    fileprivate let range: Range<Int>
  }
  /// Atomic TOML settings still expose their scalar leaves for path and secret projection.
  /// Statement ordinals address a leaf within one immutable array-table value, never merge rows.
  public static func tokenLeaves(_ value: CloudValue) throws -> [TokenLeaf] {
    let bytes = Array(try tomlBytes(value))
    var leaves: [TokenLeaf] = []
    if value.raw["tomlSection"].string != nil {
      var start = 0, ordinal = 0, tableKeys: [String] = []
      for end in try separators(bytes, delimiter: 10) + [bytes.count] {
        let row = Array(bytes[start..<end])
        let comment = try separators(row, delimiter: 35).first ?? row.count
        let header = String(decoding: row[..<comment], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if header.hasPrefix("[") {
          let count = header.hasPrefix("[[") ? 2 : 1
          guard header.hasSuffix(count == 2 ? "]]" : "]") else { throw Failure.malformed }
          tableKeys = try dotted(Array(header.dropFirst(count).dropLast(count).utf8))
        }
        if let equal = try separators(row, delimiter: 61).first {
          let keys = try dotted(Array(row[..<equal]))
          let comment = try separators(row, delimiter: 35).first ?? row.count
          try leavesIn(bytes, range: (start + equal + 1)..<(start + comment),
                       parts: ["$statement", String(ordinal)] + keys, keys: tableKeys + keys, into: &leaves)
          ordinal += 1
        }
        start = min(end + 1, bytes.count)
      }
    } else { try leavesIn(bytes, range: 0..<bytes.count, parts: [], keys: [], into: &leaves) }
    guard Set(leaves.map(\.pointer)).count == leaves.count else { throw Failure.duplicateField }
    return leaves
  }
  private static func leavesIn(_ bytes: [UInt8], range: Range<Int>, parts: [String], keys: [String], into leaves: inout [TokenLeaf]) throws {
    guard parts.count <= 128, range.lowerBound >= 0, range.upperBound <= bytes.count else { throw Failure.malformed }
    var first = range.lowerBound, last = range.upperBound
    while first < last {
      if [9, 32, 13, 10].contains(bytes[first]) { first += 1 }
      else if bytes[first] == 35 { while first < last && bytes[first] != 10 { first += 1 } }
      else { break }
    }
    while last > first && [9, 32, 13, 10].contains(bytes[last - 1]) { last -= 1 }
    guard first < last else { return }
    let object = bytes[first] == 123, array = bytes[first] == 91
    if object || array {
      guard bytes[last - 1] == (object ? 125 : 93) else { throw Failure.malformed }
      let inner = Array(bytes[(first + 1)..<(last - 1)])
      var start = 0, index = 0, children = 0
      for end in try separators(inner, delimiter: 44) + [inner.count] {
        let part = Array(inner[start..<end])
        let offset = first + 1 + start
        if part.contains(where: { ![9, 32, 13, 10].contains($0) }) {
          if object {
            guard let equal = try separators(part, delimiter: 61).first else { throw Failure.malformed }
            let names = try dotted(Array(part[..<equal]))
            try leavesIn(bytes, range: (offset + equal + 1)..<(offset + part.count), parts: parts + names, keys: keys + names, into: &leaves)
          } else {
            try leavesIn(bytes, range: offset..<(offset + part.count), parts: parts + [String(index)], keys: keys, into: &leaves)
          }
          children += 1
          index += 1
        }
        start = min(end + 1, inner.count)
      }
      if children > 0 { return }
    }
    leaves.append(TokenLeaf(pointer: pointer(parts), keys: keys, value: tomlToken(String(decoding: bytes[first..<last], as: UTF8.self)), range: first..<last))
  }
  public static func replacingToken(_ value: CloudValue, pointer: String, with replacement: CloudValue) throws -> CloudValue {
    if pointer.isEmpty { return replacement }
    guard let leaf = try tokenLeaves(value).first(where: { $0.pointer == pointer }) else { throw Failure.missingBinding }
    var bytes = try tomlBytes(value)
    bytes.replaceSubrange(leaf.range, with: try tomlBytes(replacement))
    let text = String(decoding: bytes, as: UTF8.self)
    return value.raw["tomlSection"].string == nil ? tomlToken(text) : CloudValue(.object([.init("tomlSection", .string(text))]))
  }
  /// Strip OAuth leaves without discarding static-key siblings in an inline table or opaque
  /// array-table section. Strings containing examples of assignments remain untouched.
  public static func withoutAuthentication(_ value: CloudValue) throws -> (value: CloudValue, excluded: Int) {
    let section = value.raw["tomlSection"].string != nil
    let bytes = Array(try tomlBytes(value))
    guard assignmentKeys(String(decoding: bytes, as: UTF8.self)).contains(where: isRotatingAuthentication) else { return (value, 0) }
    let clean: ([UInt8], Int)
    if section { clean = try pruneStatements(bytes) }
    else { clean = try pruneInline(bytes) }
    let text = String(decoding: clean.0, as: UTF8.self)
    return (section ? CloudValue(.object([.init("tomlSection", .string(text))])) : tomlToken(text), clean.1)
  }
  private static func pruneStatements(_ bytes: [UInt8]) throws -> ([UInt8], Int) {
    let ends = try separators(bytes, delimiter: 10) + [bytes.count]
    var start = 0, output: [UInt8] = [], excluded = 0
    for end in ends {
      let row = Array(bytes[start..<end])
      let newline: [UInt8] = end < bytes.count ? [10] : []
      start = min(end + 1, bytes.count)
      guard let equal = try separators(row, delimiter: 61).first else { output += row + newline; continue }
      let key = try dotted(Array(row[..<equal])).last ?? ""
      if isRotatingAuthentication(key) { excluded += 1; continue }
      let comment = try separators(row, delimiter: 35).first ?? row.count
      guard comment > equal else { throw Failure.malformed }
      let valueStart = equal + 1
      let clean = try pruneInline(Array(row[valueStart..<comment]))
      output += Array(row[..<valueStart]) + clean.0 + Array(row[comment...]) + newline
      excluded += clean.1
    }
    return (output, excluded)
  }
  private static func pruneInline(_ bytes: [UInt8]) throws -> ([UInt8], Int) {
    var first = 0, last = bytes.count
    while first < last {
      if [9, 32, 13, 10].contains(bytes[first]) { first += 1 }
      else if bytes[first] == 35 { while first < last && bytes[first] != 10 { first += 1 } }
      else { break }
    }
    while last > first && [9, 32, 13, 10].contains(bytes[last - 1]) { last -= 1 }
    guard first < last, bytes[first] == 123 || bytes[first] == 91 else { return (bytes, 0) }
    let object = bytes[first] == 123
    guard bytes[last - 1] == (object ? 125 : 93) else { throw Failure.malformed }
    let inner = Array(bytes[(first + 1)..<(last - 1)])
    let ends = try separators(inner, delimiter: 44) + [inner.count]
    var start = 0, pieces: [[UInt8]] = [], excluded = 0
    for end in ends {
      let part = Array(inner[start..<end])
      start = min(end + 1, inner.count)
      if part.allSatisfy({ [9, 32, 13, 10].contains($0) }) { pieces.append(part); continue }
      if object {
        guard let equal = try separators(part, delimiter: 61).first else { throw Failure.malformed }
        let key = try dotted(Array(part[..<equal])).last ?? ""
        if isRotatingAuthentication(key) { excluded += 1; continue }
        let clean = try pruneInline(Array(part[(equal + 1)...]))
        pieces.append(Array(part[...equal]) + clean.0)
        excluded += clean.1
      } else {
        let clean = try pruneInline(part)
        pieces.append(clean.0)
        excluded += clean.1
      }
    }
    if excluded == 0 { return (bytes, 0) }
    // If every actual item was removed, a retained trailing-comma placeholder is just trivia.
    if pieces.allSatisfy({ $0.allSatisfy { [9, 32, 13, 10].contains($0) } }) { pieces = [] }
    let joined = pieces.enumerated().reduce(into: [UInt8]()) { result, item in
      if item.offset > 0 { result.append(44) }
      result += item.element
    }
    return (Array(bytes[...first]) + joined + Array(bytes[(last - 1)...]), excluded)
  }
  private static func separators(_ bytes: [UInt8], delimiter: UInt8) throws -> [Int] {
    var result: [Int] = [], i = 0, depth = 0, quote: UInt8? = nil, triple = false, escaped = false
    while i < bytes.count {
      let c = bytes[i]
      if let q = quote {
        if escaped { escaped = false }
        else if c == 92 && q == 34 { escaped = true }
        else if c == q {
          if !triple { quote = nil }
          else if i + 2 < bytes.count && bytes[i + 1] == q && bytes[i + 2] == q { i += 2; quote = nil; triple = false }
        }
      } else if c == 34 || c == 39 {
        quote = c
        if i + 2 < bytes.count && bytes[i + 1] == c && bytes[i + 2] == c { triple = true; i += 2 }
      } else {
        if c == delimiter && depth == 0 { result.append(i) }
        if c == 35 {
          while i < bytes.count && bytes[i] != 10 { i += 1 }
          if i < bytes.count && delimiter == 10 && depth == 0 { result.append(i) }
          if i < bytes.count { i += 1 }
          continue
        }
        if c == 91 || c == 123 { depth += 1 }
        if c == 93 || c == 125 { depth -= 1; if depth < 0 { throw Failure.malformed } }
      }
      i += 1
    }
    guard quote == nil, depth == 0 else { throw Failure.malformed }
    return result
  }
  private static func tomlKey(_ key: String) throws -> String {
    String(decoding: try CloudWire.canonical(CloudValue(.string(key))), as: UTF8.self)
  }

  private static func arraySectionEnd(_ bytes: [UInt8], from start: Int, key: [String]) throws -> Int {
    let suffix = Array(bytes[start...])
    var rowStart = 0
    for end in try separators(suffix, delimiter: 10) + [suffix.count] {
      let row = Array(suffix[rowStart..<end])
      let comment = try separators(row, delimiter: 35).first ?? row.count
      let text = String(decoding: row[..<comment], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      if rowStart > 0, text.hasPrefix("[") {
        let brackets = text.hasPrefix("[[") ? 2 : 1
        guard text.hasSuffix(brackets == 2 ? "]]" : "]") else { throw Failure.malformed }
        let name = try dotted(Array(text.dropFirst(brackets).dropLast(brackets).utf8))
        if !name.starts(with: key) { return start + rowStart }
      }
      rowStart = min(end + 1, suffix.count)
    }
    return bytes.count
  }
  // This scanner owns assignment boundaries, not TOML value semantics. Arrays, inline tables,
  // multiline strings, dates and future scalar types stay opaque and byte-identical.
  private static func parseTOML(_ bytes: Data) throws -> Parsed {
    guard String(data: bytes, encoding: .utf8) != nil else { throw Failure.malformed }
    let b = Array(bytes)
    var i = 0, table: [String] = [], slots: [Slot] = [], values: [String: CloudValue] = [:]
    var headers: [Header] = []
    while i < b.count {
      let start = i
      // A table's line and a comment leave the scan AT their line break. That break belongs to them: what follows begins
      // on its own line, so taking it out never takes the end of the line above, and no two ranges ever overlap.
      let line = start > 0 && b[start] == 10 && b[start - 1] != 10 ? start + 1 : start
      while i < b.count && [9, 32, 13, 10].contains(b[i]) { i += 1 }
      if i == b.count { break }
      if b[i] == 35 { while i < b.count && b[i] != 10 { i += 1 }; continue }
      if b[i] == 91 {
        guard i + 1 < b.count else { throw Failure.malformed }
        if b[i + 1] == 91 {
          // An unknown array of tables, including its child tables, is one lossless setting.
          // A row index is not a durable identity: never splice two independently edited arrays.
          let headerStart = i + 2
          i = headerStart
          var q: UInt8? = nil, escaped = false
          while i + 1 < b.count {
            let c = b[i]
            if let current = q {
              if escaped { escaped = false }
              else if c == 92 && current == 34 { escaped = true }
              else if c == current { q = nil }
            } else if c == 34 || c == 39 { q = c }
            else if c == 93 && b[i + 1] == 93 { break }
            i += 1
          }
          guard i + 1 < b.count, q == nil else { throw Failure.malformed }
          let arrayKey = try dotted(Array(b[headerStart..<i]))
          let p = pointer(arrayKey)
          guard values[p] == nil else { throw Failure.duplicateField }
          let end = try arraySectionEnd(b, from: start, key: arrayKey)
          values[p] = CloudValue(.object([.init("tomlSection", .string(String(decoding: b[start..<end], as: UTF8.self)))]))
          slots.append(Slot(pointer: p, key: arrayKey, keyRange: headerStart..<i, table: [], value: start..<end, statement: line..<end))
          i = end
          continue
        }
        i += 1
        let keyStart = i
        var quote: UInt8? = nil, escaped = false
        while i < b.count {
          let c = b[i]
          if let q = quote {
            if escaped { escaped = false }
            else if c == 92 && q == 34 { escaped = true }
            else if c == q { quote = nil }
          } else if c == 34 || c == 39 { quote = c }
          else if c == 93 { break }
          i += 1
        }
        guard i < b.count, quote == nil else { throw Failure.malformed }
        table = try dotted(Array(b[keyStart..<i]))
        let nameRange = keyStart..<i
        guard !headers.contains(where: { $0.name == table }) else { throw Failure.duplicateField }
        i += 1
        while i < b.count && [9, 32, 13].contains(b[i]) { i += 1 }
        if i < b.count && b[i] == 35 { while i < b.count && b[i] != 10 { i += 1 } }
        guard i == b.count || b[i] == 10 else { throw Failure.malformed }
        headers.append(Header(name: table, start: line, nameRange: nameRange, end: i == b.count ? i : i + 1))
        continue
      }
      let keyStart = i
      var quote: UInt8? = nil, escaped = false
      while i < b.count {
        let c = b[i]
        if let q = quote {
          if escaped { escaped = false }
          else if c == 92 && q == 34 { escaped = true }
          else if c == q { quote = nil }
        } else if c == 34 || c == 39 { quote = c }
        else if c == 61 { break }
        else if c == 10 || c == 35 { throw Failure.malformed }
        i += 1
      }
      guard i < b.count, quote == nil else { throw Failure.malformed }
      let key = try dotted(Array(b[keyStart..<i]))
      var keyEnd = i
      while keyEnd > keyStart && [9, 32].contains(b[keyEnd - 1]) { keyEnd -= 1 }
      let keyRange = keyStart..<keyEnd
      i += 1
      while i < b.count && [9, 32].contains(b[i]) { i += 1 }
      let valueStart = i
      var depth = 0, multiline = false
      quote = nil
      escaped = false
      while i < b.count {
        let c = b[i]
        if let q = quote {
          if escaped { escaped = false }
          else if c == 92 && q == 34 { escaped = true }
          else if c == q {
            if multiline {
              if i + 2 < b.count && b[i + 1] == q && b[i + 2] == q { i += 2; quote = nil; multiline = false }
            } else { quote = nil }
          }
        } else if c == 34 || c == 39 {
          quote = c
          if i + 2 < b.count && b[i + 1] == c && b[i + 2] == c { multiline = true; i += 2 }
        } else if c == 91 || c == 123 { depth += 1 }
        else if c == 93 || c == 125 { depth -= 1; if depth < 0 { throw Failure.malformed } }
        else if c == 35 {
          if depth == 0 { break }
          while i < b.count && b[i] != 10 { i += 1 }
          continue
        } else if c == 10 && depth == 0 { break }
        i += 1
      }
      guard quote == nil, depth == 0 else { throw Failure.malformed }
      var valueEnd = i
      while valueEnd > valueStart && [9, 32, 13].contains(b[valueEnd - 1]) { valueEnd -= 1 }
      guard valueEnd > valueStart else { throw Failure.malformed }
      let p = pointer(table + key)
      guard values[p] == nil else { throw Failure.duplicateField }
      values[p] = tomlToken(String(decoding: b[valueStart..<valueEnd], as: UTF8.self))
      while i < b.count && b[i] != 10 { i += 1 }
      if i < b.count { i += 1 }
      slots.append(Slot(pointer: p, key: key, keyRange: keyRange, table: table, value: valueStart..<valueEnd, statement: line..<i))
    }
    return Parsed(format: .toml, original: bytes, values: values, slots: slots, headers: headers)
  }

  private static func dotted(_ bytes: [UInt8]) throws -> [String] {
    var parts: [String] = [], start = 0, quote: UInt8? = nil, escaped = false
    func part(_ end: Int) throws -> String {
      let text = String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
      guard !text.isEmpty else { throw Failure.malformed }
      if text.hasPrefix("\"") { return try CloudWire.decode(CloudValue.self, from: Data(text.utf8), maximumBytes: text.utf8.count).raw.requireString("key") }
      if text.hasPrefix("'"), text.hasSuffix("'") { return String(text.dropFirst().dropLast()) }
      guard text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45 }) else { throw Failure.malformed }
      return text
    }
    for i in bytes.indices {
      let c = bytes[i]
      if let q = quote {
        if escaped { escaped = false }
        else if c == 92 && q == 34 { escaped = true }
        else if c == q { quote = nil }
      } else if c == 34 || c == 39 { quote = c }
      else if c == 46 { parts.append(try part(i)); start = i + 1 }
    }
    guard quote == nil else { throw Failure.malformed }
    parts.append(try part(bytes.count))
    return parts
  }
}
