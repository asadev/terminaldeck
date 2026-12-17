import Foundation
import TerminalDeckNativeCore

/// Preserves index.ts's omitted/default runner versus explicit null distinction.
public enum BackendRoutinesRunnerSelection: Sendable {
    case automatic
    case disabled
    case provided(any BackendRoutinesRunner)
}

public struct BackendRoutinesServiceOptions: Sendable {
    public let userData: URL
    public let directory: URL?
    public let state: NativeStateStore?
    public let runner: BackendRoutinesRunnerSelection
    public let control: BackendRoutinesToolCaller?
    public let mcpConfig: @Sendable () -> String?
    public let copilotRoot: URL?
    public let actions: (any BackendRoutinesActionAppending)?
    public let sharedGit: BackendFileWatchService?
    public let files: BackendRoutinesFileWatchers?
    public let allowFolder: @Sendable (String) -> String?
    public let globalMaxRunsPerHour: @Sendable () -> Double
    public let now: @Sendable () -> Double
    public let wired: [String]
    public let seedFolder: (@Sendable () async -> String?)?
    public let launch: BackendRoutinesLaunch?
    /// Hoot's own AI, model, effort and account for its routines (SETTINGS-TRUTH lines 71-74).
    public let hoot: BackendRoutinesHootSource?
    /// SETTINGS-TRUTH row 51: "Who does it" = a saved agent. The agent's profile, and how its run starts (a task for
    /// it through the task engine). Without them, a routine given to an agent fails clearly, as before.
    public var reports: BackendRoutines21Reports? = nil
    public var agentProfile: BackendROUTINESRunner.Profile? = nil
    public var agentRun: BackendROUTINESRunner.ProfileRun? = nil
    public var arrivalTasks: BackendRoutinesArrivalTaskOwner? = nil
    public init(userData: URL = BackendRoutinesPaths.userData, directory: URL? = nil,
                state: NativeStateStore? = nil, runner: BackendRoutinesRunnerSelection = .automatic,
                control: BackendRoutinesToolCaller? = nil,
                mcpConfig: @escaping @Sendable () -> String? = { nil }, copilotRoot: URL? = nil,
                actions: (any BackendRoutinesActionAppending)? = nil, sharedGit: BackendFileWatchService? = nil,
                files: BackendRoutinesFileWatchers? = nil,
                allowFolder: @escaping @Sendable (String) -> String? = { _ in nil },
                globalMaxRunsPerHour: @escaping @Sendable () -> Double = { 60 },
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1_000 },
                wired: [String] = [], seedFolder: (@Sendable () async -> String?)? = nil,
                launch: BackendRoutinesLaunch? = nil, hoot: BackendRoutinesHootSource? = nil) {
        self.userData = userData; self.directory = directory; self.state = state; self.runner = runner
        self.control = control; self.mcpConfig = mcpConfig; self.copilotRoot = copilotRoot
        self.actions = actions; self.sharedGit = sharedGit; self.files = files; self.allowFolder = allowFolder
        self.globalMaxRunsPerHour = globalMaxRunsPerHour; self.now = now; self.wired = wired; self.seedFolder = seedFolder
        self.launch = launch; self.hoot = hoot
    }
}

/// index.ts assembly. Construct at boot, register channels, then start. The
/// caller must transfer exclusive ownership from Node before opening these stores.
public struct BackendRoutinesService: Sendable {
    public static let ceilingKey = "routines.maxRunsPerHour"
    public let engine: BackendRoutinesEngine
    public let store: BackendRoutinesStore
    public let runtime: BackendRoutinesRuntimeState
    public let api: BackendRoutinesAPI
    public let log: BackendRoutinesLogger
    public let reports: BackendRoutines21Reports
    public let actions: any BackendRoutinesActionAppending
    public let files: BackendRoutinesFileWatchers
    public let seedResult: BackendRoutinesSeedResult?
    public let seedingError: String?

    public static func create(options: BackendRoutinesServiceOptions = .init()) async -> BackendRoutinesService {
        let store = BackendRoutinesStore(directory: options.directory, userData: options.userData)
        let runtime = BackendRoutinesRuntimeState(userData: options.userData, now: options.now)
        let actions = options.actions ?? BackendRoutinesActionLog(userData: options.userData,
            now: { Date(timeIntervalSince1970: options.now() / 1_000) })
        let log = BackendRoutinesLogging.logger(using: actions)
        let files = options.files ?? BackendRoutinesFileWatchers()
        let folder: String?
        if let seedFolder = options.seedFolder { folder = await seedFolder() }
        else if let state = options.state {
            folder = BackendRoutinesDefaults.chooseSeedFolder(projects: await state.getProjects().compactMap { $0["path"].string },
                                                              stateRoot: options.userData.path)
        } else { folder = nil }
        var seedResult: BackendRoutinesSeedResult?, seedingError: String?
        do {
            // Defaults must be present before the engine's first reload.
            seedResult = try BackendRoutinesDefaults.seed(directory: store.directory, folder: folder,
                existing: { store.list().map(\.id) }, write: { _ = try store.saveText($0, text: $1) })
        } catch {
            seedingError = error.localizedDescription
            NSLog("[routines] could not write the default routines: %@", error.localizedDescription)
        }
        var runner: (any BackendRoutinesRunner)?
        var arrivalNativeSpawn = false
        var arrivalManagedRunner = false
        switch options.runner {
        case .disabled: runner = nil
        case .provided(let supplied): runner = supplied; arrivalManagedRunner = supplied is any BackendRoutinesArrivalCustomRunner
        case .automatic:
            arrivalManagedRunner = true
            arrivalNativeSpawn = options.launch == nil
            runner = BackendRoutinesCopilotRunner(options: .init(mcpConfig: options.mcpConfig,
                copilotRoot: options.copilotRoot ?? URL(fileURLWithPath: BackendCopilotPaths(userData: options.userData.path).root),
                launch: options.launch, actions: actions, now: options.now, hoot: options.hoot))
        }
        // Row 51: Hoot's routines keep Hoot's runner; a routine given to an agent goes to that agent.
        if case .automatic = options.runner, let hoot = runner, let profile = options.agentProfile {
            runner = BackendROUTINESRunner(hoot: hoot, profile: profile, profileRun: options.agentRun)
        }
        let reports = options.reports ?? BackendRoutines21Reports(directory: options.userData.appendingPathComponent("routine-reports"),
            delivery: BackendRoutines21Delivery(secrets: BackendConnectedTasksMemorySecrets()), now: options.now)
        if let base = runner {
            if options.reports == nil {
                await reports.setFollowUp { routine, brief, jobID in
                    var follow = routine
                    follow.prompt = brief
                    return await base.run(.init(routine: follow, runId: jobID, cause: .manual(by: "follow-up"), chain: []))
                }
            }
            runner = BackendRoutines21ReportingRunner(runner: base, reports: reports, problem: {
                log(.init(action: "routine.report-error", routine: "reports", outcome: "failed", detail: "The routine's report could not be saved. Its run result is unchanged."))
            })
        }
        let relay = BackendRoutinesSourceProblemRelay()
        let git: BackendRoutinesGitSources? = options.sharedGit.map { shared in
            BackendRoutinesGitSources(shared: shared,
                context: { _ in .init(caller: .internalEngine, ownerID: "native-routines-" + UUID().uuidString) },
                problem: { message in await relay.report(message) })
        }
        let watchGit: BackendRoutinesEngineOptions.WatchGit?
        if let git { watchGit = { folder, callback in git.watch(folder, onChange: callback) } }
        else { watchGit = nil }
        store.arrivalSetReports(reports, problem: {
            log(.init(action: "routine.report-error", routine: "reports", outcome: "failed", detail: "The routine's late report could not be saved."))
        })
        store.arrivalB8SetNativeSpawnAvailable(arrivalNativeSpawn)
        store.arrivalSetManagedRunnerAvailable(arrivalManagedRunner)
        store.arrivalBindTasks(options.arrivalTasks)
        let engine = BackendRoutinesEngine(options: .init(store: store, runtime: runtime, log: log,
            runner: runner.map { BackendArrivalB8RoutineRunner(owner: store, runner: $0) }, control: options.control, allowFolder: options.allowFolder,
            globalMaxRunsPerHour: options.globalMaxRunsPerHour, now: options.now,
            watchFiles: { try files.watch($0, onChange: $1) }, watchGit: watchGit))
        relay.bind(engine)
        await engine.markSource("file-change", subscribed: true)
        await engine.markSource("git-change", subscribed: git != nil,
            note: git == nil ? "No git watch is wired in this process." : nil)
        for kind in options.wired where kind != "file-change" && kind != "git-change" {
            await engine.markSource(kind, subscribed: true)
        }
        return .init(engine: engine, store: store, runtime: runtime, api: BackendRoutinesAPI(engine: engine, store: store, reports: reports, history: { limit in try BackendROUTINESHistory.read(paths: BackendCopilotPaths(userData: options.userData.path), limit: limit) }),
                     log: log, reports: reports, actions: actions, files: files, seedResult: seedResult, seedingError: seedingError)
    }

    public func start() async throws { try await engine.start() }
    public func stop() async {
        for execution in store.arrivalOwnedExecutions() {
            do { try await execution.fenceAndConfirmExit(); try store.arrivalFinishV2(execution) }
            catch { log(.init(action: "routine.execution-fence", routine: "routines", outcome: "failed",
                detail: "The routine's execution exit could not be confirmed. Its ownership was not released.")) }
        }
        await engine.stop(); files.stop()
    }
}

/// Holds no engine strongly: the injected Git watcher callback cannot keep the
/// entire service alive after quit. Missing-source failures remain visible.
private final class BackendRoutinesSourceProblemRelay: @unchecked Sendable {
    private let lock = NSLock()
    private weak var engine: BackendRoutinesEngine?
    func bind(_ engine: BackendRoutinesEngine) { lock.withLock { self.engine = engine } }
    func report(_ message: String) async {
        let engine = lock.withLock { self.engine }
        await engine?.markSource("git-change", subscribed: false, note: message)
    }
}


extension BackendRoutinesService {
  public func arrivalB8Restored(_ definition: BackendArrivalBackgroundDefinition, request: String,
    claims: any BackendArrivalBackgroundLeasePort) async throws -> BackendArrivalBackground.Outcome? {
    guard definition.schedule?.raw["owner"].string == "routine" else { return nil }
    guard definition.schedule?.raw["routine"]["enabled"].bool == true else { return .waiting(.disabled) }
    do {
      let outcome = try await store.arrivalB8Activate(definition, request: request, claims: claims)
      if case .running = outcome { await engine.reload() }
      return outcome
    } catch BackendArrivalB8Failure.accountClaimUnavailable { return .waiting(.ownershipUnavailable) }
    catch BackendArrivalB8Failure.busy { return .waiting(.alreadyRunning) }
  }
}

/// Retains the existing engine, its result reader and its cancellable change subscription. It creates no task store.
public struct BackendRoutinesArrivalTaskOwner: Sendable {
  let start: @Sendable (BackendRoutinesLaunchInput, BackendArrivalBackgroundLeaseV2, any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart
  let fence: @Sendable (String, BackendArrivalBackgroundLeaseV2) async throws -> Void
  let read: BackendRoutines21TaskWaiter.Read
  let subscribe: BackendRoutines21TaskWaiter.Subscribe
  public init(engine: BackendTaskEngine, store: BackendTaskStore, changes: BackendCompositionChangeHub) {
    start = { input, lease, permit in try await engine.arrivalRun(input, lease: lease, permit: permit) }
    fence = { id, lease in try await engine.arrivalFenceRun(runId: id, lease: lease) }
    read = { id in
      guard let row = try await store.byID(id, includeTrash: true) else {
        throw BackendArrivalB8Failure.changed
      }
      return BackendRoutines21TaskWaiter.taskOutcome(row.value)
    }
    subscribe = { callback in await changes.observe(callback) }
  }
  /// Native assembly can reuse its installed task event door when the original change hub is private.
  /// This observer only reads the exact run; it never republishes tasks:changed or feeds trigger edges.
  public init(engine: BackendTaskEngine, store: BackendTaskStore, registry: NativeChannelRegistry, ownerID: String) {
    start = { input, lease, permit in try await engine.arrivalRun(input, lease: lease, permit: permit) }
    fence = { id, lease in try await engine.arrivalFenceRun(runId: id, lease: lease) }
    read = { id in
      guard let row = try await store.byID(id, includeTrash: true) else { throw BackendArrivalB8Failure.changed }
      return BackendRoutines21TaskWaiter.taskOutcome(row.value)
    }
    subscribe = { callback in
      try await registry.subscribe("tasks:changed", ownerID: ownerID) { _ in await callback() }
    }
  }
  // Synthetic ports exercise the adapter; production initializers bind only retained engine/store/event owners.
  init(start: @escaping @Sendable (BackendRoutinesLaunchInput, BackendArrivalBackgroundLeaseV2, any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart,
    fence: @escaping @Sendable (String, BackendArrivalBackgroundLeaseV2) async throws -> Void,
    read: @escaping BackendRoutines21TaskWaiter.Read, subscribe: @escaping BackendRoutines21TaskWaiter.Subscribe) {
    self.start = start; self.fence = fence; self.read = read; self.subscribe = subscribe
  }
}

/// Per-schedule execution bookkeeping, subordinate to the service's durable immutable lease.
/// In-flight launches, including ambiguous failures, remain owned until G42 confirms their exact exit.
final class BackendRoutinesArrivalExecution: @unchecked Sendable {
  let lease: BackendArrivalBackgroundLeaseV2
  let permit: any BackendArrivalBackgroundLaunchPermit
  let entry: ArrivalEntry
  let scope: BackendArrivalB8OwnerScope
  private weak var store: BackendRoutinesStore?
  private let tasks: BackendRoutinesArrivalTaskOwner
  private let reports: BackendRoutines21Reports?
  private let problem: @Sendable () -> Void
  private let lock = NSLock()
  private var active = true
  private var work: [String: Task<BackendRoutinesRunOutcome, Never>] = [:]
  private var cancellations: [String: BackendMCPCancellation] = [:]
  private var runIDs = Set<String>()
  private var returnedIDs: [String: String] = [:]
  private var customRuns: [String: any BackendRoutinesArrivalCustomRunner] = [:]
  init(lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit,
    entry: ArrivalEntry, scope: BackendArrivalB8OwnerScope, store: BackendRoutinesStore,
    tasks: BackendRoutinesArrivalTaskOwner, reports: BackendRoutines21Reports?, problem: @escaping @Sendable () -> Void) {
    self.lease = lease; self.permit = permit; self.entry = entry; self.scope = scope
    self.store = store; self.tasks = tasks; self.reports = reports; self.problem = problem
  }
  func check() throws { try lock.withLock { guard active else { throw CancellationError() } } }
  func run(_ request: BackendRoutinesRunRequest, agent: NativeRPCValue?) async -> BackendRoutinesRunOutcome {
    let wait = BackendRoutinesArrivalReportWait()
    let task: Task<BackendRoutinesRunOutcome, Never>
    do {
      task = try lock.withLock {
        guard active, work[request.runId] == nil else { throw BackendArrivalB8Failure.busy }
        cancellations[request.runId] = request.cancellation
        // Reserve the preallocated id before the asynchronous writer: an ambiguous start must also be fenced.
        runIDs.insert(request.runId)
        let job = Task<BackendRoutinesRunOutcome, Never> { [self] in
          let result = await perform(request, agent: agent, wait: wait)
          let late = await wait.complete(result)
          if late, let reports { do { try await reports.finishLate(request, outcome: result) }
            catch { problem(); return .init(ok: false, error: "The routine finished, but its late report could not be saved.", output: result.output) } }
          lock.withLock { work[request.runId] = nil; cancellations[request.runId] = nil }
          return result
        }
        work[request.runId] = job
        return job
      }
    } catch { return .init(ok: false, error: "The routine's execution ownership is no longer available.") }
    _ = task // The execution retains this task after the report deadline, through real completion or fencing.
    let deadline = Task {
      do { try await Task.sleep(nanoseconds: 3_600_000_000_000); await wait.expire() } catch { return }
    }
    return await withTaskCancellationHandler {
      let result = await wait.value()
      deadline.cancel(); await deadline.value
      return result
    } onCancel: { request.cancellation.cancel() }
  }
  func runCustom(_ runner: any BackendRoutinesArrivalCustomRunner, request: BackendRoutinesRunRequest) async -> BackendRoutinesRunOutcome {
    do {
      let task = try lock.withLock { () -> Task<BackendRoutinesRunOutcome, Never> in
        guard active, work[request.runId] == nil else { throw BackendArrivalB8Failure.busy }
        cancellations[request.runId] = request.cancellation
        customRuns[request.runId] = runner
        let task = Task { [self] in
          guard let store else { return BackendRoutinesRunOutcome(ok: false, error: "The routine owner detached.") }
          do { try store.arrivalWithExecution(self, request: request) {} }
          catch { return .init(ok: false, error: "The routine owner changed before its custom launch.") }
          do {
            let result = await runner.arrivalRun(try launchInput(request, agent: nil), lease: lease, permit: permit)
            try await runner.arrivalFenceRun(runId: request.runId, lease: lease)
            lock.withLock { work[request.runId] = nil; cancellations[request.runId] = nil; customRuns[request.runId] = nil }
            return result
          } catch { return .init(ok: false, error: "The routine's custom execution exit could not be confirmed.") }
        }
        work[request.runId] = task
        return task
      }
      return await task.value
    } catch { return .init(ok: false, error: "The routine's execution ownership is no longer available.") }
  }
  private func perform(_ request: BackendRoutinesRunRequest, agent: NativeRPCValue?, wait: BackendRoutinesArrivalReportWait) async -> BackendRoutinesRunOutcome {
    do {
      guard let store else { throw CancellationError() }
      try await scope.fence.check()
      try store.arrivalWithExecution(self, request: request) {}
      let input = try launchInput(request, agent: agent)
      let result = try await BackendRoutines21TaskWaiter.run(start: { [self] in
        switch try await tasks.start(input, lease, permit) {
        case .started(let id):
          guard !id.isEmpty else { throw BackendArrivalB8Failure.unconfirmedStart }
          lock.withLock { _ = runIDs.insert(id); returnedIDs[request.runId] = id }
          await wait.activate(id)
          return id
        case .notStarted:
          lock.withLock { _ = runIDs.remove(request.runId) }
          throw BackendArrivalB8Failure.ownerUnavailable
        }
      }, read: tasks.read, subscribe: tasks.subscribe, cancellation: request.cancellation,
        timeoutNanoseconds: agent == nil ? UInt64(BackendRoutinesCopilotRunner.runTimeoutMs * 1_000_000) : UInt64.max,
        // A failed cancellation remains in runIDs. Only the common final exit callback can clear that debt.
        stop: { [self] id in try? await tasks.fence(id, lease) })
      if let id = lock.withLock({ returnedIDs[request.runId] }) {
        try await tasks.fence(id, lease)
        lock.withLock { runIDs.remove(id); runIDs.remove(request.runId); returnedIDs[request.runId] = nil }
      }
      return result
    } catch { return .init(ok: false, error: "The routine did not finish under its current execution ownership.") }
  }
  private func launchInput(_ request: BackendRoutinesRunRequest, agent: NativeRPCValue?) throws -> BackendRoutinesLaunchInput {
      guard let store else { throw CancellationError() }
      // This is a typed task request, never an executable or a reconstructed shell command.
      let taskInput = BackendRoutines21TaskWaiter.taskInput(request: request,
        agent: agent ?? .object([.init("id", .string("@hoot"))]))
      return BackendRoutinesLaunchInput(command: "routines", args: [], cwd: request.routine.folder,
        env: [:], stdin: String(decoding: try taskInput.encodedJSON(), as: UTF8.self), cancellation: request.cancellation,
        timeoutMs: agent == nil ? BackendRoutinesCopilotRunner.runTimeoutMs : 3_600_000, arrivalPermit: permit, arrivalRequest: request, arrivalAgent: agent,
        arrivalCommit: { [weak self, weak store] operation in
          guard let self, let store else { throw CancellationError() }
          try store.arrivalWithExecution(self, request: request, operation)
        })
  }
  func fenceAndConfirmExit() async throws {
    let held = lock.withLock { () -> ([Task<BackendRoutinesRunOutcome, Never>], [BackendMCPCancellation]) in
      active = false
      return (Array(work.values), Array(cancellations.values))
    }
    for cancellation in held.1 { cancellation.cancel() }
    for task in held.0 { task.cancel() }
    let before = lock.withLock { (runIDs, customRuns) }
    for id in before.0.sorted() { try await tasks.fence(id, lease) }
    for id in before.1.keys.sorted() {
      if let runner = before.1[id] { try await runner.arrivalFenceRun(runId: id, lease: lease) }
    }
    // A late successful receipt can name an alias; drain the launch and confirm any newly learned ids too.
    for task in held.0 { _ = await task.value }
    let late = lock.withLock { runIDs.subtracting(before.0).sorted() }
    for id in late { try await tasks.fence(id, lease) }
    lock.withLock { work.removeAll(); cancellations.removeAll(); runIDs.removeAll(); returnedIDs.removeAll(); customRuns.removeAll() }
  }
}

extension BackendRoutinesService {
  /// Called only from authenticated/entitled native assembly, with the same retained task engine.
  public func arrivalBindTasks(_ tasks: BackendRoutinesArrivalTaskOwner?) { store.arrivalBindTasks(tasks) }

  public func arrivalRestoreV2(_ definition: BackendArrivalBackgroundDefinition,
    request: String, lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2? {
    guard definition.schedule?.raw["owner"].string == "routine" else { return nil }
    guard definition.schedule?.raw["routine"]["enabled"].bool == true else {
      return .init(outcome: .waiting(.disabled), fenceAndConfirmExit: nil)
    }
    do {
      let execution = try store.arrivalActivateV2(definition, request: request, lease: lease, permit: permit)
      await engine.reload()
      return .init(outcome: .running(runId: lease.leaseId), fenceAndConfirmExit: { [store, engine] in
        try await execution.fenceAndConfirmExit()
        try store.arrivalFinishV2(execution)
        await engine.reload()
      })
    } catch BackendArrivalB8Failure.ownerUnavailable {
      return .init(outcome: .waiting(.ownershipUnavailable), fenceAndConfirmExit: nil)
    } catch BackendArrivalB8Failure.busy {
      return .init(outcome: .waiting(.alreadyRunning), fenceAndConfirmExit: nil)
    }
  }
}

/// An adapter over the real registry reservation. It adds neither a root owner nor a competing lock.
public struct BackendRoutinesArrivalHistoryReservation: Sendable {
  private let commit: @Sendable (() throws -> Void) throws -> Void
  private let finish: @Sendable () async -> Void
  public init(_ owner: BackendPROJRegistry.ArrivalRootReservation) {
    commit = { operation in try owner.withCommit(operation) }
    finish = { await owner.release() }
  }
  init(commit: @escaping @Sendable (() throws -> Void) throws -> Void, release: @escaping @Sendable () async -> Void) {
    self.commit = commit; finish = release
  }
  func withCommit(_ operation: () throws -> Void) throws { try commit(operation) }
  func release() async { await finish() }
}

/// Authenticated native assembly supplies the existing dashboard and registered-root owner.
/// A restricted supplier must query those roots under the original caller before returning any locations.
public struct BackendRoutinesArrivalHistoryBinding: Sendable {
  public let subject: String
  public let device: String
  public let epoch: Int
  public let keeperDirectory: URL
  public let authority: BackendArrivalW5Browser.Authority
  public let dashboard: BackendDashboardStore
  public let locations: @Sendable (BackendArrivalB10Scope?) async throws -> [BackendArrivalDiscovery.RootLocation]
  public let required: @Sendable (BackendArrivalHistory.Category) throws -> Bool
  public let reserveLocation: (@Sendable (BackendArrivalDiscovery.RootLocation) async throws -> BackendRoutinesArrivalHistoryReservation)?
  public let scopeCheck: (@Sendable (BackendArrivalB10Scope) async throws -> Void)?
  public let scopeMutation: (@Sendable (BackendArrivalB10Scope, () throws -> Void) throws -> Void)?
  public init(subject: String, device: String, epoch: Int, keeperDirectory: URL,
    authority: BackendArrivalW5Browser.Authority, dashboard: BackendDashboardStore,
    locations: @escaping @Sendable (BackendArrivalB10Scope?) async throws -> [BackendArrivalDiscovery.RootLocation],
    required: @escaping @Sendable (BackendArrivalHistory.Category) throws -> Bool,
    reserveLocation: (@Sendable (BackendArrivalDiscovery.RootLocation) async throws -> BackendRoutinesArrivalHistoryReservation)? = nil,
    scopeCheck: (@Sendable (BackendArrivalB10Scope) async throws -> Void)? = { scope in try scope.withCurrentGrant {} },
    scopeMutation: (@Sendable (BackendArrivalB10Scope, () throws -> Void) throws -> Void)? = { scope, operation in try scope.withCurrentGrant(operation) }) {
    self.subject = subject; self.device = device; self.epoch = epoch; self.keeperDirectory = keeperDirectory
    self.authority = authority; self.dashboard = dashboard; self.locations = locations; self.required = required
    self.reserveLocation = reserveLocation; self.scopeCheck = scopeCheck; self.scopeMutation = scopeMutation
  }
}

extension BackendRoutinesService {
  /// Explicit original admission, separate from pure inventories. No report repair, runner or delivery is called.
  public func arrivalBindHistory(_ binding: BackendRoutinesArrivalHistoryBinding) async throws {
    try await binding.authority.check()
    try store.arrivalBindHistory(binding)
    try await reports.arrivalB8BindHistory(subject: binding.subject, device: binding.device, epoch: binding.epoch,
      keeperDirectory: binding.keeperDirectory, authority: binding.authority)
    try await binding.dashboard.arrivalB8BindHistory(subject: binding.subject, device: binding.device, epoch: binding.epoch,
      keeperDirectory: binding.keeperDirectory, authority: binding.authority)
    guard try binding.required(.routineReport), try binding.required(.dashboard) else { throw ArrivalFailure.unavailable }
    let roots = try await binding.locations(nil)
    try await reports.arrivalSetHistoryRoots(roots, authority: binding.authority)
    _ = try await reports.arrivalB8Capture(device: binding.device, epoch: binding.epoch,
      subject: binding.subject, authority: binding.authority)
    try await binding.dashboard.arrivalPrepareHistory(locations: roots, subject: binding.subject, authority: binding.authority)
    try await binding.authority.check()
  }

  public func arrivalHistory(lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalB7HistoryOwner {
    let binding = try store.arrivalHistoryBinding(lifetime: lifetime)
    try await binding.authority.check()
    return historyOwner(binding, scope: nil).withArrivalScope { [self] scope in
      guard scope.subject == binding.subject, scope.providers == nil,
        binding.scopeCheck != nil, binding.scopeMutation != nil else { throw BackendArrivalB8Failure.ownerUnavailable }
      return self.historyOwner(binding, scope: scope)
    }
  }

  private func historyOwner(_ binding: BackendRoutinesArrivalHistoryBinding,
    scope: BackendArrivalB10Scope?) -> BackendArrivalB7HistoryOwner {
    let store = self.store, reports = self.reports
    let authority = binding.authority, subject = binding.subject, dashboard = binding.dashboard
    let check: @Sendable () async throws -> Void = {
      try await authority.check()
      guard try store.arrivalHistoryBinding(lifetime: authority.lifetime).authority === authority else { throw CancellationError() }
      if let scope {
        guard scope.subject == subject, let checkScope = binding.scopeCheck else { throw CancellationError() }
        try await checkScope(scope)
      }
    }
    let selectedRoots: @Sendable () async throws -> [BackendArrivalDiscovery.RootLocation] = {
      try await check()
      let roots = try await binding.locations(scope)
      for root in roots {
        if let projects = scope?.projects, !projects.contains(root.projectId) { throw BackendArrivalB8Failure.changed }
        if let folders = scope?.folders,
          !folders.contains(where: { root.path == $0 || root.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/")
            || $0.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/") }) {
          throw BackendArrivalB8Failure.changed
        }
      }
      try await check()
      return roots
    }
    let allow: @Sendable (BackendArrivalHistory.Record) async throws -> Void = { record in
      try await check()
      guard [.routineReport, .dashboard].contains(record.category), record.files.isEmpty,
        try binding.required(record.category) else { throw BackendArrivalB8Failure.ownerUnavailable }
      if let scope {
        switch record.category {
        case .routineReport:
          guard let project = record.projectId, project == record.value.raw["row"]["projectId"].string,
            scope.projects?.contains(project) != false else { throw BackendArrivalB8Failure.ownerUnavailable }
          if let folders = scope.folders {
            guard !record.value.raw["row"]["folder"].isNullish else { throw BackendArrivalB8Failure.ownerUnavailable }
            let portable = try JSONDecoder().decode(PortablePath.self, from: record.value.raw["row"]["folder"].encodedJSON())
            let roots = try await selectedRoots()
            guard portable.anchor == .project, portable.projectId == project,
              let root = roots.first(where: { $0.rootId == portable.rootId && $0.projectId == project }) else { throw BackendArrivalB8Failure.changed }
            let path = portable.segments.reduce(URL(fileURLWithPath: root.path)) { $0.appendingPathComponent($1) }.path
            guard folders.contains(where: { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else { throw BackendArrivalB8Failure.changed }
          }
        case .dashboard:
          let roots = try await selectedRoots()
          guard roots.contains(where: { root in
            guard root.rootId == record.value.raw["rootId"].string, root.projectId == record.projectId else { return false }
            guard let folders = scope.folders else { return true }
            return folders.contains { root.path == $0 || root.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
          }) else {
            throw BackendArrivalB8Failure.changed
          }
        default: throw ArrivalFailure.invalidWire
        }
      }
    }
    return BackendArrivalB7HistoryOwner(categories: [.routineReport, .dashboard], inventory: {
      try await check()
      guard try binding.required(.routineReport), try binding.required(.dashboard) else { throw ArrivalFailure.unavailable }
      let roots = try await selectedRoots()
      // The report owner selects original partitions and byte ranges before reading any row bytes.
      let commit: (@Sendable (() throws -> Void) throws -> Void)? = scope.map { scope in
        { @Sendable operation in
          guard let mutation = binding.scopeMutation else { throw BackendArrivalB8Failure.ownerUnavailable }
          try mutation(scope, operation)
        }
      }
      let cut = try await BackendRoutinesArrivalHistoryMutation.$commit.withValue(commit) {
        let reportRows = try await reports.arrivalInventory(subject: subject, authority: authority, routineIDs: nil, scope: scope, locations: roots)
        let dashboardRoots = roots.filter { root in
          guard let folders = scope?.folders else { return true }
          return folders.contains { root.path == $0 || root.path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
        }
        let layouts = try await dashboard.arrivalInventory(locations: dashboardRoots, subject: subject, authority: authority, restricted: scope != nil)
        return (reportRows, layouts)
      }
      let (reportRows, layouts) = cut
      try await check()
      return .init(entries: reportRows + layouts, coverage: [
        .init(category: .routineReport, items: reportRows.count, complete: true),
        .init(category: .dashboard, items: layouts.count, complete: true)
      ])
    }, filesVerified: { record in
      try await allow(record)
      return record.files.isEmpty
    }, mergeRetaining: { restoration in
      try await allow(restoration.record)
      let commit: (@Sendable (() throws -> Void) throws -> Void)? = scope.map { scope in
        { @Sendable operation in
          guard let mutation = binding.scopeMutation else { throw BackendArrivalB8Failure.ownerUnavailable }
          try mutation(scope, operation)
        }
      }
      return try await BackendRoutinesArrivalHistoryMutation.$commit.withValue(commit) {
      switch restoration.record.category {
      case .routineReport:
        return try await reports.arrivalB8Merge(restoration, authority: authority, subject: subject,
          required: { try binding.required(.routineReport) })
      case .dashboard:
        let roots = try await selectedRoots()
        guard let root = roots.first(where: { $0.rootId == restoration.record.value.raw["rootId"].string
          && $0.projectId == restoration.record.projectId }) else { throw BackendArrivalB8Failure.changed }
        guard let reserveLocation = binding.reserveLocation else { throw BackendArrivalB8Failure.ownerUnavailable }
        let reservation = try await reserveLocation(root)
        let scopedCommit = BackendRoutinesArrivalHistoryMutation.commit
        do {
          let receipt = try await BackendRoutinesArrivalHistoryMutation.$commit.withValue({ operation in
            try reservation.withCommit {
              if let scopedCommit { try scopedCommit(operation) } else { try operation() }
            }
          }) {
            try await dashboard.arrivalB8Merge(restoration, projectPath: root.path, authority: authority,
              subject: subject, required: { try binding.required(.dashboard) })
          }
          await reservation.release()
          return receipt
        } catch { await reservation.release(); throw error }
      default: throw ArrivalFailure.invalidWire
      }
      }
    }, verify: { restoration in
      try await allow(restoration.record)
      switch restoration.record.category {
      case .routineReport:
        if let scope {
          let roots = try await selectedRoots()
          return try await BackendRoutinesArrivalHistoryMutation.$commit.withValue({ operation in
            guard let mutation = binding.scopeMutation else { throw BackendArrivalB8Failure.ownerUnavailable }
            try mutation(scope, operation)
          }) {
            let entries = try await reports.arrivalInventory(subject: subject, authority: authority, routineIDs: nil,
              scope: scope, locations: roots)
            return entries.contains(restoration.entry)
          }
        }
        return try await reports.arrivalB8Verify(restoration, subject: subject, authority: authority)
      case .dashboard:
        let roots = try await selectedRoots()
        guard let root = roots.first(where: { $0.rootId == restoration.record.value.raw["rootId"].string
          && $0.projectId == restoration.record.projectId }) else { return false }
        return try await dashboard.arrivalB8Verify(restoration, projectPath: root.path, subject: subject, authority: authority)
      default: throw ArrivalFailure.invalidWire
      }
    }, removal: { entry in
      let record = try BackendArrivalHistory.record(entry)
      try await allow(record)
      try ArrivalBrowserHistoryRecords.removal(entry)
      switch record.category {
      case .routineReport: try await reports.arrivalB8Removed(entry, subject: subject, authority: authority)
      case .dashboard: try await dashboard.arrivalB8Removed(entry, subject: subject, authority: authority)
      default: throw ArrivalFailure.invalidWire
      }
    }, changes: {
      try await check()
      let inputs = [await reports.arrivalB8Changes(), await dashboard.arrivalB8Changes()]
      let observation = BackendRoutinesArrivalHistoryObservation(inputs: inputs, check: check)
      return AsyncThrowingStream(unfolding: { try await observation.next() })
    })
  }

  /// Delegated evidence comes from the real pure owner cut, including explicit complete zeroes.
  public func arrivalHistoryEvidence(lifetime: CloudArrivalWriteLifetime) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
    let owner = try await arrivalHistory(lifetime: lifetime)
    let inventory = try await owner.inventory()
    var facts: [BackendArrivalDelegatedEvidence.Fact] = []
    for category in owner.categories.sorted(by: { $0.rawValue < $1.rawValue }) {
      let rows = try inventory.entries.filter { try BackendArrivalHistory.record($0).category == category }
      let projects = Set(rows.map(\.projectId))
      for project in projects.isEmpty ? Set<String?>([nil]) : projects {
        let entries = rows.filter { $0.projectId == project }.sorted { ($0.recordId, $0.versionId) < ($1.recordId, $1.versionId) }
        let bytes = try entries.reduce(Int64(0)) { total, entry in
          let next = total.addingReportingOverflow(entry.rawBytes.value)
          guard !next.overflow else { throw BackendArrivalB8Failure.incompleteInventory }
          return next.partialValue
        }
        facts.append(.init(sourceId: "routines-history:" + category.rawValue + ":" + (project.map { "project:" + $0 } ?? "account"),
          kind: "app-history", projectId: project, coverage: .complete(items: Int64(entries.count), bytes: bytes,
            root: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(entries)))))
      }
    }
    try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: Set(facts.map(\.sourceId)))
    return facts
  }
}

/// A cancelled pull drains precisely these two owner subscriptions before the consumer returns.
private actor BackendRoutinesArrivalHistoryObservation {
  private let stream: AsyncStream<String>
  private let output: AsyncStream<String>.Continuation
  private var iterator: AsyncStream<String>.Iterator
  private var tasks: [Task<Void, Never>]
  private let check: @Sendable () async throws -> Void
  init(inputs: [AsyncStream<String>], check: @escaping @Sendable () async throws -> Void) {
    let (stream, continuation) = AsyncStream<String>.makeStream()
    self.stream = stream; output = continuation; iterator = stream.makeAsyncIterator(); self.check = check
    tasks = inputs.map { input in Task {
      for await value in input {
        guard !Task.isCancelled else { return }
        continuation.yield(value)
      }
    } }
  }
  deinit { for task in tasks { task.cancel() }; output.finish() }
  func next() async throws -> String? {
    do {
      try await check()
      return try await withTaskCancellationHandler {
        var current = iterator
        let value = await current.next(isolation: self)
        iterator = current
        if Task.isCancelled { await stop(); throw CancellationError() }
        try await check()
        if value == nil { await stop() }
        return value
      } onCancel: { Task { await self.stop() } }
    } catch { await stop(); throw error }
  }
  func stop() async {
    let active = tasks; tasks = []
    for task in active { task.cancel() }
    output.finish()
    for task in active { await task.value }
  }
}

/// Consumed inside each actual history actor's synchronous write, under its account/attachment authority.
enum BackendRoutinesArrivalHistoryMutation {
  @TaskLocal static var commit: (@Sendable (() throws -> Void) throws -> Void)?
  static func withCommit<T>(_ operation: () throws -> T) throws -> T {
    guard let commit else { return try operation() }
    var result: Result<T, Error>?
    try commit { result = Result { try operation() } }
    guard let result else { throw BackendArrivalB8Failure.changed }
    return try result.get()
  }
}

/// The existing one-hour report deadline never cancels the agent's task (U66). Its observation remains
/// in the execution's retained work set, so the same lease fences/drains it and the real late report.
actor BackendRoutinesArrivalReportWait {
  private var runID: String?
  private var expired = false
  private var answer: BackendRoutinesRunOutcome?
  private var continuation: CheckedContinuation<BackendRoutinesRunOutcome, Never>?
  func activate(_ id: String) { runID = id; if expired { expire() } }
  func expire() {
    expired = true
    guard answer == nil, let runID else { return }
    settle(BackendRoutines21TaskWaiter.stillRunning(runID))
  }
  func complete(_ result: BackendRoutinesRunOutcome) -> Bool {
    let late = answer != nil && expired
    if answer == nil { settle(result) }
    return late
  }
  func value() async -> BackendRoutinesRunOutcome {
    if let answer { return answer }
    return await withCheckedContinuation { continuation = $0 }
  }
  private func settle(_ value: BackendRoutinesRunOutcome) {
    answer = value
    continuation?.resume(returning: value); continuation = nil
  }
}
