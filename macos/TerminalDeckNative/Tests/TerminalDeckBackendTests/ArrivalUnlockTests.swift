import XCTest
import CryptoKit
import Security
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class ArrivalUnlockTests: XCTestCase, @unchecked Sendable {
  func testAllOtherDevicesOfflineOpensBothExistingRootsWithoutWordsOrQuestion() async throws {
    let fixture = try UnlockFixture()
    let unlock = await fixture.coordinator()
    try await unlock.signIn()
    let brain = try await unlock.rootKey(storageClass: .brain, keyEpoch: 3)
    let secrets = try await unlock.rootKey(storageClass: .secrets, keyEpoch: 7)
    XCTAssertTrue(brain == UnlockFixture.brainRoot)
    XCTAssertTrue(secrets == UnlockFixture.secretsRoot)
    let stats = await fixture.stats()
    XCTAssertEqual(stats.releases, 2)
    XCTAssertEqual(stats.acks, 2)
    XCTAssertEqual(stats.saves, 2)
    // No recovery, peer, UI or Keychain adapter is constructed by this fixture.
  }

  func testMissingEscrowNeverCreatesReplacementRoot() async throws {
    let fixture = try UnlockFixture()
    await fixture.configure(escrowReady: false)
    let unlock = await fixture.coordinator()
    do { try await unlock.signIn(storageClasses: [.secrets])
      XCTFail("Expected escrow wait") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .waitingForEscrow) }
    let stats = await fixture.stats()
    XCTAssertEqual(stats.releases, 0)
    XCTAssertEqual(stats.saves, 0)
  }

  func testStrictModeWaitsWithoutReleaseOrKeyRead() async throws {
    let fixture = try UnlockFixture()
    await fixture.configure(mode: "devicesOnly")
    let unlock = await fixture.coordinator()
    do { try await unlock.signIn(storageClasses: [.secrets])
      XCTFail("Expected device wait") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .waitingForDevice) }
    let stats = await fixture.stats()
    XCTAssertEqual(stats.releases, 0)
    XCTAssertEqual(stats.reads, 0)
  }

  func testWrongTargetSignatureEpochClassAndServiceKeyRejected() async throws {
    for mutation in ["targetDeviceId", "targetKeyHash", "signature", "epoch", "storageClass", "sub", "serviceKeyId", "vaultVersion", "expired", "canaryHash", "recoveryVersion", "tag"] {
      let fixture = try UnlockFixture()
      await fixture.setMutation(mutation)
      let unlock = await fixture.coordinator()
      do { try await unlock.signIn(storageClasses: [.secrets])
        XCTFail("Accepted invalid envelope: \(mutation)") }
      catch {}
      let stats = await fixture.stats()
      XCTAssertEqual(stats.acks, 0, mutation)
      XCTAssertEqual(stats.saves, 0, mutation)
    }
  }

  func testBrainAcknowledgementNeverGrantsSecretsApproval() async throws {
    let fixture = try UnlockFixture()
    let unlock = await fixture.coordinator()
    try await unlock.signIn(storageClasses: [.brain])
    do { _ = try await unlock.rootKey(storageClass: .secrets, keyEpoch: 7)
      XCTFail("Secrets must stay locked") }
    catch { XCTAssertTrue(error as? CloudFailure == .secretsLocked) }
    await fixture.setBadAck(true)
    do { try await unlock.signIn(storageClasses: [.brain])
      XCTFail("Brain must not grant approval") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .invalidAcknowledgement) }
  }

  func testWrongAckClassEpochPolicyAndApprovalNeverSave() async throws {
    for mutation in ["class", "epoch", "policy", "approval"] {
      let fixture = try UnlockFixture()
      await fixture.setAckMutation(mutation)
      let unlock = await fixture.coordinator()
      do { try await unlock.signIn(storageClasses: [.secrets])
        XCTFail("Invalid ack accepted") }
      catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .invalidAcknowledgement) }
      let stats = await fixture.stats()
      XCTAssertEqual(stats.saves, 0)
    }
  }

  func testSignOutDuringReleaseCancelsWithoutAckOrSave() async throws {
    let fixture = try UnlockFixture()
    await fixture.setRevokeOnRelease(true)
    let unlock = await fixture.coordinator()
    do { try await unlock.signIn(storageClasses: [.secrets])
      XCTFail("Signed out release accepted") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .staleContext) }
    let stats = await fixture.stats()
    XCTAssertEqual(stats.acks, 0)
    XCTAssertEqual(stats.saves, 0)
  }

  func testPolicyAndRecoveryChangesDuringAckRejectLocalSave() async throws {
    for change in ["policy", "epoch", "recovery"] {
      let fixture = try UnlockFixture()
      await fixture.setChangeOnAck(change)
      let unlock = await fixture.coordinator()
      do { try await unlock.signIn(storageClasses: [.secrets])
        XCTFail("Stale context accepted") }
      catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .staleContext) }
      let stats = await fixture.stats()
      XCTAssertEqual(stats.saves, 0)
    }
  }

  func testSignOutInvalidatesOpenedRootAndLeavesStoredDataAlone() async throws {
    let fixture = try UnlockFixture()
    let unlock = await fixture.coordinator()
    try await unlock.signIn()
    await unlock.signOut()
    do { _ = try await unlock.rootKey(storageClass: .brain, keyEpoch: 3)
      XCTFail("Signed out root returned") }
    catch { XCTAssertTrue(error as? CloudFailure == .secretsLocked) }
    let stats = await fixture.stats()
    XCTAssertEqual(stats.saves, 2)
  }

  func testSourceEscrowsSameCurrentRootWithBoundSignature() async throws {
    let fixture = try UnlockFixture()
    await fixture.seedSource()
    let unlock = await fixture.coordinator()
    try await unlock.escrow()
    let stats = await fixture.stats()
    XCTAssertEqual(stats.escrows, 1)
    XCTAssertEqual(stats.saves, 0)
  }

  func testSourceMissingRootAndStrictModeNeverWrapOrCreate() async throws {
    let fixture = try UnlockFixture()
    await fixture.allowSource()
    let unlock = await fixture.coordinator()
    do { try await unlock.escrow()
      XCTFail("Missing root escrowed") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .missingRoot) }
    await fixture.seedSource()
    await fixture.configure(mode: "devicesOnly")
    do { try await unlock.escrow()
      XCTFail("Strict root escrowed") }
    catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .waitingForDevice) }
    let stats = await fixture.stats()
    XCTAssertEqual(stats.escrows, 0)
  }

  func testProtectedSecretsStorePreservesOldEpochAndRecoveryMetadata() async throws {
    let fixture = try UnlockFixture()
    let context = try await fixture.snapshot()
    let memory = UnlockProtectedMemory()
    let protected = BackendCloudSecretsProtectedStore(subject: context.subject, deviceId: context.target.deviceId,
      read: { await memory.read() }, write: { await memory.write($0) },
      archiveWrite: { await memory.archive($0, $1) }, archiveRead: { await memory.archived($0) })
    let old = CloudSecretsLocalKey(subject: context.subject, deviceId: context.target.deviceId, epoch: 6,
      version: CloudSequence(1), root: Data(repeating: 91, count: 32), recoveryPublicKey: try XCTUnwrap(context.recoveryPublicKey),
      acknowledged: true, recoveryWords: true)
    try await protected.saveVerified(old)
    let port = BackendArrivalUnlock.protectedStores(secrets: protected, brain: await fixture.storePort())
    try await port.save(.secrets, UnlockFixture.secretsRoot, context)
    let archived = try await protected.archived(epoch: 6)
    let saved = try await protected.read()
    XCTAssertTrue(archived?.root == old.root)
    let retained = try await port.read(.secrets, 6, context)
    XCTAssertTrue(retained == old.root)
    XCTAssertTrue(saved?.root == UnlockFixture.secretsRoot)
    XCTAssertEqual(saved?.recoveryWords, true)
    XCTAssertEqual(saved?.acknowledged, true)
    do { try await port.save(.secrets, Data(repeating: 92, count: 32), context)
      XCTFail("Same epoch replaced") }
    catch { XCTAssertTrue(error as? CloudFailure == .versionChanged) }
  }

  func testBrainNeedsNoSecretsRecoveryMetadataAndProtectedSecretsNeverInventsIt() async throws {
    let fixture = try UnlockFixture()
    await fixture.omitRecoveryMetadata()
    let unlock = await fixture.coordinator()
    try await unlock.signIn(storageClasses: [.brain])
    let root = try await unlock.rootKey(storageClass: .brain, keyEpoch: 3)
    XCTAssertTrue(root == UnlockFixture.brainRoot)
    let context = try await fixture.snapshot()
    let memory = UnlockProtectedMemory()
    let protected = BackendCloudSecretsProtectedStore(subject: context.subject, deviceId: context.target.deviceId,
      read: { await memory.read() }, write: { await memory.write($0) })
    let port = BackendArrivalUnlock.protectedStores(secrets: protected, brain: await fixture.storePort())
    do {
      try await port.save(.secrets, UnlockFixture.secretsRoot, context)
      XCTFail("Missing recovery metadata must not be invented")
    } catch { XCTAssertTrue(error as? ArrivalUnlockFailure == .missingRecoveryMetadata) }
    let saved = await memory.read()
    XCTAssertTrue(saved == nil)
  }

  func testNativeRSAWrapperUsesSPKIAndOAEP256WithoutKeychain() async throws {
    let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048]
    guard let privateKey = SecKeyCreateRandomKey(attrs as CFDictionary, nil),
      let publicKey = SecKeyCopyPublicKey(privateKey), let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?
    else { return XCTFail("Ephemeral RSA unavailable") }
    func der(_ tag: UInt8, _ bytes: Data) -> Data {
      var length = bytes.count
      var encoded: [UInt8] = []
      repeat { encoded.insert(UInt8(length & 255), at: 0)
        length >>= 8 } while length > 0
      return Data([tag]) + (bytes.count < 128 ? Data([UInt8(bytes.count)]) : Data([0x80 | UInt8(encoded.count)] + encoded)) + bytes
    }
    let algorithm = Data([0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00])
    let spki = der(0x30, algorithm + der(0x03, Data([0]) + raw))
    let plain = Data(repeating: 93, count: 140)
    let sealed = try await ArrivalRSAEscrowWrapper().wrap(plain, publicKeySpki: spki)
    let opened = SecKeyCreateDecryptedData(privateKey, .rsaEncryptionOAEPSHA256, sealed as CFData, nil) as Data?
    XCTAssertTrue(opened == plain)
  }
}

private actor UnlockProtectedMemory {
  var value: Data?
  var archives: [Int: Data] = [:]
  func read() -> Data? { value }
  func write(_ data: Data) { value = data }
  func archive(_ epoch: Int, _ data: Data) { archives[epoch] = data }
  func archived(_ epoch: Int) -> Data? { archives[epoch] }
}

private actor UnlockFixture: CloudDeviceKeyPort, ArrivalEscrowWrappingPort {
  static let brainRoot = Data(repeating: 31, count: 32)
  static let secretsRoot = Data(repeating: 71, count: 32)
  let sub = "11111111-1111-4111-8111-111111111111"
  let device = "22222222-2222-4222-8222-222222222222"
  let signKey = P256.Signing.PrivateKey()
  let wrapKey = P256.KeyAgreement.PrivateKey()
  let serviceKey = P256.Signing.PrivateKey()
  let recoveryKey = Curve25519.Signing.PrivateKey()
  let now: Int64 = 1_800_000_000_000
  var mode = "account"
  var escrowReady = true
  var active = true
  var approvedSource = false
  var policy: Int64 = 2
  var vault: Int64 = 5
  var epoch = 7
  var recovery = CloudSequence(4)
  var includeRecoveryMetadata = true
  var mutation = ""
  var ackMutation = ""
  var badAck = false
  var revokeOnRelease = false
  var changeOnAck = ""
  var roots: [String: Data] = [:]
  var policyRaceOnce = false
  var releases = 0
  var acks = 0
  var saves = 0
  var reads = 0
  var escrows = 0
  var escrowPlain: Data?
  init() throws {}
  func configure(mode: String? = nil, escrowReady: Bool? = nil) {
    if let mode { self.mode = mode }
    if let escrowReady { self.escrowReady = escrowReady }
  }
  func omitRecoveryMetadata() { includeRecoveryMetadata = false }
  func racePolicyOnce() { policyRaceOnce = true }
  func setMutation(_ value: String) { mutation = value }
  func setAckMutation(_ value: String) { ackMutation = value }
  func setBadAck(_ value: Bool) { badAck = value }
  func setRevokeOnRelease(_ value: Bool) { revokeOnRelease = value }
  func setChangeOnAck(_ value: String) { changeOnAck = value }
  func allowSource() { approvedSource = true }
  func seedSource() {
    approvedSource = true
    roots["secrets:7"] = Self.secretsRoot
  }
  func stats() -> (releases: Int, acks: Int, saves: Int, reads: Int, escrows: Int) { (releases, acks, saves, reads, escrows) }
  func snapshot() throws -> ArrivalUnlockContext {
    .init(subject: .init(issuer: "https://cloud.invalid", sub: sub), sessionId: "synthetic-session",
      target: .init(deviceId: device, label: "Scratch", platform: .macos, appVersion: "test",
        signPublicJwk: try CloudSecretsCrypto.publicJWK(signKey.publicKey.x963Representation),
        wrapPublicJwk: try CloudSecretsCrypto.publicJWK(wrapKey.publicKey.x963Representation)),
      capabilities: .init(mode: mode, epoch: epoch, brainEpoch: 3, escrowReady: escrowReady,
        wrappingKeyId: "wrap-test", wrappingPublicKeySpki: CloudSecretsCrypto.encode(Data([1])),
        serviceSigningKeyId: "service-test", serviceSigningPublicJwk: try CloudSecretsCrypto.publicJWK(serviceKey.publicKey.x963Representation),
        policyVersion: try .init(policy), recovery: includeRecoveryMetadata ? .init(vaultVersion: try .init(vault),
          recoveryVersion: try .init(decimal: recovery.rawValue), recoveryPublicJwk: CloudPublicJWK(kty: "OKP", crv: "Ed25519",
            x: CloudSecretsCrypto.encode(recoveryKey.publicKey.rawRepresentation)), recoveryWords: true) : nil),
      policyVersion: try ArrivalCounter(policy), vaultVersion: try ArrivalCounter(vault), recoveryVersion: includeRecoveryMetadata ? recovery : nil,
      recoveryPublicKey: includeRecoveryMetadata ? CloudPublicJWK(kty: "OKP", crv: "Ed25519",
        x: CloudSecretsCrypto.encode(recoveryKey.publicKey.rawRepresentation)) : nil,
      recoveryWords: includeRecoveryMetadata ? true : nil,
      enabled: true, active: active, approvedSource: approvedSource)
  }
  func coordinator() -> BackendArrivalUnlock {
    BackendArrivalUnlock(context: { try await self.snapshot() },
      service: .init(escrow: { try await self.escrow($0) }, release: { try await self.release($0) }, ack: { try await self.ack($0) }),
      keys: self, store: storePort(), wrapper: self, clock: { 1_800_000_000_000 })
  }
  func storePort() -> ArrivalUnlockStorePort {
    .init(read: { storageClass, epoch, _ in await self.read(storageClass, epoch) },
      save: { storageClass, root, context in await self.save(storageClass, root, context.epoch(storageClass)) },
      saveHistorical: { storageClass, epoch, root, _ in await self.save(storageClass, root, epoch) })
  }
  func read(_ storageClass: CloudStorageClass, _ epoch: Int) -> Data? {
    reads += 1
    return roots["\(storageClass.rawValue):\(epoch)"]
  }
  func save(_ storageClass: CloudStorageClass, _ root: Data, _ epoch: Int) {
    saves += 1
    roots["\(storageClass.rawValue):\(epoch)"] = root
  }
  func signDevicePayload(_ bytes: Data) throws -> Data { try signKey.signature(for: bytes).rawRepresentation }
  func deviceSharedSecret(peer: CloudPublicJWK) throws -> Data {
    try wrapKey.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: CloudSecretsCrypto.x963(peer))).withUnsafeBytes { Data($0) }
  }
  func wrap(_ plaintext: Data, publicKeySpki: Data) -> Data { escrowPlain = plaintext
    return Data(repeating: 81, count: 256) }
  func verify<T: Encodable>(_ request: T, signature: String, operation: String) throws {
    try CloudSecretsCrypto.verify(signature, bytes: CloudArrivalUnlock.message(request, operation: operation, sub: sub),
      key: CloudSecretsCrypto.publicJWK(signKey.publicKey.x963Representation))
  }
  func escrow(_ request: ArrivalEscrowRequest) throws -> ArrivalEscrowAnswer {
    try verify(request, signature: request.signature, operation: "escrow")
    guard let plain = escrowPlain else { throw ArrivalFailure.invalidWire }
    struct Plain: Decodable { let sub: String
      let epoch: Int
      let rootKey: String }
    let body = try CloudArrivalWire.decode(Plain.self, from: plain)
    guard body.sub == sub, body.epoch == epoch,
      (try CloudSecretsCrypto.decode(body.rootKey)) == Self.secretsRoot,
      request.rootFingerprint == CloudSecretsCrypto.hash(Data("TD-ARRIVAL-KEY-2\n\(sub)\(epoch)".utf8) + Self.secretsRoot)
    else { throw ArrivalFailure.checksumMismatch }
    escrows += 1
    escrowPlain = nil
    return .init(requestId: request.requestId, epoch: epoch, policyVersion: request.expectedPolicyVersion, escrowReady: true)
  }
  func release(_ request: ArrivalReleaseRequest) throws -> ArrivalReleaseAnswer {
    try verify(request, signature: request.signature, operation: "release")
    releases += 1
    if policyRaceOnce {
      policyRaceOnce = false
      policy += 1
      throw ArrivalFailure.remote(status: 409, detail: .init(code: "policy_changed", retryable: false, requestId: request.requestId))
    }
    let envelope = try envelope(request)
    if revokeOnRelease { active = false }
    return .init(requestId: request.requestId, releaseId: "33333333-3333-4333-8333-333333333333", epoch: request.epoch,
      policyVersion: request.expectedPolicyVersion, envelope: envelope)
  }
  func ack(_ request: ArrivalAckRequest) throws -> ArrivalAckAnswer {
    try verify(request, signature: request.signature, operation: "ack")
    guard (try CloudSecretsCrypto.decode(request.canary, count: 32)) == Data(repeating: 41, count: 32) else { throw ArrivalFailure.checksumMismatch }
    acks += 1
    let approvedCurrent = request.storageClass == .secrets && request.epoch == epoch
    if approvedCurrent {
      vault += 1
      approvedSource = true
    }
    if changeOnAck == "policy" { policy += 1 }
    if changeOnAck == "epoch" { epoch += 1 }
    if changeOnAck == "recovery" { recovery = CloudSequence(9) }
    return .init(requestId: request.requestId, opened: true,
      approved: badAck || (ackMutation == "approval" ? false : approvedCurrent),
      storageClass: ackMutation == "class" ? .brain : request.storageClass,
      epoch: ackMutation == "epoch" ? 99 : request.epoch,
      policyVersion: ackMutation == "policy" ? .zero : request.policyVersion)
  }

  func envelope(_ request: ArrivalReleaseRequest) throws -> ArrivalKeyEnvelope {
    // This fixture follows the service's header/sign/seal order, independently of the client's open helper.
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let shared = try ephemeral.sharedSecretFromKeyAgreement(with: wrapKey.publicKey).withUnsafeBytes { Data($0) }
    let salt = Data(repeating: 21, count: 32)
    let nonce = Data(repeating: 22, count: 12)
    let canary = Data(repeating: 41, count: 32)
    let key = CloudSecretsCrypto.derive(shared, salt: salt,
      info: "TD-ARRIVAL-SERVICE-KEY-2\n\(sub)\n\(device)\n\(request.storageClass.rawValue)\n\(request.epoch)")
    var header: [String: NativeRPCValue] = [
      "v": .number(2), "issuer": .string("serviceEscrow"), "serviceKeyId": .string("service-test"),
      "targetDeviceId": .string(device), "targetKeyHash": .string(request.targetKeyHash), "sub": .string(sub),
      "storageClass": .string(request.storageClass.rawValue), "epoch": .number(Double(request.epoch)),
      "vaultVersion": .string(String(vault)), "salt": .string(CloudSecretsCrypto.encode(salt)),
      "nonce": .string(CloudSecretsCrypto.encode(nonce)), "canaryHash": .string(CloudSecretsCrypto.hash(canary)),
      "expiresAt": .number(Double(now + 300_000))]
    let jwk = try CloudSecretsCrypto.publicJWK(ephemeral.publicKey.x963Representation)
    header["ephemeralPublicJwk"] = try NativeRPCValue.parseJSON(JSONEncoder().encode(jwk))
    if mutation == "expired" { header["expiresAt"] = .number(Double(now)) }
    if mutation == "epoch" { header["epoch"] = .number(99) }
    if mutation == "storageClass" { header["storageClass"] = .string("brain") }
    if mutation == "vaultVersion" { header["vaultVersion"] = .string("99") }
    if mutation == "targetDeviceId" { header["targetDeviceId"] = .string("44444444-4444-4444-8444-444444444444") }
    if mutation == "targetKeyHash" { header["targetKeyHash"] = .string(String(repeating: "0", count: 64)) }
    if mutation == "sub" { header["sub"] = .string("55555555-5555-4555-8555-555555555555") }
    if mutation == "serviceKeyId" { header["serviceKeyId"] = .string("wrong-service") }
    if mutation == "canaryHash" { header["canaryHash"] = .string(String(repeating: "0", count: 64)) }
    let aad = try CloudSyncCanonical.encode(CloudValue(.object(header.map { .init($0.key, $0.value) })))
    let body = CloudSecretsUnwrapped(epoch: request.epoch,
      rootKey: CloudSecretsCrypto.encode(request.storageClass == .brain ? Self.brainRoot : request.epoch == epoch ? Self.secretsRoot : Data(repeating: 19, count: 32)),
      recoveryVersion: mutation == "recoveryVersion" ? CloudSequence(99) : recovery, canary: CloudSecretsCrypto.encode(canary))
    let box = try AES.GCM.seal(CloudSyncCanonical.encode(body), using: SymmetricKey(data: key),
      nonce: AES.GCM.Nonce(data: nonce), authenticating: aad)
    let tag = mutation == "tag" ? Data(repeating: 0, count: 16) : box.tag
    let signed = aad + box.ciphertext + tag
    header["ciphertext"] = .string(CloudSecretsCrypto.encode(box.ciphertext))
    header["tag"] = .string(CloudSecretsCrypto.encode(tag))
    header["signature"] = .string(CloudSecretsCrypto.encode(mutation == "signature" ? Data(repeating: 0, count: 64) : try serviceKey.signature(for: signed).rawRepresentation))
    return try CloudArrivalWire.decode(ArrivalKeyEnvelope.self, from: CloudSyncCanonical.encode(CloudValue(.object(header.map { .init($0.key, $0.value) }))))
  }
}

extension ArrivalUnlockTests {
  func testJoinedHistoricalSecretsAreRecoveredAfterCurrentAndNeverReplaceCurrent() async throws {
    let fixture = try UnlockFixture()
    let unlock = await fixture.coordinator()
    do { _ = try await unlock.rootKey(storageClass: .secrets, keyEpoch: 6); XCTFail("Old root opened before current approval") }
    catch { XCTAssertEqual(error as? CloudFailure, .secretsLocked) }
    try await unlock.signIn(storageClasses: [.secrets])
    let old = try await unlock.rootKey(storageClass: .secrets, keyEpoch: 6)
    let current = try await unlock.rootKey(storageClass: .secrets, keyEpoch: 7)
    XCTAssertEqual(old, Data(repeating: 19, count: 32))
    XCTAssertEqual(current, UnlockFixture.secretsRoot)
    let stats = await fixture.stats()
    XCTAssertEqual(stats.releases, 2)
    XCTAssertEqual(stats.acks, 2)
    XCTAssertEqual(stats.saves, 2)
  }

  func testJoinedPolicyRaceRefreshesContextAndResignsReturnedVersion() async throws {
    let fixture = try UnlockFixture()
    await fixture.racePolicyOnce()
    let unlock = await fixture.coordinator()
    try await unlock.signIn(storageClasses: [.brain])
    let root = try await unlock.rootKey(storageClass: .brain, keyEpoch: 3)
    XCTAssertEqual(root, UnlockFixture.brainRoot)
    let stats = await fixture.stats()
    XCTAssertEqual(stats.releases, 2)
    XCTAssertEqual(stats.acks, 1)
  }

  func testJoinedStrictReturnBuildsTwoBoundSignaturesAndNoSeparateEscrowWrite() async throws {
    let fixture = try UnlockFixture()
    await fixture.configure(mode: "devicesOnly")
    let context = try await fixture.snapshot()
    let request = try await CloudArrivalUnlock.accountPolicy(root: UnlockFixture.secretsRoot, sub: context.subject.sub,
      policyVersion: context.policyVersion, capabilities: context.capabilities, keys: fixture, wrapper: fixture)
    let nested = try XCTUnwrap(request.escrow)
    XCTAssertEqual(nested.epoch, context.capabilities.epoch)
    XCTAssertEqual(nested.expectedPolicyVersion, context.policyVersion)
    try await fixture.verify(nested, signature: nested.signature, operation: "escrow")
    try await fixture.verify(request, signature: request.signature, operation: "policy")
    let stats = await fixture.stats()
    XCTAssertEqual(stats.escrows, 0)
  }

  func testJoinedBootstrapUsesAuthenticatedVersionsAndRecoveryMetadata() async throws {
    let fixture = try UnlockFixture()
    let snapshot = try await fixture.snapshot()
    let capabilities = ArrivalCapabilities(requestId: snapshot.target.deviceId, protocolName: CloudArrivalWire.protocolName,
      enabled: true, storageEntitled: true, formats: [CloudArrivalWire.bundleFormat], maxPartBytes: try .init(67_108_864),
      maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
      controlBodyBytes: 4_194_304, storageLimitBytes: try .init(1000), storedBytes: .zero, reservedBytes: .zero, unlock: snapshot.capabilities)
    let context = try ArrivalUnlockContext(subject: snapshot.subject, sessionId: snapshot.sessionId, target: snapshot.target,
      authenticatedCapabilities: capabilities, active: true, switches: .init(arrivalV2: true, arrivalEscrow: true))
    XCTAssertEqual(context.policyVersion, snapshot.policyVersion)
    XCTAssertEqual(context.vaultVersion, snapshot.vaultVersion)
    XCTAssertEqual(context.recoveryVersion, snapshot.recoveryVersion)
    XCTAssertEqual(context.recoveryPublicKey, snapshot.recoveryPublicKey)
    XCTAssertEqual(context.recoveryWords, snapshot.recoveryWords)
    XCTAssertTrue(context.enabled)
  }
}
