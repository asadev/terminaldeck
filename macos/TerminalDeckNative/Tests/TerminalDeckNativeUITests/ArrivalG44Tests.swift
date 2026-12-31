import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// These fixtures never execute the scratch CLI. The existing launch/AGS owners
/// use injected provider, account, command, tools and chat ports throughout.
final class ArrivalG44Tests: XCTestCase, @unchecked Sendable {
  func testMissingBinaryResolvesMetadataBeforeReadiness() async throws {
    let f = try await G44Fixture.make(installed: false)
    defer { f.remove() }
    let barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: UUID()) {
      let scope = try BackendArrivalB5LaunchScope.current()
      XCTAssertEqual(scope.programs, ["codex", "node", "project-helper"])
      XCTAssertEqual(scope.projectId, "scratch-project")
      await barrier.wait()
    }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.metadata, 1)
    XCTAssertEqual(counts.path, 0)
    XCTAssertEqual(counts.executable, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.binary.path))
    let accounts = await f.accounts.resolved
    let tools = await f.endpoint.registered
    let project = await f.project.reads
    XCTAssertEqual(accounts, 0)
    XCTAssertEqual(tools, 0)
    XCTAssertEqual(project, 0)
    XCTAssertTrue(f.manager.list().isEmpty)
    try f.install()
    await barrier.release()
    let result = try await task.value
    XCTAssertEqual(result.session.provider, "codex")
    let finished = await f.provider.counts()
    XCTAssertEqual(finished.metadata, 1)
    XCTAssertEqual(finished.executable, 1)
  }

  func testReadinessKeepsResolvedProviderProfileAndProjectAfterDefaultsChange() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: UUID()) { await barrier.wait() }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    await f.provider.changeDefault("gemini")
    await barrier.release()
    let result = try await task.value
    XCTAssertEqual(result.session.provider, "codex")
    XCTAssertEqual(result.session.profileId, "system:codex")
    XCTAssertEqual(result.session.projectId, "scratch-project")
    let recorded = try JSONDecoder().decode(BackendCreateSessionInput.self, from: Data(contentsOf: f.ledger.file))
    XCTAssertEqual(recorded.profileId, "system:codex")
    XCTAssertEqual(recorded.projectId, "scratch-project")
    XCTAssertEqual(recorded.cwd, f.directory.path)
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.metadata, 1)
    XCTAssertEqual(counts.executable, 1)
  }

  func testAGSUsesFrozenExecutableWithoutASecondProviderResolution() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    try await f.installAGS()
    var request = f.request
    request.agentSettings = AGSAgentSettings(provider: "codex")
    await f.launch.bindArrivalReadiness(id: UUID()) {
      _ = try BackendArrivalB5LaunchScope.current()
      await f.provider.changeDefault("gemini")
    }
    let result = try await f.launch.create(request, context: f.context)
    XCTAssertEqual(result.session.provider, "codex")
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.metadata, 1)
    XCTAssertEqual(counts.executable, 1)
    let probes = await f.command.invocations
    XCTAssertFalse(probes.isEmpty)
    XCTAssertTrue(probes.allSatisfy { $0.command == f.binary.path })
    XCTAssertTrue(probes.allSatisfy { $0.cwd == f.directory.path })
    let starts = await f.started.inputs
    XCTAssertEqual(starts.count, 1)
    XCTAssertEqual(starts.first?.profileId, "system:codex")
    XCTAssertEqual(starts.first?.projectId, "scratch-project")
  }

  // Three independent owner changes, each during the actual suspended gate.
  func testAccountProfileAndGrantChangesDuringWaitRefuseBeforeTools() async throws {
    for change in G44Authority.Change.allCases {
      let f = try await G44Fixture.make()
      defer { f.remove() }
      let barrier = G44Barrier()
      await f.launch.bindArrivalReadiness(id: UUID()) { await barrier.wait() }
      let task = Task { try await f.launch.create(f.request, context: f.context) }
      await barrier.entered()
      await f.authority.change(change)
      await barrier.release()
      await expectFailure { _ = try await task.value }
      let accounts = await f.accounts.resolved
      let starts = await f.started.inputs
      let tools = await f.endpoint.registered
      XCTAssertEqual(accounts, 0, "\(change)")
      XCTAssertTrue(starts.isEmpty, "\(change)")
      XCTAssertEqual(tools, 0, "\(change)")
    }
  }

  func testProjectHelperChangeDuringWaitRefusesBeforeLaunch() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: UUID()) { await barrier.wait() }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    await f.authority.changeHelpers()
    await barrier.release()
    await expectFailure { _ = try await task.value }
    let starts = await f.started.inputs
    XCTAssertTrue(starts.isEmpty)
  }

  func testRegisteredHelperSupplierRejectsOmittedPendingDependency() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.launch.bindArrivalProjectRequirements(id: UUID()) { _, _ in ["node", "project-helper", "missing-from-metadata"] }
    await f.launch.bindArrivalReadiness(id: UUID()) { XCTFail("Incomplete requirements reached readiness") }
    await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.executable, 0)
  }

  func testClearedAccountAttachmentCancelsPendingLaunch() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let id = UUID(), barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: id) { await barrier.wait() }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    await f.launch.clearArrivalReadiness(id: id)
    await barrier.release()
    await expectFailure { _ = try await task.value }
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.executable, 0)
  }

  func testOldAttachmentClearDoesNotDetachReplacement() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let old = UUID(), current = UUID()
    await f.launch.bindArrivalReadiness(id: old) { XCTFail("Retired gate was called") }
    await f.launch.bindArrivalReadiness(id: current) { _ = try BackendArrivalB5LaunchScope.current() }
    await f.launch.clearArrivalReadiness(id: old)
    _ = try await f.launch.create(f.request, context: f.context)
    let starts = await f.started.inputs
    XCTAssertEqual(starts.count, 1)
  }

  func testTaskCancellationDrainsItsPendingWaitWithoutCreatingSession() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: UUID()) { await barrier.wait() }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    task.cancel()
    await barrier.release()
    await expectFailure { _ = try await task.value }
    let starts = await f.started.inputs
    XCTAssertTrue(starts.isEmpty)
    XCTAssertTrue(f.manager.list().isEmpty)
    let waiting = await barrier.isWaiting
    XCTAssertFalse(waiting)
  }

  func testChangedResolvedExecutableProviderCannotStartWrongAgent() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.provider.substituteExecutableProvider("gemini")
    await f.launch.bindArrivalReadiness(id: UUID()) { _ = try BackendArrivalB5LaunchScope.current() }
    await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
    let accounts = await f.accounts.resolved
    XCTAssertEqual(accounts, 0)
  }

  func testDifferentAccountFromRealLaunchAdapterIsAbandonedBeforeDispatch() async throws {
    for returned in ["another-login", "missing-identity"] {
      let f = try await G44Fixture.make()
      defer { f.remove() }
      await f.accounts.setIdentity(returned == "missing-identity" ? nil : returned)
      await f.launch.bindArrivalReadiness(id: UUID()) { _ = try BackendArrivalB5LaunchScope.current() }
      await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
      let abandoned = await f.accounts.abandoned
      let starts = await f.started.inputs
      XCTAssertEqual(abandoned, 1)
      XCTAssertTrue(starts.isEmpty)
    }
  }

  func testDifferentAccountHomeIsAbandonedBeforeDispatch() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.accounts.setHome("different-home")
    await f.launch.bindArrivalReadiness(id: UUID()) { _ = try BackendArrivalB5LaunchScope.current() }
    await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
    let abandoned = await f.accounts.abandoned
    XCTAssertEqual(abandoned, 1)
  }

  func testFailedMetadataIsNotAcceptedAsZeroInventory() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.provider.failMetadata(.incompleteSource)
    await f.launch.bindArrivalReadiness(id: UUID()) { XCTFail("Failed inventory reached readiness") }
    await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.executable, 0)
  }

  func testKnownZeroHelpersKeepsOnlySelectedProgramRequirement() async throws {
    let f = try await G44Fixture.make(helpers: [])
    defer { f.remove() }
    await f.launch.bindArrivalReadiness(id: UUID()) {
      let requirements = try BackendArrivalB5LaunchScope.current()
      XCTAssertEqual(requirements.programs, ["codex"])
      XCTAssertEqual(requirements.providers.map(\.profileId), ["system:codex"])
    }
    _ = try await f.launch.create(f.request, context: f.context)
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
  }

  func testIncompleteOrMismatchedRequirementsRefuseBeforeReadiness() throws {
    var input = G44Fixture.input(cwd: "/synthetic/project")
    input.provider = "codex"
    let login = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "system:codex")
    let cases: [BackendArrivalW4AI.SessionRequirements] = [
      .init(programs: [], providers: [login], projectId: input.projectId),
      .init(programs: ["codex"], providers: [], projectId: input.projectId),
      .init(programs: ["codex"], providers: [login], projectId: "wrong-project"),
      .init(programs: ["codex", "bad\nhelper"], providers: [login], projectId: input.projectId),
      .init(programs: ["codex"], providers: [login], settingsProviders: [login, login], projectId: input.projectId),
      .init(programs: ["codex"], providers: [login], settingsProviders: [], projectId: input.projectId)
    ]
    for requirements in cases {
      XCTAssertThrowsError(try BackendCoordinatedSessionLaunch.requireResolved(.init(input: input, requirements: requirements)))
    }
  }

  func testMetadataCannotReplaceOriginalTaskResumeOrReplacementIdentity() throws {
    var request = G44Fixture.input(cwd: "/synthetic/project")
    request.provider = "codex"
    request.taskID = "original-task"
    request.resumeConversationId = "original-conversation"
    request.replaces = "original-session"
    let login = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "system:codex")
    let requirements = BackendArrivalW4AI.SessionRequirements(programs: ["codex"], providers: [login], projectId: request.projectId)
    var changed = Array(repeating: request, count: 3)
    changed[0].taskID = "wrong-task"
    changed[1].resumeConversationId = "wrong-conversation"
    changed[2].replaces = "wrong-session"
    for input in changed {
      XCTAssertThrowsError(try BackendCoordinatedSessionLaunch.requireResolved(.init(input: input, requirements: requirements), requested: request))
    }
    XCTAssertNoThrow(try BackendCoordinatedSessionLaunch.requireResolved(.init(input: request, requirements: requirements), requested: request))
  }

  func testConcurrentPendingScopesCannotBorrowEachOthersProfileOrHelpers() async throws {
    let first = try await G44Fixture.make(helpers: ["one-helper"])
    let second = try await G44Fixture.make(helpers: ["two-helper"])
    defer { first.remove(); second.remove() }
    let a = G44Barrier(), b = G44Barrier()
    await first.launch.bindArrivalReadiness(id: UUID()) {
      await a.wait()
      XCTAssertEqual(try BackendArrivalB5LaunchScope.current().programs, ["codex", "one-helper"])
    }
    await second.launch.bindArrivalReadiness(id: UUID()) {
      await b.wait()
      XCTAssertEqual(try BackendArrivalB5LaunchScope.current().programs, ["codex", "two-helper"])
    }
    let left = Task { try await first.launch.create(first.request, context: first.context) }
    let right = Task { try await second.launch.create(second.request, context: second.context) }
    await a.entered()
    await b.entered()
    await b.release()
    _ = try await right.value
    await a.release()
    _ = try await left.value
    XCTAssertNil(BackendArrivalLaunchScope.pending)
    XCTAssertNil(BackendArrivalLaunchScope.executable)
  }

  func testUnscopedOffLegacyAndFreeBarriersPreserveOrdinaryLaunch() async throws {
    for _ in ["off", "legacy", "free"] {
      let f = try await G44Fixture.make()
      defer { f.remove() }
      await f.provider.failMetadata(.ownerBindingUnavailable)
      await f.launch.bindArrivalReadiness(id: UUID()) {
        XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
      }
      _ = try await f.launch.create(f.request, context: f.context)
      let starts = await f.started.inputs
      XCTAssertEqual(starts.count, 1)
      let checks = await f.authority.checks
      XCTAssertEqual(checks, 0)
    }
  }

  func testLegacyProfileResolverStillRunsAfterReleasedBarrier() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.provider.failMetadata(.ownerBindingUnavailable)
    await f.launch.bindArrivalReadiness(id: UUID()) { }
    try await f.launch.setArrivalProfileResolver { input, provider, _ in
      var selected = input
      selected.provider = provider.id
      selected.projectId = "legacy-owner-project"
      return selected
    }
    let result = try await f.launch.create(f.request, context: f.context)
    XCTAssertEqual(result.session.projectId, "legacy-owner-project")
  }

  func testEnabledBarrierWithAbsentMetadataOwnerRefusesRatherThanGuessing() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    await f.provider.failMetadata(.ownerBindingUnavailable)
    await f.launch.bindArrivalReadiness(id: UUID()) { _ = try BackendArrivalB5LaunchScope.current() }
    await expectFailure { _ = try await f.launch.create(f.request, context: f.context) }
    let counts = await f.provider.counts()
    XCTAssertEqual(counts.executable, 0)
  }

  func testFrozenExecutableDisappearanceRefusesFinalMutation() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let pending = try await f.pending()
    let executable = try BackendArrivalLaunchScope.Executable(input: pending.resolved.input,
      path: f.directory.path, provider: .init(id: "codex", command: f.binary.path, args: [], resumeArgs: []))
    try FileManager.default.removeItem(at: f.binary)
    try BackendArrivalLaunchScope.$pending.withValue(pending) {
      try BackendArrivalLaunchScope.$executable.withValue(executable) {
        XCTAssertThrowsError(try BackendArrivalLaunchScope.withFinalMutation(pending.resolved.input) { XCTFail("Missing CLI reached exec") })
      }
    }
  }

  func testAccountAndAttachmentRevocationRefuseAtFinalMutation() async throws {
    for revokeAccount in [true, false] {
      let f = try await G44Fixture.make()
      defer { f.remove() }
      let pending = try await f.pending()
      if revokeAccount { f.accountLifetime.invalidate() }
      else { pending.attachment.invalidate() }
      try BackendArrivalLaunchScope.$pending.withValue(pending) {
        XCTAssertThrowsError(try BackendArrivalLaunchScope.withFinalMutation(pending.resolved.input) { XCTFail("Revoked launch committed") })
      }
    }
  }

  func testPendingIdentityRejectsEachDownstreamSelectionChange() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let pending = try await f.pending()
    var variants = Array(repeating: pending.resolved.input, count: 6)
    variants[0].provider = "gemini"
    variants[1].profileId = "other"
    variants[2].homeProfileId = "other-home"
    variants[3].projectId = "other-project"
    variants[4].cwd += "/other"
    variants[5].shellAgent = .init(provider: "codex", conversationId: "other", cwd: f.directory.path)
    for input in variants { XCTAssertThrowsError(try pending.requireSelection(input)) }
  }

  func testAGSRejectsWrongMeasuredLoginBeforeAnyPrivateLease() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let pending = try await f.pending()
    let configuration = try f.configuration()
    let account = BackendAccountProfile(id: "different", name: "Different", provider: "codex",
      configDir: configuration.systemDirectory("codex"), system: false, color: "", createdAt: 0)
    let provider = BackendProviderSpec(id: "codex", command: f.binary.path, args: [], resumeArgs: [])
    let measured = BackendAGSSelectedAccountFacts.Snapshot(provider: provider, account: account, loginID: "different",
      environment: [:], installedHelp: "--config", servers: .object([]), geminiSystemSettings: nil, fingerprints: [:])
    let selected = BackendAccountProfile(id: "system:codex", name: "Scratch", provider: "codex",
      configDir: configuration.systemDirectory("codex"), system: true, color: "", createdAt: 0)
    let correct = BackendAGSSelectedAccountFacts.Snapshot(provider: provider, account: selected, loginID: selected.id,
      environment: [:], installedHelp: "--config", servers: .object([]), geminiSystemSettings: nil, fingerprints: [:])
    let executable = try BackendArrivalLaunchScope.Executable(input: pending.resolved.input, path: f.directory.path, provider: provider)
    try BackendArrivalLaunchScope.$pending.withValue(pending) {
      try BackendArrivalLaunchScope.$executable.withValue(executable) {
        XCTAssertNoThrow(try BackendAGSLaunchBinding.requirePendingFacts(pending.resolved.input, measured: correct))
        XCTAssertThrowsError(try BackendAGSLaunchBinding.requirePendingFacts(pending.resolved.input, measured: measured))
      }
    }
  }

  func testAGSStageRevocationAbandonsItsExactLeaseWithoutWriting() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let pending = try await f.pending()
    let binding = try await f.binding()
    let executable = try BackendArrivalLaunchScope.Executable(input: pending.resolved.input,
      path: f.directory.path, provider: .init(id: "codex", command: f.binary.path, args: [], resumeArgs: []))
    try await BackendArrivalLaunchScope.$pending.withValue(pending) {
      try await BackendArrivalLaunchScope.$executable.withValue(executable) {
        let prepared = try await binding.prepare(pending.resolved.input, settings: .init(provider: "codex"),
          context: f.context, nativeServerNames: [])
        f.accountLifetime.invalidate()
        await expectFailure {
          _ = try await binding.stage(prepared, generatedServers: .object([]), context: f.context, originalInput: pending.resolved.input)
        }
      }
    }
    let files = await f.files.snapshot()
    XCTAssertEqual(files.reserved, 1)
    XCTAssertEqual(files.written, 0)
    XCTAssertEqual(files.abandoned, 1)
  }

  func testProfileHomeChangesRefuseWhileDisplayChangesRemainValid() {
    let original = BackendAccountProfile(id: "login", name: "Original", provider: "codex", configDir: "/scratch/login",
      system: false, color: "", createdAt: 0)
    var renamed = original
    renamed.name = "Renamed"
    renamed.lastUsedAt = 42
    XCTAssertTrue(NativeArrivalG44ProfileSelection.same([renamed], [original]))
    var moved = original
    moved.configDir = "/scratch/another"
    XCTAssertFalse(NativeArrivalG44ProfileSelection.same([moved], [original]))
    XCTAssertFalse(NativeArrivalG44ProfileSelection.same([], [original]))
  }

  func testReadinessAllocatesNoToolsAndExistingLeaseExcludesBin() async throws {
    let f = try await G44Fixture.make()
    defer { f.remove() }
    let barrier = G44Barrier()
    await f.launch.bindArrivalReadiness(id: UUID()) { await barrier.wait() }
    let task = Task { try await f.launch.create(f.request, context: f.context) }
    await barrier.entered()
    let before = await f.endpoint.registered
    XCTAssertEqual(before, 0)
    await barrier.release()
    _ = try await task.value
    let lease = try await f.tools.prepareOrdinary()
    try await f.tools.bind(lease.id, sessionID: "scratch-session")
    let grants = await f.endpoint.grants
    XCTAssertEqual(grants.count, 1)
    XCTAssertTrue(grants[0].allowedTools.contains("sessions.list"))
    XCTAssertFalse(grants[0].allowedTools.contains("cloud.bin"))
    await f.tools.release(sessionID: "scratch-session")
    let revoked = await f.endpoint.revoked
    XCTAssertEqual(revoked, 1)
  }

  private func expectFailure(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected refusal", file: file, line: line) }
    catch is CancellationError { return }
    catch let failure as BackendArrivalW4AI.Failure {
      XCTAssertTrue([.ownerBindingUnavailable, .incompleteSource, .staleCatalog, .notReady].contains(failure), file: file, line: line)
    }
    catch let failure as BackendSessionFailure {
      switch failure {
      case .providerMismatch, .missingCapability: break
      default: XCTFail("Unexpected launch failure category", file: file, line: line)
      }
    }
    catch { XCTFail("Unexpected failure outside the launch owners", file: file, line: line) }
  }
}

private actor G44Barrier {
  private var ready = false
  private var observer: CheckedContinuation<Void, Never>?
  private var waiter: CheckedContinuation<Void, Never>?
  var isWaiting: Bool { waiter != nil }
  func wait() async {
    ready = true
    observer?.resume()
    observer = nil
    await withCheckedContinuation { waiter = $0 }
  }
  func entered() async {
    if ready { return }
    await withCheckedContinuation { observer = $0 }
  }
  func release() { waiter?.resume(); waiter = nil }
}

private actor G44Authority {
  enum Change: CaseIterable, Sendable { case account, profile, grant }
  let lifetime: CloudArrivalWriteLifetime
  let cancellation = BackendMCPCancellation()
  let original: BackendAccountProfile
  var profile: BackendAccountProfile
  private(set) var helpers: Set<String>
  private(set) var checks = 0
  init(lifetime: CloudArrivalWriteLifetime, directory: URL, helpers: Set<String>) {
    self.lifetime = lifetime
    self.helpers = helpers
    original = BackendAccountProfile(id: "system:codex", name: "Scratch", provider: "codex",
      configDir: directory.path, system: true, color: "", createdAt: 0)
    profile = original
  }
  func change(_ change: Change) {
    switch change {
    case .account: lifetime.invalidate()
    case .profile: profile.configDir += "/changed-home"
    case .grant: cancellation.cancel()
    }
  }
  func changeHelpers() { helpers.insert("new-project-dependency") }
  func check() throws {
    checks += 1
    try lifetime.check()
    guard !cancellation.isCancelled else { throw CancellationError() }
    guard NativeArrivalG44ProfileSelection.same([profile], [original]) else { throw BackendArrivalW4AI.Failure.staleCatalog }
  }
}

private actor G44Provider: BackendProviderLaunchResolver {
  nonisolated let readiness = BackendLaunchReadiness.ready
  let binary: URL, directory: URL, helpers: Set<String>
  var defaultProvider = "codex"
  var replacement: String?
  var failure: BackendArrivalW4AI.Failure?
  var metadataCalls = 0, pathCalls = 0, executableCalls = 0
  init(binary: URL, directory: URL, helpers: Set<String>) { self.binary = binary; self.directory = directory; self.helpers = helpers }
  func changeDefault(_ provider: String) { defaultProvider = provider }
  func substituteExecutableProvider(_ provider: String) { replacement = provider }
  func failMetadata(_ error: BackendArrivalW4AI.Failure) { failure = error }
  func counts() -> (metadata: Int, path: Int, executable: Int) { (metadataCalls, pathCalls, executableCalls) }
  func arrivalResolve(_ input: BackendCreateSessionInput, context: BackendLaunchContext) async throws -> BackendArrivalResolvedLaunch {
    metadataCalls += 1
    if let failure { throw failure }
    var selected = input
    selected.provider = input.provider ?? defaultProvider
    selected.profileId = "system:" + (selected.provider ?? "")
    selected.projectId = "scratch-project"
    let login = BackendArrivalProgramSignIns.Requirement(provider: selected.provider ?? "", profileId: selected.profileId ?? "")
    return .init(input: selected, requirements: .init(programs: helpers.union([selected.provider ?? ""]),
      providers: [login], projectId: selected.projectId))
  }
  func loginPath() async throws -> String { pathCalls += 1; return directory.path }
  func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
    executableCalls += 1
    guard FileManager.default.fileExists(atPath: binary.path) else { throw BackendArrivalW4AI.Failure.notReady }
    return .init(id: replacement ?? input.provider ?? defaultProvider, command: binary.path, args: [], resumeArgs: [])
  }
}

private actor G44Accounts: BackendAccountLaunchResolver {
  nonisolated let readiness = BackendLaunchReadiness.ready
  let fixtureHome: URL
  init(fixtureHome: URL) { self.fixtureHome = fixtureHome }
  private var identity: String? = "system:codex"
  private var home: String?
  private(set) var resolved = 0, abandoned = 0
  func setIdentity(_ id: String?) { identity = id }
  func setHome(_ id: String) { home = id }
  func resolve(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, loginPath: String, context: BackendLaunchContext) async throws -> BackendAccountLaunch {
    resolved += 1
    return .init(profile: identity.map { .init(id: $0, name: "Scratch") }, homeProfileID: home,
      environment: ["HOME": fixtureHome.path, "CLAUDE_CONFIG_DIR": fixtureHome.appendingPathComponent(".claude").path], path: loginPath, reservationID: "scratch-reservation")
  }
  func continuingConversationID(_ input: BackendCreateSessionInput, account: BackendAccountLaunch, live: [BackendSessionMeta]) async throws -> String? { nil }
  func bind(_ account: BackendAccountLaunch, session: BackendSessionMeta) async throws {}
  func abandon(_ account: BackendAccountLaunch) async { abandoned += 1 }
  func exited(sessionID: String) async {}
}

private struct G44Instructions: BackendInstructionLaunchResolver {
  let readiness = BackendLaunchReadiness.ready
  func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, context: BackendLaunchContext) async throws -> [String] { [] }
}
private struct G44Confinement: BackendConfinementLaunchResolver {
  let readiness = BackendLaunchReadiness.ready
  func resolve(command: String, args: [String], input: BackendCreateSessionInput, account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch {
    .init(command: command, args: args, environment: context.environmentOverrides)
  }
}
private actor G44Ledger: BackendSessionLedger {
  nonisolated let readiness = BackendLaunchReadiness.ready
  nonisolated let file: URL
  init(file: URL) { self.file = file }
  func tabKey(_ input: BackendCreateSessionInput, context: BackendLaunchContext, live: [BackendSessionMeta]) async throws -> String? { "scratch-tab" }
  func started(_ session: BackendSessionMeta, input: BackendCreateSessionInput, context: BackendLaunchContext) async throws {
    try JSONEncoder().encode(input).write(to: file, options: .atomic)
  }
  func removed(sessionID: String, reason: BackendRemovalReason) async {}
}
private actor G44Started {
  private(set) var inputs: [BackendCreateSessionInput] = []
  func start(_ input: BackendCreateSessionInput, spec: BackendSpawnSpec) -> BackendSessionMeta {
    inputs.append(input)
    return .init(id: UUID().uuidString.lowercased(), input: input, spawn: spec)
  }
}
private actor G44Project: BackendProjectMCPSource {
  nonisolated let readiness = BackendLaunchReadiness.ready
  private(set) var reads = 0
  func resolve(cwd: String, provider: String, loginPath: String) async throws -> BackendProjectMCPDefinition? { reads += 1; return nil }
}
private actor G44Endpoint: BackendMCPToolEndpoint {
  nonisolated let readiness = BackendLaunchReadiness.ready
  private(set) var registered = 0, revoked = 0
  private(set) var grants: [BackendMCPCallerGrant] = []
  func description() async throws -> BackendMCPEndpointDescription? {
    guard let url = URL(string: "http://127.0.0.1:49123/mcp") else { throw BackendArrivalW4AI.Failure.invalidEntry }
    return try .init(url: url, implementation: .native)
  }
  func catalogue() async throws -> [BackendMCPTool] {
    try ["sessions.list", "cloud.bin"].map {
      try .init(id: $0, wireName: $0.replacingOccurrences(of: ".", with: "_"), description: "Scratch", inputSchema: .object([]), tier: .read)
    }
  }
  func register(token: String, grant: BackendMCPCallerGrant) async throws -> BackendMCPRegistration {
    registered += 1; grants.append(grant); return .init(id: UUID())
  }
  func bind(_ registration: BackendMCPRegistration, sessionID: String, machineID: String) async throws {}
  func revoke(_ registration: BackendMCPRegistration) async { revoked += 1 }
}
private actor G44Command: BackendAppSessionCommandExecuting {
  struct Invocation: Sendable { let command: String, cwd: String }
  private(set) var invocations: [Invocation] = []
  func run(_ command: String, arguments: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int, maximumBytes: Int) async -> BackendAppSessionCommandResult {
    invocations.append(.init(command: command, cwd: cwd))
    return .init(stdout: arguments == ["mcp", "list", "--json"] ? "[]" : "--config --sandbox --ask-for-approval --json", exitCode: 0)
  }
  func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) async throws { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
}
private actor G44Files {
  let directory: URL
  var reserved = 0, written = 0, abandoned = 0
  init(directory: URL) { self.directory = directory }
  func reserve() -> BackendAGSLaunchFileLease {
    reserved += 1
    return .init(id: UUID(), directory: directory, write: { try await self.write($0) }, bind: { _ in }, abandon: { await self.abandon() })
  }
  func write(_ files: [String: Data]) throws {
    written += 1
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (name, bytes) in files { try bytes.write(to: directory.appendingPathComponent(name), options: .atomic) }
  }
  func abandon() { abandoned += 1 }
  func snapshot() -> (reserved: Int, written: Int, abandoned: Int) { (reserved, written, abandoned) }
}
private struct G44Cipher: BackendAccountVaultCipher {
  func available() -> Bool { true }
  func prepareForWrites(existingVault: Bool) throws {}
  func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8) }
  func decrypt(_ blob: Data) throws -> String { String(decoding: blob, as: UTF8.self) }
}

private struct G44Fixture: Sendable {
  let directory: URL, binary: URL
  let provider: G44Provider, accounts: G44Accounts, authority: G44Authority
  let endpoint: G44Endpoint, project: G44Project, ledger: G44Ledger
  let tools: BackendSessionToolLeases
  let started: G44Started, command: G44Command, files: G44Files
  let launch: BackendCoordinatedSessionLaunch, launcher: BackendSessionLauncher, manager: BackendPTYManager
  let accountLifetime: CloudArrivalWriteLifetime
  var context: BackendLaunchContext { .init(rememberTab: false, isAppComposed: true) }
  var request: BackendCreateSessionInput { Self.input(cwd: directory.path) }
  static func input(cwd: String) -> BackendCreateSessionInput {
    var input = BackendCreateSessionInput(cwd: cwd)
    input.chat = true
    input.projectId = "scratch-project"
    input.profileId = "system:codex"
    return input
  }
  static func make(installed: Bool = true, helpers: Set<String> = ["node", "project-helper"]) async throws -> Self {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ArrivalG44-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let binary = directory.appendingPathComponent("codex")
    let provider = G44Provider(binary: binary, directory: directory, helpers: helpers)
    let accountLifetime = CloudArrivalWriteLifetime()
    let authority = G44Authority(lifetime: accountLifetime, directory: directory, helpers: helpers)
    let accounts = G44Accounts(fixtureHome: directory.appendingPathComponent("home")), endpoint = G44Endpoint(), project = G44Project()
    let ledger = G44Ledger(file: directory.appendingPathComponent("started.json")), started = G44Started(), command = G44Command()
    let files = G44Files(directory: directory.appendingPathComponent("private-ags"))
    let tools = try BackendSessionToolLeases(endpoint: endpoint, userData: directory)
    let projectTools = try BackendProjectToolComposition(source: project, userData: directory, inheritedEnvironment: [:])
    let manager = BackendPTYManager(inheritedEnvironment: [:]) { _ in }
    let dependencies = try BackendSessionLaunchDependencies(providers: provider, accounts: accounts,
      confinement: G44Confinement(), instructions: G44Instructions(), ledger: ledger)
    let launcher = BackendSessionLauncher(manager: manager, dependencies: dependencies)
    await launcher.setChatDispatch { input, spec in await started.start(input, spec: spec) }
    let launch = try BackendCoordinatedSessionLaunch(launcher: launcher, providers: provider, sessionTools: tools,
      projectTools: projectTools, reach: BackendBrowserToolReachAdapter(readiness: .ready,
        reachesDeviceWindows: { _ in false }, hostHoldsWindows: { true }))
    await launch.bindArrivalProjectRequirements(id: UUID()) { _, _ in await authority.helpers }
    try await launch.setArrivalLaunchValidator { _, _ in
      try await authority.check()
      return .init(check: { try accountLifetime.check(); try await authority.check() }, finalCheck: { try accountLifetime.check() })
    }
    let value = Self(directory: directory, binary: binary, provider: provider, accounts: accounts, authority: authority,
      endpoint: endpoint, project: project, ledger: ledger, tools: tools, started: started, command: command, files: files,
      launch: launch, launcher: launcher, manager: manager, accountLifetime: accountLifetime)
    if installed { try value.install() }
    return value
  }
  func install() throws { try Data("synthetic executable metadata only".utf8).write(to: binary) }
  func remove() { try? FileManager.default.removeItem(at: directory) }
  func configuration() throws -> BackendAccountConfiguration {
    try .init(dataDirectory: directory, homeDirectory: directory, appName: "ArrivalG44Scratch", appID: "arrivalg44scratch",
      helperExecutable: directory.appendingPathComponent("not-executed"), inheritedEnvironment: [:])
  }
  func pending() async throws -> BackendArrivalPendingLaunch {
    let resolved = try await provider.arrivalResolve(request, context: context)
    return .init(resolved: resolved, validation: .init(check: { try accountLifetime.check(); try await authority.check() },
      finalCheck: { try accountLifetime.check() }), attachment: CloudArrivalWriteLifetime())
  }
  func binding() async throws -> BackendAGSLaunchBinding {
    let configuration = try self.configuration()
    let state = try NativeStateStore(file: directory.appendingPathComponent("state.json"), ownership: .exclusive)
    let profiles = try BackendAccountProfileStore(configuration: configuration, stateStore: state)
    let facts = BackendAGSSelectedAccountFacts(providers: BackendArrivalLaunchProviders(provider), profiles: profiles,
      configuration: configuration, projectRoot: { $0 }, command: command)
    return .init(facts: facts, reserve: { await files.reserve() }, authorize: { _, _ in try accountLifetime.check() }, mcpPolicy: { .init() })
  }
  func installAGS() async throws {
    let persistence = try BackendTaskPersistence(directory: directory, ownership: .exclusive)
    let choices = BackendAGSSessionChoices(persistence: persistence, cipher: G44Cipher())
    try await choices.start()
    try await launch.setAgentSettingsBinding(try await binding(), choices: choices)
  }
}
