import XCTest
import CryptoKit
import Synchronization
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private actor E3PolicyJoinGate {
  private var entered = false
  private var observer: CheckedContinuation<Void, Never>?
  private var waiter: CheckedContinuation<Void, Never>?
  func hold() async {
    entered = true; observer?.resume(); observer = nil
    await withCheckedContinuation { waiter = $0 }
  }
  func started() async {
    if entered { return }
    await withCheckedContinuation { observer = $0 }
  }
  func release() { waiter?.resume(); waiter = nil }
}

extension ArrivalE3RecoveryTests {
  func testJoinedPolicyDoesNotReadRootWhenLegacyChangeWasNotCarried() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery()
    let carried = try await BackendArrivalE3PolicyAction.perform(true, recovery: recovery, legacy: .init(apply: { false }))
    falsehood(carried)
    equal(await f.store.reads, 0)
    equal(await f.service.counts().policies, 0)
  }

  func testJoinedPolicyRunsTheExistingActionBeforeProtectedRootAccess() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery(), presses = E3PressCount()
    let carried = try await BackendArrivalE3PolicyAction.perform(true, recovery: recovery, legacy: .init(apply: {
      guard await f.store.reads == 0 else { throw CloudFailure.invalidRequest }
      presses.value.withLock { $0 += 1 }
      return true
    }))
    truth(carried)
    equal(presses.value.withLock { $0 }, 1)
    equal(await f.service.counts().policyCommits, 1)
  }

  func testConcurrentPolicyCannotChangeLegacyBeforeAcquiringTheRecoveryOwner() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery(), gate = E3PolicyJoinGate(), second = E3PressCount()
    let first = Task {
      try await BackendArrivalE3PolicyAction.perform(true, recovery: recovery, legacy: .init(apply: {
        await gate.hold(); return true
      }))
    }
    await gate.started()
    await expectFailure {
      _ = try await BackendArrivalE3PolicyAction.perform(false, recovery: recovery, legacy: .init(apply: {
        second.value.withLock { $0 += 1 }; return true
      }))
    }
    equal(second.value.withLock { $0 }, 0)
    await gate.release()
    truth(try await first.value)
  }
}

/// Runtime-generated synthetic roots only. Assertions never render key bytes, envelopes or tokens.
final class ArrivalE3RecoveryTests: XCTestCase, @unchecked Sendable {
  func testFreshAccountBindingOpensSameRootWithPublicRecoveryMetadata() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    let saved = await f.store.read()
    let facts = try await f.service.context()
    truth(saved?.root == root)
    truth(saved?.recoveryPublicKey == facts.recoveryPublicKey)
    equal(saved?.recoveryWords, false)
    equal(saved?.acknowledged, true)
    equal(saved?.version.rawValue, String(facts.vaultVersion.value))
    let counts = await f.service.counts()
    equal(counts.releases, 1)
    equal(counts.acks, 1)
    equal(await f.store.writes, 1)
    await owner.stop()
  }

  func testMissingEscrowWaitsAndNextLifecycleAttemptRecoversWithoutReplacement() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(escrow: false)
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.store.writes, 0)
    equal(await f.service.counts().releases, 0)
    await f.service.configure(escrow: true)
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    equal(await f.store.writes, 1)
    await owner.stop()
  }

  func testLateRecoveryMetadataIsRefetchedRatherThanInvented() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(metadata: false)
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.store.writes, 0)
    equal(await f.service.counts().releases, 0)
    await f.service.configure(metadata: true)
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    await owner.stop()
  }

  func testApprovedSourceEscrowsExistingRootOnceWithoutSavingOrReleasing() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.configure(escrow: false)
    let recovery = await f.recovery()
    try await recovery.prepare()
    try await recovery.prepare()
    let root = try await recovery.rootKey(keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    let counts = await f.service.counts()
    equal(counts.escrows, 1)
    equal(counts.releases, 0)
    equal(await f.store.writes, 0)
  }

  func testStrictApprovedHolderKeepsItsOwnRootWithoutEscrow() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.configure(mode: "devicesOnly", escrow: false)
    let recovery = await f.recovery()
    try await recovery.prepare()
    let root = try await recovery.rootKey(keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    let counts = await f.service.counts()
    equal(counts.escrows, 0)
    equal(counts.releases, 0)
    equal(await f.store.writes, 0)
  }

  func testStrictFreshDeviceWaitsWithoutReleaseOrPolicyMutation() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(mode: "devicesOnly", escrow: false)
    let recovery = await f.recovery()
    await expectFailure { try await recovery.prepare() }
    let counts = await f.service.counts()
    equal(counts.releases, 0)
    equal(counts.policies, 0)
    equal(await f.store.reads, 0)
    equal(await f.store.writes, 0)
  }

  func testPolicyRaceRefetchesAndResignsFreshDeviceRelease() async throws {
    let f = try await E3Fixture.make()
    await f.service.setFault(.releasePolicyRace)
    let owner = try await f.account()
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    equal(await f.service.releaseVersions, [4, 5])
    equal(await f.store.writes, 1)
    await owner.stop()
  }

  func testCurrentRootIsAcknowledgedBeforeRetainedRootAndRemainsCurrent() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    let old = try await owner.rootKey(storageClass: .secrets, keyEpoch: 6)
    truth(await f.service.matchesRoot(old, epoch: 6))
    let saved = await f.store.read()
    truth(await f.service.matchesRoot(saved?.root, epoch: 7))
    equal(await f.service.releaseEpochs, [7, 6])
    equal(await f.store.writes, 1)
    equal(await f.store.archiveWrites, 1)
    await owner.stop()
  }

  func testInvalidEnvelopeNeverAcknowledgesOrSaves() async throws {
    for fault in [E3Service.Fault.envelopeTarget, .envelopeSignature, .envelopeTag, .envelopeRecovery] {
      let f = try await E3Fixture.make()
      await f.service.setFault(fault)
      let owner = try await f.account()
      await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
      equal(await f.service.counts().acks, 0)
      equal(await f.store.writes, 0)
      await owner.stop()
    }
  }

  func testInvalidAcknowledgementNeverSaves() async throws {
    let f = try await E3Fixture.make()
    await f.service.setFault(.ackApproval)
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.store.writes, 0)
    await owner.stop()
  }

  func testSignOutDuringReleasePreventsAcknowledgementAndSave() async throws {
    let f = try await E3Fixture.make()
    await f.service.onRelease { try await f.identity.clear() }
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.service.counts().acks, 0)
    equal(await f.store.writes, 0)
    await owner.stop()
  }

  func testCancellationDuringReleasePreventsAcknowledgementAndSave() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    await f.service.onRelease { await owner.stop() }
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.service.counts().acks, 0)
    equal(await f.store.writes, 0)
  }

  func testSameEpochDifferentRootIsNeverOverwritten() async throws {
    let f = try await E3Fixture.make()
    let facts = try await f.service.context()
    let other = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    await f.store.seed(.init(subject: facts.subject, deviceId: facts.target.deviceId, epoch: 7,
      version: CloudSequence(1), root: other, recoveryPublicKey: try XCTUnwrap(facts.recoveryPublicKey),
      acknowledged: true, recoveryWords: false))
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    truth(await f.store.read()?.root == other)
    equal(await f.store.writes, 0)
    await owner.stop()
  }

  func testOffCapabilityStopsBeforeProtectedStoreOrKeyCalls() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(enabled: false)
    let recovery = await f.recovery()
    await expectFailure { try await recovery.prepare() }
    equal(await f.store.reads, 0)
    equal(await f.store.writes, 0)
    equal(await f.service.counts().releases, 0)
    equal(await f.service.counts().escrows, 0)
  }

  func testBrainOpeningDoesNotNeedProtectedMetadata() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(metadata: false)
    let owner = try await f.account()
    let root = try await owner.rootKey(storageClass: .brain, keyEpoch: 3)
    truth(root == f.brain)
    equal(await f.service.counts().releases, 0)
    equal(await f.store.reads, 0)
    await owner.stop()
  }

  func testDeniedPolicyApprovalDoesNotReadRootOrChangeService() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery()
    await expectFailure { _ = try await recovery.setStrictPolicy(true, authorize: { _ in throw CloudFailure.gateClosed }) }
    equal(await f.service.counts().policies, 0)
    equal(await f.store.reads, 0)
    equal(await f.store.writes, 0)
  }

  func testStrictPolicyUsesSignedCASAndNoEscrow() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery()
    let presses = E3PressCount()
    let answer = try await recovery.setStrictPolicy(true, authorize: { strict in
      guard strict else { throw CloudFailure.invalidRequest }
      presses.value.withLock { $0 += 1 }
    })
    equal(answer.mode, "devicesOnly")
    falsehood(answer.escrowReady)
    equal(presses.value.withLock { $0 }, 1)
    truth(await f.service.lastPolicy?.escrow == nil)
    equal(await f.service.counts().policyCommits, 1)
    equal(await f.store.writes, 0)
  }

  func testStrictReturnAtomicallySendsTwoSignaturesWithSameExistingRoot() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.configure(mode: "devicesOnly", escrow: false)
    let recovery = await f.recovery()
    let answer = try await recovery.setStrictPolicy(false, authorize: { _ in })
    equal(answer.mode, "account")
    truth(answer.escrowReady)
    truth(await f.service.lastPolicy?.escrow != nil)
    let counts = await f.service.counts()
    equal(counts.policies, 1)
    equal(counts.escrows, 0)
    equal(counts.policyCommits, 1)
    equal(await f.store.writes, 0)
  }

  func testPolicyLostAcknowledgementReplaysIdenticalSignedBodyOnce() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.configure(mode: "devicesOnly", escrow: false)
    await f.service.setFault(.policyLostAck)
    let recovery = await f.recovery()
    await expectFailure { _ = try await recovery.setStrictPolicy(false, authorize: { _ in }) }
    _ = try await recovery.setStrictPolicy(false, authorize: { _ in })
    truth(await f.service.policyBodiesAreIdentical())
    equal(await f.service.counts().policies, 2)
    equal(await f.service.counts().policyCommits, 1)
    equal(await f.store.writes, 0)
  }

  func testPolicyRaceRefetchesThenResignsOnlyApprovedChoice() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.setFault(.policyRace)
    let recovery = await f.recovery()
    _ = try await recovery.setStrictPolicy(true, authorize: { _ in })
    equal(await f.service.policyVersions, [4, 5])
    equal(await f.service.counts().policyCommits, 1)
    equal(await f.store.writes, 0)
  }

  func testStrictPolicyWithoutSurvivingSpareIsRefusedByService() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    await f.service.configure(spare: false)
    let recovery = await f.recovery()
    await expectFailure { _ = try await recovery.setStrictPolicy(true, authorize: { _ in }) }
    equal(await f.service.counts().policyCommits, 0)
    equal(try await f.service.context().capabilities.mode, "account")
    equal(await f.store.writes, 0)
  }

  func testAccountChangeWhilePolicyApprovalSuspendsCancelsBeforeMutation() async throws {
    let f = try await E3Fixture.make()
    try await f.seedSource()
    let recovery = await f.recovery()
    await expectFailure {
      _ = try await recovery.setStrictPolicy(true, authorize: { _ in try await f.identity.clear() })
    }
    equal(await f.service.counts().policies, 0)
    equal(await f.store.reads, 0)
  }

  func testMalformedPolicyAnswersNeverReportSuccess() async throws {
    for fault in [E3Service.Fault.policyWrongMode, .policyWrongVersion, .policyWrongEscrow] {
      let f = try await E3Fixture.make()
      try await f.seedSource()
      await f.service.setFault(fault)
      let recovery = await f.recovery()
      await expectFailure { _ = try await recovery.setStrictPolicy(true, authorize: { _ in }) }
      equal(await f.store.writes, 0)
    }
  }

  func testTransportRejectsMismatchedNestedPolicyBeforeHTTP() async throws {
    let f = try await E3Fixture.make()
    let nested = ArrivalEscrowRequest(requestId: UUID().uuidString.lowercased(), epoch: 7,
      expectedPolicyVersion: try .init(3), wrappingKeyId: "synthetic-wrap",
      wrappedRoot: CloudSecretsCrypto.encode(E3Service.random(256)), rootFingerprint: String(repeating: "0", count: 64),
      signature: CloudSecretsCrypto.encode(E3Service.random(64)))
    let request = ArrivalPolicyRequest(requestId: UUID().uuidString.lowercased(), expectedPolicyVersion: try .init(4),
      mode: "account", signature: CloudSecretsCrypto.encode(E3Service.random(64)), escrow: nested)
    await expectFailure { _ = try await f.transport.policy(request) }
    equal(await f.service.counts().policies, 0)
  }

  func testTransportOffRefusesPolicyAndLeavesLocalStoreUntouched() async throws {
    let f = try await E3Fixture.make()
    // Escrow follows the service's own escrow switch, not the Arrival V2 switch: off = neither is offered.
    await f.service.configure(enabled: false)
    await f.service.setFault(.noEscrowConfig)
    _ = try await f.transport.capabilities()
    let request = ArrivalPolicyRequest(requestId: UUID().uuidString.lowercased(), expectedPolicyVersion: try .init(4),
      mode: "devicesOnly", signature: CloudSecretsCrypto.encode(E3Service.random(64)))
    await expectFailure { _ = try await f.transport.policy(request) }
    equal(await f.service.counts().policies, 0)
    equal(await f.store.reads, 0)
  }

  func testApprovedSourceWithMissingLocalRootNeverEscrowsOrWritesAReplacement() async throws {
    let f = try await E3Fixture.make()
    await f.service.configure(escrow: false, approved: true)
    let recovery = await f.recovery()
    await expectFailure { try await recovery.prepare() }
    equal(await f.service.counts().escrows, 0)
    equal(await f.store.writes, 0)
  }

  func testNullPublicRecoveryMetadataWaitsBeforeReleaseThenRecoversWhenItArrives() async throws {
    let f = try await E3Fixture.make()
    await f.service.setFault(.nullRecoveryKey)
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.service.counts().releases, 0)
    equal(await f.store.writes, 0)
    await f.service.setFault(.none)
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    await owner.stop()
  }

  func testConcurrentFreshRootRequestsShareOneReleaseAndAcknowledgement() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    async let first = owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    async let second = owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    let roots = try await (first, second)
    truth(roots.0 == roots.1)
    truth(await f.service.matchesRoot(roots.0, epoch: 7))
    equal(await f.service.counts().releases, 1)
    equal(await f.service.counts().acks, 1)
    equal(await f.store.writes, 1)
    await owner.stop()
  }

  func testInvalidEpochDoesNotStartAReleaseOrReadProtectedStore() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 0) }
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 8) }
    equal(await f.service.counts().releases, 0)
    equal(await f.store.reads, 0)
    await owner.stop()
  }

  func testStoppedAccountCannotReuseOpenedProtectedRoot() async throws {
    let f = try await E3Fixture.make()
    let owner = try await f.account()
    _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    await owner.stop()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.store.writes, 1)
    equal(await f.service.counts().releases, 1)
  }

  func testExistingApprovedHolderStillOpensWhenEscrowMetadataIsAbsent() async throws {
    for mode in ["account", "devicesOnly"] {
      let f = try await E3Fixture.make()
      try await f.seedSource()
      await f.service.configure(mode: mode, escrow: false, metadata: false)
      let owner = try await f.account()
      let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
      truth(await f.service.matchesRoot(root, epoch: 7))
      equal(await f.service.counts().releases, 0)
      equal(await f.service.counts().escrows, 0)
      equal(await f.store.writes, 0)
      await owner.stop()
    }
  }

  func testLateServiceKeyConfigurationWaitsThenRefetchesOnRetry() async throws {
    let f = try await E3Fixture.make()
    await f.service.setFault(.noServiceConfig)
    let owner = try await f.account()
    await expectFailure { _ = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7) }
    equal(await f.service.counts().releases, 0)
    equal(await f.store.writes, 0)
    await f.service.setFault(.none)
    let root = try await owner.rootKey(storageClass: .secrets, keyEpoch: 7)
    truth(await f.service.matchesRoot(root, epoch: 7))
    await owner.stop()
  }

  private func equal<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(actual, expected, file: file, line: line)
  }
  private func truth(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(value, file: file, line: line)
  }
  private func falsehood(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(value, file: file, line: line)
  }
  private func expectFailure(_ operation: () async throws -> Void) async {
    do { try await operation(); XCTFail("Expected a safe wait or refusal") }
    catch { /* No outside error or cryptographic value is rendered by a test failure. */ }
  }
}

private final class E3SavedIdentity: Sendable {
  let value = Mutex<String?>(nil)
}
private final class E3PressCount: Sendable {
  let value = Mutex(0)
}

private actor E3Store: CloudSecretsLocalKeyPort {
  private var current: CloudSecretsLocalKey?
  private var history: [Int: CloudSecretsLocalKey] = [:]
  private(set) var reads = 0
  private(set) var writes = 0
  private(set) var archiveWrites = 0
  func seed(_ key: CloudSecretsLocalKey) { current = key }
  func read() -> CloudSecretsLocalKey? { reads += 1; return current }
  func saveVerified(_ key: CloudSecretsLocalKey) { writes += 1; current = key }
  func archive(_ key: CloudSecretsLocalKey) { archiveWrites += 1; history[key.epoch] = key }
  func archived(epoch: Int) -> CloudSecretsLocalKey? { history[epoch] }
  func seenCloudEpoch() -> Int? { current?.epoch }
  func saveSeenCloudEpoch(_ epoch: Int) {}
}

private struct E3Fixture: Sendable {
  let identity: BackendCloudAccountIdentity
  let service: E3Service
  let transport: CloudArrivalTransport
  let store: E3Store
  let subject: CloudSubject
  let device: CloudDeviceRegistration
  let sessionId: String
  let brain: Data

  static func make() async throws -> Self {
    let origin = try XCTUnwrap(URL(string: "https://e3.test/v1"))
    let issuer = "https://issuer.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: origin, issuer: issuer,
      websiteStartURL: XCTUnwrap(URL(string: "https://site.test/start")),
      storeAuthURL: XCTUnwrap(URL(string: issuer)), publishableKey: "synthetic-public",
      deviceLabel: "Synthetic computer", appVersion: "synthetic", environment: .fixture)
    let saved = E3SavedIdentity()
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { saved.value.withLock { $0 } }, write: { value in saved.value.withLock { $0 = value } },
        remove: { saved.value.withLock { $0 = nil } }), http: E3NoAccountHTTP())
    let sub = UUID().uuidString.lowercased(), sessionId = UUID().uuidString.lowercased()
    let now = Int64(Date().timeIntervalSince1970)
    let claims = CloudValue(.object([.init("iss", .string(issuer)), .init("sub", .string(sub)),
      .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
      .init("iat", .number(Double(now))), .init("exp", .number(Double(now + 3600))),
      .init("session_id", .string(sessionId))]))
    let token = "synthetic." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".synthetic"
    let session = CloudAuthSession(accessToken: token, refreshToken: UUID().uuidString,
      expiresAt: (now + 3600) * 1000, user: .init(id: sub, displayName: "Synthetic person"), capabilities: .closed)
    try await identity.install(session)
    let device = try await identity.deviceRegistration()
    let subject = CloudSubject(issuer: issuer, sub: sub)
    let service = E3Service(subject: subject, device: device, sessionId: sessionId)
    let transport = try CloudArrivalTransport(endpoint: .init(base: origin, environment: .test,
      objectHosts: ["e3.test"]), subject: subject, auth: identity, http: service,
      discoverFromService: true, expectedDeviceId: device.deviceId)
    _ = try await transport.capabilities()
    return .init(identity: identity, service: service, transport: transport, store: E3Store(), subject: subject,
      device: device, sessionId: sessionId, brain: E3Service.random(32))
  }

  func account() async throws -> BackendArrivalComposition.AccountUnlock {
    let caps = try await service.capabilities()
    return BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: sessionId, capabilities: caps, transport: transport, brain: { _ in brain }, local: store,
      approved: { await service.approved })
  }

  func seedSource() async throws {
    await service.configure(approved: true)
    let facts = try await service.context()
    let root = try await service.root(epoch: 7)
    await store.seed(.init(subject: subject, deviceId: device.deviceId, epoch: 7,
      version: CloudSequence(UInt64(facts.vaultVersion.value)), root: root,
      recoveryPublicKey: try XCTUnwrap(facts.recoveryPublicKey), acknowledged: true, recoveryWords: false))
  }

  func recovery() async -> BackendArrivalE3Recovery {
    let cache = E3ContextCache(fixture: self)
    let ordinary = ArrivalUnlockStorePort(read: { _, _, _ in brain }, save: { _, _, _ in throw CloudFailure.invalidRequest })
    let unlock = BackendArrivalUnlock(context: { try await cache.snapshot() }, service: .init(
      escrow: { try await transport.escrow($0) }, release: { request in
        do { return try await transport.release(request) }
        catch {
          if case ArrivalFailure.remote(_, let detail) = error, detail.code == "policy_changed" { try await cache.refresh() }
          throw error
        }
      }, ack: { request in
        let answer = try await transport.ack(request)
        try await cache.refresh()
        return answer
      }), keys: identity, store: BackendArrivalUnlock.protectedStores(secrets: store, brain: ordinary),
      wrapper: service)
    return BackendArrivalE3Recovery(context: { try await cache.snapshot() }, refresh: { try await cache.refresh() },
      local: store, unlock: unlock, keys: identity, policy: { try await transport.policy($0) }, wrapper: service)
  }
}

private struct E3NoAccountHTTP: BackendCloudAccountHTTP {
  func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
    throw CloudFailure.unavailable
  }
}

/// Mirrors production's authenticated snapshot/refetch boundary; service writes do not silently
/// mutate a previously captured client context in the middle of a release or policy call.
private actor E3ContextCache {
  let fixture: E3Fixture
  var capabilities: ArrivalCapabilities?
  var approved = false
  init(fixture: E3Fixture) { self.fixture = fixture }
  func snapshot() async throws -> ArrivalUnlockContext {
    let session = try await fixture.identity.credentials()
    guard session.user.id == fixture.subject.sub,
      try BackendArrivalComposition.sessionId(session) == fixture.sessionId else { throw ArrivalUnlockFailure.staleContext }
    if capabilities == nil {
      capabilities = try await fixture.service.capabilities()
      approved = await fixture.service.approved
    }
    guard let capabilities else { throw ArrivalUnlockFailure.staleContext }
    return try .init(subject: fixture.subject, sessionId: fixture.sessionId, target: fixture.device,
      authenticatedCapabilities: capabilities, active: true, approvedSource: approved,
      switches: .init(arrivalV2: true, arrivalEscrow: true))
  }
  func refresh() async throws {
    guard case .available(let answer) = try await fixture.transport.capabilities() else { throw ArrivalFailure.featureDisabled }
    capabilities = answer
    approved = await fixture.service.approved
  }
}

/// No sockets, keychain, provider config or live account. Independent service-envelope sealing
/// exercises the actual transport, identity signer, unlock verifier and protected-store adapter.
private actor E3Service: ArrivalHTTPPort, ArrivalEscrowWrappingPort {
  enum Fault: Equatable, Sendable {
    case none, releasePolicyRace, envelopeTarget, envelopeSignature, envelopeTag, envelopeRecovery
    case noServiceConfig, noEscrowConfig, nullRecoveryKey, ackApproval, policyLostAck, policyRace, policyWrongMode, policyWrongVersion, policyWrongEscrow
  }
  struct Counts: Sendable {
    var releases = 0, acks = 0, escrows = 0, policies = 0, policyCommits = 0
  }
  let subject: CloudSubject
  let device: CloudDeviceRegistration
  let sessionId: String
  private let signer = P256.Signing.PrivateKey()
  private let recovery = Curve25519.Signing.PrivateKey()
  private let roots = [7: E3Service.random(32), 6: E3Service.random(32)]
  private var mode = "account"
  private var escrow = true
  private var metadata = true
  private var enabled = true
  private var spare = true
  private(set) var approved = false
  private var policyVersion: Int64 = 4
  private var vaultVersion: Int64 = 8
  private var fault: Fault = .none
  private var stats = Counts()
  private var released: [String: (epoch: Int, canary: Data)] = [:]
  private var wrapped: [String: Data] = [:]
  private var receipts: [String: (Data, ArrivalPolicyAnswer)] = [:]
  private var policyBodies: [Data] = []
  private var releaseHook: (@Sendable () async throws -> Void)?
  private(set) var lastPolicy: ArrivalPolicyRequest?
  private(set) var releaseVersions: [Int64] = []
  private(set) var releaseEpochs: [Int] = []
  private(set) var policyVersions: [Int64] = []

  init(subject: CloudSubject, device: CloudDeviceRegistration, sessionId: String) {
    self.subject = subject; self.device = device; self.sessionId = sessionId
  }
  static func random(_ count: Int) -> Data {
    var generator = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
  }
  func counts() -> Counts { stats }
  func setFault(_ value: Fault) { fault = value }
  func onRelease(_ hook: @escaping @Sendable () async throws -> Void) { releaseHook = hook }
  func configure(mode: String? = nil, escrow: Bool? = nil, metadata: Bool? = nil,
    enabled: Bool? = nil, approved: Bool? = nil, spare: Bool? = nil) {
    if let mode { self.mode = mode }; if let escrow { self.escrow = escrow }
    if let metadata { self.metadata = metadata }; if let enabled { self.enabled = enabled }
    if let approved { self.approved = approved }; if let spare { self.spare = spare }
  }
  func root(epoch: Int) throws -> Data {
    guard let value = roots[epoch] else { throw ArrivalUnlockFailure.missingRoot }
    return value
  }
  func matchesRoot(_ value: Data?, epoch: Int) -> Bool { value != nil && value == roots[epoch] }
  func policyBodiesAreIdentical() -> Bool { policyBodies.count == 2 && policyBodies[0] == policyBodies[1] }
  func context() throws -> ArrivalUnlockContext {
    try .init(subject: subject, sessionId: sessionId, target: device, authenticatedCapabilities: capabilities(),
      active: true, approvedSource: approved, switches: .init(arrivalV2: true, arrivalEscrow: true))
  }
  func capabilities(id: String = UUID().uuidString.lowercased()) throws -> ArrivalCapabilities {
    .init(requestId: id, protocolName: CloudArrivalWire.protocolName, enabled: enabled, storageEntitled: true,
      formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat], maxPartBytes: try .init(67_108_864),
      maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
      controlBodyBytes: 4_194_304, storageLimitBytes: try .init(100_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: mode, epoch: 7, brainEpoch: 3, escrowReady: escrow && fault != .noEscrowConfig,
        wrappingKeyId: fault == .noEscrowConfig ? nil : "synthetic-wrap", wrappingPublicKeySpki: fault == .noEscrowConfig ? nil : CloudSecretsCrypto.encode(Data([1])),
        serviceSigningKeyId: fault == .noServiceConfig || fault == .noEscrowConfig ? nil : "synthetic-service",
        serviceSigningPublicJwk: try (fault == .noEscrowConfig ? nil : CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)),
        policyVersion: try .init(policyVersion), recovery: metadata ? .init(vaultVersion: try .init(vaultVersion),
          recoveryVersion: try .init(3), recoveryPublicJwk: fault == .nullRecoveryKey ? nil : .init(kty: "OKP", crv: "Ed25519",
            x: CloudSecretsCrypto.encode(recovery.publicKey.rawRepresentation)), recoveryWords: false) : nil))
  }
  func wrap(_ plaintext: Data, publicKeySpki: Data) throws -> Data {
    let ticket = Self.random(256)
    wrapped[CloudSecretsCrypto.encode(ticket)] = plaintext
    return ticket
  }
  private func verify<T: Encodable>(_ body: T, signature: String, operation: String) throws {
    try CloudSecretsCrypto.verify(signature, bytes: CloudArrivalUnlock.message(body, operation: operation, sub: subject.sub), key: device.signPublicJwk)
  }
  private func failure(_ code: String, _ id: String, status: Int = 409) -> ArrivalFailure {
    .remote(status: status, detail: .init(code: code, retryable: false, requestId: id))
  }
  private func response<T: Encodable>(_ body: T) throws -> ArrivalHTTPResponse {
    .init(status: 200, body: try CloudArrivalWire.encode(body))
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
    guard let url = request.url, url.host == "e3.test", let method = request.httpMethod,
      let id = request.value(forHTTPHeaderField: "X-TD-Request"),
      let time = request.value(forHTTPHeaderField: "X-TD-Time"),
      let signature = request.value(forHTTPHeaderField: "X-TD-Signature"),
      request.value(forHTTPHeaderField: "X-TD-Device") == device.deviceId,
      request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true
    else { throw CloudFailure.invalidRequest }
    let body = request.httpBody ?? Data()
    try CloudSecretsCrypto.verify(signature, bytes: Data("TD-CLOUD-1\n\(method)\n\(url.path)\n\(time)\n\(id)\n\(CloudSecretsCrypto.hash(body))".utf8), key: device.signPublicJwk)
    do {
      switch url.path {
      case "/v1/arrival/capabilities": return try response(capabilities(id: id))
      case "/v1/arrival/keys/release": return try await release(CloudArrivalWire.decode(ArrivalReleaseRequest.self, from: body))
      case "/v1/arrival/keys/ack": return try response(ack(CloudArrivalWire.decode(ArrivalAckRequest.self, from: body)))
      case "/v1/arrival/keys/escrow": return try response(escrowRequest(CloudArrivalWire.decode(ArrivalEscrowRequest.self, from: body)))
      case "/v1/arrival/keys/policy": return try response(setPolicy(CloudArrivalWire.decode(ArrivalPolicyRequest.self, from: body), body: body))
      default: throw CloudFailure.invalidRequest
      }
    } catch ArrivalFailure.remote(let status, let detail) {
      return .init(status: status, body: try CloudArrivalWire.encode(CloudValue(.object([
        .init("error", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(detail)))]))))
    }
  }

  private func release(_ request: ArrivalReleaseRequest) async throws -> ArrivalHTTPResponse {
    stats.releases += 1; releaseVersions.append(request.expectedPolicyVersion.value); releaseEpochs.append(request.epoch)
    try verify(request, signature: request.signature, operation: "release")
    if fault == .releasePolicyRace { fault = .none; policyVersion += 1; throw failure("policy_changed", request.requestId) }
    guard request.expectedPolicyVersion.value == policyVersion else { throw failure("policy_changed", request.requestId) }
    guard mode == "account", escrow else { throw failure("escrow_missing", request.requestId) }
    guard request.epoch == 7 || approved else { throw failure("device_approval_required", request.requestId, status: 403) }
    let releaseId = UUID().uuidString.lowercased(), canary = Self.random(32)
    let envelope = try seal(request, canary: canary)
    released[releaseId] = (request.epoch, canary)
    if let releaseHook { self.releaseHook = nil; try await releaseHook() }
    return try response(ArrivalReleaseAnswer(requestId: request.requestId, releaseId: releaseId,
      epoch: request.epoch, policyVersion: try .init(policyVersion), envelope: envelope))
  }
  private func ack(_ request: ArrivalAckRequest) throws -> ArrivalAckAnswer {
    stats.acks += 1
    try verify(request, signature: request.signature, operation: "ack")
    guard let release = released[request.releaseId], release.epoch == request.epoch,
      try CloudSecretsCrypto.decode(request.canary, count: 32) == release.canary else { throw ArrivalFailure.invalidWire }
    if request.epoch == 7 { approved = true; vaultVersion += 1 }
    return .init(requestId: request.requestId, opened: true, approved: fault != .ackApproval && request.epoch == 7,
      storageClass: request.storageClass, epoch: request.epoch, policyVersion: try .init(policyVersion))
  }
  private func checkEscrow(_ request: ArrivalEscrowRequest) throws {
    try verify(request, signature: request.signature, operation: "escrow")
    guard request.expectedPolicyVersion.value == policyVersion, request.epoch == 7,
      let plaintext = wrapped[request.wrappedRoot] else { throw ArrivalFailure.invalidWire }
    let value = try NativeRPCValue.parseJSON(plaintext)
    guard value["sub"].string == subject.sub, value["epoch"].number == 7,
      let encoded = value["rootKey"].string, try CloudSecretsCrypto.decode(encoded, count: 32) == root(epoch: 7),
      request.rootFingerprint == CloudSecretsCrypto.hash(Data("TD-ARRIVAL-KEY-2\n\(subject.sub)7".utf8) + (try root(epoch: 7)))
    else { throw ArrivalFailure.checksumMismatch }
  }
  private func escrowRequest(_ request: ArrivalEscrowRequest) throws -> ArrivalEscrowAnswer {
    stats.escrows += 1
    try checkEscrow(request)
    guard approved, mode == "account" else { throw failure("device_approval_required", request.requestId, status: 403) }
    escrow = true
    return .init(requestId: request.requestId, epoch: 7, policyVersion: try .init(policyVersion), escrowReady: true)
  }
  private func setPolicy(_ request: ArrivalPolicyRequest, body: Data) throws -> ArrivalPolicyAnswer {
    stats.policies += 1; policyBodies.append(body); policyVersions.append(request.expectedPolicyVersion.value)
    try verify(request, signature: request.signature, operation: "policy")
    lastPolicy = request
    guard approved else { throw failure("device_approval_required", request.requestId, status: 403) }
    if let old = receipts[request.requestId] {
      guard old.0 == body, old.1.policyVersion.value == policyVersion, old.1.mode == mode else { throw failure("policy_changed", request.requestId) }
      return old.1
    }
    if fault == .policyRace { fault = .none; policyVersion += 1; throw failure("policy_changed", request.requestId) }
    guard request.expectedPolicyVersion.value == policyVersion else { throw failure("policy_changed", request.requestId) }
    if request.mode == "devicesOnly" {
      guard spare, request.escrow == nil else { throw failure("device_approval_required", request.requestId, status: 403) }
    } else {
      guard let nested = request.escrow else { throw failure("escrow_missing", request.requestId) }
      try checkEscrow(nested)
    }
    mode = request.mode; escrow = mode == "account"; policyVersion += 1; stats.policyCommits += 1
    let answer = ArrivalPolicyAnswer(requestId: request.requestId, policyVersion: try .init(policyVersion),
      mode: fault == .policyWrongMode ? "account" : mode, escrowReady: fault == .policyWrongEscrow ? true : escrow)
    if fault == .policyWrongVersion {
      return .init(requestId: request.requestId, policyVersion: .zero, mode: mode, escrowReady: escrow)
    }
    receipts[request.requestId] = (body, answer)
    if fault == .policyLostAck { fault = .none; throw URLError(.networkConnectionLost) }
    return answer
  }

  private func seal(_ request: ArrivalReleaseRequest, canary: Data) throws -> ArrivalKeyEnvelope {
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let peer = try P256.KeyAgreement.PublicKey(x963Representation: CloudSecretsCrypto.x963(device.wrapPublicJwk))
    var shared = try ephemeral.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
    defer { shared.resetBytes(in: 0..<shared.count) }
    let salt = Self.random(32), nonce = Self.random(12)
    var derived = CloudSecretsCrypto.derive(shared, salt: salt,
      info: "TD-ARRIVAL-SERVICE-KEY-2\n\(subject.sub)\n\(device.deviceId)\nsecrets\n\(request.epoch)")
    defer { derived.resetBytes(in: 0..<derived.count) }
    var header: [String: NativeRPCValue] = ["v": .number(2), "issuer": .string("serviceEscrow"),
      "serviceKeyId": .string("synthetic-service"), "sub": .string(subject.sub),
      "targetDeviceId": .string(fault == .envelopeTarget ? UUID().uuidString.lowercased() : device.deviceId),
      "targetKeyHash": .string(request.targetKeyHash), "storageClass": .string("secrets"),
      "epoch": .number(Double(request.epoch)), "vaultVersion": .string(String(vaultVersion)),
      "salt": .string(CloudSecretsCrypto.encode(salt)), "nonce": .string(CloudSecretsCrypto.encode(nonce)),
      "canaryHash": .string(CloudSecretsCrypto.hash(canary)),
      "expiresAt": .number(Double(Int64(Date().timeIntervalSince1970 * 1000) + 299_000))]
    header["ephemeralPublicJwk"] = try NativeRPCValue.parseJSON(CloudWire.canonical(CloudSecretsCrypto.publicJWK(ephemeral.publicKey.x963Representation)))
    let aad = try CloudSyncCanonical.encode(CloudValue(.object(header.map { .init($0.key, $0.value) })))
    let payload = CloudSecretsUnwrapped(epoch: request.epoch, rootKey: CloudSecretsCrypto.encode(try root(epoch: request.epoch)),
      recoveryVersion: CloudSequence(fault == .envelopeRecovery ? 99 : 3), canary: CloudSecretsCrypto.encode(canary))
    var plaintext = try CloudSyncCanonical.encode(payload)
    defer { plaintext.resetBytes(in: 0..<plaintext.count) }
    let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: derived), nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
    let signature = try signer.signature(for: aad + sealed.ciphertext + sealed.tag).rawRepresentation
    header["ciphertext"] = .string(CloudSecretsCrypto.encode(sealed.ciphertext))
    header["tag"] = .string(CloudSecretsCrypto.encode(fault == .envelopeTag ? Self.random(16) : sealed.tag))
    header["signature"] = .string(CloudSecretsCrypto.encode(fault == .envelopeSignature ? Self.random(64) : signature))
    return try CloudArrivalWire.decode(ArrivalKeyEnvelope.self,
      from: CloudSyncCanonical.encode(CloudValue(.object(header.map { .init($0.key, $0.value) }))))
  }
}
