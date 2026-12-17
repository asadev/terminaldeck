import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

/// Inert I20/I07/I08 bulk adapters. L2g supplies the account's existing stores, source registries,
/// transfer pump, edit leases and keeper. No global home, queue, provider auth or network is opened.
public enum BackendArrivalAppChats {
  public typealias Raw = BackendArrivalChats.Raw
  public typealias Range = BackendArrivalChats.Range
  public typealias ReceivePorts = BackendArrivalChats.ReceivePorts
  private typealias Bytes = BackendArrivalChatPaths
  public enum Failure: Error, Equatable, Sendable {
    case invalidRecord, incompleteInventory, changedSource, invalidRange, ownerConflict, ownerVerification
    case incompleteLinks, staleOriginal
  }
  public enum Kind: String, Codable, Sendable { case chat, draft, attachment, hoot, spec, screenshot }
  public enum Owner: String, Codable, Sendable { case app, hoot, hootKnowledge, flow, knowledge, providerKnowledge }
  public enum SessionType: String, Codable, Sendable { case chat, terminal }

  /// One identity/name/type for Cloud, host and app rows. Callers supply the full authoritative list,
  /// including agent-started, failed and Earlier chats; no platform/status/provider filter exists here.
  public struct SessionRow: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let type: SessionType
    public let provider: CloudConversationProvider?
    public let profileId: String?
    public let providerConversationId: String?
    public let projectId: String?
    public init(id: String, name: String, type: SessionType, provider: CloudConversationProvider? = nil,
                profileId: String? = nil, providerConversationId: String? = nil, projectId: String? = nil) {
      self.id = id
      self.name = name
      self.type = type
      self.provider = provider
      self.profileId = profileId
      self.providerConversationId = providerConversationId
      self.projectId = projectId
    }
  }
  public static func sessionRows(_ rows: [SessionRow]) throws -> [SessionRow] {
    guard Set(rows.map(\.id)).count == rows.count else { throw Failure.invalidRecord }
    for row in rows {
      try CloudArrivalWire.stableId(row.id)
      guard !row.name.isEmpty else { throw Failure.invalidRecord }
      for id in [row.profileId, row.providerConversationId, row.projectId].compactMap({ $0 }) { try CloudArrivalWire.stableId(id) }
    }
    return rows
  }

  /// Contains no API key. The existing settings owner merges the record, then the existing
  /// sessionArrived/receiver owner transfers its SINGLE reader. Arrival never polls, resets offset,
  /// creates a profile or sends a stored message. Keys continue through L4's sealed key owner.
  public struct WhatsAppHandoff: Codable, Equatable, Sendable {
    public let record: WhatsAppAgentRecord
    public init(record: WhatsAppAgentRecord) { self.record = record }
  }
  public struct WhatsAppPorts: Sendable {
    /// Bind BackendWhatsAppSettingsStore through the existing per-setting newest-change merge;
    /// return the winning record, preserving a newer receiver/sending choice on this computer.
    public let merge: @Sendable (WhatsAppAgentRecord, Int64) async throws -> WhatsAppAgentRecord
    /// Bind BackendWhatsAppAgents.sessionArrived ONLY after existing session-move ownership is held.
    /// That owner uses the current key fingerprint and single-reader protocol; no new reader here.
    public let sessionArrived: @Sendable (String, String, String) async throws -> Void
    public let readBack: @Sendable (String) async throws -> WhatsAppAgentRecord
    public init(merge: @escaping @Sendable (WhatsAppAgentRecord, Int64) async throws -> WhatsAppAgentRecord,
                sessionArrived: @escaping @Sendable (String, String, String) async throws -> Void,
                readBack: @escaping @Sendable (String) async throws -> WhatsAppAgentRecord) {
      self.merge = merge
      self.sessionArrived = sessionArrived
      self.readBack = readBack
    }
  }
  public static func handoff(_ record: Record, localSessionId: String, ports: WhatsAppPorts) async throws {
    try record.validate()
    try CloudArrivalWire.stableId(localSessionId)
    guard let row = record.identity.row else {
      guard record.identity.whatsapp.isEmpty else { throw Failure.invalidRecord }
      return
    }
    for item in record.identity.whatsapp {
      let effective = try await ports.merge(item.record, record.modifiedAt)
      guard effective.id == item.record.id else { throw Failure.ownerVerification }
      // A newer choice of another receiver wins; it must never be changed back by an old snapshot.
      guard effective.cloudSessionID == row.id, !effective.removed,
            effective.receiver.sameTarget(item.record.receiver) else { continue }
      try await ports.sessionArrived(row.id, localSessionId, row.name)
      let checked = try await ports.readBack(effective.id)
      guard checked.cloudSessionID == row.id, checked.receiver.sameTarget(.session(id: localSessionId, name: row.name)),
            effective.offset == nil || (checked.offset ?? -1) >= (effective.offset ?? 0), checked.sending == effective.sending,
            checked.creator == effective.creator, checked.keyID == effective.keyID else { throw Failure.ownerVerification }
    }
  }
  public struct Identity: Codable, Equatable, Sendable {
    public let recordId: String
    public let conversationId: String
    public let kind: Kind
    public let parentId: String?
    public let projectId: String?
    public let rootId: String?
    public let file: PortablePath
    public let links: [String]
    public let row: SessionRow?
    public let whatsapp: [WhatsAppHandoff]
    /// Only parsed, declared leaves are projected. Text and media references are never replaced.
    public let pathFields: [PathField]
    public init(recordId: String, conversationId: String, kind: Kind, file: PortablePath,
                parentId: String? = nil, projectId: String? = nil, rootId: String? = nil, links: [String] = [],
                row: SessionRow? = nil, whatsapp: [WhatsAppHandoff] = [], pathFields: [PathField] = []) {
      self.recordId = recordId
      self.conversationId = conversationId
      self.kind = kind
      self.file = file
      self.parentId = parentId
      self.projectId = projectId
      self.rootId = rootId
      self.links = links
      self.row = row
      self.whatsapp = whatsapp
      self.pathFields = pathFields
    }
    public func validate() throws {
      for id in [recordId, conversationId] + links + [parentId, projectId, rootId].compactMap({ $0 }) { try CloudArrivalWire.stableId(id) }
      try file.validate()
      guard admitted(file.segments.joined(separator: "/")), !file.segments.isEmpty, Set(links).count == links.count,
            (projectId == nil) == (rootId == nil),
            file.anchor != .project || (file.projectId == projectId && file.rootId == rootId),
            Set(pathFields.map(\.pointer)).count == pathFields.count else { throw Failure.invalidRecord }
      for field in pathFields {
        try field.path.validate()
        guard field.syntax == .json else { throw Failure.invalidRecord }
      }
      if let row {
        _ = try sessionRows([row])
        guard row.projectId == projectId, row.id == conversationId || links.contains(row.id) else { throw Failure.invalidRecord }
      }
      guard Set(whatsapp.map { $0.record.id }).count == whatsapp.count else { throw Failure.invalidRecord }
      for handoff in whatsapp {
        let agent = handoff.record
        try CloudArrivalWire.stableId(agent.id)
        guard let row, let cloud = agent.cloudSessionID, cloud == row.id,
              case .session = agent.receiver, !agent.removed,
              agent.offset == nil || (agent.offset ?? -1) >= 0 else { throw Failure.invalidRecord }
      }
    }
  }
  /// A registry-approved source. It reuses the legacy include/exclude/projection declarations;
  /// identity comes from the session/project/media registry, never an absolute-path hash.
  public struct Root: Sendable {
    public let owner: Owner
    public let source: BackendCloudBrainFilesSource
    public let identify: @Sendable (String) async throws -> Identity
    public init(owner: Owner, source: BackendCloudBrainFilesSource,
                identify: @escaping @Sendable (String) async throws -> Identity) {
      self.owner = owner
      self.source = source
      self.identify = identify
    }
  }
  public struct Source: Sendable {
    public let owner: Owner
    public let sourceId: String
    public let relative: String
    public let identity: Identity
    public let length: Int64
    public let modifiedAt: Int64
    public let open: @Sendable () throws -> Raw
    public let original: BackendArrivalChats.Original?
    public init(owner: Owner, sourceId: String, relative: String, identity: Identity, length: Int64,
                modifiedAt: Int64, original: BackendArrivalChats.Original? = nil,
                open: @escaping @Sendable () throws -> Raw) {
      self.original = original
      self.owner = owner
      self.sourceId = sourceId
      self.relative = relative
      self.identity = identity
      self.length = length
      self.modifiedAt = modifiedAt
      self.open = open
    }
  }
  /// The actual app/Hoot owner can pin its native file without serialising its visible messages.
  /// A descriptor keeps large media bounded and detects both in-place edits and atomic replacement.
  public static func openRaw(root: URL, relative: String) throws -> Raw {
    guard admitted(relative) else { throw Failure.invalidRecord }
    return try File(root: root, relative: relative).raw()
  }
  public struct Inventory: Sendable {
    public let sources: [Source]
    /// Includes explicitly enumerated zero roots. Missing roots are unknown, never an empty account.
    public let enumerated: Set<String>
    public let complete: Bool
    public init(sources: [Source], enumerated: Set<String>, complete: Bool) {
      self.sources = sources
      self.enumerated = enumerated
      self.complete = complete
    }
  }
  /// Full uncapped source cut, separate from the legacy pending-own outbox. No Bin/archive keeper
  /// root is walked; callers pass only current owner roots. Linked/unreadable inputs block proof.
  public static func inventory(_ roots: [Root]) async throws -> Inventory {
    guard Set(roots.map { $0.source.sourceId }).count == roots.count else { throw Failure.invalidRecord }
    var found: [Source] = []
    var enumerated = Set<String>()
    var complete = true
    for root in roots {
      try Task.checkCancellation()
      let source = root.source
      let walk = BackendCloudBrainFilesWalk.run(source)
      complete = complete && walk.reliable && walk.blocked.isEmpty
      if walk.reliable && walk.blocked.isEmpty { enumerated.insert(source.sourceId) }
      for relative in walk.files {
        do {
          guard admitted(relative) else { throw Failure.invalidRecord }
          let identity = try await root.identify(relative)
          try identity.validate()
          let handle = try File(root: source.root, relative: relative)
          let length = handle.length
          let stamp = handle.stamp
          let directory = source.root
          found.append(Source(owner: root.owner, sourceId: source.sourceId, relative: relative, identity: identity,
            length: length, modifiedAt: handle.modifiedAt, open: {
              let current = try File(root: directory, relative: relative)
              guard current.stamp == stamp else { throw Failure.changedSource }
              return try current.raw()
            }))
        } catch is CancellationError { throw CancellationError() }
        catch { complete = false }
      }
    }
    return .init(sources: found, enumerated: enumerated, complete: complete)
  }
  public struct Record: Codable, Equatable, Sendable {
    public let owner: Owner
    public let sourceId: String
    public let relative: String
    public let identity: Identity
    public let rawBytes: ArrivalCounter
    public let rawSha256: String
    public let normalizedSha256: String
    public let ranges: [Range]
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public let keyEpoch: Int
    public let original: BackendArrivalChats.Original?
    public init(owner: Owner, sourceId: String, relative: String, identity: Identity,
      rawBytes: ArrivalCounter, rawSha256: String, normalizedSha256: String, ranges: [Range],
      versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64,
      keyEpoch: Int, original: BackendArrivalChats.Original? = nil) {
      self.owner = owner
      self.sourceId = sourceId
      self.relative = relative
      self.identity = identity
      self.rawBytes = rawBytes
      self.rawSha256 = rawSha256
      self.normalizedSha256 = normalizedSha256
      self.ranges = ranges
      self.versionId = versionId
      self.parents = parents
      self.originDeviceId = originDeviceId
      self.modifiedAt = modifiedAt
      self.keyEpoch = keyEpoch
      self.original = original
    }
    public var inventoryRow: String { owner == .providerKnowledge ? "I07" : [.hootKnowledge, .flow, .knowledge].contains(owner) ? "I08" : "I20" }
    public var kind: String { inventoryRow == "I20" ? "app-chats" : "memory" }
    public var archiveOnly: Bool {
      identity.kind == .draft || owner == .flow || sourceId == "legacy-copilot" || sourceId.hasPrefix("drafts/")
    }
    public var priority: Int { identity.kind == .draft ? 0 : 3 }
    public func validate() throws {
      try identity.validate()
      if let original {
        _ = try BackendArrivalChats.Original(versionId: original.versionId, parents: original.parents,
          originDeviceId: original.originDeviceId, modifiedAt: original.modifiedAt,
          keyEpoch: original.keyEpoch, rawSha256: original.rawSha256, byteLength: original.byteLength,
          archiveOperation: original.archiveOperation, rawReferences: original.rawReferences)
        guard original.versionId == versionId, original.parents == parents,
          original.originDeviceId == originDeviceId, original.modifiedAt == modifiedAt,
          original.keyEpoch == keyEpoch, original.rawSha256 == rawSha256,
          original.byteLength == rawBytes.value else { throw Failure.invalidRecord }
      }
      guard BackendCloudBrainFilesSource.validSourceId(sourceId) else { throw Failure.invalidRecord }
      guard admitted(relative), keyEpoch > 0, modifiedAt >= 0,
            Set(parents).count == parents.count, !parents.contains(versionId) else { throw Failure.invalidRecord }
      try CloudArrivalWire.uuid(versionId)
      try CloudArrivalWire.uuid(originDeviceId)
      for parent in parents { try CloudArrivalWire.uuid(parent) }
      try CloudArrivalWire.hash(rawSha256)
      try CloudArrivalWire.hash(normalizedSha256)
      var offset: Int64 = 0
      for range in ranges {
        guard range.offset == offset, range.length > 0, range.length <= CloudArrivalBundle.maximumFileSliceBytes,
              Int64(range.length) <= rawBytes.value - offset, range.slice.length.value == Int64(range.length),
              range.sha256 == range.slice.sha256, range.sourceVersionId == versionId,
              (1...CloudArrivalWire.maximumParts).contains(range.slice.partNumber) else { throw Failure.invalidRange }
        try CloudArrivalWire.hash(range.sha256)
        try CloudArrivalWire.uuid(range.slice.bundleId)
        offset += Int64(range.length)
      }
      guard offset == rawBytes.value else { throw Failure.invalidRange }
    }
    public func entry(removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
      try validate()
      let record = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(self), maximumBytes: CloudArrivalWire.maximumManifestBytes)
      let payload: CloudValue
      if kind == "memory" {
        payload = CloudValue(.object([.init("row", .string(inventoryRow)), .init("sourceId", .string(sourceId)),
          .init("entityId", .string(identity.recordId)), .init("revision", .string(versionId)),
          .init("file", try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(identity.file)).raw), .init("value", record.raw)]))
      } else {
        payload = CloudValue(.object([.init("conversationId", .string(identity.conversationId)), .init("kind", .string(identity.kind.rawValue)),
          .init("parentId", identity.parentId.map(NativeRPCValue.string) ?? .null),
          .init("projectId", identity.projectId.map(NativeRPCValue.string) ?? .null),
          .init("file", try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(identity.file)).raw),
          .init("links", .array(identity.links.map(NativeRPCValue.string))), .init("record", record.raw)]))
      }
      return .init(kind: kind, recordId: identity.recordId, projectId: identity.projectId, rootId: identity.rootId,
        versionId: versionId, parents: parents, originDeviceId: originDeviceId, modifiedAt: modifiedAt,
        storageClass: .brain, keyEpoch: keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
        path: identity.file, payloadType: "app-chat-2", payload: payload, rawBytes: rawBytes,
        rawSha256: rawSha256, normalizedSha256: normalizedSha256, slices: ranges.map(\.slice), removed: removed)
    }
  }
  public struct Snapshot: Sendable {
    public let records: [Record]
    public let complete: Bool
    /// Safe opaque ids only, never source paths, content or underlying errors.
    public let waiting: [String]
  }
  public struct CapturePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let sourceIds: Set<String>
    public let inventory: @Sendable () async throws -> Inventory
    public let disposition: @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition
    /// Existing bulk owner combines bounded ranges from many files, binding record/version/offset
    /// in the manifest and hashing the bytes itself. Return durable, replayable slice references.
    public let store: @Sendable (Source, String, Raw, Int64, Int, String) async throws -> ArrivalSlice
    public init(paths: BackendArrivalPaths, sourceIds: Set<String>, inventory: @escaping @Sendable () async throws -> Inventory,
                disposition: @escaping @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition,
                store: @escaping @Sendable (Source, String, Raw, Int64, Int, String) async throws -> ArrivalSlice) {
      self.paths = paths
      self.sourceIds = sourceIds
      self.inventory = inventory
      self.disposition = disposition
      self.store = store
    }
  }
  public static func capture(previous: [Record], by device: String, keyEpoch: Int, ports: CapturePorts) async throws -> Snapshot {
    try CloudArrivalWire.uuid(device)
    guard keyEpoch > 0, !ports.sourceIds.isEmpty,
          Set(previous.map { $0.identity.recordId }).count == previous.count else { throw Failure.invalidRecord }
    for record in previous { try record.validate() }
    let cut = try await ports.inventory()
    guard cut.enumerated.isSubset(of: ports.sourceIds),
          Set(cut.sources.map { $0.identity.recordId }).count == cut.sources.count,
          Set(cut.sources.map { $0.identity.file }).count == cut.sources.count,
          Set(cut.sources.map { $0.sourceId + "\0" + $0.relative }).count == cut.sources.count,
          cut.sources.allSatisfy({ ports.sourceIds.contains($0.sourceId) }) else { throw Failure.invalidRecord }
    var records = Dictionary(uniqueKeysWithValues: previous.map { ($0.identity.recordId, $0) })
    var waiting: [String] = []
    for source in cut.sources {
      try Task.checkCancellation()
      let id = source.identity.recordId
      switch try await ports.disposition(id) {
      case .keepPublished, .withheld: continue
      case .active: break
      }
      do {
        try source.identity.validate()
        guard admitted(source.relative), source.length >= 0 else { throw Failure.invalidRecord }
        let raw = try source.open()
        guard raw.length == source.length else { throw Failure.changedSource }
        let hash = try Bytes.digest(length: raw.length, read: raw.read).sha256
        let normalized = try projectedHash(owner: source.owner, relative: source.relative, identity: source.identity,
          archiveOnly: source.identity.kind == .draft || source.owner == .flow || source.sourceId == "legacy-copilot" || source.sourceId.hasPrefix("drafts/"), length: raw.length, paths: ports.paths, read: raw.read)
        guard try raw.unchanged() else { throw Failure.changedSource }
        let old = records[id]
        if let old, old.rawSha256 == hash, old.normalizedSha256 == normalized, old.identity == source.identity,
           old.owner == source.owner, old.relative == source.relative, old.sourceId == source.sourceId,
           source.original == nil || old.original == source.original { continue }
        let parents = old.map { [$0.versionId] } ?? []
        let computedVersion = try CloudConversationIdentity.uuid(["arrival-app-chat-2", id, hash, normalized,
          CloudSyncBytes.hash(try CloudWire.canonical(source.identity)), source.owner.rawValue, source.sourceId,
          source.relative, device, String(source.modifiedAt), String(keyEpoch), parents.joined()])
        let original = source.original
        if let original {
          guard original.rawSha256 == hash, original.byteLength == raw.length else { throw Failure.changedSource }
          if let old, old.versionId == original.versionId {
            guard old.rawSha256 == hash, old.parents == original.parents,
              old.originDeviceId == original.originDeviceId, old.modifiedAt == original.modifiedAt,
              old.keyEpoch == original.keyEpoch else { throw Failure.invalidRecord }
          }
        }
        let version = original?.versionId ?? computedVersion
        var ranges: [Range] = []
        for try await part in BackendArrivalChats.stream(length: raw.length, read: raw.read) {
          let rangeHash = try Bytes.digest(length: Int64(part.length), read: part.read).sha256
          let slice = try await ports.store(source, version, raw, part.offset, part.length, rangeHash)
          ranges.append(.init(offset: part.offset, length: part.length, sha256: rangeHash, slice: slice, sourceVersionId: version))
        }
        guard try raw.unchanged() else { throw Failure.changedSource }
        let record = Record(owner: source.owner, sourceId: source.sourceId, relative: source.relative, identity: source.identity,
          rawBytes: try .init(raw.length), rawSha256: hash, normalizedSha256: normalized, ranges: ranges,
          versionId: version, parents: original?.parents ?? parents, originDeviceId: original?.originDeviceId ?? device,
          modifiedAt: original?.modifiedAt ?? source.modifiedAt, keyEpoch: original?.keyEpoch ?? keyEpoch, original: original)
        try record.validate()
        guard old == nil || old?.versionId != record.versionId || old == record else { throw Failure.invalidRecord }
        records[id] = record
      } catch is CancellationError { throw CancellationError() }
      catch { waiting.append(id) }
    }
    // Absence, a failed root or a shorter list never supplies delete intent. Known heads stay referenced.
    return .init(records: records.values.sorted { $0.identity.recordId < $1.identity.recordId },
      complete: cut.complete && cut.enumerated == ports.sourceIds && waiting.isEmpty, waiting: waiting)
  }

  public static func decode(_ entry: ArrivalEntry) throws -> Record {
    guard entry.removed == nil else { throw Failure.invalidRecord }
    return try decodeRecord(entry)
  }
  private static func decodeRecord(_ entry: ArrivalEntry) throws -> Record {
    try entry.validate()
    guard ["app-chats", "memory"].contains(entry.kind), entry.payloadType == "app-chat-2" else { throw Failure.invalidRecord }
    let record = try CloudWire.decode(Record.self, from: CloudWire.canonical(CloudValue(entry.payload.raw[entry.kind == "memory" ? "value" : "record"])), maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard entry == (try record.entry(removed: entry.removed)) else { throw Failure.invalidRecord }
    return record
  }

  /// Fetches only through the shared authenticated receiver and slot pump, including historical
  /// author verification and root epochs. A range can share its bundle with other small files.
  public static func download(_ record: Record, range: Range, subject: String,
                              parts: any ArrivalReceivePartPort, unlock: any ArrivalUnlockPort) async throws -> Data {
    try record.validate()
    guard record.ranges.contains(range) else { throw Failure.invalidRange }
    let answer = try await parts.descriptor(bundleId: range.slice.bundleId)
    try answer.validate()
    let descriptor = answer.descriptor
    guard descriptor.bundleId == range.slice.bundleId, descriptor.kind == record.kind,
          descriptor.projectId == record.identity.projectId, descriptor.storageClass == .brain,
          descriptor.keyEpoch == record.keyEpoch, descriptor.format == CloudArrivalWire.bundleFormat,
          descriptor.parts.count == 1, range.slice.partNumber == 1 else { throw Failure.invalidRange }
    try CloudArrivalBundle.verifyDescriptor(descriptor, subject: subject, authorKey: answer.authorSignPublicJwk)
    let root = try await unlock.rootKey(storageClass: .brain, keyEpoch: descriptor.keyEpoch)
    let sealed = try await parts.download(descriptor: descriptor, partNumber: range.slice.partNumber)
    let opened = try CloudArrivalBundle.open(sealed, descriptor: descriptor, subject: subject, rootKey: root, authorKey: answer.authorSignPublicJwk)
    guard opened.manifest.contains(where: {
      $0.entryId == record.identity.recordId && $0.versionId == record.versionId && $0.fileOffset.value == range.offset &&
        $0.partOffset == range.slice.offset && $0.length == range.slice.length && $0.sha256 == range.sha256
    }), range.slice.offset.value <= Int64(opened.payload.count),
      Int64(range.length) <= Int64(opened.payload.count) - range.slice.offset.value else { throw Failure.invalidRange }
    let start = Int(range.slice.offset.value)
    let bytes = opened.payload.subdata(in: start..<start + range.length)
    guard CloudSyncBytes.hash(bytes) == range.sha256 else { throw Failure.invalidRange }
    return bytes
  }
  public static func receivePorts(record: Record, subject: String, parts: any ArrivalReceivePartPort,
                                  unlock: any ArrivalUnlockPort, read: @escaping @Sendable (Int64, Int) throws -> Data,
                                  write: @escaping @Sendable (Int64, Data) throws -> Void) -> ReceivePorts {
    .init(read: read, write: write, fetch: { try await download(record, range: $0, subject: subject, parts: parts, unlock: unlock) })
  }
  public static func receive(_ record: Record, ports: ReceivePorts) async throws -> BackendArrivalChats.ReceiveResult {
    try record.validate()
    var retry = Set<ArrivalPartIdentity>()
    for range in record.ranges {
      try Task.checkCancellation()
      do {
        if try Bytes.digest(length: Int64(range.length), read: { try ports.read(range.offset + $0, $1) }).sha256 == range.sha256 { continue }
      } catch is CancellationError { throw CancellationError() }
      catch {
        // A missing or partial cache is fetched below. It is never a receipt.
      }
      do {
        let bytes = try await ports.fetch(range)
        guard bytes.count == range.length, CloudSyncBytes.hash(bytes) == range.sha256 else { throw Failure.invalidRange }
        try ports.write(range.offset, bytes)
        guard try Bytes.digest(length: Int64(range.length), read: { try ports.read(range.offset + $0, $1) }).sha256 == range.sha256 else { throw Failure.ownerVerification }
      } catch is CancellationError { throw CancellationError() }
      catch { retry.insert(.init(bundleId: range.slice.bundleId, partNumber: range.slice.partNumber)) }
    }
    guard retry.isEmpty else { return .init(verified: false, retryParts: retry) }
    guard try Bytes.digest(length: record.rawBytes.value, read: ports.read).sha256 == record.rawSha256,
          try ports.read(record.rawBytes.value, 1).isEmpty else { throw Failure.ownerVerification }
    return .init(verified: true, retryParts: [])
  }

  public struct Target: Equatable, Sendable {
    public let root: PortablePath
    public let destination: PortablePath
    public let revision: String
    public let active: Bool
    /// True only for a destination outside EVERY live delivery/outgoing/legacy/flow reader tree.
    public let inertArchive: Bool
    /// Existing knowledge owner's actual root, not a guessed location under the deck/home anchor.
    public let knowledgeRoot: PortablePath?
    public init(root: PortablePath, destination: PortablePath, revision: String, active: Bool, inertArchive: Bool,
                knowledgeRoot: PortablePath? = nil) {
      self.root = root
      self.destination = destination
      self.revision = revision
      self.active = active
      self.inertArchive = inertArchive
      self.knowledgeRoot = knowledgeRoot
    }
  }
  public struct Placement: Sendable {
    public let record: Record
    public let entry: ArrivalEntry
    public let target: Target
    public let raw: ReceivePorts
    public let projection: Projection
  }
  public struct ReadBack: Equatable, Sendable {
    public let normalizedSha256: String
    public let links: Identity
    public init(normalizedSha256: String, links: Identity) {
      self.normalizedSha256 = normalizedSha256
      self.links = links
    }
  }

  /// The verified catalog distinguishes file links from session/provider/project identities.
  /// An unknown link is not an empty file list. The actual registry supplies the non-file IDs.
  public struct LinkInventory: Sendable {
    public let files: [Record]
    public let nonFileIds: Set<String>
    public let complete: Bool
    public init(files: [Record], nonFileIds: Set<String>, complete: Bool) {
      self.files = files
      self.nonFileIds = nonFileIds
      self.complete = complete
    }
    public func validate(for record: Record) throws {
      guard complete else { throw Failure.incompleteLinks }
      let ids = files.map { $0.identity.recordId }
      guard Set(ids).count == ids.count, !ids.contains(record.identity.recordId),
        !nonFileIds.contains(record.identity.recordId), Set(ids).isDisjoint(with: nonFileIds) else {
        throw Failure.incompleteLinks
      }
      for id in nonFileIds { try CloudArrivalWire.stableId(id) }
      for file in files { try file.validate() }
      let byId = Dictionary(uniqueKeysWithValues: files.map { ($0.identity.recordId, $0) })
      var pending = record.identity.links
      var visited: Set<String> = [record.identity.recordId]
      var seenFiles = Set<String>(), seenNonFiles = Set<String>()
      while let id = pending.popLast() {
        guard visited.insert(id).inserted else { continue }
        if let file = byId[id] {
          seenFiles.insert(id)
          pending.append(contentsOf: file.identity.links)
        } else if nonFileIds.contains(id) {
          seenNonFiles.insert(id)
        } else { throw Failure.incompleteLinks }
      }
      guard seenFiles == Set(ids), seenNonFiles == nonFileIds else { throw Failure.incompleteLinks }
      // Two records may not claim the same file, even if their media IDs differ.
      let identities = [record.identity.file] + files.map { $0.identity.file }
      guard Set(identities).count == identities.count else { throw Failure.ownerConflict }
    }
  }

  /// Reopened owner data, not a supplied checksum or the bytes that were sent to the writer.
  /// The persisted identity comes from the same owner's durable link registry.
  public struct Reopened: Sendable {
    public let record: Record
    public let target: Target
    public let identity: Identity
    public let original: ArrivalEntry
    public let raw: Raw
    public init(record: Record, target: Target, identity: Identity, original: ArrivalEntry, raw: Raw) {
      self.record = record
      self.target = target
      self.identity = identity
      self.original = original
      self.raw = raw
    }
  }

  /// Called by an owner's readBack port while its real reservation is still held.
  /// Each file is opened independently, hashed through EOF and checked again for replacement.
  /// Nothing here opens a Bin, queue, process, provider home or a second content store.
  public static func verifiedReadBack(_ plan: Placement, inventory: LinkInventory,
    reopened: Reopened, links: [Reopened], paths: BackendArrivalPaths) throws -> ReadBack {
    try plan.record.validate()
    guard plan.entry == (try plan.record.entry()), reopened.record == plan.record,
      reopened.target == plan.target else { throw Failure.ownerVerification }
    try inventory.validate(for: plan.record)
    guard links.count == inventory.files.count else { throw Failure.incompleteLinks }
    var seen = Set<String>()
    var destinations = Set<String>()
    let expected = Dictionary(uniqueKeysWithValues: inventory.files.map { ($0.identity.recordId, $0) })
    for file in [reopened] + links {
      try Task.checkCancellation()
      let id = file.record.identity.recordId
      guard seen.insert(id).inserted, file.identity == file.record.identity,
        id == plan.record.identity.recordId || expected[id] == file.record else {
        throw Failure.ownerVerification
      }
      let projection = Projection(record: file.record, target: file.target, paths: paths)
      let entry = try file.record.entry()
      guard file.original == entry else { throw Failure.ownerVerification }
      try validateTarget(file.target, record: file.record, paths: paths)
      // The path owner validates its current map; aliases cannot manufacture another destination.
      let destination = try projection.destination(entry: entry)
      let url = destination.segments.reduce(destination.root) { $0.appendingPathComponent($1) }
      guard destinations.insert(url.standardizedFileURL.path).inserted else { throw Failure.ownerConflict }
      guard try file.raw.unchanged(),
        try projectedHash(owner: file.record.owner, relative: file.record.relative, identity: file.record.identity,
          archiveOnly: file.record.archiveOnly, length: nil, paths: paths, read: file.raw.read,
          requireInert: true) == file.record.normalizedSha256,
        try file.raw.read(file.raw.length, 1).isEmpty,
        try file.raw.unchanged() else { throw Failure.ownerVerification }
      if file.record.archiveOnly || !isDocument(file.record.owner, file.record.relative, file.record.identity) {
        guard file.raw.length == file.record.rawBytes.value,
          try Bytes.digest(length: file.raw.length, read: file.raw.read).sha256 == file.record.rawSha256 else {
          throw Failure.ownerVerification
        }
      }
    }
    for file in [reopened] + links {
      guard try file.raw.unchanged() else { throw Failure.ownerVerification }
    }
    guard Set(inventory.files.map { $0.identity.recordId }).isSubset(of: seen) else { throw Failure.incompleteLinks }
    return .init(normalizedSha256: plan.record.normalizedSha256, links: reopened.identity)
  }

  /// Custody admission preserves the authentic incoming entry. An existing head is checked against
  /// the real owner's ancestry graph before retaining; timestamps do not establish descent.
  /// The graph read must throw if ancestry is unavailable. Concurrent raw branches are retained;
  /// admission alone never promotes one over the current head or discards its losing original.
  /// The owner repeats this check inside its final adoption transaction, after retaining losers.
  public static func admitImported(_ record: Record, current: Record?, raw: Raw,
    descends: @Sendable (String, String) async throws -> Bool,
    retain: @Sendable (ArrivalEntry, Raw) async throws -> Void) async throws {
    try record.validate()
    if let current {
      try current.validate()
      guard current.identity.recordId == record.identity.recordId,
        current.sourceId == record.sourceId, current.owner == record.owner else { throw Failure.ownerConflict }
      if current.versionId == record.versionId {
        guard current == record else { throw Failure.staleOriginal }
      } else {
        if try await !descends(record.versionId, current.versionId) {
          guard try await !descends(current.versionId, record.versionId) else { throw Failure.staleOriginal }
        }
      }
    }
    try Task.checkCancellation()
    guard raw.length == record.rawBytes.value, try raw.unchanged(),
      try Bytes.digest(length: raw.length, read: raw.read).sha256 == record.rawSha256,
      try raw.read(raw.length, 1).isEmpty, try raw.unchanged() else { throw Failure.ownerVerification }
    try await retain(record.entry(), raw)
    try Task.checkCancellation()
    guard try raw.unchanged() else { throw Failure.changedSource }
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let disposition: @Sendable (Record) async throws -> ArrivalLocalDisposition
    public let raw: @Sendable (Record) async throws -> ReceivePorts
    /// Existing account version keeper: current raw chats remain referenced without an age cutoff.
    /// On replacement keep the previous version 30 days. This is never a Bin enumeration port.
    public let retain: @Sendable (Record) async throws -> Void
    /// Select absent/conflict sibling under the SAME owner. Never overwrite active/newer work.
    /// Knowledge uses BackendCloudBrainFlow.knowledgePath with this Mac's project path.
    public let target: @Sendable (Record) async throws -> Target
    /// The owner holds its edit lease across CAS (revision, marks, active state), fsync/rename and
    /// link merge. Drafts only enter the inert archive. Handoff uses existing WhatsApp settings
    /// plus sessionArrived/receiver ownership, retaining offset/sending and never starting a turn.
    public let commit: @Sendable (Placement) async throws -> Void
    public let readBack: @Sendable (Placement) async throws -> ReadBack
    public init(paths: BackendArrivalPaths, disposition: @escaping @Sendable (Record) async throws -> ArrivalLocalDisposition,
                raw: @escaping @Sendable (Record) async throws -> ReceivePorts,
                retain: @escaping @Sendable (Record) async throws -> Void, target: @escaping @Sendable (Record) async throws -> Target,
                commit: @escaping @Sendable (Placement) async throws -> Void,
                readBack: @escaping @Sendable (Placement) async throws -> ReadBack) {
      self.paths = paths
      self.disposition = disposition
      self.raw = raw
      self.retain = retain
      self.target = target
      self.commit = commit
      self.readBack = readBack
    }
  }
  public enum PlaceResult: Sendable {
    case verified(destination: PortablePath, archived: Bool)
    case intentionallyAbsent(ArrivalLocalDisposition)
    case retry(Set<ArrivalPartIdentity>)
  }
  public static func place(_ record: Record, ports: PlacePorts) async throws -> PlaceResult {
    try record.validate()
    let mark = try await ports.disposition(record)
    guard mark == .required else { return .intentionallyAbsent(mark) }
    let raw = try await ports.raw(record)
    let received = try await receive(record, ports: raw)
    guard received.verified else { return .retry(received.retryParts) }
    try await ports.retain(record)
    let target = try await ports.target(record)
    try validateTarget(target, record: record, paths: ports.paths)
    try Task.checkCancellation()
    let entry = try record.entry()
    let projection = Projection(record: record, target: target, paths: ports.paths)
    let plan = Placement(record: record, entry: entry, target: target, raw: raw, projection: projection)
    try await ports.commit(plan)
    let checked = try await ports.readBack(plan)
    try Task.checkCancellation()
    guard checked.normalizedSha256 == record.normalizedSha256, checked.links == record.identity else { throw Failure.ownerVerification }
    return .verified(destination: target.destination, archived: target.inertArchive)
  }
  private static func validateTarget(_ target: Target, record: Record, paths: BackendArrivalPaths) throws {
    guard !target.active, !target.revision.isEmpty, !record.archiveOnly || target.inertArchive else { throw Failure.ownerConflict }
    // A draft cannot be redirected into a queue even by a mistaken target implementation.
    guard safeDestination(target.destination), safeDestination(target.root),
          target.destination.anchor == target.root.anchor, target.destination.projectId == target.root.projectId,
          target.destination.rootId == target.root.rootId, target.destination.segments.starts(with: target.root.segments),
          target.destination.segments.count > target.root.segments.count else { throw Failure.ownerConflict }
    if record.owner == .knowledge && !target.inertArchive {
      guard let knowledgeRoot = target.knowledgeRoot, let project = record.identity.projectId,
            let root = record.identity.rootId else { throw Failure.ownerConflict }
      let projectPath = try PortablePath(anchor: .project, projectId: project, rootId: root)
      let expected = try BackendCloudBrainFlow.knowledgePath(relative: record.relative,
        project: URL(fileURLWithPath: paths.project(projectPath)),
        knowledgeRoot: URL(fileURLWithPath: paths.project(knowledgeRoot)))
      guard try paths.export(expected.path) == target.destination else { throw Failure.ownerConflict }
    }
  }
  public struct Projection: ArrivalPlacementProjectionPort, Sendable {
    public let record: Record
    public let target: Target
    public let paths: BackendArrivalPaths
    private func check(_ entry: ArrivalEntry) throws {
      guard entry == (try record.entry()), !target.active, !record.archiveOnly || target.inertArchive,
            safeDestination(target.destination) else { throw Failure.invalidRecord }
    }
    public func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination {
      try check(entry)
      guard target.root.anchor == target.destination.anchor, target.root.projectId == target.destination.projectId,
            target.root.rootId == target.destination.rootId, target.destination.segments.starts(with: target.root.segments),
            target.destination.segments.count > target.root.segments.count else { throw Failure.ownerConflict }
      return .init(root: URL(fileURLWithPath: try paths.project(target.root)),
        segments: Array(target.destination.segments.dropFirst(target.root.segments.count)), mode: 0o600)
    }
    public func project(entry: ArrivalEntry, original: Read, write: Write) throws {
      try check(entry)
      try transform(owner: record.owner, relative: record.relative, identity: record.identity,
        archiveOnly: record.archiveOnly, length: record.rawBytes.value, paths: paths, read: original, normalized: false, write: write)
    }
    public func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String {
      try check(entry)
      // Projected path strings may have different lengths; read through EOF rather than rawBytes.
      return try projectedHash(owner: record.owner, relative: record.relative, identity: record.identity,
        archiveOnly: record.archiveOnly, length: nil, paths: paths, read: read)
    }
  }
  public static func atomicPlace(_ plan: Placement, using placement: CloudArrivalPlacement) async throws -> ArrivalPlacementReceipt {
    try await placement.stage(entry: plan.entry)
    var offset: Int64 = 0
    while offset < plan.record.rawBytes.value {
      try Task.checkCancellation()
      let count = Int(min(Int64(Bytes.bufferBytes), plan.record.rawBytes.value - offset))
      let bytes = try plan.raw.read(offset, count)
      guard bytes.count == count else { throw Failure.ownerVerification }
      try await placement.write(entry: plan.entry, offset: .init(offset), bytes: bytes)
      offset += Int64(count)
    }
    return try await placement.verifyAndCommit(entry: plan.entry)
  }

  public struct RemovalPorts: Sendable {
    /// Existing manual grouped Bin/version owner persists raw bytes, original names, intent actor,
    /// scope, computer, session/agent and group before applying Cloud/Everywhere. Person-only
    /// Put back/Put back all/empty stay there; no AI Bin read/restore/delete tool is exported here.
    public let apply: @Sendable (Record, CloudDeleteIntent, Int64) async throws -> Void
    public init(apply: @escaping @Sendable (Record, CloudDeleteIntent, Int64) async throws -> Void) { self.apply = apply }
  }
  public static func remove(_ entry: ArrivalEntry, committedAt: Int64, ports: RemovalPorts) async throws {
    let record = try decodeRecord(entry)
    guard let removal = entry.removed, let scope = removal.scope.flatMap(CloudDeleteScope.init(rawValue:)),
          let by = CloudDeleteBy(rawValue: removal.by), let mac = removal.mac, let group = removal.group,
          let place = removal.place?.raw.string, committedAt >= 0,
          committedAt <= Int64.max - CloudBinGroup.retentionMilliseconds else { throw Failure.invalidRecord }
    try await ports.apply(record, .init(place: place, scope: scope, by: by, mac: mac, session: removal.session,
      agent: removal.agent, at: removal.at, group: group), committedAt + CloudBinGroup.retentionMilliseconds)
  }

  private static func safeDestination(_ path: PortablePath) -> Bool {
    !path.segments.contains(where: {
      ["delivery-requests", "chat-outgoing", "copilot", "deck-memory"].contains($0.lowercased())
    })
  }
  private static func admitted(_ relative: String) -> Bool {
    guard BackendCloudBrainFilesSource.safeRelative(relative) else { return false }
    let parts = relative.lowercased().split(separator: "/").map(String.init)
    let forbidden = ["auth.json", "credentials.json", "oauth_creds.json", ".credentials.json", "hooks.json", "settings.json"]
    return !parts.contains(where: { forbidden.contains($0) || [".claude", ".codex", ".gemini", ".ssh"].contains($0) }) &&
      !BackendCloudBrainFilesNames.locks.contains(where: { BackendCloudBrainFilesGlob.matches($0, relative) })
  }
  /// Opaque media/log/history bytes stream unchanged. Known JSON documents reuse neutralise and
  /// portable field projection; they are parsed whole as the existing app/knowledge owners do.
  private static func isDocument(_ owner: Owner, _ relative: String, _ identity: Identity) -> Bool {
    guard ![Kind.attachment, .screenshot].contains(identity.kind), relative.hasSuffix(".json") else { return false }
    let name = (relative as NSString).lastPathComponent
    return !identity.pathFields.isEmpty || [.chat, .hoot].contains(identity.kind) ||
      (owner == .knowledge && name == "project.json") ||
      ([.app, .hoot].contains(owner) && ["job.json", "composer-settings.json"].contains(name))
  }
  private static func transform(owner: Owner, relative: String, identity: Identity, archiveOnly: Bool, length: Int64?, paths: BackendArrivalPaths,
                                read: (Int64, Int) throws -> Data, normalized: Bool,
                                requireInert: Bool = false,
                                write: (Int64, Data) throws -> Void) throws {
    if archiveOnly || !isDocument(owner, relative, identity) {
      guard archiveOnly || identity.pathFields.isEmpty else { throw Failure.invalidRecord }
      var offset: Int64 = 0
      while true {
        try Task.checkCancellation()
        let count = length.map { Int(min(Int64(Bytes.bufferBytes), $0 - offset)) } ?? Bytes.bufferBytes
        if count == 0 { break }
        let bytes = try read(offset, count)
        guard bytes.count <= count, length == nil || bytes.count == count else { throw Failure.changedSource }
        if bytes.isEmpty { break }
        try write(offset, bytes)
        offset += Int64(bytes.count)
      }
      return
    }
    var bytes = Data()
    var offset: Int64 = 0
    while true {
      try Task.checkCancellation()
      let count = length.map { Int(min(Int64(Bytes.bufferBytes), $0 - offset)) } ?? Bytes.bufferBytes
      if count == 0 { break }
      let next = try read(offset, count)
      guard next.count <= count, length == nil || next.count == count else { throw Failure.changedSource }
      if next.isEmpty { break }
      bytes.append(next)
      offset += Int64(next.count)
    }
    // Reject malformed known JSON rather than copying potentially executable runtime state live.
    let original = try NativeRPCValue.parseJSON(bytes)
    guard original.fields != nil else { throw Failure.invalidRecord }
    let runtimeDocument = [.app, .hoot].contains(owner) &&
      ([.chat, .hoot].contains(identity.kind) || ["job.json", "composer-settings.json"].contains((relative as NSString).lastPathComponent))
    if requireInert && runtimeDocument {
      let forbidden = (relative as NSString).lastPathComponent == "job.json"
        ? BackendCloudBrainAppChats.chatRuntimeKeys.union(BackendCloudBrainAppChats.jobRuntimeKeys)
        : BackendCloudBrainAppChats.chatRuntimeKeys
      guard original.fields?.contains(where: { forbidden.contains($0.key) }) == false else {
        throw Failure.ownerVerification
      }
    }
    let neutral: Data
    if runtimeDocument { neutral = try BackendCloudBrainAppChats.neutralise(relative, bytes) } else { neutral = bytes }
    let value = CloudValue(try NativeRPCValue.parseJSON(neutral))
    let fields = try BackendCloudBrainFlow.arrivalPathFields(owner: owner, relative: relative, identity: identity)
    let projected = try paths.fields(value, declarations: fields, normalized: normalized)
    try write(0, CloudWire.canonical(projected))
  }
  private static func projectedHash(owner: Owner, relative: String, identity: Identity, archiveOnly: Bool, length: Int64?, paths: BackendArrivalPaths,
                                    read: (Int64, Int) throws -> Data, requireInert: Bool = false) throws -> String {
    // SHA256 streams opaque assets; JSON stays with the existing parsed-document semantics.
    var digest = AppDigest()
    try transform(owner: owner, relative: relative, identity: identity, archiveOnly: archiveOnly, length: length, paths: paths, read: read,
      normalized: true, requireInert: requireInert, write: { _, bytes in digest.append(bytes) })
    return digest.hash
  }
  private final class File: @unchecked Sendable {
    let root: URL
    let relative: String
    let descriptor: Int32
    let stamp: String
    let length: Int64
    let modifiedAt: Int64
    init(root: URL, relative: String) throws {
      let opened = try CloudConversationFileAccess.open(root: root, relativePath: relative)
      do {
        let stamp = try CloudConversationFileAccess.stamp(opened)
        let size = try CloudConversationFileAccess.identity(opened).size
        var info = stat()
        guard fstat(opened, &info) == 0 else { throw Failure.changedSource }
        self.root = root
        self.relative = relative
        descriptor = opened
        self.stamp = stamp
        length = size
        modifiedAt = Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
      } catch {
        Darwin.close(opened)
        throw error
      }
    }
    deinit { Darwin.close(descriptor) }
    func raw() throws -> Raw {
      guard try unchanged() else { throw Failure.changedSource }
      return .init(length: length, read: { offset, count in
        try CloudConversationFileAccess.read(self.descriptor, at: offset, count: min(count, Bytes.bufferBytes))
      }, unchanged: { try self.unchanged() })
    }
    func unchanged() throws -> Bool {
      guard try CloudConversationFileAccess.stamp(descriptor) == stamp else { return false }
      let current = try CloudConversationFileAccess.open(root: root, relativePath: relative)
      defer { Darwin.close(current) }
      return try CloudConversationFileAccess.stamp(current) == stamp
    }
  }
}

// Keep incremental hashing local; use the shared digest for every raw/range hash.
private struct AppDigest {
  private var digest = SHA256()
  mutating func append(_ bytes: Data) { digest.update(data: bytes) }
  var hash: String { digest.finalize().map { String(format: "%02x", $0) }.joined() }
}

// The existing WhatsApp store uses an Int64 cursor. Its arrival carrier uses the shared decimal
// codec so canonical JSON cannot round a reading position through Double.
extension BackendArrivalAppChats.WhatsAppHandoff {
  private enum CodingKeys: String, CodingKey { case record, offset }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    var value = try c.decode(WhatsAppAgentRecord.self, forKey: .record)
    guard value.offset == nil else { throw BackendArrivalAppChats.Failure.invalidRecord }
    value.offset = try c.decodeIfPresent(ArrivalCounter.self, forKey: .offset)?.value
    self.init(record: value)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    var value = record
    value.offset = nil
    try c.encode(value, forKey: .record)
    if let offset = record.offset { try c.encode(ArrivalCounter(offset), forKey: .offset) }
  }
}
