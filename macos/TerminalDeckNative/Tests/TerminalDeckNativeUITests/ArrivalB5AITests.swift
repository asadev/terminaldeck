import Foundation
import CryptoKit
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

final class ArrivalB5AITests: XCTestCase, @unchecked Sendable {
  private typealias Settings = BackendArrivalAISettings
  private typealias AI = BackendArrivalW4AI
  private typealias Auth = BackendArrivalProgramSignIns
  private struct Folder: Sendable {
    let root: URL
    let home: URL
    let project: URL
    let projectID = "registered-project"
    let rootID: String
    let paths: BackendArrivalPaths
    static func make() throws -> Self {
      let root = URL(fileURLWithPath: realpath(FileManager.default.temporaryDirectory.path, nil).map { defer { free($0) }; return String(cString: $0) }!,
        isDirectory: true).appendingPathComponent("ArrivalB5-ai-" + UUID().uuidString.lowercased(), isDirectory: true)
      let home = root.appendingPathComponent("home", isDirectory: true)
      let project = root.appendingPathComponent("project", isDirectory: true)
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
      let rootID = UUID().uuidString
      let paths = try BackendArrivalPaths(anchors: [
        .init(identity: PortablePath(anchor: .home), localPath: home.path),
        .init(identity: PortablePath(anchor: .project, projectId: "registered-project", rootId: rootID), localPath: project.path)
      ])
      return .init(root: root, home: home, project: project, rootID: rootID, paths: paths)
    }
    func write(_ relative: String, _ data: Data, below root: URL? = nil) throws {
      let target = (root ?? home).appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: target)
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
  }
  private final class CipherState: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var failure: Int?
    func fail(at value: Int?) { lock.withLock { failure = value } }
    func encrypting() throws {
      try lock.withLock {
        count += 1
        if count == failure { throw CloudFailure.unavailable }
      }
    }
  }
  private struct Cipher: BackendAccountVaultCipher {
    let state: CipherState
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data {
      try state.encrypting()
      return Data(text.utf8.map { $0 ^ 0x5a })
    }
    func decrypt(_ blob: Data) throws -> String { String(decoding: blob.map { $0 ^ 0x5a }, as: UTF8.self) }
  }
  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
  }
  private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
  private func authority() -> AI.Authority {
    .init(subject: UUID().uuidString.lowercased(), deviceId: UUID().uuidString.lowercased(), lifetime: CloudArrivalWriteLifetime(), check: {})
  }
  private func store(_ folder: Folder, cipher: CipherState = CipherState()) throws -> BackendAGSStore {
    BackendAGSStore(persistence: try .init(directory: folder.root.appendingPathComponent("owner", isDirectory: true), ownership: .exclusive),
      cipher: Cipher(state: cipher))
  }
  private func source(_ id: String, provider: String = "codex", profile: String = "selected",
    path: PortablePath) -> Settings.Source {
    .init(id: id, provider: provider, profileId: profile, file: path, format: .json)
  }
  private func capture(_ sources: [Settings.Source], bytes: [String: Data], paths: BackendArrivalPaths,
    previous: [Settings.Record] = [], by: String = "original-author", at: Int64 = 17) async throws -> Settings.Snapshot {
    try await Settings.capture(previous: previous, by: by, at: at, ports: .init(inventory: { .init(sources: sources, complete: true) },
      read: { source in guard let data = bytes[source.id] else { throw CloudFailure.unavailable }; return data },
      disposition: { _ in .active }, lock: { "sealed-" + Self.hash($0.bytes) },
      asset: { source in
        guard let data = bytes[source.id] else { throw CloudFailure.unavailable }
        return .init(secretRef: "sealed-" + Self.hash(data), rawBytes: Int64(data.count), rawSha256: Self.hash(data))
      }, paths: paths))
  }
  private func original(_ record: Settings.Record, authority: AI.Authority, parents: [String] = []) throws -> ArrivalEntry {
    let data = try CloudWire.canonical(record)
    let payload = try CloudWire.decode(CloudValue.self, from: data)
    return .init(kind: "ai-settings", recordId: record.recordId, projectId: record.files.first?.projectId,
      rootId: record.files.first?.rootId, versionId: UUID().uuidString.lowercased(), parents: parents,
      originDeviceId: authority.deviceId, modifiedAt: 17, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      path: record.files.first, payloadType: "ai-settings-2", payload: payload,
      rawBytes: try ArrivalCounter(Int64(data.count)), rawSha256: Self.hash(data), normalizedSha256: record.normalizedSha256, slices: [])
  }
  private func lease(_ authority: AI.Authority) -> @Sendable (ArrivalEntry, URL, () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
    { _, _, work in try authority.lifetime.withMutation(work) }
  }
  private func fails<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected unavailable/refusal", file: file, line: line) } catch {}
  }

  private func cancelled<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected cancellation", file: file, line: line) }
    catch { XCTAssertTrue(error is CancellationError, file: file, line: line) }
  }

  func testUnscopedLaunchRequirementIsUnavailable() throws {
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
  }

  func testResolvedRequirementsUseActualProviderProfileProjectAndHelpers() throws {
    var input = BackendCreateSessionInput(cwd: "/registered/project", provider: "codex")
    input.profileId = "selected-inactive-profile"
    input.projectId = "registered-project"
    let provider = BackendProviderSpec(id: "codex", command: "/verified/codex", args: [], resumeArgs: [])
    let required = try BackendArrivalB5LaunchScope.resolved(input, provider: provider, context: .init(), projectPrograms: ["node", "project-helper"])
    XCTAssertEqual(required.programs, ["codex", "node", "project-helper"])
    XCTAssertEqual(required.providers, [.init(provider: "codex", profileId: "selected-inactive-profile")])
    XCTAssertEqual(required.projectId, input.projectId)
  }

  func testMissingResolvedProfileIsUnavailable() throws {
    let input = BackendCreateSessionInput(cwd: "/registered/project", provider: "codex")
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.resolved(input,
      provider: .init(id: "codex", command: "/verified/codex", args: [], resumeArgs: []), context: .init(), projectPrograms: []))
  }

  func testConcurrentPendingLaunchScopesDoNotReplaceEachOther() async throws {
    let a = AI.SessionRequirements(programs: ["codex", "helper-a"], providers: [.init(provider: "codex", profileId: "profile-a")], projectId: "project-a")
    let b = AI.SessionRequirements(programs: ["claude"], providers: [.init(provider: "claude", profileId: "profile-b")], projectId: "project-b")
    async let first = BackendArrivalB5LaunchScope.$requirements.withValue(a) {
      await Task.yield()
      return try BackendArrivalB5LaunchScope.current()
    }
    async let second = BackendArrivalB5LaunchScope.$requirements.withValue(b) {
      await Task.yield()
      return try BackendArrivalB5LaunchScope.current()
    }
    let (one, two) = try await (first, second)
    XCTAssertEqual(one.providers, a.providers)
    XCTAssertEqual(one.projectId, "project-a")
    XCTAssertEqual(two.providers, b.providers)
    XCTAssertEqual(two.projectId, "project-b")
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
  }

  func testSplitHomeRequiresItsSettingsWithoutAnotherLogin() throws {
    var input = BackendCreateSessionInput(cwd: "/registered/project", provider: "claude")
    input.profileId = "login-profile"
    input.homeProfileId = "home-profile"
    let result = try BackendArrivalB5LaunchScope.resolved(input,
      provider: .init(id: "claude", command: "/verified/claude", args: [], resumeArgs: []), context: .init(), projectPrograms: [])
    XCTAssertEqual(result.providers.map(\.profileId), ["login-profile"])
    XCTAssertEqual(Set(result.settingsProviders.map(\.profileId)), ["login-profile", "home-profile"])
  }

  func testPlainShellDoesNotWaitForEveryCodingProgram() throws {
    let input = BackendCreateSessionInput(cwd: "/registered/project", provider: "shell")
    let result = try BackendArrivalB5LaunchScope.resolved(input,
      provider: .init(id: "shell", command: "/bin/zsh", args: [], resumeArgs: []), context: .init(), projectPrograms: [])
    XCTAssertTrue(result.programs.isEmpty)
    XCTAssertTrue(result.providers.isEmpty)
  }

  func testUnresolvedShellAgentResumeIsUnavailable() throws {
    var input = BackendCreateSessionInput(cwd: "/registered/project", provider: "shell")
    input.shellAgent = .init(provider: "codex", conversationId: "conversation", cwd: input.cwd)
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.resolved(input,
      provider: .init(id: "shell", command: "/bin/zsh", args: [], resumeArgs: []), context: .init(), projectPrograms: []))
  }

  func testInventoryIncludesDefaultInactiveProfileProjectAndBinaryAssets() throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    try folder.write(".codex/config.toml", Data("model = \"selected\"\n".utf8))
    try folder.write("profiles/inactive/skills/a/image.bin", Data([0, 255, 1, 2]))
    try folder.write(".codex/agents/a.toml", Data("name = \"project agent\"\n".utf8), below: folder.project)
    let homes = [
      BackendCloudBrainProviderHome(provider: "codex", profileId: BackendAccountProfile.systemID("codex"), home: folder.home.appendingPathComponent(".codex")),
      .init(provider: "codex", profileId: "inactive", home: folder.home.appendingPathComponent("profiles/inactive"))
    ]
    let inventory = try Settings.ownedInventory(homes: homes,
      projects: [.init(projectId: folder.projectID, rootId: folder.rootID, path: folder.project)], paths: folder.paths, declarations: { _, _ in [] })
    XCTAssertTrue(inventory.complete)
    XCTAssertEqual(inventory.sources.count, 3)
    XCTAssertTrue(inventory.sources.contains { $0.scope == .home && $0.format == .toml })
    XCTAssertTrue(inventory.sources.contains { $0.profileId == "inactive" && $0.format == .asset && $0.file.segments.last == "image.bin" })
    XCTAssertTrue(inventory.sources.contains { $0.scope == .project && $0.file.projectId == folder.projectID })
  }

  func testMissingOrUnreadableRootIsUnavailableRatherThanEmpty() throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let home = BackendCloudBrainProviderHome(provider: "codex", profileId: "inactive", home: folder.home.appendingPathComponent("absent"))
    XCTAssertThrowsError(try Settings.ownedInventory(homes: [home], projects: [], paths: folder.paths, declarations: { _, _ in [] }))
  }

  func testLinkedAssetCannotEscapeDeclaredHome() throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    try folder.write(".codex/skills/a/real.bin", Data([1]))
    let home = folder.home.appendingPathComponent(".codex")
    try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("skills/a/link.bin"), withDestinationURL: folder.project)
    XCTAssertThrowsError(try Settings.ownedInventory(homes: [.init(provider: "codex", profileId: "selected", home: home)],
      projects: [], paths: folder.paths, declarations: { _, _ in [] }))
  }

  func testCapturePreservesOriginalFieldStampsOnUnchangedBytes() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"model\":\"chosen\",\"nested\":{\"enabled\":true}}".utf8)
    let first = try await capture([source], bytes: [source.id: bytes], paths: folder.paths, by: "first-author", at: 17)
    let second = try await capture([source], bytes: [source.id: bytes], paths: folder.paths,
      previous: first.records, by: "later-reader", at: 999)
    XCTAssertEqual(second.records.first?.fields, first.records.first?.fields)
    XCTAssertEqual(second.records.first?.original, first.records.first?.original)
  }

  func testStaticCredentialsBecomeSealedReferencesWithoutSignIn() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"apiKey\":\"synthetic-only-key\",\"mcpServers\":{\"server\":{\"token\":\"synthetic-server-token\"}}}".utf8)
    let snapshot = try await capture([source], bytes: [source.id: bytes], paths: folder.paths)
    let record = try XCTUnwrap(snapshot.records.first)
    XCTAssertGreaterThanOrEqual(record.secretRefs.count, 2)
    XCTAssertFalse(String(decoding: record.document, as: UTF8.self).contains("synthetic-only-key"))
    XCTAssertFalse(String(decoding: record.document, as: UTF8.self).contains("synthetic-server-token"))
  }

  func testOriginalEntryParentsAuthorAndStampsSurviveEncryptedOwnerRestart() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let auth = authority()
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"model\":\"chosen\"}".utf8)
    let snapshot = try await capture([source], bytes: [source.id: bytes], paths: folder.paths)
    let record = try XCTUnwrap(snapshot.records.first)
    let entry = try original(record, authority: auth, parents: [UUID().uuidString.lowercased()])
    let original = try Settings.OwnedOriginal(record: record, entry: entry, diskSHA256: Self.hash(bytes))
    let revision = try await owner.currentRevision()
    try await owner.arrivalRememberOriginal(original, subject: auth.subject, authority: auth, expectedRevision: revision)
    let reopened = try store(folder)
    try await reopened.start()
    let retained = try await reopened.arrivalOriginal(subject: auth.subject, recordID: record.recordId)
    XCTAssertEqual(retained, original)
    XCTAssertEqual(retained?.entry.parents, entry.parents)
    XCTAssertEqual(retained?.entry.originDeviceId, auth.deviceId)
    XCTAssertEqual(retained?.record.fields, record.fields)
  }

  func testFinalSettingsWriteChecksAttachmentCancellationUnderOwnerLease() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let auth = authority()
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"model\":\"chosen\"}".utf8)
    let snapshot = try await capture([source], bytes: [source.id: bytes], paths: folder.paths)
    let record = try XCTUnwrap(snapshot.records.first)
    let entry = try original(record, authority: auth)
    let target = folder.home.appendingPathComponent("settings.json")
    let placement = Settings.Placement(record: record, destination: target.path, bytes: bytes, mode: 0o600, expectedRevision: nil)
    await cancelled {
      try await owner.arrivalCommit(placement, originalEntry: entry, authority: auth,
        withPlacement: { _, _, work in try auth.lifetime.withMutation { auth.stop(); return try work() } }, retain: { _ in XCTFail("No predecessor") })
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
  }

  func testFinalSettingsCASPreservesConcurrentExternalEdit() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let auth = authority()
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"model\":\"arriving\"}".utf8)
    let snapshot = try await capture([source], bytes: [source.id: bytes], paths: folder.paths)
    let record = try XCTUnwrap(snapshot.records.first)
    let entry = try original(record, authority: auth)
    let target = folder.home.appendingPathComponent("settings.json")
    let external = Data("{\"model\":\"new external edit\"}".utf8)
    try external.write(to: target)
    let placement = Settings.Placement(record: record, destination: target.path, bytes: bytes, mode: 0o600, expectedRevision: nil)
    await fails { try await owner.arrivalCommit(placement, originalEntry: entry, authority: auth, withPlacement: lease(auth), retain: { _ in }) }
    XCTAssertEqual(try Data(contentsOf: target), external)
  }

  func testInterruptedSettingsCommitResumesItsDurableOriginal() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let cipher = CipherState()
    cipher.fail(at: 2)
    let owner = try store(folder, cipher: cipher)
    try await owner.start()
    let auth = authority()
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let bytes = Data("{\"model\":\"arriving\"}".utf8)
    let snapshot = try await capture([source], bytes: [source.id: bytes], paths: folder.paths)
    let record = try XCTUnwrap(snapshot.records.first)
    let entry = try original(record, authority: auth)
    let target = folder.home.appendingPathComponent("settings.json")
    let placement = Settings.Placement(record: record, destination: target.path, bytes: bytes, mode: 0o600, expectedRevision: nil)
    await fails { try await owner.arrivalCommit(placement, originalEntry: entry, authority: auth, withPlacement: lease(auth), retain: { _ in }) }
    XCTAssertEqual(try Data(contentsOf: target), bytes)
    let restarted = try store(folder)
    try await restarted.start()
    await fails { try await restarted.arrivalOriginal(subject: auth.subject, recordID: record.recordId) }
    try await restarted.arrivalCommit(placement, originalEntry: entry, authority: auth, withPlacement: lease(auth), retain: { _ in })
    let result = try await restarted.arrivalOriginal(subject: auth.subject, recordID: record.recordId)
    XCTAssertEqual(result?.entry, entry)
  }

  func testUnknownExistingSettingsCannotBeOverwrittenWithoutOriginal() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let target = folder.home.appendingPathComponent("settings.json")
    try Data("existing bytes".utf8).write(to: target)
    await fails {
      try await owner.arrivalCurrentSettings(subject: UUID().uuidString.lowercased(), recordID: "record", destination: target,
        withCapture: { _, work in try work() })
    }
    XCTAssertEqual(try Data(contentsOf: target), Data("existing bytes".utf8))
  }

  func testRequiredSettingsScopeDoesNotWaitForUnrelatedProvider() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let a = source("needed", provider: "codex", path: try .init(anchor: .home, segments: ["a.json"]))
    let b = source("unrelated", provider: "claude", path: try .init(anchor: .home, segments: ["b.json"]))
    let data = Data("{\"model\":\"chosen\"}".utf8)
    let snapshot = try await capture([a, b], bytes: [a.id: data, b.id: data], paths: folder.paths)
    let owner = Settings()
    try await owner.begin(generation: "authenticated-generation", requirements: snapshot.records.map { .init(recordId: $0.recordId, provider: $0.provider, profileId: $0.profileId) })
    let calls = Counter()
    let ports = Settings.PlacePorts(paths: folder.paths, current: { _ in .available(record: nil, revision: nil) },
      unlock: { _ in throw CloudFailure.unavailable }, instanceHook: { _ in throw CloudFailure.unavailable }, commit: { placement in
        XCTAssertEqual(placement.record.recordId, "needed")
        calls.add()
      }, readBack: { placement in .init(bytes: placement.bytes, mode: placement.mode) },
      asset: { _ in throw CloudFailure.unavailable }, readAsset: { _ in throw CloudFailure.unavailable })
    _ = try await owner.place(snapshot, generation: "authenticated-generation", recordIds: ["needed"], ports: ports)
    let needed = await owner.status(recordIds: ["needed"])
    let all = await owner.status()
    XCTAssertTrue(needed.ready)
    XCTAssertFalse(all.ready)
    XCTAssertEqual(calls.count, 1)
  }

  func testPendingScopeIncludesSelectedHomeProjectAndSharedSetupOnly() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let sources = [
      source("selected-home", path: try .init(anchor: .home, segments: ["selected.json"])),
      source("inactive-home", profile: "inactive", path: try .init(anchor: .home, segments: ["inactive.json"])),
      source("shared-setup", provider: "agents", profile: "shared", path: try .init(anchor: .home, segments: ["shared.json"])),
      Settings.Source(id: "pending-project", provider: "codex", profileId: "project", scope: .project,
        file: try .init(anchor: .project, projectId: folder.projectID, rootId: folder.rootID, segments: ["project.json"]), format: .json)
    ]
    let data = Data("{\"model\":\"chosen\"}".utf8)
    let snapshot = try await capture(sources, bytes: Dictionary(uniqueKeysWithValues: sources.map { ($0.id, data) }), paths: folder.paths)
    let needed = AI.SessionRequirements(programs: ["codex"], providers: [.init(provider: "codex", profileId: "selected")], projectId: folder.projectID)
    XCTAssertEqual(AI.requiredSettings(snapshot, for: needed), ["selected-home", "shared-setup", "pending-project"])
  }

  func testPreparedSettingsTransactionRetainsItsOriginalAttachmentFence() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let auth = authority()
    let prepared = try await auth.call {
      try await owner.prepareProfileTransaction("fixture-profile", settings: .init(provider: "codex"), expectedRevision: 0)
    }
    auth.stop()
    XCTAssertThrowsError(try prepared.publish()) { XCTAssertTrue($0 is CancellationError) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: folder.root.appendingPathComponent("owner/ags-settings.json").path))
  }

  func testPredecessorOriginalIsRetainedBeforePhysicalReplacement() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let owner = try store(folder)
    try await owner.start()
    let auth = authority()
    let source = source("record", path: try .init(anchor: .home, segments: ["settings.json"]))
    let before = Data("{\"model\":\"before\"}".utf8)
    let after = Data("{\"model\":\"after\"}".utf8)
    let first = try await capture([source], bytes: [source.id: before], paths: folder.paths)
    let firstRecord = try XCTUnwrap(first.records.first)
    let firstEntry = try original(firstRecord, authority: auth)
    let old = try Settings.OwnedOriginal(record: firstRecord, entry: firstEntry, diskSHA256: Self.hash(before))
    try await owner.arrivalRememberOriginal(old, subject: auth.subject, authority: auth, expectedRevision: 0)
    let target = folder.home.appendingPathComponent("settings.json")
    try before.write(to: target)
    let second = try await capture([source], bytes: [source.id: after], paths: folder.paths, previous: first.records, at: 23)
    let secondRecord = try XCTUnwrap(second.records.first)
    let entry = try original(secondRecord, authority: auth, parents: [firstEntry.versionId])
    let rawOriginal = try XCTUnwrap(secondRecord.original)
    let material = BackendArrivalKeys.Sealed(reference: rawOriginal.reference, rawBytes: Int64(after.count), rawSha256: Self.hash(after))
    try await owner.arrivalAcceptMetadata(entry: entry, material: [rawOriginal.reference: material], projection: nil, authority: auth)
    let retained = Counter()
    let placement = Settings.Placement(record: secondRecord, destination: target.path, bytes: after, mode: 0o600, expectedRevision: Self.hash(before))
    try await owner.arrivalCommit(placement, originalEntry: entry, authority: auth, withPlacement: lease(auth), retain: { original in
      XCTAssertEqual(original, old)
      XCTAssertEqual(try Data(contentsOf: target), before)
      retained.add()
    })
    XCTAssertEqual(retained.count, 1)
    XCTAssertEqual(try Data(contentsOf: target), after)
    let stored = try await owner.arrivalOriginal(subject: auth.subject, recordID: source.id)
    XCTAssertEqual(stored?.entry.parents, [firstEntry.versionId])
  }

  func testSafeCredentialWaitNeverCreatesOrOpensSignIn() async throws {
    let opened = Counter()
    let owner = try Auth(deviceId: UUID().uuidString.lowercased(), ports: .init(inspect: { _ in .safeCredentialsWaiting },
      authorize: { _, _ in XCTFail("Safe keys need no sign-in approval"); return false },
      openProviderSignIn: { _ in opened.add() }, changed: { _ in }))
    let requirement = Auth.Requirement(provider: "codex", profileId: "api-profile")
    try await owner.begin(generation: "g", requirements: [requirement])
    _ = try await owner.refresh(requirement)
    _ = try await owner.signIn(requirement)
    let snapshot = await owner.status()
    XCTAssertTrue(snapshot.rows.isEmpty)
    XCTAssertEqual(snapshot.statuses.first?.waiting, .safeCredentials)
    XCTAssertEqual(opened.count, 0)
  }

  func testOnlyProviderRotatingEvidenceCreatesSignInAndKeepsOriginalRPC() async throws {
    let opened = Counter()
    let requestID = UUID()
    let owner = try Auth(deviceId: UUID().uuidString.lowercased(), ports: .init(inspect: { _ in .deviceBoundRotatingSignIn },
      authorize: { _, rpc in XCTAssertEqual(rpc?.requestID, requestID); return rpc != nil },
      openProviderSignIn: { _ in XCTFail("Context-free action must not be used") }, changed: { _ in },
      openProviderSignInWithContext: { _, rpc in XCTAssertEqual(rpc?.requestID, requestID); opened.add() },
      inspectWithContext: { _, rpc in
        if let rpc { XCTAssertEqual(rpc.requestID, requestID) }
        return .deviceBoundRotatingSignIn
      }))
    let requirement = Auth.Requirement(provider: "codex", profileId: "rotating-profile")
    try await owner.begin(generation: "g", requirements: [requirement])
    _ = try await owner.refresh(requirement)
    let before = await owner.status()
    XCTAssertEqual(before.rows.map(\.profileId), [requirement.profileId])
    _ = try await owner.signIn(requirement, context: .init(caller: .internalEngine, ownerID: "approved-fixture", requestID: requestID))
    XCTAssertEqual(opened.count, 1)
  }

  func testMissingAuthEvidenceDoesNotCreateSignInRow() async throws {
    for inspection in [Auth.Inspection.unavailable, .notRequired, .signedIn] {
      let owner = try Auth(deviceId: UUID().uuidString.lowercased(), ports: .init(inspect: { _ in inspection },
        authorize: { _, _ in false }, openProviderSignIn: { _ in XCTFail("No rotating evidence") }, changed: { _ in }))
      let requirement = Auth.Requirement(provider: "codex")
      try await owner.begin(generation: "g", requirements: [requirement])
      _ = try await owner.refresh(requirement)
      let snapshot = await owner.status()
      XCTAssertTrue(snapshot.rows.isEmpty)
    }
  }

  func testCurrentHookEndpointWithSpacesIsGeneratedByActualOwner() async throws {
    let folder = try Folder.make()
    defer { try? folder.remove() }
    let data = folder.root.appendingPathComponent("app folder with spaces", isDirectory: true)
    let endpoint = BackendSessionHookEndpoint(socketPath: data.appendingPathComponent("hook/hook.sock").path,
      configPath: data.appendingPathComponent("hook/hook-endpoint.conf").path, sessionEnvironment: "FIXTURE_SESSION", appID: "fixture")
    let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: folder.home, appName: "B5Fixture",
      appID: "fixture", helperExecutable: folder.root.appendingPathComponent("unused-helper"), inheritedEnvironment: [:])
    let files = Dictionary(uniqueKeysWithValues: ["claude", "codex", "gemini"].map { ($0, folder.home.appendingPathComponent($0 + ".json")) })
    let hooks = try BackendSessionHookInstallation(configuration: configuration, endpoint: endpoint, providerSettingsFiles: files,
      offerFile: data.appendingPathComponent("offer.json"), authorizeMutation: { _ in })
    let command = try await hooks.arrivalInstanceHook("codex/SessionStart")
    XCTAssertTrue(command.contains("-K '" + endpoint.configPath + "'"))
    XCTAssertFalse(command.contains("source-machine"))
    await fails { try await hooks.arrivalInstanceHook("codex/UnknownEvent") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: data.path))
  }

  func testCombinedObservationsDrainOnlyTheirContributions() async throws {
    let first = AsyncStream<AI.Event>.makeStream()
    let second = AsyncStream<AI.Event>.makeStream()
    let cancelled = Counter()
    let combined = AI.observations([
      .init(events: first.stream, cancel: { cancelled.add(); first.continuation.finish() }),
      .init(events: second.stream, cancel: { cancelled.add(); second.continuation.finish() })
    ])
    first.continuation.yield(.providerChanged)
    var iterator = combined.events.makeAsyncIterator()
    let event = await iterator.next()
    if case .providerChanged? = event {} else { XCTFail("Lost real owner event") }
    await combined.cancel()
    XCTAssertEqual(cancelled.count, 2)
    let end = await iterator.next()
    if end != nil { XCTFail("Forwarder survived cancellation") }
  }

  func testManualCompositionRoutesB6RowsToTheirActualContribution() async throws {
    func item(_ id: String) -> BackendCloudContents.Item {
      .init(id: id, kind: .other, name: id, place: nil, changedBy: "Fixture", changedAt: 1,
        presence: [], onDevices: [], history: [], bytes: 1, entries: nil, note: nil, isText: true)
    }
    let settings = item("settings"), chats = item("b6-chat")
    let used = Counter()
    let combined = AI.manuals([
      .init(contents: { [settings] }, open: { _, _ in Data("settings".utf8) }),
      .init(contents: { [chats] }, open: { _, _ in Data("chat".utf8) }, useVersion: { id, version in
        XCTAssertEqual(id, "b6-chat"); XCTAssertEqual(version, "original-version"); used.add()
      })
    ])
    let rows = try await combined.contents()
    XCTAssertEqual(rows.map(\.id), ["settings", "b6-chat"])
    let content = try await combined.open("b6-chat", nil)
    XCTAssertEqual(content, Data("chat".utf8))
    try await combined.useVersion("b6-chat", "original-version")
    XCTAssertEqual(used.count, 1)
  }

  func testDuplicateManualIdentityIsUnavailable() async throws {
    let row = BackendCloudContents.Item(id: "same", kind: .other, name: "Fixture", place: nil, changedBy: "Fixture",
      changedAt: 1, presence: [], onDevices: [], history: [], bytes: 0, entries: nil, note: nil, isText: true)
    let combined = AI.manuals([.init(contents: { [row] }), .init(contents: { [row] })])
    await fails { try await combined.contents() }
    await fails { try await combined.open("same", nil) }
  }

  @MainActor
  func testB6SessionRowsPreserveAuthoritativeNamesTypesAndExistingRuntimeFields() throws {
    let rows = [BackendArrivalAppChats.SessionRow(id: "agent-started", name: "Named chat", type: .chat, provider: .codex)]
    let projected = try NativeArrivalW4AIRows.rpc([
      .object([.init("id", .string("agent-started")), .init("pid", .number(123)), .init("name", .string("older"))]),
      .object([.init("id", .string("newer-live-row")), .init("name", .string("Still live"))])
    ], authoritative: rows)
    XCTAssertEqual(projected[0]["name"].string, "Named chat")
    XCTAssertEqual(projected[0]["kind"].string, "chat")
    XCTAssertEqual(projected[0]["pid"].number, 123)
    XCTAssertEqual(projected[1]["id"].string, "newer-live-row")
  }

  @MainActor
  func testOffFreeAndMissingOwnersNeverOpenSourceKeysOrPrograms() async throws {
    let calls = Counter()
    let cases = [(false, true, true), (true, false, true), (true, true, false)]
    for (enabled, entitled, hasOwners) in cases {
      let attachment = try await NativeArrivalW4AI.admitted(enabled: enabled, entitled: entitled, hasOwners: hasOwners) {
        calls.add()
        throw AI.Failure.ownerBindingUnavailable
      }
      XCTAssertNil(attachment.source)
      XCTAssertNil(attachment.placement)
    }
    XCTAssertEqual(calls.count, 0)
  }
}
