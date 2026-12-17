import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalCodeCoordinatorTests", .timeLimit(.minutes(1)))
struct ArrivalCodeCoordinatorTests: Sendable {
  private typealias C = BackendArrivalCode
  private let account = C.Account(subject: "synthetic-account", deviceId: "00000000-0000-4000-8000-000000000001", deviceName: "Fixture Mac")
  private let key = C.Key(projectId: "project", rootId: "root", repoId: "repo")
  private let root = String(repeating: "a", count: 64)

  private func source() -> C.Source {
    .init(key: key, discovery: .init(commonGitDirectory: URL(fileURLWithPath: "/synthetic/project/.git"),
      worktrees: [URL(fileURLWithPath: "/synthetic/project")]))
  }

  private func attach(_ code: C, account other: C.Account? = nil) async throws -> AsyncStream<C.Event>.Continuation {
    let (events, continuation) = AsyncStream<C.Event>.makeStream()
    try await code.attach(account: other ?? account, events: events)
    return continuation
  }

  @Test func inertUntilAttachedAndDetachedEventsRefuse() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    #expect(await code.status().isEmpty)
    await #expect(throws: CFailure.detached) { try await code.captureChanged(source()) }
    #expect(await probe.events.isEmpty)
  }

  @Test func changeUsesOneTenSecondWindowAndThenNoPolling() async throws {
    let probe = Probe()
    let clock = Gate()
    let code = C(ports: ports(probe, clock: clock))
    let events = try await attach(code)
    defer { events.finish() }
    try await code.captureChanged(source())
    try await code.captureChanged(source())
    await clock.entered()
    #expect(await probe.sleeps == [10_000])
    #expect(await probe.captures.isEmpty)
    await clock.release()
    await probe.wait("available")
    #expect(await probe.captures.count == 1)
    #expect(await probe.sleeps == [10_000])
    await code.signOut()
  }

  @Test func eventsDuringTransferYieldNextGenerationAndParent() async throws {
    let probe = Probe()
    let transfer = Gate()
    let code = C(ports: ports(probe, publishGate: transfer))
    let events = try await attach(code)
    defer { events.finish() }
    try await code.captureChanged(source())
    await transfer.entered()
    try await code.captureChanged(source())
    await probe.wait("sleep", count: 2)
    await transfer.release()
    await probe.wait("available", count: 2)
    let captures = await probe.captures
    #expect(captures.count == 2)
    #expect(captures[0].snapshot != captures[1].snapshot)
    #expect(captures[1].parents == [captures[0].snapshot])
    let statuses = await code.status()
    #expect(statuses.first?.publication?.generation.value == 2)
    await code.signOut()
  }

  @Test func signOutDuringUnlockCancelsBeforeCapture() async throws {
    let probe = Probe()
    let unlock = Gate()
    let code = C(ports: ports(probe, unlockGate: unlock))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await unlock.entered()
    await code.signOut()
    await unlock.release()
    events.finish()
    #expect(await code.status().isEmpty)
    #expect(await probe.captures.isEmpty)
  }

  @Test func signOutDuringCaptureCannotPublishOrLeakStatusIntoNewAccount() async throws {
    let probe = Probe()
    let capture = Gate()
    let code = C(ports: ports(probe, captureGate: capture))
    let first = try await attach(code)
    try await code.captureChanged(source())
    await capture.entered()
    await code.signOut()
    let next = C.Account(subject: "another-synthetic-account", deviceId: account.deviceId, deviceName: "Other fixture")
    let second = try await attach(code, account: next)
    await capture.release()
    first.finish()
    second.finish()
    #expect(await code.status().isEmpty)
    #expect(await probe.publications == 0)
    await code.signOut()
  }

  @Test func signedOutEventCancelsPendingWindow() async throws {
    let probe = Probe()
    let clock = Gate()
    let code = C(ports: ports(probe, clock: clock))
    let (stream, events) = AsyncStream<C.Event>.makeStream()
    let detached = Gate()
    events.onTermination = { _ in Task { await detached.release() } }
    try await code.attach(account: account, events: stream)
    try await code.captureChanged(source())
    await clock.entered()
    events.yield(.signedOut)
    await detached.wait()
    await clock.release()
    events.finish()
    #expect(await probe.captures.isEmpty)
    #expect(await code.status().isEmpty)
  }

  @Test func changingOrUnreadableSnapshotWaitsWithoutAutomaticRetry() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe, captureFailure: true))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("waiting")
    let status = await code.status().first
    #expect(status?.reason == .source)
    #expect(await probe.captures.count == 1)
    #expect(await probe.publications == 0)
    #expect(await probe.sleeps.count == 1)
    await code.signOut()
    events.finish()
  }

  @Test func retryUsesSameOwnerAndDoesNotPoll() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe, captureFailure: true))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("waiting")
    try await code.retry(key)
    await probe.wait("waiting", count: 2)
    #expect(await probe.captures.count == 2)
    #expect(await probe.sleeps.count == 1)
    await code.signOut()
    events.finish()
  }

  @Test func disabledKindOrLocalMarkPreventsCapture() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe, permitted: false))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("waiting")
    #expect(await probe.captures.isEmpty)
    #expect(await probe.publications == 0)
    #expect(await code.status().first?.reason == .syncOff)
    await code.signOut()
    events.finish()
  }

  @Test func dispositionIsCheckedAgainBeforePublishing() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe, disableAfterCapture: true))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("waiting")
    #expect(await probe.captures.count == 1)
    #expect(await probe.publications == 0)
    #expect(await code.status().first?.reason == .notOnThisDevice)
    await code.signOut()
    events.finish()
  }

  @Test func foreignAccountReadyRefusesBeforeUnlockOrPlacement() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    let ready = try ready(account: "not-this-account")
    await #expect(throws: CFailure.invalidSnapshot) { try await code.restoreReady(ready) }
    #expect(await probe.events.isEmpty)
    await code.signOut()
    events.finish()
  }

  @Test func restoreQueueDelegatesSiblingOfferAndLeavesActiveTreeUntouched() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-code-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let active = folder.appendingPathComponent("active.txt")
    try Data("active session bytes".utf8).write(to: active)
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    try await code.restoreReady(ready())
    await probe.wait("restored")
    #expect(try Data(contentsOf: active) == Data("active session bytes".utf8))
    #expect(await probe.restoreCalls == 1)
    #expect(await probe.siblingOffers == 1)
    #expect(await probe.origins == ["00000000-0000-4000-8000-000000000009"])
    // This proves delegation and no coordinator write. Native staging safety is L3c's separate evidence.
    await code.signOut()
    events.finish()
  }

  @Test func repeatedReadySnapshotIsNotRestoredAgain() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    let value = try ready()
    try await code.restoreReady(value)
    await probe.wait("restored")
    try await code.restoreReady(value)
    #expect(await probe.restoreCalls == 1)
    await code.signOut()
    events.finish()
  }

  @Test func newerGenerationQueuedDuringRestoreRunsNext() async throws {
    let probe = Probe()
    let restore = Gate()
    let code = C(ports: ports(probe, restoreGate: restore))
    let events = try await attach(code)
    try await code.restoreReady(ready())
    await restore.entered()
    try await code.restoreReady(ready(generation: 2, snapshot: "00000000-0000-4000-8000-000000000004"))
    await restore.release()
    await probe.wait("restored", count: 2)
    #expect(await probe.restoreCalls == 2)
    #expect(await code.status().first?.publication?.generation.value == 2)
    await code.signOut()
    events.finish()
  }

  @Test func olderGenerationCannotReplaceQueuedTarget() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    try await code.restoreReady(ready(generation: 2))
    await probe.wait("restored")
    try await code.restoreReady(ready(generation: 1))
    #expect(await probe.restoreCalls == 1)
    #expect(await code.status().first?.publication?.generation.value == 2)
    await code.signOut()
    events.finish()
  }

  @Test func signOutDuringRestoreDiscardsLateCompletion() async throws {
    let probe = Probe()
    let restore = Gate()
    let code = C(ports: ports(probe, restoreGate: restore))
    let events = try await attach(code)
    try await code.restoreReady(ready())
    await restore.entered()
    await code.signOut()
    await restore.release()
    events.finish()
    #expect(await code.status().isEmpty)
    #expect(await probe.count("restored") == 0)
  }

  @Test func providerBoundAuthenticationRetainsReadySnapshotAndReason() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe, authFailure: true))
    let events = try await attach(code)
    try await code.restoreReady(ready())
    await probe.wait("waiting")
    let status = await code.status().first
    #expect(status?.reason == .authentication)
    #expect(status?.providerId == "fixture-provider")
    try await code.retry(key, restoreOnly: true)
    await probe.wait("waiting", count: 2)
    #expect(await probe.restoreCalls == 2)
    #expect(await probe.captures.isEmpty)
    await code.signOut()
    events.finish()
  }

  @Test func noGitHubPushOrRemoteMutationPortExists() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("available")
    #expect(await probe.publications == 1)
    #expect(await probe.events.allSatisfy { ["sleep", "unlock", "permitted", "capturing", "capture", "publishing", "publish", "available"].contains($0) })
    // The owned lane has no process, shell, GitHub or remote-write callback. L3b/L3c own Git argument safety.
    await code.signOut()
    events.finish()
  }

  @Test func captureAfterRestoreKeepsSnapshotAncestry() async throws {
    let probe = Probe()
    let code = C(ports: ports(probe))
    let events = try await attach(code)
    let value = try ready()
    try await code.restoreReady(value)
    await probe.wait("restored")
    try await code.captureChanged(source())
    await probe.wait("capture")
    #expect(await probe.captures.first?.parents == [value.capture.facts.snapshotId])
    await code.signOut()
    events.finish()
  }

  @Test func reattachedCaptureUsesDurableOwnerHead() async throws {
    let probe = Probe()
    let prior = "00000000-0000-4000-8000-000000000005"
    let code = C(ports: ports(probe, parents: [prior]))
    let events = try await attach(code)
    try await code.captureChanged(source())
    await probe.wait("available")
    #expect(await probe.captures.first?.parents == [prior])
    await code.signOut()
    events.finish()
  }

  @Test func duplicateReadyDuringTransferDoesNotRepeatPlacement() async throws {
    let probe = Probe()
    let restore = Gate()
    let code = C(ports: ports(probe, restoreGate: restore))
    let events = try await attach(code)
    let value = try ready()
    try await code.restoreReady(value)
    await restore.entered()
    try await code.restoreReady(value)
    await restore.release()
    await probe.wait("restored", count: 2)
    #expect(await probe.restoreCalls == 1)
    await code.signOut()
    events.finish()
  }

  @Test func toolIdsAreUniqueAndKeepReadAndActTiers() async throws {
    let rig = try toolRig()
    #expect(Set(rig.definitions.map(\.id)) == BackendArrivalCodeTools.allIDs)
    #expect(BackendArrivalCodeTools.allIDs.isDisjoint(with: BackendArrivalProgressTools.allIDs))
    for tool in rig.definitions {
      #expect(tool.tier == (BackendArrivalCodeTools.readIDs.contains(tool.id) ? .read : .act))
      _ = try await call(rig, tool.id, args: BackendArrivalCodeTools.actionIDs.contains(tool.id) ? repoArguments : .object([]))
    }
    #expect(await rig.calls.actions == ["restore", "retry"])
    #expect(await rig.calls.approvals.filter { $0.ownerMustAnswer }.count == 2)
    #expect(await rig.calls.approvals.filter { !$0.ownerMustAnswer }.allSatisfy { $0.tier == .read })
  }

  @Test func toolApprovalRefusalPreventsMutationEvenWhenAttended() async throws {
    let rig = try toolRig(deny: true)
    await #expect(throws: NativeRPCError.self) {
      _ = try await call(rig, "cloud.arrival.code.restore", args: repoArguments)
    }
    #expect(await rig.calls.actions.isEmpty)
  }

  @Test func toolScopeRefusalPrecedesReadAndApproval() async throws {
    let rig = try toolRig(denyScope: true)
    await #expect(throws: NativeRPCError.self) { _ = try await call(rig, "cloud.arrival.code.status") }
    #expect(await rig.calls.reads == 0)
    #expect(await rig.calls.approvals.isEmpty)
  }

  @Test func toolGrantAndTierChecksCannotBeBypassed() async throws {
    let rig = try toolRig()
    await #expect(throws: NativeRPCError.self) {
      _ = try await call(rig, "cloud.arrival.code.retry", args: repoArguments, tiers: [.read])
    }
    await #expect(throws: NativeRPCError.self) {
      _ = try await call(rig, "cloud.arrival.code.retry", args: repoArguments, allowed: false)
    }
    #expect(await rig.calls.actions.isEmpty)
    #expect(await rig.calls.scopeCalls == 0)
  }

  @Test func changedAccountOrGrantDuringApprovalRefusesAction() async throws {
    let rig = try toolRig(changeScope: true)
    await #expect(throws: NativeRPCError.self) {
      _ = try await call(rig, "cloud.arrival.code.restore", args: repoArguments)
    }
    #expect(await rig.calls.actions.isEmpty)
    #expect(await rig.calls.scopeCalls == 2)
  }

  @Test func toolRejectsAccountPathGenerationAndBinArguments() async throws {
    let rig = try toolRig()
    for field in ["account", "path", "generation", "snapshot", "bin"] {
      let args = repoArguments.setting(field, .string("outside"))
      await #expect(throws: NativeRPCError.self) {
        _ = try await call(rig, "cloud.arrival.code.restore", args: args)
      }
    }
    #expect(await rig.calls.scopeCalls == 0)
    #expect(await rig.calls.actions.isEmpty)
  }

  @Test func toolReadReturnsOnlyScopedSummaryWithoutPayloadOrCredentials() async throws {
    let rig = try toolRig()
    let reply = try await call(rig, "cloud.arrival.code.status")
    let row = reply.structuredContent?["repositories"].elements?.first
    #expect(row?["name"].string == "Fixture repository")
    #expect(row?["generation"].string == "7")
    #expect(row?["targetRoot"].string == root)
    #expect(row?.fields?.count == 7)
    #expect(reply.structuredContent?.compact.contains("/synthetic") == false)
    #expect(await rig.calls.actions.isEmpty)
  }

  @Test func toolRejectsOutsideRowEvenIfInjectedReaderMisbehaves() async throws {
    let rig = try toolRig(foreignRow: true)
    await #expect(throws: NativeRPCError.self) { _ = try await call(rig, "cloud.arrival.code.status") }
    #expect(await rig.calls.reads == 1)
    #expect(await rig.calls.records == 0)
  }

  @Test func cancelledToolNeverReadsOrMutates() async throws {
    let rig = try toolRig()
    let cancellation = BackendMCPCancellation()
    cancellation.cancel()
    let spec = try #require(rig.definitions.first { $0.id == "cloud.arrival.code.retry" })
    let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
      allowedTools: BackendArrivalCodeTools.allIDs, allowedTiers: [.read, .act], cancellation: cancellation)
    await #expect(throws: CancellationError.self) { _ = try await spec.handler(context, repoArguments) }
    #expect(await rig.calls.scopeCalls == 0)
    #expect(await rig.calls.actions.isEmpty)
  }

  private var repoArguments: NativeRPCValue { .object([.init("repository", .string("Fixture repository"))]) }
  private struct ToolRig: Sendable {
    let definitions: [BackendDeckToolsDefinition]
    let calls: ToolCalls
  }
  private func toolRig(deny: Bool = false, denyScope: Bool = false, changeScope: Bool = false, foreignRow: Bool = false) throws -> ToolRig {
    let calls = ToolCalls()
    let accountName = account.subject
    let scopedKey = key
    let rowKey = foreignRow ? C.Key(projectId: "outside", rootId: "outside", repoId: "outside") : key
    let status = C.Status(key: rowKey, phase: .available, direction: .upload,
      publication: .init(generation: try ArrivalCounter(7), targetRoot: root), snapshotId: nil, reason: nil, providerId: nil)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "fixture") },
      knownFolder: { _, value in value }, session: { _, _ in .null }, runnableProject: { _, value in value },
      rpc: { _ in throw CFailure.unavailable }, authorize: { _, _, _, tier, _, owner in
        try await calls.authorize(tier, owner: owner, deny: deny)
      }, record: { _, _, _, _ in await calls.record() })
    let ports = BackendArrivalCodeTools.Ports(scope: { _, _ in
      let n = try await calls.scope(deny: denyScope)
      return .init(account: accountName, keys: [scopedKey], revision: changeScope ? String(n) : "attachment-1")
    }, read: { _, _ in
      await calls.read()
      return [.init(key: rowKey, name: "Fixture repository", status: status)]
    }, action: { _, _, action in
      switch action {
      case .retry: await calls.action("retry")
      case .restore: await calls.action("restore")
      }
    })
    return ToolRig(definitions: try BackendArrivalCodeTools.definitions(access: access, ports: ports), calls: calls)
  }
  private func call(_ rig: ToolRig, _ id: String, args: NativeRPCValue = .object([]),
    tiers: Set<BackendMCPTier> = [.read, .act], allowed: Bool = true) async throws -> BackendMCPToolReply {
    let spec = try #require(rig.definitions.first { $0.id == id })
    let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
      allowedTools: allowed ? BackendArrivalCodeTools.allIDs : [], allowedTiers: tiers, cancellation: .init())
    return try await spec.handler(context, args)
  }

  private typealias CFailure = BackendArrivalCodeFailure
  private func ready(account subject: String? = nil, generation: Int64 = 1,
    snapshot: String = "00000000-0000-4000-8000-000000000003") throws -> C.Ready {
    .init(account: subject ?? account.subject, generation: try ArrivalCounter(generation), targetRoot: root,
      originDeviceId: "00000000-0000-4000-8000-000000000009", originDeviceName: "Source fixture",
      capture: try manifest(key: key, snapshot: snapshot, parents: []))
  }

  private func ports(_ probe: Probe, clock: Gate? = nil, publishGate: Gate? = nil,
    unlockGate: Gate? = nil, captureGate: Gate? = nil, restoreGate: Gate? = nil,
    captureFailure: Bool = false, permitted: Bool = true, disableAfterCapture: Bool = false,
    authFailure: Bool = false, parents: [String] = []) -> C.Ports {
    let target = root
    return .init(unlock: { _ in
      await probe.event("unlock")
      if let unlockGate { await unlockGate.wait() }
    }, capture: { _, source, snapshot, parents in
      await probe.capture(snapshot, parents)
      if let captureGate { await captureGate.wait() }
      if captureFailure { throw ArrivalRepositoryFailure.changingSource }
      return try manifest(key: source.key, snapshot: snapshot, parents: parents)
    }, parents: { _, _ in parents }, publish: { _, _ in
      if let publishGate { await publishGate.wait() }
      let generation = await probe.publish()
      return try .init(generation: ArrivalCounter(generation), targetRoot: target)
    }, restore: { _, ready in
      await probe.restore(ready.generation.value, origin: ready.originDeviceId)
      if let restoreGate { await restoreGate.wait() }
      if authFailure { throw ArrivalGitRestoreAuthentication(providerId: "fixture-provider", remoteName: "origin") }
      await probe.sibling()
      return .init(snapshotId: ready.capture.facts.snapshotId, destinations: [URL(fileURLWithPath: "/synthetic/sibling")],
        conflicts: [], inertLinks: [], usedSibling: true, retainedFiles: [], workingConflicts: [])
    }, disposition: { _, _ in
      await probe.event("permitted")
      if disableAfterCapture {
        let empty = await probe.captures.isEmpty
        return empty ? .required : .notOnThisDevice
      }
      return permitted ? .required : .syncOff
    }, progress: { _, status in await probe.event(status.phase.rawValue) }, sleep: { ms in
      await probe.sleep(ms)
      if let clock { await clock.wait() }
    })
  }
}

private func manifest(key: BackendArrivalCode.Key, snapshot: String, parents: [String]) throws -> ArrivalGitCaptureResult {
  let path = try PortablePath(anchor: .project, projectId: key.projectId, rootId: key.rootId)
  let facts = CloudArrivalRepositoryFacts(repoId: key.repoId, projectId: key.projectId, rootId: key.rootId,
    path: path, objectFormat: "sha1", remotes: [], refs: [], head: .init(ref: nil, oid: nil), stashes: [],
    worktrees: [], submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: snapshot,
    parents: parents, sourceStable: true)
  return .init(facts: facts, files: [])
}

private actor Gate {
  private var open = false
  private var arrivals = 0
  private var waits: [CheckedContinuation<Void, Never>] = []
  private var entrants: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    arrivals += 1
    let notices = entrants
    entrants.removeAll()
    notices.forEach { $0.resume() }
    if !open { await withCheckedContinuation { waits.append($0) } }
  }
  func entered() async {
    if arrivals == 0 { await withCheckedContinuation { entrants.append($0) } }
  }
  func release() {
    open = true
    let pending = waits
    waits.removeAll()
    pending.forEach { $0.resume() }
  }
}

private actor Probe {
  struct Capture: Sendable {
    let snapshot: String
    let parents: [String]
  }
  var events: [String] = []
  var sleeps: [Int] = []
  var captures: [Capture] = []
  var publications = 0
  private var generation: Int64 = 0
  var restoreCalls = 0
  var origins: [String] = []
  var siblingOffers = 0
  private var waiters: [(String, Int, CheckedContinuation<Void, Never>)] = []
  func count(_ name: String) -> Int { events.filter { $0 == name }.count }
  func event(_ name: String) {
    events.append(name)
    var remaining: [(String, Int, CheckedContinuation<Void, Never>)] = []
    for waiter in waiters {
      if count(waiter.0) >= waiter.1 { waiter.2.resume() } else { remaining.append(waiter) }
    }
    waiters = remaining
  }
  func wait(_ name: String, count: Int = 1) async {
    if self.count(name) < count { await withCheckedContinuation { waiters.append((name, count, $0)) } }
  }
  func sleep(_ ms: Int) {
    sleeps.append(ms)
    event("sleep")
  }
  func capture(_ snapshot: String, _ parents: [String]) {
    captures.append(.init(snapshot: snapshot, parents: parents))
    event("capture")
  }
  func publish() -> Int64 {
    publications += 1
    generation += 1
    event("publish")
    return generation
  }
  func restore(_ incoming: Int64, origin: String) {
    origins.append(origin)
    restoreCalls += 1
    generation = max(generation, incoming)
    event("restore")
  }
  func sibling() { siblingOffers += 1 }
}

private actor ToolCalls {
  struct Approval: Sendable {
    let tier: BackendMCPTier
    let ownerMustAnswer: Bool
  }
  var scopeCalls = 0
  var reads = 0
  var records = 0
  var approvals: [Approval] = []
  var actions: [String] = []
  func scope(deny: Bool) throws -> Int {
    scopeCalls += 1
    if deny { throw NativeRPCError(code: "not-granted", message: "Fixture scope refusal") }
    return scopeCalls
  }
  func authorize(_ tier: BackendMCPTier, owner: Bool, deny: Bool) throws {
    approvals.append(.init(tier: tier, ownerMustAnswer: owner))
    if deny { throw NativeRPCError(code: "not-granted", message: "Fixture approval refusal") }
  }
  func action(_ name: String) { actions.append(name) }
  func read() { reads += 1 }
  func record() { records += 1 }
}
