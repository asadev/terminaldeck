import CryptoKit
import Darwin
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("ArrivalG61Tests", .serialized, .timeLimit(.minutes(1)))
struct ArrivalG61Tests {
  private typealias C = BackendArrivalCode

  @Test func captureIsInertUntilAttachment() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = C(ports: rig.ports(), grant: rig.grant)
    await #expect(throws: BackendArrivalCodeFailure.detached) { try await code.captureChanged(rig.source()) }
    #expect(await rig.probe.events.isEmpty)
    #expect(rig.sink.count == 0)
  }

  @Test func activeOwnerCommitsAndIndependentlyReadsBackScratchBytes() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = try await rig.attach()
    try await code.captureChanged(rig.source())
    await rig.probe.wait("published")
    #expect(rig.sink.count == 1)
    #expect(try Data(contentsOf: rig.directory.appendingPathComponent("accepted")) == Data("accepted-original".utf8))
    #expect(await rig.probe.count("legacy-capture") == 1)
    await code.stop()
  }

  @Test func taskLocalSelectionSurvivesWindowCaptureAndWriter() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach()
    try await BackendArrivalSourceBatch.$retryScope.withValue(scope) { try await code.captureChanged(rig.source()) }
    await rig.probe.wait("published")
    let observed = await rig.probe.scopes
    #expect(observed.count >= 4)
    for value in observed { try scope.requireSame(try #require(value)) }
    #expect(await rig.probe.count("legacy-capture") == 0)
    #expect(await rig.probe.count("progress") == 0)
    #expect(try await code.status(scope: scope).first?.key == rig.key)
    await code.stop()
    #expect(BackendArrivalSourceBatch.retryScope == nil)
  }

  @Test func twoCallersForOneRepositoryRemainTwoQueueItems() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let gate = Gate()
    let first = rig.scope()
    let second = rig.scope(request: UUID(), providers: ["other-provider"])
    rig.grant.allow(first)
    rig.grant.allow(second)
    let code = try await rig.attach(window: gate)
    try await code.captureChanged(rig.source(scope: first))
    try await code.captureChanged(rig.source(scope: second))
    await gate.entered()
    await gate.open()
    await rig.probe.wait("published", count: 2)
    #expect(await rig.probe.count("scoped-capture") == 2)
    let scopes = await rig.probe.scopes.compactMap { $0 }
    #expect(Set(scopes.map { $0.rpc.requestID }) == [first.rpc.requestID, second.rpc.requestID])
    #expect(rig.sink.count == 2)
    await code.stop()
  }

  @Test func sameCallerCoalescesOnlyTheSameCompleteSelection() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let gate = Gate()
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(window: gate)
    try await code.captureChanged(rig.source(scope: scope))
    try await code.captureChanged(rig.source(scope: scope))
    await gate.entered()
    await gate.open()
    await rig.probe.wait("published")
    #expect(await rig.probe.count("scoped-capture") == 1)
    await code.stop()
  }

  @Test func explicitAndInheritedSelectionsCannotDisagree() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let first = rig.scope()
    let changed = rig.scope(request: first.rpc.requestID, folders: [rig.directory.path + "/other"])
    rig.grant.allow(first)
    let code = try await rig.attach()
    await #expect(throws: NativeRPCError.self) {
      try await BackendArrivalSourceBatch.$retryScope.withValue(first) {
        try await code.captureChanged(rig.source(scope: changed))
      }
    }
    #expect(await rig.probe.count("unlock") == 0)
    await code.stop()
  }

  @Test(arguments: ["revision", "project", "folder", "provider", "rpc", "owner", "origin", "capability"])
  func changedOriginalRefusesBeforeAnyOwnerRead(_ field: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let original = rig.scope()
    rig.grant.allow(original)
    let changed = rig.changed(original, field: field)
    let code = try await rig.attach()
    await #expect(throws: (any Error).self) { try await code.captureChanged(rig.source(scope: changed)) }
    #expect(await rig.probe.events.isEmpty)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func revokedAfterWindowNeverCallsOwnerOrAccountCapture() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let gate = Gate()
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(window: gate)
    try await code.captureChanged(rig.source(scope: scope))
    await gate.entered()
    rig.grant.revoke(scope)
    await gate.open()
    await rig.probe.wait("window-finished")
    // A queued worker may still unwind; drained stop is the assertion boundary.
    await code.stop()
    #expect(await rig.probe.count("scoped-capture") == 0)
    #expect(await rig.probe.count("legacy-capture") == 0)
    #expect(rig.sink.count == 0)
  }

  @Test func exactScopeReachesCommonRetryCallbackWithoutAnotherSender() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(failCapture: true)
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("capture-failed")
    try await code.retry(rig.key, scope: scope)
    let retried = try #require(await rig.probe.retries.first)
    try scope.requireSame(retried)
    #expect(await rig.probe.count("scoped-capture") == 1)
    #expect(await rig.probe.count("legacy-capture") == 0)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func unboundCommonRetryThrowsRatherThanAcknowledgingNothing() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(failCapture: true, bindRetry: false)
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("capture-failed")
    await #expect(throws: BackendArrivalCodeFailure.unavailable) { try await code.retry(rig.key, scope: scope) }
    #expect(await rig.probe.retries.isEmpty)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func legacyRetryKeepsFailedScopedRequestInsteadOfWidening() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(failCapture: true)
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("capture-failed")
    await rig.waitForState(code, .waiting)
    try await code.retry(rig.key)
    await rig.probe.wait("capture-failed", count: 2)
    #expect(await rig.probe.count("legacy-capture") == 0)
    for value in await rig.probe.scopes { try scope.requireSame(try #require(value)) }
    await code.stop()
  }

  @Test func revokedFailedRequestCannotTurnIntoAccountWideRetry() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(failCapture: true)
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("capture-failed")
    await rig.waitForState(code, .waiting)
    rig.grant.revoke(scope)
    await #expect(throws: (any Error).self) { try await code.retry(rig.key) }
    #expect(await rig.probe.count("legacy-capture") == 0)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func missingScopedWriterRefusesBeforeUnlockOrSourceRead() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = C(ports: rig.ports(bindScoped: false), grant: rig.grant)
    try await code.attach(account: rig.account, events: AsyncStream { $0.finish() })
    await #expect(throws: BackendArrivalCodeFailure.unavailable) { try await code.captureChanged(rig.source(scope: scope)) }
    #expect(await rig.probe.events.isEmpty)
    await code.stop()
  }

  @Test(arguments: ["account", "attachment", "grant", "mark", "original"])
  func finalScratchWriterRechecksAllAuthorityAfterSuspension(_ change: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let gate = Gate()
    let code = try await rig.attach(publish: gate)
    try await code.captureChanged(rig.source(scope: scope))
    await gate.entered()
    switch change {
    case "account": rig.sink.account.invalidate()
    case "attachment": rig.sink.attachment.invalidate()
    case "grant": rig.grant.revoke(scope)
    case "mark": rig.sink.exclude()
    case "original": rig.sink.changeOriginal()
    default: Issue.record("Unknown test variant")
    }
    await gate.open()
    await rig.probe.wait("publish-refused")
    await code.stop()
    #expect(rig.sink.count == 0)
    #expect(!FileManager.default.fileExists(atPath: rig.directory.appendingPathComponent("accepted").path))
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice])
  func localChoicesPreventEveryScopedCapture(_ choice: ArrivalLocalDisposition) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach(choice: choice)
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("scoped-disposition")
    await code.stop()
    #expect(await rig.probe.count("scoped-capture") == 0)
    #expect(rig.sink.count == 0)
  }

  @Test func publicConstructionRejectsUnwitnessedScope() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = C(ports: rig.ports())
    try await code.attach(account: rig.account, events: AsyncStream { $0.finish() })
    await #expect(throws: (any Error).self) { try await code.captureChanged(rig.source(scope: rig.scope())) }
    #expect(await rig.probe.events.isEmpty)
    await code.stop()
  }

  @Test func scopedRestoreKeepsOriginalRPCAndVerifiedReadyMaterial() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let code = try await rig.attach()
    let ready = try rig.ready(scope: scope)
    try await code.restoreReady(ready)
    await rig.probe.wait("restored")
    #expect(await rig.probe.readyCaptures == [ready.capture])
    for observed in await rig.probe.scopes { try scope.requireSame(try #require(observed)) }
    #expect(await rig.probe.count("legacy-restore") == 0)
    await code.stop()
  }

  @Test(arguments: ["account", "root", "origin", "generation", "unstable"])
  func wrongReadyAuthorityNeverReachesPlacement(_ variant: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = try await rig.attach()
    await #expect(throws: BackendArrivalCodeFailure.invalidSnapshot) { try await code.restoreReady(rig.ready(invalid: variant)) }
    #expect(await rig.probe.count("legacy-restore") == 0)
    #expect(await rig.probe.count("scoped-restore") == 0)
    await code.stop()
  }

  @Test func oldAttachmentCannotPublishIntoNewAttachment() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let gate = Gate()
    let code = try await rig.attach(publish: gate)
    try await code.captureChanged(rig.source())
    await gate.entered()
    await code.signOut()
    try await code.attach(account: .init(subject: "other-account", deviceId: rig.account.deviceId, deviceName: "Other"),
      events: AsyncStream { $0.finish() })
    await gate.open()
    await rig.probe.wait("publish-refused")
    #expect(await code.status().isEmpty)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func drainedStopWaitsForOwnedCallbackAndTerminatesExactlyOneSubscription() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let gate = Gate()
    let (events, continuation) = AsyncStream<C.Event>.makeStream()
    continuation.onTermination = { _ in Task { await rig.probe.record("subscription-ended") } }
    let code = C(ports: rig.ports(publish: gate), grant: rig.grant)
    try await code.attach(account: rig.account, events: events)
    try await code.captureChanged(rig.source())
    await gate.entered()
    let stopped = Task { await code.stop(); await rig.probe.record("drained") }
    await rig.probe.wait("subscription-ended")
    #expect(await rig.probe.count("drained") == 0)
    await gate.open()
    await stopped.value
    #expect(await rig.probe.count("drained") == 1)
    #expect(await rig.probe.count("subscription-ended") == 1)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test func malformedCaptureDoesNotBecomeAnAvailableEmptyRepository() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = try await rig.attach(malformed: true)
    try await code.captureChanged(rig.source())
    await rig.probe.wait("legacy-capture")
    await rig.waitForState(code, .waiting)
    #expect(rig.sink.count == 0)
    #expect(await code.status().first?.publication == nil)
    await code.stop()
  }

  @Test func genuineZeroRepositoryCutRemainsAnExplicitOwnerResult() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let code = try await rig.attach()
    // No source event is a true idle queue, not a fabricated complete capture.
    #expect(await code.status().isEmpty)
    #expect(await rig.probe.events.isEmpty)
    #expect(rig.sink.count == 0)
    await code.stop()
  }

  @Test(arguments: ["version", "parent", "author", "stamp", "hash", "length", "path", "slices", "published"])
  func authenticOriginalMetadataCannotBeReplacedByCaptureFacts(_ variant: String) throws {
    let pair = try memberFixture()
    let e = pair.entry
    let changed = ArrivalEntry(kind: e.kind, recordId: e.recordId, projectId: e.projectId, rootId: e.rootId,
      versionId: variant == "version" ? UUID().uuidString : e.versionId,
      parents: variant == "parent" ? [UUID().uuidString] : e.parents,
      originDeviceId: variant == "author" ? UUID().uuidString : e.originDeviceId,
      modifiedAt: variant == "stamp" ? e.modifiedAt + 1 : e.modifiedAt,
      storageClass: e.storageClass, keyEpoch: e.keyEpoch, platforms: e.platforms,
      path: variant == "path" ? try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["other"]) : e.path,
      payloadType: e.payloadType, payload: e.payload,
      rawBytes: variant == "length" ? try ArrivalCounter(1) : e.rawBytes,
      rawSha256: variant == "hash" ? String(repeating: "b", count: 64) : e.rawSha256,
      slices: variant == "slices" ? [try syntheticSlice()] : e.slices)
    let original = BackendArrivalProjects.Version(id: pair.original.id, parents: pair.original.parents,
      deviceId: pair.original.deviceId, modifiedAt: pair.original.modifiedAt,
      published: variant == "published" ? changedEntry(e, payload: .init(.object([.init("changed", .bool(true))]))) : nil)
    #expect(throws: BackendArrivalCodeFailure.invalidSnapshot) {
      try C.RetainedRouting.validate(changed, original: original, file: pair.file, fact: pair.fact, project: "project", root: "root")
    }
  }

  @Test func importedOriginalKeepsItsParentsAuthorStampAndVersion() throws {
    let pair = try memberFixture()
    try C.RetainedRouting.validate(pair.entry, original: pair.original, file: pair.file, fact: pair.fact, project: "project", root: "root")
    let published = BackendArrivalProjects.Version(id: pair.original.id, parents: pair.original.parents,
      deviceId: pair.original.deviceId, modifiedAt: pair.original.modifiedAt, published: pair.entry)
    try C.RetainedRouting.validate(pair.entry, original: published, file: pair.file, fact: pair.fact, project: "project", root: "root")
    #expect(pair.entry.versionId != pair.entry.rawSha256)
  }

  @Test func toolCatalogueContainsNoBinOrHistoryCapability() throws {
    let access = BackendDeckToolsAppAccess(caller: { _ in throw BackendArrivalCodeFailure.unavailable },
      knownFolder: { _, _ in throw BackendArrivalCodeFailure.unavailable }, session: { _, _ in .null },
      runnableProject: { _, _ in throw BackendArrivalCodeFailure.unavailable }, rpc: { _ in throw BackendArrivalCodeFailure.unavailable },
      authorize: { _, _, _, _, _, _ in throw BackendArrivalCodeFailure.unavailable }, record: { _, _, _, _ in })
    let tools = try BackendArrivalCodeTools.definitions(access: access)
    #expect(Set(tools.map(\.id)) == BackendArrivalCodeTools.allIDs)
    #expect(tools.allSatisfy { !$0.id.contains("bin") && !$0.id.contains("history") && !$0.id.contains("version") })
  }

  @Test(arguments: ["revision", "project", "folder", "provider", "rpc", "owner", "origin", "capability"])
  func approvalCannotSubstituteOriginalScopeEvenWhenRepositoryKeysMatch(_ field: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let original = rig.scope()
    let changed = rig.changed(original, field: field)
    let current = Mutex(original)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) },
      knownFolder: { _, path in path }, session: { _, _ in .null }, runnableProject: { _, name in name },
      rpc: { _ in original.rpc }, authorize: { _, _, _, _, _, _ in current.withLock { $0 = changed } },
      record: { _, _, _, _ in await rig.probe.record("audit") })
    let ports = BackendArrivalCodeTools.Ports(scope: { _, _ in
      .init(account: rig.account.subject, keys: [rig.key], revision: "same-repository-selection",
        original: current.withLock { $0 })
    }, read: { _, _ in [] }, action: { _, _, _ in await rig.probe.record("tool-action") })
    let definition = try #require(BackendArrivalCodeTools.definitions(access: access, ports: ports)
      .first { $0.id == "cloud.arrival.code.retry" })
    let call = BackendMCPCallContext(sessionID: "fixture", machineID: "fixture", projectRoot: rig.directory.path,
      attended: true, allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: .init())
    await #expect(throws: NativeRPCError.self) {
      _ = try await definition.handler(call, .object([.init("repository", .string("Fixture"))]))
    }
    #expect(await rig.probe.count("tool-action") == 0)
    #expect(await rig.probe.count("audit") == 0)
  }

  @Test(arguments: ["worktree", "common-directory", "project", "provider"])
  func nativeSelectionRejectsOutsideOwnerBeforeRepositoryIO(_ outside: String) throws {
    let rig = try Rig()
    defer { rig.remove() }
    let allowed = rig.directory.appendingPathComponent("allowed")
    let other = rig.directory.appendingPathComponent("other")
    let scope = rig.scope(folders: [allowed.path], providers: outside == "provider" ? ["fixture-provider"] : [])
    let source = C.Source(key: outside == "project" ? .init(projectId: "other-project", rootId: "root", repoId: "repository") : rig.key,
      discovery: .init(commonGitDirectory: (outside == "common-directory" ? other : allowed).appendingPathComponent(".git"),
        worktrees: outside == "worktree" ? [allowed, other] : [allowed]))
    #expect(throws: NativeRPCError.self) {
      try BackendArrivalW2Code.Runtime.require(scope, account: rig.account.subject, repository: source)
    }
  }

  @Test func nativeSelectionAcceptsExactlyCoveredRepositoryAndLinkedWorktrees() throws {
    let rig = try Rig()
    defer { rig.remove() }
    try BackendArrivalW2Code.Runtime.require(rig.scope(providers: []), account: rig.account.subject,
      repository: .init(key: rig.key, discovery: .init(commonGitDirectory: rig.directory.appendingPathComponent("repo/.git"),
        worktrees: [rig.directory.appendingPathComponent("repo"), rig.directory.appendingPathComponent("linked")])))
  }

  @Test(arguments: ["none", "grant", "account", "attachment", "coordinator"])
  func nativeFinalWriterKeepsOriginalAuthorityOutsideTaskLocals(_ change: String) async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope()
    rig.grant.allow(scope)
    let gate = Gate()
    let code = try await rig.attach(publish: gate, nativeWriter: true)
    try await code.captureChanged(rig.source(scope: scope))
    await gate.entered()
    switch change {
    case "grant": rig.grant.revoke(scope)
    case "account": rig.sink.account.invalidate()
    case "attachment": rig.sink.attachment.invalidate()
    case "coordinator": await code.signOut()
    default: break
    }
    await gate.open()
    await rig.probe.wait(change == "none" ? "published" : "publish-refused")
    await code.stop()
    #expect(rig.sink.count == (change == "none" ? 1 : 0))
    if change == "none" {
      #expect(try Data(contentsOf: rig.directory.appendingPathComponent("accepted")) == Data("accepted-original".utf8))
    }
  }

  @Test func nativePortsBindScopedCallbacksAndNeverFallBackForUnknownRepository() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope(providers: [], witnessed: true)
    rig.grant.allow(scope)
    let code = try await rig.attach()
    try await code.captureChanged(rig.source(scope: scope))
    await rig.probe.wait("published")
    let authority = try #require(await rig.probe.authorities.first)
    let runtime = rig.nativeRuntime()
    let ports = await runtime.nativePorts()
    let scoped = try #require(ports.scoped)
    try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
      await #expect(throws: BackendArrivalCodeFailure.unavailable) {
        _ = try await scoped.parents(rig.account, rig.source(scope: scope), authority)
      }
      await #expect(throws: BackendArrivalCodeFailure.unavailable) {
        _ = try await scoped.disposition(rig.account, rig.key, authority)
      }
      await #expect(throws: BackendArrivalCodeFailure.unavailable) {
        _ = try await scoped.capture(rig.account, rig.source(scope: scope), UUID().uuidString, [], authority)
      }
      await #expect(throws: BackendArrivalCodeFailure.unavailable) {
        _ = try await scoped.publish(rig.account, rig.capture(rig.source(), snapshot: UUID().uuidString, parents: []), authority)
      }
      await #expect(throws: BackendArrivalCodeFailure.unavailable) {
        _ = try await scoped.restore(rig.account, rig.ready(scope: scope), authority)
      }
    }
    #expect(await rig.probe.count("native-inventory") == 0)
    #expect(await rig.probe.count("native-disposition") == 0)
    #expect(await rig.probe.count("native-writer") == 0)
    await runtime.stop()
    await code.stop()
  }

  @Test func nativeScopedSnapshotDoesNotOpenAccountInventory() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let runtime = rig.nativeRuntime()
    try await runtime.start()
    let inventoryReads = await rig.probe.count("native-inventory")
    let scope = rig.scope(providers: [], witnessed: true)
    rig.grant.allow(scope)
    let snapshot = try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
      try await runtime.snapshot(projectId: rig.key.projectId, kind: "code")
    }
    #expect(snapshot.scanComplete)
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    #expect(entries.isEmpty)
    #expect(await rig.probe.count("native-inventory") == inventoryReads)
    // The nil-scope path still asks the same account inventory as before.
    _ = try await runtime.snapshot(projectId: rig.key.projectId, kind: "code")
    #expect(await rig.probe.count("native-inventory") == inventoryReads + 1)
    rig.grant.revoke(scope)
    await #expect(throws: (any Error).self) {
      _ = try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
        try await runtime.snapshot(projectId: rig.key.projectId, kind: "code")
      }
    }
    #expect(await rig.probe.count("native-inventory") == inventoryReads + 1)
    await runtime.stop()
  }

  @Test func nativeRetryBindingRoutesExactOriginalIntoCommonEngineQueue() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope(providers: [], witnessed: true)
    rig.grant.allow(scope)
    let engine = try rig.engine()
    let gate = Gate()
    let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { nil }, capture: { _ in [] },
      pack: { entries, _ in entries }, publish: { _ in await rig.probe.record("legacy-batch-publish") }),
      scoped: .init(check: { value in
        try value.withCurrentGrant {}
        await rig.probe.retry(value)
      }, known: { _ in [] }, pack: { entries, _, _ in entries }, publish: { _, _ in }),
      sleep: { _ in await gate.pause() })
    try await engine.bindSourceBatch(batch)
    try rig.makeRepository()
    let runtime = rig.nativeRuntime(engine: engine, original: scope, hasRepository: true, window: gate)
    try await runtime.start()
    let native = await runtime.nativePorts()
    let route = try #require(native.scopedRetry)
    // The route is the one installed by W2, rather than a test-supplied retry closure.
    try await route(scope)
    let queued = try #require(await rig.probe.retries.first)
    try scope.requireSame(queued)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) },
      knownFolder: { _, path in path }, session: { _, _ in .null }, runnableProject: { _, name in name },
      rpc: { _ in scope.rpc }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let call = BackendMCPCallContext(sessionID: "fixture", machineID: "fixture", projectRoot: rig.directory.path,
      attended: true, allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: .init())
    let tools = runtime.toolPorts(access: access)
    let selection = try await tools.scope(call, .object([]))
    #expect(selection.keys == [rig.key])
    try scope.requireSame(try #require(selection.original))
    try await tools.action(call, selection, .retry)
    #expect(await rig.probe.retries.count == 2)
    for value in await rig.probe.retries { try scope.requireSame(value) }
    let inventoryReads = await rig.probe.count("native-inventory")
    rig.grant.revoke(scope)
    await #expect(throws: (any Error).self) { try await route(scope) }
    #expect(await rig.probe.count("native-inventory") == inventoryReads)
    #expect(await rig.probe.count("legacy-batch-publish") == 0)
    await gate.open()
    await batch.stop()
    await runtime.stop()
    await engine.stop()
  }

  @Test func unrestrictedToolRetryKeepsExistingReplayWithoutScopedBatch() async throws {
    let rig = try Rig()
    defer { rig.remove() }
    let scope = rig.scope(witnessed: true, unrestricted: true)
    rig.grant.allow(scope)
    try rig.makeRepository()
    let gate = Gate()
    let runtime = rig.nativeRuntime(original: scope, hasRepository: true, window: gate)
    try await runtime.start()
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) },
      knownFolder: { _, path in path }, session: { _, _ in .null }, runnableProject: { _, name in name },
      rpc: { _ in scope.rpc }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let call = BackendMCPCallContext(sessionID: "fixture", machineID: "fixture", projectRoot: rig.directory.path,
      attended: true, allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: .init())
    let tools = runtime.toolPorts(access: access)
    let selection = try await tools.scope(call, .object([]))
    #expect(selection.keys == [rig.key])
    try await tools.action(call, selection, .retry)
    #expect(await rig.probe.retries.isEmpty)
    await gate.open()
    await runtime.stop()
  }

  private struct MemberFixture {
    let entry: ArrivalEntry
    let file: ArrivalGitCaptureFile
    let fact: CloudArrivalRepositoryFacts.WorkingFile
    let original: BackendArrivalProjects.Version
  }
  private func memberFixture() throws -> MemberFixture {
    let hash = CloudSecretsCrypto.hash(Data())
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: ["source.swift"])
    let version = "00000000-0000-4000-8000-000000000011"
    let parents = ["00000000-0000-4000-8000-000000000010"]
    let author = "00000000-0000-4000-8000-000000000009"
    let entry = ArrivalEntry(kind: "code", recordId: "file-member", projectId: "project", rootId: "root",
      versionId: version, parents: parents, originDeviceId: author, modifiedAt: 7,
      storageClass: .secrets, keyEpoch: 1, platforms: [.macos], path: path, payloadType: "file",
      payload: .init(.object([])), rawBytes: try ArrivalCounter(0), rawSha256: hash, slices: [])
    return .init(entry: entry,
      file: .init(entryId: entry.recordId, versionId: version, role: .workingFile, bytes: entry.rawBytes,
        sha256: hash, prerequisites: [], full: true, storageClass: .secrets, slices: []),
      fact: .init(recordId: entry.recordId, path: path, sha256: hash, bytes: 0, mode: 0o100644,
        modifiedNanoseconds: 999_000_000, symlinkTarget: nil, tracked: true, staged: false, unstaged: true),
      original: .init(id: version, parents: parents, deviceId: author, modifiedAt: 7))
  }
  private func changedEntry(_ e: ArrivalEntry, payload: CloudValue) -> ArrivalEntry {
    .init(kind: e.kind, recordId: e.recordId, projectId: e.projectId, rootId: e.rootId, versionId: e.versionId,
      parents: e.parents, originDeviceId: e.originDeviceId, modifiedAt: e.modifiedAt,
      storageClass: e.storageClass, keyEpoch: e.keyEpoch, platforms: e.platforms, path: e.path,
      payloadType: e.payloadType, payload: payload, rawBytes: e.rawBytes, rawSha256: e.rawSha256, slices: e.slices)
  }
  private func syntheticSlice() throws -> ArrivalSlice {
    .init(bundleId: UUID().uuidString, partNumber: 1, offset: try ArrivalCounter(0), length: try ArrivalCounter(1),
      sha256: String(repeating: "a", count: 64))
  }
}

/// Synthetic serving grant: revocation waits for an operation running under the grant.
/// A recursive lock (not Mutex) because the generic result is not Sendable and nested checks re-enter.
private final class G61Grant: BackendArrivalCode.Grant, @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private var grants: [UUID: BackendArrivalB10Scope] = [:]
  func allow(_ scope: BackendArrivalB10Scope) { lock.withLock { grants[scope.rpc.requestID] = scope } }
  func revoke(_ scope: BackendArrivalB10Scope) { lock.withLock { grants[scope.rpc.requestID] = nil } }
  func withCurrentGrant<T>(_ scope: BackendArrivalB10Scope, _ operation: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    guard let current = grants[scope.rpc.requestID] else { throw BackendArrivalCodeFailure.unavailable }
    try scope.requireSame(current)
    return try operation()
  }
}

private actor Gate {
  private var released = false
  private var entries = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private var notices: [CheckedContinuation<Void, Never>] = []
  func pause() async {
    entries += 1
    let pending = notices
    notices.removeAll()
    for continuation in pending { continuation.resume() }
    if !released { await withCheckedContinuation { waiting.append($0) } }
  }
  func entered() async {
    if entries == 0 { await withCheckedContinuation { notices.append($0) } }
  }
  func open() {
    released = true
    let pending = waiting
    waiting.removeAll()
    for continuation in pending { continuation.resume() }
  }
}

private actor G61Probe {
  struct Wait { let name: String; let count: Int; let continuation: CheckedContinuation<Void, Never> }
  var events: [String] = []
  var scopes: [BackendArrivalB10Scope?] = []
  var authorities: [BackendArrivalCode.OperationAuthority] = []
  var retries: [BackendArrivalB10Scope] = []
  var readyCaptures: [ArrivalGitCaptureResult] = []
  private var waiting: [Wait] = []
  func count(_ name: String) -> Int { events.filter { $0 == name }.count }
  func record(_ name: String, scope: BackendArrivalB10Scope? = nil, scoped: Bool = false) {
    events.append(name)
    if scoped {
      scopes.append(scope)
      if let authority = BackendArrivalCode.operationAuthority { authorities.append(authority) }
    }
    let ready = waiting.filter { count($0.name) >= $0.count }
    waiting.removeAll { count($0.name) >= $0.count }
    for waiter in ready { waiter.continuation.resume() }
  }
  func retry(_ scope: BackendArrivalB10Scope) { retries.append(scope) }
  func restore(_ capture: ArrivalGitCaptureResult) { readyCaptures.append(capture) }
  func wait(_ name: String, count wanted: Int = 1) async {
    if count(name) < wanted {
      await withCheckedContinuation { waiting.append(.init(name: name, count: wanted, continuation: $0)) }
    }
  }
}

private final class G61Sink: Sendable {
  struct State { var count = 0; var required = true; var original = "expected" }
  let account = CloudArrivalWriteLifetime()
  let attachment = CloudArrivalWriteLifetime()
  private let state = Mutex(State())
  private let destination: URL
  init(_ destination: URL) { self.destination = destination }
  var count: Int { state.withLock { $0.count } }
  func exclude() { state.withLock { $0.required = false } }
  func changeOriginal() { state.withLock { $0.original = "changed" } }
  func commit(_ authority: BackendArrivalCode.OperationAuthority?, writer: BackendArrivalW2Code.Authority? = nil) throws -> Int64 {
    try state.withLock { value in
      try account.withMutation {
        try attachment.withMutation {
          func write() throws -> Int64 {
            guard value.required, value.original == "expected" else { throw BackendArrivalCodeFailure.unavailable }
            let data = Data("accepted-original".utf8)
            try data.write(to: destination, options: .atomic)
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try handle.synchronize()
            guard try Data(contentsOf: destination) == data else { throw BackendArrivalCodeFailure.invalidSnapshot }
            value.count += 1
            return Int64(value.count)
          }
          if let writer { return try writer.withMutation(write) }
          if let authority { return try authority.withMutation(write) }
          return try write()
        }
      }
    }
  }
}

private struct Rig: Sendable {
  typealias C = BackendArrivalCode
  let directory: URL
  let sink: G61Sink
  let grant = G61Grant()
  let probe = G61Probe()
  let key = C.Key(projectId: "project", rootId: "root", repoId: "repository")
  let account = C.Account(subject: "61000000-0000-4000-8000-000000000001", deviceId: "00000000-0000-4000-8000-000000000001", deviceName: "Fixture")
  init() throws {
    directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-g61-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    sink = G61Sink(directory.appendingPathComponent("accepted"))
  }
  func remove() { try? FileManager.default.removeItem(at: directory) }
  func source(scope: BackendArrivalB10Scope? = nil) -> C.Source {
    .init(key: key, discovery: .init(commonGitDirectory: directory.appendingPathComponent("repo/.git"),
      worktrees: [directory.appendingPathComponent("repo")]), scope: scope)
  }
  func scope(request: UUID = UUID(), folders: [String]? = nil, providers: Set<String> = ["fixture-provider"],
    witnessed: Bool = false, unrestricted: Bool = false) -> BackendArrivalB10Scope {
    let original = BackendArrivalB10Scope(subject: account.subject, revision: "grant-original", rpc: .init(caller: .pairedDevice, ownerID: "fixture-session",
      requestID: request, origin: URL(string: "https://fixture.test"), capabilities: ["code"]),
      projects: unrestricted ? nil : [key.projectId], folders: unrestricted ? nil : folders ?? [directory.path],
      providers: unrestricted ? nil : providers)
    guard witnessed else { return original }
    return .init(subject: original.subject, revision: original.revision, rpc: original.rpc,
      projects: original.projects, folders: original.folders, providers: original.providers,
      currentGrant: .init { operation in try grant.withCurrentGrant(original, operation) })
  }
  func engine() throws -> BackendArrivalComposition.Engine {
    let http = G61NoHTTP()
    let base = URL(string: "https://g61.test/v1")!
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://g61.test/auth/v1",
      websiteStartURL: URL(string: "https://g61.test/start")!, storeAuthURL: URL(string: "https://g61.test/auth/v1")!,
      publishableKey: "fixture", deviceLabel: "G61 scratch", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in throw BackendArrivalCodeFailure.unavailable }, remove: {}), http: http)
    let subject = CloudSubject(issuer: configuration.issuer, sub: account.subject)
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g61.test"]),
      subject: subject, auth: identity, http: http)
    let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let device = CloudDeviceRegistration(deviceId: account.deviceId, label: "Fixture", platform: .macos,
      appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    let capabilities = try ArrivalCapabilities(requestId: UUID().uuidString, protocolName: CloudArrivalWire.protocolName,
      enabled: true, storageEntitled: true, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: .init(1_048_576), maxParts: 100, transfersPerDevice: 8, transfersPerAccount: 32,
      openUploadsPerDevice: 16, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
      storageLimitBytes: .init(100_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let local = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
      read: { nil }, write: { _ in throw BackendArrivalCodeFailure.unavailable })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: UUID().uuidString, capabilities: capabilities, transport: transport,
      brain: { _ in throw BackendArrivalCodeFailure.unavailable }, local: local, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw BackendArrivalCodeFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    return try .init(subject: account.subject, directory: directory.appendingPathComponent("engine"),
      transport: transport, unlock: unlock, records: records)
  }
  func makeRepository() throws {
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.currentDirectoryURL = repository
    process.arguments = ["-c", "init.defaultBranch=main", "init", "--template="]
    process.environment = ["PATH": "/usr/bin:/bin", "HOME": directory.path, "GIT_CONFIG_NOSYSTEM": "1",
      "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw BackendArrivalCodeFailure.unavailable }
  }
  func nativeRuntime(engine: BackendArrivalComposition.Engine? = nil, original: BackendArrivalB10Scope? = nil,
    hasRepository: Bool = false, window: Gate? = nil) -> BackendArrivalW2Code.Runtime {
    let io = G61NoTransfer()
    let repository = directory.appendingPathComponent("repo", isDirectory: true)
    let callerScope: (@Sendable (BackendMCPCallContext) async throws -> BackendArrivalB10Scope)?
    if let original { callerScope = { _ in original } } else { callerScope = nil }
    let services = BackendArrivalW2Code.Services(enabled: true, account: account, directory: directory,
      lifetime: sink.account, check: { try sink.account.check() }, epoch: { 1 }, root: { _ in Data(repeating: 61, count: 32) },
      signer: { _ in throw BackendArrivalCodeFailure.unavailable },
      journal: .init(directory: directory.appendingPathComponent("journal")), sender: io, parts: io,
      publish: { _ in throw BackendArrivalCodeFailure.unavailable }, sourceChanged: {}, engine: engine)
    let owners = BackendArrivalW2Code.Owners(inventory: {
      await probe.record("native-inventory")
      return .init(roots: hasRepository ? [.init(projectId: key.projectId, rootId: key.rootId,
        projectName: "Fixture", directory: repository)] : [], complete: true)
    }, exportPath: { url in
      let physical = ArrivalNativeSystemPath.path(url.path)
      let root = ArrivalNativeSystemPath.path(repository.path)
      guard physical == root || physical.hasPrefix(root + "/") else { throw ArrivalPathFailure.unknownRoot }
      let segments = physical == root ? [] : physical.dropFirst(root.count + 1).split(separator: "/").map(String.init)
      return try .init(anchor: .project, projectId: key.projectId, rootId: key.rootId, segments: segments)
    }, projectPath: { path in
      guard path.projectId == key.projectId, path.rootId == key.rootId else { throw ArrivalPathFailure.unknownRoot }
      return path.segments.reduce(repository) { $0.appendingPathComponent($1) }
    }, identity: { _ in key.repoId },
      credentialRef: { _ in throw BackendArrivalCodeFailure.unavailable }, remoteReachable: { _, _ in false },
      incrementalBase: { _ in nil }, disposition: { _ in await probe.record("native-disposition"); return .required },
      preserveFiles: { raw, _, authority in try authority.check(); return raw },
      writer: { _, _, authority, work in
        await probe.record("native-writer")
        try authority.check()
        return try await work()
      }, cloneObjects: { _, _, _ in throw BackendArrivalCodeFailure.unavailable },
      submodule: { _, _ in throw BackendArrivalCodeFailure.unavailable }, normalizedTime: { value, _ in value },
      localVersion: { _ in nil }, retainConflict: { _ in throw BackendArrivalCodeFailure.unavailable }, offer: { _ in },
      authorName: { _ in "Fixture" }, changes: { .init(events: AsyncStream { $0.finish() }, cancel: {}) },
      grantRevision: { _ in "fixture" }, progress: { _ in await probe.record("native-progress") },
      manual: .init(contents: { [] }, open: { _, _ in nil }), callerScope: callerScope)
    return .init(services: services, owners: owners, sleep: { _ in if let window { await window.pause() } })
  }
  func changed(_ s: BackendArrivalB10Scope, field: String) -> BackendArrivalB10Scope {
    .init(subject: s.subject, revision: field == "revision" ? "regranted" : s.revision,
      rpc: .init(caller: s.rpc.caller, ownerID: field == "owner" ? "another" : s.rpc.ownerID,
        requestID: field == "rpc" ? UUID() : s.rpc.requestID,
        origin: field == "origin" ? URL(string: "https://other.test") : s.rpc.origin,
        capabilities: field == "capability" ? [] : s.rpc.capabilities),
      projects: field == "project" ? nil : s.projects, folders: field == "folder" ? nil : s.folders,
      providers: field == "provider" ? nil : s.providers)
  }
  func capture(_ source: C.Source, snapshot: String, parents: [String], stable: Bool = true) throws -> ArrivalGitCaptureResult {
    .init(facts: .init(repoId: source.key.repoId, projectId: source.key.projectId, rootId: source.key.rootId,
      path: try PortablePath(anchor: .project, projectId: source.key.projectId, rootId: source.key.rootId),
      objectFormat: "sha1", remotes: [], refs: [], head: .init(ref: nil, oid: nil), stashes: [], worktrees: [],
      submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: snapshot, parents: parents,
      sourceStable: stable), files: [])
  }
  func ready(scope: BackendArrivalB10Scope? = nil, invalid: String = "") throws -> C.Ready {
    .init(account: invalid == "account" ? "outside-account" : account.subject,
      generation: try ArrivalCounter(invalid == "generation" ? 0 : 1),
      targetRoot: invalid == "root" ? "wrong" : String(repeating: "a", count: 64),
      originDeviceId: invalid == "origin" ? "wrong" : "00000000-0000-4000-8000-000000000009",
      originDeviceName: "Source", capture: try capture(source(), snapshot: UUID().uuidString, parents: [], stable: invalid != "unstable"), scope: scope)
  }
  func waitForState(_ code: C, _ phase: C.Phase) async {
    // Bounded scheduling only; no filesystem, provider or service polling.
    for _ in 0..<1000 {
      if await code.status().first?.phase == phase { return }
      await Task.yield()
    }
    Issue.record("Coordinator did not settle in the expected state")
  }
  func attach(window: Gate? = nil, publish: Gate? = nil, failCapture: Bool = false, bindRetry: Bool = true,
    choice: ArrivalLocalDisposition = .required, malformed: Bool = false, nativeWriter: Bool = false) async throws -> C {
    let code = C(ports: ports(window: window, publish: publish, failCapture: failCapture, bindRetry: bindRetry,
      choice: choice, malformed: malformed, nativeWriter: nativeWriter), grant: grant)
    try await code.attach(account: account, events: AsyncStream { $0.finish() })
    return code
  }
  func ports(window: Gate? = nil, publish: Gate? = nil, failCapture: Bool = false, bindRetry: Bool = true,
    bindScoped: Bool = true, choice: ArrivalLocalDisposition = .required, malformed: Bool = false,
    nativeWriter: Bool = false) -> C.Ports {
    let scoped = C.ScopedPorts(parents: { _, _, authority in
      try authority.check()
      await probe.record("scoped-parents", scope: BackendArrivalSourceBatch.retryScope, scoped: true)
      return []
    }, capture: { _, source, snapshot, parents, authority in
      try authority.check()
      await probe.record("scoped-capture", scope: BackendArrivalSourceBatch.retryScope, scoped: true)
      if failCapture { await probe.record("capture-failed"); throw BackendArrivalCodeFailure.unavailable }
      return try capture(source, snapshot: snapshot, parents: parents)
    }, publish: { _, _, authority in
      let writer = BackendArrivalW2Code.Authority(account: sink.account, attachment: sink.attachment)
      if let publish { await publish.pause() }
      do {
        let generation: Int64
        if nativeWriter {
          generation = try await Task.detached {
            #expect(C.operationAuthority == nil)
            #expect(BackendArrivalSourceBatch.retryScope == nil)
            return try sink.commit(nil, writer: writer)
          }.value
        } else { generation = try sink.commit(authority) }
        await probe.record("published", scope: BackendArrivalSourceBatch.retryScope, scoped: true)
        return .init(generation: try ArrivalCounter(generation), targetRoot: String(repeating: "a", count: 64))
      } catch { await probe.record("publish-refused"); throw error }
    }, restore: { _, ready, authority in
      try authority.check()
      await probe.restore(ready.capture)
      await probe.record("restored", scope: BackendArrivalSourceBatch.retryScope, scoped: true)
      return .init(snapshotId: ready.capture.facts.snapshotId, destinations: [directory], conflicts: [], inertLinks: [],
        usedSibling: false, retainedFiles: [], workingConflicts: [])
    }, disposition: { _, _, authority in
      try authority.check()
      await probe.record("scoped-disposition", scope: BackendArrivalSourceBatch.retryScope, scoped: true)
      return choice
    })
    let retry: (@Sendable (BackendArrivalB10Scope) async throws -> Void)?
    if bindRetry { retry = { await probe.retry($0) } } else { retry = nil }
    return .init(unlock: { _ in await probe.record("unlock") }, capture: { _, source, snapshot, parents in
      await probe.record("legacy-capture")
      return try capture(source, snapshot: snapshot, parents: parents, stable: !malformed)
    }, parents: { _, _ in [] }, publish: { _, _ in
      let authority = C.operationAuthority
      if let publish { await publish.pause() }
      do {
        let generation = try sink.commit(authority)
        await probe.record("published")
        return .init(generation: try ArrivalCounter(generation), targetRoot: String(repeating: "a", count: 64))
      } catch { await probe.record("publish-refused"); throw error }
    }, restore: { _, ready in
      await probe.record("legacy-restore")
      return .init(snapshotId: ready.capture.facts.snapshotId, destinations: [directory], conflicts: [], inertLinks: [],
        usedSibling: false, retainedFiles: [], workingConflicts: [])
    }, disposition: { _, _ in choice }, progress: { _, _ in await probe.record("progress") }, sleep: { _ in
      if let window { await window.pause() }
      await probe.record("window-finished")
    }, scoped: bindScoped ? scoped : nil, scopedRetry: retry)
  }
}

private struct G61NoTransfer: ArrivalSenderPort, ArrivalReceivePartPort {
  func send(descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalBundleReceipt {
    throw BackendArrivalCodeFailure.unavailable
  }
  func resume(bundleId: String) async throws -> ArrivalBundleReceipt { throw BackendArrivalCodeFailure.unavailable }
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer { throw BackendArrivalCodeFailure.unavailable }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data { throw BackendArrivalCodeFailure.unavailable }
}

private struct G61NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
    throw BackendArrivalCodeFailure.unavailable
  }
  func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
    throw BackendArrivalCodeFailure.unavailable
  }
}
