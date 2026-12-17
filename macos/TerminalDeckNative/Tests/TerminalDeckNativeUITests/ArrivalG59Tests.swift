import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

// Scratch owners and synthetic roots only. No native provider, Keychain, service or process runs.
private actor G59ExternalIO: BackendGitHubHTTPFetching, BackendGitHubToolRunning {
  private(set) var calls = 0
  func fetch(url: String, method: String, headers: [String: String], body: String?, timeoutMilliseconds: Int) throws -> BackendGitHubHTTPResponse {
    calls += 1
    throw CloudFailure.unavailable
  }
  func run(tool: String, arguments: [String], cwd: String?, environment: [String: String], timeoutMilliseconds: Int, maximumBytes: Int) throws -> BackendGitOutcome {
    calls += 1
    throw CloudFailure.unavailable
  }
}

private actor G59Coverage {
  var sources: Set<String> = []
  var calls = 0
  func admit(_ source: String) { sources.insert(source) }
  func read() -> [String] {
    calls += 1
    return ["browser-passwords", "github"].filter { !sources.contains($0) }.map { $0 + " is unavailable." }
  }
}

private actor G59StatusPort: CloudSecretsPort {
  private(set) var calls = 0
  func status() -> CloudSecretsStatus {
    calls += 1
    return .init(state: .ready, epoch: 1, version: .init(1), recoveryReady: true,
      approvedDeviceCount: 1, pendingApprovals: [])
  }
  func beginSetup() throws { throw CloudFailure.unavailable }
  func requestApproval() throws -> CloudApproval { throw CloudFailure.unavailable }
  func openApproval(id: String) throws { throw CloudFailure.unavailable }
  func beginRecovery() throws { throw CloudFailure.unavailable }
  func beginReset() throws { throw CloudFailure.unavailable }
  func exportLogical(source: String) throws -> [CloudSecretRecord] { throw CloudFailure.unavailable }
  func importLogical(_ records: [CloudSecretRecord], conflictPolicy: CloudConflictPolicy) throws -> CloudVerification { throw CloudFailure.unavailable }
  func classify(relativePath: String, sourceId: String) -> CloudSecretClassification {
    CloudSecretsPolicy.classify(relativePath: relativePath, sourceId: sourceId)
  }
  func protectProjectSettings(projectId: String, rootId: String, bytes: Data) throws -> CloudSecretRecord { throw CloudFailure.unavailable }
}

private actor G59Barrier {
  private var entered = false
  private var arrival: [CheckedContinuation<Void, Never>] = []
  private var release: CheckedContinuation<Void, Never>?
  func suspend() async {
    entered = true
    for continuation in arrival { continuation.resume() }
    arrival.removeAll()
    await withCheckedContinuation { release = $0 }
  }
  func wait() async {
    if entered { return }
    await withCheckedContinuation { arrival.append($0) }
  }
  func resume() { release?.resume(); release = nil }
}

private struct G59Fixture: Sendable {
  static let device = "59595959-5959-4959-8959-595959595959"
  let root: URL
  let auth: BackendGitHubAuthenticator
  let source: BackendProjectSecretFilesSavedDeleteOwner
  let lifetime: CloudArrivalWriteLifetime
  let io: G59ExternalIO
  var authFile: URL { root.appendingPathComponent("github/auth.json") }
  var keyRoot: URL { root.appendingPathComponent("project-secret-files") }
  static var keys: CloudSecretsStoreKeys {
    .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 59, count: 32)),
      local: SymmetricKey(data: Data(repeating: 60, count: 32)))
  }
  static func make(activate: Bool = true, environment: [String: String] = [:],
    requireWriter: @escaping @Sendable () throws -> Void = {}) async throws -> Self {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG59-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let io = G59ExternalIO()
    let auth = try BackendGitHubAuthenticator(dataDirectory: root, environment: environment,
      http: io, tools: io, resolveRepo: { _ in .null })
    let lifetime = CloudArrivalWriteLifetime()
    try await auth.arrivalConfigureSource(lifetime: lifetime,
      stateRoot: root.appendingPathComponent("project-secret-files"), requireWriter: requireWriter,
      deleteGate: { true }, serviceClock: { 1_800_000_000_000 })
    let source = try await auth.arrivalLogicalSource(lifetime: lifetime)
    let saved = try XCTUnwrap(source as? BackendProjectSecretFilesSavedDeleteOwner)
    if activate {
      await saved.use(keys: keys)
      try await saved.arrivalConfigure(deviceId: device)
      try await saved.arrivalReady()
    }
    return .init(root: root, auth: auth, source: saved, lifetime: lifetime, io: io)
  }
  func close() async throws {
    lifetime.invalidate()
    await source.use(keys: nil)
    try FileManager.default.removeItem(at: root)
  }
  static func credential(_ text: String = "g59-synthetic-credential") -> NativeRPCValue {
    .object([.init("version", .number(1)), .init("host", .string("github.com")),
      .init("token", .string(text)), .init("login", .string("Fixture")), .init("clientKind", .string("oauth"))])
  }
  static func record(_ credential: NativeRPCValue = G59Fixture.credential()) throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("github", "github:github.com", .app,
      BackendCloudSecretsGitHubValue(host: "github.com", credential: .init(credential)))
  }
  static func original(_ record: CloudSecretRecord, version: String = UUID().uuidString.lowercased(),
    parents: [String] = [], at: Int64 = 147) throws -> BackendArrivalW3Keys.Logical {
    .init(record: record, identity: .init(recordId: "github:github:github.com", versionId: version,
      parents: parents, originDeviceId: device, modifiedAt: at), keyEpoch: 1,
      file: try .init(anchor: .deck, segments: ["keys", "logical", "github"]))
  }
  func capture() async throws -> [BackendArrivalW3Keys.Logical] {
    try await source.arrivalCapture(deviceId: Self.device, epoch: 1,
      file: .init(anchor: .deck, segments: ["keys", "logical", "github"]))
  }
}

@MainActor
final class ArrivalG59Tests: XCTestCase {
  private func refuses(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected owner refusal", file: file, line: line) }
    catch { }
  }
  private func policy() -> CloudSecretsPolicy {
    .init(capabilities: { .init(features: ["cloud"], storageEntitled: true, expiresAt: 1_800_000_060_000) },
      now: { 1_800_000_000_000 })
  }
  private func tools(port: G59StatusPort = .init(), notSaved: [String] = []) -> BackendCloudSecretsTools {
    .init(secrets: port, policy: policy(), browser: { _, _ in throw CloudFailure.unavailable }, notSaved: notSaved)
  }
  private func status(_ tools: BackendCloudSecretsTools) async throws -> NativeRPCValue {
    try await tools.invoke("cloud.secrets", arguments: .init(.object([.init("action", .string("status"))]))).raw
  }

  private func firstOriginal(_ fixture: G59Fixture) async throws -> BackendArrivalW3Keys.Logical {
    let values = try await fixture.capture()
    return try XCTUnwrap(values.first)
  }

  func testSourceConstructionIsInertAndReturnsTheSameKeeper() async throws {
    let fixture = try await G59Fixture.make(activate: false)
    let again = try await fixture.auth.arrivalLogicalSource(lifetime: fixture.lifetime)
    XCTAssertTrue(again as? BackendProjectSecretFilesSavedDeleteOwner === fixture.source)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).isEmpty)
    let calls = await fixture.io.calls
    XCTAssertEqual(calls, 0)
    try await fixture.close()
  }

  func testSourceWithoutItsActivatedOwnerRefusesCapture() async throws {
    let fixture = try await G59Fixture.make(activate: false)
    await refuses { _ = try await fixture.source.capture() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
    try await fixture.close()
  }

  func testAbsentConfigurationIsUnavailableWithoutCredentialIO() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    let io = G59ExternalIO()
    let auth = try BackendGitHubAuthenticator(dataDirectory: root, environment: [:], http: io, tools: io, resolveRepo: { _ in .null })
    await refuses { _ = try await auth.arrivalLogicalSource(lifetime: .init()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    let calls = await io.calls
    XCTAssertEqual(calls, 0)
  }

  func testTrueZeroInventoryHasNoExternalCredentialProbe() async throws {
    let fixture = try await G59Fixture.make()
    let values = try await fixture.capture()
    XCTAssertTrue(values.isEmpty)
    let calls = await fixture.io.calls
    XCTAssertEqual(calls, 0)
    try await fixture.close()
  }

  // Expanded cases: missing data root, non-directory credential parent, malformed file, symlinked file.
  func testFailedOrIncompleteRootsNeverBecomeZeroInventory() async throws {
    for shape in 0..<4 {
      let fixture = try await G59Fixture.make()
      if shape == 0 { try FileManager.default.removeItem(at: fixture.root) }
      if shape == 1 { try Data("not-a-directory".utf8).write(to: fixture.root.appendingPathComponent("github")) }
      if shape == 2 || shape == 3 {
        try FileManager.default.createDirectory(at: fixture.authFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if shape == 2 { try Data("{malformed".utf8).write(to: fixture.authFile) }
        else { try FileManager.default.createSymbolicLink(at: fixture.authFile, withDestinationURL: fixture.root.appendingPathComponent("missing")) }
      }
      await refuses { _ = try await fixture.capture() }
      await refuses { _ = try await fixture.source.merge(G59Fixture.record()) }
      if shape == 0 { try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true) }
      try await fixture.close()
    }
  }

  func testSavedStaticCredentialUsesTheActualWriterAndIndependentReadback() async throws {
    let fixture = try await G59Fixture.make()
    let record = try G59Fixture.record()
    let result = try await fixture.source.merge(record)
    XCTAssertEqual(result, .applied)
    let actual = try NativeRPCValue.parseJSON(Data(contentsOf: fixture.authFile))
    XCTAssertEqual(try CloudSecretsCanonical.encode(CloudValue(actual)), try CloudSecretsCanonical.encode(CloudValue(G59Fixture.credential())))
    let verified = try await fixture.source.verify(record, outcome: result)
    XCTAssertTrue(verified)
    let calls = await fixture.io.calls
    XCTAssertEqual(calls, 0)
    try await fixture.close()
  }

  func testNewLocalOriginalIsDurableAndNotRemintedAtCapture() async throws {
    let fixture = try await G59Fixture.make()
    _ = try await fixture.auth.cloudMergeCredential(G59Fixture.credential(), requireWriter: {})
    let first = try await firstOriginal(fixture)
    let second = try await firstOriginal(fixture)
    XCTAssertEqual(first, second)
    XCTAssertEqual(first.identity.modifiedAt, 0, "Legacy provenance is unknown, not a fabricated historic timestamp")
    await fixture.source.use(keys: nil)
    await fixture.source.use(keys: G59Fixture.keys)
    let reopened = try await firstOriginal(fixture)
    XCTAssertEqual(reopened, first)
    try await fixture.close()
  }

  func testImportedOriginalKeepsItsVersionParentsAuthorAndStamp() async throws {
    let fixture = try await G59Fixture.make()
    let parent = UUID().uuidString.lowercased()
    let original = try G59Fixture.original(G59Fixture.record(), parents: [parent], at: 1_711_111_111_111)
    let result = try await fixture.source.arrivalMerge(original)
    XCTAssertEqual(result, .applied)
    let recaptured = try await firstOriginal(fixture)
    XCTAssertEqual(recaptured, original)
    await fixture.source.use(keys: nil)
    await fixture.source.use(keys: G59Fixture.keys)
    let known = try await fixture.source.arrivalKnown()
    XCTAssertEqual(known, [original])
    try await fixture.close()
  }

  func testWrongOriginalHostAndSourceNeverReachCredentialFile() async throws {
    let fixture = try await G59Fixture.make()
    let wrongHost = try G59Fixture.record(G59Fixture.credential().setting("host", .string("other.test")))
    let wrongSource = CloudSecretRecord(sourceId: "voice", recordId: "github:github.com", domain: "app", payload: wrongHost.payload)
    for record in [wrongHost, wrongSource] {
      await refuses { _ = try await fixture.source.merge(record) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
    }
    try await fixture.close()
  }

  func testReusingAnOriginalVersionWithDifferentBytesIsRefused() async throws {
    let fixture = try await G59Fixture.make()
    let original = try G59Fixture.original(G59Fixture.record())
    _ = try await fixture.source.arrivalMerge(original)
    let before = try Data(contentsOf: fixture.authFile)
    let forged = try G59Fixture.original(G59Fixture.record(G59Fixture.credential("g59-other-synthetic")), version: original.identity.versionId)
    await refuses { _ = try await fixture.source.arrivalMerge(forged) }
    XCTAssertEqual(try Data(contentsOf: fixture.authFile), before)
    try await fixture.close()
  }

  func testUnverifiedRemovalReceiptCannotRemoveTheActualCredential() async throws {
    let fixture = try await G59Fixture.make()
    let original = try G59Fixture.original(G59Fixture.record())
    _ = try await fixture.source.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let actor = CloudDeleteActor(by: .ai, mac: G59Fixture.device, macName: "Fixture Mac",
      session: "fixture-session", agent: "Fixture agent", at: 1_800_000_000_000, group: UUID().uuidString.lowercased())
    let intent = actor.intent(place: original.record.recordId, scope: .everywhere)
    let before = try Data(contentsOf: fixture.authFile)
    let lease = BackendArrivalW8Delete.Lease(account: fixture.lifetime, attachment: .init())
    await refuses {
      _ = try await fixture.source.arrivalW8Perform(.removeVerified(entry, intent, .init(999), 1_800_000_000_000), lease: lease)
    }
    XCTAssertEqual(try Data(contentsOf: fixture.authFile), before)
    let known = try await fixture.source.arrivalKnown()
    XCTAssertEqual(known, [original])
    try await fixture.close()
  }

  func testDifferentLocalCredentialIsKeptAndIncomingOriginalRetained() async throws {
    let fixture = try await G59Fixture.make()
    _ = try await fixture.source.merge(G59Fixture.record())
    let local = try await firstOriginal(fixture)
    let incoming = try G59Fixture.original(G59Fixture.record(G59Fixture.credential("g59-incoming-synthetic")))
    let outcome = try await fixture.source.arrivalMerge(incoming)
    XCTAssertEqual(outcome, .keptBoth)
    let known = try await fixture.source.arrivalKnown()
    XCTAssertTrue(known.contains(local))
    let changedOriginal = try G59Fixture.original(G59Fixture.record(), version: incoming.identity.versionId)
    await refuses { try await fixture.source.arrivalRetain(changedOriginal) }
    XCTAssertEqual(try CloudSecretsCanonical.encode(CloudValue(NativeRPCValue.parseJSON(Data(contentsOf: fixture.authFile)))), try CloudSecretsCanonical.encode(CloudValue(G59Fixture.credential())))
    try await fixture.close()
  }

  func testEnvironmentCredentialIsNotCapturedOrOverwritten() async throws {
    let fixture = try await G59Fixture.make(environment: ["GH_TOKEN": "g59-environment-synthetic"])
    let captured = try await fixture.capture()
    XCTAssertTrue(captured.isEmpty)
    let record = try G59Fixture.record()
    let outcome = try await fixture.source.merge(record)
    XCTAssertEqual(outcome, .keptBoth)
    let verified = try await fixture.source.verify(record, outcome: outcome)
    XCTAssertTrue(verified)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
    let calls = await fixture.io.calls
    XCTAssertEqual(calls, 0)
    try await fixture.close()
  }

  // Expanded cases: ordinary OAuth, static GitHub App, expiring static credential, unknown refresh credential.
  func testSafeCredentialsTravelWithoutAGuessedMachineBoundException() async throws {
    let base = G59Fixture.credential()
    let values = [base, base.setting("clientKind", .string("github-app")),
      base.setting("expiresAt", .number(1_900_000_000_000)), base.setting("refreshToken", .string("g59-unknown-refresh-synthetic"))]
    for credential in values {
      let fixture = try await G59Fixture.make()
      _ = try await fixture.auth.cloudMergeCredential(credential, requireWriter: {})
      let captured = try await fixture.capture()
      XCTAssertEqual(captured.map(\.record), [try G59Fixture.record(credential)])
      try await fixture.close()
    }
  }

  func testKnownSingleUseGitHubAppRefreshIsIncompleteRatherThanFalseZero() async throws {
    let fixture = try await G59Fixture.make()
    let rotating = G59Fixture.credential().setting("clientKind", .string("github-app"))
      .setting("refreshToken", .string("g59-single-use-synthetic")).setting("expiresAt", .number(1_900_000_000_000))
    _ = try await fixture.auth.cloudMergeCredential(rotating, requireWriter: {})
    await refuses { _ = try await fixture.capture() }
    await refuses { _ = try await fixture.source.merge(G59Fixture.record(rotating)) }
    XCTAssertEqual(try NativeRPCValue.parseJSON(Data(contentsOf: fixture.authFile)), rotating)
    try await fixture.close()
  }

  func testWrongAccountCannotUseAnActivatedSource() async throws {
    let fixture = try await G59Fixture.make()
    let wrong = CloudArrivalWriteLifetime()
    await refuses {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: wrong, attachment: .init())) {
        _ = try await fixture.source.merge(G59Fixture.record())
      }
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
    await refuses { _ = try await fixture.auth.arrivalLogicalSource(lifetime: wrong) }
    try await fixture.close()
  }

  // Expanded cases: account cancellation and attachment cancellation, each at the real final writer.
  func testBothFinalWriterFencesRefuseCancellation() async throws {
    for cancelAccount in [true, false] {
      let fixture = try await G59Fixture.make()
      let attachment = CloudArrivalWriteLifetime()
      if cancelAccount { fixture.lifetime.invalidate() } else { attachment.invalidate() }
      await refuses {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: attachment)) {
          _ = try await fixture.source.merge(G59Fixture.record())
        }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
      try await fixture.close()
    }
  }

  func testLiveAccountAndAttachmentReachTheFinalWriter() async throws {
    let fixture = try await G59Fixture.make()
    let result = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: .init())) {
      try await fixture.source.merge(G59Fixture.record())
    }
    XCTAssertEqual(result, .applied)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.authFile.path))
    try await fixture.close()
  }

  func testRealWriterRefusalDoesNotCreateAnAuthFile() async throws {
    let fixture = try await G59Fixture.make(requireWriter: { throw CloudFailure.unavailable })
    await refuses { _ = try await fixture.source.merge(G59Fixture.record()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.authFile.path))
    try await fixture.close()
  }

  func testOldAccountKeeperCannotBeReboundToANewLifetime() async throws {
    let fixture = try await G59Fixture.make()
    let next = CloudArrivalWriteLifetime()
    await refuses {
      try await fixture.auth.arrivalConfigureSource(lifetime: next, stateRoot: fixture.keyRoot,
        requireWriter: {}, deleteGate: { true }, serviceClock: { 1_800_000_000_000 })
    }
    fixture.lifetime.invalidate()
    try await fixture.auth.arrivalConfigureSource(lifetime: next, stateRoot: fixture.keyRoot,
      requireWriter: {}, deleteGate: { true }, serviceClock: { 1_800_000_000_000 })
    let replacement = try await fixture.auth.arrivalLogicalSource(lifetime: next)
    XCTAssertFalse(replacement as? BackendProjectSecretFilesSavedDeleteOwner === fixture.source)
    await refuses { _ = try await fixture.source.capture() }
    next.invalidate()
    try await fixture.close()
  }

  func testSameGraphAdmitsGitHubOnceWithoutHidingVoice() async throws {
    let fixture = try await G59Fixture.make(activate: false)
    let subject = CloudSubject(issuer: "https://g59.test", sub: "g59-synthetic-account")
    let local = B3LocalKeys()
    let publicKey = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let device = CloudDeviceRegistration(deviceId: G59Fixture.device, label: "Fixture Mac", platform: .macos,
      appVersion: "fixture", signPublicJwk: publicKey, wrapPublicJwk: publicKey)
    try await local.saveVerified(.init(subject: subject, deviceId: device.deviceId, epoch: 1, version: .init(1),
      root: Data(repeating: 59, count: 32), recoveryPublicKey: publicKey, acknowledged: true))
    let policy = policy()
    let content = CloudSecretsContent(subject: subject, deviceId: device.deviceId, local: local, policy: policy)
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw CloudFailure.unavailable },
      registeredDevice: { _ in throw CloudFailure.unavailable })
    let recovery = CloudRecoveryCoordinator(subject: subject, device: device, keys: B3NoDeviceIO(), local: local,
      control: control, words: BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(), policy: policy,
      resetTicket: { throw CloudFailure.unavailable })
    let voiceRecords = B3Records(source: "voice", domain: .app, directory: fixture.root.appendingPathComponent("voice"))
    let voice = B3Fixture.owner(voiceRecords, directory: fixture.root.appendingPathComponent("voice-state"))
    let custody = BackendCloudSecretsConflicts(dataRoot: fixture.root, requireWriter: {})
    let graph = try BackendCloudSecretsGraph(recovery: recovery, content: content,
      policy: policy, local: local, deviceId: device.deviceId, outbox: B3Outbox(),
      stores: [voice, fixture.source], retainConflict: { try await custody.retain($0) }, known: nil,
      restoreLocalStores: {}, pause: { _ in })
    let owners = try await graph.arrivalOwners().2
    XCTAssertEqual(owners.filter { $0.sourceId == "github" }.count, 1)
    XCTAssertEqual(owners.filter { $0.sourceId == "voice" }.count, 1)
    _ = try await graph.activateArrivalOwners()
    let github = try XCTUnwrap(owners.first { $0.sourceId == "github" })
    _ = try await github.merge(G59Fixture.record())
    let captured = try await github.capture()
    XCTAssertEqual(captured.count, 1)
    await graph.seal()
    try await fixture.close()
  }

  func testCoverageRefreshSeesBrowserAndGitHubAdmission() async throws {
    let coverage = G59Coverage(), tools = tools(notSaved: ["Old snapshot"])
    await tools.arrivalCoverage { await coverage.read() }
    let initial = try await status(tools)
    XCTAssertEqual(initial["notSaved"].elements?.count, 2)
    await coverage.admit("browser-passwords")
    let browser = try await status(tools)
    XCTAssertEqual(browser["notSaved"].elements?.compactMap(\.string), ["github is unavailable."])
    await coverage.admit("github")
    let complete = try await status(tools)
    XCTAssertEqual(complete["notSaved"].elements?.count, 0)
    XCTAssertEqual(complete["protected"].bool, true)
    let reads = await coverage.calls
    XCTAssertEqual(reads, 3)
    await tools.stop()
  }

  func testLiveCoverageReadsTheRetainedGraphsActualBrowserAdmission() async throws {
    let fixture = try await B3Fixture.make()
    await fixture.graph.tools.arrivalCoverage { fixture.graph.notSaved }
    // Saved browser logins join through admitBrowser; "Browser data" (cc9202c1e) is its own store, joined when the
    // graph is built, so only the logins sentence may leave and every other line must stay exactly as it was.
    let logins = BackendCloudSecretsLeanCoverage.reason(BackendCloudBrowserPasswordsDomain.source)
    let beforeStatus = try await status(fixture.graph.tools)
    let before = try XCTUnwrap(beforeStatus["notSaved"].elements?.compactMap(\.string))
    XCTAssertTrue(before.contains(logins))
    let (_, browser) = fixture.browser()
    try await fixture.graph.admitBrowser(browser, lifetime: fixture.lifetime)
    let afterStatus = try await status(fixture.graph.tools)
    let after = try XCTUnwrap(afterStatus["notSaved"].elements?.compactMap(\.string))
    XCTAssertFalse(after.contains(logins))
    XCTAssertEqual(after, before.filter { $0 != logins })
    await fixture.graph.seal()
    try fixture.cleanup()
  }

  func testFailedCoverageNeverReportsProtectedOrLeaksProviderErrors() async throws {
    let tools = tools()
    await tools.arrivalCoverage { throw BackendAccountFailure("g59-synthetic-secret-in-error") }
    let answer = try await status(tools)
    XCTAssertEqual(answer["state"].string, "cant_check")
    XCTAssertEqual(answer["protected"].bool, false)
    XCTAssertFalse(String(decoding: try answer.encodedJSON(), as: UTF8.self).contains("g59-synthetic-secret-in-error"))
    await tools.stop()
  }

  func testCoverageReplacementCannotReturnAnOldInFlightAnswer() async throws {
    let tools = tools(), barrier = G59Barrier()
    await tools.arrivalCoverage { await barrier.suspend(); return [] }
    let read = Task { try await self.status(tools) }
    await barrier.wait()
    await tools.arrivalCoverage { ["github is unavailable."] }
    await barrier.resume()
    await refuses { _ = try await read.value }
    let answer = try await status(tools)
    XCTAssertEqual(answer["protected"].bool, false)
    await tools.stop()
  }

  func testStopRefusesAnInFlightCoverageAnswerAndReplacementProvider() async throws {
    let tools = tools(), barrier = G59Barrier()
    await tools.arrivalCoverage { await barrier.suspend(); return [] }
    let read = Task { try await self.status(tools) }
    await barrier.wait()
    await tools.stop()
    await barrier.resume()
    await refuses { _ = try await read.value }
    await tools.arrivalCoverage { XCTFail("Stopped tools retained a replacement provider"); return [] }
    await refuses { _ = try await self.status(tools) }
  }

  // Expanded cases: off, legacy absence and free/unentitled; no factory call or owner IO.
  func testOffLegacyAndFreeNativeHandoffsAreInert() async throws {
    let counter = G59Coverage()
    let factory: NativeCloudSecretsLive.ArrivalSources = { _ in _ = await counter.read(); throw CloudFailure.unavailable }
    for (enabled, entitled) in [(false, true), (false, false), (true, false)] {
      let values = try await NativeCloudSecretsAssembly.arrivalSources(factory, lifetime: .init(),
        enabled: enabled, storageEntitled: entitled)
      XCTAssertTrue(values.isEmpty)
    }
    let calls = await counter.calls
    XCTAssertEqual(calls, 0)
  }

  func testNativePositiveHandoffUsesTheRetainedOwnerAndMissingOwnerRefuses() async throws {
    let fixture = try await G59Fixture.make()
    let factory: NativeCloudSecretsLive.ArrivalSources = { lifetime in
      [try await fixture.auth.arrivalLogicalSource(lifetime: lifetime)]
    }
    let sources = try await NativeCloudSecretsAssembly.arrivalSources(factory, lifetime: fixture.lifetime,
      enabled: true, storageEntitled: true)
    XCTAssertTrue(sources.first as? BackendProjectSecretFilesSavedDeleteOwner === fixture.source)
    await refuses {
      _ = try await NativeCloudSecretsAssembly.arrivalSources(nil, lifetime: fixture.lifetime, enabled: true, storageEntitled: true)
    }
    await refuses {
      _ = try await NativeCloudSecretsAssembly.arrivalSources({ _ in [] }, lifetime: fixture.lifetime, enabled: true, storageEntitled: true)
    }
    try await fixture.close()
  }

  func testSourceSubscriptionFinishesOnExactGraphDetach() async throws {
    let fixture = try await B3Fixture.make()
    let first = try await fixture.graph.arrivalSubscription()
    let second = try await fixture.graph.arrivalSubscription()
    await fixture.graph.endArrivalSubscription(first.id)
    var firstIterator = first.events.makeAsyncIterator()
    let ended = await firstIterator.next()
    XCTAssertNil(ended)
    await fixture.graph.endArrivalSubscription(first.id)
    await fixture.graph.sourceChanged("api")
    var secondIterator = second.events.makeAsyncIterator()
    let event = await secondIterator.next()
    XCTAssertEqual(event, "api")
    await fixture.graph.seal()
    let stopped = await secondIterator.next()
    XCTAssertNil(stopped)
    try fixture.cleanup()
  }

  func testCredentialsNeverEnterStatusOrLogicalMetadata() async throws {
    let fixture = try await G59Fixture.make()
    _ = try await fixture.source.merge(G59Fixture.record())
    let original = try await firstOriginal(fixture)
    let metadata = try BackendArrivalW3Keys.Value.logical(original).metadata()
    XCTAssertFalse(String(decoding: try CloudSecretsCanonical.encode(metadata), as: UTF8.self).contains("g59-synthetic-credential"))
    let tools = tools()
    let answer = try await status(tools)
    XCTAssertFalse(String(decoding: try answer.encodedJSON(), as: UTF8.self).contains("g59-synthetic-credential"))
    await tools.stop()
    try await fixture.close()
  }

  // Expanded cases: every AI Bin operation is refused before the secrets owner is read.
  func testNoAIToolCanReachTheBin() async throws {
    let port = G59StatusPort(), tools = tools(port: port)
    for action in ["bin", "list_bin", "restore", "purge", "put_back_all"] {
      await refuses {
        _ = try await tools.invoke("cloud.secrets", arguments: .init(.object([.init("action", .string(action))])))
      }
    }
    let calls = await port.calls
    XCTAssertEqual(calls, 0)
    XCTAssertFalse(BackendCloudSecretsTools.contribution.tools.contains { $0.id.contains("bin") })
    await tools.stop()
  }
}
