import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Source-only fixtures. All credentials, accounts, partitions and files are synthetic.
/// No provider, Keychain, service, process or working application is reached.
@MainActor
final class ArrivalG33Tests: XCTestCase {
  private nonisolated static let subject = "00000000-0000-4000-8000-000000000002"
  private nonisolated static let device = "00000000-0000-4000-8000-000000000010"

  private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func note(_ value: String) { lock.withLock { values.append(value) } }
    var events: [String] { lock.withLock { values } }
  }

  private func scratch() throws -> URL {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g33-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: path) }
    return path
  }

  private func key(_ directory: URL, folders: [String]? = nil) async throws
    -> (BackendDeckCoreSecurityAccessKeys, String, BackendDeckCoreSecurityCaller) {
    let keys = BackendDeckCoreSecurityAccessKeys(directory: directory, now: { 42 })
    let made = try await keys.create(.object([.init("name", .string("Scratch app")), .init("level", .string("full")),
      .init("folders", folders.map { .array($0.map(NativeRPCValue.string)) } ?? .null)]))
    let id = try XCTUnwrap(made["view"]["id"].string)
    return (keys, id, await keys.caller(id: id, nameAtArrival: "Scratch app"))
  }

  private func scope(projects: Set<String>? = nil, folders: [String]? = nil,
    providers: Set<String>? = nil, commit: BackendArrivalB10GrantCommit? = nil,
    roots: [String: [String]]? = nil) -> BackendArrivalB10Scope {
    .init(subject: Self.subject, revision: "captured-serving-grant",
      rpc: .init(caller: .page, ownerID: "g33-original", capabilities: ["projects.read", "projects.write"]),
      projects: projects, folders: folders, providers: providers, currentGrant: commit, projectFolders: roots)
  }

  private func fixture(enabled: Bool = true, entitled: Bool = true, owners: Bool = true) async throws
    -> ArrivalB10CompositionTests.Fixture {
    let fixture = try await ArrivalB10CompositionTests.Fixture(enabled: enabled, entitled: entitled, hasOwners: owners)
    addTeardownBlock { try await fixture.close() }
    return fixture
  }

  private func context(_ caller: BackendDeckCoreSecurityCaller, cancellation: BackendMCPCancellation = .init())
    -> BackendDeckCoreSecurityCallContext {
    .init(native: .init(sessionID: caller.sessionID ?? "", machineID: caller.machineID ?? "", projectRoot: caller.projectRoot,
      attended: true, allowedTools: ["cloud.arrival.retry"], allowedTiers: caller.tiers, cancellation: cancellation),
      caller: caller, callID: UUID().uuidString, attended: true, granted: ["cloud.arrival.retry"], sessionLimits: .missing,
      now: { 42 }, startedByCopilot: { _ in false }, noteStarted: { _ in })
  }

  private nonisolated static func owner(_ category: BackendArrivalHistory.Category, probe: Probe,
    inventory: (@Sendable () async throws -> BackendArrivalHistory.Inventory)? = nil) -> BackendArrivalB7HistoryOwner {
    .init(categories: [category], inventory: inventory ?? {
      probe.note("inventory:" + category.rawValue)
      return .init(entries: [], coverage: [.init(category: category, items: 0, complete: true)])
    }, filesVerified: { _ in probe.note("files:" + category.rawValue); return true },
      mergeRetaining: { _ in probe.note("merge:" + category.rawValue); throw ArrivalFailure.unavailable },
      verify: { _ in probe.note("verify:" + category.rawValue); return true },
      removal: { _ in probe.note("remove:" + category.rawValue) }, changes: {
        probe.note("subscribe:" + category.rawValue)
        return AsyncThrowingStream { continuation in
          continuation.onTermination = { _ in probe.note("drained:" + category.rawValue) }
          continuation.finish()
        }
      })
  }

  private func session(id: String = "g33-session") -> BackendSessionMeta {
    var session = BackendSessionMeta(id: id, input: .init(cwd: "/g33/project"),
      spawn: .init(provider: "codex", command: "never-executed", args: [], path: "/nonexistent"))
    session.title = "Original work"
    session.profileName = "Scratch seat"
    return session
  }

  private func actor(_ caller: BackendDeckCoreSecurityCaller, _ session: BackendSessionMeta?) throws -> CloudDeleteActor {
    try BackendArrivalB10CallerScope.actor(caller: caller, session: session, deviceID: Self.device,
      deviceName: "Scratch Mac", at: 42, group: "00000000-0000-4000-8000-000000000020")
  }

  func testRealKeyCommitWritesOnlyInsideOriginalApprovedRPC() async throws {
    let directory = try scratch(), (_, _, caller) = try await key(directory)
    let fixture = try await fixture(), output = directory.appendingPathComponent("mutation")
    let original = context(caller)
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(original) { native in
      let rpc = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .act, sentence: "Retry")
      let commit = try authority.arrivalB10Commit(native, rpc: rpc, caller: caller)
      let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "original", rpc: rpc,
        projects: nil, folders: nil, providers: nil, currentGrant: commit)
      try scope.withCurrentGrant {
        try authority.authorizeMutation(rpc)
        try Data("approved".utf8).write(to: output, options: .atomic)
      }
      XCTAssertEqual(try Data(contentsOf: output), Data("approved".utf8))
    }
  }

  func testRevokeAfterApprovalRefusesAtActualScratchWrite() async throws {
    let directory = try scratch(), (keys, id, caller) = try await key(directory)
    let fixture = try await fixture(), output = directory.appendingPathComponent("must-not-exist")
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(caller)) { native in
      let rpc = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .alter, sentence: "Retry")
      let commit = try authority.arrivalB10Commit(native, rpc: rpc, caller: caller)
      _ = try await keys.revoke(id: id)
      XCTAssertThrowsError(try commit.withCurrentGrant { try Data([1]).write(to: output) })
      XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
  }

  func testAllKeyPermissionEditsInvalidateCapturedFinalCommit() async throws {
    // Five expanded cases over the real retained access-key actor.
    for edit in 0..<5 {
      let (keys, id, caller) = try await key(scratch())
      let commit = try XCTUnwrap(caller.arrivalCommit)
      switch edit {
      case 0: _ = try await keys.setLevel(id: id, level: .string("look"))
      case 1: _ = try await keys.setFolders(id: id, folders: .array([.string("/g33/narrow")]))
      case 2: _ = try await keys.setAskFirst(id: id, askFirst: .bool(false))
      case 3: _ = try await keys.setTasks(id: id, on: .bool(true))
      default: _ = try await keys.rename(id: id, name: .string("Changed attribution"))
      }
      var entered = false
      XCTAssertThrowsError(try commit.withCurrentGrant { entered = true })
      XCTAssertFalse(entered)
    }
  }

  func testKeyUsageBookkeepingDoesNotInvalidateCurrentGrant() async throws {
    let (keys, id, caller) = try await key(scratch())
    await keys.noteUsed(id: id, via: "this-mac", app: "Synthetic client")
    try await keys.flush()
    let commit = try XCTUnwrap(caller.arrivalCommit)
    XCTAssertEqual(try commit.withCurrentGrant { "usable" }, "usable")
  }

  func testRevokedKeyRemainsRevokedAfterOwnerReopens() async throws {
    let directory = try scratch(), (keys, id, _) = try await key(directory)
    _ = try await keys.revoke(id: id)
    let reopened = BackendDeckCoreSecurityAccessKeys(directory: directory)
    let caller = await reopened.caller(id: id, nameAtArrival: "Old name")
    XCTAssertTrue(caller.tiers.isEmpty)
    XCTAssertNil(caller.arrivalCommit)
  }

  func testUnreadableKeyFileCannotProduceAuthority() async throws {
    let directory = try scratch()
    try Data("not valid JSON".utf8).write(to: directory.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName))
    let keys = BackendDeckCoreSecurityAccessKeys(directory: directory)
    let caller = await keys.caller(id: "missing", nameAtArrival: "Scratch")
    XCTAssertTrue(caller.tiers.isEmpty)
    XCTAssertNil(caller.arrivalCommit)
    let problem = await keys.loadProblem()
    XCTAssertNotNil(problem)
  }

  func testFailedKeySaveChangesNothingInMemoryEither() async throws {
    let directory = try scratch(), (keys, id, caller) = try await key(directory)
    let file = directory.appendingPathComponent(BackendDeckCoreSecurityAccessKeys.fileName)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    do { _ = try await keys.setLevel(id: id, level: .string("look")); XCTFail("Save should fail") } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    let commit = try XCTUnwrap(caller.arrivalCommit)
    // Since 17 Dec a changed grant is published only after it is stored: he sees the error, and the key stays what the file says.
    XCTAssertNoThrow(try commit.withCurrentGrant {})
    let after = await keys.caller(id: id, nameAtArrival: caller.keyName ?? "")
    XCTAssertEqual(after.tiers, caller.tiers)
  }

  func testOriginalRPCWithoutApprovalCannotCommit() async throws {
    let (_, _, caller) = try await key(scratch()), fixture = try await fixture()
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(caller)) { native in
      let rpc = try await authority.rpc(native)
      let commit = try authority.arrivalB10Commit(native, rpc: rpc, caller: caller)
      XCTAssertThrowsError(try commit.withCurrentGrant { XCTFail("No approval receipt") })
    }
  }

  func testChangedRPCCapabilitiesRefuseInsideCommit() async throws {
    let (_, _, caller) = try await key(scratch()), fixture = try await fixture()
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(caller)) { native in
      let original = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .act, sentence: "Retry")
      let changed = NativeRPCContext(caller: original.caller, ownerID: original.ownerID,
        requestID: original.requestID, origin: original.origin, capabilities: ["forged"])
      let commit = try authority.arrivalB10Commit(native, rpc: changed, caller: caller)
      XCTAssertThrowsError(try commit.withCurrentGrant { XCTFail("Changed RPC") })
    }
  }

  func testCancellationAfterApprovalRefusesFinalCommit() async throws {
    let (_, _, caller) = try await key(scratch()), fixture = try await fixture()
    let cancellation = BackendMCPCancellation()
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(caller, cancellation: cancellation)) { native in
      let rpc = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .act, sentence: "Retry")
      let commit = try authority.arrivalB10Commit(native, rpc: rpc, caller: caller)
      cancellation.cancel()
      XCTAssertThrowsError(try commit.withCurrentGrant { XCTFail("Cancelled write") })
    }
  }

  func testEndedOriginalCallCannotReuseCommit() async throws {
    let (_, _, caller) = try await key(scratch()), fixture = try await fixture()
    let authority = fixture.authority
    let commit = try await fixture.production.joins.contexts.withContext(context(caller)) { native in
      let rpc = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .act, sentence: "Retry")
      return try authority.arrivalB10Commit(native, rpc: rpc, caller: caller)
    }
    XCTAssertThrowsError(try commit.withCurrentGrant { XCTFail("Expired original RPC") })
  }

  func testAccountAndAttachmentCancellationEachRefuseFinalWrite() async throws {
    // Two expanded cases: account retirement and this attachment's retirement.
    for retired in 0..<2 {
      let (_, _, caller) = try await key(scratch())
      let credential = try XCTUnwrap(caller.arrivalCommit)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let scope = scope(commit: .init { operation in
        try account.withMutation { try attachment.withMutation { try credential.withCurrentGrant(operation) } }
      })
      if retired == 0 { account.invalidate() } else { attachment.invalidate() }
      XCTAssertThrowsError(try scope.withCurrentGrant { XCTFail("Retired writer entered") })
    }
  }

  func testMissingSessionOwnerCommitDoesNotUseTicketAsGrant() async throws {
    let fixture = try await fixture()
    let caller = BackendDeckCoreSecurityCaller(kind: .session, tiers: [.read, .act], sessionID: "no-handoff")
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(caller)) { native in
      let rpc = try await authority.rpc(native)
      XCTAssertThrowsError(try authority.arrivalB10Commit(native, rpc: rpc, caller: caller))
    }
  }

  func testLegacyScopePreservesReadsButCannotInventFinalAuthority() throws {
    let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "legacy", rpc: .init(caller: .page, ownerID: "old"),
      projects: ["p"], folders: nil, providers: nil)
    try scope.requireOwner(subject: Self.subject, project: "p")
    XCTAssertThrowsError(try scope.withCurrentGrant { XCTFail("Legacy scope invented authority") })
  }

  func testCommitPreservesOptionalNilAndThrownWriterError() throws {
    let commit = BackendArrivalB10GrantCommit { try $0() }
    let value: String? = try commit.withCurrentGrant { nil }
    XCTAssertNil(value)
    XCTAssertThrowsError(try commit.withCurrentGrant { throw BackendArrivalB7Failure.staleRevision }) { error in
      XCTAssertEqual(error as? BackendArrivalB7Failure, .staleRevision)
    }
  }

  func testMissingKeyHootAndSessionWitnessNeverBecomePerson() {
    // Four expanded cases. Attendance and key/app names do not supply a session.
    for caller in [BackendDeckCoreSecurityCaller(kind: .key, tiers: [.alter], keyID: "k", keyName: "Hoot"),
      .local, .init(kind: .local, tiers: [.alter], sessionID: "missing"),
      .init(kind: .session, tiers: [.alter], sessionID: "missing")] {
      XCTAssertThrowsError(try actor(caller, nil)) { error in
        XCTAssertEqual((error as? NativeRPCError)?.code, "attribution-unavailable")
      }
    }
  }

  func testGenuineBoundHootSessionKeepsAIAttribution() throws {
    let session = session()
    let result = try actor(.init(kind: .local, tiers: [.alter], sessionID: session.id), session)
    XCTAssertEqual(result.by, .ai)
    XCTAssertEqual(result.session, "Original work")
    XCTAssertEqual(result.agent, "Scratch seat")
    XCTAssertEqual(result.group, "00000000-0000-4000-8000-000000000020")
  }

  func testForeignExitedAndMachineSessionWitnessesRefuse() {
    // Three expanded cases, all rejected before an action is attributed.
    var exited = session()
    exited.exitCode = 0
    let live = session()
    for pair in [(BackendDeckCoreSecurityCaller(kind: .session, tiers: [.alter], sessionID: "foreign"), live),
      (.init(kind: .session, tiers: [.alter], sessionID: exited.id), exited),
      (.init(kind: .session, tiers: [.alter], sessionID: live.id, machineID: "other-computer"), live)] {
      XCTAssertThrowsError(try actor(pair.0, pair.1))
    }
  }

  func testEvenKeyWithUnwitnessedSessionFieldCannotBorrowPersonOrSession() {
    let session = session()
    XCTAssertThrowsError(try actor(.init(kind: .key, tiers: [.alter], keyID: "k", sessionID: session.id), session))
  }

  func testProviderClassifierRunsBeforeSelectedOwnerRead() throws {
    let probe = Probe(), scope = scope(providers: ["codex"])
    func read(_ provider: String) throws {
      try scope.requireTool(.init(toolId: provider), subject: Self.subject, project: nil, provider: provider)
      probe.note("read:" + provider)
    }
    try read("codex")
    XCTAssertThrowsError(try read("claude"))
    XCTAssertEqual(probe.events, ["read:codex"])
  }

  func testToolExecutableHintCannotChangeProviderIdentity() {
    let scope = scope(providers: ["codex"])
    XCTAssertThrowsError(try scope.requireTool(.init(toolId: "claude", platformExecutable: "codex"),
      subject: Self.subject, project: nil, provider: "codex"))
  }

  func testUnknownToolCannotClaimKnownProvider() {
    XCTAssertThrowsError(try scope().requireTool(.init(toolId: "unregistered"), subject: Self.subject, project: nil, provider: nil))
    XCTAssertThrowsError(try scope().requireTool(.init(toolId: "unknown", platformExecutable: "codex"),
      subject: Self.subject, project: nil, provider: "codex"))
  }

  func testFolderGrantSelectsOriginalPartitionWithoutProjectPromotion() throws {
    let scope = scope(projects: [], folders: ["/g33/project/sub"], providers: [], roots: ["p": ["/g33/project"]])
    try scope.requireOwner(subject: Self.subject, project: "p", folder: "/g33/project/sub/history")
    XCTAssertThrowsError(try scope.requireOwner(subject: Self.subject, project: "p"))
    XCTAssertThrowsError(try scope.requireOwner(subject: Self.subject, project: "p", folder: "/g33/project/other"))
  }

  func testSiblingPrefixAndForeignProjectCannotBorrowSelectedFolder() {
    let scope = scope(projects: [], folders: ["/g33/project/sub"], providers: [], roots: ["p": ["/g33/project"]])
    XCTAssertThrowsError(try scope.requireOwner(subject: Self.subject, project: "p", folder: "/g33/project/submarine"))
    XCTAssertThrowsError(try scope.requireOwner(subject: Self.subject, project: "other", folder: "/g33/project/sub"))
  }

  func testWholeCoveredProjectCanBeQueriedWithoutFolderWidening() throws {
    let scope = scope(projects: ["p"], folders: ["/g33/project"], providers: [])
    try scope.requireOwner(subject: Self.subject, project: "p")
    XCTAssertThrowsError(try scope.requireOwner(subject: Self.subject, project: "other"))
  }

  func testLogicalKeyRequiresExactIdentityAndOwnerAccountBeforeRead() throws {
    let directory = try scratch(), metadata = directory.appendingPathComponent("owner-metadata.json"), probe = Probe()
    try NativeRPCValue.object([.init("source", .string("actual-owner")), .init("record", .string("original-key")),
      .init("account", .string(Self.subject)), .init("project", .string("p"))]).encodedJSON().write(to: metadata)
    let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "original", rpc: .init(caller: .page, ownerID: "keys"),
      projects: ["p"], folders: nil, providers: nil, currentGrant: nil, logicalKey: { scope, source, record in
        let original = try NativeRPCValue.parseJSON(Data(contentsOf: metadata))
        guard original["source"].string == source, original["record"].string == record,
          let account = original["account"].string, let project = original["project"].string else {
          throw BackendArrivalB7Failure.damagedOwner
        }
        try scope.requireOwner(subject: account, project: project)
        return .init(subject: account, project: project)
      })
    func read(source: String, record: String, account: String, project: String) throws {
      try scope.requireLogicalKey(sourceID: source, recordID: record, subject: account, project: project)
      probe.note("key-value")
    }
    try read(source: "actual-owner", record: "original-key", account: Self.subject, project: "p")
    XCTAssertThrowsError(try read(source: "", record: "original-key", account: Self.subject, project: "p"))
    XCTAssertThrowsError(try read(source: "actual-owner", record: "original-key", account: "other", project: "p"))
    XCTAssertThrowsError(try read(source: "actual-owner", record: "original-key", account: Self.subject, project: "other"))
    XCTAssertThrowsError(try read(source: "actual-owner", record: "other-original", account: Self.subject, project: "p"))
    XCTAssertEqual(probe.events, ["key-value"])
  }

  func testRestrictedProviderProjectionCannotReadAccountLogicalKeys() {
    XCTAssertThrowsError(try scope(providers: ["codex"]).requireLogicalKey(sourceID: "owner", recordID: "key",
      subject: Self.subject, project: nil))
    XCTAssertThrowsError(try scope(projects: ["p"], providers: ["codex"]).requireLogicalKey(sourceID: "owner", recordID: "key",
      subject: Self.subject, project: "p"))
    XCTAssertThrowsError(try scope(projects: ["p"]).requireLogicalKey(sourceID: "unknown-owner", recordID: "key",
      subject: Self.subject, project: "p"))
  }

  func testHistorySelectsScratchOwnerPartitionBeforeEnumeration() async throws {
    let directory = try scratch(), probe = Probe()
    let selectedFile = directory.appendingPathComponent("selected.json")
    try Data("[]".utf8).write(to: selectedFile)
    let legacy = Self.owner(.sessionStart, probe: probe, inventory: { XCTFail("Whole-account owner enumerated"); throw ArrivalFailure.unavailable })
    let partitioned = legacy.withArrivalScope { scope in
      try scope.requireOwner(subject: Self.subject, project: "p")
      probe.note("partition:p")
      return .init(categories: [.sessionStart], inventory: {
        probe.note("selected-file")
        let value = try NativeRPCValue.parseJSON(Data(contentsOf: selectedFile))
        guard value.elements?.isEmpty == true else { throw BackendArrivalB7Failure.damagedOwner }
        return .init(entries: [], coverage: [.init(category: .sessionStart, items: 0, complete: true)])
      }, filesVerified: legacy.filesVerified, mergeRetaining: legacy.mergeRetaining, verify: legacy.verify,
        removal: legacy.removal, changes: legacy.changes)
    }
    let selected = try partitioned.arrivalScoped(scope(projects: ["p"]))
    XCTAssertEqual(probe.events, ["partition:p"])
    let inventory = try await selected.inventory()
    XCTAssertTrue(inventory.entries.isEmpty)
    XCTAssertEqual(inventory.coverage, [.init(category: .sessionStart, items: 0, complete: true)])
    XCTAssertEqual(probe.events, ["partition:p", "selected-file"])
  }

  func testMissingScopedSupplierRefusesBeforeAnyHistoryCallback() {
    let probe = Probe(), source = Self.owner(.taskRun, probe: probe)
    XCTAssertThrowsError(try source.arrivalScoped(scope(projects: ["p"])))
    XCTAssertTrue(probe.events.isEmpty)
  }

  func testUnrestrictedLegacyHistoryKeepsActualInventoryCallback() async throws {
    let probe = Probe(), selected = try Self.owner(.taskRun, probe: probe).arrivalScoped(scope())
    let inventory = try await selected.inventory()
    XCTAssertEqual(inventory.coverage, [.init(category: .taskRun, items: 0, complete: true)])
    XCTAssertEqual(probe.events, ["inventory:taskRun"])
  }

  func testCategorySubstitutionRefusesBeforeInventory() {
    let probe = Probe(), source = Self.owner(.taskRun, probe: probe).withArrivalScope { _ in
      Self.owner(.scrape, probe: probe)
    }
    XCTAssertThrowsError(try source.arrivalScoped(scope(projects: ["p"])))
    XCTAssertTrue(probe.events.isEmpty)
  }

  func testAllHistoryPartitionsResolveBeforeFirstRowsOrCounts() throws {
    let probe = Probe()
    let sources = BackendArrivalHistory.Category.allCases.map { category in
      Self.owner(category, probe: probe).withArrivalScope { _ in
        probe.note("select:" + category.rawValue)
        if category == .routineReport { throw BackendArrivalB7Failure.unavailable("scratch-partition") }
        return Self.owner(category, probe: probe)
      }
    }
    let slices = try BackendArrivalB7HistorySlices(owners: sources)
    XCTAssertThrowsError(try slices.arrivalScoped(scope(projects: ["p"])))
    XCTAssertFalse(probe.events.isEmpty)
    XCTAssertTrue(probe.events.allSatisfy { $0.hasPrefix("select:") })
  }

  func testFailedIncompleteAndTrueZeroScopedHistoryStayDistinct() async throws {
    // Three expanded owner outcomes. No failure is converted to successful empty.
    for outcome in 0..<3 {
      let probe = Probe()
      let sources = BackendArrivalHistory.Category.allCases.map { category in
        Self.owner(category, probe: probe).withArrivalScope { _ in
          Self.owner(category, probe: probe, inventory: {
            if category == .taskRun, outcome == 0 { throw BackendArrivalB7Failure.damagedOwner }
            return .init(entries: [], coverage: [.init(category: category, items: 0,
              complete: category != .taskRun || outcome == 2)])
          })
        }
      }
      let selected = try BackendArrivalB7HistorySlices(owners: sources).arrivalScoped(scope(projects: ["p"]))
      do {
        let inventory = try await selected.inventory()
        XCTAssertEqual(outcome, 2)
        XCTAssertEqual(inventory.coverage.count, BackendArrivalHistory.Category.allCases.count)
      } catch { XCTAssertNotEqual(outcome, 2) }
    }
  }

  func testHistorySupplierFailureNeverFallsBackToAccountOwner() {
    let probe = Probe(), source = Self.owner(.scrape, probe: probe).withArrivalScope { _ in throw BackendArrivalB7Failure.retired }
    XCTAssertThrowsError(try source.arrivalScoped(scope(projects: ["p"])))
    XCTAssertTrue(probe.events.isEmpty)
  }

  func testScopedHistoryFilesUseSelectedOwnerNotOriginalCallbacks() async throws {
    let probe = Probe(), selectedProbe = Probe()
    let selected = try Self.owner(.taskRun, probe: probe).withArrivalScope { _ in
      Self.owner(.taskRun, probe: selectedProbe)
    }.arrivalScoped(scope(projects: ["p"]))
    let row = BackendArrivalHistory.Record(category: .taskRun, id: "run", projectId: "p", value: CloudValue(.object([])))
    let verified = try await selected.filesVerified(row)
    XCTAssertTrue(verified)
    XCTAssertEqual(selectedProbe.events, ["files:taskRun"])
    XCTAssertTrue(probe.events.isEmpty)
  }

  func testScopedHistorySubscriptionTerminatesOnlySelectedStream() async throws {
    let original = Probe(), selected = Probe()
    let source = try Self.owner(.dashboard, probe: original).withArrivalScope { _ in
      Self.owner(.dashboard, probe: selected)
    }.arrivalScoped(scope(projects: ["p"]))
    let stream = try await source.changes()
    for try await _ in stream { XCTFail("No change was emitted") }
    XCTAssertEqual(selected.events, ["subscribe:dashboard", "drained:dashboard"])
    XCTAssertTrue(original.events.isEmpty)
  }

  func testEmptyScopeIdentityRefusesBeforeSupplierOrStage() {
    let probe = Probe(), source = Self.owner(.sessionStart, probe: probe).withArrivalScope { _ in
      probe.note("opened-stage")
      return Self.owner(.sessionStart, probe: probe)
    }
    let empty = BackendArrivalB10Scope(subject: "", revision: "", rpc: .init(caller: .page, ownerID: "invalid"),
      projects: [], folders: [], providers: [])
    XCTAssertThrowsError(try source.arrivalScoped(empty))
    XCTAssertTrue(probe.events.isEmpty)
  }

  func testQ1RestrictedTotalsRefuseBeforeTransport() async throws {
    // Three expanded kinds of restriction; no scoped service bridge exists.
    for selected in [scope(projects: ["p"]), scope(folders: ["/g33/project"]), scope(providers: ["codex"])] {
      let probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
      let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, path in path },
        session: { _, _ in .null }, runnableProject: { _, path in path }, rpc: { _ in selected.rpc },
        authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
      let definitions = try owner.tools(access: access, requireUnrestricted: { _ in try selected.requireUnrestricted() },
        perform: { _, _ in XCTFail("Restricted action") }, callerScope: { _, _ in selected },
        discoveryRead: { _, _ in XCTFail("Unexpected discovery"); throw ArrivalFailure.unavailable })
      let tool = try XCTUnwrap(definitions.first { $0.id == "cloud.arrival.status" })
      let call = BackendMCPCallContext(sessionID: "", machineID: "", projectRoot: nil, attended: false,
        allowedTools: [tool.id], allowedTiers: [.read], cancellation: .init())
      do { _ = try await tool.handler(call, .object([])); XCTFail("Restricted totals") }
      catch { XCTAssertEqual((error as? NativeRPCError)?.code, "scope-unavailable") }
      XCTAssertEqual(probe.counts().0, 0)
      await owner.stopAndDrain()
    }
  }

  func testDisabledFreeAndAbsentOwnerScopeStayInert() async throws {
    // Three expanded admission cases; NoHTTP fixture refuses every transport call.
    for flags in [(false, true, true), (true, false, true), (true, true, false)] {
      let fixture = try await fixture(enabled: flags.0, entitled: flags.1, owners: flags.2)
      do {
        _ = try await NativeArrivalB10Bindings.callerScope(fixture.context, call: context(.local).native, arguments: .object([]))
        XCTFail("Inactive scope")
      } catch { XCTAssertTrue(error is ArrivalFailure) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.context.shared.directory.path))
    }
  }

  func testLegacyAndRestrictedScopesHaveNoAIBinRoute() throws {
    let probe = Probe()
    let source = Self.owner(.sessionStart, probe: probe)
    XCTAssertThrowsError(try source.arrivalScoped(scope(providers: [])))
    XCTAssertTrue(probe.events.isEmpty)
    let old = scope()
    XCTAssertThrowsError(try old.withCurrentGrant { XCTFail("Manual/Bin authority invented") })
  }

  func testScopedHistoryWrongOriginalAndReceiptNeverVerifySuccess() async throws {
    // Three expanded receipt boundaries, using the real history placement adapter.
    for mismatch in 0..<3 {
      let probe = Probe()
      let legacy = Self.owner(.sessionStart, probe: probe)
      let selected = try legacy.withArrivalScope { scope in
        try scope.requireOwner(subject: Self.subject, project: "p")
        return .init(categories: [.sessionStart], inventory: legacy.inventory,
          filesVerified: legacy.filesVerified, mergeRetaining: { restoration in
            XCTAssertFalse(restoration.running)
            XCTAssertFalse(restoration.enqueue)
            let entry = restoration.entry
            return .init(recordId: mismatch == 0 ? "other-original" : entry.recordId,
              versionId: mismatch == 1 ? UUID().uuidString.lowercased() : entry.versionId,
              rawSha256: mismatch == 2 ? String(repeating: "0", count: 64) : entry.rawSha256,
              normalizedSha256: entry.normalizedSha256)
          }, verify: { _ in probe.note("should-not-verify"); return true },
          removal: legacy.removal, changes: legacy.changes)
      }.arrivalScoped(scope(projects: ["p"]))
      let history = BackendArrivalHistory(ports: .init(inventory: selected.inventory, authorize: {},
        disposition: { _ in .required }, isPublished: { _ in true }, filesVerified: selected.filesVerified,
        mergeRetaining: selected.mergeRetaining, verify: selected.verify, removal: selected.removal))
      let row = BackendArrivalHistory.Record(category: .sessionStart, id: "original-event", projectId: "p",
        value: CloudValue(.object([.init("name", .string("Original event"))])))
      let entry = try BackendArrivalHistory.entry(row, revision: .init(id: UUID().uuidString.lowercased(),
        parents: [], deviceId: Self.device, modifiedAt: 42, keyEpoch: 1))
      do { _ = try await history.place(entry); XCTFail("Wrong receipt admitted") }
      catch { XCTAssertEqual(error as? ArrivalBrowserHistoryFailure, .verificationFailed) }
      XCTAssertFalse(probe.events.contains("should-not-verify"))
    }
  }

  func testScopedHistoryCategoryCannotMislabelOriginalInventory() async throws {
    let probe = Probe()
    let entry = try BackendArrivalHistory.entry(.init(category: .scrape, id: "scrape-original", projectId: "p",
      value: CloudValue(.object([]))), revision: .init(id: UUID().uuidString.lowercased(), parents: [],
        deviceId: Self.device, modifiedAt: 42, keyEpoch: 1))
    let owners = BackendArrivalHistory.Category.allCases.map { category in
      Self.owner(category, probe: probe).withArrivalScope { _ in
        Self.owner(category, probe: probe, inventory: {
          .init(entries: category == .taskRun ? [entry] : [],
            coverage: [.init(category: category, items: category == .taskRun ? 1 : 0, complete: true)])
        })
      }
    }
    let selected = try BackendArrivalB7HistorySlices(owners: owners).arrivalScoped(scope(projects: ["p"]))
    do { _ = try await selected.inventory(); XCTFail("Original was routed to another category") }
    catch { XCTAssertEqual(error as? ArrivalBrowserHistoryFailure, .invalidRecord) }
  }

  func testHistoryScopeChangeRefusesWithoutReplacingOriginalCallbacks() throws {
    let probe = Probe(), source = Self.owner(.deployRun, probe: probe).withArrivalScope { scope in
      try scope.requireOwner(subject: Self.subject, project: "p")
      return Self.owner(.deployRun, probe: probe)
    }
    XCTAssertThrowsError(try source.arrivalScoped(scope(projects: ["other"])))
    XCTAssertTrue(probe.events.isEmpty)
    let selected = try source.arrivalScoped(scope(projects: ["p"]))
    XCTAssertEqual(selected.categories, [.deployRun])
  }


  func testInternetWithdrawalFencesNetworkKeyBeforeDoorNotification() async throws {
    let directory = try scratch(), (keys, id, _) = try await key(directory)
    _ = try await keys.setInternet(.bool(true))
    let network = await keys.caller(id: id, nameAtArrival: "Scratch app", via: "internet")
    let local = await keys.caller(id: id, nameAtArrival: "Scratch app", via: "this-mac")
    let networkCommit = try XCTUnwrap(network.arrivalCommit), localCommit = try XCTUnwrap(local.arrivalCommit)
    _ = try await keys.setInternet(.bool(false))
    XCTAssertThrowsError(try networkCommit.withCurrentGrant { XCTFail("Internet authority withdrawn") })
    XCTAssertEqual(try localCommit.withCurrentGrant { 7 }, 7)
    let unknown = await keys.caller(id: id, nameAtArrival: "Scratch app", via: "untrusted")
    XCTAssertTrue(unknown.tiers.isEmpty)
    XCTAssertNil(unknown.arrivalCommit)
  }

  func testDifferentKeyCannotBorrowOriginalRPCTicket() async throws {
    let directory = try scratch(), (_, _, first) = try await key(directory)
    let (_, _, other) = try await key(scratch()), fixture = try await fixture()
    let authority = fixture.authority
    try await fixture.production.joins.contexts.withContext(context(first)) { native in
      let rpc = try await authority.rpc(native)
      try await authority.authorize(native, tool: "cloud.arrival.retry", arguments: .object([]), tier: .act, sentence: "Retry")
      let commit = try authority.arrivalB10Commit(native, rpc: rpc, caller: other)
      XCTAssertThrowsError(try commit.withCurrentGrant { XCTFail("Foreign key borrowed receipt") })
    }
  }

  func testUnavailableCommitCallbackCannotAcknowledgeAWrite() {
    let scope = scope(commit: .init { _ in })
    XCTAssertThrowsError(try scope.withCurrentGrant { XCTFail("Absent owner callback") })
  }

}
