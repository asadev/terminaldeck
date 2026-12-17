import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// Bounded same-project/kind/class bundles. The durable opaque-key map reuses the exact sealed
/// references after a failed publication, rather than re-reading and re-encrypting a retry.
public actor BackendArrivalBatcher {
  public struct Packed: Codable, Sendable {
    public let epoch: Int
    public let slices: [ArrivalSlice]
    public let e1Checkpoint: ArrivalE1SliceCheckpoint?
    public init(epoch: Int, slices: [ArrivalSlice]) { self.epoch = epoch; self.slices = slices; self.e1Checkpoint = nil }
    public init(epoch: Int, slices: [ArrivalSlice], e1Checkpoint: ArrivalE1SliceCheckpoint) {
      self.epoch = epoch; self.slices = slices; self.e1Checkpoint = e1Checkpoint
    }
  }
  public struct Ports: Sendable {
    public let check: @Sendable () async throws -> Void
    public let key: @Sendable (CloudStorageClass, Int) async throws -> Data
    public let sign: CloudSyncSigner
    public let read: @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data
    public let stage: @Sendable (ArrivalSealedBundle, ArrivalPriority) async throws -> Void
    public let resume: @Sendable (String) async throws -> Void
    public let send: @Sendable (ArrivalSealedBundle, ArrivalPriority) async throws -> Void
    public let cached: @Sendable (String) async throws -> Packed?
    public let save: @Sendable (String, Packed) async throws -> Void
    public init(check: @escaping @Sendable () async throws -> Void,
      key: @escaping @Sendable (CloudStorageClass, Int) async throws -> Data, sign: @escaping CloudSyncSigner,
      read: @escaping @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data,
      send: @escaping @Sendable (ArrivalSealedBundle, ArrivalPriority) async throws -> Void,
      stage: @escaping @Sendable (ArrivalSealedBundle, ArrivalPriority) async throws -> Void = { _, _ in },
      resume: @escaping @Sendable (String) async throws -> Void = { _ in },
      cached: @escaping @Sendable (String) async throws -> Packed? = { _ in nil },
      save: @escaping @Sendable (String, Packed) async throws -> Void = { _, _ in }) {
      self.check = check; self.key = key; self.sign = sign; self.read = read
      self.send = send; self.stage = stage; self.resume = resume; self.cached = cached; self.save = save
    }
  }
  private let subject: String, deviceId: String
  private let ports: Ports
  private var originals: BackendArrivalOriginalContent?
  private var originalRead: (@Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data)?
  public init(subject: String, deviceId: String, ports: Ports) { self.subject = subject; self.deviceId = deviceId; self.ports = ports }

  /// Both the source queue and bootstrap packer use the account's SAME G73 content adapter.
  /// Retaining completes before E1 can stage/send even the first slice of a large original.
  public init(subject: String, deviceId: String, ports: Ports, originalContent: BackendArrivalOriginalContent) {
    self.subject = subject
    self.deviceId = deviceId
    self.originals = originalContent
    self.originalRead = ports.read
    self.ports = Ports(check: ports.check, key: ports.key, sign: ports.sign, read: { entry, offset, maximum in
      let original = try await originalContent.retain(entry: entry, read: { position, count in
        try await ports.read(entry, try .init(position), count)
      })
      return try await originalContent.read(original, offset: offset.value, maximumBytes: maximum)
    }, send: ports.send, stage: ports.stage, resume: ports.resume, cached: ports.cached, save: ports.save)
  }

  /// Production factories use G73; an unbound account fails instead of creating another adapter.
  public static func attach(_ context: BackendArrivalComposition.AttachmentContext, ports: Ports) async throws -> BackendArrivalBatcher {
    guard context.capabilities.enabled, context.capabilities.storageEntitled else { throw ArrivalFailure.featureDisabled }
    try await context.check()
    let content = try await context.engine.arrivalContent()
    return .init(subject: context.subject, deviceId: context.device.deviceId, ports: ports, originalContent: content)
  }

  public nonisolated static func logicalHash(_ entry: ArrivalEntry) throws -> String {
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes))
    return CloudSecretsCrypto.hash(try CloudArrivalWire.encode(CloudValue(raw.raw.setting("slices", .array([])).removing("keyEpoch")),
      maximumBytes: CloudArrivalWire.maximumManifestBytes))
  }
  private func replacing(_ entry: ArrivalEntry, packed: Packed) throws -> ArrivalEntry {
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes))
    let slices = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(packed.slices))
    let value = raw.raw.setting("slices", slices).setting("keyEpoch", .number(Double(packed.epoch)))
    return try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(CloudValue(value), maximumBytes: CloudArrivalWire.maximumManifestBytes),
      maximumBytes: CloudArrivalWire.maximumManifestBytes)
  }
  private func priority(_ entry: ArrivalEntry) -> ArrivalPriority {
    if ["memory", "seats", "rules", "projects", "settings", "tasks", "keys", "ai-settings", "browser-logins", "servers", "background"].contains(entry.kind), entry.rawBytes.value <= CloudArrivalBundle.readBufferBytes {
      return .firstUse
    }
    return entry.kind == "code" ? .code : (entry.rawBytes.value <= CloudArrivalBundle.readBufferBytes ? .smallFiles : .archive)
  }
  public func pack(_ entries: [ArrivalEntry], known: [ArrivalEntry]) async throws -> [ArrivalEntry] {
    if let originals { try await originals.requireAccount(subject) }
    try await ports.check()
    var knownByHash: [String: ArrivalEntry] = [:]
    for entry in known { knownByHash[try Self.logicalHash(entry)] = entry }
    var result: [ArrivalEntry] = [], groups: [String: [ArrivalEntry]] = [:]
    var seen = Set<String>()
    for entry in entries {
      try entry.validate()
      let hash = try Self.logicalHash(entry)
      guard seen.insert(hash).inserted else { continue }
      if let held = knownByHash[hash] { result.append(held); continue }
      let inline = try CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      if entry.rawBytes.value == 0, entry.removed == nil {
        guard entry.rawSha256 == CloudSecretsCrypto.hash(Data()) else { throw ArrivalFailure.checksumMismatch }
        if let originals, let originalRead {
          _ = try await originals.retain(entry: entry, read: { offset, maximum in
            try await originalRead(entry, try .init(offset), maximum)
          })
        }
      }
      if entry.removed != nil || !entry.slices.isEmpty || entry.rawBytes.value == 0
        || (inline.count == entry.rawBytes.value && CloudSecretsCrypto.hash(inline) == entry.rawSha256) {
        result.append(entry); continue
      }
      // Cached upload checkpoints prove sealed slices, not a mutable owner's current raw bytes.
      // The pinned adapter validates the complete immutable identity even on continuation/retry.
      if let originals, let originalRead {
        _ = try await originals.retain(entry: entry, read: { offset, maximum in
          try await originalRead(entry, try .init(offset), maximum)
        })
      }
      if let cached = try await ports.cached(hash) {
        if cached.e1Checkpoint != nil {
          guard entry.rawBytes.value > CloudArrivalBundle.maximumFileSliceBytes else { throw ArrivalFailure.invalidLayout }
          result.append(try await large(entry)); continue
        }
        let length = try cached.slices.reduce(Int64(0)) { sum, slice in
          let (value, overflow) = sum.addingReportingOverflow(slice.length.value)
          guard !overflow else { throw ArrivalFailure.invalidLayout }; return value
        }
        guard !cached.slices.isEmpty, length == entry.rawBytes.value else { throw ArrivalFailure.checksumMismatch }
        for id in Set(cached.slices.map(\.bundleId)) { try await ports.check(); try await ports.resume(id) }
        result.append(try replacing(entry, packed: cached)); continue
      }
      let group = CloudSecretsCrypto.hash(try CloudArrivalWire.encode([entry.projectId ?? "", entry.kind,
        entry.storageClass.rawValue, String(entry.keyEpoch)]))
      groups[group, default: []].append(entry)
    }
    let groupOrder = groups.keys.sorted { left, right in
      let a = groups[left]?.map { priority($0).rawValue }.min() ?? Int.max
      let b = groups[right]?.map { priority($0).rawValue }.min() ?? Int.max
      return a == b ? left < right : a < b
    }
    for group in groupOrder {
      guard let source = groups[group] else { continue }
      let values = source.sorted { left, right in
        let a = priority(left), b = priority(right)
        return a == b ? left.recordId < right.recordId : a < b
      }
      var queued: [(ArrivalEntry, Data)] = [], bytes: Int64 = 0, manifestBytes = 2
      for entry in values {
        if entry.rawBytes.value > CloudArrivalBundle.maximumFileSliceBytes {
          if !queued.isEmpty { result += try await flush(queued); queued = []; bytes = 0; manifestBytes = 2 }
          result.append(try await large(entry)); continue
        }
        let measure = ArrivalManifestSlice(entryId: entry.recordId, versionId: entry.versionId, fileOffset: .zero,
          partOffset: try .init(bytes), length: entry.rawBytes, sha256: entry.rawSha256)
        let additional = try CloudArrivalWire.encode(measure).count + (queued.isEmpty ? 0 : 1)
        if bytes + entry.rawBytes.value > CloudArrivalBundle.maximumFileSliceBytes
          || manifestBytes + additional > CloudArrivalWire.maximumManifestBytes {
          result += try await flush(queued); queued = []; bytes = 0; manifestBytes = 2
        }
        let data = try await readAll(entry)
        queued.append((entry, data)); bytes += entry.rawBytes.value; manifestBytes += additional
      }
      if !queued.isEmpty { result += try await flush(queued) }
    }
    return CloudArrivalAccountCatalog.ordered(result)
  }
  private func readAll(_ entry: ArrivalEntry) async throws -> Data {
    var data = Data()
    while data.count < entry.rawBytes.value {
      try await ports.check()
      let maximum = min(CloudArrivalBundle.readBufferBytes, Int(entry.rawBytes.value) - data.count)
      let next = try await ports.read(entry, try .init(Int64(data.count)), maximum)
      guard !next.isEmpty, next.count <= maximum, next.count <= entry.rawBytes.value - Int64(data.count) else { throw ArrivalFailure.invalidLayout }
      data.append(next)
    }
    guard CloudSecretsCrypto.hash(data) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    return data
  }
  private func flush(_ queued: [(ArrivalEntry, Data)]) async throws -> [ArrivalEntry] {
    guard let first = queued.first?.0 else { return [] }
    var manifest: [ArrivalManifestSlice] = [], payload = Data()
    for (entry, bytes) in queued {
      manifest.append(.init(entryId: entry.recordId, versionId: entry.versionId, fileOffset: .zero,
        partOffset: try .init(Int64(payload.count)), length: entry.rawBytes, sha256: entry.rawSha256))
      payload.append(bytes)
    }
    let root = try await ports.key(first.storageClass, first.keyEpoch)
    let data = payload
    let context = ArrivalBundleContext(subject: subject, projectId: first.projectId, kind: first.kind, storageClass: first.storageClass,
      keyEpoch: first.keyEpoch, createdBy: deviceId, createdAt: CloudSyncBytes.now())
    let bundle = try await CloudArrivalBundle(context: context).seal(manifest: manifest, rootKey: root, signer: ports.sign,
      read: { offset, maximum in data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum)) })
    try await ports.check()
    try await ports.stage(bundle, priority(first))
    var result: [ArrivalEntry] = []
    for ((entry, _), slice) in zip(queued, manifest) {
      let packed = Packed(epoch: entry.keyEpoch, slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1,
        offset: slice.partOffset, length: slice.length, sha256: slice.sha256)])
      try await ports.save(Self.logicalHash(entry), packed)
      result.append(try replacing(entry, packed: packed))
    }
    try await ports.check()
    try await ports.send(bundle, priority(first))
    return result
  }
  private actor Slices {
    var values: [ArrivalSlice] = []
    func add(_ bundle: ArrivalSealedBundle, _ slice: ArrivalManifestSlice) {
      values.append(.init(bundleId: bundle.descriptor.bundleId, partNumber: 1,
        offset: slice.partOffset, length: slice.length, sha256: slice.sha256))
    }
  }
  private actor Reader {
    let entry: ArrivalEntry, ports: Ports
    var offset: Int64 = 0
    var digest = SHA256()
    init(entry: ArrivalEntry, ports: Ports) { self.entry = entry; self.ports = ports }
    func read(_ position: Int64, _ maximum: Int) async throws -> Data {
      guard position == offset else { throw ArrivalFailure.invalidLayout }
      try await ports.check()
      let bytes = try await ports.read(entry, try .init(position), maximum)
      guard bytes.count <= maximum, Int64(bytes.count) <= entry.rawBytes.value - offset else { throw ArrivalFailure.invalidLayout }
      offset += Int64(bytes.count); digest.update(data: bytes)
      return bytes
    }
    func verify() throws {
      guard offset == entry.rawBytes.value,
        digest.finalize().map({ String(format: "%02x", $0) }).joined() == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    }
  }
  private func large(_ entry: ArrivalEntry) async throws -> ArrivalEntry {
    let packed = try await ArrivalE1LargeFile.pack(entry, subject: subject, deviceId: deviceId,
      priority: priority(entry), ports: ports)
    return try replacing(entry, packed: packed)
  }
}

public actor BackendArrivalPackedMap {
  private struct Envelope: Codable { let checksum: String; let packed: BackendArrivalBatcher.Packed }
  private let directory: URL
  private let lifetime: CloudArrivalWriteLifetime
  public init(directory: URL, lifetime: CloudArrivalWriteLifetime) { self.directory = directory; self.lifetime = lifetime }
  public func read(_ hash: String) throws -> BackendArrivalBatcher.Packed? {
    try lifetime.withMutation {
      try CloudArrivalWire.hash(hash)
      guard let bytes = try BackendAccountFiles.boundedRead(directory.appendingPathComponent(hash + ".json"),
        maximum: CloudArrivalWire.maximumControlBytes) else { return nil }
      let value = try JSONDecoder().decode(Envelope.self, from: bytes)
      guard CloudSecretsCrypto.hash(try CloudArrivalWire.encode(value.packed)) == value.checksum else { throw ArrivalFailure.checksumMismatch }
      return value.packed
    }
  }
  public func save(_ hash: String, _ packed: BackendArrivalBatcher.Packed) throws {
    try lifetime.withMutation {
      try CloudArrivalWire.hash(hash)
      let value = Envelope(checksum: CloudSecretsCrypto.hash(try CloudArrivalWire.encode(packed)), packed: packed)
      try BackendAccountFiles.writeAtomic(try CloudArrivalWire.encode(value), to: directory.appendingPathComponent(hash + ".json"))
    }
  }
}
