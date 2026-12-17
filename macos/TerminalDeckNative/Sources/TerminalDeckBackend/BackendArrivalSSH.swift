import Foundation
import TerminalDeckNativeCore

/// A parser, never an SSH invocation. Unknown/executable directives remain sealed versions.
/// Only independent literal Host blocks may be activated on another computer.
public enum BackendArrivalSSH {
  public enum Failure: Error, Sendable { case invalidConfiguration, unsafeDirective, unresolvedPath }
  public struct Directive: Codable, Equatable, Sendable {
    public let name: String
    public let values: [String]
    public let paths: [PortablePath]
  }
  public struct Block: Codable, Equatable, Sendable {
    public let hosts: [String]
    public let directives: [Directive]
    public let safeToActivate: Bool
  }
  public struct Configuration: Codable, Equatable, Sendable {
    public let blocks: [Block]
    public let references: [PortablePath]
    public let complete: Bool
  }
  public struct Merge: Sendable {
    public let bytes: Data
    public let conflicts: [Block]
    public let added: Int
  }
  private static let safeNames: Set<String> = [
    "hostname", "user", "port", "identityfile", "identitiesonly", "addressfamily",
    "batchmode", "compression", "connecttimeout", "connectionattempts", "serveraliveinterval",
    "serveralivecountmax", "tcpkeepalive", "preferredauthentications", "pubkeyauthentication"
  ]

  /// OpenSSH words allow quoted paths with spaces, escaped quotes and trailing comments.
  public static func words(_ line: String) throws -> [String] {
    var output: [String] = [], word = "", quote: Character?, escaped = false, started = false
    for character in line {
      if escaped { word.append(character); escaped = false; started = true; continue }
      if character == "\\" { escaped = true; started = true; continue }
      if let current = quote {
        if character == current { quote = nil } else { word.append(character) }
        started = true
      } else if character == "\"" || character == "'" {
        quote = character; started = true
      } else if character == "#" { break
      } else if character.isWhitespace || character == "=" {
        if started { output.append(word); word = ""; started = false }
      } else { word.append(character); started = true }
    }
    guard quote == nil, !escaped else { throw Failure.invalidConfiguration }
    if started { output.append(word) }
    return output
  }

  /// Include expansion is metadata-only discovery's job. Included files are parsed independently;
  /// Include and Match are never emitted into an active destination configuration.
  public static func capture(_ bytes: Data, paths: BackendArrivalPaths,
    relativeTo: String) throws -> Configuration {
    guard let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else { throw Failure.invalidConfiguration }
    var blocks: [Block] = [], hosts: [String] = [], directives: [Directive] = []
    var safe = true, complete = true, references: [PortablePath] = []
    func finish() {
      if !hosts.isEmpty || !directives.isEmpty {
        blocks.append(Block(hosts: hosts, directives: directives, safeToActivate: safe && !hosts.isEmpty))
      }
    }
    for line in text.components(separatedBy: .newlines) {
      let tokens = try words(line)
      guard let first = tokens.first else { continue }
      let name = first.lowercased(), values = Array(tokens.dropFirst())
      guard !values.isEmpty else { throw Failure.invalidConfiguration }
      if name == "host" || name == "match" {
        finish(); hosts = name == "host" ? values : []; directives = []
        safe = name == "host" && values.allSatisfy(literalHost)
        if name == "match" { safe = false; complete = false }
        continue
      }
      var portable: [PortablePath] = []
      if name == "identityfile" || name == "include" {
        for value in values where value.lowercased() != "none" {
          do {
            // An unanchored IdentityFile depends on the SSH process's working directory, which
            // is not configuration-file identity. Preserve it inert instead of guessing a folder.
            if name == "identityfile", !value.hasPrefix("/"), !value.hasPrefix("~/") { throw Failure.unresolvedPath }
            let base = try (name == "include" ? includeBase(paths) : relativeTo)
            let path = try referencedPath(value, paths: paths, relativeTo: base, allowGlobs: name == "include")
            portable.append(path); references.append(path)
          } catch { safe = false; complete = false }
        }
        if name == "include" { safe = false }
        if name == "identityfile", values.count != 1 { safe = false; complete = false }
      }
      if !safeNames.contains(name) { safe = false }
      let literals = name == "identityfile" && values.map({ $0.lowercased() }) == ["none"] ? ["none"] : values
      directives.append(Directive(name: name, values: portable.isEmpty ? literals : [], paths: portable))
    }
    finish()
    return Configuration(blocks: blocks, references: Array(Set(references)).sorted { $0.template < $1.template }, complete: complete)
  }

  /// OpenSSH's local manual specifies ~/.ssh for relative user Include paths, even in a nested
  /// included file. This is a known home anchor, not a source-user prefix replacement.
  public static func includeBase(_ paths: BackendArrivalPaths) throws -> String {
    guard let home = paths.anchors.first(where: { $0.identity.anchor == .home }) else { throw Failure.unresolvedPath }
    return home.localPath + "/.ssh"
  }

  public static func referencedPath(_ value: String, paths: BackendArrivalPaths, relativeTo: String,
    allowGlobs: Bool = false) throws -> PortablePath {
    // %h/%r/%d, environment expansion and globs have execution-dependent meaning.
    let forbidden = allowGlobs ? "%$\0\r\n" : "%$*?[]\0\r\n"
    guard !value.contains(where: { forbidden.contains($0) }) else { throw Failure.unresolvedPath }
    let expanded: String
    if value.hasPrefix("~/"), let home = paths.anchors.first(where: { $0.identity.anchor == .home }) {
      expanded = home.localPath + "/" + value.dropFirst(2)
    } else if value.hasPrefix("/") { expanded = value
    } else if value.hasPrefix("~") { throw Failure.unresolvedPath
    } else { expanded = relativeTo + "/" + value }
    return try paths.export(expanded)
  }

  private static func literalHost(_ value: String) -> Bool {
    !value.isEmpty && !value.hasPrefix("-") && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }
  }
  private static func render(_ block: Block, paths: BackendArrivalPaths) throws -> String {
    guard block.safeToActivate, !block.hosts.isEmpty, block.hosts.allSatisfy(literalHost) else { throw Failure.unsafeDirective }
    var lines = ["Host " + block.hosts.joined(separator: " ")]
    for directive in block.directives {
      guard safeNames.contains(directive.name) else { throw Failure.unsafeDirective }
      let values: [String]
      if directive.name == "identityfile", !directive.paths.isEmpty {
        guard directive.paths.count == 1, directive.values.isEmpty else { throw Failure.invalidConfiguration }
        values = try directive.paths.map { try BackendArrivalPaths.quoteArgument(paths.project($0), syntax: .ssh) }
      } else {
        guard directive.paths.isEmpty, !directive.values.isEmpty else { throw Failure.invalidConfiguration }
        if directive.name == "identityfile", directive.values != ["none"] { throw Failure.unsafeDirective }
        values = try directive.values.map { try BackendArrivalPaths.quoteArgument($0, syntax: .ssh) }
      }
      lines.append("  " + directive.name + " " + values.joined(separator: " "))
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// Existing bytes stay byte-for-byte. Overlapping blocks, wildcard/global defaults and Match
  /// may affect precedence, so an ambiguous merge is retained rather than changing SSH behaviour.
  public static func merge(existing: Data, incoming: Configuration, paths: BackendArrivalPaths,
    relativeTo: String) throws -> Merge {
    let current = try capture(existing, paths: paths, relativeTo: relativeTo)
    var bytes = existing, conflicts: [Block] = [], accepted = current.blocks, added = 0
    let ambiguous = current.blocks.contains { !$0.safeToActivate }
    for block in incoming.blocks {
      if accepted.contains(block) { continue }
      let names = Set(block.hosts.map { $0.lowercased() })
      if ambiguous || !block.safeToActivate || accepted.contains(where: { !names.isDisjoint(with: $0.hosts.map { $0.lowercased() }) }) {
        conflicts.append(block); continue
      }
      let rendered = try render(block, paths: paths)
      if !bytes.isEmpty, bytes.last != 10 { bytes.append(10) }
      bytes.append(Data(rendered.utf8)); accepted.append(block); added += 1
    }
    return Merge(bytes: bytes, conflicts: conflicts, added: added)
  }

  /// Called under the existing SSH writer lease after the incoming original/version was retained.
  /// The source's typed blocks carry PortablePaths, so this never guesses a source home prefix.
  public static func place(_ incoming: Configuration, at destination: String,
    paths: BackendArrivalPaths) throws -> Merge {
    let existing: Data
    switch try BackendArrivalKeys.Disk.node(destination) {
    case .missing: existing = Data()
    case .file: existing = try BackendArrivalKeys.Disk.read(destination)
    case .directory, .symbolicLink, .other: throw Failure.unsafeDirective
    }
    let result = try merge(existing: existing, incoming: incoming, paths: paths,
      relativeTo: URL(fileURLWithPath: destination).deletingLastPathComponent().path)
    guard result.bytes != existing else { return result }
    if try BackendArrivalKeys.Disk.node(destination) == .missing {
      let expected = BackendArrivalKeys.Sealed(reference: "projected-ssh", rawBytes: Int64(result.bytes.count),
        rawSha256: BackendArrivalKeys.Disk.hash(result.bytes))
      guard try BackendArrivalKeys.Disk.add(result.bytes, to: destination, expected: expected) != .keptVersion else {
        throw BackendArrivalKeys.Failure.conflict
      }
    } else {
      try BackendArrivalKeys.Disk.replaceConfiguration(result.bytes, at: destination, expecting: existing)
    }
    return result
  }

  /// Logical union only: retaining a host key is not a connection or a trust decision. Different
  /// algorithms/keys for the same host remain separate records; comments never become commands.
  public static func mergeKnownHosts(existing: Data, incoming: Data) throws -> Data {
    func lines(_ bytes: Data) throws -> [String] {
      guard let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else { throw Failure.invalidConfiguration }
      return text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
    func identity(_ line: String) throws -> String {
      let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
      if fields.first?.hasPrefix("#") == true { return line }
      let offset = fields.first?.hasPrefix("@") == true ? 1 : 0
      guard fields.count >= offset + 3, Data(base64Encoded: fields[offset + 2]) != nil else { throw Failure.invalidConfiguration }
      return fields.prefix(offset + 3).joined(separator: " ")
    }
    let old = try lines(existing)
    var seen = try Set(old.map(identity)), result = existing
    for line in try lines(incoming) {
      if seen.insert(try identity(line)).inserted {
        if !result.isEmpty, result.last != 10 { result.append(10) }
        result.append(Data((line + "\n").utf8))
      }
    }
    return result
  }
}
