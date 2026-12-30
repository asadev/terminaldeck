import Foundation
import CryptoKit

public struct ArrivalHTTPResponse: Sendable {
  public let status: Int
  public let body: Data
  public init(status: Int, body: Data) {
    self.status = status
    self.body = body
  }
}
public protocol ArrivalHTTPPort: Sendable {
  /// Must stop reading at maximumResponseBytes, refuse redirects, and honour cancellation.
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse
}

private final class ArrivalNoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Optional native IO adapter. The transport itself needs an explicitly injected IO port.
public struct CloudArrivalURLSession: ArrivalHTTPPort {
  public init() {}
  public func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
    guard maximumResponseBytes > 0, maximumResponseBytes <= CloudArrivalWire.maximumPartBytes else { throw ArrivalFailure.invalidWire }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.timeoutIntervalForRequest = 60
    // The longest life of a part's ticket (the service's TRANSFER_MAX_MS): the service ends each transfer at its ticket.
    configuration.timeoutIntervalForResource = 1_800
    let session = URLSession(configuration: configuration, delegate: ArrivalNoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    return try await withTaskCancellationHandler {
      let (bytes, response) = try await session.bytes(for: request)
      guard let http = response as? HTTPURLResponse, http.url == request.url,
        http.expectedContentLength <= maximumResponseBytes else { throw ArrivalFailure.invalidWire }
      var body = Data()
      for try await byte in bytes {
        guard body.count < maximumResponseBytes else { throw ArrivalFailure.invalidWire }
        body.append(byte)
      }
      return .init(status: http.statusCode, body: body)
    } onCancel: { session.invalidateAndCancel() }
  }
}

public struct ArrivalSwitches: Sendable {
  public let arrivalV2: Bool
  public let arrivalEscrow: Bool
  public init(arrivalV2: Bool = false, arrivalEscrow: Bool = false) {
    self.arrivalV2 = arrivalV2
    self.arrivalEscrow = arrivalEscrow
  }
}
public enum ArrivalCapabilityState: Equatable, Sendable {
  case disabled, legacy
  case available(ArrivalCapabilities)
}

public enum ArrivalBackgroundOperation: Sendable {
  case claim, renew, isCurrent, release

  fileprivate var route: String {
    switch self {
    case .claim: "claim"
    case .renew: "renew"
    case .isCurrent: "is-current"
    case .release: "release"
    }
  }
}

/// A narrow proof seam for existing native transfer auth, whose PUT body is bounded to one sealed part.
/// It emits the SAME TD-CLOUD-1 proof as CloudAuthenticationPort; it is never bearer-only auth.
public protocol ArrivalTransferProofPort: Sendable {
  func signTransfer(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof
}

public protocol ArrivalTransportPort: Sendable {
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer
  func capabilities() async throws -> ArrivalCapabilityState
  func start(_ request: ArrivalStartRequest) async throws -> ArrivalStartAnswer
  func put(uploadId: String, part: ArrivalPart, ciphertext: Data, ticket: ArrivalTransferTicket) async throws -> ArrivalPartReceipt
  func download(part: ArrivalPart, ticket: ArrivalTransferTicket) async throws -> Data
  func initialTicket(_ part: ArrivalStartPart) async throws -> ArrivalTransferTicket
  func status(bundleId: String, cursor: ArrivalCounter?) async throws -> ArrivalStatusAnswer
  func tickets(bundleId: String, request: ArrivalTicketsRequest) async throws -> ArrivalTicketsAnswer
  func finish(bundleId: String, request: ArrivalFinishRequest) async throws -> ArrivalFinishAnswer
  func publishIndex(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished
  func readIndex(scope: String, projectId: String?, generation: ArrivalCounter?) async throws -> ArrivalIndexAnswer
  func changes(after: ArrivalCounter, limit: Int) async throws -> ArrivalChangesAnswer
  func progress(deviceId: String, generation: ArrivalCounter?, cursor: String?) async throws -> ArrivalProgressSnapshot
  func progress(_ report: ArrivalProgressReport) async throws -> ArrivalProgressAccepted
  func escrow(_ request: ArrivalEscrowRequest) async throws -> ArrivalEscrowAnswer
  func release(_ request: ArrivalReleaseRequest) async throws -> ArrivalReleaseAnswer
  func ack(_ request: ArrivalAckRequest) async throws -> ArrivalAckAnswer
  func policy(_ request: ArrivalPolicyRequest) async throws -> ArrivalPolicyAnswer
}

// Existing injected test/legacy ports have no descriptor channel until explicitly bound.
extension ArrivalTransportPort {
  public func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer { throw ArrivalFailure.unavailable }
}

/// Separate from legacy CloudSyncTransport and its pack limits, pacing and stores.
public actor CloudArrivalTransport: ArrivalTransportPort {
  private let endpoint: CloudSyncEndpoint
  private let subject: CloudSubject
  private let auth: any CloudAuthenticationPort
  private let transferProof: (any ArrivalTransferProofPort)?
  private let http: any ArrivalHTTPPort
  private let switches: ArrivalSwitches
  private let discoverFromService: Bool
  private let expectedDeviceId: String?
  private var negotiated: ArrivalCapabilities?
  private var sharedCapabilityAnswer: ArrivalCapabilityState?
  private var discoveryRevision: UInt64 = 0
  private var stopped = false
  private let clock: @Sendable () -> Int64
  private var transfers = 0

  public init(endpoint: CloudSyncEndpoint, subject: CloudSubject, auth: any CloudAuthenticationPort,
    transferProof: (any ArrivalTransferProofPort)? = nil, http: any ArrivalHTTPPort,
    switches: ArrivalSwitches = .init(), discoverFromService: Bool = false, expectedDeviceId: String? = nil,
    clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) throws {
    try endpoint.permitSubject(subject)
    try CloudArrivalWire.uuid(subject.sub)
    self.endpoint = endpoint
    self.subject = subject
    self.auth = auth
    self.transferProof = transferProof
    self.http = http
    self.switches = switches
    self.discoverFromService = discoverFromService
    self.expectedDeviceId = expectedDeviceId
    self.clock = clock
  }

  public func capabilities() async throws -> ArrivalCapabilityState {
    guard !stopped else { throw CancellationError() }
    // Composition's compatible discovery entry reuses the authenticated shared answer,
    // including absence. Absence must never turn into a second discovery request.
    if let sharedCapabilityAnswer { return sharedCapabilityAnswer }
    guard discoverFromService || switches.arrivalV2 else { return .disabled }
    let revision = discoveryRevision
    let id = freshId()
    let response = try await send("GET", path: "/arrival/capabilities", body: Data(), requestId: id)
    if revision != discoveryRevision {
      // The native discovery adapter supplied this same common answer during send.
      // Prefer the shared result, including off/legacy, over an older separate reply.
      guard !stopped, let sharedCapabilityAnswer else { throw CancellationError() }
      return sharedCapabilityAnswer
    }
    if response.status == 404 { negotiated = nil; return .legacy }
    let result: ArrivalCapabilities = try answer(response, requestId: id)
    try Self.validateCapabilities(result, requirePolicy: false)
    if discoverFromService { negotiated = result }
    return .available(result)
  }

  /// The caller supplies the SAME already authenticated /v1/capabilities response.
  /// No source, key, registration or discovery IO is started here.
  public func arrivalUseCapabilityAnswer(_ answer: CloudValue) async throws -> ArrivalCapabilityState {
    guard !stopped else { throw CancellationError() }
    discoveryRevision &+= 1
    let revision = discoveryRevision
    negotiated = nil
    sharedCapabilityAnswer = .disabled
    guard discoverFromService || switches.arrivalV2 else { return .disabled }
    guard let fields = answer.raw.fields else { throw ArrivalFailure.invalidWire }
    guard fields.contains(where: { $0.key == "arrival" }) else {
      sharedCapabilityAnswer = .legacy
      return .legacy
    }
    let credentials = try await auth.credentials()
    try Task.checkCancellation()
    guard !stopped, revision == discoveryRevision, credentials.user.id == subject.sub,
      credentials.expiresAt > clock() else { throw ArrivalFailure.identityMismatch }
    let result = try CloudArrivalWire.decode(ArrivalCapabilities.self,
      from: CloudArrivalWire.encode(CloudValue(answer.raw["arrival"])))
    try Self.validateCapabilities(result, requirePolicy: true)
    negotiated = result
    let state = ArrivalCapabilityState.available(result)
    sharedCapabilityAnswer = state
    return state
  }

  private static func validateCapabilities(_ result: ArrivalCapabilities, requirePolicy: Bool) throws {
    try CloudArrivalWire.uuid(result.requestId)
    guard result.v == 2, result.protocolName == CloudArrivalWire.protocolName,
      (16...Int64(CloudArrivalWire.maximumPartBytes)).contains(result.maxPartBytes.value),
      (1...CloudArrivalWire.maximumParts).contains(result.maxParts), (1...8).contains(result.transfersPerDevice),
      (1...32).contains(result.transfersPerAccount), (1...16).contains(result.openUploadsPerDevice),
      (1...CloudArrivalWire.maximumControlBytes).contains(result.controlBodyBytes),
      Set(result.formats).count == result.formats.count else { throw ArrivalFailure.invalidWire }
    let unlock = result.unlock
    guard ["account", "devicesOnly"].contains(unlock.mode), unlock.epoch > 0, unlock.brainEpoch > 0,
      !requirePolicy || unlock.policyVersion != nil,
      unlock.mode != "devicesOnly" || !unlock.escrowReady else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.integer(Int64(unlock.epoch), minimum: 1)
    try CloudArrivalWire.integer(Int64(unlock.brainEpoch), minimum: 1)
    guard (unlock.wrappingKeyId == nil) == (unlock.wrappingPublicKeySpki == nil),
      (unlock.serviceSigningKeyId == nil) == (unlock.serviceSigningPublicJwk == nil),
      (unlock.wrappingKeyId == nil) == (unlock.serviceSigningKeyId == nil) else { throw ArrivalFailure.invalidWire }
    if let id = unlock.wrappingKeyId { try CloudArrivalWire.stableId(id) }
    if let spki = unlock.wrappingPublicKeySpki {
      guard spki.utf8.count <= 8192 else { throw ArrivalFailure.invalidWire }
      guard !(try CloudSecretsCrypto.decode(spki)).isEmpty else { throw ArrivalFailure.invalidWire }
    }
    if let id = unlock.serviceSigningKeyId { try CloudArrivalWire.stableId(id) }
    if let key = unlock.serviceSigningPublicJwk {
      _ = try P256.Signing.PublicKey(x963Representation: CloudSecretsCrypto.x963(key))
    }
    if let key = unlock.recovery?.recoveryPublicJwk {
      guard key.kty == "OKP", key.crv == "Ed25519", key.y == nil else { throw ArrivalFailure.invalidWire }
      _ = try Curve25519.Signing.PublicKey(rawRepresentation: CloudSecretsCrypto.decode(key.x, count: 32))
    }
    if unlock.escrowReady {
      guard unlock.wrappingKeyId != nil, unlock.serviceSigningKeyId != nil else { throw ArrivalFailure.invalidWire }
    }
  }

  /// Only the four existing account-owned control routes; G29 owns lease decoding,
  /// mutation generations and physical execution authority, not this wire adapter.
  /// Sign in and everything comes (27 Nov, released path): background items use the one account-wide claim whatever
  /// this Mac's Arrival V2 switch says, the way escrow follows the service's own switch. The service decides (its own
  /// switch, the account's storage, the device); an older service without arrival, or a free account, sends nothing.
  public func background(_ operation: ArrivalBackgroundOperation, body: CloudValue) async throws -> CloudValue {
    let itemId = operation == .claim ? body.raw["itemId"].string : body.raw["lease"]["itemId"].string
    let isRoutine = itemId?.hasPrefix("routine-") == true
    // Cached legacy discovery can outlive a server rollout. The signed routine route checks the live service flag
    // and entitlement itself, even when the earlier discovery did not include an Arrival capability.
    guard !stopped else { throw CancellationError() }
    guard canAskBackground(isRoutine: isRoutine) else { throw ArrivalFailure.featureDisabled }
    guard let id = body.raw["requestId"].string else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(id)
    return try await backgroundPost("/arrival/background/" + operation.route, body: body, id: id, isRoutine: isRoutine)
  }
  /// One renewal for every item this Mac holds. An older service has no such route and answers 404; the caller then
  /// renews each item by itself, as before.
  public func backgroundRenewAll(body: CloudValue) async throws -> CloudValue {
    let isRoutine = body.raw["leases"].elements?.contains { $0["itemId"].string?.hasPrefix("routine-") == true } == true
    guard !stopped else { throw CancellationError() }
    guard canAskBackground(isRoutine: isRoutine) else { throw ArrivalFailure.featureDisabled }
    guard let id = body.raw["requestId"].string else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(id)
    return try await backgroundPost("/arrival/background/renew-all", body: body, id: id, isRoutine: isRoutine)
  }
  private func backgroundPost(_ path: String, body: CloudValue, id: String, isRoutine: Bool) async throws -> CloudValue {
    let encoded = try CloudArrivalWire.encode(body)
    let response = try await send("POST", path: path, body: encoded, requestId: id, isRoutine: isRoutine)
    guard canAskBackground(isRoutine: isRoutine) else { throw ArrivalFailure.featureDisabled }
    return try answer(response, requestId: id)
  }
  private var backgroundEnabled: Bool {
    guard !stopped else { return false }
    if !discoverFromService { return switches.arrivalV2 }
    return negotiated?.storageEntitled == true
  }
  private func canAskBackground(isRoutine: Bool) -> Bool {
    backgroundEnabled || (isRoutine && discoverFromService && negotiated == nil && !stopped)
  }
  static let backgroundRoutes: Set<String> = ["/arrival/background/claim", "/arrival/background/renew",
    "/arrival/background/renew-all", "/arrival/background/is-current", "/arrival/background/release"]

  /// Terminal for this account attachment. A later sign-in gets a fresh transport, never old tickets.
  public func stop() {
    stopped = true
    discoveryRevision &+= 1
    negotiated = nil
    sharedCapabilityAnswer = .disabled
  }

  private var enabled: Bool {
    guard !stopped else { return false }
    if !discoverFromService && sharedCapabilityAnswer == nil { return switches.arrivalV2 }
    guard let negotiated else { return false }
    return negotiated.enabled && negotiated.storageEntitled
      && Set([CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat]).isSubset(of: Set(negotiated.formats))
  }

  private var escrowEnabled: Bool {
    guard !stopped else { return false }
    if !discoverFromService { return switches.arrivalV2 && switches.arrivalEscrow }
    guard negotiated?.storageEntitled == true else { return false }
    // The separate service escrow switch advertises this complete public configuration only when on.
    guard let unlock = negotiated?.unlock else { return false }
    return unlock.wrappingKeyId != nil && unlock.wrappingPublicKeySpki != nil
      && unlock.serviceSigningKeyId != nil && unlock.serviceSigningPublicJwk != nil
  }
  public func hasEscrowCapability() -> Bool { escrowEnabled }
  public func start(_ request: ArrivalStartRequest) async throws -> ArrivalStartAnswer {
    try request.descriptor.validate()
    let result: ArrivalStartAnswer = try await post("/arrival/bundles/start", request, id: request.requestId)
    guard result.bundleId == request.descriptor.bundleId,
      result.descriptorHash == (try CloudArrivalWire.descriptorHash(request.descriptor)), result.parts.count <= 8 else { throw ArrivalFailure.checksumMismatch }
    return result
  }
  public func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    try CloudArrivalWire.uuid(bundleId)
    let result: ArrivalDescriptorAnswer = try await get("/arrival/bundles/" + bundleId + "/descriptor")
    guard result.descriptor.bundleId == bundleId else { throw ArrivalFailure.identityMismatch }
    return result
  }
  public func status(bundleId: String, cursor: ArrivalCounter? = nil) async throws -> ArrivalStatusAnswer {
    try CloudArrivalWire.uuid(bundleId)
    let result: ArrivalStatusAnswer = try await get("/arrival/bundles/" + bundleId, query: cursor.map { [("cursor", String($0.value))] } ?? [])
    guard result.bundleId == bundleId, ["open", "completing", "committed"].contains(result.state), result.parts.count <= 200 else { throw ArrivalFailure.invalidWire }
    return result
  }
  public func tickets(bundleId: String, request: ArrivalTicketsRequest) async throws -> ArrivalTicketsAnswer {
    try CloudArrivalWire.uuid(bundleId)
    try CloudArrivalWire.hash(request.descriptorHash)
    guard ["upload", "download"].contains(request.direction), !request.partNumbers.isEmpty,
      request.partNumbers.count <= 8, Set(request.partNumbers).count == request.partNumbers.count,
      request.partNumbers.allSatisfy({ (1...CloudArrivalWire.maximumParts).contains($0) }) else { throw ArrivalFailure.invalidWire }
    let result: ArrivalTicketsAnswer = try await post("/arrival/bundles/" + bundleId + "/tickets", request, id: request.requestId)
    guard result.tickets.count <= request.partNumbers.count, Set(result.tickets.map(\.n)).count == result.tickets.count else { throw ArrivalFailure.invalidWire }
    for ticket in result.tickets {
      guard request.partNumbers.contains(ticket.n), ticket.method == (request.direction == "upload" ? "PUT" : "GET") else { throw ArrivalFailure.invalidWire }
      _ = try ticketURL(ticket)
    }
    return result
  }
  public func finish(bundleId: String, request: ArrivalFinishRequest) async throws -> ArrivalFinishAnswer {
    try CloudArrivalWire.uuid(bundleId)
    try CloudArrivalWire.hash(request.descriptorHash)
    try CloudArrivalWire.hash(request.partsRoot)
    let result: ArrivalFinishAnswer = try await post("/arrival/bundles/" + bundleId + "/finish", request, id: request.requestId)
    guard result.bundleId == bundleId, result.descriptorHash == request.descriptorHash, result.partsRoot == request.partsRoot else { throw ArrivalFailure.checksumMismatch }
    return result
  }
  public func publishIndex(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished {
    try scope(request.scope, projectId: request.projectId)
    try request.inventory.validate()
    try request.deleteIntent?.validate()
    try CloudArrivalWire.hash(request.descriptorHash)
    try CloudArrivalWire.signature(request.signature)
    guard !request.indexBundleIds.isEmpty else { throw ArrivalFailure.invalidWire }
    for id in request.indexBundleIds { try CloudArrivalWire.uuid(id) }
    let result: ArrivalIndexPublished = try await post("/arrival/indexes", request, id: request.requestId)
    guard result.parentGeneration == request.parentGeneration, result.descriptorHash == request.descriptorHash,
      result.inventory == request.inventory else { throw ArrivalFailure.checksumMismatch }
    return result
  }
  public func readIndex(scope: String, projectId: String? = nil, generation: ArrivalCounter? = nil) async throws -> ArrivalIndexAnswer {
    try self.scope(scope, projectId: projectId)
    var query = [("scope", scope)]
    if let projectId { query.append(("projectId", projectId)) }
    if let generation { query.append(("generation", String(generation.value))) }
    // A 404 remains a typed remote failure: it is not an exhaustive empty inventory.
    return try await get("/arrival/indexes", query: query, originalPublication: true)
  }
  public func changes(after: ArrivalCounter, limit: Int = 128) async throws -> ArrivalChangesAnswer {
    guard (1...200).contains(limit) else { throw ArrivalFailure.invalidWire }
    return try await get("/arrival/changes", query: [("after", String(after.value)), ("limit", String(limit))])
  }
  public func progress(deviceId: String, generation: ArrivalCounter? = nil, cursor: String? = nil) async throws -> ArrivalProgressSnapshot {
    try CloudArrivalWire.uuid(deviceId)
    var query = [("deviceId", deviceId)]
    if let generation { query.append(("generation", String(generation.value))) }
    if let cursor {
      guard cursor.utf8.count <= 2048 else { throw ArrivalFailure.invalidWire }
      _ = try CloudSecretsCrypto.decode(cursor)
      query.append(("cursor", cursor))
    }
    let result: ArrivalProgressSnapshot = try await get("/arrival/progress", query: query)
    guard result.deviceId == deviceId, result.rows.count <= 200,
      generation == nil || result.generation == generation else { throw ArrivalFailure.invalidWire }
    return result
  }
  public func progress(_ report: ArrivalProgressReport) async throws -> ArrivalProgressAccepted {
    try CloudArrivalWire.signature(report.signature)
    guard ["full", "onDemand"].contains(report.mode), ["upload", "download"].contains(report.direction), report.rows.count <= 200 else { throw ArrivalFailure.invalidWire }
    for row in report.rows {
      try CloudArrivalWire.stableId(row.kind)
      if let project = row.projectId { try CloudArrivalWire.stableId(project) }
      try CloudArrivalWire.hash(row.targetRoot)
      if let root = row.verifiedRoot { try CloudArrivalWire.hash(root) }
      guard row.transferBytesDone <= row.transferBytesTotal else { throw ArrivalFailure.invalidWire }
    }
    return try await post("/arrival/progress", report, id: report.requestId)
  }
  public func escrow(_ request: ArrivalEscrowRequest) async throws -> ArrivalEscrowAnswer {
    guard escrowEnabled else { throw ArrivalFailure.featureDisabled }
    try keyRequest(epoch: request.epoch, signature: request.signature)
    try CloudArrivalWire.hash(request.rootFingerprint)
    try CloudArrivalWire.stableId(request.wrappingKeyId)
    guard !request.wrappedRoot.isEmpty, request.wrappedRoot.utf8.count <= 2048 else { throw ArrivalFailure.invalidWire }
    _ = try CloudSecretsCrypto.decode(request.wrappedRoot)
    return try await post("/arrival/keys/escrow", request, id: request.requestId)
  }
  public func release(_ request: ArrivalReleaseRequest) async throws -> ArrivalReleaseAnswer {
    guard escrowEnabled else { throw ArrivalFailure.featureDisabled }
    try keyRequest(epoch: request.epoch, signature: request.signature)
    try CloudArrivalWire.hash(request.targetKeyHash)
    let result: ArrivalReleaseAnswer = try await post("/arrival/keys/release", request, id: request.requestId)
    try result.envelope.validate()
    let registration = try await auth.deviceRegistration()
    guard result.epoch == request.epoch, result.policyVersion == request.expectedPolicyVersion,
      result.envelope.sub == subject.sub, result.envelope.targetDeviceId == registration.deviceId,
      result.envelope.storageClass == request.storageClass, result.envelope.epoch == request.epoch,
      result.envelope.targetKeyHash == request.targetKeyHash, result.envelope.expiresAt > clock(),
      result.envelope.expiresAt - clock() <= 300_000 else { throw ArrivalFailure.identityMismatch }
    // L4b verifies the configured service signature, ECDH/AAD/canary and current policy before opening/ack.
    return result
  }
  public func ack(_ request: ArrivalAckRequest) async throws -> ArrivalAckAnswer {
    guard escrowEnabled else { throw ArrivalFailure.featureDisabled }
    try keyRequest(epoch: request.epoch, signature: request.signature)
    _ = try CloudSecretsCrypto.decode(request.canary, count: 32)
    let result: ArrivalAckAnswer = try await post("/arrival/keys/ack", request, id: request.requestId)
    guard result.opened, result.storageClass == request.storageClass, result.epoch == request.epoch,
      result.policyVersion == request.policyVersion, request.storageClass == .secrets || !result.approved else { throw ArrivalFailure.identityMismatch }
    return result
  }
  public func policy(_ request: ArrivalPolicyRequest) async throws -> ArrivalPolicyAnswer {
    guard escrowEnabled else { throw ArrivalFailure.featureDisabled }
    try ArrivalE3PolicyValidation.request(request)
    let answer: ArrivalPolicyAnswer = try await post("/arrival/keys/policy", request, id: request.requestId)
    try ArrivalE3PolicyValidation.answer(answer, request: request)
    return answer
  }

  public func initialTicket(_ part: ArrivalStartPart) throws -> ArrivalTransferTicket {
    guard !part.putTicket.isEmpty, part.putTicket.utf8.count <= 2048 else { throw ArrivalFailure.invalidWire }
    _ = try CloudSecretsCrypto.decode(part.putTicket)
    return .init(n: part.n, url: endpoint.base.absoluteString + "/transfers/" + part.putTicket,
      method: "PUT", headers: [:], expiresAt: part.expiresAt)
  }
  public func put(uploadId: String, part: ArrivalPart, ciphertext: Data, ticket: ArrivalTransferTicket) async throws -> ArrivalPartReceipt {
    try part.validate()
    guard ciphertext.count == part.bytes.value, CloudSecretsCrypto.hash(ciphertext) == part.sha256,
      part.n == ticket.n, ticket.method == "PUT" else { throw ArrivalFailure.checksumMismatch }
    try acquireTransfer()
    defer { transfers -= 1 }
    let url = try ticketURL(ticket)
    let id = freshId()
    let request = try await signedRequest("PUT", url: url, body: ciphertext, id: id, transfer: true)
    var outgoing = request
    outgoing.httpBody = ciphertext
    // As CloudSyncTransport.upload: the last bytes can wait in this Mac's and the router's queue, so the wait for the
    // answer follows the part's size at the floor speed, at least 60 s, never past its ticket.
    outgoing.timeoutInterval = CloudSyncTransport.uploadTimeLimit(bytes: ciphertext.count, ticketExpiresAt: ticket.expiresAt,
      now: clock(), minimum: 60)
    outgoing.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    outgoing.setValue(String(ciphertext.count), forHTTPHeaderField: "Content-Length")
    outgoing.setValue(part.sha256, forHTTPHeaderField: "X-TD-Cipher-SHA256")
    outgoing.setValue(part.sha256, forHTTPHeaderField: "X-TD-Content-SHA256")
    let response = try await http.send(outgoing, maximumResponseBytes: CloudArrivalWire.maximumControlBytes)
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    let result: ArrivalPartReceipt = try answer(response, requestId: id)
    guard result.uploadId == uploadId, result.partNumber == part.n, result.bytes == part.bytes,
      result.sha256 == part.sha256 else { throw ArrivalFailure.checksumMismatch }
    return result
  }
  public func download(part: ArrivalPart, ticket: ArrivalTransferTicket) async throws -> Data {
    try part.validate()
    guard ticket.method == "GET", ticket.n == part.n else { throw ArrivalFailure.invalidWire }
    try acquireTransfer()
    defer { transfers -= 1 }
    let url = try ticketURL(ticket)
    let id = freshId()
    let request = try await signedRequest("GET", url: url, body: Data(), id: id, transfer: true)
    let response = try await http.send(request, maximumResponseBytes: CloudArrivalWire.maximumPartBytes)
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    try success(response, requestId: id)
    guard response.body.count == part.bytes.value, CloudSecretsCrypto.hash(response.body) == part.sha256 else { throw ArrivalFailure.checksumMismatch }
    return response.body
  }

  private func acquireTransfer() throws {
    guard enabled else { throw ArrivalFailure.featureDisabled }
    guard transfers < 8 else { throw ArrivalFailure.transferLimit }
    transfers += 1
  }
  private func ticketURL(_ ticket: ArrivalTransferTicket) throws -> URL {
    guard ticket.expiresAt > clock(), let url = URL(string: ticket.url) else { throw ArrivalFailure.invalidWire }
    try endpoint.permitObject(url)
    guard url.query == nil, !url.path.contains(".."),
      ticket.headers.keys.allSatisfy({ ["content-type", "content-length", "x-td-cipher-sha256"].contains($0.lowercased()) }) else { throw ArrivalFailure.invalidWire }
    return url
  }
  private func scope(_ scope: String, projectId: String?) throws {
    guard ["account", "project"].contains(scope), (scope == "project") == (projectId != nil) else { throw ArrivalFailure.invalidWire }
    if let projectId { try CloudArrivalWire.stableId(projectId) }
  }
  private func keyRequest(epoch: Int, signature: String) throws {
    try CloudArrivalWire.integer(Int64(epoch), minimum: 1)
    try CloudArrivalWire.signature(signature)
  }
  private func freshId() -> String { UUID().uuidString.lowercased() }
  private func post<Body: Encodable, Reply: Decodable>(_ path: String, _ body: Body, id: String) async throws -> Reply {
    let encoded = try CloudArrivalWire.encode(body)
    return try answer(await send("POST", path: path, body: encoded, requestId: id), requestId: id)
  }
  private func get<Reply: Decodable>(_ path: String, query: [(String, String)] = [], originalPublication: Bool = false) async throws -> Reply {
    let id = freshId()
    var components = URLComponents()
    components.queryItems = query.isEmpty ? nil : query.map { URLQueryItem(name: $0.0, value: $0.1) }
    // URLSearchParams treats a literal plus as a space, while URLComponents otherwise leaves it unescaped.
    let queryString = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    let fullPath = path + (queryString.map { "?" + $0 } ?? "")
    let response = try await send("GET", path: fullPath, body: Data(), requestId: id)
    if originalPublication {
      try success(response, requestId: id)
      let value = try CloudArrivalWire.decode(ArrivalIndexAnswer.self, from: response.body)
      guard value.v == 2 else { throw ArrivalFailure.invalidWire }
      try CloudArrivalWire.uuid(value.requestId)
      guard let reply = value as? Reply else { throw ArrivalFailure.invalidWire }
      return reply
    }
    return try answer(response, requestId: id)
  }
  private func canSend(_ method: String, path: String, isRoutine: Bool) -> Bool {
    if enabled { return true }
    if method == "POST" {
      if Self.backgroundRoutes.contains(path) { return canAskBackground(isRoutine: isRoutine) }
      return escrowEnabled && ["/arrival/keys/escrow", "/arrival/keys/release", "/arrival/keys/ack", "/arrival/keys/policy"].contains(path)
    }
    return discoverFromService && sharedCapabilityAnswer == nil && method == "GET" && path == "/arrival/capabilities"
  }
  private func send(_ method: String, path: String, body: Data, requestId: String, isRoutine: Bool = false) async throws -> ArrivalHTTPResponse {
    guard !stopped else { throw CancellationError() }
    guard canSend(method, path: path, isRoutine: isRoutine) else { throw ArrivalFailure.featureDisabled }
    guard path.hasPrefix("/arrival/"), let url = URL(string: endpoint.base.absoluteString + path),
      body.count <= CloudArrivalWire.maximumControlBytes else { throw ArrivalFailure.invalidWire }
    let request = try await signedRequest(method, url: url, body: body, id: requestId, transfer: false)
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    guard canSend(method, path: path, isRoutine: isRoutine) else { throw ArrivalFailure.featureDisabled }
    let response = try await http.send(request, maximumResponseBytes: CloudArrivalWire.maximumControlBytes)
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    return response
  }
  private func signedRequest(_ method: String, url: URL, body: Data, id: String, transfer: Bool) async throws -> URLRequest {
    try CloudArrivalWire.uuid(id)
    let credentials = try await auth.credentials()
    let registration = try await auth.deviceRegistration()
    let time = clock()
    guard !stopped, credentials.user.id == subject.sub, credentials.expiresAt > time,
      expectedDeviceId == nil || registration.deviceId == expectedDeviceId else { throw ArrivalFailure.identityMismatch }
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw ArrivalFailure.invalidWire }
    let path = components.percentEncodedPath + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
    let proof: CloudRequestProof
    if transfer, let transferProof {
      proof = try await transferProof.signTransfer(method: method, pathAndQuery: path, body: body, timestamp: time, requestId: id)
    } else {
      proof = try await auth.signRequest(method: method, pathAndQuery: path, body: body, timestamp: time, requestId: id)
    }
    guard proof.deviceId == registration.deviceId, proof.time == time, proof.requestId == id else { throw ArrivalFailure.identityMismatch }
    // Signing may suspend on the account owner. A sign-out/account replacement
    // during that wait cannot dispatch a request with the earlier credentials.
    let currentCredentials = try await auth.credentials()
    let currentDevice = try await auth.deviceRegistration()
    guard currentCredentials.user.id == subject.sub, currentCredentials.expiresAt > clock(),
      currentCredentials.accessToken == credentials.accessToken,
      currentDevice.deviceId == registration.deviceId else { throw ArrivalFailure.identityMismatch }
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    var request = URLRequest(url: url)
    request.httpMethod = method
    if method != "GET" { request.httpBody = body }
    request.setValue("Bearer " + credentials.accessToken, forHTTPHeaderField: "Authorization")
    request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
    if !transfer { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    for (name, value) in proof.headers { request.setValue(value, forHTTPHeaderField: name) }
    return request
  }
  private func answer<Reply: Decodable>(_ response: ArrivalHTTPResponse, requestId: String) throws -> Reply {
    try success(response, requestId: requestId)
    guard response.body.count <= CloudArrivalWire.maximumControlBytes else { throw ArrivalFailure.invalidWire }
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: response.body)
    guard raw.raw["v"].number == 2, raw.raw["requestId"].string == requestId else { throw ArrivalFailure.invalidWire }
    return try CloudArrivalWire.decode(Reply.self, from: response.body)
  }
  private func success(_ response: ArrivalHTTPResponse, requestId: String) throws {
    guard !(200...299).contains(response.status) else { return }
    struct Failure: Decodable { let error: ArrivalErrorDetail; let current: ArrivalIndexAnswer? }
    guard response.body.count <= CloudArrivalWire.maximumControlBytes else { throw ArrivalFailure.invalidWire }
    let body = try CloudArrivalWire.decode(Failure.self, from: response.body)
    guard body.error.requestId == requestId else { throw ArrivalFailure.invalidWire }
    let original = body.error
    let detail = ArrivalErrorDetail(code: original.code, retryable: original.retryable, requestId: original.requestId,
      retryAfterMs: original.retryAfterMs, limitBytes: original.limitBytes, usedBytes: original.usedBytes,
      reservedBytes: original.reservedBytes, neededBytes: original.neededBytes, maxPartBytes: original.maxPartBytes,
      missingParts: original.missingParts, currentGeneration: original.currentGeneration, nextCursor: original.nextCursor,
      current: body.current)
    throw ArrivalFailure.remote(status: response.status, detail: detail)
  }
}
