import Foundation
import TerminalDeckNativeCore

/// The home folder inside AI program settings. Some programs name settings by a full path (Codex: one trust line per
/// project folder) or keep one inside a text that is no path field (a notify command). In the Cloud every such place
/// says `${TD_HOME}`, the mark the path fields already use; each Mac writes its own home folder there.
///
/// Records of earlier versions still carry the sending Mac's home folder. A `/Users/<name>` that does not exist on
/// this Mac is such a folder: it is read as the mark, so another Mac's home folder is never written here.
struct BackendCloudAISettingsHomes: Sendable {
  typealias Settings = BackendArrivalAISettings
  typealias Fields = BackendArrivalAISettingsFields
  static let mark = "${TD_HOME}"
  let own: String
  /// Is there no such home folder on this Mac?
  let gone: @Sendable (String) -> Bool

  init(own: String, gone: @escaping @Sendable (String) -> Bool = Self.missing) {
    self.own = own.count > 1 && own.hasSuffix("/") ? String(own.dropLast()) : own
    self.gone = gone
  }
  static let missing: @Sendable (String) -> Bool = { !FileManager.default.fileExists(atPath: $0) }

  // MARK: one text

  func portable(_ text: String) -> String { Self.replacing(own, with: Self.mark, in: text) }
  func local(_ text: String) -> String { text.replacingOccurrences(of: Self.mark, with: own) }
  /// Another Mac's home folder as the mark. In a hook's shell line it becomes `${HOME}`, as a line sent today has it.
  func arriving(_ text: String, shell: Bool = false) -> String {
    foreign(in: text).reduce(text) { text, home in
      shell ? BackendCloudAISettingsDocument.homeShellPortable(text, home: home) : Self.replacing(home, with: Self.mark, in: text)
    }
  }
  /// The home folders named in a text that belong to no one on this Mac.
  func foreign(in text: String) -> [String] {
    var found: [String] = [], rest = text.startIndex..<text.endIndex
    while let hit = text.range(of: "/Users/", range: rest) {
      let name = text[hit.upperBound...].prefix { !Self.ends.contains($0) }
      rest = hit.upperBound..<text.endIndex
      let home = "/Users/" + name
      guard Self.begins(text, at: hit.lowerBound), !name.isEmpty, name != "Shared", name != ".", name != "..",
        home != own, !own.hasPrefix(home + "/"), !found.contains(home), gone(home) else { continue }
      found.append(home)
    }
    return found
  }
  private static let ends: Set<Character> = ["/", "\"", "'", " ", "\t", "\n", ":", ";", "|", "&", "(", ")", "[", "]", "{", "}", ",", "<", ">", "`", "*", "\\", "$"]
  private static func begins(_ text: String, at index: String.Index) -> Bool {
    guard index > text.startIndex else { return true }
    let before = text[..<index]
    if before.hasSuffix("://") { return true }
    return !(before.last!.isLetter || before.last!.isNumber || "_-./~}$\\".contains(before.last!))
  }
  /// Every place `home` stands as a whole folder: `/Users/ann`, never the start of `/Users/anna`.
  private static func replacing(_ home: String, with mark: String, in text: String) -> String {
    guard home.hasPrefix("/"), home.count > 1, text.contains(home) else { return text }
    var output = "", rest = text.startIndex..<text.endIndex
    while let hit = text.range(of: home, range: rest) {
      output += text[rest.lowerBound..<hit.lowerBound]
      let after = hit.upperBound < text.endIndex ? text[hit.upperBound] : nil
      let whole = begins(text, at: hit.lowerBound) && after.map { !($0.isLetter || $0.isNumber || "_-.".contains($0)) } ?? true
      output += whole ? mark : home
      rest = hit.upperBound..<text.endIndex
    }
    return output + text[rest]
  }

  // MARK: one setting's value

  /// Every string of a value through `change`; anything else stays byte for byte. `shell` is told for a hook's command.
  static func strings(_ value: CloudValue, format: Fields.Format, pointer: String,
    _ change: (_ text: String, _ shell: Bool) -> String) throws -> CloudValue {
    let parts = try Fields.components(pointer), hooks = parts.first == "hooks"
    if format == .toml {
      var token = value
      for leaf in try Fields.tokenLeaves(value) {
        guard let text = try Fields.tomlString(leaf.value) else { continue }
        let next = change(text, false)
        if next != text { token = try Fields.replacingToken(token, pointer: leaf.pointer, with: Fields.stringToken(next)) }
      }
      return token
    }
    func walk(_ value: NativeRPCValue, key: String) -> NativeRPCValue {
      if let fields = value.fields { return .object(fields.map { .init($0.key, walk($0.value, key: $0.key)) }) }
      if let elements = value.elements { return .array(elements.map { walk($0, key: key) }) }
      return value.string.map { .string(change($0, hooks && key == "command")) } ?? value
    }
    return CloudValue(walk(value.raw, key: parts.last ?? ""))
  }

  /// Can this text name a home folder at all? (A slash may be written `\/` in JSON.)
  private func names(_ text: Data) -> Bool {
    [own, "/Users/", "\\/"].contains { text.range(of: Data($0.utf8)) != nil }
  }

  // MARK: a record

  /// Codex's list of hook files it was told to trust: each line is the fingerprint of one hook file on one Mac, and
  /// that file holds the Mac's own hook address. Another Mac's fingerprint proves nothing here, so it never travels.
  static func hookTrust(_ name: [String], format: Fields.Format) -> Bool {
    format == .toml && name.count >= 2 && name[0] == "hooks" && name[1] == "state"
  }
  private func travellingName(_ name: [String]) -> [String] { name.map { arriving(portable($0)) } }

  /// The record as it travels now: every home folder as the mark, no stamp changed. Applied to what this Mac holds and
  /// to what arrives, so a record of an earlier version and one of this version are the same setting. When two names
  /// become one, this Mac's own line counts in what it holds (`heldHere`), the newer one in what arrives.
  func travelling(_ record: Settings.Record, device: String, heldHere: Bool = false) throws -> Settings.Record {
    let format = record.format
    // Every live name and value stands in the document, so a record without a home folder is known at one look.
    guard format != .asset, names(record.document) || record.fields.keys.contains(where: {
      $0.contains("~1Users~1") || $0.contains(Fields.escape(own)) || (format == .toml && $0.hasPrefix("/hooks/state")) }) else { return record }
    var fields: [String: Fields.Field] = [:], elsewhere = Set<String>(), changed = false
    for pointer in record.fields.keys.sorted() {
      guard let old = record.fields[pointer] else { continue }
      let name = try Fields.components(pointer)
      if Self.hookTrust(name, format: format) { changed = true; continue }
      let next = old.value.raw["tomlSection"].string == nil ? Fields.pointer(travellingName(name)) : pointer
      let field = try travelling(old, format: format, pointer: next, device: device)
      if next != pointer || field != old { changed = true }
      let foreign = next != Fields.pointer(name.map(portable))
      if let other = fields[next] {
        if heldHere, foreign != elsewhere.contains(next) { if foreign { continue } }
        else if (other.changedAt, other.by) >= (field.changedAt, field.by) { continue }
      }
      if foreign { elsewhere.insert(next) } else { elsewhere.remove(next) }
      fields[next] = field
    }
    guard changed else { return record }
    let document = try Fields.renamingKeys(record.document, format: format) { name, _ in
      Self.hookTrust(name, format: format) ? nil : travellingName(name)
    }
    let parsed = try Fields.parse(document, format: format), live = Fields.live(fields)
    return try Settings.makeRecord(id: record.recordId, provider: record.provider, profileId: record.profileId, scope: record.scope,
      format: format, file: record.files[0], fields: fields,
      document: Fields.render(parsed, values: live, omitted: Set(parsed.values.keys.filter { live[$0] == nil })),
      beforeSession: record.beforeSession, executable: record.executable, rawBytes: record.rawBytes, rawSha256: record.rawSha256,
      original: record.original)
  }
  /// Two Macs of different versions can spell one and the same change (same stamp, same Mac) with and without a home
  /// folder. That is no second change under one stamp: this Mac's spelling stays.
  func agreeing(_ incoming: Settings.Record, with local: Settings.Record?) throws -> Settings.Record {
    guard let local, incoming.format != .asset else { return incoming }
    var fields = incoming.fields
    for (pointer, field) in incoming.fields {
      guard let mine = local.fields[pointer], mine != field, mine.changedAt == field.changedAt, mine.by == field.by,
        !mine.isRemoved, !field.isRemoved, mine.bindings == field.bindings else { continue }
      func plain(_ field: Fields.Field) throws -> CloudValue {
        try Self.strings(field.value, format: incoming.format, pointer: pointer) { arriving(portable($0), shell: $1) }
      }
      if try plain(mine) == plain(field) { fields[pointer] = mine }
    }
    guard fields != incoming.fields else { return incoming }
    let parsed = try Fields.parse(incoming.document, format: incoming.format)
    return try Settings.makeRecord(id: incoming.recordId, provider: incoming.provider, profileId: incoming.profileId,
      scope: incoming.scope, format: incoming.format, file: incoming.files[0], fields: fields,
      document: Fields.render(parsed, values: Fields.live(fields), omitted: Fields.removed(fields)),
      beforeSession: incoming.beforeSession, executable: incoming.executable, rawBytes: incoming.rawBytes,
      rawSha256: incoming.rawSha256, original: incoming.original)
  }
  /// A path another Mac's record names is read as that Mac's home folder; one this Mac wrote itself stays his text.
  func travelling(_ field: Fields.Field, format: Fields.Format, pointer: String, device: String) throws -> Fields.Field {
    guard !field.isRemoved else { return field }
    let other = field.by != device
    let value = try Self.strings(field.value, format: format, pointer: pointer) { text, shell in
      let text = shell ? BackendCloudAISettingsDocument.homeShellPortable(text, home: own) : portable(text)
      return other ? arriving(text, shell: shell) : text
    }
    guard value != field.value else { return field }
    var field = field; field.value = value; return field
  }

  // MARK: the file on this Mac

  /// The file's text as it travels (names only; `capture` reads the values).
  func travelling(_ file: Data, format: Fields.Format) throws -> Data {
    try Fields.renamingKeys(file, format: format) { name, _ in
      Self.hookTrust(name, format: format) ? nil : name.map(portable)
    }
  }
  /// What a merge made, as this Mac's file: its own home folder in every place, and Codex's own trust lines kept.
  func placed(_ made: Data, over file: Data?, format: Fields.Format, removed: Set<String>) throws -> Data {
    var output = made
    if format == .toml, let file {
      let own = try Fields.parse(Fields.renamingKeys(file, format: format) { name, _ in name.map(portable) }, format: format)
      output = try Fields.render(own, values: Fields.parse(made, format: format).values, omitted: removed)
    }
    return try written(output, format: format) { text, _ in local(text) } name: { name, _ in name.map(local) }
  }
  /// The file without another Mac's home folder, or nil when it has none. Only lines this app wrote are touched: a
  /// setting `held` says came from another Mac, or a line in exactly the form this app adds. The rest is his.
  func repaired(_ file: Data, held: Settings.Record?, format: Fields.Format, device: String) throws -> Data? {
    let whole = String(decoding: file, as: UTF8.self)
    guard whole.contains(Self.mark) || whole.contains("\\/Users\\/") || !foreign(in: whole).isEmpty else { return nil }
    let received = Set((held?.fields ?? [:]).filter { !$0.value.isRemoved && $0.value.by != device }.keys)
    let known = Set(try received.map { Fields.pointer(travellingName(try Fields.components($0))) })
    func came(_ name: [String]) -> Bool {
      let pointer = Fields.pointer(name)
      return received.contains(pointer) || received.contains { $0.hasPrefix(pointer + "/") }
    }
    let output = try written(file, format: format) { text, setting in
      let text = local(text)
      return known.contains(Fields.pointer(travellingName(setting.name))) ? local(arriving(text)) : text
    } name: { name, written in
      let next = name.map { local(arriving(local($0))) }
      guard next != name, written || came(name) || name.contains(where: { $0.contains(Self.mark) }) else { return name }
      return Self.hookTrust(name, format: format) ? nil : next
    }
    guard output != file else { return nil }
    // His file keeps its line breaks and order (31 Dec): only the names and texts that were wrong change.
    return format == .json ? BackendCloudJSONText.keeping(file, now: output) : output
  }
  private func written(_ file: Data, format: Fields.Format,
    _ change: (_ text: String, _ setting: (name: [String], shell: Bool)) -> String,
    name: (_ name: [String], _ written: Bool) throws -> [String]?) throws -> Data {
    let named = try Fields.renamingKeys(file, format: format, name)
    let parsed = try Fields.parse(named, format: format)
    var values = parsed.values, changed = false
    for (pointer, value) in parsed.values {
      let setting = try Fields.components(pointer)
      let next = try Self.strings(value, format: format, pointer: pointer) { change($0, (setting, $1)) }
      if next != value { values[pointer] = next; changed = true }
    }
    return changed ? try Fields.render(parsed, values: values) : named
  }
}
