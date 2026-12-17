import Foundation
import CryptoKit

public struct ArrivalBundleContext: Sendable {
  public let subject: String
  public let bundleId: String
  public let projectId: String?
  public let kind: String
  public let storageClass: CloudStorageClass
  public let keyEpoch: Int
  public let createdBy: String
  public let createdAt: Int64
  public let format: String
  public init(subject: String, projectId: String?, kind: String, storageClass: CloudStorageClass,
    keyEpoch: Int, createdBy: String, createdAt: Int64, format: String = CloudArrivalWire.bundleFormat) {
    self.subject = subject
    self.bundleId = UUID().uuidString.lowercased()
    self.projectId = projectId
    self.kind = kind
    self.storageClass = storageClass
    self.keyEpoch = keyEpoch
    self.createdBy = createdBy
    self.createdAt = createdAt
    self.format = format
  }
}

public struct ArrivalSealedBundle: Sendable {
  public let descriptor: ArrivalDescriptor
  /// Persist these exact bytes for retries; never call seal again for a retry.
  public let ciphertext: Data
  public init(descriptor: ArrivalDescriptor, ciphertext: Data) {
    self.descriptor = descriptor
    self.ciphertext = ciphertext
  }
}
public struct ArrivalOpenedBundle: Sendable {
  public let manifest: [ArrivalManifestSlice]
  public let payload: Data
}

/// One codec per fresh bundle id. No source, key owner, network or disk is touched by construction.
public actor CloudArrivalBundle {
  public typealias Read = @Sendable (_ offset: Int64, _ maximumBytes: Int) async throws -> Data
  public typealias IndexLineValidator = @Sendable (_ canonicalLine: Data, _ first: Bool) throws -> Void
  public typealias PartSink = @Sendable (_ part: ArrivalPart, _ ciphertext: Data) async throws -> Void
  public static let readBufferBytes = 262_144
  public static let maximumPlainPartBytes = CloudArrivalWire.maximumPartBytes - 16
  // Reserving the full manifest limit lets large-file slices be planned without rereading a source.
  public static let maximumFileSliceBytes = maximumPlainPartBytes - 16 - CloudArrivalWire.maximumManifestBytes
  public let context: ArrivalBundleContext
  private var used = false

  public init(context: ArrivalBundleContext) { self.context = context }

  /// Small files can share this one manifest and payload reader. Only one sealed part is buffered.
  public func seal(manifest: [ArrivalManifestSlice], rootKey: Data, signer: @escaping CloudSyncSigner,
    read: Read) async throws -> ArrivalSealedBundle {
    try begin()
    guard context.format == CloudArrivalWire.bundleFormat else { throw ArrivalFailure.unsupportedFormat }
    let encoded = try CloudArrivalWire.encode(manifest, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let payloadLength = try Self.validateManifest(manifest)
    guard payloadLength <= Int64(Self.maximumPlainPartBytes - 16 - encoded.count) else { throw ArrivalFailure.invalidLayout }
    var plain = Data("TDARV002".utf8)
    var size = UInt64(encoded.count).bigEndian
    withUnsafeBytes(of: &size) { plain.append(contentsOf: $0) }
    plain.append(encoded)
    defer { plain.resetBytes(in: 0..<plain.count) }
    let payloadStart = plain.count
    try await Self.readExactly(length: payloadLength, read: read) { plain.append($0) }
    try Self.verifySlices(manifest, payload: plain.subdata(in: payloadStart..<plain.count))
    let sealed = try Self.encrypt(plain, context: context, n: 1, rootKey: rootKey)
    let descriptor = try await signed(parts: [sealed.part], manifestSha256: CloudSecretsCrypto.hash(encoded), signer: signer)
    return .init(descriptor: descriptor, ciphertext: sealed.ciphertext)
  }

  /// Logical files have no size cap. Each iteration emits one independent final bundle object.
  /// The caller supplies a snapshot reader; a changed source fails its expected raw hash at the receiver.
  public static func sealFile(entryId: String, versionId: String, length: ArrivalCounter,
    context: @Sendable () -> ArrivalBundleContext, rootKey: Data, signer: @escaping CloudSyncSigner,
    read: Read, emit: @Sendable (ArrivalSealedBundle, ArrivalManifestSlice) async throws -> Void) async throws {
    try CloudArrivalWire.recordId(entryId)
    try CloudArrivalWire.uuid(versionId)
    var offset: Int64 = 0
    let template = context()
    while offset < length.value {
      try Task.checkCancellation()
      let count = min(Int64(maximumFileSliceBytes), length.value - offset)
      var payload = Data()
      payload.reserveCapacity(Int(count))
      let base = offset
      try await readExactly(length: count, read: { position, maximum in try await read(base + position, maximum) }) { payload.append($0) }
      let slice = ArrivalManifestSlice(entryId: entryId, versionId: versionId, fileOffset: try .init(offset),
        partOffset: .zero, length: try .init(count), sha256: CloudSecretsCrypto.hash(payload))
      let bytes = payload
      let fresh = ArrivalBundleContext(subject: template.subject, projectId: template.projectId, kind: template.kind,
        storageClass: template.storageClass, keyEpoch: template.keyEpoch, createdBy: template.createdBy,
        createdAt: template.createdAt, format: template.format)
      let bundle = try await CloudArrivalBundle(context: fresh).seal(manifest: [slice], rootKey: rootKey, signer: signer,
        read: { position, maximum in bytes.subdata(in: Int(position)..<min(bytes.count, Int(position) + maximum)) })
      payload.resetBytes(in: 0..<payload.count)
      try await emit(bundle, slice)
      offset += count
    }
    // Empty files deliberately produce no payload; their Entry is still published in the index.
  }

  /// Large NDJSON indexes are independently sealed, equal-size parts, with a smaller final part.
  /// The producer supplies canonical newline-terminated lines; the codec never collects the whole index.
  public func sealIndex(rootKey: Data, signer: @escaping CloudSyncSigner, read: Read,
    validateLine: IndexLineValidator? = nil, emit: PartSink) async throws -> ArrivalDescriptor {
    try begin()
    guard context.format == CloudArrivalWire.indexFormat else { throw ArrivalFailure.unsupportedFormat }
    var parts: [ArrivalPart] = []
    var offset: Int64 = 0
    var digest = SHA256()
    var line = Data()
    var firstLine = true
    var lastEntryKey: [String]?
    while true {
      var plain = Data()
      plain.reserveCapacity(Self.maximumPlainPartBytes)
      defer { plain.resetBytes(in: 0..<plain.count) }
      while plain.count < Self.maximumPlainPartBytes {
        try Task.checkCancellation()
        let chunk = try await read(offset + Int64(plain.count), min(Self.readBufferBytes, Self.maximumPlainPartBytes - plain.count))
        guard chunk.count <= min(Self.readBufferBytes, Self.maximumPlainPartBytes - plain.count) else { throw ArrivalFailure.invalidLayout }
        if chunk.isEmpty { break }
        for byte in chunk {
          if byte == 10 {
            try Self.validateIndexLine(line, first: firstLine, projectId: context.projectId, ownerValidator: validateLine, lastKey: &lastEntryKey)
            firstLine = false
            line.removeAll(keepingCapacity: true)
          } else {
            guard line.count < CloudArrivalWire.maximumManifestBytes else { throw ArrivalFailure.invalidLayout }
            line.append(byte)
          }
        }
        plain.append(chunk)
      }
      if plain.isEmpty { break }
      guard parts.count < CloudArrivalWire.maximumParts else { throw ArrivalFailure.invalidLayout }
      digest.update(data: plain)
      let sealed = try Self.encrypt(plain, context: context, n: parts.count + 1, rootKey: rootKey)
      parts.append(sealed.part)
      try await emit(sealed.part, sealed.ciphertext)
      offset += Int64(plain.count)
      if plain.count < Self.maximumPlainPartBytes { break }
    }
    guard !firstLine, line.isEmpty else { throw ArrivalFailure.invalidLayout }
    return try await signed(parts: parts, manifestSha256: digest.finalize().map { String(format: "%02x", $0) }.joined(), signer: signer)
  }

  public typealias ObjectPartSink = @Sendable (_ bundleId: String, _ part: ArrivalPart, _ ciphertext: Data) async throws -> Void
  public typealias DescriptorSink = @Sendable (ArrivalDescriptor) async throws -> Void

  /// A logical index can continue across any number of objects. Only one object's part metadata is retained.
  public static func sealIndexObjects(context: ArrivalBundleContext, rootKey: Data, signer: @escaping CloudSyncSigner,
    read: Read, validateLine: IndexLineValidator? = nil, emitPart: ObjectPartSink, emitDescriptor: DescriptorSink) async throws {
    try await sealIndexObjects(context: context, rootKey: rootKey, signer: signer, read: read,
      validateLine: validateLine, partsPerObject: CloudArrivalWire.maximumParts, emitPart: emitPart, emitDescriptor: emitDescriptor)
  }

  // A smaller object boundary exercises rollover without allocating a 671 GB fixture. Part size stays real.
  static func sealIndexObjects(context template: ArrivalBundleContext, rootKey: Data, signer: @escaping CloudSyncSigner,
    read: Read, validateLine: IndexLineValidator?, partsPerObject: Int,
    emitPart: ObjectPartSink, emitDescriptor: DescriptorSink) async throws {
    guard (1...CloudArrivalWire.maximumParts).contains(partsPerObject), template.format == CloudArrivalWire.indexFormat else {
      throw ArrivalFailure.invalidLayout
    }
    func fresh() -> ArrivalBundleContext {
      .init(subject: template.subject, projectId: template.projectId, kind: template.kind, storageClass: template.storageClass,
        keyEpoch: template.keyEpoch, createdBy: template.createdBy, createdAt: template.createdAt, format: template.format)
    }
    var context = fresh()
    var codec = CloudArrivalBundle(context: context)
    try await codec.begin()
    var parts: [ArrivalPart] = []
    var objectHash = SHA256()
    var offset: Int64 = 0
    var line = Data()
    var firstLine = true
    var lastKey: [String]?
    var ended = false
    while !ended {
      var plain = Data()
      plain.reserveCapacity(maximumPlainPartBytes)
      defer { plain.resetBytes(in: 0..<plain.count) }
      while plain.count < maximumPlainPartBytes {
        try Task.checkCancellation()
        let maximum = min(readBufferBytes, maximumPlainPartBytes - plain.count)
        let chunk = try await read(offset, maximum)
        guard chunk.count <= maximum else { throw ArrivalFailure.invalidLayout }
        if chunk.isEmpty { ended = true; break }
        guard offset <= Int64.max - Int64(chunk.count) else { throw ArrivalFailure.invalidLayout }
        offset += Int64(chunk.count)
        for byte in chunk {
          if byte == 10 {
            try validateIndexLine(line, first: firstLine, projectId: template.projectId, ownerValidator: validateLine, lastKey: &lastKey)
            firstLine = false
            line.removeAll(keepingCapacity: true)
          } else {
            guard line.count < CloudArrivalWire.maximumManifestBytes else { throw ArrivalFailure.invalidLayout }
            line.append(byte)
          }
        }
        plain.append(chunk)
      }
      if ended { guard !firstLine, line.isEmpty else { throw ArrivalFailure.invalidLayout } }
      if !plain.isEmpty {
        objectHash.update(data: plain)
        let sealed = try encrypt(plain, context: context, n: parts.count + 1, rootKey: rootKey)
        parts.append(sealed.part)
        try await emitPart(context.bundleId, sealed.part, sealed.ciphertext)
      }
      if !parts.isEmpty && (ended || parts.count == partsPerObject) {
        let digest = objectHash.finalize().map { String(format: "%02x", $0) }.joined()
        try await emitDescriptor(codec.signed(parts: parts, manifestSha256: digest, signer: signer))
        if !ended {
          context = fresh()
          codec = CloudArrivalBundle(context: context)
          try await codec.begin()
          parts.removeAll(keepingCapacity: true)
          objectHash = SHA256()
        }
      }
    }
  }

  /// Verification completes before any plaintext is returned to the staging owner.
  public static func open(_ ciphertext: Data, descriptor: ArrivalDescriptor, subject: String,
    rootKey: Data, authorKey: CloudPublicJWK) throws -> ArrivalOpenedBundle {
    try verifyDescriptor(descriptor, subject: subject, authorKey: authorKey)
    guard descriptor.format == CloudArrivalWire.bundleFormat, descriptor.parts.count == 1 else { throw ArrivalFailure.unsupportedFormat }
    var plain = try decrypt(ciphertext, descriptor: descriptor, partNumber: 1, subject: subject, rootKey: rootKey)
    defer { plain.resetBytes(in: 0..<plain.count) }
    guard plain.count >= 16, plain.prefix(8) == Data("TDARV002".utf8) else { throw ArrivalFailure.invalidLayout }
    let length = plain[8..<16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    guard length <= CloudArrivalWire.maximumManifestBytes, length <= plain.count - 16 else { throw ArrivalFailure.invalidLayout }
    let end = 16 + Int(length)
    let encoded = plain.subdata(in: 16..<end)
    guard CloudSecretsCrypto.hash(encoded) == descriptor.manifestSha256 else { throw ArrivalFailure.checksumMismatch }
    let manifest = try CloudArrivalWire.decode([ArrivalManifestSlice].self, from: encoded, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard try CloudArrivalWire.encode(manifest, maximumBytes: CloudArrivalWire.maximumManifestBytes) == encoded else { throw ArrivalFailure.invalidLayout }
    let payload = plain.subdata(in: end..<plain.count)
    guard try validateManifest(manifest) == payload.count else { throw ArrivalFailure.invalidLayout }
    try verifySlices(manifest, payload: payload)
    return .init(manifest: manifest, payload: payload)
  }

  public static func verifyDescriptor(_ descriptor: ArrivalDescriptor, subject: String, authorKey: CloudPublicJWK) throws {
    try descriptor.validate()
    // A caller resolves createdBy through the existing active device trust owner, never a JWK in the descriptor.
    guard authorKey.kty == "EC", authorKey.crv == "P-256" else { throw ArrivalFailure.invalidSignature }
    do { try CloudSecretsCrypto.verify(descriptor.signature,
      bytes: CloudArrivalWire.bundleSignatureMessage(subject: subject, descriptor: descriptor), key: authorKey) }
    catch { throw ArrivalFailure.invalidSignature }
  }

  /// For selected index parts. Descriptor authentication is repeated before exposing each part.
  public static func openPart(_ ciphertext: Data, descriptor: ArrivalDescriptor, partNumber: Int,
    subject: String, rootKey: Data, authorKey: CloudPublicJWK) throws -> Data {
    try verifyDescriptor(descriptor, subject: subject, authorKey: authorKey)
    return try decrypt(ciphertext, descriptor: descriptor, partNumber: partNumber, subject: subject, rootKey: rootKey)
  }

  private func begin() throws {
    guard !used else { throw CloudFailure.idReused }
    used = true
    try CloudArrivalWire.uuid(context.subject)
    try CloudArrivalWire.uuid(context.bundleId)
    try CloudArrivalWire.uuid(context.createdBy)
    try CloudArrivalWire.stableId(context.kind)
    if let projectId = context.projectId { try CloudArrivalWire.stableId(projectId) }
    try CloudArrivalWire.integer(Int64(context.keyEpoch), minimum: 1)
    try CloudArrivalWire.integer(context.createdAt)
  }

  private func signed(parts: [ArrivalPart], manifestSha256: String, signer: CloudSyncSigner) async throws -> ArrivalDescriptor {
    func make(_ signature: String) throws -> ArrivalDescriptor {
      .init(format: context.format, bundleId: context.bundleId, projectId: context.projectId, kind: context.kind,
        storageClass: context.storageClass, keyEpoch: context.keyEpoch, createdBy: context.createdBy, createdAt: context.createdAt,
        plainBytes: try .init(parts.reduce(0) { $0 + $1.plainBytes.value }),
        cipherBytes: try .init(parts.reduce(0) { $0 + $1.bytes.value }), parts: parts, manifestSha256: manifestSha256, signature: signature)
    }
    let unsigned = try make(CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)))
    let signature = try await signer(CloudArrivalWire.bundleSignatureMessage(subject: context.subject, descriptor: unsigned))
    let result = try make(signature)
    try result.validate()
    return result
  }

  private static func key(root: Data, subject: String, storageClass: CloudStorageClass, epoch: Int,
    bundleId: String, n: Int) throws -> SymmetricKey {
    guard root.count == 32 else { throw ArrivalFailure.invalidWire }
    struct Info: Encodable {
      let `protocol`: String
      let `class`: CloudStorageClass
      let keyEpoch: Int
      let bundleId: String
      let partNumber: Int
    }
    let info = try CloudArrivalWire.encode(Info(protocol: CloudArrivalWire.protocolName, class: storageClass,
      keyEpoch: epoch, bundleId: bundleId, partNumber: n))
    return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: root), salt: Data(SHA256.hash(data: Data(subject.utf8))),
      info: info, outputByteCount: 32)
  }

  /// AAD is the KDF's canonical structure plus project, kind, format and this part's plaintext length.
  private static func aad(subject: String, bundleId: String, projectId: String?, kind: String,
    storageClass: CloudStorageClass, epoch: Int, format: String, n: Int, plainBytes: ArrivalCounter) throws -> Data {
    let value = CloudValue(.object([
      .init("protocol", .string(CloudArrivalWire.protocolName)), .init("class", .string(storageClass.rawValue)),
      .init("keyEpoch", .number(Double(epoch))), .init("bundleId", .string(bundleId)), .init("partNumber", .number(Double(n))),
      .init("projectId", projectId.map(NativeRPCValue.string) ?? .null), .init("kind", .string(kind)),
      .init("format", .string(format)), .init("plainBytes", .string(String(plainBytes.value)))
    ]))
    return try CloudArrivalWire.encode(value)
  }

  private static func encrypt(_ plain: Data, context: ArrivalBundleContext, n: Int, rootKey: Data) throws -> (part: ArrivalPart, ciphertext: Data) {
    guard plain.count <= maximumPlainPartBytes else { throw ArrivalFailure.invalidLayout }
    let nonce = try CloudSecretsCrypto.random(12)
    let count = try ArrivalCounter(Int64(plain.count))
    let box = try AES.GCM.seal(plain,
      using: key(root: rootKey, subject: context.subject, storageClass: context.storageClass, epoch: context.keyEpoch, bundleId: context.bundleId, n: n),
      nonce: AES.GCM.Nonce(data: nonce), authenticating: aad(subject: context.subject, bundleId: context.bundleId,
        projectId: context.projectId, kind: context.kind, storageClass: context.storageClass, epoch: context.keyEpoch,
        format: context.format, n: n, plainBytes: count))
    let ciphertext = box.ciphertext + box.tag
    return (ArrivalPart(n: n, bytes: try .init(Int64(ciphertext.count)), sha256: CloudSecretsCrypto.hash(ciphertext),
      nonce: CloudSecretsCrypto.encode(nonce), plainBytes: count), ciphertext)
  }

  private static func decrypt(_ ciphertext: Data, descriptor: ArrivalDescriptor, partNumber: Int, subject: String, rootKey: Data) throws -> Data {
    guard (1...descriptor.parts.count).contains(partNumber) else { throw ArrivalFailure.invalidLayout }
    let part = descriptor.parts[partNumber - 1]
    guard ciphertext.count == part.bytes.value, ciphertext.count <= CloudArrivalWire.maximumPartBytes,
      CloudSecretsCrypto.hash(ciphertext) == part.sha256 else { throw ArrivalFailure.checksumMismatch }
    do {
      let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: CloudSecretsCrypto.decode(part.nonce, count: 12)),
        ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
      let plain = try AES.GCM.open(box,
        using: key(root: rootKey, subject: subject, storageClass: descriptor.storageClass, epoch: descriptor.keyEpoch, bundleId: descriptor.bundleId, n: partNumber),
        authenticating: aad(subject: subject, bundleId: descriptor.bundleId, projectId: descriptor.projectId,
          kind: descriptor.kind, storageClass: descriptor.storageClass, epoch: descriptor.keyEpoch, format: descriptor.format,
          n: partNumber, plainBytes: part.plainBytes))
      guard plain.count == part.plainBytes.value else { throw ArrivalFailure.checksumMismatch }
      return plain
    } catch { throw ArrivalFailure.checksumMismatch }
  }

  private static func readExactly(length: Int64, read: Read, consume: (Data) throws -> Void) async throws {
    var position: Int64 = 0
    while position < length {
      try Task.checkCancellation()
      let maximum = Int(min(Int64(readBufferBytes), length - position))
      let chunk = try await read(position, maximum)
      guard !chunk.isEmpty, chunk.count <= maximum else { throw ArrivalFailure.invalidLayout }
      try consume(chunk)
      position += Int64(chunk.count)
    }
  }

  private static func validateManifest(_ manifest: [ArrivalManifestSlice]) throws -> Int64 {
    var offset: Int64 = 0
    for slice in manifest {
      try CloudArrivalWire.recordId(slice.entryId)
      try CloudArrivalWire.uuid(slice.versionId)
      try CloudArrivalWire.hash(slice.sha256)
      guard slice.partOffset.value == offset, slice.length.value > 0,
        slice.length.value <= maximumPlainPartBytes, offset <= Int64.max - slice.length.value,
        slice.fileOffset.value <= Int64.max - slice.length.value else { throw ArrivalFailure.invalidLayout }
      offset += slice.length.value
    }
    return offset
  }
  private static func verifySlices(_ manifest: [ArrivalManifestSlice], payload: Data) throws {
    for slice in manifest {
      let start = Int(slice.partOffset.value)
      let end = start + Int(slice.length.value)
      guard end <= payload.count, CloudSecretsCrypto.hash(payload.subdata(in: start..<end)) == slice.sha256 else { throw ArrivalFailure.checksumMismatch }
    }
  }
  private static func validateIndexLine(_ line: Data, first: Bool, projectId: String?,
    ownerValidator: IndexLineValidator?, lastKey: inout [String]?) throws {
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    guard try CloudArrivalWire.encode(raw, maximumBytes: CloudArrivalWire.maximumManifestBytes) == line else { throw ArrivalFailure.invalidWire }
    // The inventory owner defines account-catalog payloads; this codec never guesses their private shape.
    guard let projectId else {
      guard let ownerValidator else { throw ArrivalFailure.invalidWire }
      try ownerValidator(line, first)
      return
    }
    if first {
      let header = try CloudArrivalWire.decode(ArrivalIndexHeader.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      guard header.projectId == projectId else { throw ArrivalFailure.invalidWire }
    } else {
      let entry = try CloudArrivalWire.decode(ArrivalEntry.self, from: line, maximumBytes: CloudArrivalWire.maximumManifestBytes)
      guard entry.projectId == projectId else { throw ArrivalFailure.invalidWire }
      let key = [entry.kind, entry.recordId, entry.versionId]
      if let lastKey {
        guard lastKey.lexicographicallyPrecedes(key, by: { $0.utf16.lexicographicallyPrecedes($1.utf16) }) else { throw ArrivalFailure.invalidLayout }
      }
      lastKey = key
    }
    try ownerValidator?(line, first)
  }
}
