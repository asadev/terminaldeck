import Foundation
import Darwin
import TerminalDeckNativeCore

/// The raw-chat kind adapter. Construction is inert in plain and integrated-host builds.
/// L2g supplies authenticated account stores, the shared bulk pipeline, local marks and native
/// provider edit leases. No port falls back to a global home, provider config or second database.
public enum BackendArrivalChats {
  public typealias Paths = BackendArrivalChatPaths
  public enum Failure: Error, Equatable, Sendable {
    case incompleteInventory, invalidRecord, changedSource, invalidRange, ownerVerification, ownerConflict
  }
  /// Exact owner revision, including historical material references. Capture never replaces it with
  /// the receiving device or its clock. The raw handle is opened separately by the same owner.
  public struct Original: Codable, Equatable, Sendable {
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public let keyEpoch: Int
    public let rawSha256: String
    public let byteLength: Int64
    public let archiveOperation: CloudOperation?
    public let rawReferences: [CloudBlobRef]
    public init(versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64,
      keyEpoch: Int, rawSha256: String, byteLength: Int64,
                archiveOperation: CloudOperation? = nil, rawReferences: [CloudBlobRef] = []) throws {
      try CloudArrivalWire.uuid(versionId)
      try CloudArrivalWire.uuid(originDeviceId)
      try CloudArrivalWire.integer(modifiedAt)
      try CloudArrivalWire.hash(rawSha256)
      guard keyEpoch > 0, byteLength >= 0, Set(parents).count == parents.count,
        !parents.contains(versionId) else { throw Failure.invalidRecord }
      for parent in parents { try CloudArrivalWire.uuid(parent) }
      if let archiveOperation {
        try BackendCloudConversationArchive.validate(archiveOperation)
        guard archiveOperation.revision == versionId, archiveOperation.parents == parents,
          archiveOperation.originDevice == originDeviceId, archiveOperation.createdAt == modifiedAt else { throw Failure.invalidRecord }
      }
      guard rawReferences.allSatisfy({ $0.storageClass == .brain && $0.keyEpoch > 0 }) else { throw Failure.invalidRecord }
      self.archiveOperation = archiveOperation
      self.rawReferences = rawReferences
      self.versionId = versionId
      self.parents = parents
      self.originDeviceId = originDeviceId
      self.modifiedAt = modifiedAt
      self.keyEpoch = keyEpoch
      self.rawSha256 = rawSha256
      self.byteLength = byteLength
    }
    private enum CodingKeys: String, CodingKey {
      case versionId, parents, originDeviceId, modifiedAt, keyEpoch, rawSha256, byteLength, archiveOperation, rawReferences
    }
    public init(from decoder: any Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      try self.init(versionId: values.decode(String.self, forKey: .versionId),
        parents: values.decode([String].self, forKey: .parents),
        originDeviceId: values.decode(String.self, forKey: .originDeviceId),
        modifiedAt: values.decode(Int64.self, forKey: .modifiedAt), keyEpoch: values.decode(Int.self, forKey: .keyEpoch),
        rawSha256: values.decode(String.self, forKey: .rawSha256),
        byteLength: values.decode(ArrivalCounter.self, forKey: .byteLength).value,
        archiveOperation: values.decodeIfPresent(CloudOperation.self, forKey: .archiveOperation),
        rawReferences: values.decode([CloudBlobRef].self, forKey: .rawReferences))
    }
    public func encode(to encoder: any Encoder) throws {
      var values = encoder.container(keyedBy: CodingKeys.self)
      try values.encode(versionId, forKey: .versionId)
      try values.encode(parents, forKey: .parents)
      try values.encode(originDeviceId, forKey: .originDeviceId)
      try values.encode(modifiedAt, forKey: .modifiedAt)
      try values.encode(keyEpoch, forKey: .keyEpoch)
      try values.encode(rawSha256, forKey: .rawSha256)
      try values.encode(ArrivalCounter(byteLength), forKey: .byteLength)
      try values.encodeIfPresent(archiveOperation, forKey: .archiveOperation)
      try values.encode(rawReferences, forKey: .rawReferences)
    }
  }
  public struct Source: Sendable {
    public let recordId: String
    public let sourceId: String
    public let homeId: String
    public let provider: CloudConversationProvider
    public let profileId: String
    public let profileIds: [String]
    public let conversationId: String
    public let name: String
    public let workingDirectory: PortablePath
    public let format: Paths.Format
    /// Provider-native relative layout with source project encoding/hash removed.
    public let layout: String
    public let links: [String]
    public let file: CloudConversationFile
    public let original: Original?
    public init(recordId: String, homeId: String, file: CloudConversationFile, conversationId: String,
                workingDirectory: PortablePath, format: Paths.Format, layout: String, links: [String] = [], name: String = "Chat", original: Original? = nil) {
      self.original = original
      self.recordId = recordId
      sourceId = file.root.sourceID
      self.homeId = homeId
      provider = file.root.provider
      profileId = file.root.profileID
      profileIds = file.root.profileIDs
      self.conversationId = conversationId
      self.name = name
      self.workingDirectory = workingDirectory
      self.format = format
      self.layout = layout
      self.links = links
      self.file = file
    }
  }
  public struct Inventory: Sendable {
    public let sources: [Source]
    public let complete: Bool
    public init(sources: [Source], complete: Bool) {
      self.sources = sources
      self.complete = complete
    }
  }
  public struct Range: Codable, Equatable, Sendable {
    public let offset: Int64
    public let length: Int
    public let sha256: String
    public let slice: ArrivalSlice
    /// Immutable bundle manifests retain the version that first sealed this prefix range.
    public let sourceVersionId: String
    public init(offset: Int64, length: Int, sha256: String, slice: ArrivalSlice, sourceVersionId: String) {
      self.offset = offset
      self.length = length
      self.sha256 = sha256
      self.slice = slice
      self.sourceVersionId = sourceVersionId
    }
  }
  public struct Record: Codable, Equatable, Sendable {
    public let recordId: String
    public let sourceId: String
    public let homeId: String
    public let provider: CloudConversationProvider
    public let profileId: String
    public let profileIds: [String]
    public let conversationId: String
    public let name: String
    public let projectId: String?
    public let workingDirectory: PortablePath
    public let sourceFormat: Paths.Format
    public let layout: String
    public let byteLength: Int64
    public let rawSha256: String
    public let normalizedSha256: String
    public let prefixHash: String
    public let appendOffset: Int64
    public let links: [String]
    public let pathMap: [String: PortablePath]
    public let ranges: [Range]
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public let keyEpoch: Int
    public let original: Original?
    public init(recordId: String, sourceId: String, homeId: String, provider: CloudConversationProvider,
      profileId: String, profileIds: [String], conversationId: String, name: String,
      projectId: String?, workingDirectory: PortablePath, sourceFormat: Paths.Format, layout: String,
      byteLength: Int64, rawSha256: String, normalizedSha256: String, prefixHash: String,
      appendOffset: Int64, links: [String], pathMap: [String: PortablePath], ranges: [Range],
      versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64,
      keyEpoch: Int, original: Original? = nil) {
      self.recordId = recordId
      self.sourceId = sourceId
      self.homeId = homeId
      self.provider = provider
      self.profileId = profileId
      self.profileIds = profileIds
      self.conversationId = conversationId
      self.name = name
      self.projectId = projectId
      self.workingDirectory = workingDirectory
      self.sourceFormat = sourceFormat
      self.layout = layout
      self.byteLength = byteLength
      self.rawSha256 = rawSha256
      self.normalizedSha256 = normalizedSha256
      self.prefixHash = prefixHash
      self.appendOffset = appendOffset
      self.links = links
      self.pathMap = pathMap
      self.ranges = ranges
      self.versionId = versionId
      self.parents = parents
      self.originDeviceId = originDeviceId
      self.modifiedAt = modifiedAt
      self.keyEpoch = keyEpoch
      self.original = original
    }

    public func entry(destination: PortablePath? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
      try validate()
      // Ranges and path-map declarations remain sealed in the kind payload. Payload slice refs are
      // shared transport references, not a parallel transport or nonce scheme.
      let payload = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(self), maximumBytes: CloudArrivalWire.maximumManifestBytes)
      return .init(kind: "chats", recordId: recordId, projectId: projectId, rootId: workingDirectory.rootId,
        versionId: versionId, parents: parents, originDeviceId: originDeviceId, modifiedAt: modifiedAt,
        storageClass: .brain, keyEpoch: keyEpoch, platforms: [.macos, .windows, .ios, .android, .web],
        path: destination, payloadType: "provider-chat-2", payload: payload,
        rawBytes: try .init(byteLength), rawSha256: rawSha256, normalizedSha256: normalizedSha256,
        slices: ranges.map(\.slice), removed: removed)
    }
    public func validate() throws {
      for id in [recordId, sourceId, homeId, profileId, conversationId] { try CloudArrivalWire.stableId(id) }
      guard Paths.safeConversation(conversationId), CloudConversationEnumerator.safeRelative(layout),
            projectId == workingDirectory.projectId, byteLength >= 0, appendOffset >= 0,
            appendOffset <= byteLength, !profileIds.isEmpty, Set(profileIds).count == profileIds.count,
            profileIds.contains(profileId), keyEpoch > 0 else { throw Failure.invalidRecord }
      try workingDirectory.validate()
      if let original {
        _ = try Original(versionId: original.versionId, parents: original.parents,
          originDeviceId: original.originDeviceId, modifiedAt: original.modifiedAt,
          keyEpoch: original.keyEpoch, rawSha256: original.rawSha256, byteLength: original.byteLength,
          archiveOperation: original.archiveOperation, rawReferences: original.rawReferences)
        guard original.versionId == versionId, original.parents == parents,
          original.originDeviceId == originDeviceId, original.modifiedAt == modifiedAt,
          original.keyEpoch == keyEpoch, original.rawSha256 == rawSha256, original.byteLength == byteLength else { throw Failure.invalidRecord }
      }
      try CloudArrivalWire.uuid(versionId)
      try CloudArrivalWire.uuid(originDeviceId)
      try CloudArrivalWire.integer(modifiedAt)
      guard Set(parents).count == parents.count, !parents.contains(versionId),
            Set(links).count == links.count else { throw Failure.invalidRecord }
      for id in profileIds + links { try CloudArrivalWire.stableId(id) }
      for parent in parents { try CloudArrivalWire.uuid(parent) }
      for hash in [rawSha256, normalizedSha256, prefixHash] { try CloudArrivalWire.hash(hash) }
      for (key, path) in pathMap {
        try CloudArrivalWire.hash(key)
        try path.validate()
      }
      var offset: Int64 = 0
      for range in ranges {
        guard range.offset == offset, range.length > 0, range.length <= CloudArrivalBundle.maximumFileSliceBytes,
              Int64(range.length) <= byteLength - offset, range.slice.length.value == Int64(range.length),
              range.sha256 == range.slice.sha256 else { throw Failure.invalidRange }
        try CloudArrivalWire.hash(range.sha256)
        try CloudArrivalWire.uuid(range.slice.bundleId)
        try CloudArrivalWire.uuid(range.sourceVersionId)
        guard (1...CloudArrivalWire.maximumParts).contains(range.slice.partNumber) else { throw Failure.invalidRange }
        offset += Int64(range.length)
      }
      guard offset == byteLength else { throw Failure.invalidRange }
    }
  }
  public struct Snapshot: Sendable {
    /// All current heads, including divergent tails and unchanged/missing local sources.
    /// These are active catalog heads, never a Bin/version-store discovery result.
    public let records: [Record]
    public let complete: Bool
    public let waiting: [String]
  }
  public struct Raw: Sendable {
    public let length: Int64
    public let read: @Sendable (Int64, Int) throws -> Data
    public let unchanged: @Sendable () throws -> Bool
    /// Releases this pin, never the archive's retained original. Readers may outlive a cancelled task.
    public let close: @Sendable () -> Void
    public let retainOriginal: (@Sendable (Record) async throws -> Void)?
    public init(length: Int64, read: @escaping @Sendable (Int64, Int) throws -> Data,
                unchanged: @escaping @Sendable () throws -> Bool,
                close: @escaping @Sendable () -> Void = {},
                retainOriginal: (@Sendable (Record) async throws -> Void)? = nil) {
      self.length = length
      self.read = read
      self.unchanged = unchanged
      self.close = close
      self.retainOriginal = retainOriginal
    }
  }
  public enum CaptureDisposition: Sendable {
    case active, keepPublished, withheld
  }
  public struct CapturePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let inventory: @Sendable () async throws -> Inventory
    public let disposition: @Sendable (String) async throws -> CaptureDisposition
    public let open: @Sendable (Source) throws -> Raw
    /// Existing bulk bundle owner seals this bounded range and returns its durable slice reference.
    /// Parameters: source, versionId, raw, logical file offset, length, raw range hash.
    /// It must hash the range itself and reject a changed source. Bind the supplied versionId and
    /// logical offset in ArrivalManifestSlice. Persist/reuse the same sealed reference for a replay
    /// of (recordId, versionId, offset, hash); never acknowledge a mere queue entry.
    public let store: @Sendable (Source, String, Raw, Int64, Int, String) async throws -> ArrivalSlice
    public init(paths: BackendArrivalPaths, inventory: @escaping @Sendable () async throws -> Inventory,
                disposition: @escaping @Sendable (String) async throws -> CaptureDisposition,
                open: @escaping @Sendable (Source) throws -> Raw = BackendArrivalChats.open,
                store: @escaping @Sendable (Source, String, Raw, Int64, Int, String) async throws -> ArrivalSlice) {
      self.paths = paths
      self.inventory = inventory
      self.disposition = disposition
      self.open = open
      self.store = store
    }
  }

  /// Full source cuts, never the old adapter's pending-own outbox. Identical earlier ranges reuse
  /// their sealed references; a failed scan preserves published heads and cannot authorize deletion.
  public static func capture(previous: [Record], by device: String, keyEpoch: Int,
                             ports: CapturePorts) async throws -> Snapshot {
    try CloudArrivalWire.uuid(device)
    guard keyEpoch > 0 else { throw Failure.invalidRecord }
    guard Set(previous.map { $0.recordId + ":" + $0.versionId }).count == previous.count else { throw Failure.invalidRecord }
    for record in previous { try record.validate() }
    let inventory = try await ports.inventory()
    // A live and archived native file can be two heads of one conversation. Physical source
    // entries must be unique, but a logical record may occur more than once in a full cut.
    guard Set(inventory.sources.map { $0.sourceId + "\0" + $0.file.relativePath }).count == inventory.sources.count else { throw Failure.invalidRecord }
    for sources in Dictionary(grouping: inventory.sources, by: \.recordId).values {
      guard let first = sources.first, sources.allSatisfy({ $0.homeId == first.homeId && $0.provider == first.provider &&
        $0.conversationId == first.conversationId }) else { throw Failure.invalidRecord }
    }
    var heads = previous
    var waiting: [String] = []
    for source in inventory.sources {
      try Task.checkCancellation()
      guard heads.filter({ $0.recordId == source.recordId }).allSatisfy({
        $0.homeId == source.homeId && $0.provider == source.provider && $0.conversationId == source.conversationId
      }) else { throw Failure.invalidRecord }
      switch try await ports.disposition(source.recordId) {
      case .keepPublished: continue
      case .withheld: continue
      case .active: break
      }
      do {
        try admit(source)
        let old = heads.filter { $0.recordId == source.recordId }
        let raw = try ports.open(source)
        defer { raw.close() }
        guard raw.length == source.file.bytes else { throw Failure.changedSource }
        let map = try Paths.pathMap(format: source.format, conversationId: source.conversationId,
          workingDirectory: source.workingDirectory, paths: ports.paths, read: raw.read)
        let normalized = try Paths.rewrite(format: source.format, conversationId: source.conversationId,
          map: map, paths: ports.paths, normalized: true, read: raw.read, write: { _ in })
        let digest = try Paths.digest(length: raw.length, read: raw.read)
        guard try raw.unchanged() else { throw Failure.changedSource }
        if let unchanged = old.first(where: { $0.rawSha256 == digest.sha256 && $0.byteLength == raw.length &&
          $0.normalizedSha256 == normalized.sha256 && $0.name == source.name && $0.layout == source.layout && $0.links == source.links &&
          $0.profileId == source.profileId && $0.profileIds == source.profileIds &&
          $0.workingDirectory == source.workingDirectory && $0.sourceFormat == source.format && $0.pathMap == map &&
          (source.original == nil || $0.original == source.original) }) {
          try await raw.retainOriginal?(unchanged)
          try Task.checkCancellation()
          continue
        }
        var parents: [Record] = []
        for candidate in old where candidate.byteLength <= raw.length {
          let prefix = try Paths.digest(length: candidate.byteLength, read: raw.read)
          if prefix.sha256 == candidate.rawSha256 { parents.append(candidate) }
        }
        let base = parents.filter { $0.projectId == source.workingDirectory.projectId }.max { ($0.byteLength, $0.versionId) < ($1.byteLength, $1.versionId) }
        let computedVersion = try CloudConversationIdentity.uuid(["arrival-chat-2", source.recordId, digest.sha256,
          normalized.sha256, CloudSyncBytes.hash(try CloudWire.canonical(source.links)), source.layout,
          source.format.rawValue, source.workingDirectory.template, source.homeId, source.profileId, source.name,
          source.profileIds.joined(separator: "\0"), source.sourceId, device, String(source.file.modifiedAt),
          String(keyEpoch), parents.map(\.versionId).sorted().joined(separator: "\0"),
          CloudSyncBytes.hash(try CloudWire.canonical(map))])
        let original = source.original
        if let original {
          guard original.rawSha256 == digest.sha256, original.byteLength == raw.length else { throw Failure.changedSource }
          // An imported revision is immutable. A conflicting local record with that id is not a new version.
          guard old.allSatisfy({ $0.versionId != original.versionId ||
            ($0.rawSha256 == original.rawSha256 && $0.parents == original.parents &&
             $0.originDeviceId == original.originDeviceId && $0.modifiedAt == original.modifiedAt &&
             $0.keyEpoch == original.keyEpoch) }) else { throw Failure.invalidRecord }
        }
        let version = original?.versionId ?? computedVersion
        var ranges = base?.ranges ?? []
        for try await part in stream(length: raw.length, offset: base?.byteLength ?? 0, read: raw.read) {
          let hash = try Paths.digest(length: Int64(part.length), read: part.read).sha256
          let reused = old.filter { $0.projectId == source.workingDirectory.projectId }.flatMap(\.ranges).first { $0.offset == part.offset && $0.length == part.length && $0.sha256 == hash }
          let slice: ArrivalSlice
          if let reused { slice = reused.slice }
          else { slice = try await ports.store(source, version, raw, part.offset, part.length, hash) }
          guard slice.length.value == Int64(part.length), slice.sha256 == hash else { throw Failure.invalidRange }
          ranges.append(.init(offset: part.offset, length: part.length, sha256: hash, slice: slice, sourceVersionId: reused?.sourceVersionId ?? version))
        }
        guard try raw.unchanged() else { throw Failure.changedSource }
        let next = Record(recordId: source.recordId, sourceId: source.sourceId, homeId: source.homeId, provider: source.provider,
          profileId: source.profileId, profileIds: source.profileIds, conversationId: source.conversationId, name: source.name,
          projectId: source.workingDirectory.projectId, workingDirectory: source.workingDirectory,
          sourceFormat: source.format, layout: source.layout, byteLength: raw.length, rawSha256: digest.sha256,
          normalizedSha256: normalized.sha256, prefixHash: base?.rawSha256 ?? CloudSyncBytes.hash(Data()),
          appendOffset: base?.byteLength ?? 0, links: source.links, pathMap: map, ranges: ranges,
          versionId: version, parents: original?.parents ?? parents.map(\.versionId).sorted(),
          originDeviceId: original?.originDeviceId ?? device,
          modifiedAt: original?.modifiedAt ?? source.file.modifiedAt, keyEpoch: original?.keyEpoch ?? keyEpoch, original: original)
        try next.validate()
        // The actual shared original owner and raw keeper acknowledge bytes before a head changes.
        try await raw.retainOriginal?(next)
        try Task.checkCancellation()
        guard old.allSatisfy({ $0.versionId != next.versionId || $0 == next }) else { throw Failure.invalidRecord }
        let superseded = Set(original?.parents ?? parents.map(\.versionId))
        heads.removeAll { $0.recordId == source.recordId && superseded.contains($0.versionId) }
        heads.append(next)
      } catch is CancellationError { throw CancellationError() }
      catch { waiting.append(source.recordId) }
    }
    return Snapshot(records: heads.sorted { ($0.recordId, $0.versionId) < ($1.recordId, $1.versionId) },
      complete: inventory.complete && waiting.isEmpty, waiting: waiting)
  }

  public struct ByteRange: Sendable {
    public let offset: Int64
    public let length: Int
    public let read: @Sendable (Int64, Int) throws -> Data
  }
  /// Pull-driven 64 MiB-compatible ranges; no buffer or plaintext is allocated until the consumer
  /// asks. One stream may span any number of bundle objects. Every read remains at most 256 KiB.
  public static func stream(length: Int64, offset: Int64 = 0,
                            read: @escaping @Sendable (Int64, Int) throws -> Data) -> AsyncThrowingStream<ByteRange, Error> {
    let cursor = RangeCursor(length: length, offset: offset, read: read)
    return AsyncThrowingStream(unfolding: { try await cursor.next() })
  }
  private actor RangeCursor {
    let length: Int64
    var offset: Int64
    let read: @Sendable (Int64, Int) throws -> Data
    init(length: Int64, offset: Int64, read: @escaping @Sendable (Int64, Int) throws -> Data) {
      self.length = length
      self.offset = offset
      self.read = read
    }
    func next() throws -> ByteRange? {
      try Task.checkCancellation()
      guard length >= 0, offset >= 0, offset <= length else { throw Failure.invalidRange }
      guard offset < length else { return nil }
      let base = offset
      let count = Int(min(Int64(CloudArrivalBundle.maximumFileSliceBytes), length - base))
      offset += Int64(count)
      let source = read
      return .init(offset: base, length: count, read: { position, maximum in
        guard position >= 0, position <= Int64(count), maximum >= 0 else { throw Failure.invalidRange }
        let wanted = min(min(maximum, Paths.bufferBytes), Int(Int64(count) - position))
        let bytes = try source(base + position, wanted)
        guard bytes.count <= wanted else { throw Failure.invalidRange }
        return bytes
      })
    }
  }

  /// Account-bound bulk receive cache, separate from provider homes. Writes must be durable before
  /// returning. `fetch` is the shared receiver's authenticated/decrypted slice read, not a new HTTP path.
  public struct ReceivePorts: Sendable {
    public let read: @Sendable (Int64, Int) throws -> Data
    public let write: @Sendable (Int64, Data) throws -> Void
    public let fetch: @Sendable (Range) async throws -> Data
    public let retainOriginal: (@Sendable (Record) async throws -> Void)?
    /// Abandon/drain only this receive handle, including failed verification and cancellation.
    public let release: @Sendable () async -> Void
    public let didPlace: @Sendable (Record) async throws -> Void
    public init(read: @escaping @Sendable (Int64, Int) throws -> Data,
                write: @escaping @Sendable (Int64, Data) throws -> Void,
                fetch: @escaping @Sendable (Range) async throws -> Data,
                retainOriginal: (@Sendable (Record) async throws -> Void)? = nil,
                release: @escaping @Sendable () async -> Void = {},
                didPlace: @escaping @Sendable (Record) async throws -> Void = { _ in }) {
      self.didPlace = didPlace
      self.retainOriginal = retainOriginal
      self.release = release
      self.read = read
      self.write = write
      self.fetch = fetch
    }
  }
  /// The common receiver's current-version manifest check cannot describe an immutable reused
  /// prefix (CloudArrivalReceiver.receive). L2g routes chats here, leaving that owner's code alone.
  /// Provenance in each signed Range binds the original manifest version AND logical file offset.
  /// Service-authenticated author keys, descriptor verification, GCM, tickets and slots are reused.
  public static func download(record: Record, range: Range, subject: String,
                              parts: any ArrivalReceivePartPort, unlock: any ArrivalUnlockPort) async throws -> Data {
    try record.validate()
    guard record.ranges.contains(range) else { throw Failure.invalidRange }
    let metadata = try await parts.descriptor(bundleId: range.slice.bundleId)
    try metadata.validate()
    let descriptor = metadata.descriptor
    guard descriptor.bundleId == range.slice.bundleId, descriptor.kind == "chats", descriptor.projectId == record.projectId,
          descriptor.storageClass == .brain, descriptor.format == CloudArrivalWire.bundleFormat,
          descriptor.parts.count == 1, range.slice.partNumber == 1 else { throw Failure.invalidRange }
    try CloudArrivalBundle.verifyDescriptor(descriptor, subject: subject, authorKey: metadata.authorSignPublicJwk)
    let key = try await unlock.rootKey(storageClass: .brain, keyEpoch: descriptor.keyEpoch)
    let sealed = try await parts.download(descriptor: descriptor, partNumber: range.slice.partNumber)
    let opened = try CloudArrivalBundle.open(sealed, descriptor: descriptor, subject: subject,
      rootKey: key, authorKey: metadata.authorSignPublicJwk)
    guard opened.manifest.contains(where: { manifest in
      manifest.entryId == record.recordId && manifest.versionId == range.sourceVersionId && manifest.fileOffset.value == range.offset &&
        manifest.partOffset == range.slice.offset && manifest.length == range.slice.length && manifest.sha256 == range.sha256
    }), range.slice.offset.value <= Int64(opened.payload.count),
      range.slice.length.value <= Int64(opened.payload.count) - range.slice.offset.value else { throw Failure.invalidRange }
    let start = Int(range.slice.offset.value)
    let bytes = opened.payload.subdata(in: start..<start + range.length)
    guard CloudSyncBytes.hash(bytes) == range.sha256 else { throw Failure.invalidRange }
    return bytes
  }
  public static func receivePorts(record: Record, subject: String, parts: any ArrivalReceivePartPort,
                                  unlock: any ArrivalUnlockPort,
                                  read: @escaping @Sendable (Int64, Int) throws -> Data,
                                  write: @escaping @Sendable (Int64, Data) throws -> Void) -> ReceivePorts {
    .init(read: read, write: write, fetch: { range in
      try await download(record: record, range: range, subject: subject, parts: parts, unlock: unlock)
    })
  }

  public struct ReceiveResult: Sendable {
    public let verified: Bool
    public let retryParts: Set<ArrivalPartIdentity>
  }
  public static func receive(_ record: Record, ports: ReceivePorts) async throws -> ReceiveResult {
    do {
      let result = try await receiveRaw(record, ports: ports)
      await ports.release()
      return result
    } catch {
      await ports.release()
      throw error
    }
  }
  private static func receiveRaw(_ record: Record, ports: ReceivePorts) async throws -> ReceiveResult {
    try record.validate()
    var retry = Set<ArrivalPartIdentity>()
    for range in record.ranges {
      try Task.checkCancellation()
      let offset = range.offset
      // An unreadable/partial cached range is fetched again, never reported as arrived.
      let cached: Paths.Digest?
      do {
        cached = try Paths.digest(length: Int64(range.length), read: { position, count in try ports.read(offset + position, count) })
      } catch is CancellationError { throw CancellationError() }
      catch { cached = nil }
      if cached?.sha256 == range.sha256 { continue }
      do {
        let bytes = try await ports.fetch(range)
        guard bytes.count == range.length, CloudSyncBytes.hash(bytes) == range.sha256 else { throw Failure.invalidRange }
        try Task.checkCancellation()
        try ports.write(range.offset, bytes)
        let checked = try Paths.digest(length: Int64(range.length), read: { position, count in try ports.read(offset + position, count) })
        guard checked.sha256 == range.sha256 else { throw Failure.ownerVerification }
      } catch is CancellationError { throw CancellationError() }
      catch { retry.insert(.init(bundleId: range.slice.bundleId, partNumber: range.slice.partNumber)) }
    }
    guard retry.isEmpty else { return .init(verified: false, retryParts: retry) }
    guard try Paths.digest(length: record.byteLength, read: ports.read).sha256 == record.rawSha256,
          try ports.read(record.byteLength, 1).isEmpty else { throw Failure.ownerVerification }
    return .init(verified: true, retryParts: [])
  }

  public struct Target: Sendable {
    public let home: PortablePath
    /// A private native provider home for this incoming head when it diverges from local work.
    public let branchHome: PortablePath
    /// Latest coherent raw fingerprint of the native file. Nil means proven absent, never unreadable.
    /// branchHome is dedicated to this head; revision covers both candidate destinations and their marks.
    public let localHead: Record?
    /// Covers the provider file, raw head AND local mark; the native owner CASes it under its edit lease.
    public let revision: String
    public init(home: PortablePath, branchHome: PortablePath, localHead: Record?, revision: String) {
      self.home = home
      self.branchHome = branchHome
      self.localHead = localHead
      self.revision = revision
    }
  }
  public struct Placement: Sendable {
    public let record: Record
    public let entry: ArrivalEntry
    public let destination: PortablePath
    public let home: PortablePath
    public let expectedRevision: String
    public let branched: Bool
    public let projection: Projection
    public let raw: ReceivePorts
  }
  public struct ReadBack: Sendable {
    public let normalizedSha256: String
    public let resumeFound: Bool
    public init(normalizedSha256: String, resumeFound: Bool) {
      self.normalizedSha256 = normalizedSha256
      self.resumeFound = resumeFound
    }
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let disposition: @Sendable (Record) async throws -> ArrivalLocalDisposition
    public let target: @Sendable (Record) async throws -> Target
    public let raw: @Sendable (Record) async throws -> ReceivePorts
    /// Retain the original in the existing account archive/version keeper before any native placement.
    /// Keep all divergent heads. Current raw histories have no age cutoff; Bin is not a source here.
    public let retain: @Sendable (Record) async throws -> Void
    /// Hold the native provider edit lease, CAS expectedRevision against BOTH destinations/marks,
    /// reject an active/unreadable target, and persist the native home + conversation links. Use the
    /// existing atomic placement owner (0700 parents, 0600 file, fsync/rename/read-back); never start a turn.
    public let commit: @Sendable (Placement) async throws -> Void
    public let readBack: @Sendable (Placement) async throws -> ReadBack
    public init(paths: BackendArrivalPaths,
                disposition: @escaping @Sendable (Record) async throws -> ArrivalLocalDisposition,
                target: @escaping @Sendable (Record) async throws -> Target,
                raw: @escaping @Sendable (Record) async throws -> ReceivePorts,
                retain: @escaping @Sendable (Record) async throws -> Void,
                commit: @escaping @Sendable (Placement) async throws -> Void,
                readBack: @escaping @Sendable (Placement) async throws -> ReadBack) {
      self.paths = paths
      self.disposition = disposition
      self.target = target
      self.raw = raw
      self.retain = retain
      self.commit = commit
      self.readBack = readBack
    }
  }
  public enum PlaceResult: Sendable {
    case verified(destination: PortablePath, branched: Bool)
    case intentionallyAbsent(ArrivalLocalDisposition)
    case retry(Set<ArrivalPartIdentity>)
  }
  public static func place(_ record: Record, ports: PlacePorts) async throws -> PlaceResult {
    try record.validate()
    let disposition = try await ports.disposition(record)
    guard disposition == .required else { return .intentionallyAbsent(disposition) }
    let raw = try await ports.raw(record)
    do {
      let result = try await placeReceived(record, ports: ports, raw: raw)
      await raw.release()
      return result
    } catch {
      await raw.release()
      throw error
    }
  }
  private static func placeReceived(_ record: Record, ports: PlacePorts, raw: ReceivePorts) async throws -> PlaceResult {
    let received = try await receiveRaw(record, ports: raw)
    guard received.verified else { return .retry(received.retryParts) }
    try await raw.retainOriginal?(record)
    try await ports.retain(record)
    try Task.checkCancellation()
    let target = try await ports.target(record)
    var branched = false
    if let local = target.localHead {
      try local.validate()
      guard local.recordId == record.recordId, local.homeId == record.homeId, local.provider == record.provider else { throw Failure.ownerConflict }
      // Compare RAW prefixes; provider path projection changes byte counts and is not append proof.
      if local.byteLength > record.byteLength { branched = true }
      else { branched = try Paths.digest(length: local.byteLength, read: raw.read).sha256 != local.rawSha256 }
    }
    guard !target.revision.isEmpty else { throw Failure.ownerConflict }
    if branched {
      guard target.branchHome != target.home,
            try ports.paths.project(target.branchHome) != ports.paths.project(target.home) else { throw Failure.ownerConflict }
    }
    let home = branched ? target.branchHome : target.home
    let destination = try Paths.destination(provider: record.provider, format: record.sourceFormat,
      layout: record.layout, conversationId: record.conversationId, workingDirectory: record.workingDirectory,
      home: home, paths: ports.paths)
    let entry = try record.entry(destination: destination)
    let projection = Projection(record: record, home: home, destination: destination, paths: ports.paths)
    let plan = Placement(record: record, entry: entry, destination: destination, home: home,
      expectedRevision: target.revision, branched: branched, projection: projection, raw: raw)
    // The real native writer still rechecks marks, expected head and authority under its edit lease.
    try Task.checkCancellation()
    try await ports.commit(plan)
    let checked = try await ports.readBack(plan)
    guard checked.normalizedSha256 == record.normalizedSha256,
          !Paths.requiresResumeLookup(record.sourceFormat) || checked.resumeFound else { throw Failure.ownerVerification }
    try await raw.didPlace(record)
    return .verified(destination: destination, branched: branched)
  }

  /// Directly usable by the already-proven receiver/atomic placement owner. No new disk writer.
  public struct Projection: ArrivalPlacementProjectionPort, Sendable {
    public let record: Record
    public let home: PortablePath
    public let destinationPath: PortablePath
    public let paths: BackendArrivalPaths
    public init(record: Record, home: PortablePath, destination: PortablePath, paths: BackendArrivalPaths) {
      self.record = record
      self.home = home
      destinationPath = destination
      self.paths = paths
    }
    private func check(_ entry: ArrivalEntry) throws {
      guard entry == (try record.entry(destination: destinationPath)) else { throw Failure.invalidRecord }
    }
    public func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination {
      try check(entry)
      guard destinationPath.anchor == home.anchor, destinationPath.projectId == home.projectId,
            destinationPath.rootId == home.rootId, destinationPath.segments.starts(with: home.segments) else { throw Failure.invalidRecord }
      return .init(root: URL(fileURLWithPath: try paths.project(home)),
        segments: Array(destinationPath.segments.dropFirst(home.segments.count)), mode: 0o600)
    }
    public func project(entry: ArrivalEntry, original: Read, write: Write) throws {
      try check(entry)
      var offset: Int64 = 0
      try Paths.rewrite(format: record.sourceFormat, conversationId: record.conversationId,
        map: record.pathMap, paths: paths, providerHome: try paths.project(home), read: original, write: { bytes in
          try write(offset, bytes)
          offset += Int64(bytes.count)
        })
    }
    public func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String {
      try check(entry)
      return try Paths.rewrite(format: record.sourceFormat, conversationId: record.conversationId,
        map: record.pathMap, paths: paths, normalized: true, read: read, write: { _ in }).sha256
    }
  }

  /// Use a CloudArrivalPlacement constructed with plan.projection and the provider's existing
  /// revision/lease owner. This stages original bytes and lets the proven owner do fsync/atomic rename,
  /// normalized read-back and crash recovery. It does not start a session or touch a provider config.
  public static func atomicPlace(_ plan: Placement, using placement: CloudArrivalPlacement) async throws -> ArrivalPlacementReceipt {
    try await placement.stage(entry: plan.entry)
    var offset: Int64 = 0
    while offset < plan.record.byteLength {
      try Task.checkCancellation()
      let count = Int(min(Int64(Paths.bufferBytes), plan.record.byteLength - offset))
      let bytes = try plan.raw.read(offset, count)
      guard bytes.count == count else { throw Failure.ownerVerification }
      try await placement.write(entry: plan.entry, offset: .init(offset), bytes: bytes)
      offset += Int64(count)
    }
    return try await placement.verifyAndCommit(entry: plan.entry)
  }

  /// Existing conversation adapter remains the authority for legacy prepared imports. No pending-own
  /// export is reused as an exhaustive cut; a failed verification never becomes an Arrival receipt.
  public static func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin,
                                   adapter: BackendCloudConversationAdapter) async throws -> CloudImportReceipt {
    let receipt = try await adapter.applyPrepared(prepared, origin: origin)
    guard try await adapter.verify(receipt).verified else { throw Failure.ownerVerification }
    return receipt
  }

  /// Ordinary catalog/tool reads accept active entries only. Bin reconstruction stays with the
  /// existing manual owner; a removal must never lose its marker and become a placeable chat.
  public static func decode(_ entry: ArrivalEntry) throws -> Record {
    guard entry.removed == nil else { throw Failure.invalidRecord }
    return try decodeRecord(entry)
  }
  private static func decodeRecord(_ entry: ArrivalEntry) throws -> Record {
    try entry.validate()
    guard entry.kind == "chats", entry.payloadType == "provider-chat-2" else { throw Failure.invalidRecord }
    let record = try CloudWire.decode(Record.self, from: CloudWire.canonical(entry.payload), maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard entry == (try record.entry(destination: entry.path, removed: entry.removed)) else { throw Failure.invalidRecord }
    return record
  }

  public struct RemovalPorts: Sendable {
    /// Bind to the existing manual grouped Bin/version owner. Persist intent + keeper before applying
    /// Cloud (keep local/Only here) or Everywhere. No Bin list/open/restore API is exported by this kind.
    public let apply: @Sendable (Record, CloudDeleteIntent, Int64) async throws -> Void
    public init(apply: @escaping @Sendable (Record, CloudDeleteIntent, Int64) async throws -> Void) { self.apply = apply }
  }
  public static func remove(_ entry: ArrivalEntry, committedAt: Int64, ports: RemovalPorts) async throws {
    try entry.validate()
    guard entry.kind == "chats", entry.payloadType == "provider-chat-2", let removal = entry.removed,
          let scope = removal.scope.flatMap(CloudDeleteScope.init(rawValue:)),
          let by = CloudDeleteBy(rawValue: removal.by), let mac = removal.mac, let group = removal.group,
          let place = removal.place?.raw.string, committedAt >= 0,
          committedAt <= Int64.max - CloudBinGroup.retentionMilliseconds else { throw Failure.invalidRecord }
    let record = try decodeRecord(entry)
    let intent = CloudDeleteIntent(place: place, scope: scope, by: by, mac: mac, session: removal.session,
      agent: removal.agent, at: removal.at, group: group)
    try await ports.apply(record, intent, committedAt + CloudBinGroup.retentionMilliseconds)
  }

  private static func admit(_ source: Source) throws {
    for id in [source.recordId, source.sourceId, source.homeId, source.profileId] { try CloudArrivalWire.stableId(id) }
    try source.workingDirectory.validate()
    guard Paths.safeConversation(source.conversationId), CloudConversationEnumerator.safeRelative(source.layout),
          source.file.root.provider == source.provider else { throw Failure.invalidRecord }
    let root = source.file.root
    let allowed: Bool
    if let single = root.singleFile {
      let names = source.provider == .claude ? ["history.jsonl"] : source.provider == .codex ? ["history.jsonl", "session_index.jsonl"] : []
      allowed = names.contains(single) && source.file.relativePath == single
    } else {
      switch source.provider {
      case .claude: allowed = root.relativePrefix == "projects"
      case .codex: allowed = ["sessions", "archived_sessions"].contains(root.relativePrefix)
      case .gemini: allowed = [".gemini/tmp", ".cache/.gemini/tmp"].contains(root.relativePrefix)
      }
    }
    let compatible: Bool
    switch source.provider {
    case .claude: compatible = [.claudeJSONL, .claudeHistoryJSONL, .claudeIndexJSON, .opaque].contains(source.format)
    case .codex: compatible = [.codexJSONL, .codexIndexJSONL, .opaque].contains(source.format)
    case .gemini: compatible = [.geminiJSON, .geminiJSONL, .opaque].contains(source.format)
    }
    guard allowed && compatible else { throw Failure.invalidRecord }
  }

  /// Open only an explicitly inventoried file. The descriptor survives a rename; the final stamp
  /// check refuses concurrent writes and inode replacement, without stopping a live provider.
  public static func open(_ source: Source) throws -> Raw {
    let file = try File(source.file)
    return .init(length: source.file.bytes, read: { try file.read($0, $1) },
      unchanged: { try file.unchanged() }, close: { file.close() })
  }
  private final class File: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    let source: CloudConversationFile
    init(_ source: CloudConversationFile) throws {
      let opened = try CloudConversationFileAccess.open(root: source.root.directory, relativePath: source.relativePath)
      self.source = source
      do {
        guard try CloudConversationFileAccess.stamp(opened) == source.stamp else { throw Failure.changedSource }
      } catch {
        Darwin.close(opened)
        throw error
      }
      descriptor = opened
    }
    deinit { close() }
    func close() {
      lock.lock()
      defer { lock.unlock() }
      if let descriptor { Darwin.close(descriptor) }
      descriptor = nil
    }
    func read(_ offset: Int64, _ count: Int) throws -> Data {
      lock.lock()
      defer { lock.unlock() }
      guard let descriptor else { throw CancellationError() }
      try Task.checkCancellation()
      guard offset >= 0, offset <= source.bytes, count >= 0 else { throw Failure.invalidRange }
      return try CloudConversationFileAccess.read(descriptor, at: offset,
        count: Int(min(Int64(min(count, Paths.bufferBytes)), source.bytes - offset)))
    }
    func unchanged() throws -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard let descriptor else { throw CancellationError() }
      try Task.checkCancellation()
      guard try CloudConversationFileAccess.stamp(descriptor) == source.stamp else { return false }
      let current = try CloudConversationFileAccess.open(root: source.root.directory, relativePath: source.relativePath)
      defer { Darwin.close(current) }
      return try CloudConversationFileAccess.stamp(current) == source.stamp
    }
  }
}

// Byte counters use the common decimal-string codec; an 18 GB history never crosses a Double.
extension BackendArrivalChats.Range {
  private enum CodingKeys: String, CodingKey { case offset, length, sha256, slice, sourceVersionId }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let length = try c.decode(ArrivalCounter.self, forKey: .length).value
    guard length > 0, length <= Int64(CloudArrivalBundle.maximumFileSliceBytes) else { throw BackendArrivalChats.Failure.invalidRange }
    self.init(offset: try c.decode(ArrivalCounter.self, forKey: .offset).value, length: Int(length),
      sha256: try c.decode(String.self, forKey: .sha256), slice: try c.decode(ArrivalSlice.self, forKey: .slice),
      sourceVersionId: try c.decode(String.self, forKey: .sourceVersionId))
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(ArrivalCounter(offset), forKey: .offset)
    try c.encode(ArrivalCounter(Int64(length)), forKey: .length)
    try c.encode(sha256, forKey: .sha256)
    try c.encode(slice, forKey: .slice)
    try c.encode(sourceVersionId, forKey: .sourceVersionId)
  }
}

extension BackendArrivalChats.Record {
  private enum CodingKeys: String, CodingKey {
    case recordId, sourceId, homeId, provider, profileId, profileIds, conversationId, name, projectId, workingDirectory
    case sourceFormat, layout, byteLength, rawSha256, normalizedSha256, prefixHash, appendOffset, links, pathMap, ranges
    case versionId, parents, originDeviceId, modifiedAt, keyEpoch, original
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(recordId: try c.decode(String.self, forKey: .recordId),
      sourceId: try c.decode(String.self, forKey: .sourceId), homeId: try c.decode(String.self, forKey: .homeId),
      provider: try c.decode(CloudConversationProvider.self, forKey: .provider),
      profileId: try c.decode(String.self, forKey: .profileId), profileIds: try c.decode([String].self, forKey: .profileIds),
      conversationId: try c.decode(String.self, forKey: .conversationId), name: try c.decode(String.self, forKey: .name), projectId: try c.decodeIfPresent(String.self, forKey: .projectId),
      workingDirectory: try c.decode(PortablePath.self, forKey: .workingDirectory),
      sourceFormat: try c.decode(BackendArrivalChatPaths.Format.self, forKey: .sourceFormat),
      layout: try c.decode(String.self, forKey: .layout), byteLength: try c.decode(ArrivalCounter.self, forKey: .byteLength).value,
      rawSha256: try c.decode(String.self, forKey: .rawSha256), normalizedSha256: try c.decode(String.self, forKey: .normalizedSha256),
      prefixHash: try c.decode(String.self, forKey: .prefixHash), appendOffset: try c.decode(ArrivalCounter.self, forKey: .appendOffset).value,
      links: try c.decode([String].self, forKey: .links), pathMap: try c.decode([String: PortablePath].self, forKey: .pathMap),
      ranges: try c.decode([BackendArrivalChats.Range].self, forKey: .ranges),
      versionId: try c.decode(String.self, forKey: .versionId), parents: try c.decode([String].self, forKey: .parents),
      originDeviceId: try c.decode(String.self, forKey: .originDeviceId), modifiedAt: try c.decode(Int64.self, forKey: .modifiedAt),
      keyEpoch: try c.decode(Int.self, forKey: .keyEpoch),
      original: try c.decodeIfPresent(BackendArrivalChats.Original.self, forKey: .original))
    try validate()
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(recordId, forKey: .recordId)
    try c.encode(sourceId, forKey: .sourceId)
    try c.encode(homeId, forKey: .homeId)
    try c.encode(provider, forKey: .provider)
    try c.encode(profileId, forKey: .profileId)
    try c.encode(profileIds, forKey: .profileIds)
    try c.encode(conversationId, forKey: .conversationId)
    try c.encode(name, forKey: .name)
    try c.encodeIfPresent(projectId, forKey: .projectId)
    try c.encode(workingDirectory, forKey: .workingDirectory)
    try c.encode(sourceFormat, forKey: .sourceFormat)
    try c.encode(layout, forKey: .layout)
    try c.encode(ArrivalCounter(byteLength), forKey: .byteLength)
    try c.encode(rawSha256, forKey: .rawSha256)
    try c.encode(normalizedSha256, forKey: .normalizedSha256)
    try c.encode(prefixHash, forKey: .prefixHash)
    try c.encode(ArrivalCounter(appendOffset), forKey: .appendOffset)
    try c.encode(links, forKey: .links)
    try c.encode(pathMap, forKey: .pathMap)
    try c.encode(ranges, forKey: .ranges)
    try c.encode(versionId, forKey: .versionId)
    try c.encode(parents, forKey: .parents)
    try c.encode(originDeviceId, forKey: .originDeviceId)
    try c.encode(modifiedAt, forKey: .modifiedAt)
    try c.encode(keyEpoch, forKey: .keyEpoch)
    try c.encodeIfPresent(original, forKey: .original)
  }
}

extension BackendArrivalChats {
  /// G81 supplies G18's native placement and the retained archive's observation/evidence cuts.
  /// This factory never attaches another content owner or constructs another receive cache.
  public static func bind(_ context: BackendArrivalComposition.AttachmentContext,
    paths: BackendArrivalPaths, authority: BackendArrivalW4AI.Authority,
    archive: BackendCloudConversationArchive, secrets: BackendArrivalB3SecretAccess,
    deleteOwner: BackendCloudChatsDeleteOwner, placement: PlacePorts,
    expectedSourceIds: Set<String>,
    evidence: @escaping @Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact],
    observe: @escaping @Sendable () async throws -> BackendArrivalW4AI.Observation) async throws -> Adapter {
    try admit(enabled: context.capabilities.enabled, storageEntitled: context.capabilities.storageEntitled,
      subject: context.subject, lifetime: context.lifetime, authority: authority)
    try await context.check()
    try await authority.check()
    guard authority.subject == context.subject, authority.lifetime === context.lifetime else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    let content = try await context.engine.arrivalContent()
    let stage = try await context.engine.arrivalReceiveStage()
    let keeper = try await deleteOwner.arrivalRawKeeper(content: content, lifetime: context.lifetime)
    let capture = try await archive.arrivalCapture(paths: paths, secrets: secrets,
      content: content, authority: authority)
    try await context.check()
    try await authority.check()
    return Adapter(authority: authority, capture: capture, placement: placement,
      expectedSourceIds: expectedSourceIds, evidence: evidence, observe: observe,
      retain: { record, raw in
        let entry = try record.entry()
        let original = try await content.retain(entry: entry, read: { offset, count in
          try authority.checkSynchronous()
          return try raw.read(offset, count)
        })
        guard original.rawBytes == record.byteLength, original.rawSha256 == record.rawSha256,
          original.storageClass == .brain, original.keyEpoch == record.keyEpoch,
          try raw.unchanged() else { throw Failure.ownerVerification }
        try await keeper.retainOriginal(entry, original: original)
        return original
      }, register: { entry, original in
        try await content.registerAuthored(entry: entry, original: original)
      }, manual: { try await keeper.manualAccess() }, keeper: keeper, receiveStage: stage)
  }

  static func admit(enabled: Bool, storageEntitled: Bool, subject: String,
    lifetime: CloudArrivalWriteLifetime, authority: BackendArrivalW4AI.Authority) throws {
    guard enabled, storageEntitled else { throw ArrivalFailure.unavailable }
    guard authority.subject == subject, authority.lifetime === lifetime else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    try authority.checkSynchronous()
  }

  /// Only adapter operations and handles live here. Originals, marks, revisions, receipts and
  /// native edit reservations remain in G05/G17/G18/G21. S8 receives these same compatible ports.
  public actor Adapter {
    private struct Work: Sendable {
      let cancel: @Sendable () -> Void
      let drain: @Sendable () async -> Void
    }
    private let authority: BackendArrivalW4AI.Authority
    private let captureOwner: CapturePorts
    private let placementOwner: PlacePorts
    private let expectedSourceIds: Set<String>
    private let evidenceOwner: @Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact]
    private let observationOwner: @Sendable () async throws -> BackendArrivalW4AI.Observation
    private let retain: @Sendable (Record, Raw) async throws -> ArrivalPinnedRangeStage.Original
    private let register: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    private let manualOwner: @Sendable () async throws -> BackendArrivalComposition.ManualAccess
    private let rawKeeper: (any BackendArrivalRawChatKeeping)?
    /// Retained G73 stage for the native assembly; never drained account-wide by this adapter.
    public let receiveStage: ArrivalPinnedRangeStage?
    private nonisolated let pins = Pins()
    private var work: [UUID: Work] = [:]
    private var receives: [UUID: @Sendable () async -> Void] = [:]
    private var observation: BackendArrivalW4AI.Observation?
    private var subscribing = false
    private var stopped = false
    private var stopping: Task<Void, Never>?

    // Injection exercises actual port behavior without promoting a synthetic owner to production.
    init(authority: BackendArrivalW4AI.Authority, capture: CapturePorts, placement: PlacePorts,
      expectedSourceIds: Set<String>,
      evidence: @escaping @Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact],
      observe: @escaping @Sendable () async throws -> BackendArrivalW4AI.Observation,
      retain: @escaping @Sendable (Record, Raw) async throws -> ArrivalPinnedRangeStage.Original,
      register: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void,
      manual: @escaping @Sendable () async throws -> BackendArrivalComposition.ManualAccess,
      keeper: (any BackendArrivalRawChatKeeping)? = nil, receiveStage: ArrivalPinnedRangeStage? = nil) {
      self.authority = authority
      captureOwner = capture
      placementOwner = placement
      self.expectedSourceIds = expectedSourceIds
      evidenceOwner = evidence
      observationOwner = observe
      self.retain = retain
      self.register = register
      manualOwner = manual
      rawKeeper = keeper
      self.receiveStage = receiveStage
    }

    private func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
      guard !stopped else { throw CancellationError() }
      try Task.checkCancellation()
      let authority = authority
      let task = Task { try await authority.call(operation) }
      let id = UUID()
      work[id] = .init(cancel: { task.cancel() }, drain: { _ = await task.result })
      defer { work.removeValue(forKey: id) }
      let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      guard !stopped else { throw CancellationError() }
      return value
    }

    public func ports() throws -> (capture: CapturePorts, placement: PlacePorts) {
      guard !stopped else { throw CancellationError() }
      let capture = captureOwner, placement = placementOwner, authority = authority, pins = pins
      return (.init(paths: capture.paths, inventory: { try await self.inventory() },
        disposition: { id in try await self.run { try await capture.disposition(id) } },
        open: { source in
          try authority.checkSynchronous()
          guard source.original != nil else { throw BackendArrivalB6Unavailable.originalRevision }
          return try pins.insert(capture.open(source), authority: authority, retain: { record, raw in
            _ = try await self.run { try await self.retain(record, raw) }
          })
        }, store: { source, version, raw, offset, length, hash in
          try await self.run { try await capture.store(source, version, raw, offset, length, hash) }
        }), .init(paths: placement.paths,
          disposition: { record in try await self.run { try await placement.disposition(record) } },
          target: { record in try await self.run { try await placement.target(record) } },
          raw: { record in try await self.openReceive(record) },
          retain: { record in try await self.run { try await placement.retain(record) } },
          commit: { plan in try await self.run { try await placement.commit(plan) } },
          readBack: { plan in try await self.run { try await placement.readBack(plan) } }))
    }

    private func inventory() async throws -> Inventory {
      let capture = captureOwner, evidence = evidenceOwner, expected = expectedSourceIds
      return try await run {
        let cut = try await capture.inventory()
        let facts = try await evidence()
        try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expected)
        guard facts.allSatisfy({ $0.kind == "chats" }),
          cut.sources.allSatisfy({ expected.contains($0.sourceId) }) else { throw Failure.incompleteInventory }
        let complete = facts.allSatisfy {
          if case .complete = $0.coverage { return true }
          return false
        }
        return Inventory(sources: cut.sources, complete: cut.complete && complete)
      }
    }

    /// Acquisitions carry an idempotent release into the work table BEFORE their first await.
    /// Stop drains a late result as well as an already registered subscription/stage.
    private func acquire<T: Sendable>(
      _ operation: @escaping @Sendable () async throws -> T,
      release: @escaping @Sendable (T) async -> Void) async throws -> (T, Release) {
      guard !stopped else { throw CancellationError() }
      let authority = authority
      let task = Task {
        try await authority.check()
        let value = try await operation()
        let cleanup = Release { await release(value) }
        do { try await authority.check() }
        catch { await cleanup.close(); throw error }
        return (value, cleanup)
      }
      let id = UUID()
      work[id] = .init(cancel: { task.cancel() }, drain: {
        if case .success(let pair) = await task.result { await pair.1.close() }
      })
      defer { work.removeValue(forKey: id) }
      let pair = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      guard !stopped else { await pair.1.close(); throw CancellationError() }
      return pair
    }

    private func openReceive(_ record: Record) async throws -> ReceivePorts {
      let owner = placementOwner
      let (raw, cleanup) = try await acquire({ try await owner.raw(record) }, release: { await $0.release() })
      let id = UUID()
      let handle = CloudArrivalWriteLifetime()
      let retained = RetainedOriginal()
      receives[id] = { handle.invalidate(); await cleanup.close() }
      let pin: Raw
      do {
        pin = try pins.insert(.init(length: record.byteLength, read: raw.read, unchanged: {
          try Paths.digest(length: record.byteLength, read: raw.read).sha256 == record.rawSha256 &&
            raw.read(record.byteLength, 1).isEmpty
        }),
          authority: authority, retain: { record, pin in
            let original = try await self.run { try await self.retain(record, pin) }
            await retained.store(record, original: original)
          })
      } catch {
        await releaseReceive(id)
        throw error
      }
      let authority = authority
      return .init(read: pin.read, write: { offset, bytes in
        try handle.withMutation { try authority.withMutation { try raw.write(offset, bytes) } }
      }, fetch: { range in try await self.run { try await raw.fetch(range) } },
        retainOriginal: { record in
          try await self.run { try await raw.retainOriginal?(record) }
          try await pin.retainOriginal?(record)
        }, release: {
          pin.close()
          await self.releaseReceive(id)
        }, didPlace: { record in
          try await self.run { try await raw.didPlace(record) }
          let original = try await retained.original(for: record)
          try await self.run { try await self.register(record.entry(), original) }
        })
    }

    private func releaseReceive(_ id: UUID) async {
      let release = receives.removeValue(forKey: id)
      await release?()
    }

    public func arrivalEvidence() async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      let evidence = evidenceOwner, expected = expectedSourceIds
      return try await run {
        let facts = try await evidence()
        try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expected)
        guard facts.allSatisfy({ $0.kind == "chats" }) else { throw Failure.incompleteInventory }
        return facts
      }
    }

    public func observe() async throws -> BackendArrivalW4AI.Observation {
      guard !stopped, observation == nil, !subscribing else { throw ArrivalFailure.unavailable }
      subscribing = true
      defer { subscribing = false }
      let owner = observationOwner
      let (made, cleanup) = try await acquire({ try await owner() }, release: { await $0.cancel() })
      observation = .init(events: made.events, cancel: { await cleanup.close() })
      return .init(events: made.events, cancel: { await self.stop() })
    }

    /// W8 receives the very same G21 writer/routing owner. No Bin route is added to a tool.
    public func deletionOwner() throws -> any BackendArrivalRawChatKeeping {
      try authority.checkSynchronous()
      guard !stopped, let rawKeeper else { throw ArrivalFailure.unavailable }
      return rawKeeper
    }

    public func manualAccess(allowBin: Bool) async throws -> BackendArrivalComposition.ManualAccess {
      guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
      let read = manualOwner
      let manual = try await run { try await read() }
      return .init(owners: { try await self.run { try await manual.owners() } },
        contents: { try await self.run { try await manual.contents() } },
        open: { id, version in try await self.run { try await manual.open(id, version) } },
        useVersion: { id, version in try await self.run { try await manual.useVersion(id, version) } })
    }

    public func stop() async {
      if let stopping { await stopping.value; return }
      stopped = true
      let actions = Array(work.values)
      for action in actions { action.cancel() }
      authority.stop()
      pins.close()
      let observation = observation
      self.observation = nil
      let releases = Array(receives.values)
      receives.removeAll()
      let task = Task {
        await observation?.cancel()
        for action in actions { await action.drain() }
        for release in releases { await release() }
      }
      stopping = task
      await task.value
    }
  }

  private actor RetainedOriginal {
    private var retained: (Record, ArrivalPinnedRangeStage.Original)?
    func store(_ record: Record, original: ArrivalPinnedRangeStage.Original) { retained = (record, original) }
    func original(for record: Record) throws -> ArrivalPinnedRangeStage.Original {
      guard let retained, retained.0 == record else { throw Failure.ownerVerification }
      return retained.1
    }
  }

  private actor Release {
    private var operation: (@Sendable () async -> Void)?
    private var closing: Task<Void, Never>?
    init(_ operation: @escaping @Sendable () async -> Void) { self.operation = operation }
    func close() async {
      if let closing { await closing.value; return }
      guard let operation else { return }
      self.operation = nil
      let task = Task { await operation() }
      closing = task
      await task.value
    }
  }

  /// A descriptor lifecycle lock, not a second native edit lease. Closing waits for an in-progress
  /// bounded read; after close even an escaped stream cannot read a recycled descriptor.
  private final class Pin: @unchecked Sendable {
    private let lock = NSLock()
    private var raw: Raw?
    private let authority: BackendArrivalW4AI.Authority
    init(_ raw: Raw, authority: BackendArrivalW4AI.Authority) { self.raw = raw; self.authority = authority }
    func read(_ offset: Int64, _ count: Int) throws -> Data {
      // Native commits already hold authority before borrowing a pin. Use that same order.
      try authority.withMutation {
        lock.lock()
        defer { lock.unlock() }
        guard let raw, offset >= 0, count >= 0, offset <= raw.length else { throw Failure.invalidRange }
        let wanted = Int(min(Int64(min(count, Paths.bufferBytes)), raw.length - offset))
        let bytes = try raw.read(offset, wanted)
        guard bytes.count <= wanted else { throw Failure.invalidRange }
        return bytes
      }
    }
    func unchanged() throws -> Bool {
      try authority.withMutation {
        lock.lock()
        defer { lock.unlock() }
        guard let raw else { throw CancellationError() }
        return try raw.unchanged()
      }
    }
    func close() {
      lock.lock()
      let value = raw
      raw = nil
      lock.unlock()
      value?.close()
    }
  }
  private final class Pins: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var pins: [UUID: Pin] = [:]
    func insert(_ raw: Raw, authority: BackendArrivalW4AI.Authority,
      retain: @escaping @Sendable (Record, Raw) async throws -> Void) throws -> Raw {
      let pin = Pin(raw, authority: authority), id = UUID()
      lock.lock()
      let allowed = !stopped
      if allowed { pins[id] = pin }
      lock.unlock()
      guard allowed else { pin.close(); throw CancellationError() }
      let wrapped = Raw(length: raw.length, read: pin.read, unchanged: pin.unchanged,
        close: { self.remove(id) })
      return .init(length: wrapped.length, read: wrapped.read, unchanged: wrapped.unchanged,
        close: wrapped.close, retainOriginal: { record in
          try await raw.retainOriginal?(record)
          try await retain(record, wrapped)
        })
    }
    private func remove(_ id: UUID) {
      lock.lock()
      let pin = pins.removeValue(forKey: id)
      lock.unlock()
      pin?.close()
    }
    func close() {
      lock.lock()
      stopped = true
      let values = Array(pins.values)
      pins.removeAll()
      lock.unlock()
      for pin in values { pin.close() }
    }
  }
}
