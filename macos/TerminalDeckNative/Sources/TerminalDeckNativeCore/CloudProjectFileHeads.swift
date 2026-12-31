import Foundation

/// Optional legacy-file acceleration. The catalogue selects downloads only; signed packages and
/// the existing folder owner still decide what can be placed. Absence never authorizes a removal.
public struct CloudProjectFileHead: Codable, Equatable, Sendable {
  /// The service's limits (the service PROJECT_HEAD_LIMITS): at most 100,000 heads and
  /// 32 MiB of head data. fix9 C74: the size counts the data only, as the service now does.
  public static let maximumEntries = 100_000
  public static let maximumDataBytes = 32 * 1024 * 1024
  public let key: String
  public let version: String
  public let at: Int64
  public let deviceId: String
  public let sequences: [CloudSequence]
  public init(key: String, version: String, at: Int64, deviceId: String, sequences: [CloudSequence]) {
    self.key = key; self.version = version; self.at = at; self.deviceId = deviceId; self.sequences = sequences
  }
  public func validate(through: CloudSequence) throws {
    guard key.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      UUID(uuidString: version) != nil, UUID(uuidString: deviceId) != nil, at >= 0, at <= 9_007_199_254_740_991,
      !sequences.isEmpty, sequences.count <= 4096, Set(sequences).count == sequences.count,
      sequences.allSatisfy({ $0 > .zero && $0 <= through }) else { throw CloudFailure.invalidRequest }
  }
  public struct Part: Sendable {
    public let key: String, version: String, deviceId: String
    public let at: Int64
    public let index: Int, count: Int
  }
  public static func part(_ operation: CloudOperation) throws -> Part? {
    guard operation.domain == "project-folders" else { return nil }
    if operation.source.recordId.hasPrefix("about/") { return nil }
    let payload = try CloudWire.canonical(operation.payload)
    let key: String, version: String, index: Int, count: Int
    if operation.kind == .put {
      let part = try JSONDecoder().decode(CloudBrainMemoryPart.self, from: payload)
      guard part.format == "td-memory-part-1", part.inventoryRow == "I26", part.key == operation.source.recordId,
        part.count > 0, part.index >= 0, part.index < part.count else { throw CloudFailure.invalidRequest }
      key = part.key; version = part.version; index = part.index; count = part.count
    } else if operation.kind == .archive {
      // Delete-intent companion records have another format and are handled with their archive by the owner.
      guard let marker = try? JSONDecoder().decode(CloudBrainFilesArchiveMarker.self, from: payload),
        marker.format == "td-file-archive-1", marker.inventoryRow == "I26" else { return nil }
      guard marker.key == operation.source.recordId else { throw CloudFailure.invalidRequest }
      key = marker.key; version = marker.version; index = 0; count = 1
    } else { return nil }
    return .init(key: CloudSyncBytes.hash(Data(key.utf8)), version: version,
      deviceId: operation.originDevice, at: operation.createdAt, index: index, count: count)
  }
}

public struct CloudProjectHeadPage: Codable, Sendable {
  public let generation: String
  public let through: CloudSequence
  public let items: [CloudProjectFileHead]
  public let next: String?
  public init(generation: String, through: CloudSequence, items: [CloudProjectFileHead], next: String?) {
    self.generation = generation; self.through = through; self.items = items; self.next = next
  }
}

public protocol CloudProjectHeadsPort: Sendable {
  func projectHeads(after: String?, generation: String?) async throws -> CloudProjectHeadPage?
  func publishProjectHeads(_ items: [CloudProjectFileHead], through: CloudSequence) async throws
}

/// The current version of one project file (or its removal) as its owner recorded it.
public struct CloudCurrentProjectFile: Equatable, Sendable {
  /// The file as the list names it (`CloudProjectFileHead.key`), never its path.
  public let key: String
  public let version: String
  public let at: Int64
  public let deviceId: String
  /// The ids of all records of this version.
  public let records: [String]
  public init(key: String, version: String, at: Int64, deviceId: String, records: [String]) {
    self.key = key; self.version = version; self.at = at; self.deviceId = deviceId; self.records = records
  }
}

public protocol CloudProjectHeadSource: CloudDomainAdapter {
  /// Every current project file, removed ones too, a page at a time in one fixed order; `next` nil: that was the last page.
  /// s69: from the owner's records alone. The content of his files (all of it, 32 KB at a time) was read for this before.
  func currentProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudCurrentProjectFile], next: String?)
  func applyCurrentProjectFiles(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt
}

/// What the last whole round of the list did, kept in the store: a restart never makes a round of its own.
struct CloudProjectHeadsRound: Codable, Equatable {
  static let key = "project-heads-published"
  /// How far the last portion this Mac put up reached.
  static let reachedKey = "project-heads-reached"
  /// At most three rounds a day. The list helps a new computer start; what is newer than it arrives by the feed.
  static let gap: Int64 = 8 * 60 * 60_000
  /// So many files go up at a time (32 pages and the two calls around them), then this Mac's own work goes first.
  static let portion = 4096
  let nextAt: Int64
  let through: CloudSequence
  let files: Int
  let sent: Int
  /// A clock set back never postpones the list for longer than the gap.
  func isDue(_ now: Int64) -> Bool { now >= nextAt || nextAt - now > Self.gap }
}

/// Which version of each project file the service's list has from this Mac: only what changed goes up, also after a restart.
extension CloudSyncStore {
  func prepareProjectHeads() throws {
    try execute("CREATE TABLE IF NOT EXISTS project_heads_sent (key TEXT PRIMARY KEY, version TEXT NOT NULL) WITHOUT ROWID")
  }
  func hasSentProjectHeads() throws -> Bool { try !rows("SELECT 1 FROM project_heads_sent LIMIT 1").isEmpty }
  func forgetSentProjectHeads() throws { try execute("DELETE FROM project_heads_sent") }
  func noteSentProjectHeads(_ heads: [CloudProjectFileHead]) throws {
    try transaction {
      for head in heads { try execute("INSERT OR REPLACE INTO project_heads_sent(key,version) VALUES (?,?)", [Data(head.key.utf8), Data(head.version.utf8)]) }
    }
  }
  /// The heads of `files` the service does not have yet. A version that is not whole in the Cloud up to `through` is left
  /// out: the list keeps the file's earlier version (the service keeps what a list leaves out) until this one is there.
  func unsentProjectHeads(_ files: [CloudCurrentProjectFile], through: UInt64) throws -> (heads: [CloudProjectFileHead], notWhole: Int) {
    var sent: [Data: Data] = [:]
    for start in stride(from: 0, to: files.count, by: 200) {
      let keys = files[start..<min(files.count, start + 200)].map { Data($0.key.utf8) }
      let marks = Array(repeating: "?", count: keys.count).joined(separator: ",")
      for row in try rows("SELECT key,version FROM project_heads_sent WHERE key IN (" + marks + ")", keys) { sent[row[0]] = row[1] }
    }
    let fresh = files.filter { sent[Data($0.key.utf8)] != Data($0.version.utf8) }
    let positions = try spacePositions(fresh.flatMap(\.records))
    var heads: [CloudProjectFileHead] = []
    for file in fresh {
      let known = Set(file.records.compactMap { positions[$0] })
      guard !file.records.isEmpty, file.records.allSatisfy({ positions[$0] != nil }), known.allSatisfy({ $0 <= through }) else { continue }
      let head = CloudProjectFileHead(key: file.key, version: file.version, at: file.at, deviceId: file.deviceId, sequences: known.sorted().map { CloudSequence($0) })
      // One the service's list cannot hold never stops the others.
      guard (try? head.validate(through: CloudSequence(through))) != nil else { continue }
      heads.append(head)
    }
    return (heads, fresh.count - heads.count)
  }
}
