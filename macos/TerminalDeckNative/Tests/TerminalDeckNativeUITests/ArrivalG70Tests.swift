import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written only. All writers, accounts, permits and paths below are disposable synthetic fixtures.
final class ArrivalG70Tests: XCTestCase, @unchecked Sendable {
  private static let device = "70700000-0000-4000-8000-000000000001"

  private final class Permit: BackendArrivalBackgroundLaunchPermit, @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var active = true
    private var clock = 0, expiry = 10
    private(set) var calls = 0
    func revoke() { lock.withLock { active = false } }
    func expire() { lock.withLock { clock = expiry } }
    func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard active, clock < expiry else { throw CancellationError() }
        calls += 1
        return try operation()
      }
    }
  }
  private final class Writes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var inputs: [BackendRoutinesLaunchInput] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    func input(_ input: BackendRoutinesLaunchInput) { lock.withLock { inputs.append(input) } }
    var all: [String] { lock.withLock { values } }
    var captured: [BackendRoutinesLaunchInput] { lock.withLock { inputs } }
  }
  private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var seen = false
    private var observers: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      seen = true
      for observer in observers { observer.resume() }
      observers = []
      if opened { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func reached() async {
      if seen { return }
      await withCheckedContinuation { observers.append($0) }
    }
    func open() {
      opened = true
      for waiter in waiters { waiter.resume() }
      waiters = []
    }
  }
  private struct LocalRunner: BackendRoutinesRunner {
    let writes: Writes
    func run(_ request: BackendRoutinesRunRequest) async -> BackendRoutinesRunOutcome {
      writes.add("legacy")
      return .init(ok: true, output: "local")
    }
  }
  private struct CustomRunner: BackendRoutinesArrivalCustomRunner {
    let writes: Writes
    func run(_ request: BackendRoutinesRunRequest) async -> BackendRoutinesRunOutcome {
      writes.add("legacy-custom")
      return .init(ok: false)
    }
    func arrivalRun(_ input: BackendRoutinesLaunchInput, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) async -> BackendRoutinesRunOutcome {
      writes.input(input)
      do {
        try input.withArrivalLaunch { writes.add("custom-task"); writes.add("custom-session") }
        return .init(ok: true, output: "custom result")
      } catch { return .init(ok: false) }
    }
    func arrivalFenceRun(runId: String, lease: BackendArrivalBackgroundLeaseV2) async throws {
      writes.add("custom-confirmed:" + runId)
    }
  }
  private struct Rig: Sendable {
    let root: URL
    let service: BackendRoutinesService
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let authority: BackendArrivalW5Browser.Authority
    let dashboard: BackendDashboardStore
    let project: URL
    let definition: BackendArrivalBackgroundDefinition
    let entry: ArrivalEntry
    let lease: BackendArrivalBackgroundLeaseV2
    let permit: Permit
    let writes: Writes
    let required: CloudArrivalWriteLifetime

    static func make(agent: String = "@hoot", selection: BackendRoutinesRunnerSelection = .automatic,
      beforeCommit: (@Sendable () async -> Void)? = nil, exit: Gate? = nil,
      taskAvailable: Bool = true, ambiguousStart: Bool = false, historyRows: [NativeRPCValue] = []) async throws -> Self {
      let root = Bundle(for: ArrivalG70Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g70-" + UUID().uuidString)
      let project = root.appendingPathComponent("project")
      for folder in [root, project, root.appendingPathComponent("routine-reports"), root.appendingPathComponent("dashboards")] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      let writes = Writes(), permit = Permit(), required = CloudArrivalWriteLifetime()
      var options = BackendRoutinesServiceOptions(userData: root, runner: selection,
        allowFolder: { _ in nil }, seedFolder: { project.path })
      options.agentProfile = { id in .object([.init("id", .string(id)), .init("name", .string("Fixture agent"))]) }
      if taskAvailable {
        options.arrivalTasks = BackendRoutinesArrivalTaskOwner(start: { input, lease, supplied in
          writes.input(input)
          guard (supplied as? Permit) === permit, (input.arrivalPermit as? Permit) === permit,
            input.arrivalRequest != nil else { throw BackendArrivalB8Failure.changed }
          await beforeCommit?()
          try input.withArrivalLaunch {
            writes.add("task"); writes.add("session")
          }
          if ambiguousStart { throw BackendArrivalB8Failure.unconfirmedStart }
          return .started(runId: input.arrivalRequest?.runId ?? "")
        }, fence: { id, _ in
          writes.add("fence:" + id)
          await exit?.wait()
          writes.add("confirmed:" + id)
        }, read: { _ in .init(ok: true, output: "real fixture result") }, subscribe: { _ in
          writes.add("subscribed")
          return NativeRPCSubscription { writes.add("drained") }
        })
      }
      let service = await BackendRoutinesService.create(options: options)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
      let scope = BackendArrivalB8OwnerScope(subject: "synthetic-account", device: ArrivalG70Tests.device, epoch: 1,
        directory: root.appendingPathComponent("account/arrival"), fence: fence,
        required: { _ in required.isActive })
      try service.store.arrivalB8Bind(scope)
      let paths = try BackendArrivalPaths(anchors: [
        .init(identity: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "fixture-root"), localPath: project.path)
      ])
      let routine = BackendRoutinesRoutine(id: "fixture", name: "Fixture", triggers: [.manual], folder: project.path,
        prompt: "Preserve the original complete request.", unknown: ["agent-id": [agent]], unknownKeyOrder: ["agent-id"], projectID: "fixture-project")
      _ = try service.store.save(routine)
      let definitions = try service.store.arrivalB8Definitions(paths: paths)
      let definition = try XCTUnwrap(definitions.first { $0.itemId == "routine-fixture" })
      let keeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
      let records = try XCTUnwrap(BackendArrivalB8Keep.head(keeper, kind: "background", id: definition.itemId, subject: scope.subject))
      let entry = try XCTUnwrap(records.active["background:" + definition.itemId])
      let lease = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString, itemId: definition.itemId,
        deviceId: ArrivalG70Tests.device, requestId: UUID().uuidString, definitionHash: entry.rawSha256, fence: "7")
      let authority = BackendArrivalW5Browser.Authority(lifetime: account, current: {})
      let dashboard = try BackendDashboardStore(userData: root, ownership: .exclusive)
      if !historyRows.isEmpty {
        try NativeRPCValue.array(historyRows).encodedJSON().write(to: root.appendingPathComponent("routine-reports/fixture-reports.json"))
      }
      return .init(root: root, service: service, account: account, attachment: attachment, authority: authority,
        dashboard: dashboard, project: project, definition: definition, entry: entry, lease: lease, permit: permit,
        writes: writes, required: required)
    }
    func request() throws -> BackendRoutinesRunRequest {
      let routine = try XCTUnwrap(service.store.read("fixture").routine)
      return .init(routine: routine, runId: UUID().uuidString, cause: .manual(by: "fixture"), chain: ["original-chain"])
    }
    func activate() async throws -> BackendArrivalBackgroundManagedV2 {
      let result = try await service.arrivalRestoreV2(definition, request: entry.versionId, lease: lease, permit: permit)
      return try XCTUnwrap(result)
    }
    func bindHistory(scopeChecks: Bool = true) async throws {
      let projectPath = project.path
      let location = BackendArrivalDiscovery.RootLocation(projectId: "fixture-project", rootId: "fixture-root", path: projectPath)
      try await service.arrivalBindHistory(.init(subject: "synthetic-account", device: ArrivalG70Tests.device, epoch: 1,
        keeperDirectory: root.appendingPathComponent("account/arrival"), authority: authority, dashboard: dashboard,
        locations: { scope in
          if let projects = scope?.projects, !projects.contains(location.projectId) { return [] }
          if let folders = scope?.folders, !folders.contains(where: { $0 == projectPath || $0.hasPrefix(projectPath + "/") }) { return [] }
          return [location]
        }, required: { _ in required.isActive }, reserveLocation: { root in
          guard root == location else { throw BackendArrivalB8Failure.changed }
          return BackendRoutinesArrivalHistoryReservation(commit: { try $0() }, release: {})
        }, scopeCheck: scopeChecks ? { @Sendable scope in
          guard scope.subject == "synthetic-account" else { throw CancellationError() }
        } : nil, scopeMutation: scopeChecks ? { @Sendable scope, operation in
          guard scope.subject == "synthetic-account" else { throw CancellationError() }
          try operation()
        } : nil))
    }
    func cleanup() throws { try FileManager.default.removeItem(at: root) }
  }

  private func row(_ id: String = "one", pending: Bool = false) -> NativeRPCValue {
    .object([.init("id", .string(id)), .init("kind", .string(pending ? "question" : "report")),
      .init("projectId", .string("fixture-project")),
      .init("folder", .object([.init("anchor", .string("project")), .init("projectId", .string("fixture-project")),
        .init("rootId", .string("fixture-root")), .init("segments", .array([]))])),
      .init("sequence", .number(1)), .init("at", .number(1234)), .init("status", .string(pending ? "pending" : "ok")),
      .init("text", .string("Original historical result")), .init("jobId", .string("original-job"))])
  }
  private func scope(projects: Set<String>? = nil, folders: [String]? = nil,
    providers: Set<String>? = nil, subject: String = "synthetic-account") -> BackendArrivalB10Scope {
    .init(subject: subject, revision: "fixture-current-grant", rpc: .init(caller: .internalEngine, ownerID: "original-caller"),
      projects: projects, folders: folders, providers: providers)
  }
  private func historyAdapter(_ owner: BackendArrivalB7HistoryOwner) -> BackendArrivalHistory {
    BackendArrivalHistory(ports: .init(inventory: owner.inventory, authorize: {}, disposition: { _ in .required },
      isPublished: { _ in true }, filesVerified: owner.filesVerified, mergeRetaining: owner.mergeRetaining,
      verify: owner.verify, removal: owner.removal))
  }

  func testCompatibleLocalInputStillWorksWithoutArrival() throws {
    let input = BackendRoutinesLaunchInput(command: "/fixture", args: [], cwd: "/fixture", env: [:], stdin: "",
      cancellation: .init(), timeoutMs: 1)
    XCTAssertNil(input.arrivalPermit)
    XCTAssertEqual(try input.withArrivalLaunch { "local result" }, "local result")
  }
  func testInputCarriesSamePermitIntoFinalWriterAndReturnsActualValue() throws {
    let permit = Permit(), writes = Writes()
    let input = BackendRoutinesLaunchInput(command: "/fixture", args: [], cwd: "/fixture", env: [:], stdin: "",
      cancellation: .init(), timeoutMs: 1, arrivalPermit: permit)
    XCTAssertTrue((input.arrivalPermit as? Permit) === permit)
    XCTAssertEqual(try input.withArrivalLaunch { writes.add("spawn"); return 71 }, 71)
    XCTAssertEqual(writes.all, ["spawn"])
    XCTAssertEqual(permit.calls, 1)
  }
  func testRevokedPermitPreventsFinalWork() throws {
    let permit = Permit(), writes = Writes()
    let input = BackendRoutinesLaunchInput(command: "/fixture", args: [], cwd: "/fixture", env: [:], stdin: "",
      cancellation: .init(), timeoutMs: 1, arrivalPermit: permit)
    permit.revoke()
    XCTAssertThrowsError(try input.withArrivalLaunch { writes.add("spawn") })
    XCTAssertTrue(writes.all.isEmpty)
  }
  func testExpiryIsStrictAtFinalCallback() throws {
    let permit = Permit(), writes = Writes()
    let input = BackendRoutinesLaunchInput(command: "/fixture", args: [], cwd: "/fixture", env: [:], stdin: "",
      cancellation: .init(), timeoutMs: 1, arrivalPermit: permit)
    permit.expire()
    XCTAssertThrowsError(try input.withArrivalLaunch { writes.add("spawn") })
    XCTAssertTrue(writes.all.isEmpty)
  }
  func testImportedRequestCannotDefaultMissingPermitToSuccess() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let input = BackendRoutinesLaunchInput(command: "routines", args: [], cwd: f.project.path, env: [:], stdin: "",
      cancellation: .init(), timeoutMs: 1, arrivalPermit: nil, arrivalRequest: try f.request())
    XCTAssertThrowsError(try input.withArrivalLaunch { f.writes.add("task") })
    XCTAssertTrue(f.writes.all.isEmpty)
  }
  private struct Actions: BackendRoutinesActionAppending {
    func appendRoutineAction(_ entry: NativeRPCValue) {}
  }
  func testNativeHootInjectedPrimitiveReceivesSameFinalPermit() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("g70-hoot-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let permit = Permit(), writes = Writes()
    let runner = BackendRoutinesCopilotRunner(options: .init(mcpConfig: { "/synthetic-config" }, copilotRoot: root,
      launch: { input in
        writes.input(input)
        try input.withArrivalLaunch { writes.add("native-primitive") }
        return .init(stdout: "{\"result\":\"NOTHING-TO-REPORT\"}", stderr: "", code: 0)
      }, actions: Actions(), hoot: { _ in .init(provider: "claude", command: "/synthetic-cli", model: nil, effort: nil, environment: [:]) }))
    let routine = BackendRoutinesRoutine(id: "fixture", name: "Fixture", triggers: [.manual], folder: root.path, prompt: "Fixture")
    let result = await BackendRoutinesArrivalMutation.$permit.withValue(permit) {
      await runner.run(.init(routine: routine, runId: UUID().uuidString, cause: .manual(by: "fixture"), chain: []))
    }
    XCTAssertTrue(result.ok)
    XCTAssertTrue((writes.captured.first?.arrivalPermit as? Permit) === permit)
    XCTAssertEqual(writes.all, ["native-primitive"])
  }
  func testProfileTaskAndSessionConsumeCoordinatorPermit() async throws {
    let f = try await Rig.make(agent: "builder")
    defer { try? f.cleanup() }
    let managed = try await f.activate()
    let runner = BackendROUTINESRunner(hoot: LocalRunner(writes: f.writes), profile: { id in
      .object([.init("id", .string(id)), .init("name", .string("Builder"))]) }, profileRun: { _, _ in
      XCTFail("Legacy ProfileRun cannot create imported work")
      return .init(ok: false)
    })
    let request = try f.request()
    let outcome = await BackendArrivalB8RoutineRunner(owner: f.service.store, runner: runner).run(request)
    XCTAssertTrue(outcome.ok)
    XCTAssertEqual(outcome.output, "real fixture result")
    XCTAssertEqual(f.writes.captured.first?.arrivalAgent?["id"].string, "builder")
    XCTAssertEqual(f.writes.captured.first?.arrivalRequest?.chain, ["original-chain"])
    XCTAssertEqual(f.writes.all.filter { ["task", "session"].contains($0) }, ["task", "session"])
    try await managed.fenceAndConfirmExit?()
  }
  func testManagedHootUsesRetainedTaskEngineWithoutSecondClaimOrNativeFallback() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let managed = try await f.activate()
    let hoot = BackendRoutinesCopilotRunner(options: .init(mcpConfig: { nil }, copilotRoot: f.root,
      launch: { _ in XCTFail("Managed Hoot must use G42"); throw BackendArrivalB8Failure.ownerUnavailable }, actions: Actions()))
    let result = await BackendArrivalB8RoutineRunner(owner: f.service.store, runner: hoot).run(try f.request())
    XCTAssertTrue(result.ok)
    XCTAssertTrue((f.writes.captured.first?.arrivalPermit as? Permit) === f.permit)
    try await managed.fenceAndConfirmExit?()
  }
  func testCustomTaskAndSessionWriterReceivesPermitAndExactFenceCallback() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let custom = CustomRunner(writes: f.writes)
    let outcome = await BackendArrivalB8RoutineRunner(owner: f.service.store, runner: custom).run(request)
    XCTAssertTrue(outcome.ok)
    XCTAssertTrue((f.writes.captured.first?.arrivalPermit as? Permit) === f.permit)
    XCTAssertEqual(Array(f.writes.all.prefix(2)), ["custom-task", "custom-session"])
    XCTAssertTrue(f.writes.all.contains("custom-confirmed:" + request.runId))
    try await managed.fenceAndConfirmExit?()
    XCTAssertTrue(f.writes.all.contains("custom-confirmed:" + request.runId))
  }
  func testCustomRunnerWithoutFinalPermitCapabilityIsRefused() async throws {
    let f = try await Rig.make(selection: .provided(LocalRunner(writes: Writes())))
    defer { try? f.cleanup() }
    let managed = try await f.activate()
    XCTAssertEqual(managed.outcome, .waiting(.ownershipUnavailable))
    XCTAssertNil(managed.fenceAndConfirmExit)
    XCTAssertFalse(f.writes.all.contains("task"))
  }
  func testExplicitDisabledRunnerDoesNotArmImportedSchedule() async throws {
    let f = try await Rig.make(selection: .disabled)
    defer { try? f.cleanup() }
    let result = try await f.activate()
    XCTAssertEqual(result.outcome, .waiting(.ownershipUnavailable))
    XCTAssertEqual(f.permit.calls, 0)
  }
  func testMissingTaskOwnerStaysUnavailableRatherThanSuccessfulEmptyExecution() async throws {
    let f = try await Rig.make(taskAvailable: false)
    defer { try? f.cleanup() }
    let answer = try await f.activate()
    XCTAssertEqual(answer.outcome, .waiting(.ownershipUnavailable))
    XCTAssertNil(answer.fenceAndConfirmExit)
    XCTAssertTrue(f.writes.captured.isEmpty)
  }
  private struct RefuseClaims: BackendArrivalBackgroundLeasePort {
    let writes: Writes
    func claim(itemId: String, deviceId: String, requestId: String, definitionHash: String) async throws -> BackendArrivalBackgroundClaim {
      writes.add("claim"); throw BackendArrivalB8Failure.accountClaimUnavailable
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool { false }
    func release(_ lease: BackendArrivalBackgroundLease) async throws { writes.add("release") }
  }
  func testLegacyFiveFieldClaimCannotAuthorizeImportedRoutines() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let outcome = try await f.service.arrivalB8Restored(f.definition, request: f.entry.versionId, claims: RefuseClaims(writes: f.writes))
    XCTAssertEqual(outcome, .waiting(.ownershipUnavailable))
    XCTAssertTrue(f.writes.all.isEmpty)
  }
  func testUnownedDefinitionsAreTheOnlyNilManagedAnswer() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let other = try BackendArrivalBackgroundDefinition(itemId: "other", name: "Other", platform: "macos",
      program: ToolRef(toolId: "fixture"), args: [], cwd: f.definition.cwd)
    let result = try await f.service.arrivalRestoreV2(other, request: f.entry.versionId, lease: f.lease, permit: f.permit)
    XCTAssertNil(result)
  }
  func testDisabledDefinitionIsHonestWaitingWithoutPermitUse() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let schedule = f.definition.schedule?.raw.setting("routine", f.definition.schedule?.raw["routine"].setting("enabled", .bool(false)) ?? .null)
    let disabled = try BackendArrivalBackgroundDefinition(itemId: f.definition.itemId, name: f.definition.name,
      platform: "macos", program: f.definition.program, args: f.definition.args, cwd: f.definition.cwd,
      schedule: schedule.map { CloudValue($0) })
    let result = try await f.service.arrivalRestoreV2(disabled, request: f.entry.versionId, lease: f.lease, permit: f.permit)
    XCTAssertEqual(result?.outcome, .waiting(.disabled))
    XCTAssertEqual(f.permit.calls, 0)
  }
  func testWrongOriginalRevisionCannotArmSchedule() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    do {
      _ = try await f.service.arrivalRestoreV2(f.definition, request: UUID().uuidString, lease: f.lease, permit: f.permit)
      XCTFail("Wrong original")
    } catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
    XCTAssertTrue(f.writes.captured.isEmpty)
  }
  func testWrongDeviceReceiptCannotArmSchedule() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let wrong = BackendArrivalBackgroundLeaseV2(leaseId: f.lease.leaseId, itemId: f.lease.itemId,
      deviceId: UUID().uuidString, requestId: f.lease.requestId, definitionHash: f.lease.definitionHash, fence: f.lease.fence)
    do { _ = try await f.service.arrivalRestoreV2(f.definition, request: f.entry.versionId, lease: wrong, permit: f.permit); XCTFail("Wrong device") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
  }
  func testWrongDefinitionHashCannotArmSchedule() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let wrong = BackendArrivalBackgroundLeaseV2(leaseId: f.lease.leaseId, itemId: f.lease.itemId,
      deviceId: f.lease.deviceId, requestId: f.lease.requestId, definitionHash: String(repeating: "0", count: 64), fence: f.lease.fence)
    do { _ = try await f.service.arrivalRestoreV2(f.definition, request: f.entry.versionId, lease: wrong, permit: f.permit); XCTFail("Wrong hash") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
  }
  func testAccountCancellationAtFinalTaskCommitStopsSessionCreation() async throws {
    let gate = Gate()
    let f = try await Rig.make(beforeCommit: { await gate.wait() })
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let run = Task { await execution.run(request, agent: nil) }
    await gate.reached(); f.account.invalidate(); await gate.open()
    let outcome = await run.value
    XCTAssertFalse(outcome.ok)
    XCTAssertFalse(f.writes.all.contains("session"))
    try await managed.fenceAndConfirmExit?()
  }
  func testAttachmentCancellationAtFinalTaskCommitStopsSessionCreation() async throws {
    let gate = Gate()
    let f = try await Rig.make(beforeCommit: { await gate.wait() })
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let run = Task { await execution.run(request, agent: nil) }
    await gate.reached(); f.attachment.invalidate(); await gate.open()
    let outcome = await run.value
    XCTAssertFalse(outcome.ok)
    XCTAssertFalse(f.writes.all.contains("task"))
    // Revoked attachment may refuse the cosmetic disk disarm; exit must still be confirmed.
    do { try await managed.fenceAndConfirmExit?() } catch is CancellationError {}
    XCTAssertTrue(f.writes.all.contains("confirmed:" + request.runId))
  }
  func testChoiceChangedAtFinalCommitStopsTaskAndSession() async throws {
    let gate = Gate()
    let f = try await Rig.make(beforeCommit: { await gate.wait() })
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let run = Task { await execution.run(request, agent: nil) }
    await gate.reached(); f.required.invalidate(); await gate.open()
    let outcome = await run.value
    XCTAssertFalse(outcome.ok)
    XCTAssertFalse(f.writes.all.contains("session"))
    try await managed.fenceAndConfirmExit?()
  }
  func testChangedRoutineAfterAwaitCannotLaunchOldDefinition() async throws {
    let gate = Gate()
    let f = try await Rig.make(beforeCommit: { await gate.wait() })
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let run = Task { await execution.run(request, agent: nil) }
    await gate.reached()
    var edited = request.routine; edited.prompt = "A different instruction"
    _ = try f.service.store.save(edited)
    await gate.open()
    let outcome = await run.value
    XCTAssertFalse(outcome.ok)
    XCTAssertFalse(f.writes.all.contains("task"))
    try await managed.fenceAndConfirmExit?()
  }
  func testConfirmedExitCallbackGatesCoordinatorRelease() async throws {
    let exit = Gate(), f = try await Rig.make(exit: exit)
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let run = Task { await execution.run(request, agent: nil) }
    await exit.reached()
    let release = Task { try await managed.fenceAndConfirmExit?(); f.writes.add("released") }
    XCTAssertFalse(f.writes.all.contains("released"))
    await exit.open(); _ = await run.value; try await release.value
    XCTAssertTrue(f.writes.all.contains("confirmed:" + request.runId))
    XCTAssertEqual(f.writes.all.last, "released")
  }
  func testSameLeaseReplayKeepsOriginalPermitAndNoSecondOwner() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    let managed = try await f.activate(), replacementPermit = Permit()
    _ = try await f.service.arrivalRestoreV2(f.definition, request: f.entry.versionId, lease: f.lease, permit: replacementPermit)
    let request = try f.request(), execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    _ = await execution.run(request, agent: nil)
    XCTAssertTrue((f.writes.captured.first?.arrivalPermit as? Permit) === f.permit)
    XCTAssertEqual(replacementPermit.calls, 0)
    try await managed.fenceAndConfirmExit?()
  }

  func testHistoryInventoryIsPureAndDoesNotRepairPendingQuestions() async throws {
    let f = try await Rig.make(historyRows: [row(pending: true)])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let file = f.root.appendingPathComponent("routine-reports/fixture-reports.json")
    let before = try Data(contentsOf: file)
    let inventory = try await owner.inventory()
    let again = try await owner.inventory()
    XCTAssertEqual(inventory.entries, again.entries)
    XCTAssertEqual(try Data(contentsOf: file), before)
    let first = try XCTUnwrap(inventory.entries.first)
    let record = try BackendArrivalHistory.record(first)
    XCTAssertEqual(record.value.raw["row"]["status"].string, "pending")
    XCTAssertEqual(inventory.entries.count, 1)
    XCTAssertTrue(f.writes.all.isEmpty)
  }
  func testHistoryIsExhaustiveBeyondDisplayPageAndRetainsOriginalRows() async throws {
    let rows = (0..<537).map { row("row-" + String($0)) }
    let f = try await Rig.make(historyRows: rows)
    defer { try? f.cleanup() }
    try await f.dashboard.save(projectPath: f.project.path, layout: .object([.init("widgets", .array([])), .init("originalLabel", .string("Saved layout"))]))
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let inventory = try await owner.inventory()
    let reports = try inventory.entries.filter { try BackendArrivalHistory.record($0).category == .routineReport }
    XCTAssertEqual(reports.count, 537)
    XCTAssertEqual(Set(try reports.map { try BackendArrivalHistory.record($0).value.raw["row"]["id"].string }), Set(rows.map { $0["id"].string }))
    XCTAssertEqual(inventory.coverage.first { $0.category == .dashboard }?.items, 1)
    XCTAssertEqual(inventory.coverage.first { $0.category == .routineReport }?.items, 537)
  }
  func testKnownEmptyHistoryHasExplicitCompleteZeroForBothCategories() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let inventory = try await owner.inventory()
    XCTAssertTrue(inventory.entries.isEmpty)
    XCTAssertEqual(Set(inventory.coverage.map(\.category)), [.dashboard, .routineReport])
    XCTAssertTrue(inventory.coverage.allSatisfy { $0.complete && $0.items == 0 })
    let facts = try await f.service.arrivalHistoryEvidence(lifetime: f.account)
    XCTAssertEqual(facts.count, 2)
    for fact in facts {
      guard case .complete(let count, let bytes, let root) = fact.coverage else { XCTFail("Zero is complete, never failed"); continue }
      XCTAssertEqual(count, 0); XCTAssertEqual(bytes, 0); XCTAssertEqual(root.count, 64)
    }
  }
  func testMissingBoundHistoryRootIsFailureNotCompleteZero() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    try FileManager.default.removeItem(at: f.root.appendingPathComponent("routine-reports"))
    do { _ = try await owner.inventory(); XCTFail("Lost root cannot erase catalog ownership") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
  }
  func testMalformedReportInventoryNeverShortensToSuccessfulEmpty() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    try Data("not-json".utf8).write(to: f.root.appendingPathComponent("routine-reports/fixture-reports.json"))
    do { _ = try await owner.inventory(); XCTFail("Unreadable owner") } catch {}
    XCTAssertTrue(f.writes.all.isEmpty)
  }
  func testInertImportPreservesOriginalAndNeverRunsRepairsOrDelivery() async throws {
    let source = try await Rig.make(historyRows: [row(pending: true)])
    let target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    let adapter = historyAdapter(targetOwner)
    let receipt = try await adapter.place(entry)
    XCTAssertEqual(receipt.versionId, entry.versionId)
    XCTAssertEqual(receipt.rawSha256, entry.rawSha256)
    let targetCut = try await targetOwner.inventory()
    XCTAssertEqual(targetCut.entries, [entry])
    let again = try await adapter.verify(entry)
    XCTAssertTrue(again)
    XCTAssertTrue(source.writes.all.isEmpty)
    XCTAssertTrue(target.writes.all.isEmpty)
    let saved = try NativeRPCValue.parseJSON(Data(contentsOf: target.root.appendingPathComponent("routine-reports/fixture-reports.json")))
    XCTAssertEqual(saved.elements?.count, 1)
    XCTAssertEqual(saved.elements?.first?["status"].string, "pending")
    XCTAssertEqual(saved.elements?.first?["_arrivalImported"].bool, true)
  }
  func testDashboardImportRetainsOriginalLayoutAndDoesNotStartWork() async throws {
    let source = try await Rig.make(), target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    let original = NativeRPCValue.object([.init("widgets", .array([])), .init("originalState", .object([.init("running", .bool(true))]))])
    try await source.dashboard.save(projectPath: source.project.path, layout: original)
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    let receipt = try await historyAdapter(targetOwner).place(entry)
    XCTAssertEqual(receipt.versionId, entry.versionId)
    let captured = try await targetOwner.inventory()
    XCTAssertEqual(captured.entries, [entry])
    XCTAssertTrue(target.writes.all.isEmpty)
    let layout = try await target.dashboard.load(projectPath: target.project.path)
    XCTAssertNotNil(layout["widgets"].elements)
  }
  func testHistoryWrongAccountRefusesBeforeOwnerEnumeration() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    do { _ = try await f.service.arrivalHistory(lifetime: CloudArrivalWriteLifetime()); XCTFail("Foreign lifetime") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    XCTAssertThrowsError(try owner.arrivalScoped(scope(subject: "foreign-account")))
  }
  func testConflictingSameOriginalReceiptIsRejectedWithoutOverwritingHistory() async throws {
    let source = try await Rig.make(historyRows: [row()]), target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    let adapter = historyAdapter(targetOwner)
    _ = try await adapter.place(entry)
    let record = try BackendArrivalHistory.record(entry)
    let wrong = BackendArrivalHistory.Record(category: record.category, id: record.id, projectId: record.projectId,
      value: CloudValue(record.value.raw.setting("row", record.value.raw["row"].setting("text", .string("Different bytes behind same original")))))
    let collision = try BackendArrivalHistory.entry(wrong, revision: .init(id: entry.versionId, parents: entry.parents,
      deviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt, keyEpoch: entry.keyEpoch))
    do { _ = try await adapter.place(collision); XCTFail("An original ID cannot be reused for new bytes") } catch {}
    let after = try await targetOwner.inventory()
    XCTAssertEqual(after.entries, [entry])
  }
  func testUnindexedHistoryChangeRefusesBeforeReadingUnknownOwner() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    try Data("broken unrelated history".utf8).write(to: f.root.appendingPathComponent("routine-reports/unrelated-reports.json"))
    let selected = try owner.arrivalScoped(scope(projects: ["fixture-project"]))
    do { _ = try await selected.inventory(); XCTFail("An unindexed file has unknown original ownership") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
    do { _ = try await owner.inventory(); XCTFail("Whole account cut must report the failed file") } catch {}
  }
  func testMissingLiveScopeGuardRefusesBeforeHistoryAccess() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory(scopeChecks: false)
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    try Data("broken".utf8).write(to: f.root.appendingPathComponent("routine-reports/fixture-reports.json"))
    XCTAssertThrowsError(try owner.arrivalScoped(scope(projects: ["fixture-project"]))) { error in
      XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable)
    }
  }
  func testProviderScopeNeverWidensIntoAccountHistory() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    XCTAssertThrowsError(try owner.arrivalScoped(scope(providers: ["claude"])))
  }
  func testFolderInsideProjectDoesNotReadProjectWideDashboard() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let selected = try owner.arrivalScoped(scope(folders: [f.project.appendingPathComponent("subfolder").path]))
    let cut = try await selected.inventory()
    XCTAssertTrue(cut.entries.isEmpty)
    XCTAssertTrue(cut.coverage.allSatisfy { $0.complete && $0.items == 0 })
  }
  func testCancelledObservationDrainsBothExactOwnerSubscriptions() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let stream = try await owner.changes()
    let reportsBefore = await f.service.reports.arrivalObserverCount, dashboardBefore = await f.dashboard.arrivalObserverCount
    XCTAssertEqual(reportsBefore, 1); XCTAssertEqual(dashboardBefore, 1)
    let pull = Task { var iterator = stream.makeAsyncIterator(); let value = try await iterator.next(); try Task.checkCancellation(); return value }
    pull.cancel()
    do { _ = try await pull.value; XCTFail("Cancelled pull") } catch is CancellationError {}
    let reportsAfter = await f.service.reports.arrivalObserverCount, dashboardAfter = await f.dashboard.arrivalObserverCount
    XCTAssertEqual(reportsAfter, 0); XCTAssertEqual(dashboardAfter, 0)
  }
  func testAttachmentRevocationPreventsInertFinalHistoryCommit() async throws {
    let source = try await Rig.make(historyRows: [row()]), target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    target.authority.invalidate()
    do { _ = try await historyAdapter(targetOwner).place(entry); XCTFail("Detached history writer") } catch {}
    XCTAssertFalse(FileManager.default.fileExists(atPath: target.root.appendingPathComponent("routine-reports/fixture-reports.json").path))
  }
  func testOldHistoryGraphCannotWriteAfterSameAccountAttachmentReplacement() async throws {
    let f = try await Rig.make(historyRows: [row()])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let replacement = BackendArrivalW5Browser.Authority(lifetime: f.account, current: {})
    try await f.service.reports.arrivalB8BindHistory(subject: "synthetic-account", device: Self.device, epoch: 1,
      keeperDirectory: f.root.appendingPathComponent("account/arrival"), authority: replacement)
    do { _ = try await owner.inventory(); XCTFail("Old attachment cannot inventory the new owner's rows") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
  }
  func testHistoryHasNoBinReadOrRestoreReach() async throws {
    let deleted = row("deleted").setting("_arrivalDeleted", .bool(true)).setting("text", .string("private-bin-marker"))
    let f = try await Rig.make(historyRows: [deleted])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let cut = try await owner.inventory()
    XCTAssertTrue(cut.entries.isEmpty)
    let linkedBin = BackendArrivalHistory.Record(category: .routineReport, id: "bin-linked", value: CloudValue(.null), files: ["bin-original"])
    do { _ = try await owner.filesVerified(linkedBin); XCTFail("No linked Bin capability is held") } catch {}
    XCTAssertTrue(f.writes.all.isEmpty)
  }
  func testUnactivatedHistoryIsUnavailableForOffLegacyOrFreeAssembly() async throws {
    let f = try await Rig.make()
    defer { try? f.cleanup() }
    // Those native gates supply no binding; the owned service must never fabricate empty coverage.
    do { _ = try await f.service.arrivalHistory(lifetime: f.account); XCTFail("No active owner binding") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
    XCTAssertTrue(f.writes.all.isEmpty)
    XCTAssertEqual(f.permit.calls, 0)
  }
  func testAmbiguousSpawnKeepsPreallocatedRunUntilExactExitConfirmation() async throws {
    let f = try await Rig.make(ambiguousStart: true)
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let outcome = await execution.run(request, agent: nil)
    XCTAssertFalse(outcome.ok)
    XCTAssertTrue(f.writes.all.contains("session"))
    XCTAssertFalse(f.writes.all.contains("confirmed:" + request.runId))
    try await managed.fenceAndConfirmExit?()
    XCTAssertTrue(f.writes.all.contains("confirmed:" + request.runId))
  }
  func testExpiredManagedPermitPreventsTaskAndSessionAfterAwait() async throws {
    let gate = Gate(), f = try await Rig.make(beforeCommit: { await gate.wait() })
    defer { try? f.cleanup() }
    let managed = try await f.activate(), request = try f.request()
    let execution = try XCTUnwrap(f.service.store.arrivalExecution(request))
    let task = Task { await execution.run(request, agent: nil) }
    await gate.reached(); f.permit.expire(); await gate.open()
    let outcome = await task.value
    XCTAssertFalse(outcome.ok)
    XCTAssertFalse(f.writes.all.contains("task"))
    try await managed.fenceAndConfirmExit?()
  }
  func testInertImportPreservesOriginalActorAndExpectedEntryMetadata() async throws {
    let original = row().setting("actor", .object([.init("session", .string("Original session")), .init("by", .string("ai"))]))
      .setting("expectedEntry", .string("original-owner-entry"))
    let source = try await Rig.make(historyRows: [original]), target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    _ = try await historyAdapter(targetOwner).place(entry)
    let after = try await targetOwner.inventory(), received = try XCTUnwrap(after.entries.first)
    let record = try BackendArrivalHistory.record(received)
    XCTAssertEqual(received, entry)
    XCTAssertEqual(CloudValue(record.value.raw["row"]["actor"]), CloudValue(original["actor"]))
    XCTAssertEqual(record.value.raw["row"]["expectedEntry"], original["expectedEntry"])
  }

  func testMixedReportFileSelectsOriginalProjectRangesBeforeRowReads() async throws {
    let ours = row("ours")
    let other = row("other").setting("projectId", .string("other-project")).setting("folder", .null)
      .setting("text", .string("Unrelated bytes with braces { }, commas, and escaped quote: \""))
    let f = try await Rig.make(historyRows: [ours, other])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let selected = try owner.arrivalScoped(scope(projects: ["fixture-project"]))
    let cut = try await selected.inventory()
    XCTAssertEqual(cut.entries.count, 1)
    let entry = try XCTUnwrap(cut.entries.first), record = try BackendArrivalHistory.record(entry)
    XCTAssertEqual(record.value.raw["row"]["id"].string, "ours")
    XCTAssertEqual(entry.projectId, "fixture-project")
  }
  func testLegacyUnknownProjectNeverBecomesCurrentRoutineProjectAuthority() async throws {
    let f = try await Rig.make(historyRows: [row().removing("projectId").removing("folder")])
    defer { try? f.cleanup() }
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let full = try await owner.inventory()
    XCTAssertNil(full.entries.first?.projectId)
    let restricted = try owner.arrivalScoped(scope(projects: ["fixture-project"]))
    do { _ = try await restricted.inventory(); XCTFail("Historical project ownership is unknown") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
  }
  func testOriginalPortableFolderSelectsReportWithoutWideningDashboard() async throws {
    let portable = try PortablePath(anchor: .project, projectId: "fixture-project", rootId: "fixture-root", segments: ["subfolder"])
    let folder = try NativeRPCValue.parseJSON(CloudWire.canonical(portable))
    let f = try await Rig.make(historyRows: [row().setting("folder", folder)])
    defer { try? f.cleanup() }
    try await f.dashboard.save(projectPath: f.project.path, layout: .object([.init("widgets", .array([]))]))
    try await f.bindHistory()
    let owner = try await f.service.arrivalHistory(lifetime: f.account)
    let restricted = try owner.arrivalScoped(scope(folders: [f.project.appendingPathComponent("subfolder").path]))
    let cut = try await restricted.inventory()
    XCTAssertEqual(cut.entries.count, 1)
    XCTAssertEqual(cut.coverage.first { $0.category == .dashboard }?.items, 0)
  }
  func testReportDeadlineKeepsWorkAndDeliversRealLateOutcome() async {
    let wait = BackendRoutinesArrivalReportWait()
    await wait.activate("actual-task")
    await wait.expire()
    let initial = await wait.value()
    XCTAssertEqual(initial, BackendRoutines21TaskWaiter.stillRunning("actual-task"))
    let late = await wait.complete(.init(ok: true, output: "Actual finished result"))
    XCTAssertTrue(late)
  }

  func testFolderGrantCannotImportProjectWideDashboard() async throws {
    let source = try await Rig.make(), target = try await Rig.make()
    defer { try? source.cleanup(); try? target.cleanup() }
    try await source.dashboard.save(projectPath: source.project.path, layout: .object([.init("widgets", .array([]))]))
    try await source.bindHistory(); try await target.bindHistory()
    let sourceOwner = try await source.service.arrivalHistory(lifetime: source.account)
    let targetOwner = try await target.service.arrivalHistory(lifetime: target.account)
    let cut = try await sourceOwner.inventory(), entry = try XCTUnwrap(cut.entries.first)
    let restricted = try targetOwner.arrivalScoped(scope(folders: [target.project.appendingPathComponent("subfolder").path]))
    do { _ = try await historyAdapter(restricted).place(entry); XCTFail("Folder grant cannot widen to project dashboard") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
    let layout = try await target.dashboard.load(projectPath: target.project.path)
    XCTAssertTrue(layout.isNullish)
  }

}
