import Foundation
import TerminalDeckNativeCore

/// Inert projection ports. Folder/program owners supply identity, disk facts and executable resolution.
/// No process is started and no file is written by this seam.
public struct BackendArrivalPaths: Sendable {
  public enum Platform: Sendable { case posix, windows }
  public enum Node: Sendable { case missing, ordinary, symbolicLink }
  public enum Reason: String, Sendable { case invalidPath, unknownRoot, unsafeParent, caseConflict, reservedName, escapingLink }
  public struct Anchor: Sendable {
    public let identity: PortablePath
    public let localPath: String
    public let legacyAliases: [String]
    public init(identity: PortablePath, localPath: String, legacyAliases: [String] = []) throws {
      try identity.validate()
      guard identity.segments.isEmpty else { throw ArrivalPathFailure.invalidPath }
      _ = try BackendArrivalPaths.components(localPath)
      self.identity = identity
      self.localPath = localPath
      self.legacyAliases = legacyAliases
      for alias in legacyAliases { _ = try BackendArrivalPaths.components(alias) }
    }
  }
  public enum Projection: Equatable, Sendable {
    case ready(String)
    /// The caller keeps this record and bytes as a version; it must not acknowledge placement.
    case retained(path: PortablePath, reason: Reason, safeSibling: String?)
  }
  public enum RecordProjection: Sendable {
    case ready(path: PortablePath, destination: String)
    case retained(original: Data, reason: Reason, safeSibling: String?)
  }
  public struct Invocation: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
  }
  public struct FieldSpan: Sendable {
    public let pointer: String
    /// UTF-8 byte range of the parsed TOML value, excluding its comment and surrounding trivia.
    public let bytes: Range<Int>
    public init(pointer: String, bytes: Range<Int>) { self.pointer = pointer; self.bytes = bytes }
  }
  public struct WrittenDocument: Sendable {
    public let original: Data
    /// Hash this canonical portable value for normalized equivalence; raw bytes remain available above.
    public let normalized: CloudValue
    public let bytes: Data
  }
  private let validateCurrent: @Sendable () throws -> Void
  public let anchors: [Anchor]
  public let platform: Platform
  public let caseInsensitive: Bool
  private let inspect: @Sendable (String) throws -> Node
  private let entries: @Sendable (String) throws -> [String]
  private let tool: @Sendable (ToolRef) throws -> String
  private let catalogueExternal: (@Sendable (String) throws -> Anchor)?
  /// Set only by `forOneWalk`: that walk's answers, kept while it runs.
  private var oneWalk: Seen? = nil
  private var directoryNames: BackendArrivalDirectoryNames? = nil

  func reusingDirectoryNames(_ names: BackendArrivalDirectoryNames) -> Self {
    var made = self
    made.directoryNames = names
    return made
  }

  public init(anchors: [Anchor], platform: Platform = .posix, caseInsensitive: Bool = true,
              inspect: @escaping @Sendable (String) throws -> Node = BackendArrivalPaths.diskNode,
              entries: @escaping @Sendable (String) throws -> [String] = BackendArrivalPaths.diskEntries,
              tool: @escaping @Sendable (ToolRef) throws -> String = { _ in throw ArrivalPathFailure.missingTool },
              catalogueExternal: (@Sendable (String) throws -> Anchor)? = nil,
              validateCurrent: @escaping @Sendable () throws -> Void = {}) throws {
    guard !anchors.isEmpty, Set(anchors.map(\.identity)).count == anchors.count else { throw ArrivalPathFailure.ambiguousRoot }
    guard anchors.allSatisfy({ platform == .windows ? Self.isWindows($0.localPath) : $0.localPath.hasPrefix("/") }) else {
      throw ArrivalPathFailure.invalidPath
    }
    self.validateCurrent = validateCurrent
    self.anchors = anchors
    self.platform = platform
    self.caseInsensitive = caseInsensitive || platform == .windows
    self.inspect = inspect
    self.entries = entries
    self.tool = tool
    self.catalogueExternal = catalogueExternal
  }

  /// 15 Dec 2026 (SYNC-CPU.md): the same mapping for ONE walk over many files. Each name is inspected once and each folder
  /// is listed once; before, every file listed and inspected all the folders above it again (28,137 files in his project
  /// folders: 282,000 listings instead of 3,054, about 54 s of processor time each time the key files were looked for).
  /// For finding files only: whoever reads or writes one asks the plain mapping again.
  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): and each name's place is worked out once, from its folder's place, with the case
  /// check read from that folder's names lowercased once (`project` below). Before, every name was projected twice and
  /// each projection lowercased every name of every folder above it again.
  func forOneWalk() throws -> BackendArrivalPaths {
    let seen = Seen()
    var made = try BackendArrivalPaths(anchors: anchors, platform: platform, caseInsensitive: caseInsensitive,
      inspect: { [inspect] path in try seen.node(path, inspect) }, entries: { [entries] path in try seen.names(path, entries) },
      tool: tool, catalogueExternal: catalogueExternal, validateCurrent: validateCurrent)
    made.oneWalk = seen
    return made
  }
  private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var nodes: [String: Node] = [:], folders: [String: [String]] = [:]
    private var lowered: [String: [String: [String]]] = [:]
    private var places: [PortablePath: Result<String, any Error>] = [:]
    /// One name's place in this walk, worked out once (a refusal too).
    func place(_ path: PortablePath, _ make: () throws -> String) throws -> String {
      if let held = lock.withLock({ places[path] }) { return try held.get() }
      let made = Result<String, any Error>(catching: make)
      lock.withLock { places[path] = made }
      return try made.get()
    }
    /// `projection`'s case check for one name: another name in the folder that differs from it only in capitals. The
    /// folder's names are lowercased once; the answer is the one `projection` gives.
    func caseConflict(_ folder: String, _ name: String, _ read: (String) throws -> [String]) throws -> Bool {
      let index: [String: [String]]
      if let held = lock.withLock({ lowered[folder] }) { index = held }
      else {
        index = try Dictionary(grouping: read(folder), by: { $0.lowercased() })
        lock.withLock { lowered[folder] = index }
      }
      return index[name.lowercased()]?.contains { Array($0.utf8) != Array(name.utf8) } ?? false
    }
    func node(_ path: String, _ read: (String) throws -> Node) throws -> Node {
      if let held = lock.withLock({ nodes[path] }) { return held }
      let node = try autoreleasepool { try read(path) }
      lock.withLock { nodes[path] = node }
      return node
    }
    func names(_ path: String, _ read: (String) throws -> [String]) throws -> [String] {
      if let held = lock.withLock({ folders[path] }) { return held }
      let names = try autoreleasepool { try read(path) }
      lock.withLock { folders[path] = names }
      return names
    }
  }

  /// Rechecks the retained mapping without touching the disk. Final file owners call this
  /// inside their reservation as well as during path projection.
  public func checkCurrent() throws { try validateCurrent() }

  /// Normalize a placed document only after independently parsing and checking its actual
  /// declared path values. Replacing an arbitrary value with the expected path would merely
  /// echo the signed input and could acknowledge a document still pointing at another Mac.
  public func readback(_ value: CloudValue, declarations: [PathField]) throws -> CloudValue {
    try validateCurrent()
    for field in declarations {
      var actual = value.raw
      for component in try Self.pointer(field.pointer) {
        if let members = actual.fields {
          guard members.filter({ $0.key == component }).count == 1 else { throw ArrivalPathFailure.invalidField }
          actual = actual[component]
        } else if let members = actual.elements, let index = Int(component), String(index) == component,
          members.indices.contains(index) {
          actual = members[index]
        } else { throw ArrivalPathFailure.invalidField }
      }
      let path = try project(field.path)
      let expected: String
      switch field.syntax {
      case .posixArgv, .powershellArgv, .ssh: expected = try Self.quoteArgument(path, syntax: field.syntax)
      case .json, .toml, .plist: expected = path
      }
      guard actual.string == expected else { throw ArrivalReceiveFailure.ownerVerification }
    }
    return try fields(value, declarations: declarations, normalized: true)
  }

  public static func diskNode(_ path: String) throws -> Node {
    // 1 Jan 2027: asked for every name of every project at each look at the key files. One plain question; only an answer
    // other than "it is there" or "there is no such name" goes to Foundation, which says what is wrong as before.
    var info = stat()
    let spelled = ArrivalNativeSystemPath.path(path)
    if !spelled.utf8.contains(0), !spelled.isEmpty {
      if lstat(spelled, &info) == 0 { return info.st_mode & S_IFMT == S_IFLNK ? .symbolicLink : .ordinary }
      if errno == ENOENT { return .missing }
    }
    do {
      let attributes = try FileManager.default.attributesOfItem(atPath: ArrivalNativeSystemPath.path(path))
      return attributes[.type] as? FileAttributeType == .typeSymbolicLink ? .symbolicLink : .ordinary
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return .missing }
  }
  public static func diskEntries(_ path: String) throws -> [String] {
    if try diskNode(path) == .missing { return [] }
    return try FileManager.default.contentsOfDirectory(atPath: path)
  }

  /// Aliases are consulted only on the explicit legacy read path, never exported with the record.
  public func export(_ absolutePath: String, legacy: Bool = false) throws -> PortablePath {
    try validateCurrent()
    let input = try Self.components(absolutePath)
    var matches: [(Anchor, Int)] = []
    for anchor in anchors {
      for prefix in [anchor.localPath] + (legacy ? anchor.legacyAliases : []) {
        let parts = try Self.components(prefix)
        let insensitive = Self.isWindows(prefix)
        if input.count >= parts.count && zip(input, parts).allSatisfy({ pair in insensitive ? pair.0.lowercased() == pair.1.lowercased() : pair.0 == pair.1 }) {
          matches.append((anchor, parts.count))
        }
      }
    }
    if matches.isEmpty {
      guard let catalogueExternal else { throw ArrivalPathFailure.unknownRoot }
      let root = try catalogueExternal(absolutePath)
      guard root.identity.anchor == .project else { throw ArrivalPathFailure.invalidPath }
      return try BackendArrivalPaths(anchors: [root], platform: platform, caseInsensitive: caseInsensitive,
                                     inspect: inspect, entries: entries, tool: tool).export(absolutePath)
    }
    let length = matches.map(\.1).max() ?? 0
    let longest = matches.filter { $0.1 == length }
    guard let match = longest.first, Set(longest.map { $0.0.identity }).count == 1 else { throw ArrivalPathFailure.ambiguousRoot }
    return try PortablePath(anchor: match.0.identity.anchor, projectId: match.0.identity.projectId,
                            rootId: match.0.identity.rootId, segments: Array(input.dropFirst(length)))
  }

  /// Invalid/traversing records keep their original sealed bytes for the receiving owner's version store.
  public func projectRecord(_ original: Data) throws -> RecordProjection {
    let path: PortablePath
    do { path = try CloudWire.decode(PortablePath.self, from: original) }
    catch { return .retained(original: original, reason: .invalidPath, safeSibling: nil) }
    do {
      switch try projection(path) {
      case .ready(let destination): return .ready(path: path, destination: destination)
      case .retained(_, let reason, let sibling): return .retained(original: original, reason: reason, safeSibling: sibling)
      }
    } catch ArrivalPathFailure.unknownRoot {
      return .retained(original: original, reason: .unknownRoot, safeSibling: nil)
    }
  }

  public func project(_ path: PortablePath) throws -> String {
    if let oneWalk { return try oneWalk.place(path) { try walkProject(path, oneWalk) } }
    return try projectWhole(path)
  }
  private func projectWhole(_ path: PortablePath) throws -> String {
    switch try projection(path) {
    case .ready(let destination): return destination
    case .retained(_, let reason, _):
      throw reason == .unsafeParent ? ArrivalPathFailure.unsafeParent : ArrivalPathFailure.invalidPath
    }
  }
  /// One walk (CPU-SAMPLE-0.23.6.15): a name's place is its folder's place (worked out once) plus the checks `projection`
  /// makes for that last name, in the same order. Anything else (an anchor itself, a folder that was refused, a reserved
  /// name, a case clash, a check that could not be made) goes the whole way, so every answer and refusal is the plain one.
  private func walkProject(_ path: PortablePath, _ walk: Seen) throws -> String {
    guard let name = path.segments.last, !(platform == .windows && Self.reserved(name)) else { return try projectWhole(path) }
    try validateCurrent()
    try path.validate()
    let folder: String, conflict: Bool
    do {
      let parent = try PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: Array(path.segments.dropLast()))
      folder = try walk.place(parent) { try walkProject(parent, walk) }
      if caseInsensitive { conflict = try walk.caseConflict(folder, name, entries) } else { conflict = false }
    } catch { return try projectWhole(path) }
    guard !conflict else { return try projectWhole(path) }
    let separator = platform == .windows ? "\\" : "/"
    let destination = folder + (folder.hasSuffix(separator) ? "" : separator) + name
    guard try inspect(destination) != .symbolicLink else { throw ArrivalPathFailure.unsafeParent }
    return destination
  }

  public func projection(_ path: PortablePath) throws -> Projection {
    try validateCurrent()
    try path.validate()
    guard let anchor = anchors.first(where: { $0.identity.anchor == path.anchor && $0.identity.projectId == path.projectId && $0.identity.rootId == path.rootId }) else {
      throw ArrivalPathFailure.unknownRoot
    }
    let separator = platform == .windows ? "\\" : "/"
    let parts = try Self.components(anchor.localPath)
    var destination = platform == .windows ? String(parts.first ?? "") + separator : separator
    guard try inspect(destination) != .symbolicLink else { return .retained(path: path, reason: .unsafeParent, safeSibling: nil) }
    // A declared root can itself sit below a symlink. Inspect all parents, not just its final component.
    for part in (platform == .windows ? Array(parts.dropFirst()) : parts) {
      destination += (destination.hasSuffix(separator) ? "" : separator) + part
      guard try inspect(destination) != .symbolicLink else { return .retained(path: path, reason: .unsafeParent, safeSibling: nil) }
    }
    for segment in path.segments {
      if platform == .windows && Self.reserved(segment) {
        return .retained(path: path, reason: .reservedName, safeSibling: try sibling(parent: destination, seed: path))
      }
      let caseConflict: Bool
      if !caseInsensitive { caseConflict = false }
      else if let directoryNames { caseConflict = try directoryNames.conflicts(destination, name: segment, read: entries) }
      else { caseConflict = try entries(destination).contains { $0.lowercased() == segment.lowercased() && Array($0.utf8) != Array(segment.utf8) } }
      if caseConflict {
        return .retained(path: path, reason: .caseConflict, safeSibling: try sibling(parent: destination, seed: path))
      }
      destination += (destination.hasSuffix(separator) ? "" : separator) + segment
      guard try inspect(destination) != .symbolicLink else { return .retained(path: path, reason: .unsafeParent, safeSibling: nil) }
    }
    return .ready(destination)
  }

  /// A safe suggestion only. Placement/version storage remains the receiving owner's atomic operation.
  private func sibling(parent: String, seed: PortablePath) throws -> String {
    let id = String(BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(seed)).prefix(16))
    let separator = platform == .windows ? "\\" : "/"
    let names = try entries(parent).map { $0.lowercased() }
    for n in 1...999 {
      let name = "td-arrival-" + id + (n == 1 ? "" : "-" + String(n))
      let candidate = parent + (parent.hasSuffix(separator) ? "" : separator) + name
      if !names.contains(name), try inspect(candidate) == .missing { return candidate }
    }
    throw CloudFailure.unavailable
  }

  /// Links escaping the declared anchor are retained as inert metadata, never made executable.
  public func relativeLink(from link: PortablePath, to target: PortablePath) throws -> Projection {
    try link.validate()
    try target.validate()
    guard let leaf = link.segments.last else { throw ArrivalPathFailure.invalidPath }
    guard link.anchor == target.anchor, link.projectId == target.projectId, link.rootId == target.rootId else {
      return .retained(path: target, reason: .escapingLink, safeSibling: nil)
    }
    let parent = Array(link.segments.dropLast())
    let parentPath = try PortablePath(anchor: link.anchor, projectId: link.projectId, rootId: link.rootId, segments: parent)
    let directory = try project(parentPath)
    // An existing managed link is the leaf being verified/replaced, never a parent to follow.
    if platform == .windows, Self.reserved(leaf) { return .retained(path: link, reason: .reservedName, safeSibling: nil) }
    if caseInsensitive, try entries(directory).contains(where: {
      $0.lowercased() == leaf.lowercased() && Array($0.utf8) != Array(leaf.utf8)
    }) { return .retained(path: link, reason: .caseConflict, safeSibling: nil) }
    _ = try project(target)
    var common = 0
    while common < min(parent.count, target.segments.count), parent[common] == target.segments[common] { common += 1 }
    let parts = Array(repeating: "..", count: parent.count - common) + target.segments.dropFirst(common)
    return .ready(parts.isEmpty ? "." : parts.joined(separator: "/"))
  }

  public func invocation(_ reference: ToolRef, arguments: [PortableArg]) throws -> Invocation {
    try validateCurrent()
    let executable = try tool(reference)
    guard !reference.toolId.isEmpty, !executable.isEmpty, !executable.contains("\0") else { throw ArrivalPathFailure.missingTool }
    return try Invocation(executable: executable, arguments: arguments.map { arg in
      switch arg {
      case .literal(let value): guard !value.contains("\0") else { throw ArrivalPathFailure.invalidField }; return value
      case .path(let value): return try project(value)
      }
    })
  }

  public static func quoteArgument(_ value: String, syntax: PathField.Syntax) throws -> String {
    guard !value.contains("\0") else { throw ArrivalPathFailure.invalidField }
    switch syntax {
    case .posixArgv: return "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    case .powershellArgv: return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    case .json, .toml:
      let encoder = JSONEncoder()
      encoder.outputFormatting = .withoutEscapingSlashes
      return String(decoding: try encoder.encode(value), as: UTF8.self)
    case .ssh:
      guard !value.contains("\n"), !value.contains("\r"), !value.contains(where: { "%$*?".contains($0) }) else { throw ArrivalPathFailure.invalidField }
      return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    case .plist:
      return value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }
  }

  public func shellCommand(_ invocation: Invocation, syntax: PathField.Syntax) throws -> String {
    guard syntax == .posixArgv || syntax == .powershellArgv else { throw ArrivalPathFailure.unsupportedShell }
    let words = try ([invocation.executable] + invocation.arguments).map { try Self.quoteArgument($0, syntax: syntax) }
    return (syntax == .powershellArgv ? "& " : "") + words.joined(separator: " ")
  }

  /// Adapters parse their format and declare exact leaves. No search/replace runs over prose or source bytes.
  public func fields(_ value: CloudValue, declarations: [PathField], normalized: Bool = false) throws -> CloudValue {
    try validateCurrent()
    guard Set(declarations.map(\.pointer)).count == declarations.count else { throw ArrivalPathFailure.invalidField }
    var result = value.raw
    for field in declarations {
      try field.path.validate()
      let resolved = normalized ? field.path.template : try project(field.path)
      let text: String
      switch field.syntax {
      case .posixArgv, .powershellArgv, .ssh: text = try Self.quoteArgument(resolved, syntax: field.syntax)
      case .json, .toml, .plist: text = resolved
      }
      result = try Self.replacing(result, pointer: Self.pointer(field.pointer), value: .string(text))
    }
    return CloudValue(result)
  }

  public func writeJSON(original: Data, value: CloudValue, pathFields: [PathField]) throws -> WrittenDocument {
    try WrittenDocument(original: original, normalized: fields(value, declarations: pathFields, normalized: true),
                        bytes: CloudWire.canonical(fields(value, declarations: pathFields)))
  }

  public func writePlist(original: Data, value: CloudValue, pathFields: [PathField]) throws -> WrittenDocument {
    let projected = try fields(value, declarations: pathFields)
    return try WrittenDocument(original: original, normalized: fields(value, declarations: pathFields, normalized: true),
                               bytes: PropertyListSerialization.data(fromPropertyList: Self.plist(projected.raw), format: .xml, options: 0))
  }

  /// Adapters supply parsed UTF-8 value spans. Everything outside those exact leaves stays byte-identical.
  /// This preserves TOML integer/date types, comments and opaque settings without a second parser here.
  public func writeTOML(original: Data, value: CloudValue, pathFields: [PathField], spans: [FieldSpan]) throws -> WrittenDocument {
    let source = Data(original)
    let normalized = try fields(value, declarations: pathFields, normalized: true)
    _ = try fields(value, declarations: pathFields)
    guard Set(spans.map(\.pointer)) == Set(pathFields.map(\.pointer)), spans.count == pathFields.count else { throw ArrivalPathFailure.invalidField }
    let sorted = spans.sorted { $0.bytes.lowerBound < $1.bytes.lowerBound }
    var previousEnd = 0
    for span in sorted {
      guard span.bytes.lowerBound >= previousEnd, span.bytes.upperBound <= source.count, !span.bytes.isEmpty,
            String(data: source.subdata(in: span.bytes), encoding: .utf8) != nil else { throw ArrivalPathFailure.invalidField }
      previousEnd = span.bytes.upperBound
    }
    var bytes = source
    for span in sorted.reversed() {
      guard let field = pathFields.first(where: { $0.pointer == span.pointer }) else { throw ArrivalPathFailure.invalidField }
      let resolved = try project(field.path)
      let text: String
      switch field.syntax {
      case .posixArgv, .powershellArgv, .ssh: text = try Self.quoteArgument(resolved, syntax: field.syntax)
      case .json, .toml, .plist: text = resolved
      }
      let token = try Self.quoteArgument(text, syntax: .toml)
      bytes.replaceSubrange(span.bytes, with: token.utf8)
    }
    return WrittenDocument(original: original, normalized: normalized, bytes: bytes)
  }

  /// A single typed directive; the SSH owner merges Host blocks and retains original bytes.
  public func writeSSH(keyword: String, path: PortablePath) throws -> String {
    guard ["IdentityFile", "CertificateFile", "UserKnownHostsFile", "GlobalKnownHostsFile", "IdentityAgent", "Include"].contains(keyword) else {
      throw ArrivalPathFailure.invalidField
    }
    return try keyword + " " + Self.quoteArgument(project(path), syntax: .ssh) + "\n"
  }

  private static func pointer(_ text: String) throws -> [String] {
    if text.isEmpty { return [] }
    guard text.hasPrefix("/") else { throw ArrivalPathFailure.invalidField }
    return try text.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map { part in
      let string = String(part)
      var i = string.startIndex
      while i < string.endIndex {
        if string[i] == "~" {
          i = string.index(after: i)
          guard i < string.endIndex, string[i] == "0" || string[i] == "1" else { throw ArrivalPathFailure.invalidField }
        }
        i = string.index(after: i)
      }
      return string.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
    }
  }
  private static func replacing(_ tree: NativeRPCValue, pointer: [String], value: NativeRPCValue) throws -> NativeRPCValue {
    guard let first = pointer.first else {
      guard case .string = tree else { throw ArrivalPathFailure.invalidField }
      return value
    }
    switch tree {
    case .object(let members):
      guard members.filter({ $0.key == first }).count == 1 else { throw ArrivalPathFailure.invalidField }
      return .object(try members.map { member in
        .init(member.key, member.key == first ? try replacing(member.value, pointer: Array(pointer.dropFirst()), value: value) : member.value)
      })
    case .array(var members):
      guard let index = Int(first), String(index) == first, members.indices.contains(index) else { throw ArrivalPathFailure.invalidField }
      members[index] = try replacing(members[index], pointer: Array(pointer.dropFirst()), value: value)
      return .array(members)
    default: throw ArrivalPathFailure.invalidField
    }
  }
  private static func plist(_ value: NativeRPCValue) throws -> Any {
    switch value {
    case .string(let s): return s
    case .bool(let b): return b
    case .number(let n): guard n.isFinite else { throw ArrivalPathFailure.invalidField }; return n
    case .array(let a): return try a.map(plist)
    case .object(let f):
      guard Set(f.map(\.key)).count == f.count else { throw ArrivalPathFailure.invalidField }
      return try Dictionary(uniqueKeysWithValues: f.map { ($0.key, try plist($0.value)) })
    default: throw ArrivalPathFailure.invalidField
    }
  }
  private static func isWindows(_ path: String) -> Bool {
    let bytes = Array(path.utf8)
    return bytes.count >= 3 && ((65...90).contains(bytes[0]) || (97...122).contains(bytes[0])) && bytes[1] == 58 && (bytes[2] == 92 || bytes[2] == 47)
  }
  private static func components(_ path: String) throws -> [String] {
    guard !path.contains("\0"), path.hasPrefix("/") || isWindows(path), !path.hasPrefix("//") else { throw ArrivalPathFailure.invalidPath }
    let normalized = isWindows(path) ? path.replacingOccurrences(of: "\\", with: "/") : path
    let parts = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    let segments = isWindows(path) ? Array(parts.dropFirst()) : parts
    guard segments.allSatisfy(PortablePath.validSegment) else { throw ArrivalPathFailure.invalidPath }
    return parts
  }
  private static func reserved(_ name: String) -> Bool {
    let stem = name.split(separator: ".", omittingEmptySubsequences: false).first.map(String.init)?.uppercased() ?? ""
    return name.hasSuffix(".") || name.hasSuffix(" ") || name.unicodeScalars.contains(where: { $0.value < 32 }) || name.contains(where: { "<>\"|?*".contains($0) }) ||
      ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"].contains(stem)
  }
}
