import Foundation
import TerminalDeckNativeCore

/// Logical browser recovery only. L2g supplies account-bound owners; constructing this source
/// opens no profile, WebKit database, file or window. There is deliberately no live-tab control port.
public actor BackendArrivalBrowser: ArrivalSourcePort {
  public nonisolated static let kind = "browser"
  public nonisolated static let payloadType = "td-arrival-browser-1"
  public enum RecordType: String, Codable, CaseIterable, Hashable, Sendable {
    case bookmark, history, tab, profile, download, screenshot, cookie, siteData
    public var lockedState: Bool { self == .cookie || self == .siteData }
    public var priority: ArrivalPriority {
      switch self {
      case .bookmark, .tab, .profile, .cookie, .siteData: return .firstUse
      case .history, .download, .screenshot: return .archive
      }
    }
  }
  public struct Record: Codable, Equatable, Sendable {
    public let profileId: String
    public let recordType: RecordType
    /// The browser owner's stable identity, never a local absolute filename.
    public let identity: String
    public let fields: CloudValue
    public let file: PortablePath?
    /// A tab is a device's recovery record, not shared live navigation/close state.
    public let deviceId: String?
    public init(profileId: String, recordType: RecordType, identity: String, fields: CloudValue,
      file: PortablePath? = nil, deviceId: String? = nil) {
      self.profileId = profileId
      self.recordType = recordType
      self.identity = identity
      self.fields = fields
      self.file = file
      self.deviceId = deviceId
    }
    public var recordId: String {
      ArrivalBrowserHistoryRecords.identity([Self.identityDomain, profileId, recordType.rawValue, identity, deviceId ?? ""])
    }
    private static let identityDomain = "browser"
    public func validate() throws {
      guard BackendBrowserProfiles.validID(profileId), !identity.isEmpty, identity.utf8.count <= 4096,
        !identity.contains("\0"), fields.raw.fields != nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
      if recordType == .tab {
        guard let deviceId else { throw ArrivalBrowserHistoryFailure.invalidRecord }
        try CloudArrivalWire.uuid(deviceId)
      } else if deviceId != nil { throw ArrivalBrowserHistoryFailure.invalidRecord }
      if let file {
        try file.validate()
        guard [.download, .screenshot, .siteData].contains(recordType), !file.segments.isEmpty else {
          throw ArrivalBrowserHistoryFailure.invalidRecord
        }
      }
    }
  }
  /// Metadata is small canonical JSON; large downloads/screenshots/site exports are opaque streams.
  /// The digest describes a pinned logical export, never a live WebKit directory or Safe Storage blob.
  public struct FileContent: Equatable, Sendable {
    public let bytes: Int64
    public let sha256: String
    public init(bytes: Int64, sha256: String) { self.bytes = bytes; self.sha256 = sha256 }
  }
  public struct Revision: Sendable {
    public let id: String
    public let parents: [String]
    public let deviceId: String
    public let modifiedAt: Int64
    public let keyEpoch: Int
    public init(id: String, parents: [String], deviceId: String, modifiedAt: Int64, keyEpoch: Int) {
      self.id = id
      self.parents = parents
      self.deviceId = deviceId
      self.modifiedAt = modifiedAt
      self.keyEpoch = keyEpoch
    }
  }
  public struct Coverage: Equatable, Sendable {
    public let profileId: String
    public let recordType: RecordType
    public let items: Int
    public let complete: Bool
    public init(profileId: String, recordType: RecordType, items: Int, complete: Bool) {
      self.profileId = profileId
      self.recordType = recordType
      self.items = items
      self.complete = complete
    }
  }
  public struct Inventory: Sendable {
    public let profiles: [String]
    public let entries: [ArrivalEntry]
    /// Every profile/type, including explicit zeroes. Missing/failed coverage is never Here.
    public let coverage: [Coverage]
    public let complete: Bool
    public init(profiles: [String], entries: [ArrivalEntry], coverage: [Coverage], complete: Bool) {
      self.profiles = profiles
      self.entries = entries
      self.coverage = coverage
      self.complete = complete
    }
  }
  public enum ImportMode: Equatable, Sendable {
    case profileDefinition, logicalRecord, contentArchive, tabRecovery
  }
  public struct Restoration: Sendable {
    public let entry: ArrivalEntry
    public let record: Record
    public let mode: ImportMode
    /// Runtime handles/queues are excluded from the readable projection. Original signed bytes
    /// remain in entry for audit and versions; neither projection is an executable instruction.
    public let readableFields: CloudValue
    fileprivate init(entry: ArrivalEntry, record: Record) {
      self.entry = entry
      self.record = record
      switch record.recordType {
      case .profile: mode = .profileDefinition
      case .tab: mode = .tabRecovery
      case .download, .screenshot: mode = .contentArchive
      case .bookmark, .history, .cookie, .siteData: mode = .logicalRecord
      }
      readableFields = CloudValue(ArrivalBrowserHistoryRecords.inert(record.fields.raw))
    }
  }
  public struct Ports: Sendable {
    /// Exhaustive active catalog/current and required retained revisions with ORIGINAL metadata.
    /// Compose profile/history/bookmark/tab/download/screenshot owners, not their UI-limited lists.
    /// No Bin source is admitted. Known Cloud records survive missing local files and shorter lists.
    public let inventory: @Sendable () async throws -> Inventory
    public let authorize: @Sendable () async throws -> Void
    /// Current local profiles, distinct from the catalog's known profiles on other computers.
    /// Bind BackendBrowserProfiles.state, not a default/active profile guessed by this adapter.
    public let localProfiles: @Sendable () async throws -> [String]
    public let requireProfile: @Sendable (String) async throws -> Void
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    public let isPublished: @Sendable (ArrivalEntry) async throws -> Bool
    /// Reads a pinned export by revision with the existing owner's file/lease checks. No raw path API.
    public let readContent: @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data
    /// Existing owner transaction: keep replaced/conflicting versions for 30 days, merge without
    /// overwriting newer work, fsync and read back. Gate account/epoch/local marks under that same
    /// owner lease, since an async preflight alone cannot serialize a sign-out or local edit.
    /// Profile definitions never activate a profile;
    /// tabRecovery only saves recovery state, never opens/navigates/closes/focuses a live tab.
    /// Downloads are imported completed bytes/metadata, never restarted, opened or delivered.
    public let mergeRetaining: @Sendable (Restoration) async throws -> ArrivalPlacementReceipt
    public let verify: @Sendable (Restoration) async throws -> Bool
    /// Existing ordinary/sealed keeper transaction, including the exact actor/scope/group and
    /// original names/time. Cloud-only leaves device copies suppressed from republishing.
    /// Manual manager owns versions/Bin/Put back all. This is not a Bin list/read/restore port.
    public let removal: @Sendable (ArrivalEntry) async throws -> Void
    public let locked: BackendArrivalBrowserPasswords.LockedState
    public init(inventory: @escaping @Sendable () async throws -> Inventory,
      authorize: @escaping @Sendable () async throws -> Void,
      localProfiles: @escaping @Sendable () async throws -> [String],
      requireProfile: @escaping @Sendable (String) async throws -> Void,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      isPublished: @escaping @Sendable (ArrivalEntry) async throws -> Bool,
      readContent: @escaping @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data,
      mergeRetaining: @escaping @Sendable (Restoration) async throws -> ArrivalPlacementReceipt,
      verify: @escaping @Sendable (Restoration) async throws -> Bool,
      removal: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      locked: BackendArrivalBrowserPasswords.LockedState) {
      self.inventory = inventory
      self.authorize = authorize
      self.localProfiles = localProfiles
      self.requireProfile = requireProfile
      self.disposition = disposition
      self.isPublished = isPublished
      self.readContent = readContent
      self.mergeRetaining = mergeRetaining
      self.verify = verify
      self.removal = removal
      self.locked = locked
    }
  }
  private let ports: Ports
  private var placing = false
  public init(ports: Ports) { self.ports = ports }

  /// Browser fields, URLs and downloaded content can carry credentials. Keep the entire logical
  /// record in the existing secrets class; never guess that an arbitrary field/file is safe to expose.
  /// Scheduling still prioritises the small definitions independently of their class.
  public static func entry(_ record: Record, revision: Revision, projectId: String? = nil,
    content: FileContent? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try record.validate()
    let result = try ArrivalBrowserHistoryRecords.entry(record, kind: kind, recordId: record.recordId,
      payloadType: payloadType, revision: revision, projectId: projectId, file: record.file,
      content: content, removed: removed)
    _ = try Self.record(result)
    return result
  }
  public static func record(_ entry: ArrivalEntry) throws -> Record {
    let record = try ArrivalBrowserHistoryRecords.decode(Record.self, entry: entry, kind: kind, payloadType: payloadType)
    try record.validate()
    guard record.recordId == entry.recordId, record.file == entry.path else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    try ArrivalBrowserHistoryRecords.validateContent(entry, file: record.file)
    return record
  }
  public static func priority(_ entry: ArrivalEntry) throws -> ArrivalPriority {
    let record = try Self.record(entry)
    return record.file == nil ? record.recordType.priority : .archive
  }
  public func capture() async throws -> Inventory {
    try await ports.authorize()
    let inventory = try await ports.inventory()
    guard inventory.complete, Set(inventory.profiles).count == inventory.profiles.count,
      inventory.profiles.allSatisfy(BackendBrowserProfiles.validID) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    var observed: [String: Int] = [:]
    var versions = Set<String>()
    for entry in inventory.entries {
      let record = try Self.record(entry)
      guard inventory.profiles.contains(record.profileId),
        versions.insert(entry.recordId + ":" + entry.versionId).inserted else { throw ArrivalBrowserHistoryFailure.invalidRecord }
      observed[Self.coverageKey(record.profileId, record.recordType), default: 0] += 1
      if entry.removed == nil, try await ports.disposition(entry) != .required,
        !(try await ports.isPublished(entry)) { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    }
    var covered = Set<String>()
    for item in inventory.coverage {
      let key = Self.coverageKey(item.profileId, item.recordType)
      guard inventory.profiles.contains(item.profileId), item.complete, item.items >= 0,
        covered.insert(key).inserted, item.items == (observed[key] ?? 0) else {
        throw ArrivalBrowserHistoryFailure.incompleteInventory
      }
    }
    let expected = Set(inventory.profiles.flatMap { profile in RecordType.allCases.map { Self.coverageKey(profile, $0) } })
    guard covered == expected else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    // L4d's profile-scoped API is the independent current cookie/site-state source. The account
    // revision inventory must include every value it can read, not merely a pending-own outbox.
    let localProfiles = try await ports.localProfiles()
    guard Set(localProfiles).count == localProfiles.count,
      localProfiles.allSatisfy({ BackendBrowserProfiles.validID($0) && inventory.profiles.contains($0) }) else {
      throw ArrivalBrowserHistoryFailure.incompleteInventory
    }
    for profile in localProfiles {
      for current in try await ports.locked.capture(profileId: profile) {
        _ = try Self.record(current)
        if try await ports.disposition(current) != .required { continue }
        guard inventory.entries.contains(current) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      }
    }
    try await ports.authorize()
    return inventory
  }
  private static func coverageKey(_ profile: String, _ type: RecordType) -> String { profile + ":" + type.rawValue }
  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    guard kind == Self.kind else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let entries = try await capture().entries.filter { $0.projectId == projectId }
    return ArrivalBrowserHistoryRecords.snapshot(entries)
  }
  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    guard try await ports.disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    try await ports.requireProfile(record.profileId)
    let bytes = try await ArrivalBrowserHistoryRecords.read(entry, file: record.file, offset: offset,
      maximumBytes: maximumBytes, content: ports.readContent)
    try await ports.requireProfile(record.profileId)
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
    let receipt: ArrivalPlacementReceipt
    if record.recordType.lockedState {
      receipt = try await ports.locked.place(entry)
    } else {
      if record.recordType != .profile { try await ports.requireProfile(record.profileId) }
      try await ports.authorize()
      receipt = try await ports.mergeRetaining(.init(entry: entry, record: record))
    }
    try ArrivalBrowserHistoryRecords.receipt(receipt, entry: entry)
    guard try await verify(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    return receipt
  }
  public func verify(_ entry: ArrivalEntry) async throws -> Bool {
    try await ports.authorize()
    let record = try Self.record(entry)
    guard entry.removed == nil, try await ports.disposition(entry) == .required else { return false }
    try await ports.requireProfile(record.profileId)
    let verified: Bool
    if record.recordType.lockedState { verified = try await ports.locked.verify(entry) }
    else { verified = try await ports.verify(.init(entry: entry, record: record)) }
    try await ports.requireProfile(record.profileId)
    try await ports.authorize()
    guard try await ports.disposition(entry) == .required else { return false }
    return verified
  }
  public func applyRemoval(_ entry: ArrivalEntry) async throws {
    guard !placing else { throw ArrivalBrowserHistoryFailure.busy }
    placing = true
    defer { placing = false }
    try await ports.authorize()
    _ = try Self.record(entry)
    try ArrivalBrowserHistoryRecords.removal(entry)
    // A tab removal only retires that device's recovery record. The existing owner's transaction
    // must not translate it into close/navigation on this or another device's live tab.
    try await ports.removal(entry)
    try await ports.authorize()
  }
}

public enum ArrivalBrowserHistoryFailure: Error, Equatable, Sendable {
  case invalidRecord, incompleteInventory, localCopySuppressed, verificationFailed, busy
}

/// Shared bounded wire work, not a store or another transfer engine. Both adapters use the joined
/// sender/receiver for slicing/sealing/staging; owner ports handle fsync, conflict leases and keepers.
enum ArrivalBrowserHistoryRecords {
  static func identity(_ components: [String]) -> String {
    CloudSyncBytes.hash(Data(components.map { "\($0.utf8.count):\($0)" }.joined().utf8))
  }
  static func value<T: Encodable>(_ record: T) throws -> CloudValue {
    CloudValue(try NativeRPCValue.parseJSON(JSONEncoder().encode(record)))
  }
  static func entry<T: Encodable>(_ record: T, kind: String, recordId: String, payloadType: String,
    revision: BackendArrivalBrowser.Revision, projectId: String?, file: PortablePath?,
    content: BackendArrivalBrowser.FileContent?, removed: ArrivalRemoval?) throws -> ArrivalEntry {
    guard (file == nil) == (content == nil) else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let payload = try value(record)
    let metadata = try CloudArrivalWire.encode(payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let bytes = content?.bytes ?? Int64(metadata.count)
    let hash = content?.sha256 ?? CloudSyncBytes.hash(metadata)
    let entry = try ArrivalEntry(kind: kind, recordId: recordId, projectId: projectId, rootId: file?.rootId,
      versionId: revision.id, parents: revision.parents, originDeviceId: revision.deviceId,
      modifiedAt: revision.modifiedAt, storageClass: .secrets, keyEpoch: revision.keyEpoch,
      platforms: [.macos, .windows, .ios, .android, .web], path: file, payloadType: payloadType,
      payload: payload, rawBytes: ArrivalCounter(bytes), rawSha256: hash, slices: [], removed: removed)
    try entry.validate()
    return entry
  }
  static func decode<T: Codable>(_ type: T.Type, entry: ArrivalEntry, kind: String, payloadType: String) throws -> T {
    try entry.validate()
    guard entry.kind == kind, entry.payloadType == payloadType, entry.storageClass == .secrets,
      entry.normalizedSha256 == nil, !entry.parents.contains(entry.versionId) else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let record = try JSONDecoder().decode(type, from: bytes)
    guard try value(record) == entry.payload else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    return record
  }
  static func validateContent(_ entry: ArrivalEntry, file: PortablePath?) throws {
    guard entry.rootId == file?.rootId else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    if let file, file.anchor == .project, file.projectId != entry.projectId { throw ArrivalBrowserHistoryFailure.invalidRecord }
    if file == nil {
      let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      guard entry.rawBytes.value == Int64(bytes.count), entry.rawSha256 == CloudSyncBytes.hash(bytes) else {
        throw ArrivalBrowserHistoryFailure.invalidRecord
      }
    }
  }
  static func snapshot(_ entries: [ArrivalEntry]) -> ArrivalSourceSnapshot {
    .init(scanComplete: true, entries: AsyncThrowingStream { continuation in
      for entry in entries { continuation.yield(entry) }
      continuation.finish()
    })
  }
  static func read(_ entry: ArrivalEntry, file: PortablePath?, offset: ArrivalCounter, maximumBytes: Int,
    content: @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data) async throws -> Data {
    guard maximumBytes > 0, offset.value <= entry.rawBytes.value else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    let maximum = Int(min(Int64(min(maximumBytes, CloudArrivalBundle.readBufferBytes)), entry.rawBytes.value - offset.value))
    if maximum == 0 { return Data() }
    if file == nil {
      let bytes = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      let start = Int(offset.value)
      return bytes.subdata(in: start..<(start + maximum))
    }
    let bytes = try await content(entry, offset, maximum)
    guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    return bytes
  }
  static func receipt(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw ArrivalBrowserHistoryFailure.verificationFailed
    }
  }
  static func removal(_ entry: ArrivalEntry) throws {
    guard let removal = entry.removed, removal.scope != nil, removal.mac != nil,
      removal.group != nil, removal.place != nil, removal.by != "ai" || removal.session != nil else {
      throw ArrivalBrowserHistoryFailure.invalidRecord
    }
  }
  /// Runtime keys are stripped recursively from a read-only projection. Raw archival values are
  /// preserved byte-for-byte in the sealed entry, including project logs and historical outcomes.
  static func inert(_ value: NativeRPCValue) -> NativeRPCValue {
    let drop = BackendCloudBrainAppChats.chatRuntimeKeys.union(BackendCloudBrainAppChats.jobRuntimeKeys)
      .union(["autostart", "autoStart", "pendingSend", "outgoingQueue", "timer", "nextRunAt", "downloadTask", "webView"])
    if let fields = value.fields {
      return .object(fields.filter { !drop.contains($0.key) }.map { .init($0.key, inert($0.value)) })
    }
    if let elements = value.elements { return .array(elements.map(inert)) }
    return value
  }
}
