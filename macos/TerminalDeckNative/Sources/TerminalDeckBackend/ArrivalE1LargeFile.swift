import CommonCrypto
import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// Local source progress, distinct from the sender's per-bundle receipt journal. The digest
/// context can contain a plaintext tail, so even this small checkpoint uses the source class key.
public struct ArrivalE1SliceCheckpoint: Codable, Equatable, Sendable {
  public let format: String
  public let offset: ArrivalCounter
  public let sealedDigest: Data
  public init(format: String, offset: ArrivalCounter, sealedDigest: Data) {
    self.format = format; self.offset = offset; self.sealedDigest = sealedDigest
  }
}

public enum ArrivalE1LargeFile {
  private static let digestFormat = "macos-commoncrypto-sha256-1"
  private static func aad(hash: String, epoch: Int, slices: [ArrivalSlice], offset: Int64) throws -> Data {
    Data("td-arrival-e1-source-checkpoint\n".utf8) + (try CloudArrivalWire.encode(CloudValue(.object([
      .init("source", .string(hash)), .init("epoch", .number(Double(epoch))),
      .init("offset", .string(String(offset))),
      .init("slices", .string(CloudSecretsCrypto.hash(try CloudArrivalWire.encode(slices))))
    ]))))
  }
  private static func restore(_ checkpoint: ArrivalE1SliceCheckpoint, key: Data, aad: Data) throws -> CC_SHA256_CTX {
    guard checkpoint.format == digestFormat else { throw ArrivalFailure.unsupportedFormat }
    var bytes = try AES.GCM.open(AES.GCM.SealedBox(combined: checkpoint.sealedDigest), using: SymmetricKey(data: key), authenticating: aad)
    defer { bytes.resetBytes(in: 0..<bytes.count) }
    guard bytes.count == MemoryLayout<CC_SHA256_CTX>.size else { throw ArrivalFailure.invalidLayout }
    var context = CC_SHA256_CTX()
    _ = withUnsafeMutableBytes(of: &context) { destination in bytes.copyBytes(to: destination) }
    return context
  }
  private static func checkpoint(_ context: CC_SHA256_CTX, offset: Int64, key: Data, aad: Data) throws -> ArrivalE1SliceCheckpoint {
    var context = context
    var bytes = withUnsafeBytes(of: &context) { Data($0) }
    defer { bytes.resetBytes(in: 0..<bytes.count) }
    let sealed = try AES.GCM.seal(bytes, using: SymmetricKey(data: key), authenticating: aad)
    guard let combined = sealed.combined else { throw ArrivalFailure.invalidLayout }
    return .init(format: digestFormat, offset: try .init(offset), sealedDigest: combined)
  }
  private static func finish(_ context: CC_SHA256_CTX) throws -> String {
    var context = context, bytes = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    guard CC_SHA256_Final(&bytes, &context) == 1 else { throw ArrivalFailure.checksumMismatch }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func pack(_ entry: ArrivalEntry, subject: String, deviceId: String, priority: ArrivalPriority,
    ports: BackendArrivalBatcher.Ports) async throws -> BackendArrivalBatcher.Packed {
    try entry.validate()
    try await ports.check()
    let hash = try BackendArrivalBatcher.logicalHash(entry)
    let cached = try await ports.cached(hash)
    let epoch = cached?.epoch ?? entry.keyEpoch
    let root = try await ports.key(entry.storageClass, epoch)
    guard root.count == 32 else { throw ArrivalFailure.invalidLayout }
    let checkpointKey = CloudSecretsCrypto.derive(root, salt: Data(SHA256.hash(data: Data(subject.utf8))),
      info: "TD-ARRIVAL-E1-DIGEST-1\n" + entry.storageClass.rawValue + "\n" + String(epoch) + "\n" + hash)
    try await ports.check()
    var digest = CC_SHA256_CTX()
    guard CC_SHA256_Init(&digest) == 1 else { throw ArrivalFailure.checksumMismatch }
    var slices = cached?.slices ?? [], offset: Int64 = 0
    var identities = Set<String>()
    for slice in slices {
      guard slice.partNumber == 1, slice.offset == .zero, slice.length.value > 0,
        slice.length.value <= CloudArrivalBundle.maximumFileSliceBytes,
        offset <= entry.rawBytes.value - slice.length.value,
        identities.insert(slice.bundleId).inserted else { throw ArrivalFailure.invalidLayout }
      offset += slice.length.value
    }
    if let cached {
      guard let checkpoint = cached.e1Checkpoint, checkpoint.offset.value == offset,
        offset > 0, offset < entry.rawBytes.value else { throw ArrivalFailure.invalidLayout }
      digest = try restore(checkpoint, key: checkpointKey, aad: aad(hash: hash, epoch: epoch, slices: slices, offset: offset))
      // A checkpoint is durable before sending. Its final bundle may have no acknowledgement yet.
      for slice in slices { try await ports.check(); try await ports.resume(slice.bundleId) }
    }
    while offset < entry.rawBytes.value {
      try await ports.check()
      let length = min(Int64(CloudArrivalBundle.maximumFileSliceBytes), entry.rawBytes.value - offset)
      var payload = Data()
      payload.reserveCapacity(Int(length))
      while Int64(payload.count) < length {
        try await ports.check()
        let maximum = min(CloudArrivalBundle.readBufferBytes, Int(length) - payload.count)
        let bytes = try await ports.read(entry, try .init(offset + Int64(payload.count)), maximum)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalFailure.invalidLayout }
        guard bytes.withUnsafeBytes({ CC_SHA256_Update(&digest, $0.baseAddress, CC_LONG(bytes.count)) }) == 1 else {
          throw ArrivalFailure.checksumMismatch
        }
        payload.append(bytes)
      }
      let end = offset + length
      if end == entry.rawBytes.value, try finish(digest) != entry.rawSha256 { throw ArrivalFailure.checksumMismatch }
      let manifest = ArrivalManifestSlice(entryId: entry.recordId, versionId: entry.versionId, fileOffset: try .init(offset),
        partOffset: .zero, length: try .init(length), sha256: CloudSecretsCrypto.hash(payload))
      let data = payload
      let bundle = try await CloudArrivalBundle(context: .init(subject: subject, projectId: entry.projectId, kind: entry.kind,
        storageClass: entry.storageClass, keyEpoch: epoch, createdBy: deviceId, createdAt: CloudSyncBytes.now())).seal(
          manifest: [manifest], rootKey: root, signer: ports.sign,
          read: { position, maximum in data.subdata(in: Int(position)..<min(data.count, Int(position) + maximum)) })
      payload.resetBytes(in: 0..<payload.count)
      try await ports.check()
      try await ports.stage(bundle, priority)
      slices.append(.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero,
        length: manifest.length, sha256: manifest.sha256))
      let packed: BackendArrivalBatcher.Packed
      if end == entry.rawBytes.value { packed = .init(epoch: epoch, slices: slices) }
      else {
        packed = try .init(epoch: epoch, slices: slices, e1Checkpoint: checkpoint(digest, offset: end, key: checkpointKey,
          aad: aad(hash: hash, epoch: epoch, slices: slices, offset: end)))
      }
      try await ports.check()
      try await ports.save(hash, packed)
      try await ports.check()
      try await ports.send(bundle, priority)
      offset = end
    }
    return .init(epoch: epoch, slices: slices)
  }
}
