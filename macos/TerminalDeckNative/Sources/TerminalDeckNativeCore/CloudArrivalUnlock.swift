import Foundation
import CryptoKit
import Security

public enum ArrivalUnlockFailure: Error, Equatable, Sendable {
  case waitingForEscrow, waitingForDevice, missingRoot, missingRecoveryMetadata, staleContext, invalidEnvelope, invalidAcknowledgement
}

/// The only RSA operation needed by a source. Tests and composition can supply an outside-call adapter.
public protocol ArrivalEscrowWrappingPort: Sendable {
  func wrap(_ plaintext: Data, publicKeySpki: Data) async throws -> Data
}

public struct ArrivalRSAEscrowWrapper: ArrivalEscrowWrappingPort {
  public init() {}
  public func wrap(_ plaintext: Data, publicKeySpki: Data) async throws -> Data {
    // Security's RSA importer takes PKCS#1, while capabilities deliberately advertise SPKI.
    var outer = DER(publicKeySpki)
    var sequence = DER(try outer.take(0x30))
    guard outer.empty else { throw ArrivalUnlockFailure.invalidEnvelope }
    let algorithm = try sequence.take(0x30)
    guard algorithm == Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00])
    else { throw ArrivalUnlockFailure.invalidEnvelope }
    let bits = try sequence.take(0x03)
    guard sequence.empty, bits.first == 0 else { throw ArrivalUnlockFailure.invalidEnvelope }
    let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
    guard let key = SecKeyCreateWithData(Data(bits.dropFirst()) as CFData, attributes as CFDictionary, nil),
      SecKeyGetBlockSize(key) >= 256, SecKeyGetBlockSize(key) <= 512,
      SecKeyIsAlgorithmSupported(key, .encrypt, .rsaEncryptionOAEPSHA256),
      let sealed = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA256, plaintext as CFData, nil)
    else { throw ArrivalUnlockFailure.invalidEnvelope }
    return sealed as Data
  }
  private struct DER {
    let bytes: [UInt8]
    var offset = 0
    init(_ data: Data) { bytes = Array(data) }
    var empty: Bool { offset == bytes.count }
    mutating func take(_ tag: UInt8) throws -> Data {
      guard offset + 2 <= bytes.count, bytes[offset] == tag else { throw ArrivalUnlockFailure.invalidEnvelope }
      offset += 1
      var length = Int(bytes[offset])
      offset += 1
      if length >= 128 {
        let count = length & 127
        guard (1...4).contains(count), offset + count <= bytes.count, bytes[offset] != 0
        else { throw ArrivalUnlockFailure.invalidEnvelope }
        length = 0
        for _ in 0..<count {
          length = length * 256 + Int(bytes[offset])
          offset += 1
        }
        guard length >= 128 else { throw ArrivalUnlockFailure.invalidEnvelope }
      }
      guard length <= bytes.count - offset else { throw ArrivalUnlockFailure.invalidEnvelope }
      defer { offset += length }
      return Data(bytes[offset..<(offset + length)])
    }
  }
}

/// Service-author v2 is intentionally disjoint from CloudSecretsCrypto.unwrapDevice.
public enum CloudArrivalUnlock {
  public static func message<T: Encodable>(_ request: T, operation: String, sub: String) throws -> Data {
    guard ["escrow", "release", "ack", "policy"].contains(operation) else { throw ArrivalFailure.invalidWire }
    let value = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(request)).removing("signature")
    return try Data("TD-ARRIVAL-KEYS-\(operation.uppercased())-2\n\(sub)\n".utf8)
      + CloudSyncCanonical.encode(CloudValue(value))
  }

  public static func signature<T: Encodable>(_ request: T, operation: String, sub: String,
    keys: any CloudDeviceKeyPort) async throws -> String {
    let raw = try await keys.signDevicePayload(message(request, operation: operation, sub: sub))
    guard raw.count == 64 else { throw ArrivalFailure.invalidSignature }
    return CloudSecretsCrypto.encode(raw)
  }

  public static func escrow(root: Data, sub: String, epoch: Int, policyVersion: ArrivalCounter,
    capabilities: ArrivalUnlockCapabilities, keys: any CloudDeviceKeyPort,
    wrapper: any ArrivalEscrowWrappingPort, returningToAccount: Bool = false, requestId: String = UUID().uuidString.lowercased()) async throws -> ArrivalEscrowRequest {
    guard capabilities.mode == "account" || (returningToAccount && capabilities.mode == "devicesOnly") else { throw ArrivalUnlockFailure.waitingForDevice }
    guard root.count == 32, epoch > 0, epoch == capabilities.epoch,
      let id = capabilities.wrappingKeyId, let spki = capabilities.wrappingPublicKeySpki
    else { throw ArrivalUnlockFailure.waitingForEscrow }
    struct Plain: Encodable {
      let sub: String
      let epoch: Int
      let rootKey: String
    }
    var plain = try CloudArrivalWire.encode(Plain(sub: sub, epoch: epoch, rootKey: CloudSecretsCrypto.encode(root)))
    defer { plain.resetBytes(in: 0..<plain.count) }
    let wrapped = try await wrapper.wrap(plain, publicKeySpki: CloudSecretsCrypto.decode(spki))
    let fingerprint = CloudSecretsCrypto.hash(Data("TD-ARRIVAL-KEY-2\n\(sub)\(epoch)".utf8) + root)
    let unsigned = ArrivalEscrowRequest(requestId: requestId, epoch: epoch, expectedPolicyVersion: policyVersion,
      wrappingKeyId: id, wrappedRoot: CloudSecretsCrypto.encode(wrapped), rootFingerprint: fingerprint, signature: "")
    return try await .init(requestId: requestId, epoch: epoch, expectedPolicyVersion: policyVersion,
      wrappingKeyId: id, wrappedRoot: unsigned.wrappedRoot, rootFingerprint: fingerprint,
      signature: signature(unsigned, operation: "escrow", sub: sub, keys: keys))
  }

  /// The nested escrow is signed first, then included in the outer atomic policy signature.
  public static func accountPolicy(root: Data, sub: String, policyVersion: ArrivalCounter,
    capabilities: ArrivalUnlockCapabilities, keys: any CloudDeviceKeyPort,
    wrapper: any ArrivalEscrowWrappingPort) async throws -> ArrivalPolicyRequest {
    let nested = try await escrow(root: root, sub: sub, epoch: capabilities.epoch, policyVersion: policyVersion,
      capabilities: capabilities, keys: keys, wrapper: wrapper, returningToAccount: true)
    let id = UUID().uuidString.lowercased()
    let unsigned = ArrivalPolicyRequest(requestId: id, expectedPolicyVersion: policyVersion, mode: "account", signature: "", escrow: nested)
    let signed = try await signature(unsigned, operation: "policy", sub: sub, keys: keys)
    return .init(requestId: id, expectedPolicyVersion: policyVersion, mode: "account", signature: signed, escrow: nested)
  }

  public static func aad(_ envelope: ArrivalKeyEnvelope) throws -> Data {
    let value = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(envelope))
      .removing("ciphertext").removing("tag").removing("signature")
    return try CloudSyncCanonical.encode(CloudValue(value))
  }

  public static func open(_ envelope: ArrivalKeyEnvelope, sub: String, target: CloudDeviceRegistration,
    storageClass: CloudStorageClass, epoch: Int, vaultVersion: ArrivalCounter, recoveryVersion: CloudSequence?,
    serviceKeyId: String, serviceKey: CloudPublicJWK, keys: any CloudDeviceKeyPort,
    now: Int64) async throws -> CloudSecretsUnwrapped {
    try envelope.validate()
    guard envelope.issuer == "serviceEscrow", envelope.sub == sub, envelope.targetDeviceId == target.deviceId,
      envelope.targetKeyHash == (try CloudSecretsCrypto.keyHash(target)), envelope.storageClass == storageClass,
      envelope.epoch == epoch, envelope.vaultVersion == vaultVersion, envelope.serviceKeyId == serviceKeyId,
      serviceKey.kty == "EC", serviceKey.crv == "P-256", envelope.expiresAt > now,
      now >= 0, envelope.expiresAt - now <= 300_000 else { throw ArrivalUnlockFailure.invalidEnvelope }
    let header = try aad(envelope)
    try CloudSecretsCrypto.verify(envelope.signature,
      bytes: header + CloudSecretsCrypto.decode(envelope.ciphertext) + CloudSecretsCrypto.decode(envelope.tag, count: 16), key: serviceKey)
    var shared = try await keys.deviceSharedSecret(peer: envelope.ephemeralPublicJwk)
    defer { shared.resetBytes(in: 0..<shared.count) }
    var key = try CloudSecretsCrypto.derive(shared, salt: CloudSecretsCrypto.decode(envelope.salt, count: 32),
      info: "TD-ARRIVAL-SERVICE-KEY-2\n\(sub)\n\(target.deviceId)\n\(storageClass.rawValue)\n\(epoch)")
    defer { key.resetBytes(in: 0..<key.count) }
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: CloudSecretsCrypto.decode(envelope.nonce, count: 12)),
      ciphertext: CloudSecretsCrypto.decode(envelope.ciphertext), tag: CloudSecretsCrypto.decode(envelope.tag, count: 16))
    var plain = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: header)
    defer { plain.resetBytes(in: 0..<plain.count) }
    let body = try CloudWire.decode(CloudSecretsUnwrapped.self, from: plain, maximumBytes: 8192)
    guard body.epoch == epoch, recoveryVersion == nil || body.recoveryVersion == recoveryVersion,
      CloudSecretsCrypto.hash(try CloudSecretsCrypto.decode(body.canary, count: 32)) == envelope.canaryHash
    else { throw ArrivalUnlockFailure.invalidEnvelope }
    _ = try CloudSecretsCrypto.decode(body.rootKey, count: 32)
    return body
  }
}
