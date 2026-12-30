import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// W3 is a client of the existing key, signing and keeper owners. It owns no key database,
/// unlock policy, watcher, network pump, deletion marks or Bin. Construction is inert.
public enum BackendArrivalW3Keys {
  public typealias Keys = BackendArrivalKeys
  public typealias Signing = BackendArrivalSigning
  public typealias Profiles = BackendArrivalProvisioning
  public enum Failure: Error, Sendable {
    case ownerUnavailable, invalidPackage, changed, unsupported
  }

  public struct MutationAuthority: Sendable {
    public let account: CloudArrivalWriteLifetime
    public let attachment: CloudArrivalWriteLifetime
    public init(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
      self.account = account
      self.attachment = attachment
    }
  }
  @TaskLocal public static var mutationAuthority: MutationAuthority?
  @TaskLocal private static var heldMutation: MutationAuthority?
  @TaskLocal private static var heldLegacyAccount: CloudArrivalWriteLifetime?
  @TaskLocal static var keeperLease: BackendArrivalW8Delete.Lease?
  @TaskLocal private static var heldKeeperLease = false
  @TaskLocal static var additionalOwnerFences: [CloudArrivalWriteLifetime] = []
  @TaskLocal static var ownerMutationCheck: (@Sendable () throws -> Void)?
  @TaskLocal private static var heldAdditionalFences = false
  private static func withAdditionalFences<T>(_ operation: () throws -> T) throws -> T {
    if heldAdditionalFences { return try operation() }
    let account = mutationAuthority?.account ?? keeperLease?.account ?? heldLegacyAccount ?? CloudArrivalWriteLifetime.current
    let attachment = mutationAuthority?.attachment
    var unique: [CloudArrivalWriteLifetime] = []
    for fence in additionalOwnerFences where fence !== account && fence !== attachment {
      if !unique.contains(where: { $0 === fence }) { unique.append(fence) }
    }
    func acquire(_ index: Int) throws -> T {
      if index == unique.count { try ownerMutationCheck?(); return try operation() }
      return try unique[index].withMutation { try acquire(index + 1) }
    }
    return try $heldAdditionalFences.withValue(true) { try acquire(0) }
  }
  // The owner exclusion is already held here. No suspension is allowed while these locks live.
  public static func withCurrentOwnerMutation<T>(_ operation: () throws -> T) throws -> T {
    if let lease = keeperLease, !heldKeeperLease {
      if let authority = mutationAuthority, authority.account !== lease.account { throw Failure.changed }
      return try lease.withMutation {
        try $heldKeeperLease.withValue(true) {
          try CloudArrivalWriteLifetime.$current.withValue(nil) {
            try withCurrentOwnerMutationInsideAccount(operation)
          }
        }
      }
    }
    guard let authority = mutationAuthority else {
      if heldLegacyAccount != nil { return try withAdditionalFences(operation) }
      let account = CloudArrivalWriteLifetime.current
      return try CloudArrivalWriteLifetime.withCurrentMutation {
        try $heldLegacyAccount.withValue(account) {
          try CloudArrivalWriteLifetime.$current.withValue(nil) { try withAdditionalFences(operation) }
        }
      }
    }
    if let held = heldMutation, held.account === authority.account, held.attachment === authority.attachment {
      return try withAdditionalFences(operation)
    }
    return try authority.account.withMutation {
      try $heldMutation.withValue(authority) {
        // Transitive legacy writers must not relock the same account.
        try CloudArrivalWriteLifetime.$current.withValue(nil) {
          if authority.account === authority.attachment { return try withAdditionalFences(operation) }
          return try authority.attachment.withMutation { try withAdditionalFences(operation) }
        }
      }
    }
  }

  /// S2 invokes this only inside its final synchronous callback with account already held.
  public static func withCurrentOwnerMutationInsideAccount<T>(_ operation: () throws -> T) throws -> T {
    if keeperLease != nil, !heldKeeperLease { throw Failure.ownerUnavailable }
    guard let authority = mutationAuthority else { return try withAdditionalFences(operation) }
    if let held = heldMutation, held.account === authority.account, held.attachment === authority.attachment { return try withAdditionalFences(operation) }
    return try $heldMutation.withValue(authority) {
      try CloudArrivalWriteLifetime.$current.withValue(nil) {
        if authority.account === authority.attachment { return try withAdditionalFences(operation) }
        return try authority.attachment.withMutation { try withAdditionalFences(operation) }
      }
    }
  }

  public struct Logical: Codable, Equatable, Sendable {
    public let record: CloudSecretRecord
    public let identity: Keys.Identity
    public let keyEpoch: Int
    public let file: PortablePath
    public init(record: CloudSecretRecord, identity: Keys.Identity, keyEpoch: Int, file: PortablePath) {
      self.record = record
      self.identity = identity
      self.keyEpoch = keyEpoch
      self.file = file
    }
  }

  public enum Value: Codable, Equatable, Sendable {
    case file(Keys.Record)
    case signing(Signing.Record)
    case provisioning(Profiles.Record)
    case logical(Logical)

    public var identity: Keys.Identity {
      switch self {
      case .file(let value): value.identity
      case .signing(let value): value.identity
      case .provisioning(let value): value.key.identity
      case .logical(let value): value.identity
      }
    }
    public var file: PortablePath {
      switch self {
      case .file(let value): value.location.file
      case .signing(let value): value.file
      case .provisioning(let value): value.key.location.file
      case .logical(let value): value.file
      }
    }
    public var epoch: Int {
      switch self {
      case .file(let value): value.keyEpoch
      case .signing(let value): value.keyEpoch
      case .provisioning(let value): value.key.keyEpoch
      case .logical(let value): value.keyEpoch
      }
    }
    public var materials: [Keys.Sealed] {
      switch self {
      case .file(let value): [value.sealed]
      case .signing(let value): [value.sealed] + (value.password.map { [$0] } ?? [])
      case .provisioning(let value): [value.key.sealed]
      case .logical: []
      }
    }
    public func validate() throws {
      switch self {
      case .file(let value):
        try value.validate()
        // Live keychains belong to the logical signing owner, never the loose-file reader.
        guard value.location.format != .managedKeychain else { throw Failure.unsupported }
      case .signing(let value): try value.validate()
      case .provisioning(let value): try value.validate()
      case .logical(let value):
        try value.file.validate()
        guard !value.record.sourceId.isEmpty, !value.record.recordId.isEmpty,
          CloudSecretsDomain(rawValue: value.record.domain) != nil,
          value.keyEpoch > 0 else { throw Failure.invalidPackage }
      }
      let id = identity
      try CloudArrivalWire.recordId(id.recordId)
      for value in [id.versionId, id.originDeviceId] + id.parents { try CloudArrivalWire.uuid(value) }
      guard id.modifiedAt >= 0, Set(id.parents).count == id.parents.count,
        !id.parents.contains(id.versionId), !Keys.excludedAuthentication(file) else { throw Failure.invalidPackage }
    }

    /// The logical record's credential is exclusively in the secret payload body. Even an
    /// ordinary account catalogue accidentally handed this metadata cannot expose the value.
    public func metadata() throws -> CloudValue {
      try validate()
      switch self {
      case .file(let value):
        let payload = try value.payload()
        guard let fields = payload.raw.fields else { throw Failure.invalidPackage }
        // An unsafe SSH directive may contain a credential as literal text. Its full parsed
        // form stays in the secrets body, never in an ordinary account catalogue.
        return CloudValue(.object(fields.filter { $0.key != "logicalValue" }))
      case .signing(let value): return try value.payload()
      case .provisioning(let value): return try value.payload()
      case .logical(let value):
        return CloudValue(.object([
          .init("category", .string("app")),
          .init("format", .string("logical")),
          .init("logicalSource", .string(value.record.sourceId)),
          .init("logicalRecord", .string(value.record.recordId)),
          .init("file", try NativeRPCValue.parseJSON(CloudWire.canonical(file))),
          .init("permissions", .number(384)),
          .init("secretRefs", .array([]))
        ]))
      }
    }
  }

  public struct Material: Codable, Equatable, Sendable {
    public let sealed: Keys.Sealed
    public let bytes: Data
    public init(sealed: Keys.Sealed, bytes: Data) { self.sealed = sealed; self.bytes = bytes }
    private enum CodingKeys: String, CodingKey { case sealed, bytes }
    public init(from decoder: any Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      sealed = try values.decode(Keys.Sealed.self, forKey: .sealed)
      bytes = try CloudSecretsCrypto.decode(values.decode(String.self, forKey: .bytes))
    }
    public func encode(to encoder: any Encoder) throws {
      var values = encoder.container(keyedBy: CodingKeys.self)
      try values.encode(sealed, forKey: .sealed)
      try values.encode(CloudSecretsCrypto.encode(bytes), forKey: .bytes)
    }
  }

  /// Plain bytes exist only in the account's bounded source/receive lifetime. The common sender
  /// seals the entire body as secrets; the actual keeper encrypts it before durable retention.
  public struct Package: Codable, Equatable, Sendable {
    public let value: Value
    public let materials: [Material]
    public init(value: Value, materials: [Material]) { self.value = value; self.materials = materials }
    public func validate() throws {
      try value.validate()
      guard materials.map(\.sealed) == value.materials,
        Set(materials.map { $0.sealed.reference }).count == materials.count else { throw Failure.invalidPackage }
      for material in materials {
        guard material.sealed.rawBytes == Int64(material.bytes.count),
          material.sealed.rawSha256 == Keys.Disk.hash(material.bytes) else { throw ArrivalFailure.checksumMismatch }
      }
    }
  }

  /// A view of the existing Package wire body. Only metadata and one bounded range are
  /// resident; raw material remains in the account's encrypted custody/stage.
  public struct PackageRanges: Sendable {
    public typealias Read = @Sendable (Int64, Int) async throws -> Data
    public typealias MaterialRead = @Sendable (Keys.Sealed, Int64, Int) async throws -> Data
    public let value: Value
    private let materialRead: MaterialRead
    private let pieces: [Piece]
    public let rawBytes: Int64
    private enum Piece: Sendable {
      case literal(Data)
      case material(Keys.Sealed, Int64)
      var count: Int64 {
        switch self {
        case .literal(let bytes): Int64(bytes.count)
        case .material(_, let count): count
        }
      }
    }
    public init(value: Value, read: @escaping MaterialRead) throws {
      try value.validate()
      guard Set(value.materials.map(\.reference)).count == value.materials.count else { throw Failure.invalidPackage }
      self.value = value
      materialRead = read
      var pieces: [Piece] = [.literal(Data("{\"materials\":[".utf8))]
      for (index, material) in value.materials.enumerated() {
        guard material.rawBytes >= 0, material.rawBytes <= (Int64.max / 4) * 3 else { throw Failure.invalidPackage }
        let encoded = (material.rawBytes / 3) * 4 + (material.rawBytes % 3 == 0 ? 0 : material.rawBytes % 3 + 1)
        pieces.append(.literal(Data((index == 0 ? "" : ",").utf8) + Data("{\"bytes\":\"".utf8)))
        pieces.append(.material(material, encoded))
        pieces.append(.literal(Data("\",\"sealed\":".utf8) + (try CloudWire.canonical(material)) + Data("}".utf8)))
      }
      let metadata = try CloudWire.canonical(value)
      guard metadata.count <= CloudArrivalWire.maximumManifestBytes else { throw Failure.invalidPackage }
      pieces.append(.literal(Data("],\"value\":".utf8) + metadata + Data("}".utf8)))
      var length: Int64 = 0
      for piece in pieces {
        guard piece.count <= Int64.max - length else { throw Failure.invalidPackage }
        length += piece.count
      }
      self.pieces = pieces
      rawBytes = length
    }
    public func readMaterial(_ material: Keys.Sealed, offset: Int64, maximumBytes: Int) async throws -> Data {
      guard value.materials.contains(material), offset >= 0, offset <= material.rawBytes,
        maximumBytes > 0 else { throw Failure.invalidPackage }
      let maximum = Int(min(Int64(min(maximumBytes, CloudArrivalBundle.readBufferBytes)), material.rawBytes - offset))
      if maximum == 0 { return Data() }
      return try await Self.readExactly(offset: offset, count: maximum) {
        try await materialRead(material, $0, $1)
      }
    }
    public func read(offset: Int64, maximumBytes: Int) async throws -> Data {
      guard offset >= 0, offset <= rawBytes, maximumBytes > 0 else { throw Failure.invalidPackage }
      let maximum = Int(min(Int64(min(maximumBytes, CloudArrivalBundle.readBufferBytes)), rawBytes - offset))
      var result = Data()
      var start: Int64 = 0
      for piece in pieces {
        defer { start += piece.count }
        guard offset + Int64(result.count) >= start, offset + Int64(result.count) < start + piece.count,
          result.count < maximum else { continue }
        let local = offset + Int64(result.count) - start
        let count = Int(min(Int64(maximum - result.count), piece.count - local))
        switch piece {
        case .literal(let bytes):
          result.append(bytes.subdata(in: Int(local)..<(Int(local) + count)))
        case .material(let material, _):
          // Base64url has independent 3-byte groups. An unaligned request opens only
          // the containing groups, never the preceding material or whole package.
          let rawOffset = (local / 4) * 3
          let skip = Int(local % 4)
          let rawCount = Int(min(material.rawBytes - rawOffset, Int64(((skip + count + 3) / 4) * 3)))
          let bytes = try await Self.readExactly(offset: rawOffset, count: rawCount) {
            try await materialRead(material, $0, $1)
          }
          let encoded = Data(CloudSecretsCrypto.encode(bytes).utf8)
          guard skip + count <= encoded.count else { throw Failure.invalidPackage }
          result.append(encoded.subdata(in: skip..<(skip + count)))
        }
      }
      guard result.count == maximum else { throw Failure.invalidPackage }
      return result
    }
    public func entry() async throws -> ArrivalEntry {
      // Hash each original too: a content owner returning changed bytes must not publish
      // a valid package hash around material which disagrees with its sealed descriptor.
      for material in value.materials {
        let digest = try await Self.digest(length: material.rawBytes) { offset, maximum in
          try await readMaterial(material, offset: offset, maximumBytes: maximum)
        }
        guard digest == material.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      }
      let hash = try await Self.digest(length: rawBytes, read: { try await read(offset: $0, maximumBytes: $1) })
      return try Self.entry(value: value, length: rawBytes, hash: hash)
    }
    private static func readExactly(offset: Int64, count: Int, read: Read) async throws -> Data {
      guard offset >= 0, count >= 0, count <= CloudArrivalBundle.readBufferBytes,
        offset <= Int64.max - Int64(count) else { throw Failure.invalidPackage }
      var result = Data()
      while result.count < count {
        let maximum = count - result.count
        let bytes = try await read(offset + Int64(result.count), maximum)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw Failure.changed }
        result.append(bytes)
      }
      return result
    }
    static func digest(length: Int64, read: Read) async throws -> String {
      guard length >= 0 else { throw Failure.invalidPackage }
      var digest = SHA256()
      var offset: Int64 = 0
      while offset < length {
        try Task.checkCancellation()
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), length - offset))
        let bytes = try await read(offset, maximum)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw Failure.changed }
        digest.update(data: bytes)
        offset += Int64(bytes.count)
      }
      return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func entry(value: Value, length: Int64, hash: String) throws -> ArrivalEntry {
      let id = value.identity
      let entry = ArrivalEntry(kind: "keys", recordId: id.recordId,
        projectId: value.file.projectId, rootId: value.file.rootId,
        versionId: id.versionId, parents: id.parents, originDeviceId: id.originDeviceId,
        modifiedAt: id.modifiedAt, storageClass: .secrets, keyEpoch: value.epoch,
        platforms: [.macos, .windows, .ios, .android, .web], path: value.file,
        payloadType: "td-arrival-keys-1", payload: try value.metadata(),
        rawBytes: try ArrivalCounter(length), rawSha256: hash, slices: [])
      try entry.validate()
      return entry
    }
    /// Parse canonical metadata and index the base64 spans without materializing them.
    /// Re-encoding and comparing every range independently checks the original wire bytes.
    public static func decode(entry: ArrivalEntry, read: @escaping Read) async throws -> PackageRanges {
      try entry.validate()
      guard entry.kind == "keys", entry.storageClass == .secrets,
        entry.payloadType == "td-arrival-keys-1", entry.removed == nil else { throw Failure.invalidPackage }
      let cursor = PackageCursor(length: entry.rawBytes.value, read: read)
      try await cursor.expect("{\"materials\":[")
      var spans: [(Int64, Int64, Keys.Sealed)] = []
      if try await cursor.peek() != UInt8(ascii: "]") {
        while true {
          try await cursor.expect("{\"bytes\":\"")
          let start = await cursor.position
          let encoded = try await cursor.skipBase64()
          try await cursor.expect("\",\"sealed\":")
          let descriptor = try await cursor.object()
          let sealed = try JSONDecoder().decode(Keys.Sealed.self, from: descriptor)
          guard try CloudWire.canonical(sealed) == descriptor else { throw Failure.invalidPackage }
          // Value has at most an identity archive plus its password. Bound the
          // metadata before reading the trailing Value, independent of raw size.
          guard spans.count < 2 else { throw Failure.invalidPackage }
          spans.append((start, encoded, sealed))
          try await cursor.expect("}")
          if try await cursor.peek() != UInt8(ascii: ",") { break }
          try await cursor.expect(",")
        }
      }
      try await cursor.expect("],\"value\":")
      let metadata = try await cursor.object()
      let value = try JSONDecoder().decode(Value.self, from: metadata)
      guard try CloudWire.canonical(value) == metadata, spans.map({ $0.2 }) == value.materials else { throw Failure.invalidPackage }
      try await cursor.expect("}")
      guard await cursor.position == entry.rawBytes.value else { throw Failure.invalidPackage }
      guard Set(spans.map { $0.2.reference }).count == spans.count else { throw Failure.invalidPackage }
      let ranges = Dictionary(uniqueKeysWithValues: spans.map { ($0.2.reference, ($0.0, $0.1)) })
      let package = try PackageRanges(value: value, read: { material, offset, maximum in
        guard let span = ranges[material.reference], offset >= 0, offset <= material.rawBytes,
          maximum >= 0 else { throw Failure.invalidPackage }
        var result = Data()
        var position = offset
        while result.count < maximum {
          let groupStart = (position / 3) * 4
          let skip = Int(position % 3)
          let count = min(maximum - result.count, (CloudArrivalBundle.readBufferBytes / 4) * 3 - skip)
          let encodedCount = min(span.1 - groupStart, Int64(((skip + count + 2) / 3) * 4))
          guard encodedCount > 0 else { throw Failure.invalidPackage }
          let bytes = try await Self.readExactly(offset: span.0 + groupStart, count: Int(encodedCount), read: read)
          let raw = try CloudSecretsCrypto.decode(String(decoding: bytes, as: UTF8.self))
          guard skip + count <= raw.count else { throw Failure.invalidPackage }
          result.append(raw.subdata(in: skip..<(skip + count)))
          position += Int64(count)
        }
        return result
      })
      let expected = try await package.entry()
      try validateEntry(entry, expected: expected)
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let bytes = try await package.read(offset: offset, maximumBytes: CloudArrivalBundle.readBufferBytes)
        guard try await readExactly(offset: offset, count: bytes.count, read: read) == bytes else { throw ArrivalFailure.checksumMismatch }
        offset += Int64(bytes.count)
      }
      return package
    }
  }

  private actor PackageCursor {
    let length: Int64
    let read: PackageRanges.Read
    private(set) var position: Int64 = 0
    private var buffer = Data()
    private var next = 0
    init(length: Int64, read: @escaping PackageRanges.Read) { self.length = length; self.read = read }
    func peek() async throws -> UInt8? {
      if next == buffer.count, position < length {
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), length - position))
        buffer = Data(try await read(position, maximum))
        next = 0
        guard !buffer.isEmpty, buffer.count <= maximum else { throw Failure.changed }
      }
      return next < buffer.count ? buffer[next] : nil
    }
    func take() async throws -> UInt8 {
      guard let byte = try await peek() else { throw Failure.invalidPackage }
      next += 1
      position += 1
      return byte
    }
    func expect(_ literal: String) async throws {
      for byte in literal.utf8 { guard try await take() == byte else { throw Failure.invalidPackage } }
    }
    func skipBase64() async throws -> Int64 {
      let start = position
      while try await peek() != nil {
        let tail = buffer[next...]
        let end = tail.firstIndex(of: UInt8(ascii: "\"")) ?? buffer.endIndex
        guard buffer[next..<end].allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
          || (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw Failure.invalidPackage }
        position += Int64(end - next)
        next = end
        if end < buffer.endIndex { break }
      }
      return position - start
    }
    func object() async throws -> Data {
      var bytes = Data()
      var depth = 0
      var quoted = false
      var escaped = false
      repeat {
        let byte = try await take()
        bytes.append(byte)
        // This is the common wire metadata limit, not a raw-file/package size cap.
        guard bytes.count <= CloudArrivalWire.maximumManifestBytes else { throw Failure.invalidPackage }
        if quoted {
          if escaped { escaped = false }
          else if byte == 92 { escaped = true }
          else if byte == 34 { quoted = false }
        } else if byte == 34 { quoted = true }
        else if byte == 123 || byte == 91 { depth += 1 }
        else if byte == 125 || byte == 93 { depth -= 1 }
        guard depth >= 0 else { throw Failure.invalidPackage }
      } while depth > 0 || quoted
      guard bytes.first == 123 else { throw Failure.invalidPackage }
      return bytes
    }
  }

  static func validateEntry(_ entry: ArrivalEntry, expected: ArrivalEntry) throws {
    // Only the common sender's bundle slices are added after original capture.
    guard entry.kind == expected.kind, entry.recordId == expected.recordId, entry.versionId == expected.versionId,
      entry.parents == expected.parents, entry.originDeviceId == expected.originDeviceId,
      entry.modifiedAt == expected.modifiedAt, entry.path == expected.path, entry.projectId == expected.projectId,
      entry.rootId == expected.rootId, entry.keyEpoch == expected.keyEpoch, entry.storageClass == expected.storageClass,
      entry.platforms == expected.platforms, entry.payloadType == expected.payloadType, entry.payload == expected.payload,
      entry.rawBytes == expected.rawBytes, entry.rawSha256 == expected.rawSha256,
      entry.normalizedSha256 == nil, entry.removed == nil else { throw Failure.invalidPackage }
  }

  public struct Ranges: Sendable {
    public let content: BackendArrivalOriginalContent
    public let stage: ArrivalPinnedRangeStage
    public let read: PackageRanges.MaterialRead
    /// The real secret owner installs aliases/retains each range and metadata in its
    /// existing encrypted transaction. Returning is a durable readback acknowledgement.
    public let retain: @Sendable (PackageRanges) async throws -> Void
    public init(engine: BackendArrivalComposition.Engine, secrets: BackendArrivalB3SecretAccess,
      retain: @escaping @Sendable (PackageRanges) async throws -> Void) async throws {
      content = try await engine.arrivalContent()
      stage = try await engine.arrivalReceiveStage()
      read = { try await secrets.read($0, offset: $1, maximumBytes: $2) }
      self.retain = retain
    }
    public init(content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage,
      read: @escaping PackageRanges.MaterialRead,
      retain: @escaping @Sendable (PackageRanges) async throws -> Void) {
      self.content = content
      self.stage = stage
      self.read = read
      self.retain = retain
    }
  }

  public struct LooseOwner: Sendable {
    public let discover: @Sendable () async throws -> Keys.Discovery
    public let capture: Keys.CapturePorts
    public let place: Keys.PlacePorts
    /// This is the actual file owner's existing lease. The supplied PlacePorts callbacks run
    /// within it and must fence their synchronous mutations with the task-local lifetime.
    public let withWriter: Signing.Writer
    public init(discover: @escaping @Sendable () async throws -> Keys.Discovery,
      capture: Keys.CapturePorts, place: Keys.PlacePorts, withWriter: @escaping Signing.Writer) {
      self.discover = discover
      self.capture = capture
      self.place = place
      self.withWriter = withWriter
    }
  }
  public struct SigningOwner: Sendable {
    public let capture: Signing.CapturePorts
    public let place: Signing.PlacePorts
    public init(capture: Signing.CapturePorts, place: Signing.PlacePorts) { self.capture = capture; self.place = place }
  }
  public struct ProvisioningOwner: Sendable {
    public let capture: Profiles.CapturePorts
    public let place: Profiles.PlacePorts
    public init(capture: Profiles.CapturePorts, place: Profiles.PlacePorts) { self.capture = capture; self.place = place }
  }
  public struct LogicalOwner: Sendable {
    public let owner: Keys.LogicalOwner
    /// Original identities/parents from the actual revision owner, including already-imported
    /// records. A content hash or a capture time is not substituted for an original revision.
    public let capture: @Sendable () async throws -> [Logical]
    public let disposition: @Sendable (Logical) async throws -> Keys.LocalState
    public let withWriter: Signing.Writer
    public let mergeOriginal: (@Sendable (Logical) async throws -> CloudApplyStatus)?
    public init(owner: Keys.LogicalOwner, capture: @escaping @Sendable () async throws -> [Logical],
      disposition: @escaping @Sendable (Logical) async throws -> Keys.LocalState,
      withWriter: @escaping Signing.Writer,
      mergeOriginal: (@Sendable (Logical) async throws -> CloudApplyStatus)? = nil) {
      self.mergeOriginal = mergeOriginal
      self.owner = owner
      self.capture = capture
      self.disposition = disposition
      self.withWriter = withWriter
    }
  }

  public struct Observation: Sendable {
    public let events: AsyncStream<Void>
    public let stop: @Sendable () async -> Void
    public init(events: AsyncStream<Void>, stop: @escaping @Sendable () async -> Void) {
      self.events = events
      self.stop = stop
    }
  }

  public struct Bindings: Sendable {
    public let loose: LooseOwner
    public let ranges: Ranges?
    public let signing: SigningOwner
    public let provisioning: ProvisioningOwner
    public let logical: [LogicalOwner]
    /// Durable current known records, from the existing revision/keeper owner. Short or failed
    /// discovery is unioned with these, and cannot become a deletion publication.
    public let known: @Sendable () async throws -> [Value]
    public let open: @Sendable (Keys.Sealed) async throws -> Data
    /// Called under the corresponding actual writer, before any local activation. Must retain
    /// authenticated original bytes, revisions and refs in that owner's encrypted keeper.
    public let retain: @Sendable (Package) async throws -> Void
    public let disposition: @Sendable (Value) async throws -> Keys.LocalState
    public let entryDisposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    public let catalog: @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void
    public let changes: @Sendable () async throws -> Observation
    public let detach: @Sendable () async -> Void
    public let manual: BackendArrivalComposition.ManualAccess
    public let toolScope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ToolScope
    /// The same concrete retry owner as the page, restricted to this resolved caller scope.
    /// An unavailable owner throws; a tool never acknowledges an unbound common publisher.
    public let toolRetry: @Sendable (BackendMCPCallContext, ToolScope) async throws -> Void
    public let finalMutationCheck: @Sendable () throws -> Void
    public let mutationFences: [CloudArrivalWriteLifetime]
    public init(loose: LooseOwner, signing: SigningOwner, provisioning: ProvisioningOwner,
      logical: [LogicalOwner], known: @escaping @Sendable () async throws -> [Value],
      open: @escaping @Sendable (Keys.Sealed) async throws -> Data,
      retain: @escaping @Sendable (Package) async throws -> Void,
      disposition: @escaping @Sendable (Value) async throws -> Keys.LocalState,
      entryDisposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      catalog: @escaping @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void,
      changes: @escaping @Sendable () async throws -> Observation,
      detach: @escaping @Sendable () async -> Void,
      manual: BackendArrivalComposition.ManualAccess,
      toolScope: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ToolScope,
      toolRetry: @escaping @Sendable (BackendMCPCallContext, ToolScope) async throws -> Void,
      finalMutationCheck: @escaping @Sendable () throws -> Void = {},
      mutationFences: [CloudArrivalWriteLifetime] = [], ranges: Ranges? = nil) {
      self.loose = loose
      self.ranges = ranges
      self.signing = signing
      self.provisioning = provisioning
      self.logical = logical
      self.known = known
      self.open = open
      self.retain = retain
      self.disposition = disposition
      self.entryDisposition = entryDisposition
      self.catalog = catalog
      self.changes = changes
      self.detach = detach
      self.manual = manual
      self.toolScope = toolScope
      self.toolRetry = toolRetry
      self.finalMutationCheck = finalMutationCheck
      self.mutationFences = mutationFences
    }
  }

  public struct ToolScope: Equatable, Sendable {
    public let revision: String
    public let records: Set<String>
    public init(revision: String, records: Set<String>) { self.revision = revision; self.records = records }
  }

  /// Only metadata below explicitly known credential/config/project roots is walked. References
  /// may add a known file; neither a home walk nor a missing root supplies deletion authority.
  public static func discovery(roots: [String], ports: Keys.DiscoveryPorts) throws -> Keys.Discovery {
    let roots = try roots.map { root -> String in
      let portable = try ports.paths.export(root)
      // A project anchor is a known root (knownRoots passes it); the whole home folder never is.
      guard !portable.segments.isEmpty || portable.anchor == .project else { throw ArrivalPathFailure.unsafeParent }
      return try ports.paths.project(portable)
    }
    guard let home = ports.paths.anchors.first(where: { $0.identity.anchor == .home }) else {
      throw ArrivalPathFailure.unknownRoot
    }
    // Start the component's walker with an empty home, then its explicit references. A parsed
    // SSH Include/IdentityFile may introduce another anchored reference through this same owner.
    var scoped = Keys.DiscoveryPorts(paths: ports.paths, node: ports.node,
      children: { path in path == home.localPath ? [] : try ports.children(path) },
      configuration: ports.configuration, excluded: ports.excluded, folders: ports.folders)
    scoped.passesOverOddLines = ports.passesOverOddLines
    return try Keys.discoverLocations(ports: scoped, references: roots)
  }

  /// No marks, revisions or lock live here. The activated key owner supplies its real
  /// binding and synchronous reader; G02 owns OS/session/ordinary-writer exclusion.
  public static func materialEntry(_ record: Keys.Record) throws -> ArrivalEntry {
    try Value.file(record).validate()
    let identity = record.identity
    let path = record.location.file
    let entry = ArrivalEntry(kind: "keys", recordId: identity.recordId, projectId: path.projectId, rootId: path.rootId,
      versionId: identity.versionId, parents: identity.parents, originDeviceId: identity.originDeviceId,
      modifiedAt: identity.modifiedAt, storageClass: .secrets, keyEpoch: record.keyEpoch,
      platforms: [.macos], path: path, payloadType: "td-arrival-key-material-1", payload: .init(.object([])),
      rawBytes: try ArrivalCounter(record.sealed.rawBytes), rawSha256: record.sealed.rawSha256, slices: [])
    try entry.validate()
    return entry
  }

  public struct FileRegistration: Sendable {
    public let sourceId: String
    public let binding: BackendArrivalB1FileAuthority.Binding
    /// Called under that binding, comparing the expected original as well as current
    /// marks and device choice. Missing/unactivated state throws instead of returning required.
    public let state: @Sendable (Keys.Location, Keys.Identity?) throws -> Keys.LocalState
    public let replacement: @Sendable (Keys.Record, Keys.Record) throws -> Bool
    public init(sourceId: String, binding: BackendArrivalB1FileAuthority.Binding,
      state: @escaping @Sendable (Keys.Location, Keys.Identity?) throws -> Keys.LocalState,
      replacement: @escaping @Sendable (Keys.Record, Keys.Record) throws -> Bool = { _, _ in throw Failure.ownerUnavailable }) {
      self.sourceId = sourceId
      self.binding = binding
      self.state = state
      self.replacement = replacement
    }
  }
  public struct FileAccess: Sendable {
    public let paths: BackendArrivalPaths
    private let authority: BackendArrivalB1FileAuthority
    private let lifetime: CloudArrivalWriteLifetime
    private let registration: @Sendable (PortablePath) throws -> FileRegistration
    public init(paths: BackendArrivalPaths, authority: BackendArrivalB1FileAuthority,
      lifetime: CloudArrivalWriteLifetime,
      registration: @escaping @Sendable (PortablePath) throws -> FileRegistration) {
      self.paths = paths
      self.authority = authority
      self.lifetime = lifetime
      self.registration = registration
    }
    public func state(_ location: Keys.Location, expecting original: Keys.Identity?) throws -> Keys.LocalState {
      let owner = try registration(location.file)
      guard !owner.sourceId.isEmpty, owner.binding.account === lifetime else { throw Failure.ownerUnavailable }
      try lifetime.check()
      try owner.binding.check()
      return try owner.state(location, original)
    }
    public func withReservation<T: Sendable>(location: Keys.Location, expecting original: Keys.Identity?,
      entry: ArrivalEntry?, operation: @Sendable (FileReservation) async throws -> T) async throws -> T {
      try lifetime.check()
      let owner = try registration(location.file)
      guard !owner.sourceId.isEmpty, owner.binding.account === lifetime else { throw Failure.ownerUnavailable }
      // This registers the actual source identity, never an alias manufactured from a path.
      try authority.registerArrivalOwner(sourceId: owner.sourceId, binding: owner.binding)
      let reserved = try await authority.reserveArrivalOwner(sourceId: owner.sourceId, entry: entry, lifetime: lifetime)
      let reservation = FileReservation(owner: owner, location: location, original: original,
        lifetime: lifetime, reserved: reserved)
      do {
        try reservation.withCommit {}
        let result = try await operation(reservation)
        await reserved.release()
        return result
      } catch {
        await reserved.release()
        throw error
      }
    }
    /// Incoming material is retained by the real encrypted owner before the destination
    /// changes. Differing unadmitted local bytes are preserved for that owner's next capture.
    public func place(_ record: Keys.Record, replacing expected: Keys.Record?,
      retain: @Sendable (Keys.Record) async throws -> Void,
      read: PackageRanges.MaterialRead) async throws -> Keys.Outcome {
      try record.validate()
      guard record.location.format == .bytes else { throw Failure.unsupported }
      if let expected {
        try expected.validate()
        guard expected.location == record.location, expected.identity.recordId == record.identity.recordId else { throw Failure.changed }
      }
      let entry = try BackendArrivalW3Keys.materialEntry(record)
      let destination = try paths.project(record.location.file)
      return try await withReservation(location: record.location, expecting: expected?.identity, entry: entry) { reservation in
        try await retain(record)
        let target = try reservation.withCommit { try FileDestination(path: destination) }
        defer { target.close() }
        let before = try reservation.withCommit { try target.current() }
        if let before, before.hash == record.sealed.rawSha256, before.bytes == record.sealed.rawBytes {
          return try reservation.withCommit { try target.verify(record.sealed); return .alreadyPresent }
        }
        if let before {
          guard let expected, before.hash == expected.sealed.rawSha256, before.bytes == expected.sealed.rawBytes else { return .keptVersion }
          guard try reservation.withCommit({ try reservation.canReplace(record, expected) }) else { return .keptVersion }
        } else if expected != nil {
          // A previously placed original disappeared. Its durable local mark belongs to
          // the actual owner; never infer a fresh destination or undo the hand delete here.
          throw Failure.changed
        }
        var offset: Int64 = 0
        while offset < record.sealed.rawBytes {
          let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), record.sealed.rawBytes - offset))
          let bytes = try await read(record.sealed, offset, maximum)
          guard !bytes.isEmpty, bytes.count <= maximum else { throw Failure.changed }
          try reservation.withCommit { try target.write(bytes, offset: offset) }
          offset += Int64(bytes.count)
        }
        return try reservation.withCommit {
          if let expected, before != nil, try !reservation.canReplace(record, expected) { throw Failure.changed }
          try target.commit(record.sealed, expecting: before)
          return .applied
        }
      }
    }
    /// Capture opens under the same reservation held while sealing. The retained owner
    /// admits the verified original; the fd also checks the path still names that inode.
    public func capture<T: Sendable>(location: Keys.Location, expecting original: Keys.Identity?,
      operation: @Sendable (PinnedFile) async throws -> T) async throws -> T {
      let path = try paths.project(location.file)
      return try await withReservation(location: location, expecting: original, entry: nil) { reservation in
        let file = try reservation.withCommit { try PinnedFile(path: path) }
        let result = try await operation(file)
        try reservation.withCommit { try file.verify() }
        return result
      }
    }
  }
  public final class FileReservation: Sendable {
    private let owner: FileRegistration
    private let location: Keys.Location
    private let original: Keys.Identity?
    private let lifetime: CloudArrivalWriteLifetime
    private let reserved: BackendArrivalB1FileAuthority.ArrivalOwnerReservation
    fileprivate init(owner: FileRegistration, location: Keys.Location, original: Keys.Identity?,
      lifetime: CloudArrivalWriteLifetime, reserved: BackendArrivalB1FileAuthority.ArrivalOwnerReservation) {
      self.owner = owner
      self.location = location
      self.original = original
      self.lifetime = lifetime
      self.reserved = reserved
    }
    fileprivate func canReplace(_ incoming: Keys.Record, _ expected: Keys.Record) throws -> Bool {
      // The retained revision owner decides ancestry and normalized stamps, including
      // concurrent changes. This adapter cannot replace that policy with direct parents.
      try owner.replacement(incoming, expected)
    }
    public func withCommit<T>(_ operation: () throws -> T) throws -> T {
      if let authority = mutationAuthority, authority.account !== lifetime { throw Failure.changed }
      if let lease = keeperLease, lease.account !== lifetime { throw Failure.changed }
      return try reserved.withCommit {
        try withCurrentOwnerMutationInsideAccount {
          try owner.binding.check()
          guard try owner.state(location, original) == .required else { throw ArrivalReceiveFailure.ownerBusy }
          return try operation()
        }
      }
    }
  }
  private final class FileDestination: @unchecked Sendable {
    struct Fingerprint: Equatable, Sendable { let bytes: Int64; let hash: String }
    private let parent: Int32
    private let path: String
    private let staged: Int32
    private let leaf: String
    private let temporary = ".td-key-" + UUID().uuidString.lowercased()
    private var closed = false
    init(path: String) throws {
      self.path = path
      let url = URL(fileURLWithPath: path)
      leaf = url.lastPathComponent
      var folder = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard folder >= 0 else { throw Failure.ownerUnavailable }
      do {
        for part in url.deletingLastPathComponent().path.split(separator: "/") {
          var next = openat(folder, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          if next < 0, errno == ENOENT {
            guard mkdirat(folder, String(part), 0o700) == 0 else { throw ArrivalReceiveFailure.diskIO }
            guard fsync(folder) == 0 else { throw ArrivalReceiveFailure.diskIO }
            next = openat(folder, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          }
          guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
          Darwin.close(folder)
          folder = next
        }
        let descriptor = openat(folder, temporary, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ArrivalReceiveFailure.diskIO }
        staged = descriptor
        parent = folder
      } catch { Darwin.close(folder); throw error }
    }
    deinit { close() }
    func close() {
      guard !closed else { return }
      closed = true
      unlinkat(parent, temporary, 0)
      Darwin.close(staged)
      Darwin.close(parent)
    }
    func current() throws -> Fingerprint? {
      try verifyParent()
      var info = stat()
      guard fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return nil }
        throw ArrivalReceiveFailure.diskIO
      }
      guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw ArrivalPathFailure.unsafeParent }
      let descriptor = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw ArrivalPathFailure.unsafeParent }
      defer { Darwin.close(descriptor) }
      return try fingerprint(descriptor)
    }
    func write(_ bytes: Data, offset: Int64) throws {
      try verifyParent()
      try bytes.withUnsafeBytes { buffer in
        var written = 0
        while written < buffer.count {
          let count = pwrite(staged, buffer.baseAddress?.advanced(by: written), buffer.count - written, off_t(offset + Int64(written)))
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw ArrivalReceiveFailure.diskIO }
          written += count
        }
      }
    }
    func commit(_ material: Keys.Sealed, expecting before: Fingerprint?) throws {
      let desired = Fingerprint(bytes: material.rawBytes, hash: material.rawSha256)
      guard try fingerprint(staged) == desired else { throw ArrivalFailure.checksumMismatch }
      guard fchmod(staged, 0o600) == 0, fsync(staged) == 0 else { throw ArrivalReceiveFailure.diskIO }
      guard try current() == before else { throw Failure.changed }
      if before == nil {
        guard linkat(parent, temporary, parent, leaf, 0) == 0 else { throw Failure.changed }
        guard unlinkat(parent, temporary, 0) == 0 else { throw ArrivalReceiveFailure.diskIO }
      } else {
        guard renameat(parent, temporary, parent, leaf) == 0 else { throw ArrivalReceiveFailure.diskIO }
      }
      guard fsync(parent) == 0 else { throw ArrivalReceiveFailure.diskIO }
      try verify(material)
    }
    func verify(_ material: Keys.Sealed) throws {
      let descriptor = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard descriptor >= 0 else { throw ArrivalReceiveFailure.ownerVerification }
      defer { Darwin.close(descriptor) }
      guard fsync(descriptor) == 0, fsync(parent) == 0 else { throw ArrivalReceiveFailure.diskIO }
      guard try current() == Fingerprint(bytes: material.rawBytes, hash: material.rawSha256) else { throw ArrivalFailure.checksumMismatch }
      var info = stat()
      guard fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & 0o777 == 0o600 else { throw ArrivalReceiveFailure.ownerVerification }
    }
    private func verifyParent() throws {
      var named = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard named >= 0 else { throw ArrivalReceiveFailure.diskIO }
      defer { Darwin.close(named) }
      for component in URL(fileURLWithPath: path).deletingLastPathComponent().path.split(separator: "/") {
        let next = openat(named, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
        Darwin.close(named)
        named = next
      }
      var pinned = stat(), current = stat()
      guard fstat(parent, &pinned) == 0, fstat(named, &current) == 0,
        pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else { throw Failure.changed }
    }
    private func fingerprint(_ descriptor: Int32) throws -> Fingerprint {
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw Failure.changed }
      var digest = SHA256()
      var offset: Int64 = 0
      while offset < info.st_size {
        var bytes = Data(count: Int(min(Int64(CloudArrivalBundle.readBufferBytes), Int64(info.st_size) - offset)))
        let maximum = bytes.count
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, maximum, off_t(offset)) }
        guard count == maximum else { throw Failure.changed }
        digest.update(data: bytes)
        offset += Int64(count)
      }
      var after = stat()
      guard fstat(descriptor, &after) == 0, after.st_size == info.st_size,
        after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec, after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
        after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec, after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { throw Failure.changed }
      return .init(bytes: offset, hash: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
  }

  public final class PinnedFile: @unchecked Sendable {
    private let descriptor: Int32
    private let path: String
    private let original: stat
    public let rawBytes: Int64
    fileprivate init(path: String) throws {
      let descriptor = try Self.openRegular(path)
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_nlink == 1, info.st_size >= 0 else { Darwin.close(descriptor); throw Failure.changed }
      self.descriptor = descriptor
      self.path = path
      original = info
      rawBytes = Int64(info.st_size)
    }
    deinit { Darwin.close(descriptor) }
    public func verify() throws {
      var current = stat()
      let named = try Self.openRegular(path)
      defer { Darwin.close(named) }
      var target = stat()
      guard fstat(descriptor, &current) == 0, fstat(named, &target) == 0,
        target.st_dev == original.st_dev, target.st_ino == original.st_ino,
        current.st_dev == original.st_dev, current.st_ino == original.st_ino,
        current.st_size == original.st_size, current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
        current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
        current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
        current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw Failure.changed }
    }
    public func read(offset: Int64, maximumBytes: Int) throws -> Data {
      guard offset >= 0, offset <= rawBytes, maximumBytes >= 0,
        maximumBytes <= CloudWire.maximumPlainChunkBytes else { throw Failure.invalidPackage }
      try verify()
      var result = Data(count: Int(min(Int64(maximumBytes), rawBytes - offset)))
      let maximum = result.count
      let count = result.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, maximum, off_t(offset)) }
      guard count == maximum else { throw Failure.changed }
      try verify()
      return result
    }
    private static func openRegular(_ path: String) throws -> Int32 {
      var parent = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard parent >= 0 else { throw Failure.ownerUnavailable }
      defer { Darwin.close(parent) }
      let url = URL(fileURLWithPath: path)
      for part in url.deletingLastPathComponent().path.split(separator: "/") {
        let next = openat(parent, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
        Darwin.close(parent)
        parent = next
      }
      let fd = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.ownerUnavailable }
      return fd
    }
  }

  public static func capturePorts(paths: BackendArrivalPaths,
    disposition: @escaping @Sendable (PortablePath) async throws -> Keys.Admission,
    seal: @escaping @Sendable (Keys.Location) async throws -> Keys.Sealed,
    identity: @escaping @Sendable (Keys.Location, Keys.Sealed) async throws -> Keys.Identity,
    configuration: @escaping @Sendable (String) throws -> Data = Keys.Disk.read) -> Keys.CapturePorts {
    .init(disposition: disposition, seal: seal, identity: identity, ssh: { location in
      guard location.format == .ssh else { throw Failure.invalidPackage }
      let path = try paths.project(location.file)
      let bytes = try configuration(path)
      let parsed = try BackendArrivalSSH.capture(bytes, paths: paths,
        relativeTo: URL(fileURLWithPath: path).deletingLastPathComponent().path)
      return .init(configuration: parsed, rawSha256: Keys.Disk.hash(bytes))
    })
  }

  /// Conventional roots are optional on a Mac without Xcode. A disappeared configured root is
  /// unavailable; neither case removes a known published profile from the capture union.
  public static func provisioningDiscovery(paths: BackendArrivalPaths, configured: [PortablePath],
    excluded: @escaping @Sendable (PortablePath) -> Bool,
    node: @escaping @Sendable (String) throws -> Keys.Node = Keys.Disk.node,
    children: @escaping @Sendable (String) throws -> [String] = Keys.Disk.children) throws -> Profiles.Discovery {
    guard configured.allSatisfy({ !$0.segments.isEmpty }) else { throw ArrivalPathFailure.unsafeParent }
    let conventional = try Profiles.conventionalRoots()
    let roots = Array(Set(conventional + configured)).sorted { $0.template < $1.template }
    var found: Set<PortablePath> = []
    var waiting: [Keys.Waiting] = []
    func walk(_ path: PortablePath, required: Bool) {
      guard !excluded(path), !Keys.excludedAuthentication(path) else { return }
      do {
        let local = try paths.project(path)
        switch try node(local) {
        case .directory:
          for name in try children(local).sorted() {
            guard PortablePath.validSegment(name) else { throw Failure.invalidPackage }
            try walk(PortablePath(anchor: path.anchor, projectId: path.projectId,
              rootId: path.rootId, segments: path.segments + [name]), required: true)
          }
        case .file:
          let name = path.segments.last?.lowercased() ?? ""
          if name.hasSuffix(".mobileprovision") || name.hasSuffix(".provisionprofile") { found.insert(path) }
        case .missing:
          if required { waiting.append(.init(file: path, reason: .unreadable)) }
        case .symbolicLink, .other: waiting.append(.init(file: path, reason: .unsafePath))
        }
      } catch { waiting.append(.init(file: path, reason: .unreadable)) }
    }
    for root in roots { walk(root, required: configured.contains(root)) }
    return .init(files: found.sorted { $0.template < $1.template }, waiting: waiting)
  }

  /// The caller supplies the existing writer lease via LooseOwner.withWriter. The same account
  /// lifetime fences the synchronous filesystem mutation, after the asynchronous secret open.
  /// This uses the component's small-file helper; larger assets use the existing bulk owner.
  public static func commitLoose(_ record: Keys.Record, paths: BackendArrivalPaths,
    open: @Sendable (Keys.Sealed) async throws -> Data) async throws -> Keys.Outcome {
    try record.validate()
    guard record.location.format != .managedKeychain,
      let lifetime = CloudArrivalWriteLifetime.current else { throw Failure.ownerUnavailable }
    let bytes = try await open(record.sealed)
    try lifetime.check()
    guard Int64(bytes.count) == record.sealed.rawBytes,
      Keys.Disk.hash(bytes) == record.sealed.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    return try withCurrentOwnerMutation {
      let destination = try paths.project(record.location.file)
      switch record.location.format {
      case .ssh:
        guard let configuration = record.ssh else { throw Failure.invalidPackage }
        let merged = try BackendArrivalSSH.place(configuration, at: destination, paths: paths)
        guard merged.conflicts.isEmpty else { return .keptVersion }
        return merged.added == 0 ? .alreadyPresent : .applied
      case .knownHosts:
        switch try Keys.Disk.node(destination) {
        case .missing: return try Keys.Disk.add(bytes, to: destination, expected: record.sealed)
        case .file:
          let current = try Keys.Disk.read(destination)
          let merged = try BackendArrivalSSH.mergeKnownHosts(existing: current, incoming: bytes)
          if merged == current { return .alreadyPresent }
          try Keys.Disk.replaceConfiguration(merged, at: destination, expecting: current)
          return .applied
        case .directory, .symbolicLink, .other: throw ArrivalPathFailure.unsafeParent
        }
      case .bytes: return try Keys.Disk.add(bytes, to: destination, expected: record.sealed)
      case .logical, .managedKeychain: throw Failure.unsupported
      }
    }
  }

  /// Scoped deletion adapters are handed to the actual kind/manual owner. W8 remains the sole
  /// global receiver removal callback; this function registers neither a callback nor a Bin tool.
  public static func removalPorts<Value: Sendable>(_ ports: Signing.RemovalPorts<Value>,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void) -> Signing.RemovalPorts<Value> {
    .init(place: ports.place, withWriter: { operation in
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await ports.withWriter {
          try lifetime.check()
          try await check()
          let result = try await operation()
          try await check()
          try lifetime.check()
          return result
        }
      }
    }, retain: { value, removal in
      try await check()
      try lifetime.check()
      try await ports.retain(value, removal)
      try await check()
      try lifetime.check()
    }, apply: { value, removal in
      try await check()
      try lifetime.check()
      return try await ports.apply(value, removal)
    }, verify: { value, removal, outcome in
      try await check()
      try lifetime.check()
      return try await ports.verify(value, removal, outcome)
    })
  }

  public actor Session: ArrivalSourcePort, ArrivalPlacementPort {
    private let bindings: Bindings
    private let lifetime: CloudArrivalWriteLifetime
    private let attachmentLifetime = CloudArrivalWriteLifetime()
    private let current: @Sendable () async throws -> Void
    private let unlock: @Sendable () async throws -> Int
    private let changed: @Sendable () async -> Void
    private var stopped = false
    private var capturing = false
    private var starting = false
    private var observation: Task<Void, Never>?
    private var stopObserving: (@Sendable () async -> Void)?
    private var sources: [String: (ArrivalEntry, Data)] = [:]
    private var sourceOriginals: [String: (ArrivalEntry, ArrivalPinnedRangeStage.Original)] = [:]
    private var rangeStages: [String: (ArrivalEntry, String)] = [:]
    public private(set) var stageCleanupFailures = 0
    private var live: [String: ArrivalEntry] = [:]
    private var hasSnapshot = false
    private var observationNeedsRetry = false
    private var lastSourceScanComplete: Bool?
    private var catalogRevision = UUID()
    private var reserving: Set<String> = []
    private var staged: [String: (ArrivalEntry, Data)] = [:]
    private var committing: Set<String> = []

    public init(bindings: Bindings, lifetime: CloudArrivalWriteLifetime,
      check: @escaping @Sendable () async throws -> Void,
      unlock: @escaping @Sendable () async throws -> Int,
      changed: @escaping @Sendable () async -> Void) {
      self.bindings = bindings
      self.lifetime = lifetime
      self.current = check
      self.unlock = unlock
      self.changed = changed
    }
    private func check() async throws {
      try lifetime.check()
      try attachmentLifetime.check()
      guard !stopped else { throw CancellationError() }
      try await current()
      try lifetime.check()
      try attachmentLifetime.check()
      guard !stopped else { throw CancellationError() }
    }
    private func key(_ entry: ArrivalEntry) -> String { entry.recordId + "\n" + entry.versionId }

    public func start() async throws {
      try await check()
      guard observation == nil, !starting else { return }
      starting = true
      defer { starting = false }
      let subscription = try await bindings.changes()
      do { try await check() }
      catch {
        await subscription.stop()
        await stop()
        throw error
      }
      stopObserving = subscription.stop
      observationNeedsRetry = false
      let stream = subscription.events
      observation = Task { [weak self] in
        for await _ in stream {
          guard !Task.isCancelled, let self else { return }
          do { try await self.sourceChanged() }
          catch is CancellationError { return }
          catch { await self.observationEnded(); return }
        }
        await self?.observationEnded()
      }
    }
    private func observationEnded() async {
      guard !stopped else { return }
      observation = nil
      observationNeedsRetry = true
      let unsubscribe = stopObserving
      stopObserving = nil
      await unsubscribe?()
    }
    public func sourceChanged() async throws {
      try await check()
      await changed()
      try await check()
    }
    public func event(_ type: String) async throws {
      try await check()
      if ["connected", "reconnected", "wake", "secrets.changed", "arrival.changed", "sync-choices-changed"].contains(type) {
        if observationNeedsRetry { try await start() }
        try await sourceChanged()
      }
    }
    public func stop() async {
      guard !stopped else { await cleanupOwnStages(); return }
      stopped = true
      attachmentLifetime.invalidate()
      let observing = observation
      observing?.cancel()
      observation = nil
      let unsubscribe = stopObserving
      stopObserving = nil
      sources.removeAll()
      sourceOriginals.removeAll()
      await cleanupOwnStages()
      live.removeAll()
      hasSnapshot = false
      lastSourceScanComplete = nil
      reserving.removeAll()
      staged.removeAll()
      await unsubscribe?()
      await observing?.value
      await bindings.detach()
    }
    private func cleanupOwnStages() async {
      guard let ranges = bindings.ranges else { return }
      for (key, pending) in rangeStages {
        do {
          try await ranges.stage.abandon(stageId: pending.1)
          if rangeStages[key]?.1 == pending.1 { rangeStages.removeValue(forKey: key) }
        } catch {
          // stop cannot throw through Attachment.stop. Keep the exact failed handle for
          // a repeated drain and expose the failure count; never drain another owner's cache.
          stageCleanupFailures += 1
        }
      }
    }
    public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      try await check()
      guard index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
      try await bindings.catalog(index, result)
      try await check()
      catalogRevision = UUID()
      replaceLive(index.entries.filter { $0.kind == "keys" && $0.removed == nil },
        projectId: index.projectId, accountCatalogue: index.projectId == nil)
    }
    private func replaceLive(_ entries: [ArrivalEntry], projectId: String?, accountCatalogue: Bool = false) {
      if accountCatalogue { live.removeAll() }
      else { live = live.filter { $0.value.projectId != projectId } }
      for entry in entries where accountCatalogue || entry.projectId == projectId { live[key(entry)] = entry }
      hasSnapshot = true
      // Old source bytes are not a history/Bin reader. Manual versions remain with their owner.
      sources = sources.filter { live[$0.key] != nil }
      sourceOriginals = sourceOriginals.filter { live[$0.key] != nil }
    }
    public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition? {
      guard entry.kind == "keys" else { return nil }
      try await check()
      let state = try await bindings.entryDisposition(entry)
      try await check()
      return state
    }

    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await Self.withAuthority(account: lifetime, attachment: attachmentLifetime, finalCheck: bindings.finalMutationCheck, fences: bindings.mutationFences) {
        try await self.captureSnapshot(projectId: projectId, kind: kind)
      }
    }
    private func captureSnapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await check()
      guard kind == "keys", !capturing else { throw ArrivalReceiveFailure.ownerBusy }
      capturing = true
      let revision = catalogRevision
      defer { capturing = false }
      let epoch = try await unlock()
      try await check()
      guard epoch > 0 else { throw CloudFailure.secretsLocked }
      let known = try await bindings.known()
      for value in known { try value.validate() }
      guard Set(known.map { $0.identity.recordId }).count == known.count else { throw Failure.invalidPackage }
      var values = Dictionary(uniqueKeysWithValues: known.map { ($0.identity.recordId, $0) })
      func install(_ value: Value) throws {
        try value.validate()
        if let old = values[value.identity.recordId] {
          guard old.file == value.file else { throw Failure.changed }
          switch (old, value) {
          case (.file, .file), (.signing, .signing), (.provisioning, .provisioning), (.logical, .logical): break
          default: throw Failure.changed
          }
        }
        if let old = values[value.identity.recordId], old.identity.versionId == value.identity.versionId {
          switch (old, value) {
          case (.file(let before), .file(let after)):
            guard before.identity == after.identity, before.location == after.location,
              before.ssh == after.ssh, before.sealed.rawBytes == after.sealed.rawBytes,
              before.sealed.rawSha256 == after.sealed.rawSha256 else { throw Failure.changed }
            return
          default:
            guard old == value else { throw Failure.changed }
            return
          }
        }
        values[value.identity.recordId] = value
      }
      var complete = true
      do {
        let found = try await bindings.loose.discover()
        let rawLocations = found.locations.filter { $0.format != .managedKeychain }
        let safe = Keys.Discovery(locations: rawLocations, waiting: found.waiting,
          excluded: found.excluded + found.locations.count - rawLocations.count, unportable: found.unportable)
        let captured = await Keys.capture(safe, known: known.compactMap {
          if case .file(let value) = $0 { return value }; return nil
        }, keyEpoch: epoch, ports: bindings.loose.capture)
        complete = complete && captured.complete
        for value in captured.records { try install(.file(value)) }
      } catch { complete = false }
      try await check()
      let signing = await Signing.capture(known: known.compactMap {
        if case .signing(let value) = $0 { return value }; return nil
      }, keyEpoch: epoch, ports: bindings.signing.capture)
      complete = complete && signing.complete
      for value in signing.records { try install(.signing(value)) }
      try await check()
      let profiles = await Profiles.capture(known: known.compactMap {
        if case .provisioning(let value) = $0 { return value }; return nil
      }, keyEpoch: epoch, ports: bindings.provisioning.capture)
      complete = complete && profiles.complete
      for value in profiles.records { try install(.provisioning(value)) }
      for owner in bindings.logical {
        do {
          try await check()
          for value in try await owner.capture() {
            guard value.record.sourceId == owner.owner.store.sourceId else { throw Failure.invalidPackage }
            let wrapped = Value.logical(value)
            try wrapped.validate()
            switch try await owner.disposition(value) {
            case .required: try install(wrapped)
            case .notOnThisDevice, .onlyOnThisDevice, .syncOff: break
            }
          }
        } catch { complete = false }
      }
      var entries: [ArrivalEntry] = []
      for value in values.values.sorted(by: { $0.identity.recordId < $1.identity.recordId }) where value.file.projectId == projectId {
        do {
          try await check()
          if let ranges = bindings.ranges {
            let package = try PackageRanges(value: value, read: ranges.read)
            let entry = try await package.entry()
            let original = try await ranges.content.retain(entry: entry) { offset, maximum in
              try await self.check()
              return try await package.read(offset: offset, maximumBytes: maximum)
            }
            try await check()
            guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
              original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw Failure.changed }
            if let previous = sourceOriginals[key(entry)], previous.0 != entry || previous.1 != original { throw Failure.changed }
            sourceOriginals[key(entry)] = (entry, original)
            entries.append(entry)
            continue
          }
          let body: Data
          // Capture ports already respect local marks/choices. These refs belong to the
          // encrypted keeper's known Cloud revision, so preserving it never rereads an
          // intentionally absent local file or invents delete authority.
          var materials: [Material] = []
          for sealed in value.materials {
            let bytes = try await bindings.open(sealed)
            try await check()
            materials.append(.init(sealed: sealed, bytes: bytes))
          }
          let package = Package(value: value, materials: materials)
          try package.validate()
          body = try CloudWire.canonical(package)
          let entry = try Self.entry(package, body: body)
          if let previous = sources[key(entry)], previous.0 != entry || previous.1 != body { throw Failure.changed }
          sources[key(entry)] = (entry, body)
          entries.append(entry)
        } catch { complete = false }
      }
      try await check()
      guard catalogRevision == revision else { throw Failure.changed }
      lastSourceScanComplete = complete
      replaceLive(entries, projectId: projectId)
      return ArrivalSourceSnapshot(scanComplete: complete, entries: AsyncThrowingStream { continuation in
        for entry in entries { continuation.yield(entry) }
        continuation.finish()
      })
    }

    public static func entry(_ package: Package, body: Data) throws -> ArrivalEntry {
      try package.validate()
      guard try CloudWire.canonical(package) == body else { throw Failure.invalidPackage }
      let value = package.value
      let id = value.identity
      let entry = ArrivalEntry(kind: "keys", recordId: id.recordId,
        projectId: value.file.projectId, rootId: value.file.rootId,
        versionId: id.versionId, parents: id.parents, originDeviceId: id.originDeviceId,
        modifiedAt: id.modifiedAt, storageClass: .secrets, keyEpoch: value.epoch,
        platforms: [.macos, .windows, .ios, .android, .web], path: value.file,
        payloadType: "td-arrival-keys-1", payload: try value.metadata(),
        rawBytes: try ArrivalCounter(Int64(body.count)), rawSha256: Keys.Disk.hash(body), slices: [])
      try entry.validate()
      return entry
    }
    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await check()
      guard try await bindings.entryDisposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
      try await check()
      if let ranges = bindings.ranges {
        guard maximumBytes > 0, live[key(entry)] != nil,
          let saved = sourceOriginals[key(entry)], saved.0 == entry else { throw Failure.changed }
        let bytes = try await ranges.content.read(saved.1, offset: offset.value,
          maximumBytes: min(maximumBytes, CloudArrivalBundle.readBufferBytes))
        try await check()
        guard live[key(entry)] == entry, sourceOriginals[key(entry)]?.0 == entry else { throw Failure.changed }
        guard try await bindings.entryDisposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
        try await check()
        return bytes
      }
      guard maximumBytes > 0, live[key(entry)] != nil, let saved = sources[key(entry)], saved.0 == entry,
        offset.value <= Int64(saved.1.count) else { throw Failure.changed }
      let start = Int(offset.value)
      let count = min(maximumBytes, saved.1.count - start)
      return saved.1.subdata(in: start..<(start + count))
    }
    public func stage(entry: ArrivalEntry) async throws {
      try await check()
      try entry.validate()
      guard entry.kind == "keys", entry.storageClass == .secrets,
        entry.payloadType == "td-arrival-keys-1", entry.removed == nil,
        staged[key(entry)] == nil, rangeStages[key(entry)] == nil, !reserving.contains(key(entry)),
        !committing.contains(key(entry)) else { throw Failure.invalidPackage }
      reserving.insert(key(entry))
      defer { reserving.remove(key(entry)) }
      guard try await bindings.entryDisposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
      _ = try await unlock()
      try await check()
      if let ranges = bindings.ranges {
        let original = ArrivalPinnedRangeStage.Original(sourceId: entry.recordId, originalId: entry.versionId,
          rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256,
          storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
        let handle = try await ranges.stage.begin(original)
        do { try await check() }
        catch let failure {
          rangeStages[key(entry)] = (entry, handle)
          do {
            try await ranges.stage.abandon(stageId: handle)
            rangeStages.removeValue(forKey: key(entry))
          } catch { stageCleanupFailures += 1 }
          throw failure
        }
        rangeStages[key(entry)] = (entry, handle)
      } else { staged[key(entry)] = (entry, Data()) }
    }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await check()
      if let ranges = bindings.ranges {
        guard let pending = rangeStages[key(entry)], pending.0 == entry,
          !committing.contains(key(entry)) else { throw Failure.changed }
        try await ranges.stage.accept(stageId: pending.1, offset: offset.value, bytes: bytes)
        try await check()
        return
      }
      guard var pending = staged[key(entry)], pending.0 == entry,
        !committing.contains(key(entry)), offset.value == Int64(pending.1.count),
        Int64(bytes.count) <= entry.rawBytes.value - offset.value else { throw ArrivalFailure.invalidLayout }
      pending.1.append(bytes)
      staged[key(entry)] = pending
    }
    public func abandon(entry: ArrivalEntry) async throws {
      try await check()
      guard !committing.contains(key(entry)) else { throw ArrivalReceiveFailure.ownerBusy }
      if let ranges = bindings.ranges, let pending = rangeStages[key(entry)] {
        guard pending.0 == entry else { throw Failure.changed }
        try await ranges.stage.abandon(stageId: pending.1)
        rangeStages.removeValue(forKey: key(entry))
      }
      staged.removeValue(forKey: key(entry))
    }
    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await check()
      if let ranges = bindings.ranges { return try await commitRanges(entry, ranges: ranges) }
      guard let pending = staged[key(entry)], pending.0 == entry,
        !committing.contains(key(entry)), Int64(pending.1.count) == entry.rawBytes.value,
        Keys.Disk.hash(pending.1) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      committing.insert(key(entry))
      defer { committing.remove(key(entry)) }
      let package = try JSONDecoder().decode(Package.self, from: pending.1)
      try package.validate()
      let expected = try Self.entry(package, body: pending.1)
      // Slices belong to the common sender; every other field is bound to the received body.
      guard expected.recordId == entry.recordId, expected.versionId == entry.versionId,
        expected.parents == entry.parents, expected.originDeviceId == entry.originDeviceId,
        expected.modifiedAt == entry.modifiedAt, expected.path == entry.path,
        expected.projectId == entry.projectId, expected.rootId == entry.rootId,
        expected.keyEpoch == entry.keyEpoch, expected.platforms == entry.platforms,
        expected.payload == entry.payload, entry.normalizedSha256 == nil else { throw Failure.invalidPackage }
      let result = try await place(package)
      try await check()
      guard result.outcome == .applied || result.outcome == .alreadyPresent else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      staged.removeValue(forKey: key(entry))
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }

    private func commitRanges(_ entry: ArrivalEntry, ranges: Ranges) async throws -> ArrivalPlacementReceipt {
      guard let pending = rangeStages[key(entry)], pending.0 == entry,
        !committing.contains(key(entry)) else { throw Failure.changed }
      committing.insert(key(entry))
      defer { committing.remove(key(entry)) }
      let original = try await ranges.stage.finish(stageId: pending.1)
      guard original.sourceId == entry.recordId, original.originalId == entry.versionId,
        original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
        original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw Failure.changed }
      try await check()
      let package = try await PackageRanges.decode(entry: entry) { offset, maximum in
        try await self.check()
        return try await ranges.stage.read(stageId: pending.1, offset: offset, maximumBytes: maximum)
      }
      guard try await bindings.entryDisposition(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
      // Retain the independently verified body before the real owner's activation. This
      // also makes a lost final acknowledgement retryable without the sending computer.
      let retained = try await ranges.content.retain(entry: entry) { offset, maximum in
        try await self.check()
        return try await ranges.stage.read(stageId: pending.1, offset: offset, maximumBytes: maximum)
      }
      guard retained.rawBytes == entry.rawBytes.value, retained.rawSha256 == entry.rawSha256,
        retained.storageClass == entry.storageClass, retained.keyEpoch == entry.keyEpoch else { throw Failure.changed }
      let result = try await place(package.value, retain: { try await ranges.retain(package) })
      try await check()
      guard result.outcome == .applied || result.outcome == .alreadyPresent else { throw ArrivalReceiveFailure.ownerVerification }
      try await ranges.content.registerAuthored(entry: entry, original: retained)
      try await check()
      sourceOriginals[key(entry)] = (entry, retained)
      // Finish/retain/register precede releasing only this attachment's transfer handle.
      try await ranges.stage.abandon(stageId: pending.1)
      rangeStages.removeValue(forKey: key(entry))
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }

    private func guardedWriter(_ writer: @escaping Signing.Writer, value: Value,
      retain: @escaping @Sendable () async throws -> Void) -> Signing.Writer {
      let bindings = bindings
      let lifetime = lifetime
      let attachment = attachmentLifetime
      return { operation in
        try await Self.withAuthority(account: lifetime, attachment: attachment, finalCheck: bindings.finalMutationCheck, fences: bindings.mutationFences) {
          try await writer {
            try await self.check()
            guard try await bindings.disposition(value) == .required else { throw ArrivalReceiveFailure.ownerBusy }
            try await retain()
            try await self.check()
            let result = try await operation()
            try await self.check()
            return result
          }
        }
      }
    }

    private func place(_ package: Package) async throws -> Signing.Placement {
      try await place(package.value, retain: { try await self.bindings.retain(package) })
    }
    private func place(_ value: Value, retain: @escaping @Sendable () async throws -> Void) async throws -> Signing.Placement {
      let bindings = bindings
      let check: @Sendable () async throws -> Void = { try await self.check() }
      switch value {
      case .file(let record):
        let write = guardedWriter(bindings.loose.withWriter, value: value, retain: retain)
        return try await write {
          let results = await Keys.place([record], ports: bindings.loose.place)
          guard let result = results.first else { throw Failure.invalidPackage }
          switch result.outcome {
          case .applied, .alreadyPresent:
            return .init(recordId: record.identity.recordId, outcome: result.outcome == .applied ? .applied : .alreadyPresent)
          case .keptVersion, .suppressed, .waiting:
            return .init(recordId: record.identity.recordId, outcome: .waiting)
          }
        }
      case .signing(let record):
        let p = bindings.signing.place
        let ports = Signing.PlacePorts(paths: p.paths, isMac: p.isMac,
          disposition: { value in try await self.ownerCall { try await p.disposition(value) } },
          retain: { value in try await self.ownerCall { try await p.retain(value) } },
          withWriter: guardedWriter(p.withWriter, value: value, retain: retain),
          exists: { path in try await self.ownerCall { try await p.exists(path) } },
          managedPassword: { create in try await self.ownerCall { try await p.managedPassword(create) } },
          createIsolated: { path, reference in try await self.ownerCall { try await p.createIsolated(path, reference) } },
          open: { sealed in try await self.ownerCall { try await p.open(sealed) } },
          materializePassword: { sealed in try await self.ownerCall { try await p.materializePassword(sealed) } },
          secure: { path, mode in try await self.ownerCall { try await p.secure(path, mode) } },
          stage: { bytes in
            try await check()
            let staged = try await p.stage(bytes)
            do { try await check() }
            catch { try await p.discard(staged); throw error }
            return staged
          },
          // Cleanup owns an exclusive handle, so it must still run after account cancellation.
          discard: p.discard,
          security: { command in try await self.ownerCall { try await p.security(command) } })
        return await Signing.importIdentity(record, ports: ports)
      case .provisioning(let record):
        let p = bindings.provisioning.place
        let ports = Profiles.PlacePorts(paths: p.paths, isMac: p.isMac,
          disposition: { value in try await self.ownerCall { try await p.disposition(value) } },
          withWriter: guardedWriter(p.withWriter, value: value, retain: retain),
          retain: { value in try await self.ownerCall { try await p.retain(value) } },
          open: { sealed in try await self.ownerCall { try await p.open(sealed) } },
          commit: { value, bytes, path in try await self.ownerCall { try await p.commit(value, bytes, path) } })
        guard let result = await Profiles.place([record], ports: ports).first else { throw Failure.invalidPackage }
        return result
      case .logical(let record):
        let matches = bindings.logical.filter { $0.owner.store.sourceId == record.record.sourceId }
        guard matches.count == 1, let owner = matches.first else { throw Failure.ownerUnavailable }
        let write = guardedWriter(owner.withWriter, value: value, retain: retain)
        return try await write {
          guard try await owner.disposition(record) == .required else { throw ArrivalReceiveFailure.ownerBusy }
          let result: CloudApplyStatus
          if let mergeOriginal = owner.mergeOriginal { result = try await mergeOriginal(record) }
          else { result = try await owner.owner.place(record.record, version: record.identity.versionId) }
          guard result == .applied || result == .alreadyPresent else { throw ArrivalReceiveFailure.ownerVerification }
          return .init(recordId: record.identity.recordId, outcome: result == .applied ? .applied : .alreadyPresent)
        }
      }
    }

    public func attachment() -> BackendArrivalComposition.Attachment {
      let manual = bindings.manual
      let guardedManual = BackendArrivalComposition.ManualAccess(owners: {
        try await self.check()
        let owners = try await manual.owners()
        try await self.check()
        return owners.mapValues { ManualOwner(session: self, owner: $0) as any CloudDeleteOwning }
      }, contents: {
        try await self.check()
        let rows = try await manual.contents()
        try await self.check()
        return rows
      }, open: { id, version in
        try await self.check()
        let bytes = try await manual.open(id, version)
        try await self.check()
        return bytes
      }, useVersion: { id, version in
        try await self.check()
        try await Self.withAuthority(account: self.lifetime, attachment: self.attachmentLifetime, finalCheck: self.bindings.finalMutationCheck, fences: self.bindings.mutationFences) {
          try await manual.useVersion(id, version)
        }
        try await self.check()
      })
      return .init(id: "w3", sourceKinds: ["keys"], placementKinds: ["keys"],
        payloadTypes: ["td-arrival-keys-1"], source: self, placement: self,
        disposition: { try await self.disposition($0) },
        start: { try await self.start() }, event: { try await self.event($0) },
        catalog: { try await self.catalog($0, result: $1) },
        action: { action, _ in
          guard case .retry(let kind, let project) = action, kind == "keys", project == nil else { return false }
          try await self.start()
          try await self.sourceChanged()
          return true
        }, manual: guardedManual, tools: { try await self.tools(access: $0) }, stop: { await self.stop() })
    }

    private static func withAuthority<T: Sendable>(account: CloudArrivalWriteLifetime,
      attachment: CloudArrivalWriteLifetime, finalCheck: @escaping @Sendable () throws -> Void,
      fences: [CloudArrivalWriteLifetime], operation: @Sendable () async throws -> T) async throws -> T {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        try await BackendArrivalW3Keys.$ownerMutationCheck.withValue(finalCheck) {
          try await BackendArrivalW3Keys.$additionalOwnerFences.withValue(fences) {
            try await CloudArrivalWriteLifetime.$current.withValue(account, operation: operation)
          }
        }
      }
    }

    private func ownerCall<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
      try await check()
      let result = try await operation()
      try await check()
      return result
    }

    private func manualCall<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
      try await check()
      let result = try await Self.withAuthority(account: lifetime, attachment: attachmentLifetime, finalCheck: bindings.finalMutationCheck, fences: bindings.mutationFences) {
        try await operation()
      }
      try await check()
      return result
    }

    private struct ManualOwner: CloudDeleteOwning {
      let session: Session
      let owner: any CloudDeleteOwning
      func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
        try await session.manualCall { try await owner.deleteItems(items, scope: scope, by: actor) }
      }
      func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        try await session.manualCall { try await owner.bringBack(items, to: destination) }
      }
      func notHere() async throws -> [CloudNotHereItem] {
        try await session.manualCall { try await owner.notHere() }
      }
      func binGroups() async throws -> [CloudBinGroup] {
        try await session.manualCall { try await owner.binGroups() }
      }
      func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
        try await session.manualCall { try await owner.putBackGroup(group) }
      }
      func deleteForGood(_ items: [CloudDeleteItem]) async throws {
        try await session.manualCall { try await owner.deleteForGood(items) }
      }
      func canDeleteEverywhere() async -> Bool {
        do { return try await session.manualCall { await owner.canDeleteEverywhere() } }
        catch { return false }
      }
    }

    public func tools(access: BackendDeckToolsAppAccess) throws -> [BackendDeckToolsDefinition] {
      try ["cloud.arrival.keys.status", "cloud.arrival.keys.retry"].map { id in
        let mutation = id.hasSuffix("retry")
        let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
          description: mutation ? "Retry key arrival." : "Read key arrival status.",
          inputSchema: .object([
            .init("type", .string("object")),
            .init("properties", .object([])),
            .init("additionalProperties", .bool(false))
          ]), tier: mutation ? .act : .read)
        return BackendDeckToolsDefinition(spec: spec, title: mutation ? "Retry key arrival" : "Key arrival") { context, arguments in
          try await self.invoke(spec: spec, context: context, arguments: arguments, access: access)
        }
      }
    }
    private func invoke(spec: BackendMCPTool, context: BackendMCPCallContext,
      arguments: NativeRPCValue, access: BackendDeckToolsAppAccess) async throws -> BackendMCPToolReply {
      try await check()
      guard arguments.fields?.isEmpty == true,
        context.allowedTools.contains(spec.id) || context.allowedTools.contains(spec.wireName),
        context.allowedTiers.contains(spec.tier), !context.cancellation.isCancelled else {
        throw NativeRPCError(code: "not-granted", message: "Key arrival access is not available.")
      }
      _ = try await access.caller(context)
      let scope = try await bindings.toolScope(context, arguments)
      guard !scope.revision.isEmpty else { throw Failure.ownerUnavailable }
      let mutation = spec.id.hasSuffix("retry")
      try await access.authorize(context, spec.id, arguments, spec.tier,
        mutation ? "Retry key arrival" : "Read key arrival status", mutation)
      try await check()
      guard !context.cancellation.isCancelled,
        try await bindings.toolScope(context, arguments) == scope else { throw CancellationError() }
      let output: NativeRPCValue
      if mutation {
        // Reconciliation still uses the common publisher and actual owners; this cannot invoke
        // a manual version/Bin action or select a historical generation.
        try await start()
        try await bindings.toolRetry(context, scope)
        output = .object([.init("requested", .bool(true))])
      } else {
        let count = live.values.filter { scope.records.contains($0.recordId) }.count
        output = .object([
          .init("knownItems", .number(Double(count))), .init("hasSnapshot", .bool(hasSnapshot)),
          .init("observationNeedsRetry", .bool(observationNeedsRetry)),
          .init("lastSourceScanComplete", lastSourceScanComplete.map(NativeRPCValue.bool) ?? .null)
        ])
      }
      try await check()
      guard !context.cancellation.isCancelled else { throw CancellationError() }
      try await access.record(context, spec.id, arguments, .object([.init("operation", .string(spec.id))]))
      try await check()
      guard !context.cancellation.isCancelled,
        try await bindings.toolScope(context, arguments) == scope else { throw CancellationError() }
      return .value(output)
    }
  }
}
