import CryptoKit
import Darwin
import Foundation
import Security
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Two isolated disks, the released engine/graph, and an authenticated escrow fixture.
/// No app, network, real Keychain, provider process or other worktree is used.
final class CloudReleasedKeysTests: XCTestCase, @unchecked Sendable {
  func testCachedKeyPathNamesStillSeeCaseClashesAndRejectLinks() throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A"), home = disk.appendingPathComponent("Home")
    try rig.write(Data("fixture".utf8), "Home/keys/service.key", at: disk)
    let reads = LooseKeysClock(), checks = LooseKeysClock()
    let plain = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path)
    ], entries: { path in reads.advance(1); return try BackendArrivalPaths.diskEntries(path) },
      validateCurrent: { checks.advance(1) })
    let paths = plain.reusingDirectoryNames(BackendArrivalDirectoryNames())
    let key = try PortablePath(anchor: .home, segments: ["keys", "service.key"])
    XCTAssertEqual(try paths.project(key), home.appendingPathComponent("keys/service.key").path)
    let read = reads.value, checked = checks.value
    _ = try paths.project(key)
    XCTAssertEqual(reads.value, read, "Unchanged folders are not listed and lowercased for every key")
    XCTAssertGreaterThan(checks.value, checked, "Authority is still checked on every projection")
    let lower = home.appendingPathComponent("keys/service.key").path
    let upper = home.appendingPathComponent("keys/Service.key").path
    XCTAssertEqual(rename(lower, upper), 0)
    XCTAssertThrowsError(try paths.project(key))
    XCTAssertEqual(rename(upper, lower), 0)
    _ = try paths.project(key)
    try FileManager.default.removeItem(at: home.appendingPathComponent("keys/service.key"))
    try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent("keys/service.key").path,
      withDestinationPath: home.appendingPathComponent("elsewhere.key").path)
    XCTAssertThrowsError(try paths.project(key))
  }
  func testUnchangedKeyPartsKeepTheirEncryptedBytesAndStillRepairPrivatePermissions() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A")
    let value = Data((0..<65_537).map { UInt8($0 % 251) })
    try rig.write(value, "Home/keys/service.key", at: disk)
    let owner = try rig.looseRaw(disk)
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
      local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await owner.use(keys: keys)
    let first = try await owner.capture()
    let state = disk.appendingPathComponent("Data/project-secret-files/loose-key-parts")
      .appendingPathComponent(keys.shared(Data("loose-file-account".utf8)))
    let parts = try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil).filter {
      $0.lastPathComponent.range(of: "^[0-9a-f]{64}-[0-9]+$", options: .regularExpression) != nil
    }
    XCTAssertGreaterThan(parts.count, 1)
    let encrypted = try parts.map { try Data(contentsOf: $0) }
    let second = try await owner.capture()
    XCTAssertEqual(first, second)
    XCTAssertEqual(try parts.map { try Data(contentsOf: $0) }, encrypted, "An idle capture must not rewrite unchanged encrypted parts")
    let part = try XCTUnwrap(parts.first)
    XCTAssertEqual(chmod(part.path, 0o644), 0)
    XCTAssertEqual(chmod(state.path, 0o755), 0)
    _ = try await owner.capture()
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: part.path)[.posixPermissions] as? NSNumber, 0o600)
    XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? NSNumber, 0o700)
    let linked = disk.appendingPathComponent("retained-part-link")
    XCTAssertEqual(link(part.path, linked.path), 0)
    _ = try await owner.capture()
    var info = stat()
    XCTAssertEqual(lstat(part.path, &info), 0)
    XCTAssertEqual(info.st_nlink, 1, "A retained hard link must still be replaced by a private file")
    let edited = Data(repeating: 42, count: value.count)
    try rig.write(edited, "Home/keys/service.key", at: disk)
    let changed = try await owner.capture()
    XCTAssertNotEqual(changed, first)
    XCTAssertEqual(try Data(contentsOf: disk.appendingPathComponent("Home/keys/service.key")), edited)
  }
  func testSharedUnlockArrivesWithEveryOtherMacOffAndV2Off() async throws {
    let rig = try ReleasedKeysRig()
    defer { rig.remove() }
    let a = try await rig.mac("A", stores: [])
    await a.graph.catchUp()
    try await a.recovery.prepare()
    let root = try require(try await a.local.read())
    expectTrue(await rig.escrow.hasEscrow())
    await a.stop()
    try FileManager.default.removeItem(at: a.root)
    let b = try await rig.mac("B", stores: [])
    await b.graph.catchUp()
    let arrived = try require(try await b.local.read())
    expectEqual(arrived.root, root.root)
    expectTrue(arrived.acknowledged == true)
    expectTrue(FileManager.default.fileExists(atPath: b.root.appendingPathComponent("protected/key").path))
    expectEqual(await rig.escrow.operations(), ["escrow", "release", "ack"])
    expectEqual(await b.ui.confirmationCount, 0)
    expectTrue(await b.ui.displays.isEmpty)
    await b.stop()
  }

  func testKeysAndKeyFilesArriveFromCloudOnCleanMacWithSourceOff() async throws {
    let rig = try ReleasedKeysRig()
    defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let large = Data((0..<130_001).map { UInt8($0 % 251) })
    try rig.write(large, "Home/keys/large.key", at: aRoot)
    try rig.write(Data("hidden-key-fixture".utf8), "Home/project/.private/service.key", at: aRoot)
    try rig.write(Data("aws_access_key_id=fixture\naws_secret_access_key=fixture-secret\n".utf8), "Home/.aws/credentials", at: aRoot)
    try rig.write(Data("fixture-project\n".utf8), "Home/project/README.md", at: aRoot)
    try rig.write(Data("TOKEN=fixture-legacy\n".utf8), "Home/project/.env", at: aRoot)
    let a = try await rig.mac("A", stores: try rig.projectAndLoose(aRoot))
    await a.graph.catchUp(); try await a.recovery.prepare()
    expectGreater(await rig.feed.operationCount(), 8)
    expectEqual(try await a.engine.coverage(sourceId: "key-files").items, 3)
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    try rig.write(Data("fixture-project\n".utf8), "Home/project/README.md", at: bRoot)
    let b = try await rig.mac("B", stores: try rig.projectAndLoose(bRoot))
    await b.graph.catchUp()
    expectEqual(try String(contentsOf: bRoot.appendingPathComponent("Home/project/.env"), encoding: .utf8), "TOKEN=fixture-legacy\n")
    expectEqual(try Data(contentsOf: bRoot.appendingPathComponent("Home/keys/large.key")), large)
    expectEqual(try Data(contentsOf: bRoot.appendingPathComponent("Home/project/.private/service.key")), Data("hidden-key-fixture".utf8))
    expectTrue(try String(contentsOf: bRoot.appendingPathComponent("Home/.aws/credentials"), encoding: .utf8).contains("fixture-secret"))
    expectEqual(try FileManager.default.attributesOfItem(atPath: bRoot.appendingPathComponent("Home/keys/large.key").path)[.posixPermissions] as? NSNumber, 0o600)
    // The "Keys and key files" row reads these owners' own counts on B (the store's count, or its capture count).
    let keys = await b.engine.placementProgress().first { $0.kind == .keys }
    let owned = try await b.engine.coverage(sourceId: "key-files").items + ((try? await b.engine.coverage(sourceId: "project-files").items) ?? 0)
    expectEqual(keys?.counts.arrivedItems.value, Int64(owned))
    expectGreater(owned, 2)
    expectEqual(keys?.counts.arrivingItems.value, 0)
    expectEqual(keys?.complete, true)
    await b.stop()
  }

  func testSSHArrivesWithAliasesIncludesKeysAndThisMacPaths() async throws {
    let rig = try ReleasedKeysRig()
    defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let aHome = aRoot.appendingPathComponent("Home")
    try rig.write(Data("Include \"\(aHome.path)/.ssh/conf.d/*.conf\"\nHost work\n HostName example.test\n IdentityFile \"\(aHome.path)/.ssh/id_ed25519\"\n ControlPath \"\(aHome.path)/.ssh/cm-%C\"\n".utf8), "Home/.ssh/config", at: aRoot)
    try rig.write(Data("Host extra\n User fixture\n".utf8), "Home/.ssh/conf.d/extra.conf", at: aRoot)
    try rig.write(Data("ssh-key-fixture".utf8), "Home/.ssh/id_ed25519", at: aRoot)
    try rig.write(Data("example.test ssh-ed25519 Zml4dHVyZQ==\n".utf8), "Home/.ssh/known_hosts", at: aRoot)
    let a = try await rig.mac("A", stores: [try rig.loose(aRoot)])
    await a.graph.catchUp(); try await a.recovery.prepare()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    let b = try await rig.mac("B", stores: [try rig.loose(bRoot)])
    await b.graph.catchUp()
    let config = try String(contentsOf: bRoot.appendingPathComponent("Home/.ssh/config"), encoding: .utf8)
    expectTrue(config.contains(bRoot.appendingPathComponent("Home/.ssh/id_ed25519").path))
    expectTrue(config.contains(bRoot.appendingPathComponent("Home/.ssh/conf.d/*.conf").path))
    expectFalse(config.contains(aHome.path))
    expectEqual(try Data(contentsOf: bRoot.appendingPathComponent("Home/.ssh/id_ed25519")), Data("ssh-key-fixture".utf8))
    expectTrue(FileManager.default.fileExists(atPath: bRoot.appendingPathComponent("Home/.ssh/conf.d/extra.conf").path))
    expectTrue(FileManager.default.fileExists(atPath: bRoot.appendingPathComponent("Home/.ssh/known_hosts").path))
    await b.stop()
  }

  func testPortableAISignInsAndGitHubArriveWithProfileMapping() async throws {
    let rig = try ReleasedKeysRig()
    defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let profile = try await accountsA.0.create(name: "Work Codex", provider: "codex", vaultManaged: false)
    let credential = #"{"OPENAI_API_KEY":"fixture-portable-openai-key"}"#
    try BackendAccountFiles.writeAtomic(Data(credential.utf8), to: URL(fileURLWithPath: profile.configDir).appendingPathComponent("auth.json"))
    let rotating = try await accountsA.0.create(name: "Personal Claude", provider: "claude", vaultManaged: false)
    try BackendAccountFiles.writeAtomic(Data(#"{"claudeAiOauth":{"refreshToken":"fixture-rotating","accessToken":"fixture"}}"#.utf8), to: URL(fileURLWithPath: rotating.configDir).appendingPathComponent(".credentials.json"))
    let gemini = Data(#"{"refresh_token":"fixture-gemini-refresh","access_token":"fixture-gemini-access"}"#.utf8)
    let geminiAccount = Data(#"{"active":"fixture@example.test","old":[]}"#.utf8)
    try rig.write(gemini, "Home/.gemini/oauth_creds.json", at: aRoot)
    try rig.write(geminiAccount, "Home/.gemini/google_accounts.json", at: aRoot)
    let githubA = try await rig.github(aRoot), githubB = try await rig.github(bRoot)
    // As the app writes it (BackendGitHubAuthenticator.swift:314): a saved GitHub sign-in always names its host.
    try rig.write(Data(#"{"version":1,"host":"github.com","token":"gho_fixturePortable1234567890123456789","login":"fixture"}"#.utf8), "Data/github/auth.json", at: aRoot)
    let a = try await rig.mac("A", stores: [BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1,
      evidence: { $0.id == rotating.id ? .machineBoundRotating : .portable }).deleteRuleStore(stateRoot: aRoot.appendingPathComponent("Data/project-secret-files"), gate: { true }, serviceClock: { CloudSecretsFixtureServer.now }), githubA])
    await a.graph.catchUp(); try await a.recovery.prepare(); _ = try await a.engine.flush()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    let actualOwnerB = BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1)
    let hostedB = BackendCloudProviderLogins(forward: { operation, arguments in
      try await BackendCloudProviderLoginsRPC.perform(owner: actualOwnerB, arguments: [.string(operation)] + arguments,
        context: .init(caller: .nativeApp, ownerID: "fixture-native"))
    })
    let b = try await rig.mac("B", stores: [hostedB.deleteRuleStore(stateRoot: bRoot.appendingPathComponent("Data/project-secret-files"), gate: { true }, serviceClock: { CloudSecretsFixtureServer.now }), githubB])
    await b.graph.catchUp()
    let profiles = try await accountsB.0.list()
    let copied = try require(profiles.first { $0.id == profile.id })
    expectEqual(copied.name, profile.name)
    expectTrue(copied.configDir.hasPrefix(bRoot.path))
    expectEqual(try String(contentsOf: URL(fileURLWithPath: copied.configDir).appendingPathComponent("auth.json"), encoding: .utf8), credential)
    let asksOnce = try require(profiles.first { $0.id == rotating.id })
    expectFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: asksOnce.configDir).appendingPathComponent(".credentials.json").path))
    expectEqual(try Data(contentsOf: bRoot.appendingPathComponent("Home/.gemini/oauth_creds.json")), gemini)
    expectEqual(try Data(contentsOf: bRoot.appendingPathComponent("Home/.gemini/google_accounts.json")), geminiAccount)
    let github = try NativeRPCValue.parseJSON(Data(contentsOf: bRoot.appendingPathComponent("Data/github/auth.json")))
    expectEqual(github["token"].string, "gho_fixturePortable1234567890123456789")
    await b.stop()
  }

  func testRotatingCodexLoginArrivesAsOneExistingSignInRowWithoutCopyingItsTokens() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let profile = try await accountsA.0.create(name: "Personal Codex", provider: "codex", vaultManaged: false)
    let credential = Data(#"{"auth_mode":"chatgpt","tokens":{"access_token":"fixture-access","refresh_token":"fixture-rotating","account_id":"fixture-account"}}"#.utf8)
    try BackendAccountFiles.writeAtomic(credential, to: URL(fileURLWithPath: profile.configDir).appendingPathComponent("auth.json"))
    let sourceA = BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1)
    let captured = try await sourceA.capture()
    let metadata = try BackendCloudSecretsRecords.decode(BackendCloudProviderLogins.Value.self,
      require(captured.first), source: "provider-logins", domain: .app)
    expectTrue(metadata.needsSignIn); expectTrue(metadata.slots.isEmpty)
    let a = try await rig.mac("A", stores: [sourceA])
    await a.graph.catchUp(); try await a.recovery.prepare()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    let b = try await rig.mac("B", stores: [BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1)])
    await b.graph.catchUp(); await b.graph.catchUp()
    let profiles = try await accountsB.0.list().filter { $0.id == profile.id }
    expectEqual(profiles.count, 1)
    let imported = try require(profiles.first)
    expectEqual(imported.name, profile.name)
    expectFalse(FileManager.default.fileExists(atPath: URL(fileURLWithPath: imported.configDir).appendingPathComponent("auth.json").path))
    expectTrue(await accountsB.1.summary(imported.id) == nil)
    await b.stop()
  }

  func testDefaultClaudeKeychainCredentialsArriveThroughTheExistingBroker() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let credential = #"{"claudeAiOauth":{"accessToken":"fixture-access","refreshToken":"fixture-refresh"}}"#
    let keychainA = try ReleasedProviderKeychain(file: aRoot.appendingPathComponent("protected/provider-keychain"), seed: ["Claude Code-credentials": credential])
    let keychainB = try ReleasedProviderKeychain(file: bRoot.appendingPathComponent("protected/provider-keychain"), seed: [:])
    let brokerA = try await BackendAccountBroker.offline(configuration: accountsA.0.configuration, profiles: accountsA.0, vault: accountsA.1,
      runner: { await keychainA.run($0, input: $1) })
    let brokerB = try await BackendAccountBroker.offline(configuration: accountsB.0.configuration, profiles: accountsB.0, vault: accountsB.1,
      runner: { await keychainB.run($0, input: $1) })
    do {
      let sourceA = BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1, broker: brokerA)
      let sourceB = BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1, broker: brokerB)
      let a = try await rig.mac("A", stores: [sourceA])
      await a.graph.catchUp(); try await a.recovery.prepare()
      await a.stop(); await brokerA.close()
      try FileManager.default.removeItem(at: aRoot)
      let b = try await rig.mac("B", stores: [sourceB])
      await b.graph.catchUp()
      expectEqual(await keychainB.value("Claude Code-credentials"), credential)
      let disk = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: bRoot.appendingPathComponent("protected/provider-keychain")))
      expectEqual(disk["Claude Code-credentials"], credential)
      await b.stop(); await brokerB.close()
    } catch { await brokerA.close(); await brokerB.close(); throw error }
  }

  func testDefaultGeminiKeychainCredentialsArriveThroughTheExistingBroker() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let credential = #"{"access_token":"fixture-access","refresh_token":"fixture-refresh"}"#
    let keychainA = try ReleasedProviderKeychain(file: aRoot.appendingPathComponent("protected/provider-keychain"), seed: ["gemini-cli-oauth": credential])
    let keychainB = try ReleasedProviderKeychain(file: bRoot.appendingPathComponent("protected/provider-keychain"), seed: [:])
    let brokerA = try await BackendAccountBroker.offline(configuration: accountsA.0.configuration, profiles: accountsA.0, vault: accountsA.1,
      runner: { await keychainA.run($0, input: $1) })
    let brokerB = try await BackendAccountBroker.offline(configuration: accountsB.0.configuration, profiles: accountsB.0, vault: accountsB.1,
      runner: { await keychainB.run($0, input: $1) })
    do {
      let a = try await rig.mac("A", stores: [BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1, broker: brokerA)])
      await a.graph.catchUp(); try await a.recovery.prepare()
      await a.stop(); await brokerA.close(); try FileManager.default.removeItem(at: aRoot)
      let b = try await rig.mac("B", stores: [BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1, broker: brokerB)])
      await b.graph.catchUp()
      let disk = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: bRoot.appendingPathComponent("protected/provider-keychain")))
      expectEqual(disk["gemini-cli-oauth"], credential)
      await b.stop(); await brokerB.close()
    } catch { await brokerA.close(); await brokerB.close(); throw error }
  }

  func testProviderCredentialPayloadCannotAddressAnUnrelatedFile() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let accounts = try rig.accounts(rig.disk("A"))
    let profile = try require(try await accounts.0.find("system:codex"))
    var portable = profile; portable.configDir = ""
    let owner = BackendCloudProviderLogins(profiles: accounts.0, vault: accounts.1)
    let record = try BackendCloudSecretsRecords.record("provider-logins", profile.id, .app,
      BackendCloudProviderLogins.Value(profile: portable, slots: ["file:settings.json": "fixture"], needsSignIn: false))
    do { try await owner.validate(record); XCTFail("An unrelated file was admitted") }
    catch { expectEqual(error as? CloudFailure, .invalidRequest) }
  }

  func testIncompleteFileDoesNotPretendToBePlacedAndPartsSurviveRestart() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B")
    try rig.write(Data(repeating: 19, count: 50_000), "Home/keys/test.key", at: a)
    let rawA = try rig.looseRaw(a), rawB = try rig.looseRaw(b)
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await rawA.use(keys: keys); await rawB.use(keys: keys)
    let records = try await rawA.capture()
    expectEqual(records.count, 5)
    for record in records.dropLast() { _ = try await rawB.merge(record) }
    expectFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("Home/keys/test.key").path))
    let reopened = try rig.looseRaw(b); await reopened.use(keys: keys)
    _ = try await reopened.merge(records.last!)
    expectEqual(try Data(contentsOf: b.appendingPathComponent("Home/keys/test.key")), Data(repeating: 19, count: 50_000))
  }

  func testAHandDeletedKeyStaysAbsentAfterRestartAndNewCloudVersion() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B")
    try rig.write(Data(repeating: 19, count: 50_000), "Home/keys/test.key", at: a)
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    let sender = try rig.loose(a), first = try rig.loose(b)
    await sender.use(keys: keys); await first.use(keys: keys)
    let records = try await sender.capture()
    for record in records { _ = try await first.merge(record) }
    expectEqual(try await first.items().count, 1)
    try FileManager.default.removeItem(at: b.appendingPathComponent("Home/keys/test.key"))
    let reopened = try rig.loose(b); await reopened.use(keys: keys)
    _ = try await reopened.capture()
    try rig.write(Data(repeating: 29, count: 50_000), "Home/keys/test.key", at: a)
    for record in try await sender.capture() { _ = try await reopened.merge(record) }
    expectFalse(FileManager.default.fileExists(atPath: b.appendingPathComponent("Home/keys/test.key").path))
    expectEqual(try await reopened.notHere().count, 1)
    let item = try require(try await reopened.notHere().first?.item)
    expectEqual(try await reopened.bringBack([item], to: .thisMac).count, 1)
    expectEqual(try Data(contentsOf: b.appendingPathComponent("Home/keys/test.key")), Data(repeating: 29, count: 50_000))
  }

  func testAKeyFileUsesOneExistingBinItemAndPutBackRestoresAllParts() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A")
    let data = Data(repeating: 17, count: 65_000)
    try rig.write(data, "Home/keys/test.key", at: disk)
    let owner = try rig.loose(disk)
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await owner.use(keys: keys)
    let records = try await owner.capture()
    let shelf = BackendCloudShelfSealed.items(records, projectNames: [:])
    // 25 Dec: key files stay in the Cloud and on computers; the phones' list of saved passwords does not name them.
    expectFalse(records.isEmpty)
    expectEqual(shelf[.savedPasswords]?.count, 0)
    // 31 Dec: the Mac Cloud page can Show the selected local key file through its checked reader.
    expectTrue(BackendCloudSecretsGraph.revealable(sourceId: "key-files"))
    // Keep the same protected parts a returning Mac has downloaded.
    for record in records { _ = try await owner.merge(record) }
    let item = try require(try await owner.items().first)
    expectEqual(try await owner.items().count, 1)
    let actor = CloudDeleteActor(by: .person, mac: UUID().uuidString.lowercased(), macName: "Fixture", at: CloudSecretsFixtureServer.now, group: UUID().uuidString.lowercased())
    let group = try await owner.deleteItems([item], scope: .everywhere, by: actor)
    expectEqual(group.items.count, 1)
    expectFalse(FileManager.default.fileExists(atPath: disk.appendingPathComponent("Home/keys/test.key").path))
    expectEqual(try await owner.captureRemovals().count, records.count)
    expectEqual(try await owner.putBackGroup(group.id).count, 1)
    expectEqual(try Data(contentsOf: disk.appendingPathComponent("Home/keys/test.key")), data)
  }

  func testProtectedProjectKeysWaitForTheActualProjectRootAndThenArrive() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B"), ready = ReleasedProjectReady()
    try rig.write(Data("project-key".utf8), "Home/project/.hidden/key.pem", at: a)
    let sender = try rig.looseRaw(a)
    let home = b.appendingPathComponent("Home"), chosen = home.appendingPathComponent("chosen-project")
    let receiver = BackendCloudLooseKeyFiles(stateRoot: b.appendingPathComponent("Data/project-secret-files"), paths: {
      var anchors = [try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: home.path)]
      if await ready.value { anchors.append(try .init(identity: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "primary"), localPath: chosen.path)) }
      return try BackendArrivalPaths(anchors: anchors)
    }, roots: { [] }, requireWriter: {})
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await sender.use(keys: keys); await receiver.use(keys: keys)
    for record in try await sender.capture() { try await receiver.validate(record); _ = try await receiver.merge(record) }
    expectFalse(FileManager.default.fileExists(atPath: chosen.appendingPathComponent(".hidden/key.pem").path))
    try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
    await ready.set()
    _ = try await receiver.capture()
    expectEqual(try Data(contentsOf: chosen.appendingPathComponent(".hidden/key.pem")), Data("project-key".utf8))
  }

  func testLooseKeysRespectTheRetainedProjectOwnersLocalChoice() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A"), home = disk.appendingPathComponent("Home"), project = home.appendingPathComponent("project")
    try rig.write(Data("TOKEN=fixture\n".utf8), "Home/project/.env", at: disk)
    try rig.write(Data("fixture-hidden-key".utf8), "Home/project/.hidden/service.key", at: disk)
    try rig.write(Data("fixture-global-key".utf8), "Home/keys/service.key", at: disk)
    let retained = BackendProjectSecretFilesStore(stateRoot: disk.appendingPathComponent("Data/project-secret-files"),
      projects: { [.init(id: "fixture-project", name: "Fixture", folders: [project.path])] },
      deviceName: { "Fixture" }, gate: { .open }, home: home.path, walkReuse: 0)
    let loose = try rig.looseRaw(disk, ownedFiles: { try await retained.releasedOwnedPaths() })
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await retained.use(keys: keys); await loose.use(keys: keys)
    try await retained.setKeepOnThisMac(true)
    let kept = try await loose.capture().filter { $0.payload.raw["parent"].string == nil }
    expectEqual(kept.count, 1)
    let file = try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, require(kept.first), source: "key-files", domain: .project)
    expectEqual(file.path.anchor, .home)
    try await retained.setKeepOnThisMac(false)
    let sent = try await loose.capture().filter { $0.payload.raw["parent"].string == nil }
    expectEqual(sent.count, 2)
    let files = try sent.map { try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, $0, source: "key-files", domain: .project) }
    expectFalse(files.contains { $0.path.segments.last == ".env" })
  }

  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): every capture walked all the folders again (a full core on his MacBook). A capture
  /// with nothing changed now uses the last walk's answer and gives the same records; a found file that is gone walks
  /// again at once, and after the 10-minute gap a changed folder is walked again and its new key file found.
  func testKeyFilesAreNotWalkedAgainWhileNothingChanged() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A"), home = disk.appendingPathComponent("Home"), project = home.appendingPathComponent("project")
    try rig.write(Data("fixture-global-key".utf8), "Home/keys/service.key", at: disk)
    try rig.write(Data("fixture-hidden-key".utf8), "Home/project/.hidden/deploy.pem", at: disk)
    let clock = LooseKeysClock()
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path),
      .init(identity: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "primary", segments: []), localPath: project.path)])
    let owner = BackendCloudLooseKeyFiles(stateRoot: disk.appendingPathComponent("Data/project-secret-files"), paths: { paths }, roots: {
      ["keys", ".ssh"].map { home.appendingPathComponent($0).path } + [project.path]
    }, requireWriter: {}, now: { clock.value })
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await owner.use(keys: keys)
    func files(_ records: [CloudSecretRecord]) throws -> [BackendCloudLooseKeyFiles.File] {
      try records.filter { $0.payload.raw["parent"].string == nil }.map {
        try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, $0, source: "key-files", domain: .project)
      }
    }
    func names(_ records: [CloudSecretRecord]) throws -> Set<String> { Set(try files(records).compactMap { $0.path.segments.last }) }

    let first = try await owner.capture()
    expectEqual(await owner.walks, 1)
    expectEqual(try names(first), ["service.key", "deploy.pem"])
    let second = try await owner.capture()
    expectEqual(await owner.walks, 1)   // nothing changed: no second walk
    expectEqual(second.map(\.recordId), first.map(\.recordId))
    expectEqual(try files(second), try files(first))

    // A found file that is gone: walked again at once, and it is no longer there.
    try FileManager.default.removeItem(at: project.appendingPathComponent(".hidden/deploy.pem"))
    let third = try await owner.capture()
    expectEqual(await owner.walks, 2)
    expectEqual(try names(third), ["service.key"])
    _ = try await owner.capture()
    expectEqual(await owner.walks, 2)

    // A new key file in a walked folder: found by the walk after the gap.
    try rig.write(Data("fixture-new-key".utf8), "Home/keys/new.key", at: disk)
    clock.advance(BackendCloudLooseKeyFiles.walkGap)
    let later = try await owner.capture()
    expectEqual(await owner.walks, 3)
    expectEqual(try names(later), ["service.key", "new.key"])
  }

  /// d24 perf: a walk after a small change judges only the names of the folders that changed, and finds exactly what a
  /// walk of everything finds: a new key, a removed key, a folder that becomes a key folder by its name, a checkout.
  func testAWalkAfterASmallChangeFindsWhatAWholeWalkFinds() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A"), home = disk.appendingPathComponent("Home"), project = home.appendingPathComponent("project")
    for n in 0..<12 {
      try rig.write(Data("source".utf8), "Home/project/part\(n)/inner/source.swift", at: disk)
      try rig.write(Data("fixture-\(n)".utf8), "Home/project/part\(n)/inner/service.pem", at: disk)
    }
    try rig.write(Data("notes".utf8), "Home/project/team-keys/notes.txt", at: disk)
    try rig.write(Data("plain".utf8), "Home/project/plain/token.txt", at: disk)
    let clock = LooseKeysClock()
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path),
      .init(identity: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "primary", segments: []), localPath: project.path)])
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    func made(_ state: String) async -> BackendCloudLooseKeyFiles {
      let owner = BackendCloudLooseKeyFiles(stateRoot: disk.appendingPathComponent(state), paths: { paths }, roots: { [project.path] }, requireWriter: {}, now: { clock.value })
      await owner.use(keys: keys)
      return owner
    }
    func ids(_ owner: BackendCloudLooseKeyFiles) async throws -> Set<String> {
      Set(try await owner.capture().filter { $0.payload.raw["parent"].string == nil }.map(\.recordId))
    }
    // Only a folder that stood still for 2 s is remembered.
    try await Task.sleep(nanoseconds: 2_200_000_000)
    let owner = await made("Data/one")
    let first = try await ids(owner)
    expectEqual(first.count, 13)
    let whole = await owner.foldersJudged
    expectTrue(whole >= 27)

    let files = FileManager.default
    let changes: [() throws -> Void] = [
      { try rig.write(Data("new".utf8), "Home/project/part3/inner/ordinary.swift", at: disk) },
      { try rig.write(Data("new".utf8), "Home/project/part4/inner/new.key", at: disk) },
      { try files.removeItem(at: project.appendingPathComponent("part5/inner/service.pem")) },
      { try files.moveItem(at: project.appendingPathComponent("plain"), to: project.appendingPathComponent("credentials")) },
      { try rig.write(Data("gitdir".utf8), "Home/project/team-keys/.git", at: disk) },
    ]
    for (n, change) in changes.enumerated() {
      try change()
      clock.advance(BackendCloudLooseKeyFiles.walkGap)
      let short = try await ids(owner), judged = await owner.foldersJudged
      let fresh = await made("Data/fresh\(n)")
      let all = try await ids(fresh)
      expectEqual(short, all)
      expectTrue(judged < 8)
    }
    // The safety net: once an hour every name is judged again.
    clock.advance(BackendCloudLooseKeyFiles.walkLongest)
    _ = try await owner.capture()
    let net = await owner.foldersJudged
    expectTrue(net >= whole)
  }

  /// d24 (24 Dec): the places left out come in another order by themselves (a dictionary's), and every time the whole walk
  /// began again. The same places in another order are no change; a place or a project that came or went is judged again
  /// alone; and the answer is always what a fresh walk of everything finds.
  func testAnotherOrderOrOneChangedPlaceDoesNotWalkEverythingAgain() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let disk = try rig.disk("A"), home = disk.appendingPathComponent("Home")
    let one = home.appendingPathComponent("one"), two = home.appendingPathComponent("two")
    for n in 0..<12 {
      try rig.write(Data("source".utf8), "Home/one/part\(n)/inner/source.swift", at: disk)
      try rig.write(Data("fixture-\(n)".utf8), "Home/one/part\(n)/inner/service.pem", at: disk)
    }
    try rig.write(Data("fixture-two".utf8), "Home/two/deep/two.pem", at: disk)
    try rig.write(Data("fixture-inner".utf8), "Home/one/build/inner.pem", at: disk)
    let clock = LooseKeysClock(), given = LooseKeysInputs()
    given.value = (roots: [one.path], left: (0..<4).map { one.appendingPathComponent("part\($0)/inner/service.pem").path })
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    func made(_ state: String) async -> BackendCloudLooseKeyFiles {
      let owner = BackendCloudLooseKeyFiles(stateRoot: disk.appendingPathComponent(state), paths: {
        var anchors = [try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home, segments: []), localPath: home.path)]
        for root in given.value.roots {
          let id = "fixture-" + URL(fileURLWithPath: root).lastPathComponent
          anchors.append(try .init(identity: PortablePath(anchor: .project, projectId: id, rootId: "primary", segments: []), localPath: root))
        }
        return try BackendArrivalPaths(anchors: anchors)
      }, roots: { given.value.roots }, ownedFiles: { given.value.left }, requireWriter: {}, now: { clock.value })
      await owner.use(keys: keys)
      return owner
    }
    func ids(_ owner: BackendCloudLooseKeyFiles) async throws -> Set<String> {
      Set(try await owner.capture().filter { $0.payload.raw["parent"].string == nil }.map(\.recordId))
    }
    // Only a folder that stood still for 2 s is remembered.
    try await Task.sleep(nanoseconds: 2_200_000_000)
    let owner = await made("Data/one")
    let first = try await ids(owner)
    expectEqual(first.count, 8)
    let whole = await owner.foldersJudged
    expectTrue(whole >= 25)

    given.value.left.reverse()
    let turned = try await ids(owner)
    expectEqual(turned, first)
    expectEqual(await owner.walks, 1)   // another order: the last answer, no walk

    let left = given.value.left, build = one.appendingPathComponent("build").path
    let changes: [(roots: [String], left: [String])] = [
      ([one.path], Array(left.dropLast())),                                            // a place no longer left out
      ([one.path], Array(left.dropLast()) + [one.appendingPathComponent("part9").path]),      // a whole folder left out
      ([one.path, two.path], left),                                                    // a project came
      ([two.path, build, one.path], left),                                             // a skipped folder became a project
      ([one.path], left),                                                              // both went again
    ]
    for (n, change) in changes.enumerated() {
      given.value = change
      let short = try await ids(owner), judged = await owner.foldersJudged
      let fresh = await made("Data/fresh\(n)")
      let all = try await ids(fresh)
      expectEqual(short, all)
      expectTrue(judged < 12)
    }
  }

  /// r12-keys-names (15 Dec 2026): a name that cannot travel (a ':' or '\' in it) refused its whole folder and, through it,
  /// the whole key-file source, so no key file of his MacBook reached Cloud. Now that name alone is left out (with all below
  /// it) and counted, and the records are exactly those of a disk without it. The arrival side uses the same walk.
  func testANameThatCannotTravelIsLeftOutAloneAndTheOtherKeyFilesStay() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B")
    for disk in [a, b] {
      try rig.write(Data("fixture-key-one".utf8), "Home/keys/one.key", at: disk)
      try rig.write(Data("fixture-key-two".utf8), "Home/keys/two.pem", at: disk)
    }
    // On A only: a key file whose name cannot travel, listed before the good ones.
    let keysA = a.appendingPathComponent("Home/keys")
    try Data("fixture-bad-name".utf8).write(to: keysA.appendingPathComponent("a:bad.key"))
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home, segments: []), localPath: a.appendingPathComponent("Home").path)])
    let found = try BackendArrivalW3Keys.discovery(roots: [keysA.path], ports: .init(paths: paths, excluded: { _ in false }))
    expectEqual(found.unportable, 1)
    expectTrue(found.waiting.isEmpty)
    expectEqual(Set(found.locations.compactMap { $0.file.segments.last }), ["one.key", "two.pem"])

    func files(_ records: [CloudSecretRecord]) throws -> [BackendCloudLooseKeyFiles.File] {
      try records.filter { $0.payload.raw["parent"].string == nil }.map {
        try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, $0, source: "key-files", domain: .project)
      }
    }
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    let withBad = try rig.looseRaw(a), without = try rig.looseRaw(b)
    await withBad.use(keys: keys); await without.use(keys: keys)
    let kept = try await withBad.capture()   // before: refused whole ("not available just now")
    let plain = try await without.capture()
    expectEqual(kept.map(\.recordId), plain.map(\.recordId))
    expectEqual(try files(kept), try files(plain))
    expectEqual(try files(kept).count, 2)

    // A folder whose name cannot travel is left out with everything in it: nothing below it is looked at.
    try FileManager.default.createDirectory(at: keysA.appendingPathComponent("b\\folder"), withIntermediateDirectories: false)
    try Data("fixture-below-bad".utf8).write(to: keysA.appendingPathComponent("b\\folder").appendingPathComponent("inner.key"))
    let again = try BackendArrivalW3Keys.discovery(roots: [keysA.path], ports: .init(paths: paths, excluded: { _ in false }))
    expectEqual(again.unportable, 2)
    expectTrue(again.waiting.isEmpty)
    expectEqual(Set(again.locations.compactMap { $0.file.segments.last }), ["one.key", "two.pem"])
  }

  /// r12-keys-save (15 Dec 2026): GnuPG's lock file and its second name (as on his MacBook) failed the whole capture at every
  /// look. Since 31 Dec a second name no longer keeps a key file out, so the locks are left out as what they are.
  func testGnuPGsLockFilesAreNoKeysAndTheOtherKeyFilesStay() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B")
    for disk in [a, b] {
      try rig.write(Data("fixture-key-one".utf8), "Home/keys/one.key", at: disk)
      try rig.write(Data("fixture-key-two".utf8), "Home/keys/two.pem", at: disk)
    }
    // On A only: a lock file and its second name in GnuPG's folder, listed before the good files.
    let keysA = a.appendingPathComponent("Home/keys/.gnupg")
    try FileManager.default.createDirectory(at: keysA, withIntermediateDirectories: true)
    try Data("fixture-lock".utf8).write(to: keysA.appendingPathComponent("a.lock"))
    try FileManager.default.linkItem(at: keysA.appendingPathComponent("a.lock"), to: keysA.appendingPathComponent(".#lk0x0.fixture.1"))
    func files(_ records: [CloudSecretRecord]) throws -> [BackendCloudLooseKeyFiles.File] {
      try records.filter { $0.payload.raw["parent"].string == nil }.map {
        try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, $0, source: "key-files", domain: .project)
      }
    }
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    let withLinks = try rig.looseRaw(a), without = try rig.looseRaw(b)
    await withLinks.use(keys: keys); await without.use(keys: keys)
    let kept = try await withLinks.capture()   // before: threw BackendArrivalKeys.Failure.unsafePath ("system error Failure 2")
    let plain = try await without.capture()
    expectEqual(kept.map(\.recordId), plain.map(\.recordId))
    expectEqual(try files(kept), try files(plain))
    expectEqual(Set(try files(kept).compactMap { $0.path.segments.last }), ["one.key", "two.pem"])
  }

  func testProviderCredentialFacadeIsNativeOnlyAndClassifiesWrites() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let accounts = try rig.accounts(rig.disk("A"))
    let owner = BackendCloudProviderLogins(profiles: accounts.0, vault: accounts.1)
    do {
      _ = try await BackendCloudProviderLoginsRPC.perform(owner: owner, arguments: [.string("capture")],
        context: .init(caller: .page, ownerID: "fixture-page"))
      XCTFail("A page reached raw provider credentials")
    } catch { expectEqual(error as? CloudFailure, .gateClosed) }
    expectFalse(BackendAccountRPC.channels.contains(BackendCloudProviderLoginsRPC.channel))
    for operation in ["capture", "verify", "missing", "path", "merge", "remove"] {
      let request = try BackendHOSTAccountControlRequest(hostInstance: UUID(), attachment: UUID(),
        context: .init(caller: .nativeApp, ownerID: "fixture"), channel: BackendCloudProviderLoginsRPC.channel,
        arguments: [.string(operation)])
      expectEqual(request.mutation, ["merge", "remove"].contains(operation))
    }
  }

  func testADeviceBoundGitHubSignInDoesNotBlockPortableProviderCredentials() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let profile = try await accountsA.0.create(name: "Work Codex", provider: "codex", vaultManaged: false)
    let bytes = Data(#"{"OPENAI_API_KEY":"fixture-portable"}"#.utf8)
    try BackendAccountFiles.writeAtomic(bytes, to: URL(fileURLWithPath: profile.configDir).appendingPathComponent("auth.json"))
    let expires = Int(Date().timeIntervalSince1970 * 1000) + 3_600_000
    try rig.write(Data("{\"version\":1,\"host\":\"github.com\",\"token\":\"ghu_fixturePortable1234567890123456789\",\"login\":\"fixture\",\"clientKind\":\"github-app\",\"refreshToken\":\"ghr_fixture\",\"expiresAt\":\(expires)}".utf8), "Data/github/auth.json", at: aRoot)
    let a = try await rig.mac("A", stores: [BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1), try await rig.github(aRoot)])
    await a.graph.catchUp(); try await a.recovery.prepare()
    _ = try await a.engine.flush()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    let b = try await rig.mac("B", stores: [BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1), try await rig.github(bRoot)])
    await b.graph.catchUp()
    let copied = try require(try await accountsB.0.find(profile.id))
    expectEqual(try Data(contentsOf: URL(fileURLWithPath: copied.configDir).appendingPathComponent("auth.json")), bytes)
    expectFalse(FileManager.default.fileExists(atPath: bRoot.appendingPathComponent("Data/github/auth.json").path))
    await b.stop()
  }

  func testAnUnavailableAppSourceDoesNotBlockTheOtherReleasedAppSources() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let profile = try await accountsA.0.create(name: "Work Codex", provider: "codex", vaultManaged: false)
    let bytes = Data(#"{"OPENAI_API_KEY":"fixture-portable"}"#.utf8)
    try BackendAccountFiles.writeAtomic(bytes, to: URL(fileURLWithPath: profile.configDir).appendingPathComponent("auth.json"))
    let a = try await rig.mac("A", stores: [ReleasedUnavailableAppSource(), BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1)])
    await a.graph.catchUp(); try await a.recovery.prepare(); _ = try await a.engine.flush()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    let b = try await rig.mac("B", stores: [BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1)])
    await b.graph.catchUp()
    let copied = try require(try await accountsB.0.find(profile.id))
    expectEqual(try Data(contentsOf: URL(fileURLWithPath: copied.configDir).appendingPathComponent("auth.json")), bytes)
    await b.stop()
  }

  /// Review R12 MUST-FIX 2: the app is new, the 0.23.6 session host keeps running and does not know `host.cloud.logins`.
  /// AI sign-ins wait in a plain named state and stay pending; every other kind arrives; a host that has it runs it.
  func testAnOlderSessionHostWithoutTheLoginsChannelKeepsAISignInsWaitingWhileTheOtherKindsArrive() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let aRoot = try rig.disk("A"), bRoot = try rig.disk("B")
    let accountsA = try rig.accounts(aRoot), accountsB = try rig.accounts(bRoot)
    let profile = try await accountsA.0.create(name: "Work Codex", provider: "codex", vaultManaged: false)
    let credential = #"{"OPENAI_API_KEY":"fixture-portable-openai-key"}"#
    try BackendAccountFiles.writeAtomic(Data(credential.utf8), to: URL(fileURLWithPath: profile.configDir).appendingPathComponent("auth.json"))
    let githubA = try await rig.github(aRoot), githubB = try await rig.github(bRoot)
    try rig.write(Data(#"{"version":1,"host":"github.com","token":"gho_fixturePortable1234567890123456789","login":"fixture"}"#.utf8), "Data/github/auth.json", at: aRoot)
    let a = try await rig.mac("A", stores: [BackendCloudProviderLogins(profiles: accountsA.0, vault: accountsA.1)
      .deleteRuleStore(stateRoot: aRoot.appendingPathComponent("Data/project-secret-files"), gate: { true }, serviceClock: { CloudSecretsFixtureServer.now }), githubA])
    await a.graph.catchUp(); try await a.recovery.prepare(); _ = try await a.engine.flush()
    await a.stop(); try FileManager.default.removeItem(at: aRoot)
    // Mac B's running session host, at the real channel boundary: 0.23.6 admits this build's account channels except
    // `host.cloud.logins` and refuses an unknown one with its typed code (as its client reports it to the app).
    let actualOwnerB = BackendCloudProviderLogins(profiles: accountsB.0, vault: accountsB.1)
    let host = ReleasedHostStandIn()
    let hostedB = BackendCloudProviderLogins(forward: { operation, arguments in
      let channel = BackendCloudProviderLoginsRPC.channel
      let known = host.updated ? BackendHOSTAccountControlRequest.channels : BackendHOSTAccountControlRequest.channels.subtracting([channel])
      guard known.contains(channel) else {
        throw BackendHOSTUnknownChannel("This session host is from an older build and does not know \"\(channel)\".")
      }
      return try await BackendCloudProviderLoginsRPC.perform(owner: actualOwnerB, arguments: [.string(operation)] + arguments,
        context: .init(caller: .nativeApp, ownerID: "fixture-native"))
    })
    let b = try await rig.mac("B", stores: [hostedB.deleteRuleStore(stateRoot: bRoot.appendingPathComponent("Data/project-secret-files"),
      gate: { true }, serviceClock: { CloudSecretsFixtureServer.now }), githubB])
    await b.graph.catchUp()
    // Every other kind completes.
    let github = try NativeRPCValue.parseJSON(Data(contentsOf: bRoot.appendingPathComponent("Data/github/auth.json")))
    expectEqual(github["token"].string, "gho_fixturePortable1234567890123456789")
    // AI sign-ins wait, kept for later, in plain words and not as a failure.
    expectTrue(try await accountsB.0.find(profile.id) == nil)
    await b.graph.syncNow()
    let waiting = await b.graph.page().gaps
    expectTrue(waiting.contains("AI sign-ins: waits for the session host update."))
    expectFalse(waiting.contains { $0.hasPrefix("Not saved to Cloud from this Mac") })
    // A session host that has the channel: the source runs, and the kept sign-in arrives.
    host.updated = true
    await b.graph.syncNow()
    expectFalse(await b.graph.page().gaps.contains("AI sign-ins: waits for the session host update."))
    try await b.engine.retryParked(domains: [])
    _ = try await b.engine.pull()
    let copied = try require(try await accountsB.0.find(profile.id))
    expectEqual(try String(contentsOf: URL(fileURLWithPath: copied.configDir).appendingPathComponent("auth.json"), encoding: .utf8), credential)
    await b.stop()
  }

  func testLooseKeysExcludeCredentialFilesDeclaredByTheProfileOwner() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let root = try rig.disk("A"), home = root.appendingPathComponent("Home")
    let auth = home.appendingPathComponent("keys/selected-profile/.credentials.json")
    try BackendAccountFiles.writeAtomic(Data("fixture-provider-secret".utf8), to: auth)
    try rig.write(Data("fixture-key".utf8), "Home/keys/service.key", at: root)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: home.path)])
    let owner = BackendCloudLooseKeyFiles(stateRoot: root.appendingPathComponent("Data/project-secret-files"), paths: { paths },
      roots: { [home.appendingPathComponent("keys").path] }, credentialFiles: { [auth.path] }, requireWriter: {})
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await owner.use(keys: keys)
    let records = try await owner.capture()
    let files = try records.filter { $0.payload.raw["parent"].string == nil }.map {
      try BackendCloudSecretsRecords.decode(BackendCloudLooseKeyFiles.File.self, $0, source: "key-files", domain: .project)
    }
    expectEqual(files.count, 1)
    expectEqual(files.first?.path.segments.last, "service.key")
  }

  func testTheServiceWithoutEscrowKeepsReleasedOtherDeviceHandover() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    await rig.escrow.withoutEscrow()
    let a = try await rig.mac("A", stores: [])
    await a.graph.catchUp()
    expectTrue(try await a.local.read() != nil)
    let b = try await rig.mac("B", stores: [])
    await b.graph.catchUp()
    expectTrue(try await b.local.read() == nil)
    expectEqual(await rig.escrow.operations(), [])
    await a.stop(); await b.stop()
  }

  func testExpiryAndUnknownRefreshFieldsDoNotInventAGitHubDeviceException() {
    expectTrue(BackendGitHubAuthenticator.arrivalPortable(.object([.init("token", .string("fixture")), .init("expiresAt", .number(42))])))
    expectTrue(BackendGitHubAuthenticator.arrivalPortable(.object([.init("token", .string("fixture")), .init("refreshToken", .string("fixture"))])))
    expectFalse(BackendGitHubAuthenticator.arrivalPortable(.object([.init("token", .string("fixture")), .init("clientKind", .string("github-app")),
      .init("refreshToken", .string("fixture")), .init("expiresAt", .number(42))])))
  }

  func testLinksAndChangedLocalKeysAreNeverOverwritten() async throws {
    let rig = try ReleasedKeysRig(); defer { rig.remove() }
    let a = try rig.disk("A"), b = try rig.disk("B")
    try rig.write(Data("source".utf8), "Home/keys/key.pem", at: a)
    try rig.write(Data("local".utf8), "Home/keys/key.pem", at: b)
    let rawA = try rig.looseRaw(a), rawB = try rig.looseRaw(b)
    let keys = CloudSecretsStoreKeys(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)), local: SymmetricKey(data: Data(repeating: 9, count: 32)))
    await rawA.use(keys: keys); await rawB.use(keys: keys)
    let records = try await rawA.capture()
    let record = try require(records.first)
    for value in records { _ = try await rawB.merge(value) }
    expectEqual(try Data(contentsOf: b.appendingPathComponent("Home/keys/key.pem")), Data("local".utf8))
    try FileManager.default.removeItem(at: b.appendingPathComponent("Home/keys/key.pem"))
    // 31 Dec (row 18): a key that is a link travels with the file behind it. A changed file there is his own and stays, and so does the link.
    let link = b.appendingPathComponent("Home/keys/key.pem"), behind = b.appendingPathComponent("Home/other/real.pem")
    try rig.write(Data("local behind the link".utf8), "Home/other/real.pem", at: b)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: behind)
    for value in records { _ = try? await rawB.merge(value) }
    expectEqual(try Data(contentsOf: behind), Data("local behind the link".utf8))
    expectEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), behind.path)
    // With no file of his behind it, a link is refused as before.
    try FileManager.default.removeItem(at: behind)
    do { _ = try await rawB.merge(record); XCTFail("Followed a link with nothing behind it") } catch {}
    expectFalse(FileManager.default.fileExists(atPath: behind.path))
  }
}

private struct ReleasedVaultCipher: BackendAccountVaultCipher {
  func available() -> Bool { true }
  func prepareForWrites(existingVault: Bool) throws {}
  func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8) }
  func decrypt(_ blob: Data) throws -> String { String(decoding: blob, as: UTF8.self) }
}

private final class ReleasedKeysRig: @unchecked Sendable {
  let root: URL
  let server = CloudSecretsFixtureServer()
  let feed = CloudUpgradeFixtureService(device: "22222222-2222-4222-8222-222222222222")
  let escrow: ReleasedEscrowService
  init() throws {
    var template = Array("/tmp/td-rel-keys-XXXXXX".utf8CString)
    guard let made = mkdtemp(&template) else { throw CloudFailure.unavailable }
    root = URL(fileURLWithPath: String(cString: made)).resolvingSymlinksInPath()
    escrow = try ReleasedEscrowService(server: server)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func disk(_ name: String) throws -> URL {
    let disk = root.appendingPathComponent(name)
    for relative in ["Home/project", "Data", "protected"] {
      try FileManager.default.createDirectory(at: disk.appendingPathComponent(relative), withIntermediateDirectories: true)
    }
    return disk
  }
  func write(_ bytes: Data, _ relative: String, at disk: URL) throws {
    try BackendAccountFiles.writeAtomic(bytes, to: disk.appendingPathComponent(relative))
  }
  func projectAndLoose(_ disk: URL) throws -> [any CloudSecretsLogicalStore] {
    let home = disk.appendingPathComponent("Home"), project = home.appendingPathComponent("project")
    let state = disk.appendingPathComponent("Data/project-secret-files")
    let retained = BackendProjectSecretFilesStore(stateRoot: state,
      projects: { [.init(id: "fixture-project", name: "Fixture", folders: [project.path])] },
      deviceName: { "Fixture" }, gate: { .open }, home: home.path, walkReuse: 0)
    let loose = try looseRaw(disk, ownedFiles: { try await retained.releasedOwnedPaths() })
      .deleteRuleStore(stateRoot: state, gate: { true }, serviceClock: { CloudSecretsFixtureServer.now })
    return [retained, loose]
  }
  func looseRaw(_ disk: URL, ownedFiles: @escaping @Sendable () async throws -> [String] = { [] }) throws -> BackendCloudLooseKeyFiles {
    let home = disk.appendingPathComponent("Home"), project = home.appendingPathComponent("project")
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home, segments: []), localPath: home.path),
      .init(identity: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "primary", segments: []), localPath: project.path)])
    return BackendCloudLooseKeyFiles(stateRoot: disk.appendingPathComponent("Data/project-secret-files"), paths: { paths }, roots: {
      ["keys", ".ssh", ".aws/credentials"].map { home.appendingPathComponent($0).path } + [project.path]
    }, ownedFiles: ownedFiles, requireWriter: {})
  }
  func loose(_ disk: URL) throws -> BackendProjectSecretFilesSavedDeleteOwner {
    try looseRaw(disk).deleteRuleStore(stateRoot: disk.appendingPathComponent("Data/project-secret-files"), gate: { true }, serviceClock: { CloudSecretsFixtureServer.now })
  }
  func accounts(_ disk: URL) throws -> (BackendAccountProfileStore, BackendAccountVault) {
    let data = disk.appendingPathComponent("Data")
    let config = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: disk.appendingPathComponent("Home"), appName: "Fixture", appID: "fixture", helperExecutable: disk.appendingPathComponent("helper"), inheritedEnvironment: [:])
    let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive)
    return (try BackendAccountProfileStore(configuration: config, stateStore: state), try BackendAccountVault(configuration: config, stateStore: state, vaultCipher: ReleasedVaultCipher()))
  }
  func github(_ disk: URL) async throws -> any CloudSecretsLogicalStore {
    let owner = try BackendGitHubAuthenticator(dataDirectory: disk.appendingPathComponent("Data"), environment: [:],
      http: BackendGitHubFixtureHTTP { _ in .init(status: 200, body: "{}") }, tools: BackendGitHubFixtureTools(), resolveRepo: { _ in .null })
    // Exactly as the native released assembly does (NativeCloudReleasedSecrets.swift:48-51): the source is configured and
    // built ONCE, up front. A lazy stand-in built it on first use; a second caller during the build was refused
    // (preparingArrivalSource) and a try? hid it, so GitHub never received its keys. A refusal now fails loudly.
    let lifetime = CloudArrivalWriteLifetime()
    try await owner.arrivalConfigureSource(lifetime: lifetime, stateRoot: disk.appendingPathComponent("Data/project-secret-files"),
      requireWriter: {}, deleteGate: { true }, serviceClock: { CloudSecretsFixtureServer.now })
    return try await owner.arrivalLogicalSource(lifetime: lifetime, released: true)
  }
  struct Mac {
    let root: URL
    let graph: BackendCloudSecretsGraph
    let engine: CloudSyncEngine
    let local: BackendCloudSecretsProtectedStore
    let recovery: BackendCloudReleasedRecovery
    let ui: CloudSecretsFixtureUI
    func stop() async { await graph.seal(); await engine.stop() }
  }
  func mac(_ name: String, stores: [any CloudSecretsLogicalStore]) async throws -> Mac {
    let root = try disk(name), client = try await CloudSecretsFixtureClient(server: server)
    let device = client.device
    let subject = CloudSubject(issuer: "https://released.test/auth/v1", sub: CloudSecretsFixtureServer.sub)
    let keyFile = root.appendingPathComponent("protected/key"), book = root.appendingPathComponent("protected/book")
    let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
      read: { try BackendAccountFiles.boundedRead(keyFile, maximum: 16_384) },
      write: { try BackendAccountFiles.writeAtomic($0, to: keyFile) },
      bookRead: { try BackendAccountFiles.boundedRead(book, maximum: 16_384) },
      bookWrite: { try BackendAccountFiles.writeAtomic($0, to: book) })
    let policy = CloudSecretsPolicy(capabilities: { .init(features: ["cloud"], storageEntitled: true, aiSubscriptionsEnabled: false,
      expiresAt: CloudSecretsFixtureServer.now + 300_000) }, now: { CloudSecretsFixtureServer.now })
    let words = await MainActor.run { BackendCloudRecoveryMnemonic() }
    let coordinator = CloudRecoveryCoordinator(subject: subject, device: device, keys: client.keys, local: local, control: client.control,
      words: words, interaction: client.ui, policy: policy, resetTicket: { throw CloudFailure.unavailable })
    // The rig keeps its .test issuer (the fixture account and the .test sync endpoint refuse production's). The
    // recovery admits it through the existing DEBUG-only scratch permit, exactly as NativeCloudSecrets does for a
    // scratch copy; a release build compiles neither the permit nor adopt(scratch:) and accepts CloudWire.issuer only.
    guard let permit = CloudSecretsScratchPermit(dataRoot: root, base: URL(string: "https://" + CloudSecretsScratchPermit.testHost + "/v1")!,
      issuer: subject.issuer) else { throw CloudFailure.unsafeConfiguration }
    await coordinator.adopt(scratch: permit)
    let content = CloudSecretsContent(subject: subject, deviceId: device.deviceId, local: local, policy: policy)
    let storage = try CloudSyncStore(root: root.appendingPathComponent("sync"), subject: subject)
    let engine = try CloudSyncEngine(store: storage, transport: feed, objects: feed,
      content: CloudSyncContent(subject: subject.sub, epoch: 1, keyProvider: { _ in Data(repeating: 11, count: 32) }), budget: CloudSyncBudget(store: storage),
      subject: subject.sub, deviceId: device.deviceId, epoch: 1, brainDomains: [], secretsDomains: BackendCloudSecretsLean.domains(stores), secretsContent: content,
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
    await feed.switchDevice(device.deviceId)
    let graph = try BackendCloudSecretsGraph(recovery: coordinator, content: content, policy: policy, local: local,
      deviceId: device.deviceId, outbox: engine, stores: stores, retainConflict: { _ in }, known: nil, restoreLocalStores: {}, turnsOnBySelf: true)
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    let config = try CloudAccountConfiguration(baseURL: URL(string: "https://released.test/v1")!, issuer: subject.issuer,
      websiteStartURL: URL(string: "https://released.test/start")!, storeAuthURL: URL(string: "https://released.test/auth/v1")!, publishableKey: "fixture-public", deviceLabel: "Mac " + name, appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: config,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: escrow,
      makeKeys: { .init(deviceId: device.deviceId, signing: client.keys.signing.rawRepresentation, wrapping: client.keys.wrapping.rawRepresentation) })
    let claims = NativeRPCValue.object([.init("iss", .string(subject.issuer)), .init("sub", .string(subject.sub)), .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
      .init("exp", .number(Double(now / 1000 + 3500))), .init("iat", .number(Double(now / 1000))), .init("session_id", .string(UUID().uuidString.lowercased()))])
    let session = CloudAuthSession(accessToken: "e30." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(CloudValue(claims))) + ".fixture", refreshToken: "fixture", expiresAt: now + 3_500_000,
      user: .init(id: subject.sub, displayName: "Fixture"), capabilities: .init(features: ["cloud"], storageEntitled: true))
    try await identity.install(session)
    let transport = try CloudArrivalTransport(endpoint: .init(base: config.baseURL, environment: .test, objectHosts: ["released.test"]), subject: subject, auth: identity, http: escrow, discoverFromService: true)
    await escrow.register(device)
    let recovery = BackendCloudReleasedRecovery(identity: identity, subject: subject, device: try await identity.deviceRegistration(), session: session, transport: transport, local: local,
      refresh: {
        let capabilities = try await self.escrow.capabilities()
        let raw = CloudValue(.object([.init("arrival", try NativeRPCValue.parseJSON(JSONEncoder().encode(capabilities)))]))
        return try await transport.arrivalUseCapabilityAnswer(raw)
      }, approved: { await self.server.approved.contains(device.deviceId) })
    await graph.bindAccountRecovery(prepare: { try await recovery.prepare() }, stop: { await recovery.stop() })
    return .init(root: root, graph: graph, engine: engine, local: local, recovery: recovery, ui: client.ui)
  }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual(actual, expected, file: file, line: line) }
private func expectTrue(_ actual: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(actual, file: file, line: line) }
private func expectFalse(_ actual: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(actual, file: file, line: line) }
private func expectGreater<T: Comparable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) { XCTAssertGreaterThan(actual, expected, file: file, line: line) }
private func require<T>(_ actual: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T { try XCTUnwrap(actual, file: file, line: line) }

private final class ReleasedRSA: @unchecked Sendable {
  let key: SecKey
  let spki: Data
  init() throws {
    guard let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil),
      let publicKey = SecKeyCopyPublicKey(key), let raw = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw CloudFailure.unavailable }
    self.key = key
    func der(_ tag: UInt8, _ bytes: Data) -> Data {
      var count = bytes.count, length: [UInt8] = []
      repeat { length.insert(UInt8(count & 255), at: 0); count >>= 8 } while count > 0
      return Data([tag]) + (bytes.count < 128 ? Data([UInt8(bytes.count)]) : Data([0x80 | UInt8(length.count)] + length)) + bytes
    }
    let algorithm = Data([0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00])
    spki = der(0x30, algorithm + der(0x03, Data([0]) + raw))
  }
}
private actor ReleasedEscrowService: ArrivalHTTPPort, BackendCloudAccountHTTP {
  let server: CloudSecretsFixtureServer
  let rsa: ReleasedRSA
  let signing = P256.Signing.PrivateKey()
  var devices: [String: CloudDeviceRegistration] = [:]
  var savedRoot: Data?
  var trace: [String] = []
  var releaseCanary: [String: Data] = [:]
  var escrowOff = false
  init(server: CloudSecretsFixtureServer) throws { self.server = server; rsa = try ReleasedRSA() }
  func register(_ device: CloudDeviceRegistration) { devices[device.deviceId] = device }
  func operations() -> [String] { trace }
  func hasEscrow() -> Bool { savedRoot != nil }
  func withoutEscrow() { escrowOff = true }
  func capabilities() async throws -> ArrivalCapabilities {
    let epoch = max(1, await server.epoch), version = await server.version
    let recovery = await server.recovery
    return try .init(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: false, storageEntitled: true, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: .init(65_536), maxParts: 10, transfersPerDevice: 2, transfersPerAccount: 4,
      openUploadsPerDevice: 2, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
      storageLimitBytes: .init(1_000_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: epoch, brainEpoch: 1, escrowReady: savedRoot != nil,
        wrappingKeyId: escrowOff ? nil : "fixture-rsa", wrappingPublicKeySpki: escrowOff ? nil : CloudSecretsCrypto.encode(rsa.spki),
        serviceSigningKeyId: escrowOff ? nil : "fixture-sign", serviceSigningPublicJwk: escrowOff ? nil : CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation),
        policyVersion: .init(1), recovery: recovery.map { .init(vaultVersion: try! .init(Int64(version)), recoveryVersion: try! .init(decimal: $0.version.rawValue), recoveryPublicJwk: $0.publicSigningJwk, recoveryWords: false) }))
  }
  func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw CloudFailure.unavailable }
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
    let bytes = request.httpBody ?? Data()
    let operation = request.url!.lastPathComponent
    guard ["escrow", "release", "ack"].contains(operation) else { throw CloudFailure.unavailable }
    let raw = try NativeRPCValue.parseJSON(bytes)
    let id = try raw["requestId"].requireString("request", nonempty: true)
    let epoch = Int(try require(raw["epoch"].number))
    let signature = try raw["signature"].requireString("signature", nonempty: true)
    let candidates = devices.values.filter { registration in
      (try? CloudSecretsCrypto.verify(signature, bytes: CloudArrivalUnlock.message(CloudValue(raw), operation: operation, sub: CloudSecretsFixtureServer.sub), key: registration.signPublicJwk)) != nil
    }
    guard candidates.count == 1, let device = candidates.first else { throw CloudFailure.invalidRequest }
    trace.append(operation)
    if operation == "escrow" {
      guard await server.approved.contains(device.deviceId), !escrowOff else { throw CloudFailure.secretsLocked }
      let encoded = try CloudSecretsCrypto.decode(raw["wrappedRoot"].requireString("root", nonempty: true))
      guard let plain = SecKeyCreateDecryptedData(rsa.key, .rsaEncryptionOAEPSHA256, encoded as CFData, nil) as Data? else { throw CloudFailure.checksumMismatch }
      let decoded = try NativeRPCValue.parseJSON(plain)
      let root = try CloudSecretsCrypto.decode(decoded["rootKey"].requireString("root", nonempty: true), count: 32)
      guard raw["rootFingerprint"].string == CloudSecretsCrypto.hash(Data("TD-ARRIVAL-KEY-2\n\(CloudSecretsFixtureServer.sub)\(epoch)".utf8) + root) else { throw CloudFailure.checksumMismatch }
      savedRoot = root
      return try response(ArrivalEscrowAnswer(requestId: id, epoch: epoch, policyVersion: .init(1), escrowReady: true))
    }
    if operation == "ack" {
      let release = try raw["releaseId"].requireString("release", nonempty: true)
      guard let expected = releaseCanary.removeValue(forKey: release),
        try CloudSecretsCrypto.decode(raw["canary"].requireString("canary", nonempty: true), count: 32) == expected else { throw CloudFailure.checksumMismatch }
      await server.releasedApprove(device.deviceId)
      return try response(ArrivalAckAnswer(requestId: id, opened: true, approved: true, storageClass: .secrets, epoch: epoch, policyVersion: .init(1)))
    }
    guard let savedRoot, !escrowOff else { throw CloudFailure.secretsLocked }
    let releaseId = UUID().uuidString.lowercased(), canary = try CloudSecretsCrypto.random(32)
    releaseCanary[releaseId] = canary
    let ephemeral = P256.KeyAgreement.PrivateKey()
    let shared = try ephemeral.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: CloudSecretsCrypto.x963(device.wrapPublicJwk))).withUnsafeBytes { Data($0) }
    let salt = try CloudSecretsCrypto.random(32), nonce = try CloudSecretsCrypto.random(12)
    let key = CloudSecretsCrypto.derive(shared, salt: salt, info: "TD-ARRIVAL-SERVICE-KEY-2\n\(CloudSecretsFixtureServer.sub)\n\(device.deviceId)\nsecrets\n\(epoch)")
    let version = await server.version, recovery = try require(await server.recovery)
    let header = CloudValue(.object([
      .init("v", .number(2)), .init("issuer", .string("serviceEscrow")), .init("serviceKeyId", .string("fixture-sign")),
      .init("targetDeviceId", .string(device.deviceId)), .init("targetKeyHash", .string(try CloudSecretsCrypto.keyHash(device))),
      .init("sub", .string(CloudSecretsFixtureServer.sub)), .init("storageClass", .string("secrets")), .init("epoch", .number(Double(epoch))),
      .init("vaultVersion", .string(String(version))), .init("salt", .string(CloudSecretsCrypto.encode(salt))),
      .init("nonce", .string(CloudSecretsCrypto.encode(nonce))), .init("canaryHash", .string(CloudSecretsCrypto.hash(canary))),
      .init("expiresAt", .number(Double(Int64(Date().timeIntervalSince1970 * 1000) + 240_000))),
      .init("ephemeralPublicJwk", try NativeRPCValue.parseJSON(JSONEncoder().encode(CloudSecretsCrypto.publicJWK(ephemeral.publicKey.x963Representation))))]))
    let aad = try CloudSyncCanonical.encode(header)
    let body = CloudSecretsUnwrapped(epoch: epoch, rootKey: CloudSecretsCrypto.encode(savedRoot), recoveryVersion: recovery.version, canary: CloudSecretsCrypto.encode(canary))
    let box = try AES.GCM.seal(CloudSyncCanonical.encode(body), using: SymmetricKey(data: key), nonce: .init(data: nonce), authenticating: aad)
    var envelope = header.raw
    envelope = envelope.setting("ciphertext", .string(CloudSecretsCrypto.encode(box.ciphertext))).setting("tag", .string(CloudSecretsCrypto.encode(box.tag)))
      .setting("signature", .string(CloudSecretsCrypto.encode(try signing.signature(for: aad + box.ciphertext + box.tag).rawRepresentation)))
    let value = try CloudArrivalWire.decode(ArrivalKeyEnvelope.self, from: CloudWire.canonical(CloudValue(envelope)))
    return try response(ArrivalReleaseAnswer(requestId: id, releaseId: releaseId, epoch: epoch, policyVersion: .init(1), envelope: value))
  }
  private func response<T: Encodable>(_ value: T) throws -> ArrivalHTTPResponse { .init(status: 200, body: try CloudArrivalWire.encode(value)) }
}
private extension CloudSecretsFixtureServer {
  func releasedApprove(_ id: String) { approved.insert(id); version += 1 }
}

private actor ReleasedProjectReady {
  var value = false
  func set() { value = true }
}

private actor ReleasedProviderKeychain {
  let file: URL
  var values: [String: String]
  init(file: URL, seed: [String: String]) throws {
    self.file = file; values = seed
    try BackendAccountFiles.writeAtomic(JSONEncoder().encode(seed), to: file)
  }
  func value(_ service: String) -> String? { values[service] }
  func run(_ arguments: [String], input: String?) -> BackendAccountSwitchInPlace.KeychainAnswer {
    func parameter(_ name: String, in words: [String]) -> String? {
      guard let i = words.firstIndex(of: name), words.indices.contains(i + 1) else { return nil }
      return words[i + 1]
    }
    do {
      let words = try input.map(BackendArrivalSSH.words) ?? arguments
      guard let service = parameter("-s", in: words) else { return .init(code: 1, stdout: "", stderr: "fixture argument") }
      if words.first == "find-generic-password" {
        guard let value = values[service] else { return .init(code: 44, stdout: "", stderr: "") }
        return .init(code: 0, stdout: value, stderr: "")
      }
      if words.first == "delete-generic-password" { values[service] = nil }
      else if words.first == "add-generic-password", let hex = parameter("-X", in: words) {
        if values[service] != nil { return .init(code: 45, stdout: "", stderr: "") }
        var data = Data(), index = hex.startIndex
        while index < hex.endIndex {
          let end = hex.index(index, offsetBy: 2)
          guard let byte = UInt8(hex[index..<end], radix: 16) else { return .init(code: 1, stdout: "", stderr: "fixture hex") }
          data.append(byte); index = end
        }
        values[service] = String(decoding: data, as: UTF8.self)
      } else { return .init(code: 1, stdout: "", stderr: "fixture operation") }
      try BackendAccountFiles.writeAtomic(JSONEncoder().encode(values), to: file)
      return .init(code: 0, stdout: "", stderr: "")
    } catch { return .init(code: 1, stdout: "", stderr: "fixture write") }
  }
}

private struct ReleasedUnavailableAppSource: CloudSecretsLogicalStore {
  let sourceId = "github", inventoryRow = "I13", domain = CloudSecretsDomain.app
  func capture() async throws -> [CloudSecretRecord] { throw CloudFailure.unavailable }
  func validate(_ record: CloudSecretRecord) async throws { throw CloudFailure.unavailable }
  func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus { throw CloudFailure.unavailable }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool { false }
}

private final class ReleasedHostStandIn: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var updated: Bool {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}

/// The folders and left-out places the test gives the key-file owner.
private final class LooseKeysInputs: @unchecked Sendable {
  private let lock = NSLock()
  private var held: (roots: [String], left: [String]) = ([], [])
  var value: (roots: [String], left: [String]) {
    get { lock.withLock { held } }
    set { lock.withLock { held = newValue } }
  }
}
/// The key-file owner's clock in milliseconds, moved by the test.
private final class LooseKeysClock: @unchecked Sendable {
  private let lock = NSLock()
  private var time: Int64 = 1_000_000_000
  var value: Int64 { lock.withLock { time } }
  func advance(_ milliseconds: Int64) { lock.withLock { time += milliseconds } }
}
