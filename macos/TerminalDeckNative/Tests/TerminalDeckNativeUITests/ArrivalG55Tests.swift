import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Synthetic protected-key port only. JSON here is a fixture, never a production key supplier.
private actor G55Keys: CloudSecretsLocalKeyPort {
  struct Disk: Codable {
    var current: CloudSecretsLocalKey?
    var archives: [Int: CloudSecretsLocalKey] = [:]
    var seen: Int?
  }
  let file: URL
  private var disk: Disk
  private(set) var reads = 0
  private(set) var archiveReads = 0
  private(set) var writes = 0
  private var failRead: Int?
  private var failArchive = false
  private var barrier: B3Barrier?
  init(file: URL) throws {
    self.file = file
    disk = try JSONDecoder().decode(Disk.self, from: Data(contentsOf: file))
  }
  static func seed(file: URL, current: CloudSecretsLocalKey?, archives: [Int: CloudSecretsLocalKey] = [:]) throws {
    try JSONEncoder().encode(Disk(current: current, archives: archives)).write(to: file, options: .atomic)
  }
  func read() throws -> CloudSecretsLocalKey? {
    reads += 1
    if reads == failRead { throw CloudFailure.unavailable }
    return disk.current
  }
  func saveVerified(_ key: CloudSecretsLocalKey) throws {
    disk.current = key
    try persist()
  }
  func archive(_ key: CloudSecretsLocalKey) throws {
    disk.archives[key.epoch] = key
    try persist()
  }
  func archived(epoch: Int) async throws -> CloudSecretsLocalKey? {
    archiveReads += 1
    if let barrier { await barrier.arrive() }
    if failArchive { throw CloudFailure.unavailable }
    return disk.archives[epoch]
  }
  func seenCloudEpoch() -> Int? { disk.seen }
  func saveSeenCloudEpoch(_ epoch: Int) throws {
    disk.seen = epoch
    try persist()
  }
  func holdArchive(_ barrier: B3Barrier) { self.barrier = barrier }
  func failArchiveRead() { failArchive = true }
  func failCurrentRead(_ number: Int) { failRead = number }
  private func persist() throws {
    writes += 1
    try JSONEncoder().encode(disk).write(to: file, options: .atomic)
  }
}

private actor G55Gate {
  var value = CloudGate(features: ["cloud"], storageEntitled: true, expiresAt: 1000)
  func read() -> CloudGate { value }
  func set(_ value: CloudGate) { self.value = value }
}

private struct G55Fixture: Sendable {
  static let subject = CloudSubject(issuer: "https://g55.invalid", sub: "55555555-5555-4555-8555-555555555555")
  static let device = "50505050-5050-4050-8050-505050505050"
  let directory: URL
  let keys: G55Keys
  let gate: G55Gate
  let policy: CloudSecretsPolicy
  let content: CloudSecretsContent
  static func key(epoch: Int = 1, subject: CloudSubject = G55Fixture.subject, device: String = G55Fixture.device,
    root: Data? = nil, version: UInt64 = 1, acknowledged: Bool? = true) -> CloudSecretsLocalKey {
    .init(subject: subject, deviceId: device, epoch: epoch, version: CloudSequence(version),
      root: root ?? Data(repeating: UInt8(epoch), count: 32),
      recoveryPublicKey: .init(kty: "EC", crv: "P-256", x: "synthetic", y: "synthetic"),
      acknowledged: acknowledged, recoveryWords: false)
  }
  static func make(current: CloudSecretsLocalKey? = G55Fixture.key(epoch: 2, version: 2),
    archives: [Int: CloudSecretsLocalKey] = [1: G55Fixture.key()]) throws -> Self {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG55-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("synthetic-keys.json")
    try G55Keys.seed(file: file, current: current, archives: archives)
    let keys = try G55Keys(file: file)
    let gate = G55Gate()
    let policy = CloudSecretsPolicy(capabilities: { await gate.read() }, now: { 100 })
    return .init(directory: directory, keys: keys, gate: gate, policy: policy,
      content: CloudSecretsContent(subject: subject, deviceId: device, local: keys, policy: policy))
  }
  func freshContent() throws -> CloudSecretsContent {
    CloudSecretsContent(subject: Self.subject, deviceId: Self.device,
      local: try G55Keys(file: keys.file), policy: policy)
  }
}

private actor G55LogicalStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
  nonisolated let sourceId = "g55-source"
  nonisolated let inventoryRow = "g55-row"
  nonisolated let domain = CloudSecretsDomain.apiKey
  private(set) var captures = 0
  private(set) var active = false
  private var failure = false
  func use(keys: CloudSecretsStoreKeys?) { active = keys != nil }
  func fail() { failure = true }
  func capture() throws -> [CloudSecretRecord] {
    captures += 1
    guard active else { throw CloudFailure.secretsLocked }
    guard !failure else { throw CloudFailure.unavailable }
    return []
  }
  func validate(_ record: CloudSecretRecord) throws {
    guard record.sourceId == sourceId else { throw CloudFailure.invalidRequest }
  }
  func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus { throw CloudFailure.unavailable }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { false }
}

private extension BackendProjectSecretFilesStore {
  func arrivalG55Original(recordId: String, version: String) throws -> BackendArrivalW3Keys.Logical? {
    try deletion.arrivalFind(recordId: recordId, version: version)
  }
}

@MainActor
final class ArrivalG55Tests: XCTestCase {
  private func keep(_ fixture: G55Fixture) {
    addTeardownBlock { try FileManager.default.removeItem(at: fixture.directory) }
  }
  private func refuses(_ operation: () async throws -> Void,
    file: StaticString = #filePath, line: UInt = #line) async {
    do {
      try await operation()
      XCTFail("expected refusal", file: file, line: line)
    } catch {
      XCTAssertTrue(error is CloudFailure || error is CancellationError, file: file, line: line)
    }
  }
  private func adapter(_ fixture: G55Fixture, store: G55LogicalStore,
    lifetime: CloudArrivalWriteLifetime? = nil) -> CloudSecretsLogicalAdapter {
    .init(store: store, content: fixture.content, policy: fixture.policy, deviceId: G55Fixture.device,
      keepConflicts: { _ in throw CloudFailure.unavailable },
      retainIncomingConflict: { _ in throw CloudFailure.unavailable }, admissionLifetime: lifetime)
  }
  private func graphFixture() async throws -> B3Fixture {
    // Reuse the retained owner fixtures, with a gate inside the production five-minute validity
    // window. The older B3 fixture's distant expiry cannot authorize this new test's graph.
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG55Graph-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    let local = B3LocalKeys(), outbox = B3Outbox(), lifetime = CloudArrivalWriteLifetime()
    let root = Data(repeating: 51, count: 32)
    let jwk = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let registration = CloudDeviceRegistration(deviceId: B3Fixture.device, label: "Fixture Mac", platform: .macos,
      appVersion: "fixture", signPublicJwk: jwk, wrapPublicJwk: jwk)
    await local.saveVerified(.init(subject: B3Fixture.subject, deviceId: B3Fixture.device, epoch: 1,
      version: CloudSequence(1), root: root, recoveryPublicKey: jwk, acknowledged: true))
    let policy = CloudSecretsPolicy(capabilities: {
      .init(features: ["cloud"], storageEntitled: true, expiresAt: 1_800_000_060_000)
    }, now: { 1_800_000_000_000 })
    let content = CloudSecretsContent(subject: B3Fixture.subject, deviceId: B3Fixture.device, local: local, policy: policy)
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw CloudFailure.unavailable },
      registeredDevice: { _ in throw CloudFailure.unavailable })
    let recovery = CloudRecoveryCoordinator(subject: B3Fixture.subject, device: registration, keys: B3NoDeviceIO(),
      local: local, control: control, words: BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(),
      policy: policy, resetTicket: { throw CloudFailure.unavailable })
    let records = B3Records(source: "api", domain: .apiKey, directory: directory.appendingPathComponent("logical"), seed: [])
    let saved = B3Fixture.owner(records, directory: directory)
    let custody = BackendCloudSecretsConflicts(dataRoot: directory, requireWriter: {})
    let graph = try BackendCloudSecretsGraph(recovery: recovery, content: content, policy: policy,
      local: local, deviceId: B3Fixture.device, outbox: outbox, stores: [saved],
      retainConflict: { try await custody.retain($0) }, known: nil, restoreLocalStores: {}, pause: { _ in })
    addTeardownBlock { await graph.seal() }
    let access = try await graph.arrivalAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device,
      custody: custody, lifetime: lifetime, check: { try lifetime.check() },
      root: { try await content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: $0) })
    _ = try await graph.activateArrivalOwners()
    try await saved.arrivalConfigure(deviceId: B3Fixture.device)
    return .init(directory: directory, local: local, content: content, graph: graph, custody: custody,
      outbox: outbox, records: records, saved: saved, access: access, lifetime: lifetime,
      policy: policy, registration: registration, root: root)
  }

  // Expanded scenarios: 1
  func testCurrentRootIsReadWithoutArchiveOrKeyWrite() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    var root = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 2)
    defer { root.resetBytes(in: 0..<root.count) }
    XCTAssertEqual(root, G55Fixture.key(epoch: 2).root)
    let archives = await fixture.keys.archiveReads, writes = await fixture.keys.writes
    XCTAssertEqual(archives, 0)
    XCTAssertEqual(writes, 0)
  }

  // Expanded scenarios: 1
  func testHistoricalRootSurvivesFreshProtectedStoreAndContentInstances() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let before = try Data(contentsOf: fixture.keys.file)
    let fresh = try fixture.freshContent()
    var root = try await fresh.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1)
    defer { root.resetBytes(in: 0..<root.count) }
    XCTAssertEqual(root, G55Fixture.key().root)
    XCTAssertEqual(try Data(contentsOf: fixture.keys.file), before)
    let state = await fresh.state(storageClass: .secrets)
    XCTAssertEqual(state.epoch, 2)
  }

  // Expanded scenarios: 1
  func testCurrentStoreKeysKeepTheExistingDerivationBytes() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let keys = try await fixture.content.storeKeys(label: "api", epoch: 2)
    let root = G55Fixture.key(epoch: 2).root
    let shared = SymmetricKey(data: CloudSecretsCrypto.derive(root, salt: Data(), info: "TD-CLOUD-SHARED-ID-1\napi\n2"))
    let local = CloudSecretsCrypto.derive(root, salt: Data(), info: "TD-CLOUD-DEVICE-HOLD-1\n\(G55Fixture.device)\napi\n2")
    let bytes = Data("original-record-association".utf8)
    let expected = HMAC<SHA256>.authenticationCode(for: bytes, using: shared).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(keys.shared(bytes), expected)
    XCTAssertEqual(keys.local.withUnsafeBytes { Data($0) }, local)
  }

  // Expanded scenarios: 1
  func testHistoricalStoreKeysOpenOriginalCiphertextWithoutReencryption() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let prior = try G55Fixture.make(current: G55Fixture.key(), archives: [:])
    keep(prior)
    let original = try await prior.content.storeKeys(label: "project-secret-files", epoch: 1)
    let plain = Data("synthetic-original-metadata-and-marks".utf8)
    let sealed = try AES.GCM.seal(plain, using: original.local)
    let reopened = try await fixture.freshContent().storeKeys(label: "project-secret-files", epoch: 1)
    XCTAssertEqual(try AES.GCM.open(sealed, using: reopened.local), plain)
    XCTAssertEqual(original.shared(Data("ledger\n".utf8)), reopened.shared(Data("ledger\n".utf8)))
    let current = try await fixture.content.storeKeys(label: "project-secret-files", epoch: 2)
    XCTAssertThrowsError(try AES.GCM.open(sealed, using: current.local))
  }

  // Expanded scenarios: 1
  func testSharedIDsStayAccountWideAndHoldKeysStayDeviceAndSourceBound() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let other = "60606060-6060-4060-8060-606060606060"
    let file = fixture.directory.appendingPathComponent("other-device.json")
    try G55Keys.seed(file: file, current: G55Fixture.key(epoch: 2, device: other, version: 2),
      archives: [1: G55Fixture.key(device: other)])
    let otherContent = CloudSecretsContent(subject: G55Fixture.subject, deviceId: other,
      local: try G55Keys(file: file), policy: fixture.policy)
    let here = try await fixture.content.storeKeys(label: "api", epoch: 1)
    let there = try await otherContent.storeKeys(label: "api", epoch: 1)
    let anotherSource = try await fixture.content.storeKeys(label: "server", epoch: 1)
    let id = Data("authentic-association".utf8)
    XCTAssertEqual(here.shared(id), there.shared(id))
    XCTAssertNotEqual(here.local.withUnsafeBytes { Data($0) }, there.local.withUnsafeBytes { Data($0) })
    XCTAssertNotEqual(here.shared(id), anotherSource.shared(id))
  }

  // Expanded scenarios: 9
  func testForeignOrMalformedArchiveNeverMintsAReplacement() async throws {
    let bad = [
      G55Fixture.key(subject: .init(issuer: G55Fixture.subject.issuer, sub: "other-account")),
      G55Fixture.key(subject: .init(issuer: "https://other.invalid", sub: G55Fixture.subject.sub)),
      G55Fixture.key(device: "other-device"), G55Fixture.key(epoch: 2),
      G55Fixture.key(root: Data()), G55Fixture.key(root: Data(repeating: 9, count: 31)),
      G55Fixture.key(root: Data(repeating: 9, count: 33)),
      G55Fixture.key(version: 0), G55Fixture.key(acknowledged: false)
    ]
    for key in bad {
      let fixture = try G55Fixture.make(archives: [1: key])
      keep(fixture)
      let before = try Data(contentsOf: fixture.keys.file)
      await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
      XCTAssertEqual(try Data(contentsOf: fixture.keys.file), before)
      let writes = await fixture.keys.writes
      XCTAssertEqual(writes, 0)
    }
  }

  // Expanded scenarios: 1
  func testMissingOldRootDoesNotSubstituteTheCurrentRoot() async throws {
    let fixture = try G55Fixture.make(archives: [:])
    keep(fixture)
    await refuses { _ = try await fixture.content.storeKeys(label: "api", epoch: 1) }
    let state = await fixture.content.state(storageClass: .secrets)
    XCTAssertTrue(state.available)
    XCTAssertEqual(state.epoch, 2)
    let writes = await fixture.keys.writes
    XCTAssertEqual(writes, 0)
  }

  // Expanded scenarios: 1
  func testHistoricalOpeningDoesNotAuthorizeOldEpochSealingOrLegacyImport() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let bytes = Data("synthetic-historical-original".utf8)
    let envelope = try CloudSecretsCrypto.sealContent(bytes, root: G55Fixture.key().root,
      sub: G55Fixture.subject.sub, blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: 1, codec: .identity)
    var root = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1)
    defer { root.resetBytes(in: 0..<root.count) }
    XCTAssertEqual(try CloudSecretsCrypto.openContent(envelope, root: root, sub: G55Fixture.subject.sub, epoch: 1), bytes)
    await refuses { _ = try await fixture.content.open(envelope) }
    await refuses {
      _ = try await fixture.content.seal(bytes, blobId: UUID().uuidString.lowercased(), storageClass: .secrets,
        purpose: .secret, epoch: 1, codec: .identity)
    }
  }

  // Expanded scenarios: 3
  func testInvalidAndFutureEpochsDoNotReadArchives() async throws {
    for epoch in [-1, 0, 3] {
      let fixture = try G55Fixture.make()
      keep(fixture)
      await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: epoch) }
      let reads = await fixture.keys.archiveReads
      XCTAssertEqual(reads, 0)
    }
  }

  // Expanded scenarios: 1
  func testBrainClassCannotReadSecretsArchive() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .brain, epoch: 1) }
    let reads = await fixture.keys.reads
    XCTAssertEqual(reads, 0)
  }

  // Expanded scenarios: 4
  func testOffLegacyFreeAndExpiredPoliciesAreInertBeforeKeyIO() async throws {
    let gates: [CloudGate] = [
      .init(features: [], storageEntitled: true), .init(features: ["cloud"]),
      .init(features: ["cloud"], storageEntitled: false),
      .init(features: ["cloud"], storageEntitled: true, expiresAt: 99)
    ]
    for gate in gates {
      let fixture = try G55Fixture.make()
      keep(fixture)
      await fixture.gate.set(gate)
      await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
      let reads = await fixture.keys.reads, archives = await fixture.keys.archiveReads
      XCTAssertEqual(reads, 0)
      XCTAssertEqual(archives, 0)
    }
  }

  // Expanded scenarios: 1
  func testArchiveAloneDoesNotUnlockAnAbsentCurrentOwner() async throws {
    let fixture = try G55Fixture.make(current: nil)
    keep(fixture)
    await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
    let archives = await fixture.keys.archiveReads
    XCTAssertEqual(archives, 0)
  }

  // Expanded scenarios: 1
  func testUnconfirmedCurrentKeyDoesNotAuthorizeHistory() async throws {
    let fixture = try G55Fixture.make(current: G55Fixture.key(epoch: 2, version: 2, acknowledged: false))
    keep(fixture)
    await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
    let archives = await fixture.keys.archiveReads
    XCTAssertEqual(archives, 0)
  }

  // Expanded scenarios: 2
  func testCloudAheadKeepsCurrentAndHistoricalKeyAccessLocked() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    await fixture.content.noteCloudEpoch(3)
    for epoch in [1, 2] {
      await refuses { _ = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: epoch) }
    }
    let archives = await fixture.keys.archiveReads
    XCTAssertEqual(archives, 0)
  }

  // Expanded scenarios: 1
  func testUnreadableArchivePropagatesFailureWithoutWriting() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    await fixture.keys.failArchiveRead()
    await refuses { _ = try await fixture.content.storeKeys(label: "api", epoch: 1) }
    let writes = await fixture.keys.writes
    XCTAssertEqual(writes, 0)
  }

  // Expanded scenarios: 1
  func testCapabilityRevocationDuringArchiveReadRefusesRelease() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let barrier = B3Barrier()
    await fixture.keys.holdArchive(barrier)
    let task = Task { try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
    await barrier.waitForEntry()
    await fixture.gate.set(.init(features: ["cloud"], storageEntitled: false))
    await barrier.release()
    await refuses { _ = try await task.value }
  }

  // Expanded scenarios: 1
  func testRotationDuringArchiveReadRefusesTheOldSnapshot() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let barrier = B3Barrier()
    await fixture.keys.holdArchive(barrier)
    let task = Task { try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
    await barrier.waitForEntry()
    try await fixture.keys.saveVerified(G55Fixture.key(epoch: 3, version: 3))
    await barrier.release()
    await refuses { _ = try await task.value }
    let state = await fixture.content.state(storageClass: .secrets)
    XCTAssertEqual(state.epoch, 3)
  }

  // Expanded scenarios: 1
  func testTaskCancellationDuringArchiveReadDoesNotReturnKeyData() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let barrier = B3Barrier()
    await fixture.keys.holdArchive(barrier)
    let task = Task { try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1) }
    await barrier.waitForEntry()
    task.cancel()
    await barrier.release()
    await refuses { _ = try await task.value }
  }

  // Expanded scenarios: 1
  func testTaskLocalLifetimeRevocationDuringHistoricalRead() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let lifetime = CloudArrivalWriteLifetime(), barrier = B3Barrier()
    await fixture.keys.holdArchive(barrier)
    let task = Task {
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1)
      }
    }
    await barrier.waitForEntry()
    lifetime.invalidate()
    await barrier.release()
    await refuses { _ = try await task.value }
  }
  // Expanded scenarios: 2
  func testOriginalMetadataAndLocalMarksReopenAtHistoricalEpoch() async throws {
    for mark in [CloudLocalMark.notOnThisMac, .onlyOnThisMac] {
      let fixture = try G55Fixture.make()
      keep(fixture)
      let root = fixture.directory.appendingPathComponent("keeper")
      let oldKeys = try await fixture.content.storeKeys(label: "api", epoch: 1)
      let original = try B3Fixture.logical(B3Fixture.record(), parents: [UUID().uuidString.lowercased()])
      let writer = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      writer.use(oldKeys)
      try writer.arrivalAdopt(original)
      try writer.arrivalActivate(original)
      try writer.mark(original.record.recordId, mark, at: 123)
      writer.use(nil)
      let reader = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      reader.use(try await fixture.freshContent().storeKeys(label: "api", epoch: 1))
      XCTAssertEqual(try reader.arrivalKnown(), [original])
      XCTAssertEqual(try reader.mark(original.record.recordId)?.mark, mark)
      XCTAssertEqual(try reader.mark(original.record.recordId)?.at, 123)
      reader.use(nil)
    }
  }

  // Expanded scenarios: 1
  func testCurrentAndHistoricalKeeperSlotsPreserveDistinctOriginalsAfterRestart() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let root = fixture.directory.appendingPathComponent("keeper")
    let old = try B3Fixture.logical(B3Fixture.record("old"))
    let current = try B3Fixture.logical(B3Fixture.record("current"), parents: [old.identity.versionId], epoch: 2)
    for original in [old, current] {
      let writer = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      writer.use(try await fixture.content.storeKeys(label: "api", epoch: original.keyEpoch))
      try writer.arrivalAdopt(original)
      try writer.arrivalActivate(original)
      writer.use(nil)
    }
    let fresh = try fixture.freshContent()
    for original in [current, old] {
      let reader = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      reader.use(try await fresh.storeKeys(label: "api", epoch: original.keyEpoch))
      XCTAssertEqual(try reader.arrivalKnown(), [original])
      reader.use(nil)
    }
  }

  // Expanded scenarios: 1
  func testProjectHistoricalKeyedIDRetainsTheAuthenticAssociation() async throws {
    let fixture = try await graphFixture()
    let project = try await B3ProjectFixture.make(fixture)
    let records = try await project.owner.capture()
    let record = try XCTUnwrap(records.first)
    let original = try B3Fixture.logical(record, parents: [UUID().uuidString.lowercased()])
    try await project.owner.arrivalRetain(original)
    let held = await fixture.local.read()
    let oldKey = try XCTUnwrap(held)
    await fixture.local.archive(oldKey)
    await fixture.local.saveVerified(.init(subject: oldKey.subject, deviceId: oldKey.deviceId,
      epoch: 2, version: CloudSequence(2), root: Data(repeating: 83, count: 32),
      recoveryPublicKey: oldKey.recoveryPublicKey, acknowledged: true))
    await project.owner.use(keys: nil)
    let reopened = BackendProjectSecretFilesStore(stateRoot: fixture.directory.appendingPathComponent("project-state"),
      projects: { await project.projects.read() }, deviceName: { "Fixture Mac" }, gate: { .open },
      home: fixture.directory.appendingPathComponent("synthetic-home").path, deleteGate: { true })
    // This proves authentic association reopening, not migration into the current epoch's
    // ledger. That transaction belongs to the actual project owner (g54).
    await reopened.use(keys: try await fixture.content.storeKeys(label: reopened.sourceId, epoch: 1))
    try await reopened.validate(record)
    try await reopened.arrivalRetain(original)
    let known = try await reopened.arrivalG55Original(recordId: original.identity.recordId, version: original.identity.versionId)
    XCTAssertEqual(known, original)
    let currentKeys = try await fixture.content.storeKeys(label: reopened.sourceId, epoch: 2)
    let oldKeys = try await fixture.content.storeKeys(label: reopened.sourceId, epoch: 1)
    XCTAssertNotEqual(currentKeys.shared(Data("ledger\n".utf8)), oldKeys.shared(Data("ledger\n".utf8)))
    await reopened.use(keys: nil)
  }

  // Expanded scenarios: 1
  func testSameActivatedGraphAdmitsBrowserOnceAfterHistoricalAccessWithoutRootReplacement() async throws {
    let fixture = try await graphFixture()
    let held = await fixture.local.read()
    let old = try XCTUnwrap(held)
    await fixture.local.archive(old)
    let current = CloudSecretsLocalKey(subject: old.subject, deviceId: old.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 83, count: 32),
      recoveryPublicKey: old.recoveryPublicKey, acknowledged: true)
    await fixture.local.saveVerified(current)
    var historical = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1)
    defer { historical.resetBytes(in: 0..<historical.count) }
    let (raw, keeper) = fixture.browser()
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    let registrations = await fixture.outbox.registrations[keeper.sourceId]
    let activations = await raw.activations
    let latest = await fixture.local.read()
    XCTAssertEqual(registrations, 1)
    XCTAssertEqual(activations, 1)
    XCTAssertEqual(latest?.root, current.root)
    XCTAssertEqual(latest?.epoch, 2)
    let actual = await fixture.graph.deleteOwner(sourceId: keeper.sourceId) as? BackendProjectSecretFilesSavedDeleteOwner
    XCTAssertTrue(actual === keeper)
  }

  // Expanded scenarios: 1
  func testFailedKeyHandoverNeverCapturesAnEmptyReplacementInventory() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let store = G55LogicalStore()
    await fixture.keys.failCurrentRead(2)
    let source = adapter(fixture, store: store)
    await refuses { _ = try await source.sourceInventory() }
    let captures = await store.captures
    XCTAssertEqual(captures, 0)
  }

  // Expanded scenarios: 2
  func testReadableZeroInventoryIsDistinctFromFailedOwner() async throws {
    for fails in [false, true] {
      let fixture = try G55Fixture.make()
      keep(fixture)
      let store = G55LogicalStore(), adapter = adapter(fixture, store: store)
      if fails {
        await store.fail()
        await refuses { _ = try await adapter.sourceInventory() }
      } else {
        let rows = try await adapter.sourceInventory()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.items, 0)
        XCTAssertEqual(rows.first?.complete, true)
      }
      await adapter.seal()
    }
  }

  // Expanded scenarios: 1
  func testKeyActivationDoesNotWeakenPublicationReceiptMatching() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let store = G55LogicalStore(), adapter = adapter(fixture, store: store)
    await adapter.useOutbox(queue: "g55-queue")
    let record = CloudSecretRecord(sourceId: store.sourceId, recordId: "original-id", domain: store.domain.rawValue,
      payload: .init(.object([.init("value", .string("synthetic"))])))
    let snapshot = try await adapter.snapshot(records: [record], cut: .init(snapshotId: UUID().uuidString, at: 1, watermarks: [:]))
    await refuses {
      try await adapter.markPublished(snapshot, receipt: .init(operationIds: [UUID().uuidString], queued: 1, bytes: 0, savedAt: 1))
    }
    let pending = await adapter.pendingOperationIds()
    XCTAssertTrue(pending.isEmpty)
    try await adapter.markPublished(snapshot, receipt: .init(operationIds: snapshot.operations.map(\.opId), queued: 1, bytes: 0, savedAt: 1))
    let accepted = await adapter.pendingOperationIds()
    XCTAssertEqual(Set(accepted), Set(snapshot.operations.map(\.opId)))
  }

  // Expanded scenarios: 1
  func testSealingDrainsTheExactAdapterSubscriptionAndKeyActivation() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let store = G55LogicalStore(), adapter = adapter(fixture, store: store)
    _ = try await adapter.exportRecords()
    let stream = await adapter.changes(after: nil)
    let reader = Task { () -> Bool in
      do {
        for try await _ in stream { return false }
        return false
      } catch CloudFailure.gateClosed { return true }
      catch { return false }
    }
    await adapter.seal()
    let drained = await reader.value, active = await store.active
    XCTAssertTrue(drained)
    XCTAssertFalse(active)
  }

  // Expanded scenarios: 1
  func testHistoricalOpeningAddsNoAIBinToolOrBinRead() async throws {
    let fixture = try await graphFixture()
    let held = await fixture.local.read()
    let old = try XCTUnwrap(held)
    await fixture.local.archive(old)
    var root = try await fixture.content.arrivalHistoricalStoreKey(storageClass: .secrets, epoch: 1)
    defer { root.resetBytes(in: 0..<root.count) }
    let bound = try await B3SessionFixture.make(fixture)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "fixture" },
      session: { _, _ in .object([]) }, runnableProject: { _, _ in "fixture" }, rpc: { _ in throw CloudFailure.unavailable },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let definitions = try await bound.session.tools(access: access)
    XCTAssertFalse(definitions.contains { $0.id.lowercased().contains("bin") })
    let binReads = await bound.calls.binReads
    XCTAssertEqual(binReads, 0)
    await bound.session.stop()
  }

  // Expanded scenarios: 1
  func testWrongOriginalCannotOverwriteReopenedHistoricalMetadata() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let root = fixture.directory.appendingPathComponent("keeper")
    let keys = try await fixture.content.storeKeys(label: "api", epoch: 1)
    let original = try B3Fixture.logical(B3Fixture.record())
    let writer = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    writer.use(keys)
    try writer.arrivalAdopt(original)
    try writer.arrivalActivate(original)
    writer.use(nil)
    let reader = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    reader.use(try await fixture.freshContent().storeKeys(label: "api", epoch: 1))
    let wrong = BackendArrivalW3Keys.Logical(record: B3Fixture.record("different"), identity: original.identity,
      keyEpoch: original.keyEpoch, file: original.file)
    XCTAssertThrowsError(try reader.arrivalAdopt(wrong))
    XCTAssertEqual(try reader.arrivalKnown(), [original])
    reader.use(nil)
  }

  // Expanded scenarios: 2
  func testActualKeeperFinalCommitRefusesAccountAndAttachmentRevocation() async throws {
    for revokeAccount in [true, false] {
      let fixture = try G55Fixture.make()
      keep(fixture)
      let root = fixture.directory.appendingPathComponent("keeper")
      let keys = try await fixture.content.storeKeys(label: "api", epoch: 1)
      let original = try B3Fixture.logical(B3Fixture.record())
      let writer = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      writer.use(keys)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      (revokeAccount ? account : attachment).invalidate()
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        try writer.arrivalAdopt(original)
      })
      writer.use(nil)
      let fresh = BackendProjectSecretFilesDeleteState(root: root, source: "api")
      fresh.use(keys)
      XCTAssertNil(try fresh.arrivalFind(recordId: original.identity.recordId, version: original.identity.versionId))
      fresh.use(nil)
    }
  }

  // Expanded scenarios: 1
  func testDamagedHistoricalMetadataCannotBecomeANewOriginal() async throws {
    let fixture = try G55Fixture.make()
    keep(fixture)
    let root = fixture.directory.appendingPathComponent("keeper")
    let keys = try await fixture.content.storeKeys(label: "api", epoch: 1)
    let original = try B3Fixture.logical(B3Fixture.record())
    let writer = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    writer.use(keys)
    try writer.arrivalAdopt(original)
    writer.use(nil)
    let name = keys.shared(Data("delete-rule\napi".utf8)) + ".sealed"
    try Data("damaged-synthetic-ciphertext".utf8).write(to: root.appendingPathComponent(name))
    let reader = BackendProjectSecretFilesDeleteState(root: root, source: "api")
    reader.use(try await fixture.freshContent().storeKeys(label: "api", epoch: 1))
    XCTAssertThrowsError(try reader.arrivalReady())
    XCTAssertThrowsError(try reader.arrivalOriginal(original.record, deviceId: B3Fixture.device, epoch: 2, file: original.file))
    reader.use(nil)
    let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
    XCTAssertTrue(files.contains { $0.hasPrefix(name + ".unreadable-") })
  }
}
