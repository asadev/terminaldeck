import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Every key, login, profile and filesystem root is synthetic. No native Keychain, WebKit,
/// account transport, provider configuration or running application is reached by these cases.
final class ArrivalBrowserPasswordsTests: XCTestCase, @unchecked Sendable {
  private let secondProfile = "22222222-2222-4222-8222-222222222222"
  private let origin = "https://saved-login.example.test"
  private let sourceDevice = "11111111-1111-4111-8111-111111111111"
  private let version = "33333333-3333-4333-8333-333333333333"
  private func check(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) {
    // Never put a login or actual error text in an assertion's diagnostic output.
    XCTAssertTrue(condition, "Browser-password arrival assertion", file: file, line: line)
  }
  private func login(profile: String = "default", password: String = "synthetic-password", updatedAt: Double = 1234) -> BackendCloudBrowserPassword {
    .init(profileId: profile, origin: origin, username: "synthetic-user", password: password, updatedAt: updatedAt)
  }
  private func record(_ login: BackendCloudBrowserPassword) throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, login.identity, .browserPassword, login)
  }
  private func entry(_ login: BackendCloudBrowserPassword, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try BackendArrivalBrowserPasswords.entry(record(login), versionId: version, parents: [],
      originDeviceId: sourceDevice, modifiedAt: 1234, keyEpoch: 1, removed: removed)
  }
  private func arrival(_ store: any CloudSecretsLogicalStore, entries: [ArrivalEntry] = [], complete: Bool = true,
    authorize: @escaping @Sendable () async throws -> Void = {},
    disposition: @escaping @Sendable (String) async throws -> ArrivalLocalDisposition = { _ in .required },
    isPublished: @escaping @Sendable (ArrivalEntry) async throws -> Bool = { _ in false },
    retain: @escaping @Sendable (ArrivalEntry) async throws -> Void = { _ in },
    removal: @escaping @Sendable (ArrivalEntry) async throws -> Void = { _ in }) -> BackendArrivalBrowserPasswords {
    BackendArrivalBrowserPasswords(ports: .init(store: store, inventory: { .init(entries: entries, complete: complete) },
      authorize: authorize, disposition: disposition, isPublished: isPublished, retainConflict: retain, removal: removal))
  }
  private func rejected(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation()
    XCTFail("Expected a fixed refusal", file: file, line: line) }
    catch {}
  }

  func testComparedRemovalChecksTheWholeLogicalRevisionInsideTheWriter() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let value = login()
    _ = try await vault.store.cloudMerge(value)
    let lifetime = CloudArrivalWriteLifetime()
    check(try await vault.store.arrivalRemoveCompared(login(updatedAt: 1235), lifetime: lifetime) == false)
    check(try await vault.store.cloudExport(profileID: "default").count == 1)
    check(try await vault.store.arrivalRemoveCompared(value, lifetime: lifetime))
    check(try await vault.store.cloudExport(profileID: "default").isEmpty)
  }

  func testRevokedAccountCannotRemoveAComparedLogin() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let value = login()
    _ = try await vault.store.cloudMerge(value)
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    await rejected { _ = try await vault.store.arrivalRemoveCompared(value, lifetime: lifetime) }
    check(try await vault.store.cloudExport(profileID: "default").count == 1)
  }

  func testSaveRemoveAndClearSignalWithoutCarryingAValueAndCancelTheSubscription() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let stream = await vault.store.arrivalChanges()
    var iterator = stream.makeAsyncIterator()
    let value = login()
    _ = try await vault.store.cloudMerge(value)
    check(await iterator.next() != nil)
    check(try await vault.store.arrivalRemoveCompared(value, lifetime: CloudArrivalWriteLifetime()))
    check(await iterator.next() != nil)
    _ = try await vault.store.forgetAll()
    check(await iterator.next() != nil)
    let waiting = Task { var iterator = stream.makeAsyncIterator(); return await iterator.next() == nil }
    waiting.cancel()
    check(await waiting.value)
  }

  func testTwoProfilesAtSameOriginRemainDistinctAfterDomainAdmission() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default", secondProfile])
    defer { vault.close() }
    try await vault.open()
    _ = try await vault.store.cloudMerge(login())
    _ = try await vault.store.cloudMerge(login(profile: secondProfile, password: "other-synthetic-password"))
    let admitted = BackendCloudSecretsLean.admitted(vault.profileStores)
    check(admitted.count == 1)
    let router = try XCTUnwrap(admitted.first)
    let rows = try await router.capture()
    check(rows.count == 2 && Set(rows.map(\.recordId)).count == 2)
    check(Set(rows.map(\.sourceId)) == [BackendCloudBrowserPasswordsDomain.source])
    for row in rows { try await router.validate(row) }
    check(BackendCloudSecretsLean.domains(admitted) == [CloudSecretsDomain.browserPassword.rawValue])
  }

  func testDestinationResealsLogicalValuesAndReopensWithItsOwnKey() async throws {
    let source = try BrowserArrivalVault(profiles: ["default"])
    let destination = try BrowserArrivalVault(profiles: ["default"])
    defer { source.close()
    destination.close() }
    try await source.open()
    try await destination.open()
    let value = login()
    _ = try await source.store.cloudMerge(value)
    let rows = try await source.router.capture()
    let incoming = try XCTUnwrap(rows.first)
    check(try await destination.router.merge(incoming) == .applied)
    check(try await destination.router.verify(incoming, outcome: .applied))
    let sourceBytes = try Data(contentsOf: source.store.file)
    let destinationBytes = try Data(contentsOf: destination.store.file)
    check(sourceBytes != destinationBytes)
    check(destinationBytes.range(of: Data(value.password.utf8)) == nil)
    let reopened = try destination.reopen()
    try await reopened.open(upgradeLegacy: false)
    check(try await reopened.cloudExport(profileID: "default") == [value])
    let encoded = try XCTUnwrap(String(data: destinationBytes, encoding: .utf8))
    let sealed = try XCTUnwrap(Data(base64Encoded: encoded))
    do { _ = try source.cipher.decrypt(sealed)
    XCTFail("A source-device key opened destination ciphertext") }
    catch {}
    let logical = try CloudSecretsCanonical.encode(incoming.payload)
    check(logical.range(of: sourceBytes) == nil)
    check(incoming.payload.raw["password"].string == value.password)
  }

  func testWrongProfileAndForeignProfileAreRejectedBeforeWriting() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let wrong = try record(login(profile: secondProfile))
    let store = try XCTUnwrap(vault.profileStores.first)
    await rejected { try await store.validate(wrong) }
    await rejected { _ = try await vault.router.merge(wrong) }
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testProfileIdentityCannotBeRelabelled() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default", secondProfile])
    defer { vault.close() }
    try await vault.open()
    let original = try record(login())
    let forged = CloudSecretRecord(sourceId: original.sourceId, recordId: original.recordId,
      domain: original.domain, payload: try record(login(profile: secondProfile)).payload)
    await rejected { try await vault.router.validate(forged) }
  }

  func testExistingSecretSourcesAreStillAdmittedWithBrowserPasswords() async throws {
    let existing: [String: CloudSecretsDomain] = ["api": .apiKey, "servers": .server, "ssh": .ssh,
      "mcp-user": .mcp, "tasks": .taskConnection, "receiver": .receiver, "voice": .app,
      BackendWhatsAppKeysStore.source: .whatsapp, BackendProjectSecretFilesRules.sourceId: .project]
    let stores: [any CloudSecretsLogicalStore] = existing.map { BrowserArrivalEmptySource(sourceId: $0.key, domain: $0.value) }
    let all = BackendCloudSecretsLean.admitted(stores + [BackendCloudBrowserPasswordsDomain(stores: [])])
    check(Set(all.map(\.sourceId)) == Set(existing.keys).union([BackendCloudBrowserPasswordsDomain.source]))
    check(Set(all.map { $0.domain.rawValue }).count == all.count)
  }

  func testUnknownSourcesAndWrongDomainsRemainExcluded() {
    let stores: [any CloudSecretsLogicalStore] = [
      BrowserArrivalEmptySource(sourceId: "provider-refresh-token", domain: .aiSubscription),
      BrowserArrivalEmptySource(sourceId: BackendCloudBrowserPasswordsDomain.source, domain: .apiKey),
      BrowserArrivalEmptySource(sourceId: "unrecognised", domain: .browserPassword)]
    check(BackendCloudSecretsLean.admitted(stores).isEmpty)
  }

  func testDuplicateProfilesFailInsteadOfDroppingAProfile() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let store = try XCTUnwrap(vault.profileStores.first)
    let admitted = BackendCloudSecretsLean.admitted([store, store])
    let domain = try XCTUnwrap(admitted.first)
    await rejected { _ = try await domain.capture() }
  }

  func testMixedRouterAndProfileCompositionRefusesAmbiguity() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let store = try XCTUnwrap(vault.profileStores.first)
    let admitted = BackendCloudSecretsLean.admitted([store, vault.router])
    let domain = try XCTUnwrap(admitted.first)
    await rejected { _ = try await domain.capture() }
  }

  func testDuplicateRoutersCannotSilentlyDropProfiles() async throws {
    let a = BackendCloudBrowserPasswordsDomain(stores: [])
    let b = BackendCloudBrowserPasswordsDomain(stores: [])
    let admitted = BackendCloudSecretsLean.admitted([a, b])
    let domain = try XCTUnwrap(admitted.first)
    await rejected { _ = try await domain.capture() }
  }

  func testIncompleteProfileEnumerationIsNotZero() async throws {
    let domain = BackendCloudBrowserPasswordsDomain(inventory: { .init(stores: [], complete: false) })
    await rejected { _ = try await domain.capture() }
  }

  func testUnreadableSafeStorageIsNotAnEmptySuccessfulCapture() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try Data("synthetic-unreadable-blob".utf8).write(to: vault.store.file)
    try await vault.open()
    await rejected { _ = try await vault.router.capture() }
    check(try Data(contentsOf: vault.store.file) == Data("synthetic-unreadable-blob".utf8))
  }

  func testLockedDestinationDoesNotReplaceExistingBytes() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"], available: false)
    defer { vault.close() }
    try await vault.open()
    let incoming = try record(login())
    await rejected { _ = try await vault.router.merge(incoming) }
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testExistingDifferentPasswordIsRetainedWithoutArrivalReceipt() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let local = login(password: "local-synthetic-password")
    _ = try await vault.store.cloudMerge(local)
    let kept = BrowserArrivalEntries()
    let adapter = arrival(vault.router, retain: { await kept.add($0) })
    let incoming = try entry(login(password: "incoming-synthetic-password"))
    await rejected { _ = try await adapter.place(incoming) }
    check(try await vault.store.cloudExport(profileID: "default") == [local])
    check(await kept.values() == [incoming])
    let status = await adapter.status()
    check(status.conflicts == 1 && status.placed == 0)
  }

  func testArrivalPlacementVerifiesDestinationLogicalReadBack() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let adapter = arrival(vault.router)
    let incoming = try entry(login())
    let receipt = try await adapter.place(incoming)
    check(receipt.recordId == incoming.recordId && receipt.versionId == incoming.versionId)
    check(receipt.rawSha256 == incoming.rawSha256)
    check(try await adapter.verify(incoming, outcome: .applied))
    check(await adapter.status().placed == 1)
  }

  func testFullInventoryIncludesBothProfilesAndOriginalRevisionMetadata() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default", secondProfile])
    defer { vault.close() }
    try await vault.open()
    let values = [login(), login(profile: secondProfile)]
    for value in values { _ = try await vault.store.cloudMerge(value) }
    let entries = try values.map { try entry($0) }
    let adapter = arrival(vault.router, entries: entries)
    check(try await adapter.capture().entries == entries)
    let snapshot = try await adapter.snapshot(projectId: nil, kind: "browser-logins")
    var received: [ArrivalEntry] = []
    for try await entry in snapshot.entries { received.append(entry) }
    check(snapshot.scanComplete && received == entries)
    check(received.allSatisfy { $0.storageClass == .secrets && $0.keyEpoch == 1 && $0.versionId == version })
  }

  func testCompleteFlagCannotHideAReadableProfile() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default", secondProfile])
    defer { vault.close() }
    try await vault.open()
    _ = try await vault.store.cloudMerge(login())
    _ = try await vault.store.cloudMerge(login(profile: secondProfile))
    let adapter = arrival(vault.router, entries: [try entry(login())])
    await rejected { _ = try await adapter.capture() }
  }

  func testExplicitZeroAndIncompleteInventoryAreDifferent() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    check(try await arrival(vault.router).capture().complete)
    await rejected { _ = try await arrival(vault.router, complete: false).capture() }
  }

  func testOrdinaryClassAndTamperedPayloadCannotBecomePortableLogin() async throws {
    let logical = try entry(login())
    let encoded = try CloudArrivalWire.encode(logical)
    var object = try NativeRPCValue.parseJSON(encoded).setting("storageClass", .string("brain"))
    let ordinary = try CloudArrivalWire.decode(ArrivalEntry.self, from: object.encodedJSON())
    do { _ = try BackendArrivalBrowserPasswords.record(ordinary)
    XCTFail("Accepted ordinary login") } catch {}
    object = object.setting("storageClass", .string("secrets"))
    object = object.setting("payload", object["payload"].setting("password", .string("tampered-synthetic-password")))
    let tampered = try CloudArrivalWire.decode(ArrivalEntry.self, from: object.encodedJSON())
    do { _ = try BackendArrivalBrowserPasswords.record(tampered)
    XCTFail("Accepted mismatched login hash") } catch {}
    let blob = CloudSecretRecord(sourceId: BackendCloudBrowserPasswordsDomain.source, recordId: login().identity,
      domain: CloudSecretsDomain.browserPassword.rawValue, payload: CloudValue(.object([.init("ciphertext", .string("synthetic-ciphertext"))])))
    do { _ = try BackendArrivalBrowserPasswords.entry(blob, versionId: version, parents: [], originDeviceId: sourceDevice,
      modifiedAt: 1234, keyEpoch: 1)
      XCTFail("Accepted source Safe Storage ciphertext") } catch {}
  }

  func testLocalMarksAndKindOffPreventPhysicalPlacement() async throws {
    for mark in [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
      let vault = try BrowserArrivalVault(profiles: ["default"])
      defer { vault.close() }
      try await vault.open()
      let adapter = arrival(vault.router, disposition: { _ in mark })
      let incoming = try entry(login())
      await rejected { _ = try await adapter.place(incoming) }
      check(!(try await adapter.verify(incoming, outcome: .alreadyPresent)))
      check(!FileManager.default.fileExists(atPath: vault.store.file.path))
    }
  }

  func testSuppressedLocalValueCannotUploadAsANewCloudLogin() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    _ = try await vault.store.cloudMerge(login())
    let adapter = arrival(vault.router, entries: [try entry(login())], disposition: { _ in .onlyOnThisDevice })
    await rejected { _ = try await adapter.capture() }
  }

  func testSuppressedKnownCatalogValueIsPreservedWithoutLocalPlacement() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let known = try entry(login())
    let adapter = arrival(vault.router, entries: [known], disposition: { _ in .notOnThisDevice },
      isPublished: { $0 == known })
    check(try await adapter.capture().entries == [known])
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testAccountRefusalLeavesBrowserUntouched() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let adapter = arrival(vault.router, authorize: { throw CloudFailure.secretsLocked })
    let incoming = try entry(login())
    await rejected { _ = try await adapter.capture() }
    await rejected { _ = try await adapter.place(incoming) }
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testRemovedEntriesKeepScopeActorSessionGroupAndStayOutOfNormalPlacement() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let removed = ArrivalRemoval(intentId: version, by: "ai", at: 1234, scope: "everywhere",
      mac: sourceDevice, session: "synthetic-session", agent: "Synthetic worker", group: version,
      place: CloudValue(.string("synthetic-place")))
    let incoming = try entry(login(), removed: removed)
    let removals = BrowserArrivalEntries()
    let adapter = arrival(vault.router, removal: { await removals.add($0) })
    await rejected { _ = try await adapter.place(incoming) }
    try await adapter.applyRemoval(incoming)
    check(await removals.values() == [incoming])
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testKnownCloudEntriesSurviveAnEmptyLocalStore() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let known = try entry(login())
    let adapter = arrival(vault.router, entries: [known])
    check(try await adapter.capture().entries == [known])
    check(!(try await adapter.verify(known, outcome: .alreadyPresent)))
    check(!FileManager.default.fileExists(atPath: vault.store.file.path))
  }

  func testSamePasswordWithDifferentTimestampDoesNotFalselyVerifyAnExactRoot() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    _ = try await vault.store.cloudMerge(login(updatedAt: 9000))
    let retained = BrowserArrivalEntries()
    let adapter = arrival(vault.router, retain: { await retained.add($0) })
    let incoming = try entry(login(updatedAt: 1234))
    await rejected { _ = try await adapter.place(incoming) }
    check(await adapter.status().placed == 0)
    check(await retained.values() == [incoming])
  }

  func testStatusContainsOnlyCountsAndErrorLogsContainNoLoginValues() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let value = login()
    let adapter = arrival(vault.router)
    _ = try await adapter.place(entry(value))
    let status = try CloudArrivalWire.encode(await adapter.status())
    let text = try XCTUnwrap(String(data: status, encoding: .utf8))
    let object = try XCTUnwrap(NativeRPCValue.parseJSON(status).fields)
    check(Set(object.map(\.key)) == ["checked", "placed", "conflicts"])
    for secret in [value.password, value.username, value.origin, value.profileId, value.identity] {
      check(!text.contains(secret))
    }
    // This piece adds no log sink. The existing status/log door maps fixed failures, never payloads.
    for error in [BackendArrivalBrowserPasswords.Failure.invalidRecord, .conflict, .verificationFailed] {
      let line = CloudSecretsLog.line(CloudSecretsLog.cause(error))
      check(CloudSecretsLog.safe(line))
      check(!line.contains(value.password) && !line.contains(value.username) && !line.contains(value.origin))
    }
  }

  func testCookieAndSiteStateUseProfileBoundLockedPorts() async throws {
    for type in ["cookie", "siteData"] {
      let payload = CloudValue(.object([.init("profileId", .string("default")), .init("recordType", .string(type)),
        .init("identity", .string("synthetic-state")), .init("fields", .object([.init("value", .string("synthetic-site-token"))]))]))
      let bytes = try CloudArrivalWire.encode(payload)
      let entry = ArrivalEntry(kind: "browser", recordId: "synthetic-state", projectId: nil, rootId: nil,
        versionId: version, parents: [], originDeviceId: sourceDevice, modifiedAt: 1234,
        storageClass: .secrets, keyEpoch: 1, platforms: [.macos], payloadType: "synthetic-browser-state-1",
        payload: payload, rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
      let placed = BrowserArrivalEntries()
      let locked = BackendArrivalBrowserPasswords.LockedState(ports: .init(authorize: {},
        requireProfile: { id in guard id == "default" else { throw CloudFailure.invalidRequest } },
        capture: { _ in [entry] }, place: { incoming in
          await placed.add(incoming)
          return .init(recordId: incoming.recordId, versionId: incoming.versionId, rawSha256: incoming.rawSha256)
        }, verify: { incoming in await placed.values().contains(incoming) }))
      check(try await locked.capture(profileId: "default") == [entry])
      _ = try await locked.place(entry)
      check(try await locked.verify(entry))
      await rejected { _ = try await locked.capture(profileId: secondProfile) }
      let raw = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(entry))
      let ordinary = try CloudArrivalWire.decode(ArrivalEntry.self, from: raw.setting("storageClass", .string("brain")).encodedJSON())
      await rejected { _ = try await locked.place(ordinary) }
      check(await placed.values().count == 1)
    }
  }

  func testCloudOnlyUsesExistingSealedGroupedBinAndKeepsLocalPassword() async throws {
    let vault = try BrowserArrivalVault(profiles: ["default"])
    defer { vault.close() }
    try await vault.open()
    let value = login()
    _ = try await vault.store.cloudMerge(value)
    let removeCalls = BrowserArrivalEntries()
    let unexpectedRemoval = try entry(value)
    let owner = vault.router.deleteRuleStore(stateRoot: vault.root.appendingPathComponent("delete-state"), gate: { true },
      removeCompared: { _ in
        // Cloud-only must never enter the injected remove transaction.
        await removeCalls.add(unexpectedRemoval)
        return false
      }, serviceClock: { 1234 }, now: { 1234 })
    await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(size: .bits256), local: SymmetricKey(size: .bits256)))
    let items = try await owner.items()
    let actor = CloudDeleteActor(by: .person, mac: sourceDevice, macName: "Synthetic computer", at: 1234, group: version)
    let group = try await owner.deleteItems(items, scope: .cloud, by: actor)
    check(group.id == version)
    check(try await owner.capture().isEmpty)
    check(try await vault.store.cloudExport(profileID: "default") == [value])
    check(await removeCalls.values().isEmpty)
    let groups = try await owner.binGroups()
    check(groups.count == 1)
    _ = try await owner.putBackGroup(group.id)
    check(try await owner.capture().count == 1)
  }
}

private actor BrowserArrivalEntries {
  private var entries: [ArrivalEntry] = []
  func add(_ entry: ArrivalEntry) { entries.append(entry) }
  func values() -> [ArrivalEntry] { entries }
}

private struct BrowserArrivalEmptySource: CloudSecretsLogicalStore {
  let sourceId: String
  let domain: CloudSecretsDomain
  let inventoryRow = "synthetic"
  func capture() async throws -> [CloudSecretRecord] { [] }
  func validate(_ record: CloudSecretRecord) async throws { throw CloudFailure.invalidRequest }
  func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus { throw CloudFailure.invalidRequest }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool { false }
}

private struct BrowserArrivalVault: Sendable {
  let root: URL
  let store: BackendBrowserPasswords
  let cipher: BackendBrowserPasswordsCipher
  let profileStores: [BackendCloudBrowserPasswordStore]
  let router: BackendCloudBrowserPasswordsDomain
  private let profiles: Set<String>
  init(profiles ids: [String], available: Bool = true) throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-browser-passwords-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let key = SymmetricKey(size: .bits256)
    cipher = BackendBrowserPasswordsCipher(available: { available }, decrypt: { bytes in
      let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
      guard let text = String(data: plain, encoding: .utf8) else { throw CloudFailure.invalidRequest }
      return text
    }, encrypt: { text, _ in
      guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw CloudFailure.unavailable }
      return combined
    })
    profiles = Set(ids)
    let allowed = profiles
    store = try BackendBrowserPasswords(dataRoot: root, cipher: cipher, host: Self.host,
      requireWriter: {}, requireProfile: { id in guard allowed.contains(id) else { throw CloudFailure.invalidRequest } })
    let passwords = store
    profileStores = ids.map { BackendCloudBrowserPasswordStore(sourceId: BackendCloudBrowserPasswordsDomain.source, profileId: $0, store: passwords) }
    router = BackendCloudBrowserPasswordsDomain(stores: profileStores)
  }
  func open() async throws { try await store.open(upgradeLegacy: false) }
  func close() { try? FileManager.default.removeItem(at: root) }
  func reopen() throws -> BackendBrowserPasswords {
    let allowed = profiles
    return try BackendBrowserPasswords(dataRoot: root, cipher: cipher, host: Self.host,
      requireWriter: {}, requireProfile: { id in guard allowed.contains(id) else { throw CloudFailure.invalidRequest } })
  }
  private static let host = BackendBrowserPasswordsHost(tab: { _ in nil }, fill: { _, _, _ in false },
    copy: { _ in throw CloudFailure.unavailable }, reveal: { _ in throw CloudFailure.unavailable })
}
