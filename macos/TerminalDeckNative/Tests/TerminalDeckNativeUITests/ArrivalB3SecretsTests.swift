import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

// Every credential/root in this file is synthetic. No Keychain, provider home or process adapter is used.
/// The scratch folder the test run names (TMPDIR). macOS 27 answers `temporaryDirectory` with /var/folders whatever TMPDIR says,
/// and /var is a link, which the placement checks under test refuse on purpose.
enum ArrivalScratch {
  static func folder() -> URL {
    let named = ProcessInfo.processInfo.environment["TMPDIR"] ?? ""
    return named.hasPrefix("/") ? URL(fileURLWithPath: named, isDirectory: true) : FileManager.default.temporaryDirectory
  }
}

struct B3Fixture: Sendable {
  static let subject = CloudSubject(issuer: "https://arrival.invalid", sub: "10101010-1010-4010-8010-101010101010")
  static let device = "20202020-2020-4020-8020-202020202020"
  let directory: URL
  let local: B3LocalKeys
  let content: CloudSecretsContent
  let graph: BackendCloudSecretsGraph
  let custody: BackendCloudSecretsConflicts
  let outbox: B3Outbox
  let records: B3Records
  let saved: BackendProjectSecretFilesSavedDeleteOwner
  let access: BackendArrivalB3SecretAccess
  let lifetime: CloudArrivalWriteLifetime
  let policy: CloudSecretsPolicy
  let registration: CloudDeviceRegistration
  let root: Data

  static func make(rootURL: URL? = nil, seed: [CloudSecretRecord] = []) async throws -> Self {
    let directory = rootURL ?? ArrivalScratch.folder()
      .appendingPathComponent("ArrivalB3-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let root = Data(repeating: 51, count: 32)
    let publicKey = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let registration = CloudDeviceRegistration(deviceId: device, label: "Fixture Mac", platform: .macos,
      appVersion: "fixture", signPublicJwk: publicKey, wrapPublicJwk: publicKey)
    let local = B3LocalKeys()
    try await local.saveVerified(.init(subject: subject, deviceId: device, epoch: 1, version: CloudSequence(1),
      root: root, recoveryPublicKey: publicKey, acknowledged: true, recoveryWords: false))
    let policy = CloudSecretsPolicy(capabilities: {
      .init(features: ["cloud"], storageEntitled: true, expiresAt: 1_800_000_060_000)
    }, now: { 1_800_000_000_000 })
    let content = CloudSecretsContent(subject: subject, deviceId: device, local: local, policy: policy)
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw CloudFailure.unavailable },
      registeredDevice: { _ in throw CloudFailure.unavailable })
    let coordinator = CloudRecoveryCoordinator(subject: subject, device: registration, keys: B3NoDeviceIO(),
      local: local, control: control, words: await BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(),
      policy: policy, resetTicket: { throw CloudFailure.unavailable })
    let records = B3Records(source: "api", domain: .apiKey, directory: directory.appendingPathComponent("logical"), seed: seed)
    let saved = owner(records, directory: directory)
    let outbox = B3Outbox()
    let custody = BackendCloudSecretsConflicts(dataRoot: directory, requireWriter: {})
    let graph = try BackendCloudSecretsGraph(recovery: coordinator, content: content, policy: policy,
      local: local, deviceId: device, outbox: outbox, stores: [saved], retainConflict: { try await custody.retain($0) },
      known: nil, restoreLocalStores: {}, pause: { _ in })
    let lifetime = CloudArrivalWriteLifetime()
    let access = try await graph.arrivalAccess(subject: subject, deviceId: device, custody: custody, lifetime: lifetime,
      check: { try lifetime.check() }, root: { epoch in
        try lifetime.check()
        let value = try await local.read()
        if value?.epoch == epoch, let value { return value.root }
        guard let historical = try await local.archived(epoch: epoch) else { throw CloudFailure.secretsLocked }
        return historical.root
      })
    _ = try await graph.activateArrivalOwners()
    try await saved.arrivalConfigure(deviceId: device)
    return .init(directory: directory, local: local, content: content, graph: graph, custody: custody,
      outbox: outbox, records: records, saved: saved, access: access, lifetime: lifetime,
      policy: policy, registration: registration, root: root)
  }
  static func owner(_ store: B3Records, directory: URL) -> BackendProjectSecretFilesSavedDeleteOwner {
    BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: directory, gate: { true }, name: { _ in "Fixture credential" },
      remove: { try await store.remove($0) }, serviceClock: { 1_800_000_000_000 }, now: { 1_800_000_000_000 })
  }
  func browser() -> (B3Records, BackendProjectSecretFilesSavedDeleteOwner) {
    let records = B3Records(source: BackendCloudBrowserPasswordsDomain.source, domain: .browserPassword,
      directory: directory.appendingPathComponent(UUID().uuidString))
    return (records, Self.owner(records, directory: directory))
  }
  func cleanup() throws { try FileManager.default.removeItem(at: directory) }
  static func record(_ text: String = "fixture-only", source: String = "api", id: String = "item") -> CloudSecretRecord {
    .init(sourceId: source, recordId: id, domain: CloudSecretsDomain.apiKey.rawValue,
      payload: .init(.object([.init("value", .string(text))])))
  }
  static func logical(_ record: CloudSecretRecord, parents: [String] = [], epoch: Int = 1) throws -> BackendArrivalW3Keys.Logical {
    .init(record: record, identity: .init(recordId: UUID().uuidString.lowercased(), versionId: UUID().uuidString.lowercased(),
      parents: parents, originDeviceId: device, modifiedAt: 147), keyEpoch: epoch,
      file: try .init(anchor: .deck, segments: ["keys", "logical", record.sourceId]))
  }
}

actor B3LocalKeys: CloudSecretsLocalKeyPort {
  private var current: CloudSecretsLocalKey?
  private var history: [Int: CloudSecretsLocalKey] = [:]
  private var seen: Int?
  func read() -> CloudSecretsLocalKey? { current }
  func saveVerified(_ key: CloudSecretsLocalKey) { current = key }
  func archive(_ key: CloudSecretsLocalKey) { history[key.epoch] = key }
  func archived(epoch: Int) -> CloudSecretsLocalKey? { history[epoch] }
  func seenCloudEpoch() -> Int? { seen }
  func saveSeenCloudEpoch(_ epoch: Int) { seen = epoch }
  func forgetHistory() { history.removeAll() }
  func lose() { current = nil }
}
struct B3NoDeviceIO: CloudDeviceKeyPort {
  func signDevicePayload(_ bytes: Data) throws -> Data { throw CloudFailure.unavailable }
  func deviceSharedSecret(peer: CloudPublicJWK) throws -> Data { throw CloudFailure.unavailable }
}
struct B3NoInteraction: CloudSecretsInteractionPort {
  func confirmWords(_ words: [String], positions: [Int]) throws -> CloudRecoveryConfirmation { throw CloudFailure.unavailable }
  func finishWords(succeeded: Bool) {}
  func recoveryWords() throws -> [String] { throw CloudFailure.unavailable }
  func allowDevice(_ display: CloudSecretsApprovalDisplay) throws -> Bool { throw CloudFailure.unavailable }
  func showMatchingCode(_ display: CloudSecretsApprovalDisplay) throws { throw CloudFailure.unavailable }
  func showTransferCode(_ display: CloudSecretsApprovalDisplay) throws { throw CloudFailure.unavailable }
  func confirmTransferCode(_ display: CloudSecretsApprovalDisplay) throws -> Bool { throw CloudFailure.unavailable }
  func dismiss() {}
  func finishApproval() {}
  func confirmReset() throws -> Bool { throw CloudFailure.unavailable }
}
actor B3Records: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
  nonisolated let sourceId: String
  nonisolated let inventoryRow = "I14"
  nonisolated let domain: CloudSecretsDomain
  let directory: URL
  var records: [CloudSecretRecord]
  private(set) var activations = 0
  private(set) var merges = 0
  private var suspended: B3Barrier?
  init(source: String, domain: CloudSecretsDomain, directory: URL, seed: [CloudSecretRecord] = []) {
    sourceId = source; self.domain = domain; self.directory = directory; records = seed
  }
  func use(keys: CloudSecretsStoreKeys?) { if keys != nil { activations += 1 } }
  func capture() -> [CloudSecretRecord] { records }
  func validate(_ record: CloudSecretRecord) throws {
    guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
  }
  func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    if let suspended { await suspended.arrive() }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try validate(record)
      if let old = records.first(where: { $0.recordId == record.recordId }) { return old == record ? .alreadyPresent : .keptBoth }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try BackendProjectSecretFilesStore.writePrivate(CloudWire.canonical(record), to: directory.appendingPathComponent("record"), root: directory)
      records.append(record); merges += 1
      return .applied
    }
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool {
    outcome == .keptBoth || records.contains(record)
  }
  func remove(_ record: CloudSecretRecord) throws -> Bool {
    try BackendArrivalW3Keys.withCurrentOwnerMutation {
      guard records.contains(record) else { return false }
      records.removeAll { $0 == record }; return true
    }
  }
  func replace(_ values: [CloudSecretRecord]) { records = values }
  func suspend(_ barrier: B3Barrier) { suspended = barrier }
}
actor B3Barrier {
  private var entered = false
  private var released = false
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []
  private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
  func arrive() async {
    entered = true
    let waiting = entryWaiters; entryWaiters = []; for waiter in waiting { waiter.resume() }
    if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
  }
  func waitForEntry() async { if !entered { await withCheckedContinuation { entryWaiters.append($0) } } }
  func release() { released = true; let waiting = releaseWaiters; releaseWaiters = []; for waiter in waiting { waiter.resume() } }
}
actor B3Outbox: CloudOutboxPort {
  private(set) var registrations: [String: Int] = [:]
  private(set) var adapters: [String: any CloudDomainAdapter] = [:]
  var barrier: B3Barrier?
  func holdRegistration(_ barrier: B3Barrier) { self.barrier = barrier }
  func register(adapter: any CloudDomainAdapter) async throws {
    if let barrier { await barrier.arrive() }
    let rows = try await adapter.sourceInventory()
    for row in rows { registrations[row.sourceId, default: 0] += 1; adapters[row.sourceId] = adapter }
  }
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) -> CloudLocalReceipt {
    .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1_800_000_000_000)
  }
  func coverage(sourceId: String) throws -> CloudCoverage { throw CloudFailure.unavailable }
  func flush() -> [CloudReceipt] { [] }
  func restoreProgress() throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
  func contextReady(projectId: String) throws -> CloudContextReady { throw CloudFailure.unavailable }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
  func pull() -> [CloudImportReceipt] { [] }
  func setPaused(_ paused: Bool) {}
}

@MainActor
final class ArrivalB3SecretsTests: XCTestCase {
  func testImportedIdentityParentsAuthorAndStampSurviveCaptureAndRestart() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let parent = UUID().uuidString.lowercased()
    let original = try B3Fixture.logical(B3Fixture.record(), parents: [parent])
    _ = try await fixture.saved.arrivalMerge(original)
    let file = original.file
    let captured = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    XCTAssertEqual(captured, [original])
    let replacement = B3Fixture.owner(fixture.records, directory: fixture.directory)
    await replacement.use(keys: try await fixture.content.storeKeys(label: "api", epoch: 1))
    let after = try await replacement.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    XCTAssertEqual(after, [original])
  }
  func testFirstLocalAdmissionIsDurableAndOnlyOnce() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let file = try PortablePath(anchor: .deck, segments: ["keys", "api"])
    let first = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    let second = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    XCTAssertEqual(first, second)
    XCTAssertNotNil(first.first.flatMap { UUID(uuidString: $0.identity.versionId) })
    let replacement = B3Fixture.owner(fixture.records, directory: fixture.directory)
    await replacement.use(keys: try await fixture.content.storeKeys(label: "api", epoch: 1))
    let third = try await replacement.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    XCTAssertEqual(first, third)
  }
  func testConflictingImportDoesNotBecomeTheLocalHead() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record("local")])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let file = try PortablePath(anchor: .deck, segments: ["keys", "api"])
    let before = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    let incoming = try B3Fixture.logical(B3Fixture.record("remote"))
    let result = try await fixture.saved.arrivalMerge(incoming)
    XCTAssertEqual(result, .keptBoth)
    let after = try await fixture.saved.arrivalKnown()
    XCTAssertEqual(before, after)
  }
  func testKeeperFailurePreventsRawActivation() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    await fixture.saved.arrivalFailSavesForFixture(true)
    do { _ = try await fixture.saved.arrivalMerge(B3Fixture.logical(B3Fixture.record())); XCTFail("keeper must refuse") }
    catch {}
    let actual1 = await fixture.records.merges
    XCTAssertEqual(actual1, 0)
  }
  func testAttachmentDetachRejectsTransitiveFinalWriteWhileAccountStaysCurrent() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let attachment = CloudArrivalWriteLifetime()
    let barrier = B3Barrier()
    await fixture.records.suspend(barrier)
    let original = try B3Fixture.logical(B3Fixture.record())
    let task = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: attachment)) {
        try await fixture.saved.arrivalMerge(original)
      }
    }
    await barrier.waitForEntry()
    attachment.invalidate()
    await barrier.release()
    do { _ = try await task.value; XCTFail("detached writer must refuse") } catch {}
    XCTAssertTrue(fixture.lifetime.isActive)
    let actual2 = await fixture.records.merges
    XCTAssertEqual(actual2, 0)
  }
  func testAccountRetirementRejectsTheSameFinalWriter() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let attachment = CloudArrivalWriteLifetime()
    let barrier = B3Barrier()
    await fixture.records.suspend(barrier)
    let original = try B3Fixture.logical(B3Fixture.record())
    let task = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: attachment)) {
        try await fixture.saved.arrivalMerge(original)
      }
    }
    await barrier.waitForEntry(); fixture.lifetime.invalidate(); await barrier.release()
    do { _ = try await task.value; XCTFail("retired account must refuse") } catch {}
    let actual3 = await fixture.records.merges
    XCTAssertEqual(actual3, 0)
  }
  func testNestedFinalMutationDoesNotRelockTheAccount() throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let value = try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try CloudArrivalWriteLifetime.$current.withValue(account) {
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
          try BackendArrivalW3Keys.withCurrentOwnerMutation { 42 }
        }
      }
    }
    XCTAssertEqual(value, 42)
  }
  func testLegacyMutationScopeStillHonoursItsAccountFence() throws {
    let lifetime = CloudArrivalWriteLifetime(); lifetime.invalidate()
    XCTAssertThrowsError(try CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try BackendArrivalW3Keys.withCurrentOwnerMutation { 1 }
    })
  }
  func testImmutableRawRoundTripsAndContainsNoPlaintextOnDisk() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bytes = Data("B3-fixture-raw-unique-value".utf8)
    let sealed = try await fixture.access.seal(bytes)
    let actual4 = try await fixture.access.open(sealed)
    XCTAssertEqual(actual4, bytes)
    let files = try FileManager.default.contentsOfDirectory(at: fixture.directory.appendingPathComponent("cloud-secret-conflicts"), includingPropertiesForKeys: nil)
    XCTAssertFalse(files.isEmpty)
    for file in files { XCTAssertNil(try Data(contentsOf: file).range(of: bytes)) }
  }
  func testRawHashMismatchRefusesBeforeReturningBytes() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let sealed = try await fixture.access.seal(Data("fixture".utf8))
    let bad = BackendArrivalKeys.Sealed(reference: sealed.reference, rawBytes: sealed.rawBytes, rawSha256: String(repeating: "0", count: 64))
    do { _ = try await fixture.access.open(bad); XCTFail("hash mismatch") } catch {}
  }
  func testRawLengthMismatchRefusesBeforeReturningBytes() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let sealed = try await fixture.access.seal(Data("fixture".utf8))
    let bad = BackendArrivalKeys.Sealed(reference: sealed.reference, rawBytes: sealed.rawBytes + 1, rawSha256: sealed.rawSha256)
    do { _ = try await fixture.access.open(bad); XCTFail("length mismatch") } catch {}
  }
  func testHistoricalEpochOpensWithoutReplacingCurrentRoot() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bytes = Data("epoch-one-fixture".utf8)
    let sealed = try await fixture.access.seal(bytes)
    let current5 = await fixture.local.read()
    let old = try XCTUnwrap(current5)
    await fixture.local.archive(old)
    await fixture.local.saveVerified(.init(subject: old.subject, deviceId: old.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 72, count: 32), recoveryPublicKey: old.recoveryPublicKey, acknowledged: true))
    let actual6 = try await fixture.access.open(sealed)
    XCTAssertEqual(actual6, bytes)
    let actual7 = await fixture.local.read()?.epoch
    XCTAssertEqual(actual7, 2)
  }
  func testUnavailableHistoricalEpochIsNotEmptyMaterial() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let sealed = try await fixture.access.seal(Data("epoch-one".utf8))
    let current8 = await fixture.local.read()
    let old = try XCTUnwrap(current8)
    await fixture.local.saveVerified(.init(subject: old.subject, deviceId: old.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 72, count: 32), recoveryPublicKey: old.recoveryPublicKey, acknowledged: true))
    do { _ = try await fixture.access.open(sealed); XCTFail("historical root is required") } catch {}
  }
  func testLargeRawUsesBoundedRangesAcrossThePartBoundary() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let count = Int64(CloudWire.maximumPlainChunkBytes + 31)
    let reads = B3RangeReads()
    let sealed = try await fixture.access.seal(byteCount: count) { offset, maximum in
      reads.add(offset, maximum)
      return Data(repeating: offset == 0 ? 9 : 23, count: maximum)
    }
    XCTAssertEqual(reads.count, 2)
    XCTAssertLessThanOrEqual(reads.maximum, CloudWire.maximumPlainChunkBytes)
    let range = try await fixture.access.read(sealed, offset: Int64(CloudWire.maximumPlainChunkBytes - 4), maximumBytes: 10)
    XCTAssertEqual(range, Data(repeating: 9, count: 4) + Data(repeating: 23, count: 6))
  }
  func testEmptyRawIsAuthenticatedAndRoundTrips() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let sealed = try await fixture.access.seal(Data())
    let actual9 = try await fixture.access.open(sealed)
    XCTAssertEqual(actual9, Data())
  }
  func testShortRangeReaderCannotCreateAnImmutableReference() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    do { _ = try await fixture.access.seal(byteCount: 10, read: { _, _ in Data() }); XCTFail("short read") } catch {}
  }
  func testCredentialURLIsLosslessAndReferenceStableAcrossAccessRequests() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let exact = "https://fixture-user:p%40ss@arrival.invalid/a%2Fb?x=1#piece"
    let reference = try await fixture.access.credentialReference(exactURL: exact)
    let again = try await fixture.graph.arrivalAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device,
      custody: fixture.custody, lifetime: fixture.lifetime, check: {}, root: { _ in fixture.root })
    XCTAssertTrue(again === fixture.access)
    let actual10 = try await again.credentialReference(exactURL: exact)
    XCTAssertEqual(actual10, reference)
    let record = try await again.credential(reference: reference)
    XCTAssertEqual(record.payload.raw["exactURL"].string, exact)
    XCTAssertFalse(reference.contains("fixture-user"))
  }
  func testImportedRawReferenceKeepsItsOriginalHashAndLength() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bytes = Data("imported-fixture-material".utf8)
    let original = BackendArrivalKeys.Sealed(reference: String(repeating: "a", count: 64), rawBytes: Int64(bytes.count), rawSha256: BackendArrivalKeys.Disk.hash(bytes))
    try await fixture.access.retainOriginal(original, bytes: bytes)
    let actual11 = try await fixture.access.open(original)
    XCTAssertEqual(actual11, bytes)
    try await fixture.access.retainOriginal(original, bytes: bytes)
  }
  func testSameImportedReferenceCannotNameDifferentBytes() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bytes = Data("fixture-a".utf8), other = Data("fixture-b".utf8)
    let original = BackendArrivalKeys.Sealed(reference: String(repeating: "b", count: 64), rawBytes: Int64(bytes.count), rawSha256: BackendArrivalKeys.Disk.hash(bytes))
    try await fixture.access.retainOriginal(original, bytes: bytes)
    let bad = BackendArrivalKeys.Sealed(reference: original.reference, rawBytes: Int64(other.count), rawSha256: BackendArrivalKeys.Disk.hash(other))
    do { try await fixture.access.retainOriginal(bad, bytes: other); XCTFail("immutable original changed") } catch {}
    let actual12 = try await fixture.access.open(original)
    XCTAssertEqual(actual12, bytes)
  }
  func testPlaintextCannotEnterTheCiphertextKeeper() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    do { _ = try await fixture.custody.arrivalRetain(Data("not an envelope".utf8)); XCTFail("plaintext keeper write") } catch {}
  }
  func testAccountSwitchRejectsRawAndCredentialReads() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let sealed = try await fixture.access.seal(Data("fixture".utf8))
    fixture.lifetime.invalidate()
    do { _ = try await fixture.access.open(sealed); XCTFail("retired raw access") } catch {}
    do { _ = try await fixture.access.credentialReference(exactURL: "https://arrival.invalid"); XCTFail("retired credential access") } catch {}
  }
  func testPrivateKeeperValidatesDirectoryAndFileModes() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    _ = try await fixture.access.seal(Data("fixture".utf8))
    let directory = fixture.directory.appendingPathComponent("cloud-secret-conflicts")
    let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
    XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
      let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
      XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }
  }
  func testPrivateKeeperRefusesASymbolicLinkRoot() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let target = fixture.directory.appendingPathComponent("target")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let link = fixture.directory.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    XCTAssertThrowsError(try BackendProjectSecretFilesStore.writePrivate(Data("fixture".utf8), to: link.appendingPathComponent("value"), root: link))
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
  }
  func testActualProjectSecretWriterRejectsDetachAfterItsAwait() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let project = try await B3ProjectFixture.make(fixture)
    let originals = try await project.owner.capture()
    let original = try XCTUnwrap(originals.first)
    let bytes = Data("B3_PROJECT_FIXTURE=changed\n".utf8)
    let keys = try await fixture.content.storeKeys(label: project.owner.sourceId, epoch: 1)
    let incoming = CloudSecretRecord(sourceId: original.sourceId, recordId: original.recordId, domain: original.domain,
      payload: .init(original.payload.raw.setting("data", .string(bytes.base64EncodedString()))
        .setting("mark", .string(keys.shared(Data("content\n".utf8) + bytes)))
        .setting("base", original.payload.raw["mark"]).setting("at", .number(1_800_000_000_100))))
    let barrier = B3Barrier(), attachment = CloudArrivalWriteLifetime()
    await project.projects.hold(barrier)
    let task = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: attachment)) {
        try await project.owner.merge(incoming)
      }
    }
    await barrier.waitForEntry(); attachment.invalidate(); await barrier.release()
    do { _ = try await task.value; XCTFail("actual project commit crossed detach") } catch {}
    XCTAssertTrue(fixture.lifetime.isActive)
    XCTAssertEqual(try Data(contentsOf: project.file), Data("B3_PROJECT_FIXTURE=original\n".utf8))
  }
  func testActualProjectKeeperPreservesAnImportedOriginalAcrossCapture() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let project = try await B3ProjectFixture.make(fixture)
    let originals = try await project.owner.capture()
    let captured = try XCTUnwrap(originals.first)
    let original = try B3Fixture.logical(captured, parents: [UUID().uuidString.lowercased()])
    _ = try await project.owner.arrivalMerge(original)
    let after = try await project.owner.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: original.file)
    XCTAssertEqual(after, [original])
  }
  func testKnownOriginalSurvivesALocalHandDeleteAndItsDurableMark() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let file = try PortablePath(anchor: .deck, segments: ["keys", "api"])
    let before = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    await fixture.records.replace([])
    try await fixture.saved.arrivalMarkForFixture("item", mark: .notOnThisMac)
    let known = try await fixture.saved.arrivalKnown()
    XCTAssertEqual(known, before)
    let disposition = try await fixture.saved.arrivalDisposition("item")
    XCTAssertEqual(disposition, .notOnThisDevice)
    let removals = try await fixture.saved.captureRemovals()
    XCTAssertTrue(removals.isEmpty)
  }
  func testOnlyHereMarkDoesNotInventACloudRemoval() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let file = try PortablePath(anchor: .deck, segments: ["keys", "api"])
    let original = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: file)
    try await fixture.saved.arrivalMarkForFixture("item", mark: .onlyOnThisMac)
    let known = try await fixture.saved.arrivalKnown()
    let removals = try await fixture.saved.captureRemovals()
    XCTAssertEqual(known, original)
    XCTAssertTrue(removals.isEmpty)
  }
  func testRawPartHistoricalEpochMustMatchItsSealedManifest() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bytes = Data("historical-part-fixture".utf8)
    let wrongPart = try CloudSecretsCrypto.sealContent(bytes, root: fixture.root, sub: B3Fixture.subject.sub,
      blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: 2)
    let part = try await fixture.custody.arrivalRetain(CloudWire.canonical(wrongPart))
    let raw = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1, bytes: Int64(bytes.count),
      sha256: BackendArrivalKeys.Disk.hash(bytes), parts: [part])
    let manifest = try await fixture.content.seal(CloudWire.canonical(raw), blobId: UUID().uuidString.lowercased(),
      storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
    let reference = try await fixture.custody.arrivalRetain(CloudWire.canonical(manifest))
    do {
      _ = try await fixture.access.open(.init(reference: reference, rawBytes: Int64(bytes.count), rawSha256: raw.sha256))
      XCTFail("part epoch differs from immutable manifest")
    } catch {}
  }
  func testForeignAccountRawManifestIsRefused() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let raw = BackendArrivalB3SecretAccess.Raw(subject: .init(issuer: B3Fixture.subject.issuer, sub: "foreign-fixture"),
      epoch: 1, bytes: 0, sha256: BackendArrivalKeys.Disk.hash(Data()), parts: [String(repeating: "c", count: 64)])
    let manifest = try await fixture.content.seal(CloudWire.canonical(raw), blobId: UUID().uuidString.lowercased(),
      storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
    let reference = try await fixture.custody.arrivalRetain(CloudWire.canonical(manifest))
    do { _ = try await fixture.access.open(.init(reference: reference, rawBytes: 0, rawSha256: raw.sha256)); XCTFail("foreign manifest") } catch {}
  }

  func testStaleCatalogDuringCaptureRejectsTheWholeCut() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let originals = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", "api"]))
    let original = try XCTUnwrap(originals.first)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let index = try await B3SignedIndex.make(fixture, entries: [entry])
    let barrier = B3Barrier()
    let bound = try await B3SessionFixture.make(fixture, captureBarrier: barrier)
    let task = Task { try await bound.session.snapshot(projectId: nil, kind: "keys") }
    await barrier.waitForEntry()
    try await bound.session.catalog(index, result: nil)
    await barrier.release()
    do { _ = try await task.value; XCTFail("catalog changed during capture") } catch {}
    await bound.session.stop()
  }
  func testStoppingW3DoesNotInvalidateTheSharedAccount() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bound = try await B3SessionFixture.make(fixture)
    await bound.session.stop()
    XCTAssertTrue(fixture.lifetime.isActive)
    do { _ = try await bound.session.snapshot(projectId: nil, kind: "keys"); XCTFail("stopped W3") } catch {}
  }
  func testStoppingW3RejectsItsTransitiveFinalSecretWrite() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bound = try await B3SessionFixture.make(fixture)
    let original = try B3Fixture.logical(B3Fixture.record())
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let bytes = try CloudWire.canonical(package)
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: bytes)
    try await bound.session.stage(entry: entry)
    try await bound.session.write(entry: entry, offset: .zero, bytes: bytes)
    let barrier = B3Barrier()
    await fixture.records.suspend(barrier)
    let task = Task { try await bound.session.verifyAndCommit(entry: entry) }
    await barrier.waitForEntry()
    await bound.session.stop()
    await barrier.release()
    do { _ = try await task.value; XCTFail("W3 attachment retired before final write") } catch {}
    let writes = await fixture.records.merges
    XCTAssertEqual(writes, 0)
    XCTAssertTrue(fixture.lifetime.isActive)
  }
  func testScopedRetryChecksTheSameGrantWithoutReadingBin() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bound = try await B3SessionFixture.make(fixture)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "fixture" },
      session: { _, _ in .object([]) }, runnableProject: { _, _ in "fixture" }, rpc: { _ in throw CloudFailure.unavailable },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let definitions = try await bound.session.tools(access: access)
    let tool = try XCTUnwrap(definitions.first { $0.id.hasSuffix("retry") })
    let call = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
      attended: true, allowedTools: [tool.id], allowedTiers: [.read, .act], cancellation: BackendMCPCancellation())
    _ = try await tool.handler(call, .object([]))
    let retries = await bound.calls.retries, binReads = await bound.calls.binReads
    XCTAssertEqual(retries, 1)
    XCTAssertEqual(binReads, 0)
    await bound.session.stop()
  }
  func testGrantChangeDuringApprovalRefusesRetryBeforeAnyBinRead() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let bound = try await B3SessionFixture.make(fixture)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "fixture" },
      session: { _, _ in .object([]) }, runnableProject: { _, _ in "fixture" }, rpc: { _ in throw CloudFailure.unavailable },
      authorize: { _, _, _, _, _, _ in await bound.calls.changeScope() }, record: { _, _, _, _ in })
    let definitions = try await bound.session.tools(access: access)
    let tool = try XCTUnwrap(definitions.first { $0.id.hasSuffix("retry") })
    let call = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
      attended: true, allowedTools: [tool.id], allowedTiers: [.read, .act], cancellation: BackendMCPCancellation())
    do { _ = try await tool.handler(call, .object([])); XCTFail("changed grant") } catch {}
    let retries = await bound.calls.retries, binReads = await bound.calls.binReads
    XCTAssertEqual(retries, 0)
    XCTAssertEqual(binReads, 0)
    await bound.session.stop()
  }
  func testVerifiedPublicationReceiptIsRetainedAcrossKeeperRestart() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await fixture.saved.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let index = try await B3SignedIndex.make(fixture, entries: [entry])
    XCTAssertNotNil(index.publication)
    try await fixture.saved.arrivalCatalog(index)
    let replacement = B3Fixture.owner(fixture.records, directory: fixture.directory)
    await replacement.use(keys: try await fixture.content.storeKeys(label: "api", epoch: 1))
    let receipt = try await replacement.arrivalPublication(original.identity.versionId)
    XCTAssertEqual(receipt, index.publication)
    let captured = try await replacement.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: original.file)
    XCTAssertEqual(captured, [original])
  }
  func testDeletePersistsTheExactPendingActionBeforeReturning() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await fixture.saved.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let items = try await fixture.saved.items()
    let actor = CloudDeleteActor(by: .ai, mac: B3Fixture.device, macName: "Fixture Mac", session: "fixture-session",
      agent: "Fixture agent", at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    let lease = BackendArrivalW8Delete.Lease(account: fixture.lifetime, attachment: CloudArrivalWriteLifetime())
    _ = try await fixture.saved.arrivalW8Perform(.delete(items, [entry], .everywhere, actor), lease: lease)
    let pendingAnswer = try await fixture.saved.arrivalW8Perform(.pending, lease: lease)
    guard case .pending(let pending) = pendingAnswer else { return XCTFail("pending answer") }
    XCTAssertEqual(pending.count, 1)
    XCTAssertEqual(pending.first?.entries.first?.parents, [entry.versionId])
    XCTAssertEqual(pending.first?.intent.group, actor.group)
    let current = await fixture.records.capture()
    XCTAssertTrue(current.isEmpty)
    let replacement = B3Fixture.owner(fixture.records, directory: fixture.directory)
    await replacement.use(keys: try await fixture.content.storeKeys(label: "api", epoch: 1))
    guard case .pending(let reopened) = try await replacement.arrivalW8Perform(.pending, lease: lease) else { return XCTFail("reopened pending") }
    XCTAssertEqual(reopened, pending)
  }
  func testKeeperFailurePreventsAnArrivalDelete() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await fixture.saved.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let items = try await fixture.saved.items()
    let actor = CloudDeleteActor(by: .person, mac: B3Fixture.device, macName: "Fixture Mac",
      at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    await fixture.saved.arrivalFailSavesForFixture(true)
    do {
      _ = try await fixture.saved.arrivalW8Perform(.delete(items, [entry], .everywhere, actor),
        lease: .init(account: fixture.lifetime, attachment: CloudArrivalWriteLifetime()))
      XCTFail("failed sealed pending must prevent removal")
    } catch {}
    let current = await fixture.records.capture()
    XCTAssertEqual(current, [original.record])
  }
  func testReceiveSideRemovalRefusesUnverifiedTimeAndGeneration() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await fixture.saved.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let intent = CloudDeleteIntent(place: entry.recordId, scope: .everywhere, by: .person, mac: B3Fixture.device,
      at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    do {
      _ = try await fixture.saved.arrivalW8Perform(.removeVerified(entry, intent, ArrivalCounter(2), 1_800_000_000_002),
        lease: .init(account: fixture.lifetime, attachment: CloudArrivalWriteLifetime()))
      XCTFail("no receiver-verified publication context")
    } catch {}
    let current = await fixture.records.capture()
    XCTAssertEqual(current, [original.record])
  }

  func testVerifiedReceiveSideRemovalUsesAuthenticatedServiceTime() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let original = try B3Fixture.logical(B3Fixture.record())
    _ = try await fixture.saved.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let actor = CloudDeleteActor(by: .person, mac: B3Fixture.device, macName: "Fixture Mac",
      at: 1_799_000_000_000, group: UUID().uuidString.lowercased())
    let deletion = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor)
    let verified = try await B3SignedIndex.make(fixture, entries: deletion.entries, generation: 2, deleteIntent: deletion.intent)
    let publication = try XCTUnwrap(verified.publication)
    let acceptedAt = try XCTUnwrap(publication.committedAt)
    try await fixture.saved.arrivalCatalog(verified)
    let intent = actor.intent(place: try BackendArrivalW8Delete.deletionPlace(entry), scope: .everywhere)
    _ = try await fixture.saved.arrivalW8Perform(.removeVerified(entry, intent, verified.generation, acceptedAt),
      lease: .init(account: fixture.lifetime, attachment: CloudArrivalWriteLifetime()))
    let dates = try await fixture.saved.arrivalBinDatesForFixture()
    XCTAssertEqual(dates.first?.accepted, acceptedAt)
    XCTAssertEqual(dates.first?.until, acceptedAt + CloudBinGroup.retentionMilliseconds)
    let current = await fixture.records.capture()
    XCTAssertTrue(current.isEmpty)
  }

  func testNestedLegacyFinalMutationKeepsItsOriginalFenceWithoutRelocking() throws {
    let account = CloudArrivalWriteLifetime()
    let result = try CloudArrivalWriteLifetime.$current.withValue(account) {
      try BackendArrivalW3Keys.withCurrentOwnerMutation {
        try BackendArrivalW3Keys.withCurrentOwnerMutation { 7 }
      }
    }
    XCTAssertEqual(result, 7)
  }
  func testRetiredGraphFenceRefusesFinalWriteWhileAccountRemainsCurrent() throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), graph = CloudArrivalWriteLifetime()
    graph.invalidate()
    XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try BackendArrivalW3Keys.$additionalOwnerFences.withValue([graph]) {
        try BackendArrivalW3Keys.withCurrentOwnerMutation { 1 }
      }
    })
    XCTAssertTrue(account.isActive)
  }
  func testDamagedOriginalsCannotBecomeFirstAdmissionAfterReactivation() async throws {
    let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let path = try PortablePath(anchor: .deck, segments: ["keys", "api"])
    _ = try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: path)
    let keys = try await fixture.content.storeKeys(label: "api", epoch: 1)
    let slot = keys.shared(Data("delete-rule\napi".utf8))
    let file = fixture.directory.appendingPathComponent("sealed-bin").appendingPathComponent(slot + ".sealed")
    try Data("damaged synthetic keeper".utf8).write(to: file)
    let reopened = B3Fixture.owner(fixture.records, directory: fixture.directory)
    await reopened.use(keys: keys)
    do { _ = try await reopened.arrivalKnown(); XCTFail("damaged originals") } catch {}
    await reopened.use(keys: nil)
    await reopened.use(keys: keys)
    do { _ = try await reopened.arrivalCapture(deviceId: B3Fixture.device, epoch: 1, file: path); XCTFail("must not mint replacements") } catch {}
  }
  func testBrowserOriginalIdentityMatchesTheExistingLoginIdentity() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (records, keeper) = fixture.browser()
    let record = CloudSecretRecord(sourceId: keeper.sourceId, recordId: "fixture-login-identity", domain: CloudSecretsDomain.browserPassword.rawValue,
      payload: .init(.object([.init("fixture", .string("synthetic"))])))
    await records.replace([record])
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    let originals = try await keeper.arrivalCapture(deviceId: B3Fixture.device, epoch: 1,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", keeper.sourceId]))
    XCTAssertEqual(originals.first?.identity.recordId, record.recordId)
  }

}
final class B3RangeReads: @unchecked Sendable {
  private let lock = NSLock()
  private var calls: [(Int64, Int)] = []
  func add(_ offset: Int64, _ count: Int) { lock.withLock { calls.append((offset, count)) } }
  var count: Int { lock.withLock { calls.count } }
  var maximum: Int { lock.withLock { calls.map(\.1).max() ?? 0 } }
}

extension BackendProjectSecretFilesSavedDeleteOwner {
  func arrivalFailSavesForFixture(_ value: Bool) { keeper.failSaves = value }
}

extension BackendProjectSecretFilesSavedDeleteOwner {
  func arrivalMarkForFixture(_ id: String, mark: CloudLocalMark) throws { try keeper.mark(id, mark, at: 1_800_000_000_000) }
}
struct B3ProjectFixture: Sendable {
  let owner: BackendProjectSecretFilesStore
  let file: URL
  let projects: B3ProjectRows
  static func make(_ fixture: B3Fixture) async throws -> Self {
    let folder = fixture.directory.appendingPathComponent("registered-project", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("fixture project".utf8).write(to: folder.appendingPathComponent("README.md"))
    let file = folder.appendingPathComponent(".env")
    try Data("B3_PROJECT_FIXTURE=original\n".utf8).write(to: file)
    let rows = B3ProjectRows([.init(id: UUID().uuidString.lowercased(), name: "Fixture project", folders: [folder.path])])
    let owner = BackendProjectSecretFilesStore(stateRoot: fixture.directory.appendingPathComponent("project-state"),
      projects: { await rows.read() }, deviceName: { "Fixture Mac" }, gate: { .open },
      home: fixture.directory.appendingPathComponent("synthetic-home").path, deleteGate: { true })
    await owner.use(keys: try await fixture.content.storeKeys(label: owner.sourceId, epoch: 1))
    try await owner.arrivalConfigure(deviceId: B3Fixture.device)
    return .init(owner: owner, file: file, projects: rows)
  }
}
actor B3ProjectRows {
  let rows: [BackendProjectSecretFilesStore.Project]
  private var barrier: B3Barrier?
  init(_ rows: [BackendProjectSecretFilesStore.Project]) { self.rows = rows }
  func hold(_ barrier: B3Barrier) { self.barrier = barrier }
  func read() async -> [BackendProjectSecretFilesStore.Project] {
    if let barrier { await barrier.arrive() }
    return rows
  }
}

struct B3SessionFixture: Sendable {
  let session: BackendArrivalW3Keys.Session
  let calls: B3SessionCalls
  static func make(_ fixture: B3Fixture, captureBarrier: B3Barrier? = nil) async throws -> Self {
    let calls = B3SessionCalls()
    let home = try BackendArrivalPaths.Anchor(identity: .init(anchor: .home), localPath: fixture.directory.path)
    let deck = try BackendArrivalPaths.Anchor(identity: .init(anchor: .deck), localPath: fixture.directory.path)
    let paths = try BackendArrivalPaths(anchors: [home, deck])
    let capture = BackendArrivalKeys.CapturePorts(disposition: { _ in throw CloudFailure.unavailable },
      seal: { _ in throw CloudFailure.unavailable }, identity: { _, _ in throw CloudFailure.unavailable })
    let signing = BackendArrivalW3Keys.SigningOwner(capture: .init(discover: { .init(candidates: []) },
      disposition: { _ in throw CloudFailure.unavailable }, export: { _ in throw CloudFailure.unavailable },
      seal: { _ in throw CloudFailure.unavailable }, identity: { _, _ in throw CloudFailure.unavailable }),
      place: .init(paths: paths, disposition: { _ in throw CloudFailure.unavailable }, retain: { _ in throw CloudFailure.unavailable },
        withWriter: { _ in throw CloudFailure.unavailable }, exists: { _ in throw CloudFailure.unavailable },
        managedPassword: { _ in throw CloudFailure.unavailable }, createIsolated: { _, _ in throw CloudFailure.unavailable },
        open: { _ in throw CloudFailure.unavailable }, materializePassword: { _ in throw CloudFailure.unavailable },
        secure: { _, _ in throw CloudFailure.unavailable }, stage: { _ in throw CloudFailure.unavailable },
        discard: { _ in }, security: { _ in throw CloudFailure.unavailable }))
    let provisioning = BackendArrivalW3Keys.ProvisioningOwner(capture: .init(discover: { .init(files: []) }, keys: capture),
      place: .init(paths: paths, disposition: { _ in throw CloudFailure.unavailable }, withWriter: { _ in throw CloudFailure.unavailable },
        retain: { _ in throw CloudFailure.unavailable }, open: { _ in throw CloudFailure.unavailable },
        commit: { _, _, _ in throw CloudFailure.unavailable }))
    let logical = BackendArrivalW3Keys.LogicalOwner(owner: .init(saved: fixture.saved), capture: {
      if let captureBarrier { await captureBarrier.arrive() }
      return try await fixture.saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1,
        file: PortablePath(anchor: .deck, segments: ["keys", "logical", "api"]))
    }, disposition: { try await fixture.saved.arrivalDisposition($0.record.recordId) },
      withWriter: { try await fixture.saved.arrivalWithWriter($0) }, mergeOriginal: { try await fixture.saved.arrivalMerge($0) })
    let bindings = BackendArrivalW3Keys.Bindings(loose: .init(discover: { .init(locations: [], waiting: [], excluded: 0) },
      capture: capture, place: .init(paths: paths, disposition: { _ in throw CloudFailure.unavailable },
        retain: { _ in throw CloudFailure.unavailable }, commit: { _, _ in throw CloudFailure.unavailable }),
      withWriter: { _ in throw CloudFailure.unavailable }), signing: signing, provisioning: provisioning, logical: [logical],
      known: { try await fixture.saved.arrivalKnown().map { .logical($0) } }, open: { try await fixture.access.open($0) },
      retain: { package in
        guard case .logical(let original) = package.value else { throw CloudFailure.unavailable }
        try await fixture.saved.arrivalRetain(original)
      }, disposition: { _ in .required }, entryDisposition: { _ in .required },
      catalog: { _, _ in }, changes: { .init(events: AsyncStream { $0.finish() }, stop: {}) }, detach: {},
      manual: .init(owners: { await calls.binRead(); throw CloudFailure.unavailable },
        contents: { await calls.binRead(); throw CloudFailure.unavailable }),
      toolScope: { _, _ in await calls.scope() }, toolRetry: { _, scope in try await calls.retry(scope) })
    let session = BackendArrivalW3Keys.Session(bindings: bindings, lifetime: fixture.lifetime,
      check: { try fixture.lifetime.check() }, unlock: { 1 }, changed: {})
    return .init(session: session, calls: calls)
  }
}
actor B3SessionCalls {
  private(set) var binReads = 0
  private(set) var retries = 0
  private var revision = "grant-1"
  func binRead() { binReads += 1 }
  func scope() -> BackendArrivalW3Keys.ToolScope { .init(revision: revision, records: []) }
  func changeScope() { revision = "grant-2" }
  func retry(_ expected: BackendArrivalW3Keys.ToolScope) throws {
    guard expected == scope() else { throw CancellationError() }
    retries += 1
  }
}

struct B3SignedIndex {
  static func make(_ fixture: B3Fixture, entries: [ArrivalEntry], generation: Int64 = 1,
    deleteIntent: ArrivalDeleteIntent? = nil) async throws -> ArrivalVerifiedIndex {
    let key = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
    let summary = try ArrivalWholeSetProof.records(entries.filter { $0.removed == nil })
    let branch = ArrivalInventoryLeaf(id: "keys", summary: summary)
    let inventory = ArrivalInventory(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes),
      root: try ArrivalWholeSetProof.branches([branch]).root,
      kinds: [.init(kind: "keys", items: try .init(summary.count), bytes: try .init(summary.bytes), root: summary.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(generation), parentGenerations: [try .init(generation - 1)],
      scanComplete: true, kindRoots: .init(.object([])), counts: .init(.object([])), bytes: try .init(summary.bytes))
    var document = try CloudArrivalWire.encode(header)
    document.append(10)
    for entry in entries.sorted(by: { $0.recordId < $1.recordId }) {
      document.append(try CloudArrivalWire.encode(entry)); document.append(10)
    }
    let source = document
    let bytes = B3IndexBytes()
    let bundle = CloudArrivalBundle(context: .init(subject: B3Fixture.subject.sub, projectId: nil, kind: "keys",
      storageClass: .secrets, keyEpoch: 1, createdBy: B3Fixture.device, createdAt: 147, format: CloudArrivalWire.indexFormat))
    let descriptor = try await bundle.sealIndex(rootKey: fixture.root,
      signer: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
        let start = Int(offset)
        return source.subdata(in: start..<min(source.count, start + maximum))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { part, data in await bytes.put(part.n, data) })
    let descriptorHash = try CloudArrivalWire.descriptorHash(descriptor)
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: try .init(generation - 1), descriptorHash: descriptorHash, indexBundleIds: [descriptor.bundleId],
      inventory: inventory, signature: "", deleteIntent: deleteIntent)
    let signature = try key.signature(for: CloudArrivalWire.indexSignatureMessage(subject: B3Fixture.subject.sub, request: request))
    let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(generation), descriptorHash: descriptorHash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: B3Fixture.device,
      signature: CloudSecretsCrypto.encode(signature.rawRepresentation), deleteIntent: deleteIntent, publisherSignPublicJwk: publicKey,
      committedAt: 1_800_000_000_000 + generation)
    let parts = B3IndexParts(descriptorValue: descriptor, author: publicKey, bytes: await bytes.values)
    let receiver = CloudArrivalReceiver(subject: B3Fixture.subject.sub, parts: parts, trust: B3NoRoster(),
      unlock: B3IndexRoot(root: fixture.root), placement: B3NoPlacement())
    return try await receiver.readAccountCatalog(answer)
  }
}
actor B3IndexBytes {
  private(set) var values: [Int: Data] = [:]
  func put(_ part: Int, _ bytes: Data) { values[part] = bytes }
}
struct B3IndexParts: ArrivalReceivePartPort {
  let descriptorValue: ArrivalDescriptor
  let author: CloudPublicJWK
  let bytes: [Int: Data]
  func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptorValue.bundleId else { throw CloudFailure.unavailable }
    return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(descriptorValue),
      descriptor: descriptorValue, authorSignPublicJwk: author)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
    guard descriptor == descriptorValue, let bytes = bytes[partNumber] else { throw CloudFailure.unavailable }
    return bytes
  }
}
struct B3NoRoster: ArrivalReceiveTrustPort {
  func authorKey(deviceId: String) throws -> CloudPublicJWK { throw CloudFailure.unavailable }
}
struct B3IndexRoot: ArrivalUnlockPort {
  let root: Data
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
    guard storageClass == .secrets, keyEpoch == 1 else { throw CloudFailure.secretsLocked }
    return root
  }
}
struct B3NoPlacement: ArrivalPlacementPort {
  func stage(entry: ArrivalEntry) throws { throw CloudFailure.unavailable }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw CloudFailure.unavailable }
  func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw CloudFailure.unavailable }
  func abandon(entry: ArrivalEntry) throws {}
}

extension BackendProjectSecretFilesSavedDeleteOwner {
  func arrivalBinDatesForFixture() throws -> [(accepted: Int64?, until: Int64)] {
    try keeper.entries(now: 1_800_000_000_000).map { ($0.binnedAt, $0.until) }
  }
}
