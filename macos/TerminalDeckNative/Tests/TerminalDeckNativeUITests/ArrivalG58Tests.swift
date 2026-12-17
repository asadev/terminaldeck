import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Write-only owner contracts. Every path is scratch; no installed app, Keychain, provider or service is opened.
final class ArrivalG58Tests: XCTestCase, @unchecked Sendable {
  private let device = "58000000-0000-4000-8000-000000000001"
  private let subject = "g58-synthetic-account"

  private func disk() throws -> URL {
    let root = Bundle(for: ArrivalG58Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g58-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root
  }
  private func credentials(_ root: URL, cipher: G58Cipher = .init(), earlier: BackendServersEarlierAppKey? = nil) -> BackendServersCredentials {
    .init(dataRoot: root, cipher: cipher.port, policy: .init(mayRead: true, mayWrite: true),
      keyValidator: .init(validate: { _, _ in nil }), earlierKey: earlier)
  }
  private func servers(_ root: URL) -> BackendServersStore {
    .init(dataRoot: root, policy: .init(mayRead: true, mayWrite: true), now: { 0 }, makeID: { "server-one" })
  }
  private func record(_ credential: BackendServersCredential = .password("synthetic-value"), id: String = "server-one") throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("servers", id, .server, BackendCloudSecretsServerValue(credential: credential))
  }
  private func bind(_ owner: BackendServersCredentials, account: CloudArrivalWriteLifetime = .init(),
    attachment: CloudArrivalWriteLifetime = .init(), refs: [BackendArrivalServerCredentialReference]? = nil,
    resolved: CloudSecretRecord? = nil) throws {
    let value = try resolved ?? record()
    let references = refs ?? [.init(serverId: "server-one", reference: "opaque-original", field: "password")]
    try owner.arrivalInstallReferences(subject: subject, account: account, attachment: attachment,
      read: { references }, resolve: { _ in value })
  }
  private func reject<T>(_ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await operation(); XCTFail("Unavailable or changed authority must refuse", file: file, line: line) }
    catch {}
  }
  private func scope(_ root: URL, account: CloudArrivalWriteLifetime, local: CloudArrivalWriteLifetime = .init()) -> BackendArrivalB8OwnerScope {
    .init(subject: subject, device: device, epoch: 1, directory: root.appendingPathComponent("retained"),
      fence: .init(account: account, local: local, current: {}), required: { _ in true })
  }
  private func definition(_ refs: [String] = ["opaque-original"], id: String = "server-one",
    kind: String = "password") throws -> ArrivalEntry {
    let value = BackendArrivalServer(serverId: id, name: "Fixture", host: "fixture.invalid", port: 22,
      settings: .init(.object([.init("username", .string("fixture")), .init("credential", .string(kind)), .init("lookOnly", .bool(false))])), credentialRefs: refs)
    return try BackendArrivalB8Records.definition(kind: "servers", id: id, project: nil,
      value: BackendArrivalB8Records.payload(value), device: device, epoch: 1, parent: nil, at: 0)
  }
  private func tasks(_ root: URL, secrets: any BackendConnectedTasksSecrets = BackendConnectedTasksMemorySecrets(),
    transport: any BackendConnectedTasksTransport = G58Transport()) throws -> BackendConnectedTasksService {
    .init(persistence: try .init(directory: root, ownership: .exclusive), secrets: secrets, transport: transport,
      agents: .init(create: { _ in throw CloudFailure.unavailable }, outcome: { _ in nil }, agent: { _ in nil }))
  }
  private func connection(_ name: String = "Fixture") -> NativeRPCValue {
    .object([.init("id", .string("cts-one")), .init("name", .string(name)),
      .init("url", .string("https://fixture.invalid/mcp")), .init("changes", .string("ask"))])
  }
  private func seedTasks(_ owner: BackendConnectedTasksService) async throws {
    try await owner.start()
    try await owner.cloudPutConnection(connection())
  }
  private func feature(_ root: URL, cipher: G58Cipher = .init()) -> BackendServersFeature {
    let resolve: @Sendable (NativeRPCContext) async throws -> BackendServersCaller = {
      .init(kind: .nativeUI, attended: true, context: $0)
    }
    let ipc = BackendServersIPCHooks(resolve: resolve, pickKey: nil, uploadFile: { _, _, _ in throw CloudFailure.unavailable },
      uploadDirectory: { _, _ in throw CloudFailure.unavailable }, appVersion: { "fixture" }, linkStanding: { _ in nil },
      redial: { _ in }, revokeWindows: { _ in }, forgetReach: { _ in })
    return .init(.init(dataRoot: root, keyRoot: root, scratchRoot: root, storagePolicy: .init(mayRead: true, mayWrite: true),
      sshPolicy: .init(mayConnect: false, helperExecutable: root.appendingPathComponent("inert-helper"), helperDispatchInstalled: false), cipher: cipher.port, registry: .init(), ownPorts: .init(), authorize: { _, _ in },
      ipc: ipc, resolveMCP: { _ in throw CloudFailure.unavailable },
      sessionLeases: .init(endpoint: BackendNativeMCPServer()), windowEndpoint: { _ in nil }, hookToken: { nil },
      remoteContext: { _, _ in nil }, openInBrowser: nil, hostPackage: { nil }, machineLink: nil,
      machineReaching: nil, controls: nil, report: { _ in }))
  }

  private func graph(_ root: URL, stores: [any CloudSecretsLogicalStore]) async throws -> BackendCloudSecretsGraph {
    let local = B3LocalKeys()
    let identity = CloudSubject(issuer: "https://g58.invalid", sub: subject)
    let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let registration = CloudDeviceRegistration(deviceId: device, label: "Fixture", platform: .macos,
      appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    await local.saveVerified(.init(subject: identity, deviceId: device, epoch: 1, version: CloudSequence(1),
      root: Data(repeating: 58, count: 32), recoveryPublicKey: key, acknowledged: true, recoveryWords: false))
    let policy = CloudSecretsPolicy(capabilities: {
      .init(features: ["cloud"], storageEntitled: true, expiresAt: 1_800_000_060_000)
    }, now: { 1_800_000_000_000 })
    let content = CloudSecretsContent(subject: identity, deviceId: device, local: local, policy: policy)
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw CloudFailure.unavailable },
      registeredDevice: { _ in throw CloudFailure.unavailable })
    let recovery = CloudRecoveryCoordinator(subject: identity, device: registration, keys: B3NoDeviceIO(),
      local: local, control: control, words: await BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(),
      policy: policy, resetTicket: { throw CloudFailure.unavailable })
    return try BackendCloudSecretsGraph(recovery: recovery, content: content, policy: policy, local: local,
      deviceId: device, outbox: B3Outbox(), stores: stores, retainConflict: { _ in throw CloudFailure.unavailable },
      known: nil, restoreLocalStores: {}, pause: { _ in })
  }

  func testPureCredentialReadDoesNotMigrateRepairEncryptOrProbeKeychain() throws {
    let root = try disk(), cipher = G58Cipher(), earlier = G58Counter()
    let owner = credentials(root, cipher: cipher, earlier: .init(quiet: { earlier.bump(); return .missing },
      withPermission: { earlier.bump(); throw CloudFailure.unavailable }))
    let raw = NativeRPCValue.object([.init("version", .number(1)), .init("entries", .array([
      .object([.init("serverId", .string("server-one")), .init("kind", .string("password")), .init("password", .string("synthetic-value"))])]))])
    let bytes = Data(try raw.encodedJSON().base64EncodedString().utf8)
    try bytes.write(to: owner.file)
    let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
    XCTAssertEqual(try owner.arrivalSavedCredentials().count, 1)
    XCTAssertEqual(try Data(contentsOf: owner.file), bytes)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), names)
    XCTAssertEqual(cipher.encryptions, 0)
    XCTAssertEqual(cipher.availabilityChecks, 0)
    XCTAssertEqual(earlier.value, 0)
  }

  func testCorruptAndPartialReadsNeverBecomeEmptyOrRepairCopies() throws {
    // Expanded cases: malformed base64, malformed JSON, invalid row, duplicate id, wrong schema version.
    for text in ["bad%%", Data("not-json".utf8).base64EncodedString(),
      Data("{\"version\":1,\"entries\":[42]}".utf8).base64EncodedString(),
      Data("{\"version\":1,\"entries\":[{\"serverId\":\"x\",\"kind\":\"password\",\"password\":\"s\"},{\"serverId\":\"x\",\"kind\":\"password\",\"password\":\"s\"}]}".utf8).base64EncodedString(),
      Data("{\"version\":9,\"entries\":[]}".utf8).base64EncodedString()] {
      let root = try disk(), owner = credentials(root)
      try Data(text.utf8).write(to: owner.file)
      XCTAssertThrowsError(try owner.arrivalSavedCredentials())
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [owner.file.lastPathComponent])
      XCTAssertEqual(try Data(contentsOf: owner.file), Data(text.utf8))
    }
  }

  func testMissingAndReadableZeroAreTrueZeroWithoutCreatingFiles() throws {
    let root = try disk(), owner = credentials(root)
    XCTAssertTrue(try owner.arrivalSavedCredentials().isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    try Data(Data("{\"version\":1,\"entries\":[]}".utf8).base64EncodedString().utf8).write(to: owner.file)
    XCTAssertTrue(try owner.arrivalSavedCredentials().isEmpty)
  }

  func testMissingCredentialRootIsUnavailableRatherThanCompleteZero() throws {
    let owner = credentials(try disk().appendingPathComponent("missing-root"))
    XCTAssertThrowsError(try owner.arrivalSavedCredentials())
    XCTAssertFalse(FileManager.default.fileExists(atPath: owner.file.deletingLastPathComponent().path))
  }

  func testUnactivatedFeatureRefusesBeforeCredentialRead() async throws {
    // Off/legacy/free activation gates belong to composition; this owner receives no active binding.
    let root = try disk(), cipher = G58Cipher(), owner = feature(root, cipher: cipher)
    await reject { try await owner.arrivalCredentialReferenceSnapshot() }
    XCTAssertEqual(cipher.decryptions, 0)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    await owner.stop()
  }

  func testActiveFeatureG57UsesItsSameSavedCredentialOwner() async throws {
    let root = try disk(), owner = feature(root), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let port = owner.cloudSecrets(sourceId: "servers"), value = try record()
    _ = try port.credentials.save("server-one", credential: .password("synthetic-value"))
    try await owner.arrivalInstallReferences(subject: subject, account: account, attachment: attachment,
      read: { [.init(serverId: "server-one", reference: "opaque-original", field: "password")] }, resolve: { _ in value })
    let before = try Data(contentsOf: port.credentials.file)
    let refs = try await owner.arrivalCredentialReferenceSnapshot()
    XCTAssertEqual(refs, [.init(serverId: "server-one", reference: "opaque-original", field: "password")])
    XCTAssertEqual(try Data(contentsOf: port.credentials.file), before)
    await owner.stop()
  }

  func testProductionG57BindingReadsRetainedOriginalsWithoutAdmittingOrWriting() async throws {
    let root = try disk(), cipher = G58Cipher(), owner = feature(root, cipher: cipher)
    let port = owner.cloudSecrets(sourceId: "servers")
    _ = try port.credentials.save("server-one", credential: .password("synthetic-value"))
    let saved = port.deleteRuleStore(stateRoot: root.appendingPathComponent("custody"), gate: { true }, now: { 1_800_000_000_000 })
    let graph = try await graph(root, stores: [saved])
    _ = try await graph.activateArrivalOwners()
    let originals = try await saved.arrivalCapture(deviceId: device, epoch: 1,
      file: .init(anchor: .deck, segments: ["keys", "logical", "servers"]))
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    try await owner.arrivalB8InstallCredentialDiscovery(subject: subject, account: account, attachment: attachment, graph: graph)
    let before = try Data(contentsOf: port.credentials.file), encryptions = cipher.encryptions
    let first = try await owner.arrivalCredentialReferenceSnapshot()
    let second = try await owner.arrivalCredentialReferenceSnapshot()
    XCTAssertEqual(first, second)
    XCTAssertEqual(first.first?.reference, originals.first?.identity.versionId)
    XCTAssertEqual(first.first?.field, "password")
    XCTAssertEqual(cipher.encryptions, encryptions)
    XCTAssertEqual(try Data(contentsOf: port.credentials.file), before)
    let after = try await saved.arrivalKnown()
    XCTAssertEqual(after, originals)
    await graph.seal()
    await reject { try await owner.arrivalCredentialReferenceSnapshot() }
    await owner.stop()
  }

  func testProductionBindingWithMissingSavedSourceRefusesWithoutIO() async throws {
    let root = try disk(), cipher = G58Cipher(), owner = feature(root, cipher: cipher)
    let graph = try await graph(root, stores: [])
    await reject {
      try await owner.arrivalB8InstallCredentialDiscovery(subject: subject, account: .init(), attachment: .init(), graph: graph)
    }
    XCTAssertEqual(cipher.decryptions, 0)
    await graph.seal()
    await owner.stop()
  }

  func testActiveZeroSnapshotRequiresAnActiveActualOwner() async throws {
    let owner = credentials(try disk())
    try bind(owner, refs: [])
    let snapshot = try await owner.arrivalReferenceSnapshot()
    XCTAssertTrue(snapshot.references.isEmpty)
    XCTAssertTrue(snapshot.saved.isEmpty)
    owner.close()
    await reject { try await owner.arrivalReferenceSnapshot() }
  }

  func testSessionOnlyCredentialsAreExcludedFromSavedReferenceInventory() async throws {
    let owner = credentials(try disk())
    owner.holdForSession("session-only", credential: .password("session-synthetic"))
    try bind(owner, refs: [])
    let snapshot = try await owner.arrivalReferenceSnapshot()
    XCTAssertTrue(snapshot.references.isEmpty)
    XCTAssertTrue(snapshot.saved.isEmpty)
  }

  func testStructuredKeyReferenceDeclaresScalarSelectorsWithoutStringification() async throws {
    let owner = credentials(try disk()), value = BackendServersCredential.key(privateKey: "synthetic-key", passphrase: "synthetic-phrase")
    _ = try owner.save("server-one", credential: value)
    let refs: [BackendArrivalServerCredentialReference] = [
      .init(serverId: "server-one", reference: "key-original", field: "privateKey"),
      .init(serverId: "server-one", reference: "key-original", field: "passphrase")]
    try bind(owner, refs: refs, resolved: record(value))
    let snapshot = try await owner.arrivalReferenceSnapshot()
    XCTAssertEqual(Set(snapshot.references.compactMap(\.field)), ["privateKey", "passphrase"])
    XCTAssertTrue(snapshot.references.allSatisfy { $0.reference == "key-original" })
  }

  func testIncompleteUnknownAndDuplicateSelectorsRefuseWholeInventory() async throws {
    // Expanded cases: missing reference, unknown field, duplicate selector, reference for unknown server.
    let lists: [[BackendArrivalServerCredentialReference]] = [[],
      [.init(serverId: "server-one", reference: "opaque-original", field: "server")],
      [.init(serverId: "server-one", reference: "opaque-original", field: "password"),
       .init(serverId: "server-one", reference: "opaque-original", field: "password")],
      [.init(serverId: "other", reference: "opaque-original", field: "password")]]
    for refs in lists {
      let owner = credentials(try disk())
      _ = try owner.save("server-one", credential: .password("synthetic-value"))
      try bind(owner, refs: refs)
      await reject { try await owner.arrivalReferenceSnapshot() }
    }
  }

  func testUnknownOpaqueImportReferencesMustResolveInActiveOwner() async throws {
    let owner = credentials(try disk())
    _ = try owner.save("server-one", credential: .password("synthetic-value"))
    try owner.arrivalInstallReferences(subject: subject, account: .init(), attachment: .init(), read: { [] },
      resolve: { _ in throw CloudFailure.unavailable })
    await reject { try await owner.arrivalImportReferences(serverId: "server-one", references: ["unretained"]) }
  }

  func testImportedReferenceRejectsWrongServerDomainSourceAndOriginalValue() async throws {
    // Expanded cases: foreign server, foreign domain, foreign source, changed original credential.
    let good = try record()
    let wrong = [try record(id: "other"),
      CloudSecretRecord(sourceId: "servers", recordId: good.recordId, domain: CloudSecretsDomain.app.rawValue, payload: good.payload),
      CloudSecretRecord(sourceId: "other", recordId: good.recordId, domain: good.domain, payload: good.payload),
      try record(.password("different-synthetic"))]
    for incoming in wrong {
      let owner = credentials(try disk())
      _ = try owner.save("server-one", credential: .password("synthetic-value"))
      try bind(owner, resolved: incoming)
      await reject { try await owner.arrivalImportReferences(serverId: "server-one", references: ["opaque-original"]) }
    }
  }

  func testImportedReferenceRejectsEmptyAndRepeatedOpaqueIDs() async throws {
    // Expanded cases: no ref, empty ref, duplicate ref, embedded NUL.
    for refs in [[], [""], ["same", "same"], ["bad\0ref"]] {
      let owner = credentials(try disk())
      _ = try owner.save("server-one", credential: .password("synthetic-value"))
      try bind(owner)
      await reject { try await owner.arrivalImportReferences(serverId: "server-one", references: refs) }
    }
  }

  func testCredentialChangedDuringReferenceReadRejectsStagedSnapshot() async throws {
    let owner = credentials(try disk()), gate = G58Pause(), value = try record()
    _ = try owner.save("server-one", credential: .password("synthetic-value"))
    try owner.arrivalInstallReferences(subject: subject, account: .init(), attachment: .init(), read: {
      await gate.pause()
      return [.init(serverId: "server-one", reference: "opaque-original", field: "password")]
    }, resolve: { _ in value })
    let pending = Task { try await owner.arrivalReferenceSnapshot() }
    await gate.entered()
    do { _ = try owner.save("server-one", credential: .password("new-synthetic")) }
    catch {
      await gate.resume()
      _ = await pending.result
      throw error
    }
    await gate.resume()
    await reject { try await pending.value }
  }

  func testAccountAndAttachmentCancellationRejectSnapshotsAfterSuspension() async throws {
    // Expanded cases: account revoked; attachment detached.
    for cancelAccount in [true, false] {
      let owner = credentials(try disk()), gate = G58Pause(), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      try owner.arrivalInstallReferences(subject: subject, account: account, attachment: attachment, read: {
        await gate.pause(); return []
      }, resolve: { _ in throw CloudFailure.unavailable })
      let pending = Task { try await owner.arrivalReferenceSnapshot() }
      await gate.entered()
      (cancelAccount ? account : attachment).invalidate()
      await gate.resume()
      await reject { try await pending.value }
    }
  }

  func testClosingOwnerInvalidatesOnlyItsBindingAndRejectsInflightRead() async throws {
    let owner = credentials(try disk()), gate = G58Pause(), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    try owner.arrivalInstallReferences(subject: subject, account: account, attachment: attachment, read: {
      await gate.pause(); return []
    }, resolve: { _ in throw CloudFailure.unavailable })
    let pending = Task { try await owner.arrivalReferenceSnapshot() }
    await gate.entered()
    owner.close()
    await gate.resume()
    await reject { try await pending.value }
    XCTAssertTrue(account.isActive)
    XCTAssertTrue(attachment.isActive)
  }

  func testWrongAccountCannotUseAStagedReferenceAtFinalWriter() async throws {
    let owner = credentials(try disk()), account = CloudArrivalWriteLifetime()
    _ = try owner.save("server-one", credential: .password("synthetic-value"))
    try bind(owner, account: account)
    let snapshot = try await owner.arrivalImportReferences(serverId: "server-one", references: ["opaque-original"])
    let calls = G58Counter()
    XCTAssertThrowsError(try owner.arrivalWithReferences(snapshot, subject: subject, account: .init()) { calls.bump() })
    XCTAssertThrowsError(try owner.arrivalWithReferences(snapshot, subject: "other-account", account: account) { calls.bump() })
    XCTAssertEqual(calls.value, 0)
  }

  func testStagedReferenceCannotSurviveLocalReplacementOrSessionOverride() async throws {
    // Expanded cases: persisted replacement, session-only override.
    for session in [false, true] {
      let owner = credentials(try disk()), account = CloudArrivalWriteLifetime()
      _ = try owner.save("server-one", credential: .password("synthetic-value"))
      try bind(owner, account: account)
      let snapshot = try await owner.arrivalImportReferences(serverId: "server-one", references: ["opaque-original"])
      if session { owner.holdForSession("server-one", credential: .password("session-synthetic")) }
      else { _ = try owner.save("server-one", credential: .password("new-synthetic")) }
      XCTAssertThrowsError(try owner.arrivalWithReferences(snapshot, subject: subject, account: account) {})
    }
  }

  func testRetiredBindingAndOldStopCannotDetachReplacementAccount() async throws {
    let owner = credentials(try disk()), oldAccount = CloudArrivalWriteLifetime(), oldAttachment = CloudArrivalWriteLifetime()
    try bind(owner, account: oldAccount, attachment: oldAttachment, refs: [])
    let old = try await owner.arrivalReferenceSnapshot()
    oldAccount.invalidate()
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    try bind(owner, account: account, attachment: attachment, refs: [])
    owner.arrivalEndReferences(account: oldAccount, attachment: oldAttachment)
    let current = try await owner.arrivalReferenceSnapshot()
    XCTAssertTrue(current.references.isEmpty)
    XCTAssertThrowsError(try owner.arrivalWithReferences(old, subject: subject, account: oldAccount) {})
    XCTAssertTrue(account.isActive)
    XCTAssertTrue(attachment.isActive)
    owner.arrivalEndReferences(account: account, attachment: attachment)
    await reject { try await owner.arrivalReferenceSnapshot() }
  }

  func testReadableServerInventoryDoesNotSilentlyStopAtOldDisplayCount() throws {
    let root = try disk(), owner = servers(root)
    let rows = (0..<65).map { BackendServersStoredServer(id: "server-" + String($0), name: "Fixture", address: "fixture.invalid", username: "fixture").wireValue }
    let bytes = try NativeRPCValue.object([.init("version", .number(1)), .init("servers", .array(rows))]).encodedJSON()
    try bytes.write(to: owner.file)
    XCTAssertEqual(try owner.arrivalB8Saved().count, 65)
    XCTAssertEqual(try owner.list().count, 65)
    XCTAssertEqual(try Data(contentsOf: owner.file), bytes)
  }

  func testServerCreateAndCredentialKindUseSameAccountAndAttachmentGate() throws {
    // Expanded cases: account revoke/create, attachment revoke/create, account revoke/kind, attachment revoke/kind.
    for create in [true, false] {
      for accountRevoked in [true, false] {
        let root = try disk(), owner = servers(root), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
        if !create { _ = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture")) }
        let before = try? Data(contentsOf: owner.file)
        (accountRevoked ? account : attachment).invalidate()
        XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          if create { _ = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture")) }
          else { _ = try owner.setCredentialKind("server-one", credential: .key) }
        })
        XCTAssertEqual(try? Data(contentsOf: owner.file), before)
      }
    }
  }

  func testPositiveDefinitionAndCredentialMutationPersistThroughSameOwners() throws {
    let root = try disk(), owner = servers(root), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      _ = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
      XCTAssertTrue(try owner.setCredentialKind("server-one", credential: .password))
    }
    let reopened = servers(root)
    XCTAssertEqual(try reopened.get("server-one")?.credential, .password)
  }

  func testRevokedCredentialWriterDoesNotReachTheKeyCreatingCipher() throws {
    // Expanded cases: revoked account; detached attachment, both before a key could be created.
    for cancelAccount in [true, false] {
      let root = try disk(), cipher = G58Cipher(), owner = credentials(root, cipher: cipher)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      _ = try owner.save("server-one", credential: .password("synthetic-value"))
      let before = try Data(contentsOf: owner.file)
      let encryptions = cipher.encryptions, availability = cipher.availabilityChecks
      (cancelAccount ? account : attachment).invalidate()
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        try owner.save("server-one", credential: .password("new-synthetic"))
      })
      XCTAssertEqual(try Data(contentsOf: owner.file), before)
      XCTAssertEqual(cipher.encryptions, encryptions)
      XCTAssertEqual(cipher.availabilityChecks, availability)
    }
  }

  func testRejectedCredentialSaveDoesNotDiscardAnExistingSessionHold() throws {
    let root = try disk(), owner = credentials(root), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    owner.holdForSession("server-one", credential: .password("synthetic-session"))
    attachment.invalidate()
    XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try owner.save("server-one", credential: .password("synthetic-value"))
    })
    XCTAssertTrue(owner.isHeldForSessionOnly("server-one"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: owner.file.path))
  }

  func testCloudServerCreateRejectsRevokedMetadataAuthority() throws {
    let root = try disk(), owner = servers(root), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    attachment.invalidate()
    XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try owner.cloudAddIfAbsent(id: "travelled", name: "Fixture", address: "fixture.invalid", port: 22,
        username: "fixture", projectId: nil, lookOnly: false, hostKey: nil)
    })
    XCTAssertFalse(FileManager.default.fileExists(atPath: owner.file.path))
  }

  func testImportedDefinitionUsesActiveCredentialOwnerAndPreservesOriginalReceipt() async throws {
    let root = try disk(), owner = feature(root), account = CloudArrivalWriteLifetime(), state = scope(root, account: account)
    let port = owner.cloudSecrets(sourceId: "servers"), store = owner.arrivalB8Store()
    _ = try port.credentials.save("server-one", credential: .password("synthetic-value"))
    try store.arrivalB8Bind(state)
    let saved = port.deleteRuleStore(stateRoot: root.appendingPathComponent("custody"), gate: { true }, now: { 1_800_000_000_000 })
    let graph = try await graph(root, stores: [saved])
    _ = try await graph.activateArrivalOwners()
    _ = try await saved.arrivalCapture(deviceId: device, epoch: 1, file: .init(anchor: .deck, segments: ["keys", "logical", "servers"]))
    try await owner.arrivalB8InstallCredentialDiscovery(subject: subject, account: account, attachment: .init(), graph: graph)
    let refs = try await owner.arrivalCredentialReferenceSnapshot()
    let entry = try definition(refs.map(\.reference))
    let receipt = try await owner.arrivalB8Apply(entry, fence: state.fence, required: { true })
    XCTAssertEqual(receipt.recordId, entry.recordId)
    XCTAssertEqual(receipt.versionId, entry.versionId)
    XCTAssertEqual(receipt.rawSha256, entry.rawSha256)
    XCTAssertEqual(try store.get("server-one")?.credential, .password)
    _ = try await owner.arrivalB8Capture(subject: subject, device: device, epoch: 1, fence: state.fence)
    let revision = try store.arrivalB8Revision(.init(kind: "servers", recordId: entry.recordId, projectId: nil,
      payload: entry.payload, rawSha256: entry.rawSha256))
    XCTAssertEqual(revision.versionId, entry.versionId)
    await graph.seal()
    await owner.stop()
  }

  func testLegacyStringOnlyDiscoveryCannotAuthorizeCredentialImport() async throws {
    let root = try disk(), owner = feature(root), account = CloudArrivalWriteLifetime(), state = scope(root, account: account)
    let store = owner.arrivalB8Store()
    try store.arrivalB8Bind(state)
    try await owner.arrivalB8InstallCredentialDiscovery(subject: subject, read: { ["server-one": ["opaque-original"]] })
    let entry = try definition()
    XCTAssertThrowsError(try store.arrivalB8Apply(entry, fence: state.fence, required: { true }))
    XCTAssertTrue(try store.arrivalB8Saved().isEmpty)
    await owner.stop()
  }

  func testImportedDefinitionRequiresCurrentLocalChoiceAndAccount() async throws {
    // Expanded cases: kind choice off, wrong account receipt.
    for wrongAccount in [false, true] {
      let root = try disk(), owner = servers(root), account = CloudArrivalWriteLifetime(), state = scope(root, account: account)
      try owner.arrivalB8Bind(state)
      let entry = try definition([], kind: "none")
      let fence = wrongAccount ? BackendArrivalW6Background.Fence(account: .init(), local: .init(), current: {}) : state.fence
      XCTAssertThrowsError(try owner.arrivalB8Apply(entry, fence: fence, required: { wrongAccount }))
      XCTAssertTrue(try owner.arrivalB8Saved().isEmpty)
    }
  }

  func testWrongDefinitionHashCannotBecomeAPlacementReceipt() throws {
    let root = try disk(), owner = servers(root), account = CloudArrivalWriteLifetime(), state = scope(root, account: account)
    try owner.arrivalB8Bind(state)
    let good = try definition([], kind: "none")
    let bad = ArrivalEntry(kind: good.kind, recordId: good.recordId, projectId: good.projectId, rootId: good.rootId,
      versionId: good.versionId, parents: good.parents, originDeviceId: good.originDeviceId, modifiedAt: good.modifiedAt,
      storageClass: good.storageClass, keyEpoch: good.keyEpoch, platforms: good.platforms, payloadType: good.payloadType,
      payload: good.payload, rawBytes: good.rawBytes, rawSha256: String(repeating: "0", count: 64), slices: [])
    XCTAssertThrowsError(try owner.arrivalB8Apply(bad, fence: state.fence, required: { true }))
    XCTAssertTrue(try owner.arrivalB8Saved().isEmpty)
  }

  func testTokenInsertAndRemoveUseExactFinalAccountAndAttachmentGate() async throws {
    // Expanded cases: revoked account/insert, detached attachment/insert, revoked account/remove, detached attachment/remove.
    for insert in [true, false] {
      for cancelAccount in [true, false] {
        let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), owner = try tasks(root, secrets: secrets)
        try await seedTasks(owner)
        if !insert { _ = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-value") }
        let before = try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName))
        let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
        (cancelAccount ? account : attachment).invalidate()
        await reject {
          try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
            if insert { _ = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-value") }
            else { _ = try await owner.cloudRemoveTokenIfSame("cts-one", "synthetic-value") }
          }
        }
        XCTAssertEqual(try secrets.read("cts-one") != nil, !insert)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName)), before)
      }
    }
  }

  func testPositiveTaskTokenWiringNeverSerializesTheTokenIntoMetadata() async throws {
    let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), owner = try tasks(root, secrets: secrets)
    try await seedTasks(owner)
    let result = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
      try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-value")
    }
    XCTAssertEqual(result, .applied)
    let bytes = try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName))
    XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("synthetic-value"))
    XCTAssertEqual(try secrets.read("cts-one"), "synthetic-value")
    let removed = try await owner.cloudRemoveTokenIfSame("cts-one", "synthetic-value")
    XCTAssertTrue(removed)
    XCTAssertNil(try secrets.read("cts-one"))
  }

  func testDifferentCurrentTokenWinsCompareWithoutMetadataChange() async throws {
    let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), owner = try tasks(root, secrets: secrets)
    try await seedTasks(owner)
    _ = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-current")
    let before = try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName))
    let inserted = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-old")
    let removed = try await owner.cloudRemoveTokenIfSame("cts-one", "synthetic-old")
    XCTAssertEqual(inserted, .keptBoth)
    XCTAssertFalse(removed)
    XCTAssertEqual(try secrets.read("cts-one"), "synthetic-current")
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName)), before)
  }

  func testTokenWrittenBeforeInterruptedMetadataSaveIsReconciledOnRetry() async throws {
    let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), owner = try tasks(root, secrets: secrets)
    try await seedTasks(owner)
    // Synthetic crash boundary: the retained token writer completed, but tokenEnding did not persist.
    try secrets.write("cts-one", token: "synthetic-value")
    let outcome = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-value")
    XCTAssertEqual(outcome, .alreadyPresent)
    let reopened = try tasks(root, secrets: secrets)
    try await reopened.start()
    let state = try await reopened.state()
    XCTAssertEqual(state["connections"].elements?.first?["tokenEnding"].string, "…alue")
  }

  func testFailedMetadataWriteRollsBackTokenAndInMemoryRows() async throws {
    let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), owner = try tasks(root, secrets: secrets)
    try await seedTasks(owner)
    let file = root.appendingPathComponent(BackendConnectedTasksService.fileName)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    await reject { try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-value") }
    XCTAssertNil(try secrets.read("cts-one"))
    let state = try await owner.state()
    XCTAssertTrue(state["connections"].elements?.first?["tokenEnding"].isNullish == true)
  }

  func testAccountRevocationDuringPrivateGraphProbeRejectsFinalTokenAndMetadata() async throws {
    // Expanded cases: account revocation and attachment detach while the provider probe awaits.
    for cancelAccount in [true, false] {
      let root = try disk(), secrets = BackendConnectedTasksMemorySecrets(), gate = G58Pause()
      let owner = try tasks(root, secrets: secrets, transport: G58Transport(pause: gate))
      try await seedTasks(owner)
      _ = try await owner.cloudInsertTokenIfAbsent("cts-one", "synthetic-current")
      let before = try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName))
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let pending = Task {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          try await owner.update("cts-one", .object([.init("token", .string("synthetic-new"))]))
        }
      }
      await gate.entered()
      (cancelAccount ? account : attachment).invalidate()
      await gate.resume()
      await reject { try await pending.value }
      XCTAssertEqual(try secrets.read("cts-one"), "synthetic-current")
      XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(BackendConnectedTasksService.fileName)), before)
    }
  }

  func testUnwitnessedOldCallerScopeCannotCommitServerOrTaskMetadata() async throws {
    let root = try disk(), owner = servers(root), task = try tasks(root.appendingPathComponent("tasks"))
    try await seedTasks(task)
    let caller = BackendArrivalB10Scope(subject: subject, revision: "old-snapshot", rpc: .init(caller: .internalEngine, ownerID: "fixture"),
      projects: nil, folders: nil, providers: nil)
    XCTAssertThrowsError(try BackendArrivalServerTokenWriter.$callerScope.withValue(caller) {
      try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
    })
    await reject {
      try await BackendArrivalServerTokenWriter.$callerScope.withValue(caller) { try await task.cloudPutConnection(self.connection("Changed")) }
    }
  }

  func testRestrictedReferenceDiscoveryRefusesBeforeAnyLogicalOwnerRead() async throws {
    let owner = credentials(try disk()), calls = G58Counter()
    try owner.arrivalInstallReferences(subject: subject, account: .init(), attachment: .init(), read: {
      calls.bump(); return []
    }, resolve: { _ in calls.bump(); throw CloudFailure.unavailable })
    let scope = BackendArrivalB10Scope(subject: subject, revision: "restricted", rpc: .init(caller: .internalEngine, ownerID: "fixture"),
      projects: ["project-one"], folders: nil, providers: nil)
    await reject {
      try await BackendArrivalServerTokenWriter.$callerScope.withValue(scope) { try await owner.arrivalReferenceSnapshot() }
    }
    XCTAssertEqual(calls.value, 0)
  }

  func testActualRootReservationReleasesAfterFailedStage() async throws {
    let root = try disk(), registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json")), account = CloudArrivalWriteLifetime()
    _ = try await registry.save(.init(id: "project-one", name: "Fixture", folders: [root.path]))
    let hash = CloudSyncBytes.hash(Data(subject.utf8))
    let cloudAccount = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: device)
    let directory = try cloudAccount.directory(owner: root, namespace: "records")
    let graph = try CloudBrainAgentsStore(directory: directory, account: cloudAccount, clock: .service { 1_800_000_000_000 })
    let lean = BackendCloudLeanProjects(registry: registry, deleteStateRoot: root.appendingPathComponent("marks"))
    _ = try lean.adapter(store: graph, account: cloudAccount,
      origins: CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: hash))
    lean.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture" }, serviceTime: { 1_800_000_000_000 })
    let fence = BackendArrivalW6Background.Fence(account: account, local: .init(), current: {})
    try await registry.arrivalB8Bind(.init(subject: subject, device: device, epoch: 1,
      directory: directory.appendingPathComponent("arrival"), fence: fence, required: { _ in true }))
    let revision = try registry.arrivalB1RootRevision()
    await reject {
      try await BackendArrivalServerTokenWriter.withRegisteredRoots(registry: registry, projectIds: ["project-one"],
        expectedRevision: revision, lifetime: account) { () async throws -> Void in throw CloudFailure.unavailable }
    }
    let next = try await registry.arrivalReserveRoots(projectIds: ["project-one"], expectedRevision: revision, lifetime: account)
    try next.withCommit {}
    await next.release()
  }

  func testWrongRootRevisionRejectsBeforeServerWriter() async throws {
    let root = try disk(), registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json")), owner = servers(root)
    await reject {
      try await BackendArrivalServerTokenWriter.withRegisteredRoots(registry: registry, projectIds: [],
        expectedRevision: "not-the-durable-revision", lifetime: .init()) {
          try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
        }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: owner.file.path))
  }

  func testExistingAIToolsDoNotGainAnyBinOrCredentialEscapeRoute() throws {
    let tools = try BackendServersTools.definitions()
    XCTAssertEqual(tools.map(\.id), ["servers.look", "servers.logs", "servers.control"])
    XCTAssertFalse(tools.contains { $0.wireName.lowercased().contains("bin") || $0.wireName.lowercased().contains("secret") })
    XCTAssertTrue(tools.allSatisfy { $0.inputSchema["properties"]["reference"].isNullish })
  }
}

private final class G58Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func bump() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

private final class G58Cipher: @unchecked Sendable {
  private let lock = NSLock()
  private var encryptCount = 0, decryptCount = 0, availableCount = 0
  var encryptions: Int { lock.withLock { encryptCount } }
  var decryptions: Int { lock.withLock { decryptCount } }
  var availabilityChecks: Int { lock.withLock { availableCount } }
  var port: BackendBrowserPasswordsCipher {
    .init(available: { self.lock.withLock { self.availableCount += 1 }; return true }, decrypt: {
      self.lock.withLock { self.decryptCount += 1 }
      return String(decoding: $0, as: UTF8.self)
    }, encrypt: { value, _ in
      self.lock.withLock { self.encryptCount += 1 }
      return Data(value.utf8)
    })
  }
}

private actor G58Pause {
  private var didEnter = false
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []
  private var paused: CheckedContinuation<Void, Never>?
  func pause() async {
    await withCheckedContinuation { continuation in
      didEnter = true
      paused = continuation
      let waiters = entryWaiters; entryWaiters = []
      for waiter in waiters { waiter.resume() }
    }
  }
  func entered() async {
    if didEnter { return }
    await withCheckedContinuation { entryWaiters.append($0) }
  }
  func resume() { let continuation = paused; paused = nil; continuation?.resume() }
}

private struct G58Transport: BackendConnectedTasksTransport {
  let pause: G58Pause?
  init(pause: G58Pause? = nil) { self.pause = pause }
  func send(_ request: BackendConnectedTasksHTTPRequest) async throws -> BackendConnectedTasksHTTPResponse {
    if request.method == "GET" { return .init(status: 404, body: Data()) }
    let body = try NativeRPCValue.parseJSON(request.body)
    let result: NativeRPCValue
    switch body["method"].string {
    case "initialize": result = .object([.init("protocolVersion", .string("2025-03-26")),
      .init("serverInfo", .object([.init("name", .string("Fixture")), .init("version", .string("1"))])),
      .init("capabilities", .object([.init("tools", .object([]))]))])
    case "notifications/initialized": return .init(status: 202, body: Data())
    case "tools/list":
      if let pause { await pause.pause() }
      result = .object([.init("tools", .array([.object([.init("name", .string("list_tasks")),
        .init("description", .string("List tasks")), .init("inputSchema", .object([.init("type", .string("object")), .init("properties", .object([]))]))])]))])
    default: throw CloudFailure.unavailable
    }
    return .init(status: 200, headers: ["content-type": "application/json"], body: try NativeRPCValue.object([
      .init("jsonrpc", .string("2.0")), .init("id", body["id"]), .init("result", result)]).encodedJSON())
  }
}
