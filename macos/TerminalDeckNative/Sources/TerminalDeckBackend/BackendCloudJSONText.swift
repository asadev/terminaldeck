import Foundation
import TerminalDeckNativeCore

/// Changes a JSON settings file like a careful person would: what differs is replaced in place, every other byte (line
/// breaks, indents, the order of the settings, how a number is written) stays as it was. Only the look of the file is
/// decided here, never its values: text that does not read back as exactly the wanted values is not used.
enum BackendCloudJSONText {
  /// `new` in the form of `old`. `new` itself when `old` cannot serve as its form.
  static func keeping(_ old: Data, now new: Data) -> Data {
    guard old != new, let before = try? NativeRPCValue.parseJSON(old), let after = try? NativeRPCValue.parseJSON(new) else { return new }
    var scanner = Scanner(bytes: Array(old))
    guard let root = scanner.document() else { return new }
    var writer = Writer(bytes: scanner.bytes)
    writer.write(root, before, after, indent: [], pretty: scanner.bytes.contains(10))
    let text = Data(writer.bytes[..<root.range.lowerBound]) + Data(writer.output) + Data(writer.bytes[root.range.upperBound...])
    guard let back = try? NativeRPCValue.parseJSON(text), same(back, after) else { return new }
    return text
  }
  /// The same values, whatever order the names stand in.
  static func same(_ a: NativeRPCValue, _ b: NativeRPCValue) -> Bool {
    if let left = a.fields, let right = b.fields {
      guard left.count == right.count, Set(left.map(\.key)).count == left.count else { return false }
      return left.allSatisfy { field in b.has(field.key) && same(field.value, b[field.key]) }
    }
    if let left = a.elements, let right = b.elements {
      return left.count == right.count && zip(left, right).allSatisfy { same($0, $1) }
    }
    return a == b
  }

  private indirect enum Node {
    case scalar(Range<Int>)
    case array(Range<Int>, [Node])
    case object(Range<Int>, [Member])
    var range: Range<Int> {
      switch self { case .scalar(let range), .array(let range, _), .object(let range, _): range }
    }
  }
  private struct Member { let name: String, key: Range<Int>, value: Node }

  /// Only finds places in text that was already read as JSON.
  private struct Scanner {
    let bytes: [UInt8]
    var at = 0
    init(bytes: [UInt8]) { self.bytes = bytes }
    mutating func document() -> Node? {
      space()
      guard let node = value() else { return nil }
      space()
      return at == bytes.count ? node : nil
    }
    private mutating func space() { while at < bytes.count, [32, 9, 10, 13].contains(bytes[at]) { at += 1 } }
    private mutating func take(_ byte: UInt8) -> Bool {
      guard at < bytes.count, bytes[at] == byte else { return false }
      at += 1
      return true
    }
    private mutating func string() -> Range<Int>? {
      let start = at
      guard take(34) else { return nil }
      while at < bytes.count {
        if bytes[at] == 92 { at += 2; continue }
        if bytes[at] == 34 { at += 1; return start..<at }
        at += 1
      }
      return nil
    }
    private mutating func value() -> Node? {
      guard at < bytes.count else { return nil }
      let start = at
      switch bytes[at] {
      case 34: return string().map { .scalar($0) }
      case 91:
        at += 1
        var items: [Node] = []
        space()
        if take(93) { return .array(start..<at, items) }
        while true {
          space()
          guard let item = value() else { return nil }
          items.append(item)
          space()
          if take(44) { continue }
          return take(93) ? .array(start..<at, items) : nil
        }
      case 123:
        at += 1
        var members: [Member] = []
        space()
        if take(125) { return .object(start..<at, members) }
        while true {
          space()
          guard let key = string(), let name = try? JSONDecoder().decode(String.self, from: Data(bytes[key])) else { return nil }
          space()
          guard take(58) else { return nil }
          space()
          guard let item = value() else { return nil }
          members.append(Member(name: name, key: key, value: item))
          space()
          if take(44) { continue }
          return take(125) ? .object(start..<at, members) : nil
        }
      default:
        while at < bytes.count, ![44, 93, 125, 32, 9, 10, 13].contains(bytes[at]) { at += 1 }
        return at > start ? .scalar(start..<at) : nil
      }
    }
  }

  private struct Writer {
    let bytes: [UInt8]
    var output: [UInt8] = []
    init(bytes: [UInt8]) { self.bytes = bytes }
    /// `indent`: the line this value stands in begins with it.
    mutating func write(_ node: Node, _ old: NativeRPCValue, _ new: NativeRPCValue, indent: [UInt8], pretty: Bool) {
      if BackendCloudJSONText.same(old, new) { output += bytes[node.range]; return }
      if case .array(let range, let items) = node, let before = old.elements, let after = new.elements,
        items.count == before.count, before.count == after.count, !items.isEmpty {
        var from = range.lowerBound
        for (index, item) in items.enumerated() {
          let lead = from..<item.range.lowerBound
          output += bytes[lead]
          write(item, before[index], after[index], indent: Self.line(bytes[lead]) ?? indent, pretty: pretty)
          from = item.range.upperBound
        }
        output += bytes[from..<range.upperBound]
        return
      }
      if case .object(let range, let members) = node, let after = new.fields, !members.isEmpty, !after.isEmpty,
        Set(members.map(\.name)).count == members.count {
        return object(range, members, old, new, after, indent: indent, pretty: pretty)
      }
      output += Self.text(new, indent: indent, unit: unit(indent), pretty: pretty)
    }
    private mutating func object(_ range: Range<Int>, _ members: [Member], _ old: NativeRPCValue, _ new: NativeRPCValue,
      _ after: [NativeRPCValue.Field], indent: [UInt8], pretty: Bool) {
      var gone = members.filter { !new.has($0.name) }.map(\.name)
      var added = after.filter { !old.has($0.key) }
      // A setting that left with its value under a new name was renamed: it keeps its line.
      var renamed: [String: NativeRPCValue.Field] = [:]
      if gone.count == added.count { for (name, field) in zip(gone, added) { renamed[name] = field }; gone = []; added = [] }
      /// The text before a member (after the "{" or "," before it), and between its name and its value.
      func lead(_ index: Int) -> ArraySlice<UInt8> {
        guard index > 0 else { return bytes[(range.lowerBound + 1)..<members[0].key.lowerBound] }
        let between = bytes[members[index - 1].value.range.upperBound..<members[index].key.lowerBound]
        return between[(between.firstIndex(of: 44).map { $0 + 1 } ?? between.startIndex)...]
      }
      func middle(_ index: Int) -> ArraySlice<UInt8> { bytes[members[index].key.upperBound..<members[index].value.range.lowerBound] }
      let own = Self.line(lead(members.count - 1)) ?? indent
      output.append(123)
      var first = true
      for (index, member) in members.enumerated() where !gone.contains(member.name) {
        if !first { output.append(44) }
        // The first one that stays may have stood behind one that went.
        output += lead(first ? 0 : index)
        first = false
        let next = renamed[member.name]
        output += next.map { Self.name($0.key) } ?? Array(bytes[member.key])
        output += middle(index)
        write(member.value, old[member.name], next?.value ?? new[member.name], indent: own, pretty: pretty)
      }
      let wide = Self.line(lead(members.count - 1)) != nil
      let step = own.count > indent.count ? Array(own.dropFirst(indent.count)) : unit(indent)
      for field in added {
        if !first { output.append(44) }
        output += lead(first ? 0 : members.count - 1)
        first = false
        output += Self.name(field.key) + middle(members.count - 1)
        output += Self.text(field.value, indent: own, unit: step, pretty: wide)
      }
      output += bytes[members[members.count - 1].value.range.upperBound..<range.upperBound]
    }
    private func unit(_ indent: [UInt8]) -> [UInt8] { indent.first == 9 ? [9] : [32, 32] }
    /// The indent of the line a text ends in; nil when it has no line break.
    private static func line(_ text: ArraySlice<UInt8>) -> [UInt8]? {
      text.lastIndex(of: 10).map { Array(text[($0 + 1)...].prefix { $0 == 32 || $0 == 9 }) }
    }
    private static func name(_ key: String) -> [UInt8] { Array(NativeRPCValue.string(key).compact.utf8) }
    private static func text(_ value: NativeRPCValue, indent: [UInt8], unit: [UInt8], pretty: Bool) -> [UInt8] {
      let inner = indent + unit
      if pretty, let fields = value.fields, !fields.isEmpty {
        let lines = fields.map { [10] + inner + name($0.key) + [58, 32] + text($0.value, indent: inner, unit: unit, pretty: true) }
        return [123] + Array(lines.joined(separator: [44])) + [10] + indent + [125]
      }
      if pretty, let items = value.elements, !items.isEmpty {
        let lines = items.map { [10] + inner + text($0, indent: inner, unit: unit, pretty: true) }
        return [91] + Array(lines.joined(separator: [44])) + [10] + indent + [93]
      }
      return Array(value.compact.utf8)
    }
  }
}
