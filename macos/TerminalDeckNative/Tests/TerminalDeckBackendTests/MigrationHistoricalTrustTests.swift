import Foundation
import CryptoKit
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MigrationHistoricalTrustTests {
  let subject = CloudSubject(issuer: "https://fixture.invalid", sub: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
  let oldID = "10000000-0000-4000-8000-00000000000a"
  let newID = "10000000-0000-4000-8000-00000000000b"
  private func key() -> CloudPublicJWK {
    let bytes = P256.Signing.PrivateKey().publicKey.x963Representation
    return .init(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(bytes[1..<33])),
      y: BackendCloudAccountIdentity.base64(Data(bytes[33..<65])))
  }
  private func device(_ id: String, key: CloudPublicJWK, revoked: Bool = false, registered: Int64? = 100) -> CloudDevice {
    .init(deviceId: id, label: "Fixture Mac", platform: .macos, appVersion: "fixture", status: revoked ? .revoked : .active,
      secretsApproved: false, lastSeenAt: 900, signPublicJwk: key, wrapPublicJwk: key, registeredAt: registered)
  }
  @Test func newMacRecoversOnlyHistoryBeforeTheAccountRemovalWithoutTrustingTheDevice() async throws {
    let slot = CloudTrustFixtureSlot(), key = key()
    let store = BackendCloudTrustStore(subject: subject, slot: slot.port(), pressRefused: { false })
    var old = device(oldID, key: key, revoked: true); old.removedAt = 1_000
    #expect(try await store.rememberHistoricalDevices([old]) == [oldID])
    let historical = try #require(await store.historicalSigningKey(deviceId: oldID))
    #expect(historical.key == key)
    #expect(historical.permits(999))
    #expect(!historical.permits(1_000))
    #expect(!historical.permits(1_001))
    #expect(!historical.permits(99))
    #expect(!historical.permits(nil))
    #expect(await store.trustedSigningKey(deviceId: oldID) == nil)
    #expect(slot.writes() == 0, "recovering a history key never adds a current trusted entry")
    await store.clearHistoricalDevices()
    #expect(await store.historicalSigningKey(deviceId: oldID) == nil)
  }
  @Test func replacementUsesTheReplacementRegistrationTimeAndMissingBoundariesStayHeld() async throws {
    let store = BackendCloudTrustStore(subject: subject, slot: CloudTrustFixtureSlot().port(), pressRefused: { false })
    var old = device(oldID, key: key()); old.supersededBy = newID
    let replacement = device(newID, key: key(), registered: 1_000)
    #expect(try await store.rememberHistoricalDevices([old]).isEmpty)
    #expect(try await store.rememberHistoricalDevices([old, replacement]) == [oldID])
    let historical = try #require(await store.historicalSigningKey(deviceId: oldID))
    #expect(historical.permits(999))
    #expect(!historical.permits(1_000))
    var missing = device(oldID, key: key(), revoked: true, registered: nil)
    #expect(try await store.rememberHistoricalDevices([missing]).isEmpty)
    #expect(await store.historicalSigningKey(deviceId: oldID) == nil)
    // The service's earlier registrations may lack their added date. A real removal boundary still bounds history.
    missing.removedAt = 1_000
    #expect(try await store.rememberHistoricalDevices([missing]) == [oldID])
  }
  @Test func changedOrDuplicatedKeyNeverAuthenticatesHistoryAndCurrentTrustIsUnchanged() async throws {
    let slot = CloudTrustFixtureSlot(), known = key()
    let store = BackendCloudTrustStore(subject: subject, slot: slot.port(), pressRefused: { false })
    try await store.addSelf(.init(deviceId: oldID, label: "Fixture Mac", platform: .macos, appVersion: "fixture",
      signPublicJwk: known, wrapPublicJwk: known))
    var changed = device(oldID, key: key(), revoked: true); changed.removedAt = 1_000
    #expect(try await store.rememberHistoricalDevices([changed]).isEmpty)
    #expect(await store.historicalSigningKey(deviceId: oldID) == nil)
    #expect(await store.trustedSigningKey(deviceId: oldID) == known)
    var same = device(oldID, key: known, revoked: true); same.removedAt = 1_000
    #expect(try await store.rememberHistoricalDevices([same, same]).isEmpty)
    let duplicateKey = device(newID, key: known)
    #expect(try await store.rememberHistoricalDevices([same, duplicateKey]).isEmpty)
    let saved = slot.bytes(), writes = slot.writes()
    #expect(try await store.rememberHistoricalDevices([same]) == [oldID])
    #expect(await store.trustedSigningKey(deviceId: oldID) == known)
    #expect(slot.bytes() == saved)
    #expect(slot.writes() == writes)
  }
  @Test func everyReportedRetirementNeedsAValidDateAndTheEarliestWins() async throws {
    let store = BackendCloudTrustStore(subject: subject, slot: CloudTrustFixtureSlot().port(), pressRefused: { false })
    var old = device(oldID, key: key(), revoked: true); old.supersededBy = newID
    let replacement = device(newID, key: key(), registered: 800)
    // The service's shape of a new sign-in on the same machine (removed, replaced, no removal date): the replacement bounds it.
    #expect(try await store.rememberHistoricalDevices([old, replacement]) == [oldID])
    #expect(await store.historicalSigningKey(deviceId: oldID)?.stoppedAt == 800)
    // Removed, not replaced and without a date: nothing bounds it.
    #expect(try await store.rememberHistoricalDevices([device(oldID, key: key(), revoked: true)]).isEmpty)
    old.removedAt = 1_000
    // A removal date cannot cover a missing replacement date either.
    #expect(try await store.rememberHistoricalDevices([old]).isEmpty)
    #expect(try await store.rememberHistoricalDevices([old, device(newID, key: key(), registered: nil)]).isEmpty)
    #expect(try await store.rememberHistoricalDevices([old, device(newID, key: key(), registered: 0)]).isEmpty)
    #expect(try await store.rememberHistoricalDevices([old, replacement]) == [oldID])
    let historical = try #require(await store.historicalSigningKey(deviceId: oldID))
    #expect(historical.permits(799))
    #expect(!historical.permits(800))
    #expect(!historical.permits(900), "a pack before removal but after replacement stays held")
    old.removedAt = 700
    #expect(try await store.rememberHistoricalDevices([old, replacement]) == [oldID])
    #expect(await store.historicalSigningKey(deviceId: oldID)?.stoppedAt == 700)
  }
  /// The working registration of a machine can be older than the abandoned one it replaced: the replacement's own time counts.
  @Test func theServicesReplacementTimeBoundsARowReplacedByAnOlderRegistration() async throws {
    let store = BackendCloudTrustStore(subject: subject, slot: CloudTrustFixtureSlot().port(), pressRefused: { false })
    var old = device(oldID, key: key(), revoked: true, registered: 500); old.supersededBy = newID
    let working = device(newID, key: key(), registered: 100)
    #expect(try await store.rememberHistoricalDevices([old, working]).isEmpty)
    old.supersededAt = 1_000
    #expect(try await store.rememberHistoricalDevices([old, working]) == [oldID])
    let historical = try #require(await store.historicalSigningKey(deviceId: oldID))
    #expect(historical.permits(999))
    #expect(!historical.permits(1_000))
  }
  @Test func explicitLocalRemoveCapsHistoryEvenWhenItHappensAfterTheRead() async throws {
    let slot = CloudTrustFixtureSlot(), known = key(), code = try #require(BackendCloudDeviceCode.keyId(known))
    // The saved list is an in-memory fixture; no Keychain or app data is opened.
    let entry = BackendCloudTrustedList.Entry(deviceId: oldID, signKey: known, keyId: code, name: "Fixture Mac",
      trust: "trusted", how: "account", trustedAt: 100)
    slot.put(try CloudWire.canonical(BackendCloudTrustedList(subject: subject, revision: 1, devices: [entry])))
    let store = BackendCloudTrustStore(subject: subject, slot: slot.port(), now: { 600 }, pressRefused: { false })
    var old = device(oldID, key: known, revoked: true); old.removedAt = 1_000
    #expect(try await store.rememberHistoricalDevices([old]) == [oldID])
    try await store.stopTrusting(deviceId: oldID)
    let capped = try #require(await store.historicalSigningKey(deviceId: oldID))
    #expect(capped.permits(599))
    #expect(!capped.permits(600))
    #expect(!capped.permits(900))
    #expect(try await store.rememberHistoricalDevices([old]) == [oldID])
    #expect(await store.historicalSigningKey(deviceId: oldID)?.stoppedAt == 600)
  }
}

/// Suspends only the fixture history response, so a changed choice/account is tested without sleeps or network.
private actor MigrationHistoryReadGate {
  private var started = false
  private var waiter: CheckedContinuation<Void, Never>?
  private var response: CheckedContinuation<CloudDeviceList, Never>?
  func read() async -> CloudDeviceList {
    started = true
    waiter?.resume(); waiter = nil
    return await withCheckedContinuation { response = $0 }
  }
  func waitUntilRead() async {
    if started { return }
    await withCheckedContinuation { waiter = $0 }
  }
  func finish(_ rows: [CloudDevice]) { response?.resume(returning: .init(devices: rows)); response = nil }
}

extension MigrationHistoricalTrustTests {
  @Test(arguments: [false, true])
  func changedTrustChoiceDuringHistoryReadReleasesNothing(_ switchBack: Bool) async throws {
    let f = try CloudAccountFixture.make()
    await f.account.setTrustMode(.account)
    _ = try await f.signin()
    var old = device(oldID, key: key(), revoked: true); old.removedAt = 1_000
    await f.outbox.setHeld([.init(deviceId: oldID, firstHeldSeq: CloudSequence(1), firstHeldSecretsSeq: nil,
      packs: 1, operations: 1, byDomain: [], firstSeenAt: 500, counting: false)])
    let gate = MigrationHistoryReadGate()
    await f.transport.setHistoryRead { await gate.read() }
    let pending = Task { try await f.account.refresh() }
    await gate.waitUntilRead()
    await f.account.setTrustMode(.ask)
    if switchBack { await f.account.setTrustMode(.account) }
    await gate.finish([old])
    try await pending.value
    #expect(await f.outbox.released.isEmpty)
    #expect(await f.trust.historicalSigningKey(deviceId: oldID) == nil)
  }
  @Test func changedAccountDuringHistoryReadReleasesNothing() async throws {
    let f = try CloudAccountFixture.make()
    await f.account.setTrustMode(.account)
    _ = try await f.signin()
    var old = device(oldID, key: key(), revoked: true); old.removedAt = 1_000
    await f.outbox.setHeld([.init(deviceId: oldID, firstHeldSeq: CloudSequence(1), firstHeldSecretsSeq: nil,
      packs: 1, operations: 1, byDomain: [], firstSeenAt: 500, counting: false)])
    let gate = MigrationHistoryReadGate()
    await f.transport.setHistoryRead { await gate.read() }
    let pending = Task { try await f.account.refresh() }
    await gate.waitUntilRead()
    try await f.account.signOut()
    await gate.finish([old])
    do { try await pending.value; Issue.record("The old account read should be cancelled") }
    catch is CancellationError {}
    #expect(await f.outbox.released.isEmpty)
    #expect(await f.trust.historicalSigningKey(deviceId: oldID) == nil)
  }
  @Test(arguments: [false, true])
  func failedHistoryLookupRetriesOnlyOnExplicitCheckSyncOrDeviceChange(_ unavailable: Bool) async throws {
    let f = try CloudAccountFixture.make()
    await f.account.setTrustMode(.account)
    _ = try await f.signin()
    await f.outbox.setHeld([.init(deviceId: oldID, firstHeldSeq: CloudSequence(1), firstHeldSecretsSeq: nil,
      packs: 1, operations: 1, byDomain: [], firstSeenAt: 500, counting: false)])
    // An unavailable or incomplete answer is tried once, then waits for a meaningful event.
    await f.transport.setHistoryRead {
      if unavailable { throw CloudFailure.unavailable }
      return .init(devices: [])
    }
    try await f.account.refresh()
    #expect(await f.transport.historyCalls == 1)
    try await f.account.refresh()
    #expect(await f.transport.historyCalls == 1)
    try await f.account.sync(action: "check")
    #expect(await f.transport.historyCalls == 2)
    try await f.account.sync(action: "now")
    #expect(await f.transport.historyCalls == 3)
    await f.server.setOthers([device(newID, key: key())])
    #expect(try await f.account.refreshDevicesIfChanged())
    #expect(await f.transport.historyCalls == 4)
    var old = device(oldID, key: key(), revoked: true); old.removedAt = 1_000
    let recovered = old
    await f.transport.setHistoryRead { .init(devices: [recovered]) }
    try await f.account.sync(action: "check")
    #expect(await f.transport.historyCalls == 5)
    #expect(await f.outbox.released.contains([oldID]))
    #expect(await f.trust.trustedSigningKey(deviceId: oldID) == nil)
  }
}


extension MigrationHistoricalTrustTests {
  @Test func parkedRecordsAloneRecoverTheirRetiredSignerWithoutAHeldPack() async throws {
    let f = try CloudAccountFixture.make()
    await f.account.setTrustMode(.account)
    _ = try await f.signin()
    await f.outbox.setMigrationParkedDevices([oldID])
    var old = device(oldID, key: key(), revoked: true); old.removedAt = 1_000
    let retired = old
    await f.transport.setHistoryRead { .init(devices: [retired]) }
    #expect(try await f.outbox.heldDevices().isEmpty)
    try await f.account.refresh()
    #expect(await f.transport.historyCalls == 1)
    #expect(await f.outbox.released.contains([oldID]))
    #expect(await f.trust.historicalSigningKey(deviceId: oldID)?.permits(999) == true)
    #expect(await f.trust.historicalSigningKey(deviceId: oldID)?.permits(1_000) == false)
    #expect(await f.trust.trustedSigningKey(deviceId: oldID) == nil)
    try await f.account.refresh()
    #expect(await f.transport.historyCalls == 1, "No repeated lookup while the same parked records wait")
  }
}
