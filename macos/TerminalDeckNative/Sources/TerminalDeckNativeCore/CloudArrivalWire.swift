import Foundation

/// V2 counters never pass through a floating point representation.
public struct ArrivalCounter: Codable, Hashable, Comparable, Sendable {
  public let value: Int64
  public static let zero = ArrivalCounter(unchecked: 0)
  private init(unchecked: Int64) { value = unchecked }
  public init(_ value: Int64) throws {
    guard value >= 0 else { throw ArrivalFailure.invalidWire }
    self.value = value
  }
  public init(decimal: String) throws {
    guard !decimal.isEmpty, decimal.utf8.allSatisfy({ (48...57).contains($0) }),
      decimal == "0" || !decimal.hasPrefix("0"), let value = Int64(decimal), value >= 0
    else { throw ArrivalFailure.invalidWire }
    self.value = value
  }
  public init(from decoder: any Decoder) throws {
    try self.init(decimal: decoder.singleValueContainer().decode(String.self))
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.singleValueContainer()
    try c.encode(String(value))
  }
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

public enum ArrivalFailure: Error, Equatable, Sendable {
  case invalidWire, unsupportedFormat, checksumMismatch, invalidSignature, invalidLayout
  case featureDisabled, unavailable, identityMismatch, transferLimit
  case remote(status: Int, detail: ArrivalErrorDetail)
}

public protocol ArrivalWireValidating {
  func validate() throws
}

public enum CloudArrivalWire {
  public static let protocolName = "td-arrival-2"
  public static let bundleFormat = "td-bundle-2"
  public static let indexFormat = "td-index-2"
  public static let maximumControlBytes = 4_194_304
  public static let maximumManifestBytes = 1_048_576
  public static let maximumPartBytes = 67_108_864
  public static let minimumMultipartBytes = 5_242_880
  public static let maximumParts = 10_000
  public static let maximumSafeInteger: Int64 = 9_007_199_254_740_991

  public static func encode<T: Encodable>(_ value: T, maximumBytes: Int = maximumControlBytes) throws -> Data {
    if let checked = value as? any ArrivalWireValidating { try checked.validate() }
    // The shared canonical writer uses UTF-16 key order and ECMAScript number spelling.
    let data = try CloudSyncCanonical.encode(value)
    guard data.count <= maximumBytes else { throw ArrivalFailure.invalidWire }
    if !(value is CloudValue) { try validateNumbers(NativeRPCValue.parseJSON(data)) }
    return data
  }

  public static func decode<T: Decodable>(_ type: T.Type, from data: Data,
    maximumBytes: Int = maximumControlBytes) throws -> T {
    // CloudWire refuses duplicate keys (including escaped equivalents) and bounds nesting.
    let value = try CloudWire.decode(type, from: data, maximumBytes: maximumBytes)
    if let checked = value as? any ArrivalWireValidating { try checked.validate() }
    if !(value is CloudValue) { try validateNumbers(NativeRPCValue.parseJSON(data)) }
    return value
  }

  private static func validateNumbers(_ value: NativeRPCValue) throws {
    switch value {
    case .number(let number):
      guard number.isFinite, number >= 0, number <= Double(maximumSafeInteger), number.rounded() == number
      else { throw ArrivalFailure.invalidWire }
    case .array(let values):
      for child in values { try validateNumbers(child) }
    case .object(let fields):
      // Existing strict-policy proofs keep their own version and verifier.
      for field in fields where field.key != "payload" && field.key != "recoveryProof" {
        if field.key == "v", field.value.number != 2 { throw ArrivalFailure.invalidWire }
        try validateNumbers(field.value)
      }
    case .null, .bool, .string: break
    case .bytes, .missing: throw ArrivalFailure.invalidWire
    }
  }

  public enum DescriptorDocument: Equatable, Sendable {
    case supported(ArrivalDescriptor)
    case unknown(CloudValue)
  }

  /// Future formats retain their entire wire object, including fields this client does not know.
  public static func decodeDescriptor(from data: Data) throws -> DescriptorDocument {
    let raw = try decode(CloudValue.self, from: data)
    guard raw.raw["v"].number == 2, let format = raw.raw["format"].string else { throw ArrivalFailure.invalidWire }
    guard [bundleFormat, indexFormat].contains(format) else { return .unknown(raw) }
    return .supported(try decode(ArrivalDescriptor.self, from: data))
  }

  public static func descriptorHash(_ descriptor: ArrivalDescriptor) throws -> String {
    try CloudSecretsCrypto.hash(encode(descriptor))
  }
  public static func partsRoot(_ descriptor: ArrivalDescriptor) throws -> String {
    try CloudSecretsCrypto.hash(encode(descriptor.parts))
  }
  public static func bundleSignatureMessage(subject: String, descriptor: ArrivalDescriptor) throws -> Data {
    try uuid(subject)
    let value = try NativeRPCValue.parseJSON(encode(descriptor)).removing("signature")
    struct Message: Encodable {
      let sub: String
      let descriptor: CloudValue
    }
    return try Data("TD-ARRIVAL-BUNDLE-2\n".utf8) + encode(Message(sub: subject, descriptor: CloudValue(value)))
  }
  public static func uuid(_ value: String) throws {
    guard value.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$",
      options: .regularExpression) != nil else { throw ArrivalFailure.invalidWire }
  }
  public static func stableId(_ value: String) throws {
    guard !value.isEmpty, value.utf16.count <= 256,
      !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 32 || $0.value == 127 || $0 == "/" || $0 == "\\" })
    else { throw ArrivalFailure.invalidWire }
  }
  /// Legacy record keys (including project-setting:<project>/<key>) remain opaque identities.
  /// They never select a route or a filesystem path; those identifiers still use stableId.
  public static func recordId(_ value: String) throws {
    guard !value.isEmpty, value.utf16.count <= 256,
      !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || $0.value < 32 || $0.value == 127 || $0 == "\\" })
    else { throw ArrivalFailure.invalidWire }
  }
  public static func hash(_ value: String) throws {
    guard value.utf8.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
    else { throw ArrivalFailure.invalidWire }
  }
  public static func integer(_ value: Int64, minimum: Int64 = 0) throws {
    guard value >= minimum, value <= maximumSafeInteger else { throw ArrivalFailure.invalidWire }
  }
  static func signature(_ value: String) throws { _ = try CloudSecretsCrypto.decode(value, count: 64) }
}

/// The decoder checks exact keys before Codable can discard a field of a known format.
private struct ArrivalCodingKey: CodingKey {
  let stringValue: String
  let intValue: Int? = nil
  init?(stringValue: String) { self.stringValue = stringValue }
  init?(intValue: Int) { return nil }
}
private func arrivalKeys(_ decoder: any Decoder, allowed: Set<String>) throws {
  let keys = try decoder.container(keyedBy: ArrivalCodingKey.self).allKeys.map(\.stringValue)
  guard Set(keys).isSubset(of: allowed) else { throw ArrivalFailure.invalidWire }
}

public struct ArrivalPart: Codable, Equatable, Sendable {
  public let n: Int
  public let bytes: ArrivalCounter
  public let sha256: String
  public let nonce: String
  public let plainBytes: ArrivalCounter
  public init(n: Int, bytes: ArrivalCounter, sha256: String, nonce: String, plainBytes: ArrivalCounter) {
    self.n = n
    self.bytes = bytes
    self.sha256 = sha256
    self.nonce = nonce
    self.plainBytes = plainBytes
  }
  private enum CodingKeys: String, CodingKey {
    case n
    case bytes
    case sha256
    case nonce
    case plainBytes
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["n", "bytes", "sha256", "nonce", "plainBytes"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    n = try c.decode(Int.self, forKey: .n)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    sha256 = try c.decode(String.self, forKey: .sha256)
    nonce = try c.decode(String.self, forKey: .nonce)
    plainBytes = try c.decode(ArrivalCounter.self, forKey: .plainBytes)
  }
}

public struct ArrivalDescriptor: Codable, Equatable, Sendable {
  public let v: Int
  public let format: String
  public let bundleId: String
  public let projectId: String?
  public let kind: String
  public let storageClass: CloudStorageClass
  public let keyEpoch: Int
  public let createdBy: String
  public let createdAt: Int64
  public let plainBytes: ArrivalCounter
  public let cipherBytes: ArrivalCounter
  public let parts: [ArrivalPart]
  public let manifestSha256: String
  public let signature: String
  public init(v: Int = 2, format: String, bundleId: String, projectId: String?, kind: String, storageClass: CloudStorageClass, keyEpoch: Int, createdBy: String, createdAt: Int64, plainBytes: ArrivalCounter, cipherBytes: ArrivalCounter, parts: [ArrivalPart], manifestSha256: String, signature: String) {
    self.v = v
    self.format = format
    self.bundleId = bundleId
    self.projectId = projectId
    self.kind = kind
    self.storageClass = storageClass
    self.keyEpoch = keyEpoch
    self.createdBy = createdBy
    self.createdAt = createdAt
    self.plainBytes = plainBytes
    self.cipherBytes = cipherBytes
    self.parts = parts
    self.manifestSha256 = manifestSha256
    self.signature = signature
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case format
    case bundleId
    case projectId
    case kind
    case storageClass = "class"
    case keyEpoch
    case createdBy
    case createdAt
    case plainBytes
    case cipherBytes
    case parts
    case manifestSha256
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "format", "bundleId", "projectId", "kind", "class", "keyEpoch", "createdBy", "createdAt", "plainBytes", "cipherBytes", "parts", "manifestSha256", "signature"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    format = try c.decode(String.self, forKey: .format)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    guard c.contains(.projectId) else { throw ArrivalFailure.invalidWire }
    projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
    kind = try c.decode(String.self, forKey: .kind)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    keyEpoch = try c.decode(Int.self, forKey: .keyEpoch)
    createdBy = try c.decode(String.self, forKey: .createdBy)
    createdAt = try c.decode(Int64.self, forKey: .createdAt)
    plainBytes = try c.decode(ArrivalCounter.self, forKey: .plainBytes)
    cipherBytes = try c.decode(ArrivalCounter.self, forKey: .cipherBytes)
    parts = try c.decode([ArrivalPart].self, forKey: .parts)
    manifestSha256 = try c.decode(String.self, forKey: .manifestSha256)
    signature = try c.decode(String.self, forKey: .signature)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(v, forKey: .v)
    try c.encode(format, forKey: .format)
    try c.encode(bundleId, forKey: .bundleId)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(kind, forKey: .kind)
    try c.encode(storageClass, forKey: .storageClass)
    try c.encode(keyEpoch, forKey: .keyEpoch)
    try c.encode(createdBy, forKey: .createdBy)
    try c.encode(createdAt, forKey: .createdAt)
    try c.encode(plainBytes, forKey: .plainBytes)
    try c.encode(cipherBytes, forKey: .cipherBytes)
    try c.encode(parts, forKey: .parts)
    try c.encode(manifestSha256, forKey: .manifestSha256)
    try c.encode(signature, forKey: .signature)
  }
}

public struct ArrivalSlice: Codable, Equatable, Sendable {
  public let bundleId: String
  public let partNumber: Int
  public let offset: ArrivalCounter
  public let length: ArrivalCounter
  public let sha256: String
  public init(bundleId: String, partNumber: Int, offset: ArrivalCounter, length: ArrivalCounter, sha256: String) {
    self.bundleId = bundleId
    self.partNumber = partNumber
    self.offset = offset
    self.length = length
    self.sha256 = sha256
  }
  private enum CodingKeys: String, CodingKey {
    case bundleId
    case partNumber
    case offset
    case length
    case sha256
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["bundleId", "partNumber", "offset", "length", "sha256"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    partNumber = try c.decode(Int.self, forKey: .partNumber)
    offset = try c.decode(ArrivalCounter.self, forKey: .offset)
    length = try c.decode(ArrivalCounter.self, forKey: .length)
    sha256 = try c.decode(String.self, forKey: .sha256)
  }
}

public struct ArrivalRemoval: Codable, Equatable, Sendable {
  public let intentId: String
  public let by: String
  public let at: Int64
  public let scope: String?
  public let mac: String?
  public let session: String?
  public let agent: String?
  public let group: String?
  public let place: CloudValue?
  public init(intentId: String, by: String, at: Int64, scope: String? = nil, mac: String? = nil, session: String? = nil, agent: String? = nil, group: String? = nil, place: CloudValue? = nil) {
    self.intentId = intentId
    self.by = by
    self.at = at
    self.scope = scope
    self.mac = mac
    self.session = session
    self.agent = agent
    self.group = group
    self.place = place
  }
  private enum CodingKeys: String, CodingKey {
    case scope
    case mac
    case session
    case agent
    case group
    case place
    case intentId
    case by
    case at
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["intentId", "by", "at", "scope", "mac", "session", "agent", "group", "place"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    intentId = try c.decode(String.self, forKey: .intentId)
    by = try c.decode(String.self, forKey: .by)
    at = try c.decode(Int64.self, forKey: .at)
    scope = try c.decodeIfPresent(String.self, forKey: .scope)
    mac = try c.decodeIfPresent(String.self, forKey: .mac)
    session = try c.decodeIfPresent(String.self, forKey: .session)
    agent = try c.decodeIfPresent(String.self, forKey: .agent)
    group = try c.decodeIfPresent(String.self, forKey: .group)
    place = try c.decodeIfPresent(CloudValue.self, forKey: .place)
  }
}

public struct ArrivalEntry: Codable, Equatable, Sendable {
  public let v: Int
  public let kind: String
  public let recordId: String
  public let projectId: String?
  public let rootId: String?
  public let versionId: String
  public let parents: [String]
  public let originDeviceId: String
  public let modifiedAt: Int64
  public let storageClass: CloudStorageClass
  public let keyEpoch: Int
  public let platforms: [CloudPlatform]
  public let path: PortablePath?
  public let payloadType: String
  public let payload: CloudValue
  public let rawBytes: ArrivalCounter
  public let rawSha256: String
  public let normalizedSha256: String?
  public let slices: [ArrivalSlice]
  public let removed: ArrivalRemoval?
  public init(v: Int = 2, kind: String, recordId: String, projectId: String?, rootId: String?, versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64, storageClass: CloudStorageClass, keyEpoch: Int, platforms: [CloudPlatform], path: PortablePath? = nil, payloadType: String, payload: CloudValue, rawBytes: ArrivalCounter, rawSha256: String, normalizedSha256: String? = nil, slices: [ArrivalSlice], removed: ArrivalRemoval? = nil) {
    self.v = v
    self.kind = kind
    self.recordId = recordId
    self.projectId = projectId
    self.rootId = rootId
    self.versionId = versionId
    self.parents = parents
    self.originDeviceId = originDeviceId
    self.modifiedAt = modifiedAt
    self.storageClass = storageClass
    self.keyEpoch = keyEpoch
    self.platforms = platforms
    self.path = path
    self.payloadType = payloadType
    self.payload = payload
    self.rawBytes = rawBytes
    self.rawSha256 = rawSha256
    self.normalizedSha256 = normalizedSha256
    self.slices = slices
    self.removed = removed
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case kind
    case recordId
    case projectId
    case rootId
    case versionId
    case parents
    case originDeviceId
    case modifiedAt
    case storageClass
    case keyEpoch
    case platforms
    case path
    case payloadType
    case payload
    case rawBytes
    case rawSha256
    case normalizedSha256
    case slices
    case removed
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "kind", "recordId", "projectId", "rootId", "versionId", "parents", "originDeviceId", "modifiedAt", "storageClass", "keyEpoch", "platforms", "path", "payloadType", "payload", "rawBytes", "rawSha256", "normalizedSha256", "slices", "removed"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    kind = try c.decode(String.self, forKey: .kind)
    recordId = try c.decode(String.self, forKey: .recordId)
    guard c.contains(.projectId) else { throw ArrivalFailure.invalidWire }
    projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
    guard c.contains(.rootId) else { throw ArrivalFailure.invalidWire }
    rootId = try c.decodeIfPresent(String.self, forKey: .rootId)
    versionId = try c.decode(String.self, forKey: .versionId)
    parents = try c.decode([String].self, forKey: .parents)
    originDeviceId = try c.decode(String.self, forKey: .originDeviceId)
    modifiedAt = try c.decode(Int64.self, forKey: .modifiedAt)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    keyEpoch = try c.decode(Int.self, forKey: .keyEpoch)
    platforms = try c.decode([CloudPlatform].self, forKey: .platforms)
    path = try c.decodeIfPresent(PortablePath.self, forKey: .path)
    payloadType = try c.decode(String.self, forKey: .payloadType)
    payload = try c.decode(CloudValue.self, forKey: .payload)
    rawBytes = try c.decode(ArrivalCounter.self, forKey: .rawBytes)
    rawSha256 = try c.decode(String.self, forKey: .rawSha256)
    normalizedSha256 = try c.decodeIfPresent(String.self, forKey: .normalizedSha256)
    slices = try c.decode([ArrivalSlice].self, forKey: .slices)
    removed = try c.decodeIfPresent(ArrivalRemoval.self, forKey: .removed)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(v, forKey: .v)
    try c.encode(kind, forKey: .kind)
    try c.encode(recordId, forKey: .recordId)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(rootId, forKey: .rootId)
    try c.encode(versionId, forKey: .versionId)
    try c.encode(parents, forKey: .parents)
    try c.encode(originDeviceId, forKey: .originDeviceId)
    try c.encode(modifiedAt, forKey: .modifiedAt)
    try c.encode(storageClass, forKey: .storageClass)
    try c.encode(keyEpoch, forKey: .keyEpoch)
    try c.encode(platforms, forKey: .platforms)
    try c.encodeIfPresent(path, forKey: .path)
    try c.encode(payloadType, forKey: .payloadType)
    try c.encode(payload, forKey: .payload)
    try c.encode(rawBytes, forKey: .rawBytes)
    try c.encode(rawSha256, forKey: .rawSha256)
    try c.encodeIfPresent(normalizedSha256, forKey: .normalizedSha256)
    try c.encode(slices, forKey: .slices)
    try c.encodeIfPresent(removed, forKey: .removed)
  }
}

public struct ArrivalManifestSlice: Codable, Equatable, Sendable {
  public let entryId: String
  public let versionId: String
  public let fileOffset: ArrivalCounter
  public let partOffset: ArrivalCounter
  public let length: ArrivalCounter
  public let sha256: String
  public init(entryId: String, versionId: String, fileOffset: ArrivalCounter, partOffset: ArrivalCounter, length: ArrivalCounter, sha256: String) {
    self.entryId = entryId
    self.versionId = versionId
    self.fileOffset = fileOffset
    self.partOffset = partOffset
    self.length = length
    self.sha256 = sha256
  }
  private enum CodingKeys: String, CodingKey {
    case entryId
    case versionId
    case fileOffset
    case partOffset
    case length
    case sha256
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["entryId", "versionId", "fileOffset", "partOffset", "length", "sha256"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    entryId = try c.decode(String.self, forKey: .entryId)
    versionId = try c.decode(String.self, forKey: .versionId)
    fileOffset = try c.decode(ArrivalCounter.self, forKey: .fileOffset)
    partOffset = try c.decode(ArrivalCounter.self, forKey: .partOffset)
    length = try c.decode(ArrivalCounter.self, forKey: .length)
    sha256 = try c.decode(String.self, forKey: .sha256)
  }
}

public struct ArrivalErrorDetail: Codable, Equatable, Sendable {
  public let code: String
  public let retryable: Bool
  public let requestId: String
  public let retryAfterMs: Int64?
  public let limitBytes: ArrivalCounter?
  public let usedBytes: ArrivalCounter?
  public let reservedBytes: ArrivalCounter?
  public let neededBytes: ArrivalCounter?
  public let maxPartBytes: ArrivalCounter?
  public let missingParts: [Int]?
  public let currentGeneration: ArrivalCounter?
  public let nextCursor: String?
  public let current: ArrivalIndexAnswer?
  public init(code: String, retryable: Bool, requestId: String, retryAfterMs: Int64? = nil, limitBytes: ArrivalCounter? = nil, usedBytes: ArrivalCounter? = nil, reservedBytes: ArrivalCounter? = nil, neededBytes: ArrivalCounter? = nil, maxPartBytes: ArrivalCounter? = nil, missingParts: [Int]? = nil, currentGeneration: ArrivalCounter? = nil, nextCursor: String? = nil, current: ArrivalIndexAnswer? = nil) {
    self.code = code
    self.retryable = retryable
    self.requestId = requestId
    self.retryAfterMs = retryAfterMs
    self.limitBytes = limitBytes
    self.usedBytes = usedBytes
    self.reservedBytes = reservedBytes
    self.neededBytes = neededBytes
    self.maxPartBytes = maxPartBytes
    self.missingParts = missingParts
    self.currentGeneration = currentGeneration
    self.nextCursor = nextCursor
    self.current = current
  }
  private enum CodingKeys: String, CodingKey {
    case current
    case code
    case retryable
    case requestId
    case retryAfterMs
    case limitBytes
    case usedBytes
    case reservedBytes
    case neededBytes
    case maxPartBytes
    case missingParts
    case currentGeneration
    case nextCursor
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["code", "retryable", "requestId", "retryAfterMs", "limitBytes", "usedBytes", "reservedBytes", "neededBytes", "maxPartBytes", "missingParts", "currentGeneration", "nextCursor", "current"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    code = try c.decode(String.self, forKey: .code)
    retryable = try c.decode(Bool.self, forKey: .retryable)
    requestId = try c.decode(String.self, forKey: .requestId)
    retryAfterMs = try c.decodeIfPresent(Int64.self, forKey: .retryAfterMs)
    limitBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .limitBytes)
    usedBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .usedBytes)
    reservedBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .reservedBytes)
    neededBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .neededBytes)
    maxPartBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .maxPartBytes)
    missingParts = try c.decodeIfPresent([Int].self, forKey: .missingParts)
    currentGeneration = try c.decodeIfPresent(ArrivalCounter.self, forKey: .currentGeneration)
    nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
    current = try c.decodeIfPresent(ArrivalIndexAnswer.self, forKey: .current)
  }
}

public struct ArrivalUnlockCapabilities: Codable, Equatable, Sendable {
  public let mode: String
  public let epoch: Int
  public let brainEpoch: Int
  public let escrowReady: Bool
  public let wrappingKeyId: String?
  public let wrappingPublicKeySpki: String?
  public let serviceSigningKeyId: String?
  public let serviceSigningPublicJwk: CloudPublicJWK?
  public let policyVersion: ArrivalCounter?
  public let recovery: ArrivalRecoveryMetadata?
  public init(mode: String, epoch: Int, brainEpoch: Int, escrowReady: Bool, wrappingKeyId: String? = nil, wrappingPublicKeySpki: String? = nil, serviceSigningKeyId: String? = nil, serviceSigningPublicJwk: CloudPublicJWK? = nil, policyVersion: ArrivalCounter? = nil, recovery: ArrivalRecoveryMetadata? = nil) {
    self.mode = mode
    self.epoch = epoch
    self.brainEpoch = brainEpoch
    self.escrowReady = escrowReady
    self.wrappingKeyId = wrappingKeyId
    self.wrappingPublicKeySpki = wrappingPublicKeySpki
    self.serviceSigningKeyId = serviceSigningKeyId
    self.serviceSigningPublicJwk = serviceSigningPublicJwk
    self.policyVersion = policyVersion
    self.recovery = recovery
  }
  private enum CodingKeys: String, CodingKey {
    case policyVersion
    case recovery
    case mode
    case epoch
    case brainEpoch
    case escrowReady
    case wrappingKeyId
    case wrappingPublicKeySpki
    case serviceSigningKeyId
    case serviceSigningPublicJwk
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["mode", "epoch", "brainEpoch", "escrowReady", "wrappingKeyId", "wrappingPublicKeySpki", "serviceSigningKeyId", "serviceSigningPublicJwk", "policyVersion", "recovery"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    mode = try c.decode(String.self, forKey: .mode)
    epoch = try c.decode(Int.self, forKey: .epoch)
    brainEpoch = try c.decode(Int.self, forKey: .brainEpoch)
    escrowReady = try c.decode(Bool.self, forKey: .escrowReady)
    wrappingKeyId = try c.decodeIfPresent(String.self, forKey: .wrappingKeyId)
    wrappingPublicKeySpki = try c.decodeIfPresent(String.self, forKey: .wrappingPublicKeySpki)
    serviceSigningKeyId = try c.decodeIfPresent(String.self, forKey: .serviceSigningKeyId)
    serviceSigningPublicJwk = try c.decodeIfPresent(CloudPublicJWK.self, forKey: .serviceSigningPublicJwk)
    policyVersion = try c.decodeIfPresent(ArrivalCounter.self, forKey: .policyVersion)
    recovery = try c.decodeIfPresent(ArrivalRecoveryMetadata.self, forKey: .recovery)
  }
}

public struct ArrivalCapabilities: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let protocolName: String
  public let enabled: Bool
  public let storageEntitled: Bool
  public let formats: [String]
  public let maxPartBytes: ArrivalCounter
  public let maxParts: Int
  public let transfersPerDevice: Int
  public let transfersPerAccount: Int
  public let openUploadsPerDevice: Int
  public let controlBodyBytes: Int
  public let storageLimitBytes: ArrivalCounter
  public let storedBytes: ArrivalCounter
  public let reservedBytes: ArrivalCounter
  public let unlock: ArrivalUnlockCapabilities
  public init(v: Int = 2, requestId: String, protocolName: String, enabled: Bool, storageEntitled: Bool, formats: [String], maxPartBytes: ArrivalCounter, maxParts: Int, transfersPerDevice: Int, transfersPerAccount: Int, openUploadsPerDevice: Int, controlBodyBytes: Int, storageLimitBytes: ArrivalCounter, storedBytes: ArrivalCounter, reservedBytes: ArrivalCounter, unlock: ArrivalUnlockCapabilities) {
    self.v = v
    self.requestId = requestId
    self.protocolName = protocolName
    self.enabled = enabled
    self.storageEntitled = storageEntitled
    self.formats = formats
    self.maxPartBytes = maxPartBytes
    self.maxParts = maxParts
    self.transfersPerDevice = transfersPerDevice
    self.transfersPerAccount = transfersPerAccount
    self.openUploadsPerDevice = openUploadsPerDevice
    self.controlBodyBytes = controlBodyBytes
    self.storageLimitBytes = storageLimitBytes
    self.storedBytes = storedBytes
    self.reservedBytes = reservedBytes
    self.unlock = unlock
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case protocolName = "protocol"
    case enabled
    case storageEntitled
    case formats
    case maxPartBytes
    case maxParts
    case transfersPerDevice
    case transfersPerAccount
    case openUploadsPerDevice
    case controlBodyBytes
    case storageLimitBytes
    case storedBytes
    case reservedBytes
    case unlock
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "protocol", "enabled", "storageEntitled", "formats", "maxPartBytes", "maxParts", "transfersPerDevice", "transfersPerAccount", "openUploadsPerDevice", "controlBodyBytes", "storageLimitBytes", "storedBytes", "reservedBytes", "unlock"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    protocolName = try c.decode(String.self, forKey: .protocolName)
    enabled = try c.decode(Bool.self, forKey: .enabled)
    storageEntitled = try c.decode(Bool.self, forKey: .storageEntitled)
    formats = try c.decode([String].self, forKey: .formats)
    maxPartBytes = try c.decode(ArrivalCounter.self, forKey: .maxPartBytes)
    maxParts = try c.decode(Int.self, forKey: .maxParts)
    transfersPerDevice = try c.decode(Int.self, forKey: .transfersPerDevice)
    transfersPerAccount = try c.decode(Int.self, forKey: .transfersPerAccount)
    openUploadsPerDevice = try c.decode(Int.self, forKey: .openUploadsPerDevice)
    controlBodyBytes = try c.decode(Int.self, forKey: .controlBodyBytes)
    storageLimitBytes = try c.decode(ArrivalCounter.self, forKey: .storageLimitBytes)
    storedBytes = try c.decode(ArrivalCounter.self, forKey: .storedBytes)
    reservedBytes = try c.decode(ArrivalCounter.self, forKey: .reservedBytes)
    unlock = try c.decode(ArrivalUnlockCapabilities.self, forKey: .unlock)
  }
}

public struct ArrivalInventoryKind: Codable, Equatable, Sendable {
  public let kind: String
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let root: String
  public init(kind: String, items: ArrivalCounter, bytes: ArrivalCounter, root: String) {
    self.kind = kind
    self.items = items
    self.bytes = bytes
    self.root = root
  }
  private enum CodingKeys: String, CodingKey {
    case kind
    case items
    case bytes
    case root
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["kind", "items", "bytes", "root"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    kind = try c.decode(String.self, forKey: .kind)
    items = try c.decode(ArrivalCounter.self, forKey: .items)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    root = try c.decode(String.self, forKey: .root)
  }
}

public struct ArrivalInventory: Codable, Equatable, Sendable {
  public let complete: Bool
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let root: String
  public let kinds: [ArrivalInventoryKind]
  public let leaves: [ArrivalInventoryPartition]?
  public init(complete: Bool, items: ArrivalCounter, bytes: ArrivalCounter, root: String, kinds: [ArrivalInventoryKind], leaves: [ArrivalInventoryPartition]? = nil) {
    self.complete = complete
    self.items = items
    self.bytes = bytes
    self.root = root
    self.kinds = kinds
    self.leaves = leaves
  }
  private enum CodingKeys: String, CodingKey {
    case leaves
    case complete
    case items
    case bytes
    case root
    case kinds
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["complete", "items", "bytes", "root", "kinds", "leaves"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    complete = try c.decode(Bool.self, forKey: .complete)
    items = try c.decode(ArrivalCounter.self, forKey: .items)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    root = try c.decode(String.self, forKey: .root)
    kinds = try c.decode([ArrivalInventoryKind].self, forKey: .kinds)
    leaves = try c.decodeIfPresent([ArrivalInventoryPartition].self, forKey: .leaves)
  }
}

public struct ArrivalBundleReceipt: Codable, Equatable, Sendable {
  public let bundleId: String
  public let descriptorHash: String
  public let cipherBytes: ArrivalCounter
  public let partsRoot: String
  public let committedAt: Int64
  public let sequence: ArrivalCounter
  public init(bundleId: String, descriptorHash: String, cipherBytes: ArrivalCounter, partsRoot: String, committedAt: Int64, sequence: ArrivalCounter) {
    self.bundleId = bundleId
    self.descriptorHash = descriptorHash
    self.cipherBytes = cipherBytes
    self.partsRoot = partsRoot
    self.committedAt = committedAt
    self.sequence = sequence
  }
  private enum CodingKeys: String, CodingKey {
    case bundleId
    case descriptorHash
    case cipherBytes
    case partsRoot
    case committedAt
    case sequence
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["bundleId", "descriptorHash", "cipherBytes", "partsRoot", "committedAt", "sequence"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    cipherBytes = try c.decode(ArrivalCounter.self, forKey: .cipherBytes)
    partsRoot = try c.decode(String.self, forKey: .partsRoot)
    committedAt = try c.decode(Int64.self, forKey: .committedAt)
    sequence = try c.decode(ArrivalCounter.self, forKey: .sequence)
  }
}

public struct ArrivalPartReceipt: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let uploadId: String
  public let partNumber: Int
  public let bytes: ArrivalCounter
  public let sha256: String
  public let etag: String
  public let storedAt: Int64
  public init(v: Int = 2, requestId: String, uploadId: String, partNumber: Int, bytes: ArrivalCounter, sha256: String, etag: String, storedAt: Int64) {
    self.v = v
    self.requestId = requestId
    self.uploadId = uploadId
    self.partNumber = partNumber
    self.bytes = bytes
    self.sha256 = sha256
    self.etag = etag
    self.storedAt = storedAt
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case uploadId
    case partNumber
    case bytes
    case sha256
    case etag
    case storedAt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "uploadId", "partNumber", "bytes", "sha256", "etag", "storedAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    uploadId = try c.decode(String.self, forKey: .uploadId)
    partNumber = try c.decode(Int.self, forKey: .partNumber)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    sha256 = try c.decode(String.self, forKey: .sha256)
    etag = try c.decode(String.self, forKey: .etag)
    storedAt = try c.decode(Int64.self, forKey: .storedAt)
  }
}

public struct ArrivalStoredPart: Codable, Equatable, Sendable {
  public let n: Int
  public let bytes: ArrivalCounter
  public let sha256: String
  public let etag: String
  public let storedAt: Int64
  public init(n: Int, bytes: ArrivalCounter, sha256: String, etag: String, storedAt: Int64) {
    self.n = n
    self.bytes = bytes
    self.sha256 = sha256
    self.etag = etag
    self.storedAt = storedAt
  }
  private enum CodingKeys: String, CodingKey {
    case n
    case bytes
    case sha256
    case etag
    case storedAt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["n", "bytes", "sha256", "etag", "storedAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    n = try c.decode(Int.self, forKey: .n)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    sha256 = try c.decode(String.self, forKey: .sha256)
    etag = try c.decode(String.self, forKey: .etag)
    storedAt = try c.decode(Int64.self, forKey: .storedAt)
  }
}

public struct ArrivalStartPart: Codable, Equatable, Sendable {
  public let n: Int
  public let putTicket: String
  public let expiresAt: Int64
  public init(n: Int, putTicket: String, expiresAt: Int64) {
    self.n = n
    self.putTicket = putTicket
    self.expiresAt = expiresAt
  }
  private enum CodingKeys: String, CodingKey {
    case n
    case putTicket
    case expiresAt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["n", "putTicket", "expiresAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    n = try c.decode(Int.self, forKey: .n)
    putTicket = try c.decode(String.self, forKey: .putTicket)
    expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
  }
}

public struct ArrivalStartRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let descriptor: ArrivalDescriptor
  public init(requestId: String, descriptor: ArrivalDescriptor) {
    self.requestId = requestId
    self.descriptor = descriptor
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case descriptor
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "descriptor"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    descriptor = try c.decode(ArrivalDescriptor.self, forKey: .descriptor)
  }
}

public struct ArrivalStartAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let bundleId: String
  public let uploadId: String
  public let descriptorHash: String
  public let expiresAt: Int64
  public let parts: [ArrivalStartPart]
  public init(v: Int = 2, requestId: String, bundleId: String, uploadId: String, descriptorHash: String, expiresAt: Int64, parts: [ArrivalStartPart]) {
    self.v = v
    self.requestId = requestId
    self.bundleId = bundleId
    self.uploadId = uploadId
    self.descriptorHash = descriptorHash
    self.expiresAt = expiresAt
    self.parts = parts
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case bundleId
    case uploadId
    case descriptorHash
    case expiresAt
    case parts
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "bundleId", "uploadId", "descriptorHash", "expiresAt", "parts"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    uploadId = try c.decode(String.self, forKey: .uploadId)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
    parts = try c.decode([ArrivalStartPart].self, forKey: .parts)
  }
}

public struct ArrivalStatusAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let bundleId: String
  public let uploadId: String
  public let descriptorHash: String
  public let state: String
  public let expiresAt: Int64
  public let parts: [ArrivalStoredPart]
  public let nextCursor: String?
  public let receipt: ArrivalBundleReceipt?
  public init(v: Int = 2, requestId: String, bundleId: String, uploadId: String, descriptorHash: String, state: String, expiresAt: Int64, parts: [ArrivalStoredPart], nextCursor: String?, receipt: ArrivalBundleReceipt? = nil) {
    self.v = v
    self.requestId = requestId
    self.bundleId = bundleId
    self.uploadId = uploadId
    self.descriptorHash = descriptorHash
    self.state = state
    self.expiresAt = expiresAt
    self.parts = parts
    self.nextCursor = nextCursor
    self.receipt = receipt
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case bundleId
    case uploadId
    case descriptorHash
    case state
    case expiresAt
    case parts
    case nextCursor
    case receipt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "bundleId", "uploadId", "descriptorHash", "state", "expiresAt", "parts", "nextCursor", "receipt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    uploadId = try c.decode(String.self, forKey: .uploadId)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    state = try c.decode(String.self, forKey: .state)
    expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
    parts = try c.decode([ArrivalStoredPart].self, forKey: .parts)
    guard c.contains(.nextCursor) else { throw ArrivalFailure.invalidWire }
    nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
    receipt = try c.decodeIfPresent(ArrivalBundleReceipt.self, forKey: .receipt)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(v, forKey: .v)
    try c.encode(requestId, forKey: .requestId)
    try c.encode(bundleId, forKey: .bundleId)
    try c.encode(uploadId, forKey: .uploadId)
    try c.encode(descriptorHash, forKey: .descriptorHash)
    try c.encode(state, forKey: .state)
    try c.encode(expiresAt, forKey: .expiresAt)
    try c.encode(parts, forKey: .parts)
    try c.encode(nextCursor, forKey: .nextCursor)
    try c.encodeIfPresent(receipt, forKey: .receipt)
  }
}

public struct ArrivalTicketsRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let direction: String
  public let partNumbers: [Int]
  public let descriptorHash: String
  public init(requestId: String, direction: String, partNumbers: [Int], descriptorHash: String) {
    self.requestId = requestId
    self.direction = direction
    self.partNumbers = partNumbers
    self.descriptorHash = descriptorHash
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case direction
    case partNumbers
    case descriptorHash
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "direction", "partNumbers", "descriptorHash"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    direction = try c.decode(String.self, forKey: .direction)
    partNumbers = try c.decode([Int].self, forKey: .partNumbers)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
  }
}

public struct ArrivalTransferTicket: Codable, Equatable, Sendable {
  public let n: Int
  public let url: String
  public let method: String
  public let headers: [String:String]
  public let expiresAt: Int64
  public init(n: Int, url: String, method: String, headers: [String:String], expiresAt: Int64) {
    self.n = n
    self.url = url
    self.method = method
    self.headers = headers
    self.expiresAt = expiresAt
  }
  private enum CodingKeys: String, CodingKey {
    case n
    case url
    case method
    case headers
    case expiresAt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["n", "url", "method", "headers", "expiresAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    n = try c.decode(Int.self, forKey: .n)
    url = try c.decode(String.self, forKey: .url)
    method = try c.decode(String.self, forKey: .method)
    headers = try c.decode([String:String].self, forKey: .headers)
    expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
  }
}

public struct ArrivalTicketsAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let tickets: [ArrivalTransferTicket]
  public init(v: Int = 2, requestId: String, tickets: [ArrivalTransferTicket]) {
    self.v = v
    self.requestId = requestId
    self.tickets = tickets
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case tickets
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "tickets"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    tickets = try c.decode([ArrivalTransferTicket].self, forKey: .tickets)
  }
}

public struct ArrivalFinishRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let descriptorHash: String
  public let partsRoot: String
  public init(requestId: String, descriptorHash: String, partsRoot: String) {
    self.requestId = requestId
    self.descriptorHash = descriptorHash
    self.partsRoot = partsRoot
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case descriptorHash
    case partsRoot
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "descriptorHash", "partsRoot"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    partsRoot = try c.decode(String.self, forKey: .partsRoot)
  }
}

public struct ArrivalFinishAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let bundleId: String
  public let descriptorHash: String
  public let cipherBytes: ArrivalCounter
  public let partsRoot: String
  public let committedAt: Int64
  public let sequence: ArrivalCounter
  public init(v: Int = 2, requestId: String, bundleId: String, descriptorHash: String, cipherBytes: ArrivalCounter, partsRoot: String, committedAt: Int64, sequence: ArrivalCounter) {
    self.v = v
    self.requestId = requestId
    self.bundleId = bundleId
    self.descriptorHash = descriptorHash
    self.cipherBytes = cipherBytes
    self.partsRoot = partsRoot
    self.committedAt = committedAt
    self.sequence = sequence
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case bundleId
    case descriptorHash
    case cipherBytes
    case partsRoot
    case committedAt
    case sequence
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "bundleId", "descriptorHash", "cipherBytes", "partsRoot", "committedAt", "sequence"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    bundleId = try c.decode(String.self, forKey: .bundleId)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    cipherBytes = try c.decode(ArrivalCounter.self, forKey: .cipherBytes)
    partsRoot = try c.decode(String.self, forKey: .partsRoot)
    committedAt = try c.decode(Int64.self, forKey: .committedAt)
    sequence = try c.decode(ArrivalCounter.self, forKey: .sequence)
  }
}

public struct ArrivalPublishIndexRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let scope: String
  public let projectId: String?
  public let parentGeneration: ArrivalCounter
  public let descriptorHash: String
  public let indexBundleIds: [String]
  public let inventory: ArrivalInventory
  public let signature: String
  public let members: [ArrivalIndexMember]?
  public let deleteIntent: ArrivalDeleteIntent?
  public init(requestId: String, scope: String, projectId: String?, parentGeneration: ArrivalCounter, descriptorHash: String, indexBundleIds: [String], inventory: ArrivalInventory, signature: String, members: [ArrivalIndexMember]? = nil, deleteIntent: ArrivalDeleteIntent? = nil) {
    self.requestId = requestId
    self.scope = scope
    self.projectId = projectId
    self.parentGeneration = parentGeneration
    self.descriptorHash = descriptorHash
    self.indexBundleIds = indexBundleIds
    self.inventory = inventory
    self.signature = signature
    self.members = members
    self.deleteIntent = deleteIntent
  }
  private enum CodingKeys: String, CodingKey {
    case members
    case deleteIntent
    case requestId
    case scope
    case projectId
    case parentGeneration
    case descriptorHash
    case indexBundleIds
    case inventory
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "scope", "projectId", "parentGeneration", "descriptorHash", "indexBundleIds", "inventory", "signature", "members", "deleteIntent"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    scope = try c.decode(String.self, forKey: .scope)
    guard c.contains(.projectId) else { throw ArrivalFailure.invalidWire }
    projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
    parentGeneration = try c.decode(ArrivalCounter.self, forKey: .parentGeneration)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    indexBundleIds = try c.decode([String].self, forKey: .indexBundleIds)
    inventory = try c.decode(ArrivalInventory.self, forKey: .inventory)
    signature = try c.decode(String.self, forKey: .signature)
    members = try c.decodeIfPresent([ArrivalIndexMember].self, forKey: .members)
    deleteIntent = try c.decodeIfPresent(ArrivalDeleteIntent.self, forKey: .deleteIntent)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(requestId, forKey: .requestId)
    try c.encode(scope, forKey: .scope)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(parentGeneration, forKey: .parentGeneration)
    try c.encode(descriptorHash, forKey: .descriptorHash)
    try c.encode(indexBundleIds, forKey: .indexBundleIds)
    try c.encode(inventory, forKey: .inventory)
    try c.encode(signature, forKey: .signature)
    try c.encodeIfPresent(members, forKey: .members)
    try c.encodeIfPresent(deleteIntent, forKey: .deleteIntent)
  }
}

public struct ArrivalIndexPublished: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let generation: ArrivalCounter
  public let parentGeneration: ArrivalCounter
  public let descriptorHash: String
  public let inventory: ArrivalInventory
  public let sequence: ArrivalCounter
  public let committedAt: Int64
  public init(v: Int = 2, requestId: String, generation: ArrivalCounter, parentGeneration: ArrivalCounter, descriptorHash: String, inventory: ArrivalInventory, sequence: ArrivalCounter, committedAt: Int64) {
    self.v = v
    self.requestId = requestId
    self.generation = generation
    self.parentGeneration = parentGeneration
    self.descriptorHash = descriptorHash
    self.inventory = inventory
    self.sequence = sequence
    self.committedAt = committedAt
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case generation
    case parentGeneration
    case descriptorHash
    case inventory
    case sequence
    case committedAt
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "generation", "parentGeneration", "descriptorHash", "inventory", "sequence", "committedAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    parentGeneration = try c.decode(ArrivalCounter.self, forKey: .parentGeneration)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    inventory = try c.decode(ArrivalInventory.self, forKey: .inventory)
    sequence = try c.decode(ArrivalCounter.self, forKey: .sequence)
    committedAt = try c.decode(Int64.self, forKey: .committedAt)
  }
}

public struct ArrivalIndexAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let generation: ArrivalCounter
  public let descriptorHash: String
  public let indexBundleIds: [String]
  public let inventory: ArrivalInventory
  public let createdBy: String
  public let signature: String
  public let members: [ArrivalIndexMember]?
  public let deleteIntent: ArrivalDeleteIntent?
  public let publisherSignPublicJwk: CloudPublicJWK?
  public let committedAt: Int64?
  public init(v: Int = 2, requestId: String, generation: ArrivalCounter, descriptorHash: String, indexBundleIds: [String], inventory: ArrivalInventory, createdBy: String, signature: String, members: [ArrivalIndexMember]? = nil, deleteIntent: ArrivalDeleteIntent? = nil, publisherSignPublicJwk: CloudPublicJWK? = nil, committedAt: Int64? = nil) {
    self.v = v
    self.requestId = requestId
    self.generation = generation
    self.descriptorHash = descriptorHash
    self.indexBundleIds = indexBundleIds
    self.inventory = inventory
    self.createdBy = createdBy
    self.signature = signature
    self.members = members
    self.deleteIntent = deleteIntent
    self.publisherSignPublicJwk = publisherSignPublicJwk
    self.committedAt = committedAt
  }
  private enum CodingKeys: String, CodingKey {
    case members
    case deleteIntent
    case publisherSignPublicJwk
    case committedAt
    case v
    case requestId
    case generation
    case descriptorHash
    case indexBundleIds
    case inventory
    case createdBy
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "generation", "descriptorHash", "indexBundleIds", "inventory", "createdBy", "signature", "members", "deleteIntent", "publisherSignPublicJwk", "committedAt"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    indexBundleIds = try c.decode([String].self, forKey: .indexBundleIds)
    inventory = try c.decode(ArrivalInventory.self, forKey: .inventory)
    createdBy = try c.decode(String.self, forKey: .createdBy)
    signature = try c.decode(String.self, forKey: .signature)
    members = try c.decodeIfPresent([ArrivalIndexMember].self, forKey: .members)
    deleteIntent = try c.decodeIfPresent(ArrivalDeleteIntent.self, forKey: .deleteIntent)
    publisherSignPublicJwk = try c.decodeIfPresent(CloudPublicJWK.self, forKey: .publisherSignPublicJwk)
    committedAt = try c.decodeIfPresent(Int64.self, forKey: .committedAt)
  }
}

public struct ArrivalEvent: Codable, Equatable, Sendable {
  public let sequence: ArrivalCounter
  public let type: String
  public let id: String
  public let descriptorHash: String
  public let generation: ArrivalCounter?
  public init(sequence: ArrivalCounter, type: String, id: String, descriptorHash: String, generation: ArrivalCounter? = nil) {
    self.sequence = sequence
    self.type = type
    self.id = id
    self.descriptorHash = descriptorHash
    self.generation = generation
  }
  private enum CodingKeys: String, CodingKey {
    case sequence
    case type
    case id
    case descriptorHash
    case generation
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["sequence", "type", "id", "descriptorHash", "generation"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    sequence = try c.decode(ArrivalCounter.self, forKey: .sequence)
    type = try c.decode(String.self, forKey: .type)
    id = try c.decode(String.self, forKey: .id)
    descriptorHash = try c.decode(String.self, forKey: .descriptorHash)
    generation = try c.decodeIfPresent(ArrivalCounter.self, forKey: .generation)
  }
}

public struct ArrivalChangesAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let events: [ArrivalEvent]
  public let next: ArrivalCounter
  public let head: ArrivalCounter
  public let more: Bool
  public init(v: Int = 2, requestId: String, events: [ArrivalEvent], next: ArrivalCounter, head: ArrivalCounter, more: Bool) {
    self.v = v
    self.requestId = requestId
    self.events = events
    self.next = next
    self.head = head
    self.more = more
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case events
    case next
    case head
    case more
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "events", "next", "head", "more"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    events = try c.decode([ArrivalEvent].self, forKey: .events)
    next = try c.decode(ArrivalCounter.self, forKey: .next)
    head = try c.decode(ArrivalCounter.self, forKey: .head)
    more = try c.decode(Bool.self, forKey: .more)
  }
}

public struct ArrivalEscrowRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let epoch: Int
  public let expectedPolicyVersion: ArrivalCounter
  public let wrappingKeyId: String
  public let wrappedRoot: String
  public let rootFingerprint: String
  public let signature: String
  public init(requestId: String, epoch: Int, expectedPolicyVersion: ArrivalCounter, wrappingKeyId: String, wrappedRoot: String, rootFingerprint: String, signature: String) {
    self.requestId = requestId
    self.epoch = epoch
    self.expectedPolicyVersion = expectedPolicyVersion
    self.wrappingKeyId = wrappingKeyId
    self.wrappedRoot = wrappedRoot
    self.rootFingerprint = rootFingerprint
    self.signature = signature
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case epoch
    case expectedPolicyVersion
    case wrappingKeyId
    case wrappedRoot
    case rootFingerprint
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "epoch", "expectedPolicyVersion", "wrappingKeyId", "wrappedRoot", "rootFingerprint", "signature"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    epoch = try c.decode(Int.self, forKey: .epoch)
    expectedPolicyVersion = try c.decode(ArrivalCounter.self, forKey: .expectedPolicyVersion)
    wrappingKeyId = try c.decode(String.self, forKey: .wrappingKeyId)
    wrappedRoot = try c.decode(String.self, forKey: .wrappedRoot)
    rootFingerprint = try c.decode(String.self, forKey: .rootFingerprint)
    signature = try c.decode(String.self, forKey: .signature)
  }
}

public struct ArrivalEscrowAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let epoch: Int
  public let policyVersion: ArrivalCounter
  public let escrowReady: Bool
  public init(v: Int = 2, requestId: String, epoch: Int, policyVersion: ArrivalCounter, escrowReady: Bool) {
    self.v = v
    self.requestId = requestId
    self.epoch = epoch
    self.policyVersion = policyVersion
    self.escrowReady = escrowReady
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case epoch
    case policyVersion
    case escrowReady
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "epoch", "policyVersion", "escrowReady"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    epoch = try c.decode(Int.self, forKey: .epoch)
    policyVersion = try c.decode(ArrivalCounter.self, forKey: .policyVersion)
    escrowReady = try c.decode(Bool.self, forKey: .escrowReady)
  }
}

public struct ArrivalReleaseRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let storageClass: CloudStorageClass
  public let epoch: Int
  public let expectedPolicyVersion: ArrivalCounter
  public let targetKeyHash: String
  public let signature: String
  public init(requestId: String, storageClass: CloudStorageClass, epoch: Int, expectedPolicyVersion: ArrivalCounter, targetKeyHash: String, signature: String) {
    self.requestId = requestId
    self.storageClass = storageClass
    self.epoch = epoch
    self.expectedPolicyVersion = expectedPolicyVersion
    self.targetKeyHash = targetKeyHash
    self.signature = signature
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case storageClass
    case epoch
    case expectedPolicyVersion
    case targetKeyHash
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "storageClass", "epoch", "expectedPolicyVersion", "targetKeyHash", "signature"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    epoch = try c.decode(Int.self, forKey: .epoch)
    expectedPolicyVersion = try c.decode(ArrivalCounter.self, forKey: .expectedPolicyVersion)
    targetKeyHash = try c.decode(String.self, forKey: .targetKeyHash)
    signature = try c.decode(String.self, forKey: .signature)
  }
}

public struct ArrivalKeyEnvelope: Codable, Equatable, Sendable {
  public let v: Int
  public let issuer: String
  public let serviceKeyId: String
  public let targetDeviceId: String
  public let targetKeyHash: String
  public let sub: String
  public let storageClass: CloudStorageClass
  public let epoch: Int
  public let vaultVersion: ArrivalCounter
  public let ephemeralPublicJwk: CloudPublicJWK
  public let salt: String
  public let nonce: String
  public let ciphertext: String
  public let tag: String
  public let canaryHash: String
  public let expiresAt: Int64
  public let signature: String
  public init(v: Int = 2, issuer: String, serviceKeyId: String, targetDeviceId: String, targetKeyHash: String, sub: String, storageClass: CloudStorageClass, epoch: Int, vaultVersion: ArrivalCounter, ephemeralPublicJwk: CloudPublicJWK, salt: String, nonce: String, ciphertext: String, tag: String, canaryHash: String, expiresAt: Int64, signature: String) {
    self.v = v
    self.issuer = issuer
    self.serviceKeyId = serviceKeyId
    self.targetDeviceId = targetDeviceId
    self.targetKeyHash = targetKeyHash
    self.sub = sub
    self.storageClass = storageClass
    self.epoch = epoch
    self.vaultVersion = vaultVersion
    self.ephemeralPublicJwk = ephemeralPublicJwk
    self.salt = salt
    self.nonce = nonce
    self.ciphertext = ciphertext
    self.tag = tag
    self.canaryHash = canaryHash
    self.expiresAt = expiresAt
    self.signature = signature
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case issuer
    case serviceKeyId
    case targetDeviceId
    case targetKeyHash
    case sub
    case storageClass
    case epoch
    case vaultVersion
    case ephemeralPublicJwk
    case salt
    case nonce
    case ciphertext
    case tag
    case canaryHash
    case expiresAt
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "issuer", "serviceKeyId", "targetDeviceId", "targetKeyHash", "sub", "storageClass", "epoch", "vaultVersion", "ephemeralPublicJwk", "salt", "nonce", "ciphertext", "tag", "canaryHash", "expiresAt", "signature"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    issuer = try c.decode(String.self, forKey: .issuer)
    serviceKeyId = try c.decode(String.self, forKey: .serviceKeyId)
    targetDeviceId = try c.decode(String.self, forKey: .targetDeviceId)
    targetKeyHash = try c.decode(String.self, forKey: .targetKeyHash)
    sub = try c.decode(String.self, forKey: .sub)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    epoch = try c.decode(Int.self, forKey: .epoch)
    vaultVersion = try c.decode(ArrivalCounter.self, forKey: .vaultVersion)
    ephemeralPublicJwk = try c.decode(CloudPublicJWK.self, forKey: .ephemeralPublicJwk)
    salt = try c.decode(String.self, forKey: .salt)
    nonce = try c.decode(String.self, forKey: .nonce)
    ciphertext = try c.decode(String.self, forKey: .ciphertext)
    tag = try c.decode(String.self, forKey: .tag)
    canaryHash = try c.decode(String.self, forKey: .canaryHash)
    expiresAt = try c.decode(Int64.self, forKey: .expiresAt)
    signature = try c.decode(String.self, forKey: .signature)
  }
}

public struct ArrivalReleaseAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let releaseId: String
  public let epoch: Int
  public let policyVersion: ArrivalCounter
  public let envelope: ArrivalKeyEnvelope
  public init(v: Int = 2, requestId: String, releaseId: String, epoch: Int, policyVersion: ArrivalCounter, envelope: ArrivalKeyEnvelope) {
    self.v = v
    self.requestId = requestId
    self.releaseId = releaseId
    self.epoch = epoch
    self.policyVersion = policyVersion
    self.envelope = envelope
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case releaseId
    case epoch
    case policyVersion
    case envelope
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "releaseId", "epoch", "policyVersion", "envelope"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    releaseId = try c.decode(String.self, forKey: .releaseId)
    epoch = try c.decode(Int.self, forKey: .epoch)
    policyVersion = try c.decode(ArrivalCounter.self, forKey: .policyVersion)
    envelope = try c.decode(ArrivalKeyEnvelope.self, forKey: .envelope)
  }
}

public struct ArrivalAckRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let releaseId: String
  public let storageClass: CloudStorageClass
  public let epoch: Int
  public let policyVersion: ArrivalCounter
  public let canary: String
  public let signature: String
  public init(requestId: String, releaseId: String, storageClass: CloudStorageClass, epoch: Int, policyVersion: ArrivalCounter, canary: String, signature: String) {
    self.requestId = requestId
    self.releaseId = releaseId
    self.storageClass = storageClass
    self.epoch = epoch
    self.policyVersion = policyVersion
    self.canary = canary
    self.signature = signature
  }
  private enum CodingKeys: String, CodingKey {
    case requestId
    case releaseId
    case storageClass
    case epoch
    case policyVersion
    case canary
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "releaseId", "storageClass", "epoch", "policyVersion", "canary", "signature"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    releaseId = try c.decode(String.self, forKey: .releaseId)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    epoch = try c.decode(Int.self, forKey: .epoch)
    policyVersion = try c.decode(ArrivalCounter.self, forKey: .policyVersion)
    canary = try c.decode(String.self, forKey: .canary)
    signature = try c.decode(String.self, forKey: .signature)
  }
}

public struct ArrivalAckAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let opened: Bool
  public let approved: Bool
  public let storageClass: CloudStorageClass
  public let epoch: Int
  public let policyVersion: ArrivalCounter
  public init(v: Int = 2, requestId: String, opened: Bool, approved: Bool, storageClass: CloudStorageClass, epoch: Int, policyVersion: ArrivalCounter) {
    self.v = v
    self.requestId = requestId
    self.opened = opened
    self.approved = approved
    self.storageClass = storageClass
    self.epoch = epoch
    self.policyVersion = policyVersion
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case opened
    case approved
    case storageClass
    case epoch
    case policyVersion
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "opened", "approved", "storageClass", "epoch", "policyVersion"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    opened = try c.decode(Bool.self, forKey: .opened)
    approved = try c.decode(Bool.self, forKey: .approved)
    storageClass = try c.decode(CloudStorageClass.self, forKey: .storageClass)
    epoch = try c.decode(Int.self, forKey: .epoch)
    policyVersion = try c.decode(ArrivalCounter.self, forKey: .policyVersion)
  }
}

public struct ArrivalPolicyRequest: Codable, Equatable, Sendable {
  public let requestId: String
  public let expectedPolicyVersion: ArrivalCounter
  public let mode: String
  public let recoveryProof: CloudValue?
  public let signature: String
  public let escrow: ArrivalEscrowRequest?
  public init(requestId: String, expectedPolicyVersion: ArrivalCounter, mode: String, recoveryProof: CloudValue? = nil, signature: String, escrow: ArrivalEscrowRequest? = nil) {
    self.requestId = requestId
    self.expectedPolicyVersion = expectedPolicyVersion
    self.mode = mode
    self.recoveryProof = recoveryProof
    self.signature = signature
    self.escrow = escrow
  }
  private enum CodingKeys: String, CodingKey {
    case escrow
    case requestId
    case expectedPolicyVersion
    case mode
    case recoveryProof
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "expectedPolicyVersion", "mode", "recoveryProof", "signature", "escrow"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    expectedPolicyVersion = try c.decode(ArrivalCounter.self, forKey: .expectedPolicyVersion)
    mode = try c.decode(String.self, forKey: .mode)
    recoveryProof = try c.decodeIfPresent(CloudValue.self, forKey: .recoveryProof)
    signature = try c.decode(String.self, forKey: .signature)
    escrow = try c.decodeIfPresent(ArrivalEscrowRequest.self, forKey: .escrow)
  }
}

public struct ArrivalPolicyAnswer: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let policyVersion: ArrivalCounter
  public let mode: String
  public let escrowReady: Bool
  public init(v: Int = 2, requestId: String, policyVersion: ArrivalCounter, mode: String, escrowReady: Bool) {
    self.v = v
    self.requestId = requestId
    self.policyVersion = policyVersion
    self.mode = mode
    self.escrowReady = escrowReady
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case policyVersion
    case mode
    case escrowReady
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "policyVersion", "mode", "escrowReady"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    policyVersion = try c.decode(ArrivalCounter.self, forKey: .policyVersion)
    mode = try c.decode(String.self, forKey: .mode)
    escrowReady = try c.decode(Bool.self, forKey: .escrowReady)
  }
}

public struct ArrivalProgressRow: Codable, Equatable, Sendable {
  public let kind: String
  public let projectId: String?
  public let targetRoot: String
  public let verifiedRoot: String?
  public let arrivedItems: ArrivalCounter
  public let arrivedBytes: ArrivalCounter
  public let arrivingItems: ArrivalCounter
  public let arrivingBytes: ArrivalCounter
  public let waitingItems: ArrivalCounter
  public let waitingBytes: ArrivalCounter
  public let transferBytesDone: ArrivalCounter
  public let transferBytesTotal: ArrivalCounter
  public let reason: String?
  public let neededBytes: ArrivalCounter?
  public let localAbsence: ArrivalLocalAbsence?
  public init(kind: String, projectId: String?, targetRoot: String, verifiedRoot: String?, arrivedItems: ArrivalCounter, arrivedBytes: ArrivalCounter, arrivingItems: ArrivalCounter, arrivingBytes: ArrivalCounter, waitingItems: ArrivalCounter, waitingBytes: ArrivalCounter, transferBytesDone: ArrivalCounter, transferBytesTotal: ArrivalCounter, reason: String? = nil, neededBytes: ArrivalCounter? = nil, localAbsence: ArrivalLocalAbsence? = nil) {
    self.kind = kind
    self.projectId = projectId
    self.targetRoot = targetRoot
    self.verifiedRoot = verifiedRoot
    self.arrivedItems = arrivedItems
    self.arrivedBytes = arrivedBytes
    self.arrivingItems = arrivingItems
    self.arrivingBytes = arrivingBytes
    self.waitingItems = waitingItems
    self.waitingBytes = waitingBytes
    self.transferBytesDone = transferBytesDone
    self.transferBytesTotal = transferBytesTotal
    self.reason = reason
    self.neededBytes = neededBytes
    self.localAbsence = localAbsence
  }
  private enum CodingKeys: String, CodingKey {
    case localAbsence
    case kind
    case projectId
    case targetRoot
    case verifiedRoot
    case arrivedItems
    case arrivedBytes
    case arrivingItems
    case arrivingBytes
    case waitingItems
    case waitingBytes
    case transferBytesDone
    case transferBytesTotal
    case reason
    case neededBytes
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["kind", "projectId", "targetRoot", "verifiedRoot", "arrivedItems", "arrivedBytes", "arrivingItems", "arrivingBytes", "waitingItems", "waitingBytes", "transferBytesDone", "transferBytesTotal", "reason", "neededBytes", "localAbsence"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    kind = try c.decode(String.self, forKey: .kind)
    guard c.contains(.projectId) else { throw ArrivalFailure.invalidWire }
    projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
    targetRoot = try c.decode(String.self, forKey: .targetRoot)
    guard c.contains(.verifiedRoot) else { throw ArrivalFailure.invalidWire }
    verifiedRoot = try c.decodeIfPresent(String.self, forKey: .verifiedRoot)
    arrivedItems = try c.decode(ArrivalCounter.self, forKey: .arrivedItems)
    arrivedBytes = try c.decode(ArrivalCounter.self, forKey: .arrivedBytes)
    arrivingItems = try c.decode(ArrivalCounter.self, forKey: .arrivingItems)
    arrivingBytes = try c.decode(ArrivalCounter.self, forKey: .arrivingBytes)
    waitingItems = try c.decode(ArrivalCounter.self, forKey: .waitingItems)
    waitingBytes = try c.decode(ArrivalCounter.self, forKey: .waitingBytes)
    transferBytesDone = try c.decode(ArrivalCounter.self, forKey: .transferBytesDone)
    transferBytesTotal = try c.decode(ArrivalCounter.self, forKey: .transferBytesTotal)
    reason = try c.decodeIfPresent(String.self, forKey: .reason)
    neededBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .neededBytes)
    localAbsence = try c.decodeIfPresent(ArrivalLocalAbsence.self, forKey: .localAbsence)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(targetRoot, forKey: .targetRoot)
    try c.encode(verifiedRoot, forKey: .verifiedRoot)
    try c.encode(arrivedItems, forKey: .arrivedItems)
    try c.encode(arrivedBytes, forKey: .arrivedBytes)
    try c.encode(arrivingItems, forKey: .arrivingItems)
    try c.encode(arrivingBytes, forKey: .arrivingBytes)
    try c.encode(waitingItems, forKey: .waitingItems)
    try c.encode(waitingBytes, forKey: .waitingBytes)
    try c.encode(transferBytesDone, forKey: .transferBytesDone)
    try c.encode(transferBytesTotal, forKey: .transferBytesTotal)
    try c.encodeIfPresent(reason, forKey: .reason)
    try c.encodeIfPresent(neededBytes, forKey: .neededBytes)
    try c.encodeIfPresent(localAbsence, forKey: .localAbsence)
  }
}

public struct ArrivalProgressSample: Codable, Equatable, Sendable {
  public let at: Int64
  public let transferredBytes: ArrivalCounter
  public let activeMilliseconds: Int64
  public init(at: Int64, transferredBytes: ArrivalCounter, activeMilliseconds: Int64) {
    self.at = at
    self.transferredBytes = transferredBytes
    self.activeMilliseconds = activeMilliseconds
  }
  private enum CodingKeys: String, CodingKey {
    case at
    case transferredBytes
    case activeMilliseconds
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["at", "transferredBytes", "activeMilliseconds"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    at = try c.decode(Int64.self, forKey: .at)
    transferredBytes = try c.decode(ArrivalCounter.self, forKey: .transferredBytes)
    activeMilliseconds = try c.decode(Int64.self, forKey: .activeMilliseconds)
  }
}

public struct ArrivalProgressReport: Codable, Equatable, Sendable {
  public let requestId: String
  public let generation: ArrivalCounter
  public let reportSeq: ArrivalCounter
  public let mode: String
  public let direction: String
  public let rows: [ArrivalProgressRow]
  public let sample: ArrivalProgressSample
  public let signature: String
  public let readiness: ArrivalViewerReadiness?
  public init(requestId: String, generation: ArrivalCounter, reportSeq: ArrivalCounter, mode: String, direction: String, rows: [ArrivalProgressRow], sample: ArrivalProgressSample, signature: String, readiness: ArrivalViewerReadiness? = nil) {
    self.requestId = requestId
    self.generation = generation
    self.reportSeq = reportSeq
    self.mode = mode
    self.direction = direction
    self.rows = rows
    self.sample = sample
    self.signature = signature
    self.readiness = readiness
  }
  private enum CodingKeys: String, CodingKey {
    case readiness
    case requestId
    case generation
    case reportSeq
    case mode
    case direction
    case rows
    case sample
    case signature
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["requestId", "generation", "reportSeq", "mode", "direction", "rows", "sample", "signature", "readiness"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    requestId = try c.decode(String.self, forKey: .requestId)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    reportSeq = try c.decode(ArrivalCounter.self, forKey: .reportSeq)
    mode = try c.decode(String.self, forKey: .mode)
    direction = try c.decode(String.self, forKey: .direction)
    rows = try c.decode([ArrivalProgressRow].self, forKey: .rows)
    sample = try c.decode(ArrivalProgressSample.self, forKey: .sample)
    signature = try c.decode(String.self, forKey: .signature)
    readiness = try c.decodeIfPresent(ArrivalViewerReadiness.self, forKey: .readiness)
  }
}

public struct ArrivalProgressAccepted: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let accepted: Bool
  public let reportSeq: ArrivalCounter
  public let asOf: Int64
  public init(v: Int = 2, requestId: String, accepted: Bool, reportSeq: ArrivalCounter, asOf: Int64) {
    self.v = v
    self.requestId = requestId
    self.accepted = accepted
    self.reportSeq = reportSeq
    self.asOf = asOf
  }
  private enum CodingKeys: String, CodingKey {
    case v
    case requestId
    case accepted
    case reportSeq
    case asOf
  }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "accepted", "reportSeq", "asOf"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    accepted = try c.decode(Bool.self, forKey: .accepted)
    reportSeq = try c.decode(ArrivalCounter.self, forKey: .reportSeq)
    asOf = try c.decode(Int64.self, forKey: .asOf)
  }
}

extension ArrivalPart: ArrivalWireValidating {
  public func validate() throws {
    guard (1...CloudArrivalWire.maximumParts).contains(n), bytes.value <= CloudArrivalWire.maximumPartBytes,
      plainBytes.value <= CloudArrivalWire.maximumPartBytes - 16, bytes.value == plainBytes.value + 16 else { throw ArrivalFailure.invalidLayout }
    try CloudArrivalWire.hash(sha256)
    _ = try CloudSecretsCrypto.decode(nonce, count: 12)
  }
}
extension ArrivalDescriptor: ArrivalWireValidating {
  public func validate() throws {
    guard v == 2 else { throw ArrivalFailure.invalidWire }
    guard [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat].contains(format) else { throw ArrivalFailure.unsupportedFormat }
    try CloudArrivalWire.uuid(bundleId)
    try CloudArrivalWire.uuid(createdBy)
    if let projectId { try CloudArrivalWire.stableId(projectId) }
    try CloudArrivalWire.stableId(kind)
    try CloudArrivalWire.integer(Int64(keyEpoch), minimum: 1)
    try CloudArrivalWire.integer(createdAt)
    try CloudArrivalWire.hash(manifestSha256)
    try CloudArrivalWire.signature(signature)
    guard !parts.isEmpty, parts.count <= CloudArrivalWire.maximumParts,
      Set(parts.map(\.nonce)).count == parts.count else { throw ArrivalFailure.invalidLayout }
    var plain: Int64 = 0
    var cipher: Int64 = 0
    for (i, part) in parts.enumerated() {
      try part.validate()
      guard part.n == i + 1 else { throw ArrivalFailure.invalidLayout }
      if i < parts.count - 1 {
        guard part.bytes.value >= CloudArrivalWire.minimumMultipartBytes,
          part.bytes == parts[0].bytes else { throw ArrivalFailure.invalidLayout }
      }
      plain += part.plainBytes.value
      cipher += part.bytes.value
    }
    guard plain == plainBytes.value, cipher == cipherBytes.value else { throw ArrivalFailure.invalidLayout }
  }
}
extension ArrivalEntry: ArrivalWireValidating {
  public func validate() throws {
    guard v == 2, !platforms.isEmpty, Set(platforms.map(\.rawValue)).count == platforms.count else { throw ArrivalFailure.invalidWire }
    for id in [kind, payloadType] { try CloudArrivalWire.stableId(id) }
    try CloudArrivalWire.recordId(recordId)
    for id in [versionId, originDeviceId] + parents { try CloudArrivalWire.uuid(id) }
    for id in [projectId, rootId].compactMap({ $0 }) { try CloudArrivalWire.stableId(id) }
    try path?.validate()
    try CloudArrivalWire.integer(modifiedAt)
    try CloudArrivalWire.integer(Int64(keyEpoch), minimum: 1)
    try CloudArrivalWire.hash(rawSha256)
    if let normalizedSha256 { try CloudArrivalWire.hash(normalizedSha256) }
    for slice in slices {
      try CloudArrivalWire.uuid(slice.bundleId)
      try CloudArrivalWire.hash(slice.sha256)
      guard (1...CloudArrivalWire.maximumParts).contains(slice.partNumber),
        slice.offset.value <= Int64.max - slice.length.value else { throw ArrivalFailure.invalidLayout }
    }
    if let removed {
      try removed.validate()
      guard !["tasks", "agents", "seats"].contains(kind) || removed.scope == "everywhere" else { throw ArrivalFailure.invalidWire }
    }
  }
}
extension ArrivalKeyEnvelope: ArrivalWireValidating {
  public func validate() throws {
    guard v == 2, issuer == "serviceEscrow" else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(sub)
    try CloudArrivalWire.uuid(targetDeviceId)
    try CloudArrivalWire.stableId(serviceKeyId)
    try CloudArrivalWire.hash(targetKeyHash)
    try CloudArrivalWire.hash(canaryHash)
    try CloudArrivalWire.integer(Int64(epoch), minimum: 1)
    try CloudArrivalWire.integer(expiresAt)
    guard ephemeralPublicJwk.kty == "EC", ephemeralPublicJwk.crv == "P-256" else { throw ArrivalFailure.invalidWire }
    _ = try CloudSecretsCrypto.x963(ephemeralPublicJwk)
    _ = try CloudSecretsCrypto.decode(salt, count: 32)
    _ = try CloudSecretsCrypto.decode(nonce, count: 12)
    _ = try CloudSecretsCrypto.decode(tag, count: 16)
    guard !ciphertext.isEmpty, ciphertext.utf8.count <= 8192 else { throw ArrivalFailure.invalidWire }
    _ = try CloudSecretsCrypto.decode(ciphertext)
    try CloudArrivalWire.signature(signature)
  }
}

/// These ports do no work when constructed. Composition supplies the existing owners.
public struct ArrivalSourceSnapshot: Sendable {
  public let scanComplete: Bool
  public let entries: AsyncThrowingStream<ArrivalEntry, Error>
  public init(scanComplete: Bool, entries: AsyncThrowingStream<ArrivalEntry, Error>) {
    self.scanComplete = scanComplete
    self.entries = entries
  }
}
public protocol ArrivalSourcePort: Sendable {
  func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot
  /// Return at most maximumBytes. An empty result before rawBytes is a failed source, never EOF success.
  func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data
}
public struct ArrivalPlacementReceipt: Equatable, Sendable {
  public let recordId: String
  public let versionId: String
  public let rawSha256: String
  public let normalizedSha256: String?
  public init(recordId: String, versionId: String, rawSha256: String, normalizedSha256: String? = nil) {
    self.recordId = recordId
    self.versionId = versionId
    self.rawSha256 = rawSha256
    self.normalizedSha256 = normalizedSha256
  }
}
public protocol ArrivalPlacementPort: Sendable {
  func stage(entry: ArrivalEntry) async throws
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws
  /// Owner verifies logical hash, fsyncs and atomically places before returning a receipt.
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt
  func abandon(entry: ArrivalEntry) async throws
}
public protocol ArrivalUnlockPort: Sendable {
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data
}
public protocol ArrivalProgressPort: Sendable {
  func report(_ report: ArrivalProgressReport) async throws
}

public struct ArrivalIndexHeader: Codable, Equatable, Sendable, ArrivalWireValidating {
  public let v: Int
  public let projectId: String?
  public let generation: ArrivalCounter
  public let parentGenerations: [ArrivalCounter]
  public let scanComplete: Bool
  public let kindRoots: CloudValue
  public let counts: CloudValue
  public let bytes: ArrivalCounter
  public init(v: Int = 2, projectId: String?, generation: ArrivalCounter, parentGenerations: [ArrivalCounter],
    scanComplete: Bool, kindRoots: CloudValue, counts: CloudValue, bytes: ArrivalCounter) {
    self.v = v
    self.projectId = projectId
    self.generation = generation
    self.parentGenerations = parentGenerations
    self.scanComplete = scanComplete
    self.kindRoots = kindRoots
    self.counts = counts
    self.bytes = bytes
  }
  private enum CodingKeys: String, CodingKey { case v, projectId, generation, parentGenerations, scanComplete, kindRoots, counts, bytes }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "projectId", "generation", "parentGenerations", "scanComplete", "kindRoots", "counts", "bytes"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    projectId = try c.decode(String?.self, forKey: .projectId)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    parentGenerations = try c.decode([ArrivalCounter].self, forKey: .parentGenerations)
    scanComplete = try c.decode(Bool.self, forKey: .scanComplete)
    kindRoots = try c.decode(CloudValue.self, forKey: .kindRoots)
    counts = try c.decode(CloudValue.self, forKey: .counts)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(v, forKey: .v)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(generation, forKey: .generation)
    try c.encode(parentGenerations, forKey: .parentGenerations)
    try c.encode(scanComplete, forKey: .scanComplete)
    try c.encode(kindRoots, forKey: .kindRoots)
    try c.encode(counts, forKey: .counts)
    try c.encode(bytes, forKey: .bytes)
  }
  public func validate() throws {
    guard v == 2 else { throw ArrivalFailure.invalidWire }
    if let projectId { try CloudArrivalWire.stableId(projectId) }
  }
}

public struct ArrivalProgressCounts: Codable, Equatable, Sendable {
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let arrivedItems: ArrivalCounter
  public let arrivedBytes: ArrivalCounter
  public let arrivingItems: ArrivalCounter
  public let arrivingBytes: ArrivalCounter
  public let waitingItems: ArrivalCounter
  public let waitingBytes: ArrivalCounter
  public let transferBytesDone: ArrivalCounter
  public let transferBytesTotal: ArrivalCounter
  public let etaSeconds: Int64?
  public let notHereItems: ArrivalCounter
  public let notHereBytes: ArrivalCounter
  public init(items: ArrivalCounter, bytes: ArrivalCounter, arrivedItems: ArrivalCounter, arrivedBytes: ArrivalCounter, arrivingItems: ArrivalCounter, arrivingBytes: ArrivalCounter, waitingItems: ArrivalCounter, waitingBytes: ArrivalCounter, transferBytesDone: ArrivalCounter, transferBytesTotal: ArrivalCounter, etaSeconds: Int64?, notHereItems: ArrivalCounter = .zero, notHereBytes: ArrivalCounter = .zero) {
    self.items = items
    self.bytes = bytes
    self.arrivedItems = arrivedItems
    self.arrivedBytes = arrivedBytes
    self.arrivingItems = arrivingItems
    self.arrivingBytes = arrivingBytes
    self.waitingItems = waitingItems
    self.waitingBytes = waitingBytes
    self.transferBytesDone = transferBytesDone
    self.transferBytesTotal = transferBytesTotal
    self.etaSeconds = etaSeconds
    self.notHereItems = notHereItems
    self.notHereBytes = notHereBytes
  }
  private enum CodingKeys: String, CodingKey { case notHereItems
    case notHereBytes
    case items, bytes, arrivedItems, arrivedBytes, arrivingItems, arrivingBytes, waitingItems, waitingBytes, transferBytesDone, transferBytesTotal, etaSeconds }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["items", "bytes", "arrivedItems", "arrivedBytes", "arrivingItems", "arrivingBytes", "waitingItems", "waitingBytes", "transferBytesDone", "transferBytesTotal", "etaSeconds", "notHereItems", "notHereBytes"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    items = try c.decode(ArrivalCounter.self, forKey: .items)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    arrivedItems = try c.decode(ArrivalCounter.self, forKey: .arrivedItems)
    arrivedBytes = try c.decode(ArrivalCounter.self, forKey: .arrivedBytes)
    arrivingItems = try c.decode(ArrivalCounter.self, forKey: .arrivingItems)
    arrivingBytes = try c.decode(ArrivalCounter.self, forKey: .arrivingBytes)
    waitingItems = try c.decode(ArrivalCounter.self, forKey: .waitingItems)
    waitingBytes = try c.decode(ArrivalCounter.self, forKey: .waitingBytes)
    transferBytesDone = try c.decode(ArrivalCounter.self, forKey: .transferBytesDone)
    transferBytesTotal = try c.decode(ArrivalCounter.self, forKey: .transferBytesTotal)
    guard c.contains(.etaSeconds) else { throw ArrivalFailure.invalidWire }
    etaSeconds = try c.decodeIfPresent(Int64.self, forKey: .etaSeconds)
    notHereItems = try c.decodeIfPresent(ArrivalCounter.self, forKey: .notHereItems) ?? .zero
    notHereBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .notHereBytes) ?? .zero
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(items, forKey: .items)
    try c.encode(bytes, forKey: .bytes)
    try c.encode(arrivedItems, forKey: .arrivedItems)
    try c.encode(arrivedBytes, forKey: .arrivedBytes)
    try c.encode(arrivingItems, forKey: .arrivingItems)
    try c.encode(arrivingBytes, forKey: .arrivingBytes)
    try c.encode(waitingItems, forKey: .waitingItems)
    try c.encode(waitingBytes, forKey: .waitingBytes)
    try c.encode(transferBytesDone, forKey: .transferBytesDone)
    try c.encode(transferBytesTotal, forKey: .transferBytesTotal)
    try c.encode(etaSeconds, forKey: .etaSeconds)
    try c.encode(notHereItems, forKey: .notHereItems)
    try c.encode(notHereBytes, forKey: .notHereBytes)
  }
}

public struct ArrivalProgressSnapshotRow: Codable, Equatable, Sendable {
  public let kind: String
  public let projectId: String?
  public let targetRoot: String
  public let verifiedRoot: String?
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let arrivedItems: ArrivalCounter
  public let arrivedBytes: ArrivalCounter
  public let arrivingItems: ArrivalCounter
  public let arrivingBytes: ArrivalCounter
  public let waitingItems: ArrivalCounter
  public let waitingBytes: ArrivalCounter
  public let transferBytesDone: ArrivalCounter
  public let transferBytesTotal: ArrivalCounter
  public let state: String
  public let reason: String
  public let neededBytes: ArrivalCounter?
  public let etaSeconds: Int64?
  public let verifiedAt: Int64?
  public let localAbsence: ArrivalLocalAbsence?
  public init(kind: String, projectId: String?, targetRoot: String, verifiedRoot: String?, items: ArrivalCounter, bytes: ArrivalCounter, arrivedItems: ArrivalCounter, arrivedBytes: ArrivalCounter, arrivingItems: ArrivalCounter, arrivingBytes: ArrivalCounter, waitingItems: ArrivalCounter, waitingBytes: ArrivalCounter, transferBytesDone: ArrivalCounter, transferBytesTotal: ArrivalCounter, state: String, reason: String, neededBytes: ArrivalCounter?, etaSeconds: Int64?, verifiedAt: Int64?, localAbsence: ArrivalLocalAbsence? = nil) {
    self.kind = kind
    self.projectId = projectId
    self.targetRoot = targetRoot
    self.verifiedRoot = verifiedRoot
    self.items = items
    self.bytes = bytes
    self.arrivedItems = arrivedItems
    self.arrivedBytes = arrivedBytes
    self.arrivingItems = arrivingItems
    self.arrivingBytes = arrivingBytes
    self.waitingItems = waitingItems
    self.waitingBytes = waitingBytes
    self.transferBytesDone = transferBytesDone
    self.transferBytesTotal = transferBytesTotal
    self.state = state
    self.reason = reason
    self.neededBytes = neededBytes
    self.etaSeconds = etaSeconds
    self.verifiedAt = verifiedAt
    self.localAbsence = localAbsence
  }
  private enum CodingKeys: String, CodingKey { case localAbsence
    case kind, projectId, targetRoot, verifiedRoot, items, bytes, arrivedItems, arrivedBytes, arrivingItems, arrivingBytes, waitingItems, waitingBytes, transferBytesDone, transferBytesTotal, state, reason, neededBytes, etaSeconds, verifiedAt }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["kind", "projectId", "targetRoot", "verifiedRoot", "items", "bytes", "arrivedItems", "arrivedBytes", "arrivingItems", "arrivingBytes", "waitingItems", "waitingBytes", "transferBytesDone", "transferBytesTotal", "state", "reason", "neededBytes", "etaSeconds", "verifiedAt", "localAbsence"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    kind = try c.decode(String.self, forKey: .kind)
    guard c.contains(.projectId) else { throw ArrivalFailure.invalidWire }
    projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
    targetRoot = try c.decode(String.self, forKey: .targetRoot)
    guard c.contains(.verifiedRoot) else { throw ArrivalFailure.invalidWire }
    verifiedRoot = try c.decodeIfPresent(String.self, forKey: .verifiedRoot)
    items = try c.decode(ArrivalCounter.self, forKey: .items)
    bytes = try c.decode(ArrivalCounter.self, forKey: .bytes)
    arrivedItems = try c.decode(ArrivalCounter.self, forKey: .arrivedItems)
    arrivedBytes = try c.decode(ArrivalCounter.self, forKey: .arrivedBytes)
    arrivingItems = try c.decode(ArrivalCounter.self, forKey: .arrivingItems)
    arrivingBytes = try c.decode(ArrivalCounter.self, forKey: .arrivingBytes)
    waitingItems = try c.decode(ArrivalCounter.self, forKey: .waitingItems)
    waitingBytes = try c.decode(ArrivalCounter.self, forKey: .waitingBytes)
    transferBytesDone = try c.decode(ArrivalCounter.self, forKey: .transferBytesDone)
    transferBytesTotal = try c.decode(ArrivalCounter.self, forKey: .transferBytesTotal)
    state = try c.decode(String.self, forKey: .state)
    reason = try c.decode(String.self, forKey: .reason)
    guard c.contains(.neededBytes) else { throw ArrivalFailure.invalidWire }
    neededBytes = try c.decodeIfPresent(ArrivalCounter.self, forKey: .neededBytes)
    guard c.contains(.etaSeconds) else { throw ArrivalFailure.invalidWire }
    etaSeconds = try c.decodeIfPresent(Int64.self, forKey: .etaSeconds)
    guard c.contains(.verifiedAt) else { throw ArrivalFailure.invalidWire }
    verifiedAt = try c.decodeIfPresent(Int64.self, forKey: .verifiedAt)
    localAbsence = try c.decodeIfPresent(ArrivalLocalAbsence.self, forKey: .localAbsence)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(targetRoot, forKey: .targetRoot)
    try c.encode(verifiedRoot, forKey: .verifiedRoot)
    try c.encode(items, forKey: .items)
    try c.encode(bytes, forKey: .bytes)
    try c.encode(arrivedItems, forKey: .arrivedItems)
    try c.encode(arrivedBytes, forKey: .arrivedBytes)
    try c.encode(arrivingItems, forKey: .arrivingItems)
    try c.encode(arrivingBytes, forKey: .arrivingBytes)
    try c.encode(waitingItems, forKey: .waitingItems)
    try c.encode(waitingBytes, forKey: .waitingBytes)
    try c.encode(transferBytesDone, forKey: .transferBytesDone)
    try c.encode(transferBytesTotal, forKey: .transferBytesTotal)
    try c.encode(state, forKey: .state)
    try c.encode(reason, forKey: .reason)
    try c.encode(neededBytes, forKey: .neededBytes)
    try c.encode(etaSeconds, forKey: .etaSeconds)
    try c.encode(verifiedAt, forKey: .verifiedAt)
    try c.encodeIfPresent(localAbsence, forKey: .localAbsence)
  }
}

public struct ArrivalProgressDevice: Codable, Equatable, Sendable {
  public let deviceId: String
  public let mode: String
  public let generation: ArrivalCounter
  public let verified: Bool
  public let remainingBytes: ArrivalCounter
  public let lastReportAt: Int64
  public let requiredSetComplete: Bool?
  public let presence: ArrivalPresence?
  public let readyToOpen: Bool?
  public init(deviceId: String, mode: String, generation: ArrivalCounter, verified: Bool, remainingBytes: ArrivalCounter, lastReportAt: Int64, requiredSetComplete: Bool? = nil, presence: ArrivalPresence? = nil, readyToOpen: Bool? = nil) {
    self.deviceId = deviceId
    self.mode = mode
    self.generation = generation
    self.verified = verified
    self.remainingBytes = remainingBytes
    self.lastReportAt = lastReportAt
    self.requiredSetComplete = requiredSetComplete
    self.presence = presence
    self.readyToOpen = readyToOpen
  }
  private enum CodingKeys: String, CodingKey { case requiredSetComplete
    case presence
    case readyToOpen
    case deviceId, mode, generation, verified, remainingBytes, lastReportAt }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["deviceId", "mode", "generation", "verified", "remainingBytes", "lastReportAt", "requiredSetComplete", "presence", "readyToOpen"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    deviceId = try c.decode(String.self, forKey: .deviceId)
    mode = try c.decode(String.self, forKey: .mode)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    verified = try c.decode(Bool.self, forKey: .verified)
    remainingBytes = try c.decode(ArrivalCounter.self, forKey: .remainingBytes)
    lastReportAt = try c.decode(Int64.self, forKey: .lastReportAt)
    requiredSetComplete = try c.decodeIfPresent(Bool.self, forKey: .requiredSetComplete)
    presence = try c.decodeIfPresent(ArrivalPresence.self, forKey: .presence)
    readyToOpen = try c.decodeIfPresent(Bool.self, forKey: .readyToOpen)
  }
}

public struct ArrivalProgressSnapshot: Codable, Equatable, Sendable {
  public let v: Int
  public let requestId: String
  public let generation: ArrivalCounter
  public let asOf: Int64
  public let catalogComplete: Bool
  public let deviceId: String
  public let mode: String
  public let totals: ArrivalProgressCounts
  public let rows: [ArrivalProgressSnapshotRow]
  public let devices: [ArrivalProgressDevice]
  public let nextCursor: String?
  public let requiredSetComplete: Bool?
  public let presence: ArrivalPresence?
  public let readyToOpen: Bool?
  public init(v: Int = 2, requestId: String, generation: ArrivalCounter, asOf: Int64, catalogComplete: Bool, deviceId: String, mode: String, totals: ArrivalProgressCounts, rows: [ArrivalProgressSnapshotRow], devices: [ArrivalProgressDevice], nextCursor: String?, requiredSetComplete: Bool? = nil, presence: ArrivalPresence? = nil, readyToOpen: Bool? = nil) {
    self.v = v
    self.requestId = requestId
    self.generation = generation
    self.asOf = asOf
    self.catalogComplete = catalogComplete
    self.deviceId = deviceId
    self.mode = mode
    self.totals = totals
    self.rows = rows
    self.devices = devices
    self.nextCursor = nextCursor
    self.requiredSetComplete = requiredSetComplete
    self.presence = presence
    self.readyToOpen = readyToOpen
  }
  private enum CodingKeys: String, CodingKey { case requiredSetComplete
    case presence
    case readyToOpen
    case v, requestId, generation, asOf, catalogComplete, deviceId, mode, totals, rows, devices, nextCursor }
  public init(from decoder: any Decoder) throws {
    try arrivalKeys(decoder, allowed: ["v", "requestId", "generation", "asOf", "catalogComplete", "deviceId", "mode", "totals", "rows", "devices", "nextCursor", "requiredSetComplete", "presence", "readyToOpen"])
    let c = try decoder.container(keyedBy: CodingKeys.self)
    v = try c.decode(Int.self, forKey: .v)
    requestId = try c.decode(String.self, forKey: .requestId)
    generation = try c.decode(ArrivalCounter.self, forKey: .generation)
    asOf = try c.decode(Int64.self, forKey: .asOf)
    catalogComplete = try c.decode(Bool.self, forKey: .catalogComplete)
    deviceId = try c.decode(String.self, forKey: .deviceId)
    mode = try c.decode(String.self, forKey: .mode)
    totals = try c.decode(ArrivalProgressCounts.self, forKey: .totals)
    rows = try c.decode([ArrivalProgressSnapshotRow].self, forKey: .rows)
    devices = try c.decode([ArrivalProgressDevice].self, forKey: .devices)
    guard c.contains(.nextCursor) else { throw ArrivalFailure.invalidWire }
    nextCursor = try c.decodeIfPresent(String.self, forKey: .nextCursor)
    requiredSetComplete = try c.decodeIfPresent(Bool.self, forKey: .requiredSetComplete)
    presence = try c.decodeIfPresent(ArrivalPresence.self, forKey: .presence)
    readyToOpen = try c.decodeIfPresent(Bool.self, forKey: .readyToOpen)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(v, forKey: .v)
    try c.encode(requestId, forKey: .requestId)
    try c.encode(generation, forKey: .generation)
    try c.encode(asOf, forKey: .asOf)
    try c.encode(catalogComplete, forKey: .catalogComplete)
    try c.encode(deviceId, forKey: .deviceId)
    try c.encode(mode, forKey: .mode)
    try c.encode(totals, forKey: .totals)
    try c.encode(rows, forKey: .rows)
    try c.encode(devices, forKey: .devices)
    try c.encode(nextCursor, forKey: .nextCursor)
    try c.encodeIfPresent(requiredSetComplete, forKey: .requiredSetComplete)
    try c.encodeIfPresent(presence, forKey: .presence)
    try c.encodeIfPresent(readyToOpen, forKey: .readyToOpen)
  }
}

public struct ArrivalRecoveryMetadata: Codable, Equatable, Sendable {
  public let vaultVersion: ArrivalCounter
  public let recoveryVersion: ArrivalCounter
  public let recoveryPublicJwk: CloudPublicJWK?
  public let recoveryWords: Bool
  public init(vaultVersion: ArrivalCounter, recoveryVersion: ArrivalCounter, recoveryPublicJwk: CloudPublicJWK?, recoveryWords: Bool) {
    self.vaultVersion = vaultVersion
    self.recoveryVersion = recoveryVersion
    self.recoveryPublicJwk = recoveryPublicJwk
    self.recoveryWords = recoveryWords
  }
}
public struct ArrivalIndexMember: Codable, Equatable, Sendable {
  public let bundleId: String
  public let descriptorHash: String
  public init(bundleId: String, descriptorHash: String) { self.bundleId = bundleId; self.descriptorHash = descriptorHash }
}
public struct ArrivalInventoryPartition: Codable, Equatable, Sendable {
  public let kind: String
  public let projectId: String?
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let root: String
  public init(kind: String, projectId: String?, items: ArrivalCounter, bytes: ArrivalCounter, root: String) {
    self.kind = kind
    self.projectId = projectId
    self.items = items
    self.bytes = bytes
    self.root = root
  }
  enum CodingKeys: String, CodingKey { case kind, projectId, items, bytes, root }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    try c.encode(projectId, forKey: .projectId)
    try c.encode(items, forKey: .items)
    try c.encode(bytes, forKey: .bytes)
    try c.encode(root, forKey: .root)
  }
}
public struct ArrivalDeleteIntent: Codable, Equatable, Sendable, ArrivalWireValidating {
  public struct Removal: Codable, Equatable, Sendable {
    public let kind: String
    public let projectId: String?
    public let items: ArrivalCounter
    public init(kind: String, projectId: String?, items: ArrivalCounter) { self.kind = kind; self.projectId = projectId; self.items = items }
    enum CodingKeys: String, CodingKey { case kind, projectId, items }
    public func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(kind, forKey: .kind)
      try c.encode(projectId, forKey: .projectId)
      try c.encode(items, forKey: .items)
    }
  }
  public let scope: String
  public let by: String
  public let mac: String
  public let session: String?
  public let agent: String?
  public let at: Int64
  public let group: String
  public let removals: [Removal]
  public init(scope: String, by: String, mac: String, session: String? = nil, agent: String? = nil, at: Int64, group: String, removals: [Removal]) {
    self.scope = scope
    self.by = by
    self.mac = mac
    self.session = session
    self.agent = agent
    self.at = at
    self.group = group
    self.removals = removals
  }
  public func validate() throws {
    guard ["cloud", "everywhere"].contains(scope), ["person", "ai"].contains(by), !removals.isEmpty,
      by != "ai" || session?.isEmpty == false else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(mac)
    try CloudArrivalWire.uuid(group)
    try CloudArrivalWire.integer(at)
    var seen = Set<String>()
    for removal in removals {
      try CloudArrivalWire.stableId(removal.kind)
      if let project = removal.projectId { try CloudArrivalWire.stableId(project) }
      let identity = try CloudArrivalWire.encode([removal.kind, removal.projectId]).base64EncodedString()
      guard seen.insert(identity).inserted, removal.items.value > 0,
        !["tasks", "agents", "seats"].contains(removal.kind) || scope == "everywhere" else { throw ArrivalFailure.invalidWire }
    }
  }
}
public struct ArrivalDescriptorAnswer: Codable, Equatable, Sendable, ArrivalWireValidating {
  public let v: Int
  public let requestId: String
  public let descriptorHash: String
  public let descriptor: ArrivalDescriptor
  public let authorSignPublicJwk: CloudPublicJWK
  public init(v: Int = 2, requestId: String, descriptorHash: String, descriptor: ArrivalDescriptor, authorSignPublicJwk: CloudPublicJWK) {
    self.v = v
    self.requestId = requestId
    self.descriptorHash = descriptorHash
    self.descriptor = descriptor
    self.authorSignPublicJwk = authorSignPublicJwk
  }
  public func validate() throws {
    guard v == 2, descriptorHash == (try CloudArrivalWire.descriptorHash(descriptor)) else { throw ArrivalFailure.checksumMismatch }
    try CloudArrivalWire.uuid(requestId)
    _ = try CloudSecretsCrypto.x963(authorSignPublicJwk)
  }
}
public struct ArrivalLocalAbsence: Codable, Equatable, Sendable, ArrivalWireValidating {
  public let items: ArrivalCounter
  public let bytes: ArrivalCounter
  public let reason: String
  public let verified: Bool
  public init(items: ArrivalCounter, bytes: ArrivalCounter, reason: String, verified: Bool) {
    self.items = items
    self.bytes = bytes
    self.reason = reason
    self.verified = verified
  }
  public func validate() throws {
    guard items.value > 0, ["not_on_this_device", "sync_off"].contains(reason) else { throw ArrivalFailure.invalidWire }
  }
}
public struct ArrivalPresence: Codable, Equatable, Sendable {
  public let observedAt: Int64
  public let stale: Bool
  public init(observedAt: Int64, stale: Bool) { self.observedAt = observedAt; self.stale = stale }
}
extension CloudArrivalWire {
  public static func indexSignatureMessage(subject: String, request: ArrivalPublishIndexRequest) throws -> Data {
    try uuid(subject)
    try request.deleteIntent?.validate()
    let index = try NativeRPCValue.parseJSON(encode(request)).removing("signature")
    return Data("TD-ARRIVAL-INDEX-2\n".utf8) + (try encode(CloudValue(.object([.init("sub", .string(subject)), .init("index", index)]))))
  }
}
public struct ArrivalViewerReadiness: Codable, Equatable, Sendable {
  public let catalogRoot: String
  public let keysReady: Bool
  public let selectedReady: Bool
  public init(catalogRoot: String, keysReady: Bool, selectedReady: Bool) {
    self.catalogRoot = catalogRoot
    self.keysReady = keysReady
    self.selectedReady = selectedReady
  }
}
extension ArrivalInventory: ArrivalWireValidating {
  public func validate() throws {
    try CloudArrivalWire.hash(root)
    guard Set(kinds.map(\.kind)).count == kinds.count else { throw ArrivalFailure.invalidWire }
    for kind in kinds {
      try CloudArrivalWire.stableId(kind.kind)
      try CloudArrivalWire.hash(kind.root)
    }
    if let leaves {
      var seen = Set<Data>()
      for leaf in leaves {
        let key = try CloudArrivalWire.encode([leaf.kind, leaf.projectId])
        try CloudArrivalWire.hash(leaf.root)
        guard seen.insert(key).inserted, kinds.contains(where: { $0.kind == leaf.kind }) else { throw ArrivalFailure.invalidWire }
      }
      for kind in kinds {
        var count: Int64 = 0
        var bytes: Int64 = 0
        for leaf in leaves where leaf.kind == kind.kind {
          guard count <= Int64.max - leaf.items.value, bytes <= Int64.max - leaf.bytes.value else { throw ArrivalFailure.invalidWire }
          count += leaf.items.value
          bytes += leaf.bytes.value
        }
        guard count == kind.items.value, bytes == kind.bytes.value else { throw ArrivalFailure.invalidWire }
      }
    }
  }
}

extension ArrivalRemoval: ArrivalWireValidating {
  public func validate() throws {
    try CloudArrivalWire.uuid(intentId)
    try CloudArrivalWire.integer(at)
    guard ["person", "ai"].contains(by), let scope, ["cloud", "everywhere"].contains(scope),
      let mac, let group, by != "ai" || session?.isEmpty == false else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(mac)
    try CloudArrivalWire.uuid(group)
  }
}
