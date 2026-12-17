import Foundation
import TerminalDeckNativeCore

/// Composition obtains this snapshot from authenticated account/capability owners, never caller-supplied JSON.
/// sessionId changes on sign-out; policy/epoch/recovery changes invalidate every suspended operation.
public struct ArrivalUnlockContext: Equatable, Sendable {
  public let subject: CloudSubject
  public let sessionId: String
  public let target: CloudDeviceRegistration
  public let capabilities: ArrivalUnlockCapabilities
  public let policyVersion: ArrivalCounter
  public let vaultVersion: ArrivalCounter
  public let recoveryVersion: CloudSequence?
  public let recoveryPublicKey: CloudPublicJWK?
  public let recoveryWords: Bool?
  public let enabled: Bool
  public let active: Bool
  public let approvedSource: Bool
  public init(subject: CloudSubject, sessionId: String, target: CloudDeviceRegistration,
    capabilities: ArrivalUnlockCapabilities, policyVersion: ArrivalCounter, vaultVersion: ArrivalCounter,
    recoveryVersion: CloudSequence? = nil, recoveryPublicKey: CloudPublicJWK? = nil, recoveryWords: Bool? = nil,
    enabled: Bool = false, active: Bool, approvedSource: Bool = false) {
    self.subject = subject
    self.sessionId = sessionId
    self.target = target
    self.capabilities = capabilities
    self.policyVersion = policyVersion
    self.vaultVersion = vaultVersion
    self.recoveryVersion = recoveryVersion
    self.recoveryPublicKey = recoveryPublicKey
    self.recoveryWords = recoveryWords
    self.enabled = enabled
    self.active = active
    self.approvedSource = approvedSource
  }
  /// Fresh-device bootstrap uses service facts; absent metadata is a wait, never guessed zero.
  public init(subject: CloudSubject, sessionId: String, target: CloudDeviceRegistration,
    authenticatedCapabilities: ArrivalCapabilities, active: Bool, approvedSource: Bool = false,
    switches: ArrivalSwitches = .init()) throws {
    let unlock = authenticatedCapabilities.unlock
    guard let version = unlock.policyVersion else { throw ArrivalUnlockFailure.staleContext }
    guard let recovery = unlock.recovery else { throw ArrivalUnlockFailure.missingRecoveryMetadata }
    self.init(subject: subject, sessionId: sessionId, target: target, capabilities: unlock,
      policyVersion: version, vaultVersion: recovery.vaultVersion,
      recoveryVersion: CloudSequence(UInt64(recovery.recoveryVersion.value)),
      recoveryPublicKey: recovery.recoveryPublicJwk, recoveryWords: recovery.recoveryWords,
      enabled: switches.arrivalV2 && switches.arrivalEscrow && authenticatedCapabilities.enabled && authenticatedCapabilities.storageEntitled,
      active: active, approvedSource: approvedSource)
  }
  public func epoch(_ storageClass: CloudStorageClass) -> Int {
    storageClass == .brain ? capabilities.brainEpoch : capabilities.epoch
  }
  fileprivate func acknowledging(vaultVersion: ArrivalCounter, approvedSource: Bool) -> Self {
    let updated = ArrivalUnlockCapabilities(mode: capabilities.mode, epoch: capabilities.epoch,
      brainEpoch: capabilities.brainEpoch, escrowReady: capabilities.escrowReady,
      wrappingKeyId: capabilities.wrappingKeyId, wrappingPublicKeySpki: capabilities.wrappingPublicKeySpki,
      serviceSigningKeyId: capabilities.serviceSigningKeyId, serviceSigningPublicJwk: capabilities.serviceSigningPublicJwk,
      policyVersion: capabilities.policyVersion, recovery: capabilities.recovery.map {
        .init(vaultVersion: vaultVersion, recoveryVersion: $0.recoveryVersion,
          recoveryPublicJwk: $0.recoveryPublicJwk, recoveryWords: $0.recoveryWords)
      })
    return .init(subject: subject, sessionId: sessionId, target: target, capabilities: updated,
      policyVersion: policyVersion, vaultVersion: vaultVersion, recoveryVersion: recoveryVersion,
      recoveryPublicKey: recoveryPublicKey, recoveryWords: recoveryWords, enabled: enabled,
      active: active, approvedSource: approvedSource)
  }
}

/// Narrow adapter over L2a's authenticated transport; no URLSession or default network client here.
public struct ArrivalUnlockServicePort: Sendable {
  public let escrow: @Sendable (ArrivalEscrowRequest) async throws -> ArrivalEscrowAnswer
  public let release: @Sendable (ArrivalReleaseRequest) async throws -> ArrivalReleaseAnswer
  public let ack: @Sendable (ArrivalAckRequest) async throws -> ArrivalAckAnswer
  public init(escrow: @escaping @Sendable (ArrivalEscrowRequest) async throws -> ArrivalEscrowAnswer,
    release: @escaping @Sendable (ArrivalReleaseRequest) async throws -> ArrivalReleaseAnswer,
    ack: @escaping @Sendable (ArrivalAckRequest) async throws -> ArrivalAckAnswer) {
    self.escrow = escrow
    self.release = release
    self.ack = ack
  }
  public init(transport: any ArrivalTransportPort) {
    escrow = { try await transport.escrow($0) }
    release = { try await transport.release($0) }
    ack = { try await transport.ack($0) }
  }
}

/// Storage stays with existing owners. Implementations must scope reads/writes to context.subject/device,
/// reject stale epochs, and serialize the context check with their write. No create-root operation exists.
public struct ArrivalUnlockStorePort: Sendable {
  public let read: @Sendable (CloudStorageClass, Int, ArrivalUnlockContext) async throws -> Data?
  public let save: @Sendable (CloudStorageClass, Data, ArrivalUnlockContext) async throws -> Void
  public let saveHistorical: @Sendable (CloudStorageClass, Int, Data, ArrivalUnlockContext) async throws -> Void
  public init(read: @escaping @Sendable (CloudStorageClass, Int, ArrivalUnlockContext) async throws -> Data?,
    save: @escaping @Sendable (CloudStorageClass, Data, ArrivalUnlockContext) async throws -> Void,
    saveHistorical: @escaping @Sendable (CloudStorageClass, Int, Data, ArrivalUnlockContext) async throws -> Void = { _, _, _, _ in throw ArrivalUnlockFailure.missingRoot }) {
    self.read = read
    self.save = save
    self.saveHistorical = saveHistorical
  }
}

/// Inert until L2g binds authenticated lifecycle, device signer, HTTP and protected-store owners.
public actor BackendArrivalUnlock: ArrivalUnlockPort {
  private let context: @Sendable () async throws -> ArrivalUnlockContext
  private let service: ArrivalUnlockServicePort
  private let keys: any CloudDeviceKeyPort
  private let store: ArrivalUnlockStorePort
  private let wrapper: any ArrivalEscrowWrappingPort
  private let clock: @Sendable () -> Int64
  private var generation = 0
  private var busy = false
  private var ready: [String: ArrivalUnlockContext] = [:]

  public init(context: @escaping @Sendable () async throws -> ArrivalUnlockContext,
    service: ArrivalUnlockServicePort, keys: any CloudDeviceKeyPort, store: ArrivalUnlockStorePort,
    wrapper: any ArrivalEscrowWrappingPort = ArrivalRSAEscrowWrapper(),
    clock: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
    self.context = context
    self.service = service
    self.keys = keys
    self.store = store
    self.wrapper = wrapper
    self.clock = clock
  }

  public func signOut() {
    generation += 1
    ready.removeAll()
  }

  private func check(_ expected: ArrivalUnlockContext, _ token: Int) async throws {
    try Task.checkCancellation()
    let current = try await context()
    try Task.checkCancellation()
    guard token == generation, current == expected, current.active, current.enabled
    else { throw ArrivalUnlockFailure.staleContext }
  }

  private func acknowledgedContext(_ expected: ArrivalUnlockContext, storageClass: CloudStorageClass,
    token: Int) async throws -> ArrivalUnlockContext {
    let current = try await context()
    try Task.checkCancellation()
    guard token == generation, current.active, current.enabled else { throw ArrivalUnlockFailure.staleContext }
    if current == expected { return current }
    // The service's approveArrivalSecrets bumps vaultVersion once, without changing the root or policy.
    // All other fields must match; a concurrent epoch/recovery/sign-out change still cancels opening.
    guard storageClass == .secrets, expected.vaultVersion.value < Int64.max,
      current.vaultVersion.value == expected.vaultVersion.value + 1,
      !expected.approvedSource || current.approvedSource,
      current == expected.acknowledging(vaultVersion: current.vaultVersion, approvedSource: current.approvedSource)
    else { throw ArrivalUnlockFailure.staleContext }
    return current
  }

  public func signIn(storageClasses: [CloudStorageClass] = [.brain, .secrets]) async throws {
    guard !busy else { throw ArrivalFailure.unavailable }
    busy = true
    defer { busy = false }
    for attempt in 0..<2 {
      do { try await openCurrent(storageClasses: storageClasses); return }
      catch {
        if attempt == 0, case ArrivalFailure.remote(_, let detail) = error, detail.code == "policy_changed" {
          ready.removeAll()
          continue
        }
        throw error
      }
    }
  }

  private func openCurrent(storageClasses: [CloudStorageClass]) async throws {
    let token = generation
    var snapshot = try await context()
    try await check(snapshot, token)
    for storageClass in storageClasses {
      ready.removeValue(forKey: storageClass.rawValue)
      let epoch = snapshot.epoch(storageClass)
      guard epoch > 0 else { throw ArrivalUnlockFailure.missingRoot }
      if storageClass == .secrets {
        guard snapshot.capabilities.mode == "account" else { throw ArrivalUnlockFailure.waitingForDevice }
        guard snapshot.capabilities.escrowReady else { throw ArrivalUnlockFailure.waitingForEscrow }
      }
      guard let keyId = snapshot.capabilities.serviceSigningKeyId,
        let serviceKey = snapshot.capabilities.serviceSigningPublicJwk else { throw ArrivalFailure.unavailable }
      let targetHash = try CloudSecretsCrypto.keyHash(snapshot.target)
      let id = UUID().uuidString.lowercased()
      let unsigned = ArrivalReleaseRequest(requestId: id, storageClass: storageClass, epoch: epoch,
        expectedPolicyVersion: snapshot.policyVersion, targetKeyHash: targetHash, signature: "")
      let signature = try await CloudArrivalUnlock.signature(unsigned, operation: "release", sub: snapshot.subject.sub, keys: keys)
      try await check(snapshot, token)
      let answer = try await service.release(.init(requestId: id, storageClass: storageClass, epoch: epoch,
        expectedPolicyVersion: snapshot.policyVersion, targetKeyHash: targetHash, signature: signature))
      try await check(snapshot, token)
      guard answer.v == 2, answer.requestId == id, answer.epoch == epoch, answer.policyVersion == snapshot.policyVersion
      else { throw ArrivalUnlockFailure.invalidEnvelope }
      let body = try await CloudArrivalUnlock.open(answer.envelope, sub: snapshot.subject.sub, target: snapshot.target,
        storageClass: storageClass, epoch: epoch, vaultVersion: snapshot.vaultVersion, recoveryVersion: snapshot.recoveryVersion,
        serviceKeyId: keyId, serviceKey: serviceKey, keys: keys, now: clock())
      try await check(snapshot, token)
      let ackId = UUID().uuidString.lowercased()
      let unsignedAck = ArrivalAckRequest(requestId: ackId, releaseId: answer.releaseId, storageClass: storageClass,
        epoch: epoch, policyVersion: snapshot.policyVersion, canary: body.canary, signature: "")
      let ackSignature = try await CloudArrivalUnlock.signature(unsignedAck, operation: "ack", sub: snapshot.subject.sub, keys: keys)
      try await check(snapshot, token)
      guard answer.envelope.expiresAt > clock() else { throw ArrivalUnlockFailure.invalidEnvelope }
      let ack = try await service.ack(.init(requestId: ackId, releaseId: answer.releaseId, storageClass: storageClass,
        epoch: epoch, policyVersion: snapshot.policyVersion, canary: body.canary, signature: ackSignature))
      guard ack.v == 2, ack.requestId == ackId, ack.opened, ack.storageClass == storageClass,
        ack.epoch == epoch, ack.policyVersion == snapshot.policyVersion, ack.approved == (storageClass == .secrets)
      else { throw ArrivalUnlockFailure.invalidAcknowledgement }
      let acknowledged = try await acknowledgedContext(snapshot, storageClass: storageClass, token: token)
      ready = ready.mapValues { $0 == snapshot ? acknowledged : $0 }
      snapshot = acknowledged
      var root = try CloudSecretsCrypto.decode(body.rootKey, count: 32)
      defer { root.resetBytes(in: 0..<root.count) }
      try await store.save(storageClass, root, snapshot)
      try await check(snapshot, token)
      guard try await store.read(storageClass, epoch, snapshot) == root else { throw ArrivalFailure.checksumMismatch }
      try await check(snapshot, token)
      ready[storageClass.rawValue] = snapshot
    }
  }

  /// Called for an already approved source, including before default-mode rotation is acknowledged.
  public func escrow() async throws {
    guard !busy else { throw ArrivalFailure.unavailable }
    busy = true
    defer { busy = false }
    let token = generation
    let snapshot = try await context()
    try await check(snapshot, token)
    guard snapshot.approvedSource else { throw CloudFailure.secretsLocked }
    guard snapshot.capabilities.mode == "account" else { throw ArrivalUnlockFailure.waitingForDevice }
    guard var root = try await store.read(.secrets, snapshot.capabilities.epoch, snapshot), root.count == 32
    else { throw ArrivalUnlockFailure.missingRoot }
    defer { root.resetBytes(in: 0..<root.count) }
    try await check(snapshot, token)
    let request = try await CloudArrivalUnlock.escrow(root: root, sub: snapshot.subject.sub,
      epoch: snapshot.capabilities.epoch, policyVersion: snapshot.policyVersion,
      capabilities: snapshot.capabilities, keys: keys, wrapper: wrapper)
    try await check(snapshot, token)
    let answer = try await service.escrow(request)
    try await check(snapshot, token)
    guard answer.v == 2, answer.requestId == request.requestId, answer.epoch == request.epoch,
      answer.policyVersion == snapshot.policyVersion, answer.escrowReady else { throw ArrivalUnlockFailure.invalidAcknowledgement }
  }

  public func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    let token = generation
    guard let snapshot = ready[storageClass.rawValue], keyEpoch > 0, keyEpoch <= snapshot.epoch(storageClass)
    else { throw CloudFailure.secretsLocked }
    try await check(snapshot, token)
    if let root = try await store.read(storageClass, keyEpoch, snapshot) {
      guard root.count == 32 else { throw ArrivalUnlockFailure.missingRoot }
      try await check(snapshot, token)
      return root
    }
    // Recover the current root/approval before any retained epoch; this never replaces it.
    guard keyEpoch < snapshot.epoch(storageClass), !busy,
      storageClass != .secrets || snapshot.capabilities.mode == "account",
      let keyId = snapshot.capabilities.serviceSigningKeyId,
      let serviceKey = snapshot.capabilities.serviceSigningPublicJwk else { throw ArrivalUnlockFailure.missingRoot }
    busy = true
    defer { busy = false }
    let id = UUID().uuidString.lowercased()
    let targetHash = try CloudSecretsCrypto.keyHash(snapshot.target)
    let unsigned = ArrivalReleaseRequest(requestId: id, storageClass: storageClass, epoch: keyEpoch,
      expectedPolicyVersion: snapshot.policyVersion, targetKeyHash: targetHash, signature: "")
    let signature = try await CloudArrivalUnlock.signature(unsigned, operation: "release", sub: snapshot.subject.sub, keys: keys)
    try await check(snapshot, token)
    let answer = try await service.release(.init(requestId: id, storageClass: storageClass, epoch: keyEpoch,
      expectedPolicyVersion: snapshot.policyVersion, targetKeyHash: targetHash, signature: signature))
    try await check(snapshot, token)
    guard answer.requestId == id, answer.epoch == keyEpoch, answer.policyVersion == snapshot.policyVersion else { throw ArrivalUnlockFailure.invalidEnvelope }
    let body = try await CloudArrivalUnlock.open(answer.envelope, sub: snapshot.subject.sub, target: snapshot.target,
      storageClass: storageClass, epoch: keyEpoch, vaultVersion: snapshot.vaultVersion, recoveryVersion: snapshot.recoveryVersion,
      serviceKeyId: keyId, serviceKey: serviceKey, keys: keys, now: clock())
    let ackId = UUID().uuidString.lowercased()
    let ack = ArrivalAckRequest(requestId: ackId, releaseId: answer.releaseId, storageClass: storageClass,
      epoch: keyEpoch, policyVersion: snapshot.policyVersion, canary: body.canary, signature: "")
    let ackSignature = try await CloudArrivalUnlock.signature(ack, operation: "ack", sub: snapshot.subject.sub, keys: keys)
    try await check(snapshot, token)
    let accepted = try await service.ack(.init(requestId: ackId, releaseId: answer.releaseId, storageClass: storageClass,
      epoch: keyEpoch, policyVersion: snapshot.policyVersion, canary: body.canary, signature: ackSignature))
    guard accepted.v == 2, accepted.requestId == ackId, accepted.opened, !accepted.approved,
      accepted.storageClass == storageClass, accepted.epoch == keyEpoch, accepted.policyVersion == snapshot.policyVersion
      else { throw ArrivalUnlockFailure.invalidAcknowledgement }
    try await check(snapshot, token)
    var root = try CloudSecretsCrypto.decode(body.rootKey, count: 32)
    defer { root.resetBytes(in: 0..<root.count) }
    try await store.saveHistorical(storageClass, keyEpoch, root, snapshot)
    try await check(snapshot, token)
    guard try await store.read(storageClass, keyEpoch, snapshot) == root else { throw ArrivalFailure.checksumMismatch }
    return root
  }

  /// Reuses the existing secrets protected store and archive protocol. Brain persistence belongs to its existing owner.
  public static func protectedStores(secrets: any CloudSecretsLocalKeyPort, brain: ArrivalUnlockStorePort) -> ArrivalUnlockStorePort {
    .init(read: { storageClass, epoch, context in
      if storageClass == .brain { return try await brain.read(storageClass, epoch, context) }
      let current = try await secrets.read()
      let saved: CloudSecretsLocalKey?
      if current?.epoch == epoch { saved = current }
      else { saved = try await secrets.archived(epoch: epoch) }
      guard let key = saved else { return nil }
      guard key.subject == context.subject, key.deviceId == context.target.deviceId, key.epoch == epoch,
        key.acknowledged != false else { throw CloudFailure.secretsLocked }
      return key.root
    }, save: { storageClass, root, context in
      if storageClass == .brain {
        try await brain.save(storageClass, root, context)
        return
      }
      guard let recoveryPublicKey = context.recoveryPublicKey, let recoveryWords = context.recoveryWords
      else { throw ArrivalUnlockFailure.missingRecoveryMetadata }
      if let old = try await secrets.read() {
        guard old.subject == context.subject, old.deviceId == context.target.deviceId,
          old.epoch <= context.capabilities.epoch else { throw CloudFailure.versionChanged }
        if old.epoch == context.capabilities.epoch {
          guard old.root == root, old.version <= CloudSequence(UInt64(context.vaultVersion.value))
          else { throw CloudFailure.versionChanged }
        } else {
          try await secrets.archive(old)
          guard try await secrets.archived(epoch: old.epoch)?.root == old.root else { throw CloudFailure.checksumMismatch }
        }
      }
      try await secrets.saveVerified(.init(subject: context.subject, deviceId: context.target.deviceId,
        epoch: context.capabilities.epoch, version: CloudSequence(UInt64(context.vaultVersion.value)), root: root,
        recoveryPublicKey: recoveryPublicKey, acknowledged: true, recoveryWords: recoveryWords))
    }, saveHistorical: { storageClass, epoch, root, context in
      if storageClass == .brain {
        try await brain.saveHistorical(storageClass, epoch, root, context)
        return
      }
      guard epoch < context.capabilities.epoch, let publicKey = context.recoveryPublicKey,
        let words = context.recoveryWords else { throw ArrivalUnlockFailure.missingRecoveryMetadata }
      if let old = try await secrets.archived(epoch: epoch) {
        guard old.subject == context.subject, old.deviceId == context.target.deviceId, old.root == root else { throw CloudFailure.versionChanged }
        return
      }
      try await secrets.archive(.init(subject: context.subject, deviceId: context.target.deviceId,
        epoch: epoch, version: CloudSequence(UInt64(context.vaultVersion.value)), root: root,
        recoveryPublicKey: publicKey, acknowledged: true, recoveryWords: words))
    })
  }
}
