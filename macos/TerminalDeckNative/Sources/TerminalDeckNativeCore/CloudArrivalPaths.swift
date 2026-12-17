import Foundation

/// Wire paths contain identity and spelling only. Device locations belong to the local folder owner.
public struct PortablePath: Codable, Equatable, Hashable, Sendable {
  public enum Anchor: String, Codable, Sendable { case home, deck, project }
  public let anchor: Anchor
  public let projectId: String?
  public let rootId: String?
  public let segments: [String]

  public init(anchor: Anchor, projectId: String? = nil, rootId: String? = nil, segments: [String] = []) throws {
    self.anchor = anchor
    self.projectId = projectId
    self.rootId = rootId
    self.segments = segments
    try validate()
  }

  public func validate() throws {
    if anchor == .project {
      guard let projectId, let rootId, Self.validIdentity(projectId), Self.validIdentity(rootId) else { throw ArrivalPathFailure.invalidPath }
    } else if projectId != nil || rootId != nil { throw ArrivalPathFailure.invalidPath }
    guard segments.allSatisfy(Self.validSegment) else { throw ArrivalPathFailure.invalidPath }
  }

  private static func validIdentity(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 256 && !value.contains(where: { ":}/\\\0\r\n".contains($0) })
  }

  public static func validSegment(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.contains(where: { "/\\:\0".contains($0) })
  }

  private enum CodingKeys: String, CodingKey { case anchor, projectId, rootId, segments }
  public init(from decoder: Decoder) throws {
    try arrivalPathKeys(decoder, allowed: ["anchor", "projectId", "rootId", "segments"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(anchor: c.decode(Anchor.self, forKey: .anchor), projectId: c.decodeIfPresent(String.self, forKey: .projectId),
                  rootId: c.decodeIfPresent(String.self, forKey: .rootId), segments: c.decode([String].self, forKey: .segments))
  }

  public init(template: String) throws {
    guard let close = template.firstIndex(of: "}") else { throw ArrivalPathFailure.invalidPath }
    let head = String(template[...close])
    let tail = String(template[template.index(after: close)...])
    guard tail.isEmpty || tail.hasPrefix("/"), !tail.hasSuffix("/"), !tail.contains("//") else { throw ArrivalPathFailure.invalidPath }
    let segments = tail.isEmpty ? [] : tail.dropFirst().split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    if head == "${TD_HOME}" { try self.init(anchor: .home, segments: segments) }
    else if head == "${TD_DECK}" { try self.init(anchor: .deck, segments: segments) }
    else {
      guard head.hasPrefix("${TD_PROJECT:") else { throw ArrivalPathFailure.invalidPath }
      let ids = head.dropFirst("${TD_PROJECT:".count).dropLast().split(separator: ":", omittingEmptySubsequences: false)
      guard ids.count == 2 else { throw ArrivalPathFailure.invalidPath }
      try self.init(anchor: .project, projectId: String(ids[0]), rootId: String(ids[1]), segments: segments)
    }
  }

  public var template: String {
    let head: String
    switch anchor {
    case .home: head = "${TD_HOME}"
    case .deck: head = "${TD_DECK}"
    case .project: head = "${TD_PROJECT:\(projectId ?? ""):\(rootId ?? "")}"
    }
    return head + (segments.isEmpty ? "" : "/" + segments.joined(separator: "/"))
  }
}

public enum ArrivalPathFailure: Error, Equatable, Sendable {
  case invalidPath, unknownRoot, ambiguousRoot, unsafeParent, invalidField, missingTool, unsupportedShell
}

public struct PathField: Codable, Equatable, Sendable {
  public enum Syntax: String, Codable, Sendable {
    case json, toml, ssh, plist
    case posixArgv = "posix-argv"
    case powershellArgv = "powershell-argv"
  }
  /// JSON Pointer for trees; adapters use the same escaped component convention for other formats.
  public let pointer: String
  public let syntax: Syntax
  public let path: PortablePath
  public init(pointer: String, syntax: Syntax, path: PortablePath) {
    self.pointer = pointer
    self.syntax = syntax
    self.path = path
  }
}

public enum PortableArg: Codable, Equatable, Sendable {
  case literal(String)
  case path(PortablePath)
  private enum CodingKeys: String, CodingKey { case literal, path }
  public init(from decoder: Decoder) throws {
    try arrivalPathKeys(decoder, allowed: ["literal", "path"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    guard c.contains(.literal) != c.contains(.path) else { throw ArrivalPathFailure.invalidField }
    if c.contains(.literal) { self = .literal(try c.decode(String.self, forKey: .literal)) }
    else { self = .path(try c.decode(PortablePath.self, forKey: .path)) }
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .literal(let value): try c.encode(value, forKey: .literal)
    case .path(let value): try c.encode(value, forKey: .path)
    }
  }
}

public struct ToolRef: Codable, Equatable, Sendable {
  public let toolId: String
  /// A hint only; the receiving program owner resolves the installed executable locally.
  public let platformExecutable: String?
  public init(toolId: String, platformExecutable: String? = nil) {
    self.toolId = toolId
    self.platformExecutable = platformExecutable
  }
  private enum CodingKeys: String, CodingKey { case toolId, platformExecutable }
  public func encode(to encoder: Encoder) throws {
    guard !toolId.isEmpty, !toolId.contains("\0") else { throw ArrivalPathFailure.invalidField }
    if let hint = platformExecutable {
      guard PortablePath.validSegment(hint) else { throw ArrivalPathFailure.invalidField }
    }
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(toolId, forKey: .toolId)
    try c.encodeIfPresent(platformExecutable, forKey: .platformExecutable)
  }
}

/// New machines/paths payload. Local absolute paths, aliases and provider homes never enter it.
public struct ArrivalPathRecord: Codable, Equatable, Sendable {
  public let v: Int
  public let deviceId: String
  public let projectId: String
  public let rootId: String
  public let path: PortablePath
  public let updatedAt: Int64
  public init(deviceId: String, projectId: String, rootId: String, updatedAt: Int64) throws {
    self.v = 2
    self.deviceId = deviceId
    self.projectId = projectId
    self.rootId = rootId
    self.path = try PortablePath(anchor: .project, projectId: projectId, rootId: rootId)
    self.updatedAt = updatedAt
  }
}

private struct ArrivalPathCodingKey: CodingKey {
  let stringValue: String
  let intValue: Int? = nil
  init?(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}

private func arrivalPathKeys(_ decoder: Decoder, allowed: Set<String>) throws {
  let keys = try decoder.container(keyedBy: ArrivalPathCodingKey.self).allKeys.map(\.stringValue)
  guard Set(keys).isSubset(of: allowed) else { throw ArrivalPathFailure.invalidField }
}
