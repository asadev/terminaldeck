import Foundation
import TerminalDeckNativeCore

/// Only these portable definitions leave the machine. Root locations and aliases stay with the folder owner.
public struct BackendArrivalProject: Codable, Equatable, Sendable {
  public struct Root: Codable, Equatable, Sendable {
    public let rootId: String
    public let relativeName: String
    public init(rootId: String, relativeName: String) {
      self.rootId = rootId
      self.relativeName = relativeName
    }
  }
  public let projectId: String
  public let name: String
  public let iconRef: String?
  public let leadSeatId: String?
  public let roots: [Root]
  public let repositoryIds: [String]
  public let lastWorkedAt: Int64?
  public init(projectId: String, name: String, iconRef: String? = nil, leadSeatId: String? = nil,
              roots: [Root], repositoryIds: [String] = [], lastWorkedAt: Int64? = nil) {
    self.projectId = projectId
    self.name = name
    self.iconRef = iconRef
    self.leadSeatId = leadSeatId
    self.roots = roots
    self.repositoryIds = repositoryIds
    self.lastWorkedAt = lastWorkedAt
  }
}

public struct BackendArrivalServer: Codable, Equatable, Sendable {
  public let serverId: String
  public let name: String
  public let host: String
  public let port: Int
  /// The server owner supplies portable settings; credential bytes belong to the Keys owner.
  public let settings: CloudValue
  public let credentialRefs: [String]
  public init(serverId: String, name: String, host: String, port: Int, settings: CloudValue,
              credentialRefs: [String]) {
    self.serverId = serverId
    self.name = name
    self.host = host
    self.port = port
    self.settings = settings
    self.credentialRefs = credentialRefs
  }
}

/// A projection of the live account roster, never a second device store or a private-key container.
public struct BackendArrivalDevice: Codable, Equatable, Sendable {
  public let deviceId: String
  public let name: String
  public let platform: String
  public let lastSeenAt: Int64?
  public let role: String
  public init(deviceId: String, name: String, platform: String, lastSeenAt: Int64?, role: String) {
    self.deviceId = deviceId
    self.name = name
    self.platform = platform
    self.lastSeenAt = lastSeenAt
    self.role = role
  }
}

public struct BackendArrivalDiscovery: Sendable {
  public struct RootLocation: Equatable, Sendable {
    public let projectId: String
    public let rootId: String
    public let path: String
    public init(projectId: String, rootId: String, path: String) {
      self.projectId = projectId
      self.rootId = rootId
      self.path = path
    }
  }
  public struct KnownProjects: Sendable {
    public let records: [BackendArrivalProject]
    public let locations: [RootLocation]
    public init(records: [BackendArrivalProject], locations: [RootLocation]) {
      self.records = records
      self.locations = locations
    }
  }
  public struct SessionFolder: Equatable, Sendable {
    public let path: String
    public let workedAt: Int64
    public init(path: String, workedAt: Int64) {
      self.path = path
      self.workedAt = workedAt
    }
  }
  public struct Projects: Sendable {
    public let records: [BackendArrivalProject]
    /// Walk each outer root once, assigning files to the most specific declared identity with owner(of:).
    public let scanRoots: [String]
    public let locations: [RootLocation]
    public let unavailableRoots: [RootLocation]
    /// Local evidence only. U04 forbids silently promoting these into projects or excluding older known roots.
    public let recentFolders: [SessionFolder]
    public var scanComplete: Bool { unavailableRoots.isEmpty }
    public func owner(of path: String) -> RootLocation? {
      guard !unavailableRoots.contains(where: { !$0.path.isEmpty && BackendArrivalDiscovery.contains($0.path, path) }) else {
        return nil
      }
      return locations.filter { BackendArrivalDiscovery.contains($0.path, path) }
        .sorted { a, b in
          if a.path.count != b.path.count { return a.path.count > b.path.count }
          return (a.projectId, a.rootId) < (b.projectId, b.rootId)
        }.first
    }
  }
  public struct Ports: Sendable {
    public let projects: @Sendable () async throws -> KnownProjects
    public let sessionFolders: @Sendable () async throws -> [SessionFolder]
    public let servers: @Sendable () async throws -> [BackendArrivalServer]
    public let devices: @Sendable () async throws -> [BackendArrivalDevice]
    /// Resolve only the exact supplied path, without enumerating its parents or siblings. nil means unavailable.
    public let canonicalDirectory: @Sendable (String) async throws -> String?
    public let mappedDestination: @Sendable (String, String) async throws -> String?
    public init(projects: @escaping @Sendable () async throws -> KnownProjects,
                sessionFolders: @escaping @Sendable () async throws -> [SessionFolder],
                servers: @escaping @Sendable () async throws -> [BackendArrivalServer],
                devices: @escaping @Sendable () async throws -> [BackendArrivalDevice],
                canonicalDirectory: @escaping @Sendable (String) async throws -> String?,
                mappedDestination: @escaping @Sendable (String, String) async throws -> String?) {
      self.projects = projects
      self.sessionFolders = sessionFolders
      self.servers = servers
      self.devices = devices
      self.canonicalDirectory = canonicalDirectory
      self.mappedDestination = mappedDestination
    }
  }
  private let ports: Ports
  private let home: URL
  private let deck: URL
  private let developmentRoot: URL?
  private let now: @Sendable () -> Int64
  private let occupied: @Sendable (String) -> Bool
  public init(ports: Ports, home: URL, deck: URL, developmentRoot: URL? = nil,
              now: @escaping @Sendable () -> Int64,
              occupied: @escaping @Sendable (String) -> Bool) throws {
    guard home.isFileURL, deck.isFileURL, developmentRoot?.isFileURL != false else {
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
    self.ports = ports
    self.home = home
    self.deck = deck
    self.developmentRoot = developmentRoot
    self.now = now
    self.occupied = occupied
  }

  public func projects() async throws -> Projects {
    let known = try await ports.projects()
    guard Set(known.records.map(\.projectId)).count == known.records.count else {
      throw BackendArrivalDiscoveryFailure.duplicateIdentity
    }
    var declared = Set<PortablePath>()
    for project in known.records {
      guard !project.name.isEmpty else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
      for root in project.roots {
        let identity = try PortablePath(anchor: .project, projectId: project.projectId, rootId: root.rootId)
        guard PortablePath.validSegment(root.relativeName), declared.insert(identity).inserted else {
          throw BackendArrivalDiscoveryFailure.duplicateIdentity
        }
      }
    }
    var locations: [RootLocation] = []
    var unavailable: [RootLocation] = []
    var located = Set<PortablePath>()
    for location in known.locations {
      let identity = try PortablePath(anchor: .project, projectId: location.projectId, rootId: location.rootId)
      guard declared.contains(identity), located.insert(identity).inserted else {
        throw BackendArrivalDiscoveryFailure.duplicateIdentity
      }
      try Self.validateLocalPath(location.path)
      guard let canonical = try await ports.canonicalDirectory(location.path) else {
        unavailable.append(location)
        continue
      }
      try Self.validateLocalPath(canonical)
      // A session in home is not authority to scan every other project's or application's data.
      guard canonical != "/", canonical != home.path, canonical != deck.path else {
        unavailable.append(location)
        continue
      }
      locations.append(.init(projectId: location.projectId, rootId: location.rootId, path: canonical))
    }
    // A known but unmapped root is waiting, not a successful empty enumeration.
    for project in known.records {
      for root in project.roots {
        let identity = try PortablePath(anchor: .project, projectId: project.projectId, rootId: root.rootId)
        if !located.contains(identity) {
          unavailable.append(.init(projectId: project.projectId, rootId: root.rootId, path: ""))
        }
      }
    }
    let paths = Set(locations.map(\.path)).sorted()
    let scanRoots = paths.filter { path in !paths.contains { $0 != path && Self.contains($0, path) } }
    let recent = try await recentFolders()
    return Projects(records: known.records.sorted { $0.projectId < $1.projectId }, scanRoots: scanRoots,
                    locations: locations, unavailableRoots: unavailable, recentFolders: recent)
  }

  /// Inclusive 90-day window is evidence for the lead, not a content-retention or project-creation policy.
  public func recentFolders() async throws -> [SessionFolder] {
    let end = now()
    guard end >= 0 else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
    let start = max(0, end - 90 * 24 * 60 * 60 * 1_000)
    var latest: [String: Int64] = [:]
    for folder in try await ports.sessionFolders() where folder.workedAt >= start && folder.workedAt <= end {
      try Self.validateLocalPath(folder.path)
      guard let canonical = try await ports.canonicalDirectory(folder.path) else { continue }
      try Self.validateLocalPath(canonical)
      guard canonical != "/", canonical != home.path, canonical != deck.path else { continue }
      latest[canonical] = max(latest[canonical] ?? 0, folder.workedAt)
    }
    let paths = latest.keys.sorted()
    return paths.filter { path in !paths.contains { $0 != path && Self.contains($0, path) } }
      .map { path in
        let at = latest.filter { Self.contains(path, $0.key) }.values.max() ?? 0
        return SessionFolder(path: path, workedAt: at)
      }
  }

  /// Uses this Mac's existing map first; otherwise the shared folder owner's deterministic safe destination.
  public func destination(project: BackendArrivalProject, rootId: String) async throws -> String {
    guard project.roots.contains(where: { $0.rootId == rootId }) else {
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
    if let path = try await ports.mappedDestination(project.projectId, rootId) {
      try Self.validateLocalPath(path)
      return path
    }
    return try BackendCloudBrainPaths.defaultDestination(projectName: project.name, rootId: rootId, home: home,
      developmentRoot: developmentRoot, deckRoot: deck, occupied: occupied)
  }

  public func servers() async throws -> [BackendArrivalServer] {
    let records = try await ports.servers()
    guard Set(records.map(\.serverId)).count == records.count,
          records.allSatisfy({ !$0.serverId.isEmpty && !$0.name.isEmpty && !$0.host.isEmpty && (1...65535).contains($0.port) }) else {
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
    return records.sorted { $0.serverId < $1.serverId }
  }

  public func devices() async throws -> [BackendArrivalDevice] {
    let records = try await ports.devices()
    guard Set(records.map(\.deviceId)).count == records.count,
          records.allSatisfy({ !$0.deviceId.isEmpty && !$0.name.isEmpty }) else {
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
    return records.sorted { $0.deviceId < $1.deviceId }
  }

  static func contains(_ root: String, _ path: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
  }
  static func validateLocalPath(_ path: String) throws {
    guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\0"),
          path == "/" || (!path.hasSuffix("/") && !path.contains("//")),
          path.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
  }
}

public enum BackendArrivalDiscoveryFailure: Error, Equatable, Sendable {
  case invalidDefinition, duplicateIdentity
}

/// Common v2 source bridge for this lane's structured records. The existing version owner supplies revisions;
/// this adapter never invents a new revision on each scan, infers a deletion, or opens a process/service.
public struct BackendArrivalDefinitionSource: ArrivalSourcePort {
  public struct Record: Sendable {
    public let kind: String
    public let recordId: String
    public let projectId: String?
    public let payload: CloudValue
    public let rawSha256: String
  }
  public struct Revision: Sendable {
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public let keyEpoch: Int
    public init(versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64, keyEpoch: Int) {
      self.versionId = versionId
      self.parents = parents
      self.originDeviceId = originDeviceId
      self.modifiedAt = modifiedAt
      self.keyEpoch = keyEpoch
    }
  }
  private let discovery: BackendArrivalDiscovery
  private let background: BackendArrivalBackground
  private let revision: @Sendable (Record) async throws -> Revision
  public init(discovery: BackendArrivalDiscovery, background: BackendArrivalBackground,
              revision: @escaping @Sendable (Record) async throws -> Revision) {
    self.discovery = discovery
    self.background = background
    self.revision = revision
  }

  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    var records: [Record] = []
    let complete: Bool
    switch kind {
    case "projects":
      let projects = try await discovery.projects()
      complete = projects.scanComplete
      for project in projects.records where projectId == nil || project.projectId == projectId {
        records.append(try record(kind: kind, id: project.projectId, projectId: project.projectId, value: project))
      }
    case "servers":
      guard projectId == nil else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
      complete = true
      for server in try await discovery.servers() {
        records.append(try record(kind: kind, id: server.serverId, projectId: nil, value: server))
      }
    case "background":
      guard projectId == nil else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
      complete = true
      for item in try await background.capture() {
        records.append(try record(kind: kind, id: item.itemId, projectId: nil, value: item))
      }
    default:
      // Devices stay in the live account roster/relay owner; unknown kinds never become empty inventories.
      throw BackendArrivalDiscoveryFailure.invalidDefinition
    }
    var entries: [ArrivalEntry] = []
    for record in records {
      let stamp = try await revision(record)
      guard UUID(uuidString: stamp.versionId) != nil, UUID(uuidString: stamp.originDeviceId) != nil,
            stamp.parents.allSatisfy({ UUID(uuidString: $0) != nil }), stamp.modifiedAt >= 0, stamp.keyEpoch >= 0 else {
        throw BackendArrivalDiscoveryFailure.invalidDefinition
      }
      let bytes = try CloudWire.canonical(record.payload)
      entries.append(try ArrivalEntry(kind: kind, recordId: record.recordId, projectId: record.projectId, rootId: nil,
        versionId: stamp.versionId, parents: stamp.parents, originDeviceId: stamp.originDeviceId, modifiedAt: stamp.modifiedAt,
        storageClass: .brain, keyEpoch: stamp.keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
        payloadType: "td-arrival-definition-2", payload: record.payload, rawBytes: ArrivalCounter(Int64(bytes.count)),
        rawSha256: record.rawSha256, slices: []))
    }
    // No unowned producer task; the bounded definition enumeration finishes before the snapshot is exposed.
    let readyEntries = entries
    let stream = AsyncThrowingStream<ArrivalEntry, Error> { continuation in
      for entry in readyEntries { continuation.yield(entry) }
      continuation.finish()
    }
    return .init(scanComplete: complete, entries: stream)
  }

  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    guard ["projects", "servers", "background"].contains(entry.kind), entry.payloadType == "td-arrival-definition-2",
          maximumBytes > 0 else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
    let bytes = try CloudWire.canonical(entry.payload)
    guard entry.rawBytes.value == Int64(bytes.count), BackendCloudBrainMemoryHash.bytes(bytes) == entry.rawSha256,
          offset.value <= Int64(bytes.count) else { throw BackendArrivalDiscoveryFailure.invalidDefinition }
    let start = Int(offset.value)
    let length = min(maximumBytes, bytes.count - start)
    return bytes.subdata(in: start..<(start + length))
  }

  private func record<T: Encodable>(kind: String, id: String, projectId: String?, value: T) throws -> Record {
    let bytes = try CloudWire.canonical(value)
    let payload = try JSONDecoder().decode(CloudValue.self, from: bytes)
    return Record(kind: kind, recordId: id, projectId: projectId, payload: payload,
                  rawSha256: BackendCloudBrainMemoryHash.bytes(bytes))
  }
}


extension BackendArrivalDiscovery {
  public static func validateLocalPathForB8(_ path: String) throws { try validateLocalPath(path) }
}
