import Foundation
import TerminalDeckNativeCore

/// The released sealed-graph owner keeps each settings file whole inside ONE sealed record, so the separate original
/// and secret vault that V2 records require do not exist for it. On only while that owner reads, checks or merges its
/// own records; V2 validation is unchanged everywhere else.
enum BackendCloudAISettingsSealed {
  @TaskLocal static var whole: Bool = false
}

/// The retained V2 JSON/TOML field codec, used as a format helper inside released secrets records.
enum BackendCloudAISettingsDocument {
  typealias Settings = BackendArrivalAISettings
  typealias Fields = BackendArrivalAISettingsFields

  struct Document: Codable, Equatable, Sendable {
    let kind: CloudBootFilesPlaceKind
    let identity: String
    let relative: String
    let record: Settings.Record
    var id: String { record.recordId }
  }
  static func names(_ kind: CloudBootFilesPlaceKind) -> [String: Fields.Format] {
    if kind == .project {
      var result: [String: Fields.Format] = [".mcp.json": .json]
      for (provider, files) in BackendArrivalAIProfileRoots.settings where provider != "agents" {
        for (name, format) in files { result["." + provider + "/" + name] = format }
      }
      return result
    }
    return BackendArrivalAIProfileRoots.settings[kind.rawValue] ?? [:]
  }
  static func format(_ kind: CloudBootFilesPlaceKind, relative: String) -> Fields.Format? {
    if let known = names(kind)[relative] { return known }
    guard CloudBootFilesRules.settingsFile(kind: kind, relative: relative),
      CloudBootFilesRules.refusal(kind: kind, relative: relative) == nil else { return nil }
    return relative.lowercased().hasSuffix(".toml") ? .toml : .json
  }
  /// Older releases sent settings inside provider caches and trash. The current
  /// inventory still excludes them, but their sealed history must not block arrivals.
  static func providerOwned(_ kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
    CloudBootFilesRules.cleanRelative(relative)
      && CloudBootFilesRules.settingsFile(kind: kind, relative: relative)
      && CloudBootFilesRules.appsOwn(kind: kind, relative: relative)
  }
  static func files(_ place: BackendCloudBootFilesPlace) throws -> [String: Fields.Format] {
    var result = names(place.kind)
    let includes = CloudBootFilesRules.patterns(place.kind)
    let excludes = BackendCloudBrainFilesNames.locks + CloudBootFilesRules.rebuildableFolderNames.map { "**/" + $0 + "/**" }
    let walk = BackendCloudBrainFilesMemory.shared.run(.init(sourceId: place.sourceId, root: place.root,
      include: includes, exclude: excludes, projection: .archiveOnly("settings inventory")), namesOnly: true)
    guard walk.reliable else { throw CloudFailure.unavailable }
    for relative in walk.files {
      if let format = format(place.kind, relative: relative) { result[relative] = format }
    }
    return result
  }
  static func provider(_ kind: CloudBootFilesPlaceKind, relative: String) throws -> String {
    if kind != .project { return kind.rawValue }
    if relative == ".mcp.json" { return "claude" }
    guard let first = relative.split(separator: "/").first, first.hasPrefix(".") else { throw CloudFailure.invalidRequest }
    return String(first.dropFirst())
  }
  static func id(_ place: BackendCloudBootFilesPlace, relative: String) -> String { "file/" + place.sourceId + "/" + relative }
  // MARK: a Mac that is new to a file

  /// Written like a removed setting, which every version keeps beside the file and none writes into it.
  private static let newcomer = "$terminaldeck-new"
  /// "This Mac first looked at this file at `at` and has not yet seen what the account had": everything in it up to that
  /// moment is what it found, no change of his. Said for every Mac named in it, for it can only know other new ones.
  static func saying(newcomer at: Int64, device: String, in document: Document) throws -> Document {
    guard document.record.format != .asset else { return document }
    var fields = document.record.fields
    for by in Set(fields.values.map(\.by)).union([device]) { fields[Fields.pointer([newcomer, by])] = .removal(changedAt: at, by: by) }
    return try holding(fields, in: document)
  }
  static func withoutNewcomers(_ document: Document) throws -> (document: Document, newcomers: [String: Int64]) {
    let mark = Fields.pointer([newcomer]) + "/"
    let said = document.record.fields.filter { $0.key.hasPrefix(mark) && $0.value.isRemoved }
    guard !said.isEmpty else { return (document, [:]) }
    return (try holding(document.record.fields.filter { said[$0.key] == nil }, in: document),
      Dictionary(said.values.map { ($0.by, $0.changedAt) }, uniquingKeysWith: max))
  }
  private static func holding(_ fields: [String: Fields.Field], in document: Document) throws -> Document {
    let record = document.record
    return .init(kind: document.kind, identity: document.identity, relative: document.relative,
      record: try Settings.makeRecord(id: record.recordId, provider: record.provider, profileId: record.profileId, scope: record.scope,
        format: record.format, file: record.files[0], fields: fields, document: record.document, beforeSession: record.beforeSession,
        executable: record.executable, rawBytes: record.rawBytes, rawSha256: record.rawSha256, original: record.original))
  }
  static func capture(place: BackendCloudBootFilesPlace, relative: String, bytes: Data,
    context: BackendCloudAISettingsStore.Context, previous: Settings.Record?, device: String, at: Int64,
    remade: Bool = false) throws -> Document {
    guard let format = format(place.kind, relative: relative) else { throw CloudFailure.invalidRequest }
    let provider = try provider(place.kind, relative: relative)
    // Setting names and values travel without this Mac's home folder. What this Mac held before is read the same way,
    // so the new spelling is no change of his and keeps its stamp.
    let homes = context.homes, whole = bytes, held = previous
    let bytes = try homes.travelling(whole, format: format)
    let previous = try held.map { try homes.travelling($0, device: device, heldHere: true) }
    let file = try context.paths().export(place.root.appendingPathComponent(relative).path)
    let source = Settings.Source(id: id(place, relative: relative), provider: provider,
      profileId: place.kind == .project ? "project" : place.identity, scope: place.kind == .project ? .project : .profile,
      file: file, format: format)
    let original = try Fields.parse(bytes, format: format)
    let parsed: Fields.Parsed
    if format == .json {
      let tree = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count).raw
      var excluded = 0
      parsed = try Fields.parse(CloudWire.canonical(CloudValue(Settings.withoutAuthentication(tree, excluded: &excluded))), format: format)
    } else { parsed = original }
    var fields: [String: Fields.Field] = [:], omitted = Set<String>()
    let paths = try context.paths()
    for (pointer, originalValue) in parsed.values {
      let keys = try Fields.components(pointer)
      if keys.contains(where: Fields.isRotatingAuthentication) { omitted.insert(pointer); continue }
      var bindings: [Fields.Binding] = []
      let value: CloudValue
      if format == .json {
        value = CloudValue(try normalize(originalValue.raw, local: "", pointer: pointer, key: keys.last ?? "",
          source: source, paths: paths, appID: context.appID, homes: homes, bindings: &bindings))
      } else {
        var token = try Fields.withoutAuthentication(originalValue).value
        for leaf in try Fields.tokenLeaves(token) {
          guard let text = try Fields.tomlString(leaf.value),
            let projection = try inferred(text, pointer: pointer + leaf.pointer, key: leaf.keys.last ?? keys.last ?? "", source: source, paths: paths) else {
            if let text = try Fields.tomlString(leaf.value), homes.portable(text) != text {
              token = try Fields.replacingToken(token, pointer: leaf.pointer, with: Fields.stringToken(homes.portable(text)))
            }
            continue
          }
          token = try Fields.replacingToken(token, pointer: leaf.pointer, with: Fields.stringToken(Settings.placeholder(projection)))
          bindings.append(.init(pointer: leaf.pointer, projection: projection))
        }
        value = token
      }
      bindings.sort { $0.pointer < $1.pointer }
      // A name with another Mac's home folder that is his own line is still held under that name.
      let known = try previous?.fields[pointer] ?? held?.fields[pointer].map { try homes.travelling($0, format: format, pointer: pointer, device: device) }
      if let old = known, !old.isRemoved, old.value == value, old.bindings == bindings { fields[pointer] = old }
      else {
        fields[pointer] = .init(value: value, changedAt: max(at, (known?.changedAt ?? -1) + 1), by: device, bindings: bindings)
      }
    }
    // A held name that only now lost another Mac's home folder and is not in this file under its new name was never a
    // setting of this Mac: it is left out, never sent as a removal (the other Mac has it under its own home folder).
    var before = previous?.fields ?? [:]
    for pointer in before.keys where held?.fields[pointer] == nil && fields[pointer] == nil && !omitted.contains(pointer)
      && before[pointer]?.isRemoved == false { before[pointer] = nil }
    // A setting this Mac held that its file no longer has was removed here: the newer change wins on every Mac.
    // A setting this Mac never held is not touched, so a file that has not yet received it removes nothing.
    // A file this Mac recorded missing (deleted by hand, which is this Mac only) and that is now made again
    // removes nothing: its old settings are neither stamped removed nor carried on as this Mac's, so a later
    // look does not remove them either. Only earlier removals are kept.
    if remade {
      fields = try Fields.merge(before.filter { $0.value.isRemoved }, fields)
    } else {
      for (pointer, old) in before where fields[pointer] == nil && !omitted.contains(pointer) {
        fields[pointer] = old.isRemoved ? old : .removal(changedAt: max(at, old.changedAt + 1), by: device)
      }
      fields = try Fields.merge(before, fields)
    }
    let template = try Fields.render(parsed, values: Fields.live(fields), omitted: omitted.union(Fields.removed(fields)))
    let record = try Settings.makeRecord(id: source.id, provider: provider, profileId: source.profileId, scope: source.scope,
      format: format, file: file, fields: fields, document: template, beforeSession: true, executable: false,
      rawBytes: Int64(whole.count), rawSha256: CloudSecretsCrypto.hash(whole), original: nil)
    return .init(kind: place.kind, identity: place.identity, relative: relative, record: record)
  }
  private static func normalize(_ value: NativeRPCValue, local: String, pointer: String, key: String,
    source: Settings.Source, paths: BackendArrivalPaths, appID: String, homes: BackendCloudAISettingsHomes, bindings: inout [Fields.Binding]) throws -> NativeRPCValue {
    if let children = value.fields {
      return .object(try children.map { field in
        .init(field.key, try normalize(field.value, local: local + "/" + Fields.escape(field.key),
          pointer: pointer + "/" + Fields.escape(field.key), key: field.key, source: source, paths: paths, appID: appID, homes: homes, bindings: &bindings))
      })
    }
    if let children = value.elements {
      return .array(try children.enumerated().map { index, child in
        try normalize(child, local: local + "/" + String(index), pointer: pointer + "/" + String(index),
          key: key, source: source, paths: paths, appID: appID, homes: homes, bindings: &bindings)
      })
    }
    guard let text = value.string else { return value }
    let projection: Fields.Projection?
    if key == "command", text.contains("# " + appID + "-hook") {
      let parts = try Fields.components(pointer)
      guard parts.count >= 2, parts[0] == "hooks",
        BackendSessionHookInstallation.events[source.provider]?.contains(parts[1]) == true else { throw CloudFailure.invalidRequest }
      projection = .instanceHook(source.provider + "/" + parts[1])
    } else {
      projection = try inferred(text, pointer: pointer, key: key, source: source, paths: paths)
    }
    guard let projection else {
      // C84: a hook command written as a shell line (tests, `;`, pipes) travels as its text. This Mac's home folder in
      // it becomes ${HOME}, which the shell fills in on every Mac, so another Mac never receives this Mac's /Users/<name>.
      // Any other text that names it says ${TD_HOME}, and each Mac writes its own home folder there.
      let shell = key == "command" && (try? Fields.components(pointer).first) == "hooks"
      let portable = shell ? homeShellPortable(text, home: homes.own) : homes.portable(text)
      return portable != text ? .string(portable) : value
    }
    bindings.append(.init(pointer: local, projection: projection))
    return .string(Settings.placeholder(projection))
  }
  /// C84: every place a shell line names `home` as a whole folder (`home` alone or `home/...`, starting a word) is
  /// written `${HOME}` with quoting that keeps its meaning: `"${HOME}"` outside quotes, `${HOME}` inside double quotes,
  /// `'"${HOME}"'` inside single quotes. Anything else in the line is left exactly as it is.
  static func homeShellPortable(_ text: String, home: String) -> String {
    let home = home.hasSuffix("/") ? String(home.dropLast()) : home
    guard home.hasPrefix("/"), home.count > 1, text.contains(home) else { return text }
    let characters = Array(text), mark = Array(home)
    var output = "", index = 0, quote: Character? = nil, escaped = false
    while index < characters.count {
      let character = characters[index]
      if escaped { output.append(character); escaped = false; index += 1; continue }
      if quote != "'", character == "\\" { output.append(character); escaped = true; index += 1; continue }
      let before: Character? = index == 0 ? nil : characters[index - 1]
      let startsWord = before == nil || " \t\n\"'=:;|&(".contains(before!)
      if startsWord, index + mark.count <= characters.count, Array(characters[index..<(index + mark.count)]) == mark {
        let after: Character? = index + mark.count < characters.count ? characters[index + mark.count] : nil
        if after == nil || " \t\n\"'/;|&)".contains(after!) {
          switch quote {
          case nil: output += "\"${HOME}\""
          case "\"": output += "${HOME}"
          default: output += "'\"${HOME}\"'"
          }
          index += mark.count
          continue
        }
      }
      if character == "'" || character == "\"" {
        if quote == nil { quote = character } else if quote == character { quote = nil }
      }
      output.append(character)
      index += 1
    }
    return output
  }
  private static func inferred(_ text: String, pointer: String, key: String, source: Settings.Source,
    paths: BackendArrivalPaths) throws -> Fields.Projection? {
    // A global hook's project variable is evaluated by the CLI for each session, not bound to its profile home.
    if source.scope != .project, text.contains("${CLAUDE_PROJECT_DIR}") { return nil }
    do { return try Settings.inferred(text, pointer: pointer, key: key, source: source, paths: paths) }
    catch {
      // Keep unknown owner syntax intact, as the released file path did. Never carry another instance's endpoint.
      if text.contains("hook-endpoint.conf") || text.contains("hook.sock") { throw error }
      if let failure = error as? Fields.Failure, failure == .missingBinding { return nil }
      if let failure = error as? ArrivalPathFailure, failure == .unknownRoot { return nil }
      throw error
    }
  }
  static func validate(_ document: Document) throws {
    let historicalFormat: Fields.Format? = providerOwned(document.kind, relative: document.relative)
      ? (document.relative.lowercased().hasSuffix(".toml") ? .toml : .json) : nil
    guard let format = format(document.kind, relative: document.relative) ?? historicalFormat, format == document.record.format,
      !document.identity.isEmpty,
      document.id == "file/" + BackendCloudBootFiles.sourceId(kind: document.kind, identity: document.identity) + "/" + document.relative,
      document.record.provider == (try provider(document.kind, relative: document.relative)),
      !document.record.executable else { throw CloudFailure.invalidRequest }
    try Settings.validate(document.record)
    for field in document.record.fields.values {
      try Fields.validate(field)
      for binding in field.bindings {
        if case .secret = binding.projection { throw CloudFailure.invalidRequest }
        if case .instanceHook(let id) = binding.projection {
          let parts = id.split(separator: "/").map(String.init)
          guard parts.count == 2, parts[0] == document.record.provider,
            BackendSessionHookInstallation.events[parts[0]]?.contains(parts[1]) == true else { throw CloudFailure.invalidRequest }
        }
      }
    }
  }
}
