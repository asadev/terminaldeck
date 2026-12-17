import Foundation
import TerminalDeckNativeCore

/// App-owned mini-app history, kept readable through its existing owners. No scheduler, session,
/// process, deployment, message-delivery or browser-control capability is held by this adapter.
public actor BackendArrivalHistory: ArrivalSourcePort {
  public nonisolated static let kind = "app-history"
  public nonisolated static let payloadType = "td-arrival-app-history-1"
  public nonisolated static let priority = ArrivalPriority.archive
  public enum Category: String, Codable, CaseIterable, Hashable, Sendable {
    case taskRun, deployRun, dashboard, scrape, sessionStart, routineReport
    /// Handoff to the common progress reducer; these are not separate top-level screen rows.
    public var progressKind: String {
      switch self {
      case .taskRun, .routineReport: return "tasks"
      case .deployRun, .dashboard, .scrape: return "projects"
      case .sessionStart: return "chats"
      }
    }
  }
  public static let requiredCategories: Set<Category> = [.taskRun, .dashboard, .scrape, .routineReport]
  public struct Record: Codable, Equatable, Sendable {
    public let category: Category
    public let id: String
    public let projectId: String?
    public let value: CloudValue
    /// References to disjoint file records owned by the existing history/attachment owner.
    /// They are not URLs, queue paths or commands and are never launched by placement.
    public let files: [String]
    public init(category: Category, id: String, projectId: String? = nil, value: CloudValue, files: [String] = []) {
      self.category = category
      self.id = id
      self.projectId = projectId
      self.value = value
      self.files = files
    }
    public var recordId: String { ArrivalBrowserHistoryRecords.identity(["app-history", category.rawValue, projectId ?? "", id]) }
    public func validate() throws {
      try CloudArrivalWire.stableId(id)
      if let projectId { try CloudArrivalWire.stableId(projectId) }
      guard Set(files).count == files.count else { throw ArrivalBrowserHistoryFailure.invalidRecord }
      for file in files { try CloudArrivalWire.stableId(file) }
    }
  }
  public struct Coverage: Equatable, Sendable {
    public let category: Category
    public let items: Int
    public let complete: Bool
    public init(category: Category, items: Int, complete: Bool) {
      self.category = category
      self.items = items
      self.complete = complete
    }
  }
  public struct Inventory: Sendable {
    public let entries: [ArrivalEntry]
    /// All six categories, including explicit zeroes. The source owner must enumerate the complete
    /// retained active set, not a screen's page/limit or only locally authored/pending revisions.
    public let coverage: [Coverage]
    public init(entries: [ArrivalEntry], coverage: [Coverage]) { self.entries = entries; self.coverage = coverage }
  }
  public struct Restoration: Sendable {
    public let entry: ArrivalEntry
    public let record: Record
    public let readableValue: CloudValue
    /// The original result/status is historical fact in record, never a local running state.
    public let running = false
    public let enqueue = false
    fileprivate init(entry: ArrivalEntry, record: Record) {
      self.entry = entry
      self.record = record
      readableValue = CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw))
    }
  }
  public struct Ports: Sendable {
    /// Bind task runs, deployments, dashboards, scrape archives, session-memory and routine reports
    /// through their account/project owners. No Bin/cache/system-log/root traversal is supplied.
    public let inventory: @Sendable () async throws -> Inventory
    public let authorize: @Sendable () async throws -> Void
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    public let isPublished: @Sendable (ArrivalEntry) async throws -> Bool
    /// Verify every linked file via its existing owner's arrived receipt. A missing attachment is
    /// Waiting; recording a row alone cannot claim the full history record has arrived.
    public let filesVerified: @Sendable (Record) async throws -> Bool
    /// A read-only history import transaction, not a task/deploy/scrape/routine start or message send.
    /// Keep conflicting/replaced revisions through the existing 30-day keeper before replacement.
    /// Serialize with the current account/epoch/local-mark gate under the owner's own edit lease.
    /// Original signed value and inert projection remain readable; do not install a delivery queue.
    public let mergeRetaining: @Sendable (Restoration) async throws -> ArrivalPlacementReceipt
    public let verify: @Sendable (Restoration) async throws -> Bool
    /// Exact scoped removal through the existing grouped manual Bin owner. No AI Bin access.
    public let removal: @Sendable (ArrivalEntry) async throws -> Void
    public init(inventory: @escaping @Sendable () async throws -> Inventory,
      authorize: @escaping @Sendable () async throws -> Void,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      isPublished: @escaping @Sendable (ArrivalEntry) async throws -> Bool,
      filesVerified: @escaping @Sendable (Record) async throws -> Bool,
      mergeRetaining: @escaping @Sendable (Restoration) async throws -> ArrivalPlacementReceipt,
      verify: @escaping @Sendable (Restoration) async throws -> Bool,
      removal: @escaping @Sendable (ArrivalEntry) async throws -> Void) {
      self.inventory = inventory
      self.authorize = authorize
      self.disposition = disposition
      self.isPublished = isPublished
      self.filesVerified = filesVerified
      self.mergeRetaining = mergeRetaining
      self.verify = verify
      self.removal = removal
    }
  }
  private let ports: Ports
  private var placing = false
  public init(ports: Ports) { self.ports = ports }

  public static func entry(_ record: Record, revision: BackendArrivalBrowser.Revision,
    removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try record.validate()
    let entry = try ArrivalBrowserHistoryRecords.entry(record, kind: kind, recordId: record.recordId,
      payloadType: payloadType, revision: revision, projectId: record.projectId, file: nil, content: nil, removed: removed)
    _ = try Self.record(entry)
    return entry
  }
  public static func record(_ entry: ArrivalEntry) throws -> Record {
    let record = try ArrivalBrowserHistoryRecords.decode(Record.self, entry: entry, kind: kind, payloadType: payloadType)
    try record.validate()
    guard entry.recordId == record.recordId, entry.projectId == record.projectId,
      entry.path == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    try ArrivalBrowserHistoryRecords.validateContent(entry, file: nil)
    return record
  }
  public func capture() async throws -> Inventory {
    try await ports.authorize()
    let inventory = try await ports.inventory()
    var versions = Set<String>()
    var observed: [Category: Int] = [:]
    for entry in inventory.entries {
      let record = try Self.record(entry)
      guard versions.insert(entry.recordId + ":" + entry.versionId).inserted else { throw ArrivalBrowserHistoryFailure.invalidRecord }
      observed[record.category, default: 0] += 1
      if entry.removed == nil, try await ports.disposition(entry) != .required,
        !(try await ports.isPublished(entry)) { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    }
    var covered = Set<Category>()
    for coverage in inventory.coverage {
      guard coverage.complete, coverage.items >= 0, covered.insert(coverage.category).inserted,
        coverage.items == (observed[coverage.category] ?? 0) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    }
    guard Self.requiredCategories.isSubset(of: covered) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    try await ports.authorize()
    return inventory
  }
  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    guard kind == Self.kind else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let entries = try await capture().entries.filter { $0.projectId == projectId }
    return ArrivalBrowserHistoryRecords.snapshot(entries)
  }
  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    try await ports.authorize()
    _ = try Self.record(entry)
    guard entry.removed == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    guard try await ports.disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    let bytes = try await ArrivalBrowserHistoryRecords.read(entry, file: nil, offset: offset,
      maximumBytes: maximumBytes, content: { _, _, _ in throw ArrivalBrowserHistoryFailure.invalidRecord })
    try await ports.authorize()
    guard try await ports.disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    return bytes
  }
  public func place(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    guard !placing else { throw ArrivalBrowserHistoryFailure.busy }
    placing = true
    defer { placing = false }
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    guard try await ports.disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    guard try await ports.filesVerified(record) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    let restoration = Restoration(entry: entry, record: record)
    try await ports.authorize()
    let receipt = try await ports.mergeRetaining(restoration)
    try ArrivalBrowserHistoryRecords.receipt(receipt, entry: entry)
    guard try await verify(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    return receipt
  }
  public func verify(_ entry: ArrivalEntry) async throws -> Bool {
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil, try await ports.disposition(entry) == .required,
      try await ports.filesVerified(record) else { return false }
    let verified = try await ports.verify(.init(entry: entry, record: record))
    try await ports.authorize()
    guard try await ports.disposition(entry) == .required, try await ports.filesVerified(record) else { return false }
    return verified
  }
  public func applyRemoval(_ entry: ArrivalEntry) async throws {
    guard !placing else { throw ArrivalBrowserHistoryFailure.busy }
    placing = true
    defer { placing = false }
    try await ports.authorize()
    _ = try Self.record(entry)
    try ArrivalBrowserHistoryRecords.removal(entry)
    try await ports.removal(entry)
    try await ports.authorize()
  }
}
