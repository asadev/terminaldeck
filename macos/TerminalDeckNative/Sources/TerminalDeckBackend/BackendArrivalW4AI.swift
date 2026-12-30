import Foundation
import TerminalDeckNativeCore

/// Account adapters only. Disk, secrets, bundles, installers, version keepers and the
/// WhatsApp reader remain with their existing owners. No default port opens a home.
public enum BackendArrivalW4AI {
  public static let sourceKinds: Set<String> = ["ai-settings", "ai-programs", "chats", "app-chats", "memory"]
  public static let placementKinds: Set<String> = ["ai-settings", "ai-programs", "chats", "app-chats"]
  public enum Failure: Error, Equatable, Sendable {
    case ownerBindingUnavailable, incompleteCatalog, incompleteSource, invalidEntry, notReady, busy, staleCatalog
  }
  @TaskLocal public static var mutationAuthority: Authority?

  /// Actual synchronous settings/hook writers call this under their ordinary
  /// owner exclusion. Async pre/post checks cannot guard a final disk write.
  public static func withCurrentOwnerMutation<T>(_ operation: () throws -> T) throws -> T {
    if let authority = mutationAuthority { return try authority.withMutation(operation) }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
  }

  public enum Event: Sendable {
    case sourceChanged(String)
    case installerFinished(toolId: String, operationId: UUID)
    case providerChanged
  }
  public struct Observation: Sendable {
    public let events: AsyncStream<Event>
    public let cancel: @Sendable () async -> Void
    public init(events: AsyncStream<Event>, cancel: @escaping @Sendable () async -> Void) {
      self.events = events
      self.cancel = cancel
    }
  }
  public struct ToolScope: Equatable, Sendable {
    public let subject: String
    public let revision: String
    public let providers: Set<String>
    public init(subject: String, revision: String, providers: Set<String>) {
      self.subject = subject
      self.revision = revision
      self.providers = providers
    }
  }
  public struct Snapshot: Sendable {
    public let generation: String?
    public let settings: BackendArrivalAISettings.Status
    public let programs: BackendArrivalPrograms.Snapshot
    public let signIns: BackendArrivalProgramSignIns.Snapshot
    public let rows: [BackendArrivalAppChats.SessionRow]
  }
  public struct SessionRequirements: Sendable {
    public let programs: Set<String>
    public let providers: [BackendArrivalProgramSignIns.Requirement]
    public let settingsProviders: [BackendArrivalProgramSignIns.Requirement]
    public let projectId: String?
    public init(programs: Set<String>, providers: [BackendArrivalProgramSignIns.Requirement]) {
      self.init(programs: programs, providers: providers, settingsProviders: nil, projectId: nil)
    }
    public init(programs: Set<String>, providers: [BackendArrivalProgramSignIns.Requirement],
      settingsProviders: [BackendArrivalProgramSignIns.Requirement]? = nil, projectId: String? = nil) {
      self.programs = programs
      self.providers = providers
      self.settingsProviders = settingsProviders ?? providers
      self.projectId = projectId
    }
  }

  public struct AppRoots: Sendable {
    public let roots: [BackendArrivalAppChats.Root]
    public let sourceIds: Set<String>
    public func inventory() async throws -> BackendArrivalAppChats.Inventory {
      try await BackendArrivalAppChats.inventory(roots)
    }
  }

  /// Reuse the approved I20/I08 declarations, including new-engine, drafts and
  /// HootKnowledge. I07 roots come from the provider owner, never home scanning.
  /// Identity is the existing registry's stable session/media/project identity.
  public static func appRoots(dataRoot: URL, hootRoot: URL, projects: [BackendCloudBrainProjectRoot],
    providerKnowledge: [BackendCloudBrainFilesSource],
    resolveProject: @escaping @Sendable (String, String) async -> URL?,
    identify: @escaping @Sendable (BackendArrivalAppChats.Owner, String, String) async throws -> BackendArrivalAppChats.Identity) throws -> AppRoots {
    var roots: [BackendArrivalAppChats.Root] = []
    func add(_ source: BackendCloudBrainFilesSource, owner: BackendArrivalAppChats.Owner) {
      roots.append(.init(owner: owner, source: source, identify: { try await identify(owner, source.sourceId, $0) }))
    }
    for source in BackendCloudBrainAppChats.sources(dataRoot: dataRoot, hootRoot: hootRoot) {
      switch source.sourceId {
      // rel-chats (27 Nov): task and WhatsApp conversations are Hoot's own kept folders; native drafts are the app's.
      case "hoot-chat", "hoot-tasks", "hoot-lasting": add(source, owner: .hoot)
      case "session-chats", "drafts/delivery", "drafts/outgoing", "legacy-copilot", "native-drafts": add(source, owner: .app)
      // These original files travel through the released file owner. They have no
      // conversation identity and must not close the typed chat owner's roots.
      case "project-logos", "browser-screenshots": continue
      default: throw Failure.ownerBindingUnavailable
      }
    }
    for source in BackendCloudBrainFlow.sources(dataRoot: dataRoot, hootRoot: hootRoot,
      projects: projects, resolveProject: resolveProject) {
      switch source.sourceId {
      case "flow": add(source, owner: .flow)
      case "hoot": add(source, owner: .hootKnowledge)
      case "knowledge": add(source, owner: .knowledge)
      default: throw Failure.ownerBindingUnavailable
      }
    }
    for source in providerKnowledge { add(source, owner: .providerKnowledge) }
    let ids = roots.map { $0.source.sourceId }
    guard Set(ids).count == ids.count else { throw Failure.invalidEntry }
    return .init(roots: roots, sourceIds: Set(ids))
  }

  /// The common bundle/cache owner implements these against its existing durable ranges.
  /// verify checks the staged bytes, not an echoed incoming hash. It does not place a
  /// provider file; the typed native owner below does that under its own edit/CAS lease.
  public struct Bytes: Sendable {
    public let read: @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data
    public let stage: @Sendable (ArrivalEntry) async throws -> Void
    public let write: @Sendable (ArrivalEntry, ArrivalCounter, Data) async throws -> Void
    public let verify: @Sendable (ArrivalEntry) async throws -> Void
    public let abandon: @Sendable (ArrivalEntry) async throws -> Void
    /// Releases only this attachment's staging handles/leases, even after its
    /// account fence closes. It never clears the shared durable receive cache.
    public let cancel: @Sendable () async -> Void
    public init(read: @escaping @Sendable (ArrivalEntry, ArrivalCounter, Int) async throws -> Data,
      stage: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      write: @escaping @Sendable (ArrivalEntry, ArrivalCounter, Data) async throws -> Void,
      verify: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      abandon: @escaping @Sendable (ArrivalEntry) async throws -> Void,
      cancel: @escaping @Sendable () async -> Void) {
      self.read = read
      self.stage = stage
      self.write = write
      self.verify = verify
      self.abandon = abandon
      self.cancel = cancel
    }
  }

  /// C owns stable version/parent stamps and the sealed entry format. This lane must
  /// not mint a new version on every scan or invent a second settings payload format.
  public struct Entries: Sendable {
    public let current: @Sendable () async throws -> [ArrivalEntry]
    public let settingsEntry: @Sendable (BackendArrivalAISettings.Record) async throws -> ArrivalEntry
    public let settingsRecord: @Sendable (ArrivalEntry) throws -> BackendArrivalAISettings.Record
    public let programInventory: @Sendable () async throws -> ArrivalSourceSnapshot
    public let programManifest: @Sendable (ArrivalEntry) throws -> BackendArrivalPrograms.Manifest
    public init(current: @escaping @Sendable () async throws -> [ArrivalEntry],
      settingsEntry: @escaping @Sendable (BackendArrivalAISettings.Record) async throws -> ArrivalEntry,
      settingsRecord: @escaping @Sendable (ArrivalEntry) throws -> BackendArrivalAISettings.Record,
      programInventory: @escaping @Sendable () async throws -> ArrivalSourceSnapshot,
      programManifest: @escaping @Sendable (ArrivalEntry) throws -> BackendArrivalPrograms.Manifest) {
      self.current = current
      self.settingsEntry = settingsEntry
      self.settingsRecord = settingsRecord
      self.programInventory = programInventory
      self.programManifest = programManifest
    }
  }

  public struct Owners: Sendable {
    public let settingsCapture: BackendArrivalAISettings.CapturePorts
    public let settingsPlace: BackendArrivalAISettings.PlacePorts
    public let installer: BackendCloudToolsInstallers.Arrival
    public let providerAuth: BackendArrivalProgramSignIns.Ports
    public let chatsCapture: BackendArrivalChats.CapturePorts
    public let chatsPlace: BackendArrivalChats.PlacePorts
    public let appCapture: BackendArrivalAppChats.CapturePorts
    public let appPlace: BackendArrivalAppChats.PlacePorts
    public let entries: Entries
    public let bytes: Bytes
    /// Actual local choices and marks, including on the ai-settings/program rows.
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    public let signInRequirements: @Sendable ([ArrivalEntry]) async throws -> [BackendArrivalProgramSignIns.Requirement]
    /// The existing coordinated-launch owner supplies the ACTUAL pending launch
    /// (provider/profile and required project helpers), not all installed programs.
    public let localSessionRequirements: @Sendable () async throws -> SessionRequirements
    /// The registry supplies its complete order, including failed, agent-started and old rows.
    public let sessionRows: @Sendable () async throws -> [BackendArrivalAppChats.SessionRow]
    public let whatsApp: BackendArrivalAppChats.WhatsAppPorts
    /// Holds the EXISTING session-move/single-reader ownership through the operation;
    /// supplies the actual arrived local session id. Never creates another reader.
    public let withSessionMove: @Sendable (BackendArrivalAppChats.Record,
      @escaping @Sendable (String) async throws -> Void) async throws -> Void
    public let observe: @Sendable () async throws -> Observation
    public let lifecycle: @Sendable (String) async throws -> [Event]
    public let manual: BackendArrivalComposition.ManualAccess
    public let toolScope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ToolScope
    public let report: @Sendable (Failure) async -> Void

    public init(settingsCapture: BackendArrivalAISettings.CapturePorts, settingsPlace: BackendArrivalAISettings.PlacePorts,
      installer: BackendCloudToolsInstallers.Arrival, providerAuth: BackendArrivalProgramSignIns.Ports,
      chatsCapture: BackendArrivalChats.CapturePorts, chatsPlace: BackendArrivalChats.PlacePorts,
      appCapture: BackendArrivalAppChats.CapturePorts, appPlace: BackendArrivalAppChats.PlacePorts,
      entries: Entries, bytes: Bytes,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      signInRequirements: @escaping @Sendable ([ArrivalEntry]) async throws -> [BackendArrivalProgramSignIns.Requirement],
      localSessionRequirements: @escaping @Sendable () async throws -> SessionRequirements,
      sessionRows: @escaping @Sendable () async throws -> [BackendArrivalAppChats.SessionRow],
      whatsApp: BackendArrivalAppChats.WhatsAppPorts,
      withSessionMove: @escaping @Sendable (BackendArrivalAppChats.Record,
        @escaping @Sendable (String) async throws -> Void) async throws -> Void,
      observe: @escaping @Sendable () async throws -> Observation,
      lifecycle: @escaping @Sendable (String) async throws -> [Event], manual: BackendArrivalComposition.ManualAccess,
      toolScope: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ToolScope,
      report: @escaping @Sendable (Failure) async -> Void) {
      self.settingsCapture = settingsCapture
      self.settingsPlace = settingsPlace
      self.installer = installer
      self.providerAuth = providerAuth
      self.chatsCapture = chatsCapture
      self.chatsPlace = chatsPlace
      self.appCapture = appCapture
      self.appPlace = appPlace
      self.entries = entries
      self.bytes = bytes
      self.disposition = disposition
      self.signInRequirements = signInRequirements
      self.localSessionRequirements = localSessionRequirements
      self.sessionRows = sessionRows
      self.whatsApp = whatsApp
      self.withSessionMove = withSessionMove
      self.observe = observe
      self.lifecycle = lifecycle
      self.manual = manual
      self.toolScope = toolScope
      self.report = report
    }
  }

  /// Passed into actual owner binding, as well as installed as the existing TaskLocal.
  /// An async precheck alone is insufficient: every atomic writer must call
  /// withMutation at its final mutation while holding its own lease. That checks
  /// both the SAME account lifetime and this attachment's stop fence.
  public struct Authority: Sendable {
    public let subject: String
    public let deviceId: String
    public let lifetime: CloudArrivalWriteLifetime
    private let current: @Sendable () async throws -> Void
    private let active = CloudArrivalWriteLifetime()
    private let id = UUID()
    @TaskLocal private static var held: UUID?
    public init(subject: String, deviceId: String, lifetime: CloudArrivalWriteLifetime,
      check: @escaping @Sendable () async throws -> Void) {
      self.subject = subject
      self.deviceId = deviceId
      self.lifetime = lifetime
      current = check
    }
    public func check() async throws {
      try checkSynchronous()
      try await current()
      try checkSynchronous()
    }
    public func checkSynchronous() throws {
      try Task.checkCancellation()
      try active.check()
      try lifetime.check()
    }
    public func call<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
      try await check()
      let result = try await BackendArrivalW4AI.$mutationAuthority.withValue(self) {
        try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
          try await operation()
        }
      }
      try await check()
      return result
    }
    /// Called INSIDE the existing owner's edit lease at its synchronous final
    /// mutation. Lane stop and account revocation cannot cross that mutation.
    public func withMutation<T>(_ operation: () throws -> T) throws -> T {
      if Self.held == id {
        try Task.checkCancellation()
        if let keys = BackendArrivalW3Keys.mutationAuthority {
          guard keys.account === lifetime else { throw Failure.ownerBindingUnavailable }
          return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
        }
        return try operation()
      }
      if let keys = BackendArrivalW3Keys.mutationAuthority {
        guard keys.account === lifetime else { throw Failure.ownerBindingUnavailable }
        return try BackendArrivalW3Keys.withCurrentOwnerMutation { try withActiveMutation(operation) }
      }
      return try lifetime.withMutation { try withActiveMutation(operation) }
    }
    private func withActiveMutation<T>(_ operation: () throws -> T) throws -> T {
      try active.withMutation {
        try Self.$held.withValue(id) { try BackendArrivalW4AI.$mutationAuthority.withValue(self, operation: operation) }
      }
    }
    /// Used only inside B1's real withPlacement synchronous callback, where the
    /// identical account lifetime is already held. Avoid re-locking NSLock.
    public func withAttachmentMutation<T>(under account: CloudArrivalWriteLifetime,
      _ operation: () throws -> T) throws -> T {
      guard account === lifetime else { throw Failure.ownerBindingUnavailable }
      if Self.held == id {
        try Task.checkCancellation()
        if let keys = BackendArrivalW3Keys.mutationAuthority {
          guard keys.account === account else { throw Failure.ownerBindingUnavailable }
          return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
        }
        return try operation()
      }
      if let keys = BackendArrivalW3Keys.mutationAuthority {
        guard keys.account === account else { throw Failure.ownerBindingUnavailable }
        // The real file callback already holds this exact account. W3 acquires
        // only its attachment; W4 then acquires its own attachment, without await.
        return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount {
          try withActiveMutation(operation)
        }
      }
      return try withActiveMutation(operation)
    }
    public func stop() { active.invalidate() }
  }

  public actor Runtime: ArrivalSourcePort, ArrivalPlacementPort {
    private struct Key: Hashable, Sendable {
      let kind: String
      let record: String
      let version: String
      init(_ entry: ArrivalEntry) { kind = entry.kind; record = entry.recordId; version = entry.versionId }
    }
    public let authority: Authority
    public let settings = BackendArrivalAISettings()
    public let programs: BackendArrivalPrograms
    public let signIns: BackendArrivalProgramSignIns
    private let owners: Owners
    private let brainEpoch: Int
    private let settingsCapture: BackendArrivalAISettings.CapturePorts
    private let chatsCapture: BackendArrivalChats.CapturePorts
    private let appCapture: BackendArrivalAppChats.CapturePorts
    private let settingsPlace: BackendArrivalAISettings.PlacePorts
    private let chatsPlace: BackendArrivalChats.PlacePorts
    private let appPlace: BackendArrivalAppChats.PlacePorts
    private let sourceChanged: @Sendable (String) async -> Void
    private let changed: @Sendable (Snapshot) async -> Void
    private var generation: String?
    private var selected: [Key: ArrivalEntry] = [:]
    private var settingsSnapshot = BackendArrivalAISettings.Snapshot(records: [], complete: false)
    private var requirements: [BackendArrivalProgramSignIns.Requirement] = []
    private var rows: [BackendArrivalAppChats.SessionRow] = []
    private var staged: Set<Key> = []
    private var working: Set<Key> = []
    private var selecting = false
    private var observation: Observation?
    private var observing: Task<Void, Never>?
    private var actions: [UUID: Task<Void, Error>] = [:]
    private var starting = false
    private var observationStart: Task<Observation, Error>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopped = false
    private var stopDrained = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    public init(authority: Authority, platform: String, toolsRoot: URL, brainEpoch: Int, owners: Owners,
      sourceChanged: @escaping @Sendable (String) async -> Void,
      changed: @escaping @Sendable (Snapshot) async -> Void) throws {
      self.authority = authority
      self.owners = owners
      guard brainEpoch > 0 else { throw Failure.ownerBindingUnavailable }
      self.brainEpoch = brainEpoch
      self.sourceChanged = sourceChanged
      self.changed = changed
      settingsCapture = Self.guarded(owners.settingsCapture, authority)
      chatsCapture = Self.guarded(owners.chatsCapture, authority)
      appCapture = Self.guarded(owners.appCapture, authority)
      settingsPlace = Self.guarded(owners.settingsPlace, authority)
      chatsPlace = Self.guarded(owners.chatsPlace, authority)
      appPlace = Self.guarded(owners.appPlace, authority)
      let install = BackendCloudToolsInstallers.arrival(owners.installer)
      programs = try BackendArrivalPrograms(platform: platform, appToolsRoot: toolsRoot, ports: .init(
        disposition: { manifest in try await authority.call { try await install.disposition(manifest) } },
        resolveOfficial: { manifest, platform in try await authority.call { try await install.resolveOfficial(manifest, platform) } },
        inspect: { request in try await authority.call { try await install.inspect(request) } },
        authorize: { request, context in try await authority.call { try await install.authorize(request, context) } },
        osConsent: { request in try await authority.call { try await install.osConsent(request) } },
        stageVerified: { request in try await authority.call { try await install.stageVerified(request) } },
        install: { request, artifact in try await authority.call { try await install.install(request, artifact) } },
        changed: { snapshot in
          do { try await authority.check(); await install.changed(snapshot) }
          catch is CancellationError { return }
          catch { await owners.report(.notReady) }
        }))
      let auth = owners.providerAuth
      let openWithContext: (@Sendable (BackendArrivalProgramSignIns.Requirement, NativeRPCContext?) async throws -> Void)?
      if let open = auth.openProviderSignInWithContext {
        openWithContext = { requirement, rpc in try await authority.call { try await open(requirement, rpc) } }
      } else { openWithContext = nil }
      let inspectWithContext: (@Sendable (BackendArrivalProgramSignIns.Requirement, NativeRPCContext?) async throws -> BackendArrivalProgramSignIns.Inspection)?
      if let inspect = auth.inspectWithContext {
        inspectWithContext = { requirement, rpc in try await authority.call { try await inspect(requirement, rpc) } }
      } else { inspectWithContext = nil }
      signIns = try BackendArrivalProgramSignIns(deviceId: authority.deviceId, ports: .init(
        inspect: { requirement in try await authority.call { try await auth.inspect(requirement) } },
        authorize: { requirement, context in try await authority.call { try await auth.authorize(requirement, context) } },
        openProviderSignIn: { requirement in try await authority.call { try await auth.openProviderSignIn(requirement) } },
        changed: { snapshot in
          do { try await authority.check(); await auth.changed(snapshot) }
          catch is CancellationError { return }
          catch { await owners.report(.notReady) }
        }, openProviderSignInWithContext: openWithContext, inspectWithContext: inspectWithContext))
    }

    public nonisolated func attachment(
      perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Void,
      detach: @escaping @Sendable () async -> Void = {}) -> BackendArrivalComposition.Attachment {
      .init(id: "w4", sourceKinds: BackendArrivalW4AI.sourceKinds, placementKinds: BackendArrivalW4AI.placementKinds,
        payloadTypes: ["app-chat-2"], source: self, placement: self,
        disposition: { entry in
          guard Self.owns(entry) else { return nil }
          return try await self.disposition(entry)
        }, start: { try await self.start() }, event: { try await self.event($0) },
        catalog: { try await self.catalog($0, result: $1) },
        beforeLocalSession: { try await self.beforeLocalSession() },
        action: { try await self.action($0, context: $1) },
        manual: guardedManual(), tools: { try await self.tools(access: $0, perform: perform) },
        stop: { await self.stop(); await detach() })
    }

    public func start() async throws {
      try await authority.check()
      guard !stopped else { throw CancellationError() }
      guard observation == nil, !starting else { return }
      starting = true
      let observe = owners.observe
      let acquisition = Task { try await observe() }
      observationStart = acquisition
      defer {
        observationStart = nil
        starting = false
        let waiters = startWaiters
        startWaiters = []
        for waiter in waiters { waiter.resume() }
      }
      let made = try await withTaskCancellationHandler { try await acquisition.value }
        onCancel: { acquisition.cancel() }
      do { try await authority.check(); guard !stopped else { throw CancellationError() } }
      catch { await made.cancel(); throw error }
      observation = made
      observing = Task { [weak self] in
        for await event in made.events {
          guard !Task.isCancelled, let self else { return }
          do { try await self.handle(event) }
          catch is CancellationError { return }
          catch { await self.reportFailure() }
        }
      }
    }

    public func stop() async {
      if stopped {
        if !stopDrained { await withCheckedContinuation { stopWaiters.append($0) } }
        return
      }
      stopped = true
      authority.stop()
      generation = nil
      let observation = observation, task = observing
      self.observation = nil
      observing = nil
      task?.cancel()
      observationStart?.cancel()
      let actions = Array(self.actions.values)
      self.actions = [:]
      for action in actions { action.cancel() }
      await observation?.cancel()
      // Acquisition may have subscribed before returning its handle. Its start
      // path cancels/drains that exact late handle before retirement completes.
      if starting { await withCheckedContinuation { startWaiters.append($0) } }
      await owners.bytes.cancel()
      await task?.value
      for action in actions {
        do { try await action.value }
        catch is CancellationError { continue }
        catch { await owners.report(.notReady) }
      }
      rows = []
      selected = [:]
      staged = []
      stopDrained = true
      let waiters = stopWaiters
      stopWaiters = []
      for waiter in waiters { waiter.resume() }
    }

    private func reportFailure() async {
      guard !stopped else { return }
      await owners.report(.notReady)
    }

    public func event(_ type: String) async throws {
      let events = try await authority.call { try await self.owners.lifecycle(type) }
      for event in events { try await handle(event) }
    }

    private func handle(_ event: Event) async throws {
      try await authority.check()
      switch event {
      case .sourceChanged(let kind):
        guard BackendArrivalW4AI.sourceKinds.contains(kind) else { throw Failure.invalidEntry }
        await sourceChanged(kind)
      case .installerFinished(let toolId, let operationId):
        _ = try await programs.installerDidFinish(toolId: toolId, operationId: operationId)
        try await refreshAuth()
        await sourceChanged("ai-programs")
      case .providerChanged:
        try await refreshAuth()
      }
      try await publishSnapshot()
    }

    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await authority.check()
      guard BackendArrivalW4AI.sourceKinds.contains(kind) else { throw Failure.invalidEntry }
      let prior = try await authority.call { try await self.owners.entries.current() }
      guard prior.allSatisfy({ Self.owns($0) && $0.removed == nil }) else { throw Failure.invalidEntry }
      let entries: [ArrivalEntry]
      switch kind {
      case "ai-settings":
        let old = try prior.filter { $0.kind == kind }.map(owners.entries.settingsRecord)
        let snapshot = try await authority.call {
          try await BackendArrivalAISettings.capture(previous: old, by: self.authority.deviceId,
            at: Int64(Date().timeIntervalSince1970 * 1000), ports: self.settingsCapture)
        }
        var captured: [ArrivalEntry] = []
        for record in snapshot.records {
          captured.append(try await authority.call { try await self.owners.entries.settingsEntry(record) })
        }
        entries = captured
      case "ai-programs":
        let snapshot = try await authority.call { try await self.owners.entries.programInventory() }
        guard snapshot.scanComplete else { throw Failure.incompleteSource }
        var captured: [ArrivalEntry] = []
        for try await entry in snapshot.entries { try await authority.check(); captured.append(entry) }
        // A shorter observation is not a delete. Explicit removals stay with W8/C.
        entries = Self.preserving(prior.filter { $0.kind == kind }, captured)
      case "chats":
        let old = try prior.filter { $0.kind == kind }.map(BackendArrivalChats.decode)
        let snapshot = try await authority.call {
          try await BackendArrivalChats.capture(previous: old, by: self.authority.deviceId,
            keyEpoch: self.brainEpoch, ports: self.chatsCapture)
        }
        guard snapshot.complete, snapshot.waiting.isEmpty else { throw Failure.incompleteSource }
        entries = try snapshot.records.map { try $0.entry() }
      case "app-chats", "memory":
        let old = try prior.filter { $0.payloadType == "app-chat-2" }.map(BackendArrivalAppChats.decode)
        let snapshot = try await authority.call {
          try await BackendArrivalAppChats.capture(previous: old, by: self.authority.deviceId,
            keyEpoch: self.brainEpoch, ports: self.appCapture)
        }
        guard snapshot.complete, snapshot.waiting.isEmpty else { throw Failure.incompleteSource }
        entries = try snapshot.records.map { try $0.entry() }.filter { $0.kind == kind }
      default: throw Failure.invalidEntry
      }
      try await authority.check()
      guard entries.allSatisfy({ Self.owns($0) && $0.kind == kind && $0.removed == nil }) else { throw Failure.invalidEntry }
      for entry in entries { try entry.validate() }
      let scoped = entries.filter { $0.projectId == projectId }
      return .init(scanComplete: true, entries: AsyncThrowingStream { continuation in
        for entry in scoped { continuation.yield(entry) }
        continuation.finish()
      })
    }

    private nonisolated static func preserving(_ old: [ArrivalEntry], _ captured: [ArrivalEntry]) -> [ArrivalEntry] {
      let ids = Set(captured.map(\.recordId))
      return captured + old.filter { !ids.contains($0.recordId) }
    }

    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      guard Self.owns(entry), entry.removed == nil, maximumBytes > 0,
        maximumBytes <= CloudArrivalBundle.readBufferBytes, offset.value <= entry.rawBytes.value else { throw Failure.invalidEntry }
      let data = try await authority.call { try await self.owners.bytes.read(entry, offset, maximumBytes) }
      guard data.count <= maximumBytes, Int64(data.count) <= entry.rawBytes.value - offset.value,
        !data.isEmpty || offset.value == entry.rawBytes.value else { throw Failure.incompleteSource }
      return data
    }

    public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      guard index.projectId == nil else { return }
      if result == nil {
        try await select(generation: String(index.generation.value), complete: index.scanComplete && index.inventory.complete,
          kinds: Set(index.inventory.kinds.map(\.kind)), entries: index.entries)
      } else {
        guard generation == String(index.generation.value) else { throw Failure.staleCatalog }
        try await refreshAuth()
        try await refreshRows()
        try await publishSnapshot()
      }
    }

    /// Internal entry point for synthetic catalog fixtures; production accepts only a
    /// verified index. Kinds include explicit zero coverage, not merely present files.
    func select(generation: String, complete: Bool, kinds: Set<String>, entries: [ArrivalEntry]) async throws {
      try await authority.check()
      guard !selecting, working.isEmpty else { throw Failure.busy }
      selecting = true
      defer { selecting = false }
      // Invalidate readiness before any fallible decode or owner await.
      self.generation = nil
      selected = [:]
      staged = []
      rows = []
      guard complete, !generation.isEmpty, BackendArrivalW4AI.sourceKinds.isSubset(of: kinds) else { throw Failure.incompleteCatalog }
      let active = entries.filter { Self.owns($0) && $0.removed == nil }
      guard Set(active.map(Key.init)).count == active.count else { throw Failure.invalidEntry }
      var required: [ArrivalEntry] = []
      for entry in active {
        if try await authority.call({ try await self.owners.disposition(entry) }) == .required { required.append(entry) }
      }
      let settingsRecords = try required.filter { $0.kind == "ai-settings" }.map(owners.entries.settingsRecord)
      for record in settingsRecords { try BackendArrivalAISettings.validate(record) }
      let manifests = try required.filter { $0.kind == "ai-programs" }.map(owners.entries.programManifest)
      let auth = try await authority.call { [required] in try await self.owners.signInRequirements(required) }
      try await settings.begin(generation: generation, requirements: settingsRecords.filter(\.beforeSession).map {
        .init(recordId: $0.recordId, provider: $0.provider, profileId: $0.profileId)
      })
      try await programs.begin(generation: generation, manifests: manifests)
      try await signIns.begin(generation: generation, requirements: auth)
      try await authority.check()
      settingsSnapshot = .init(records: settingsRecords, complete: true)
      if settingsRecords.isEmpty { _ = try await settings.place(settingsSnapshot, generation: generation, ports: settingsPlace) }
      requirements = auth
      selected = Dictionary(uniqueKeysWithValues: active.map { (Key($0), $0) })
      self.generation = generation
      selecting = false
      try await refreshAuth()
      try await refreshRows()
      try await publishSnapshot()
    }

    public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
      try await authority.call { try await self.owners.disposition(entry) }
    }

    private func requireSelected(_ entry: ArrivalEntry) async throws {
      try await authority.check()
      guard !selecting, generation != nil, selected[Key(entry)] == entry,
        entry.removed == nil, Self.owns(entry) else { throw Failure.staleCatalog }
      let expected = generation
      guard try await disposition(entry) == .required else { throw Failure.notReady }
      guard generation == expected, !selecting, selected[Key(entry)] == entry else { throw Failure.staleCatalog }
    }

    public func stage(entry: ArrivalEntry) async throws {
      try await requireSelected(entry)
      let key = Key(entry)
      guard !staged.contains(key), !working.contains(key) else { throw Failure.busy }
      working.insert(key)
      defer { working.remove(key) }
      try await authority.call { try await self.owners.bytes.stage(entry) }
      try await requireSelected(entry)
      staged.insert(key)
    }

    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await requireSelected(entry)
      let key = Key(entry)
      guard staged.contains(key), !working.contains(key), offset.value <= entry.rawBytes.value,
        !bytes.isEmpty, bytes.count <= CloudArrivalBundle.maximumFileSliceBytes,
        Int64(bytes.count) <= entry.rawBytes.value - offset.value else { throw Failure.invalidEntry }
      working.insert(key)
      defer { working.remove(key) }
      try await authority.call { try await self.owners.bytes.write(entry, offset, bytes) }
      try await requireSelected(entry)
    }

    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await requireSelected(entry)
      let key = Key(entry)
      guard staged.contains(key), working.insert(key).inserted else { throw Failure.busy }
      defer { working.remove(key) }
      try await authority.call { try await self.owners.bytes.verify(entry) }
      try await requireSelected(entry)
      switch entry.kind {
      case "ai-settings":
        guard let generation else { throw Failure.notReady }
        let result = try await settings.place(settingsSnapshot, generation: generation, ports: settingsPlace)
        let record = try owners.entries.settingsRecord(entry)
        guard result.verifiedRecords.contains(where: { $0.recordId == record.recordId }) else { throw Failure.notReady }
      case "ai-programs":
        let manifest = try owners.entries.programManifest(entry)
        var status = try await programs.verify(toolId: manifest.toolId)
        if status.state != .ready { status = try await programs.install(toolId: manifest.toolId, expectedManifest: manifest) }
        guard status.state == .ready else { throw Failure.notReady }
      case "chats":
        let result = try await BackendArrivalChats.place(BackendArrivalChats.decode(entry), ports: chatsPlace)
        guard case .verified = result else { throw Failure.notReady }
      case "app-chats", "memory":
        let record = try BackendArrivalAppChats.decode(entry)
        let result = try await BackendArrivalAppChats.place(record, ports: appPlace)
        guard case .verified = result else { throw Failure.notReady }
        if !record.identity.whatsapp.isEmpty {
          let auth = authority, ports = Self.guarded(owners.whatsApp, authority)
          try await authority.call {
            try await self.owners.withSessionMove(record) { localId in
              try await auth.check()
              try await BackendArrivalAppChats.handoff(record, localSessionId: localId, ports: ports)
              try await auth.check()
            }
          }
        }
      default: throw Failure.invalidEntry
      }
      try await requireSelected(entry)
      staged.remove(key)
      try await refreshAuth()
      try await refreshRows()
      try await publishSnapshot()
      return .init(recordId: entry.recordId, versionId: entry.versionId,
        rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }

    public func abandon(entry: ArrivalEntry) async throws {
      staged.remove(Key(entry))
      // Cleanup is account-owned too; an old account cannot open a new owner's cache.
      try await authority.call { try await self.owners.bytes.abandon(entry) }
    }

    public func beforeLocalSession() async throws {
      try await authority.check()
      guard !selecting, generation != nil else { throw Failure.notReady }
      let expected = generation
      guard let expected else { throw Failure.notReady }
      let needed = try await authority.call { try await self.owners.localSessionRequirements() }
      let knownPrograms = Set(await programs.status().programs.map(\.toolId))
      guard needed.programs.isSubset(of: knownPrograms),
        Set(needed.providers).isSubset(of: Set(requirements)),
        Set(needed.providers.map(\.provider)).isSubset(of: needed.programs) else { throw Failure.notReady }
      let requiredSettings = BackendArrivalW4AI.requiredSettings(settingsSnapshot, for: needed)
      for key in working {
        if key.kind == "ai-settings", requiredSettings.contains(key.record) { throw Failure.notReady }
        if key.kind == "ai-programs", let entry = selected[key],
          needed.programs.contains(try owners.entries.programManifest(entry).toolId) { throw Failure.notReady }
      }
      _ = try await settings.place(settingsSnapshot, generation: expected, recordIds: requiredSettings, ports: settingsPlace)
      for toolId in needed.programs.sorted() { _ = try await programs.verify(toolId: toolId) }
      for requirement in needed.providers { _ = try await signIns.refresh(requirement) }
      let snapshot = await snapshot()
      let requiredStatus = await settings.status(recordIds: requiredSettings)
      try await authority.check()
      guard generation == expected, requiredStatus.ready,
        snapshot.programs.inventoryKnown, snapshot.signIns.inventoryKnown,
        snapshot.programs.programs.filter({ needed.programs.contains($0.toolId) }).allSatisfy({ $0.state == .ready }) else {
        throw Failure.notReady
      }
      for requirement in needed.providers {
        try await signIns.beforeFirstLocalSession(provider: requirement.provider, profileId: requirement.profileId)
      }
      try await authority.check()
      guard generation == expected, !selecting else { throw Failure.staleCatalog }
    }

    public func action(_ action: ArrivalPageAction, context: NativeRPCContext?) async throws -> Bool {
      guard case .providerSignIn(let provider) = action else { return false }
      try await authority.check()
      guard !selecting, generation != nil else { throw Failure.notReady }
      let expected = generation
      let matching = requirements.filter { $0.provider == provider }
      guard !matching.isEmpty else { throw BackendArrivalProgramSignIns.Failure.unknownProvider }
      for requirement in matching {
        _ = try await signIns.signIn(requirement, context: context)
        try await authority.check()
        guard generation == expected, !selecting else { throw Failure.staleCatalog }
      }
      try await publishSnapshot()
      return true
    }

    private func refreshAuth() async throws {
      guard generation != nil else { return }
      let expected = generation
      for requirement in requirements {
        _ = try await signIns.refresh(requirement)
        try await authority.check()
        guard generation == expected, !selecting else { throw Failure.staleCatalog }
      }
    }

    private func refreshRows() async throws {
      let expected = generation
      let supplied = try await authority.call { try await self.owners.sessionRows() }
      let valid = try BackendArrivalAppChats.sessionRows(supplied)
      guard generation == expected else { throw Failure.staleCatalog }
      rows = valid
    }

    public func snapshot() async -> Snapshot {
      .init(generation: generation, settings: await settings.status(), programs: await programs.status(),
        signIns: await signIns.status(), rows: rows)
    }

    private func publishSnapshot() async throws {
      try await authority.check()
      let current = await snapshot()
      try await authority.check()
      await changed(current)
    }

    public nonisolated static func owns(_ entry: ArrivalEntry) -> Bool {
      BackendArrivalW4AI.placementKinds.contains(entry.kind) || (entry.kind == "memory" && entry.payloadType == "app-chat-2")
    }

    private nonisolated func guardedManual() -> BackendArrivalComposition.ManualAccess {
      let authority = authority, manual = owners.manual
      return .init(owners: { try await authority.call { try await manual.owners() } },
        contents: { try await authority.call { try await manual.contents() } },
        open: { id, version in try await authority.call { try await manual.open(id, version) } },
        useVersion: { id, version in try await authority.call { try await manual.useVersion(id, version) } })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalAISettings.PlacePorts, _ auth: Authority)
      -> BackendArrivalAISettings.PlacePorts {
      .init(paths: ports.paths, current: { id in try await auth.call { try await ports.current(id) } },
        unlock: { id in try await auth.call { try await ports.unlock(id) } },
        instanceHook: { id in try await auth.call { try await ports.instanceHook(id) } },
        commit: { placement in try await auth.call { try await ports.commit(placement) } },
        readBack: { placement in try await auth.call { try await ports.readBack(placement) } },
        asset: { placement in try await auth.call { try await ports.asset(placement) } },
        readAsset: { placement in try await auth.call { try await ports.readAsset(placement) } })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalAISettings.CapturePorts, _ auth: Authority)
      -> BackendArrivalAISettings.CapturePorts {
      .init(inventory: { try await auth.call { try await ports.inventory() } },
        read: { source in try await auth.call { try await ports.read(source) } },
        disposition: { id in try await auth.call { try await ports.disposition(id) } },
        lock: { input in try await auth.call { try await ports.lock(input) } },
        asset: { source in try await auth.call { try await ports.asset(source) } }, paths: ports.paths)
    }

    private nonisolated static func guarded(_ ports: BackendArrivalChats.CapturePorts, _ auth: Authority)
      -> BackendArrivalChats.CapturePorts {
      .init(paths: ports.paths, inventory: { try await auth.call { try await ports.inventory() } },
        disposition: { id in try await auth.call { try await ports.disposition(id) } },
        open: { source in try auth.checkSynchronous(); return try ports.open(source) },
        store: { source, version, raw, offset, length, hash in
          try await auth.call { try await ports.store(source, version, raw, offset, length, hash) }
        })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalAppChats.CapturePorts, _ auth: Authority)
      -> BackendArrivalAppChats.CapturePorts {
      .init(paths: ports.paths, sourceIds: ports.sourceIds,
        inventory: { try await auth.call { try await ports.inventory() } },
        disposition: { id in try await auth.call { try await ports.disposition(id) } },
        store: { source, version, raw, offset, length, hash in
          try await auth.call { try await ports.store(source, version, raw, offset, length, hash) }
        })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalChats.PlacePorts, _ auth: Authority)
      -> BackendArrivalChats.PlacePorts {
      .init(paths: ports.paths, disposition: { record in try await auth.call { try await ports.disposition(record) } },
        target: { record in try await auth.call { try await ports.target(record) } },
        raw: { record in try await auth.call { try await ports.raw(record) } },
        retain: { record in try await auth.call { try await ports.retain(record) } },
        commit: { plan in try await auth.call { try await ports.commit(plan) } },
        readBack: { plan in try await auth.call { try await ports.readBack(plan) } })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalAppChats.PlacePorts, _ auth: Authority)
      -> BackendArrivalAppChats.PlacePorts {
      .init(paths: ports.paths, disposition: { record in try await auth.call { try await ports.disposition(record) } },
        raw: { record in try await auth.call { try await ports.raw(record) } },
        retain: { record in try await auth.call { try await ports.retain(record) } },
        target: { record in try await auth.call { try await ports.target(record) } },
        commit: { plan in try await auth.call { try await ports.commit(plan) } },
        readBack: { plan in try await auth.call { try await ports.readBack(plan) } })
    }

    private nonisolated static func guarded(_ ports: BackendArrivalAppChats.WhatsAppPorts, _ auth: Authority)
      -> BackendArrivalAppChats.WhatsAppPorts {
      .init(merge: { record, at in try await auth.call { try await ports.merge(record, at) } },
        sessionArrived: { cloud, local, name in try await auth.call { try await ports.sessionArrived(cloud, local, name) } },
        readBack: { id in try await auth.call { try await ports.readBack(id) } })
    }

    public func tools(access: BackendDeckToolsAppAccess,
      perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Void) throws -> [BackendDeckToolsDefinition] {
      try ["cloud.arrival.ai.status", "cloud.arrival.ai.sign_in"].map { id in
        let mutation = id.hasSuffix("sign_in")
        let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
          description: mutation ? "Open a required provider sign-in." : "Read AI setup and remaining sign-ins.",
          inputSchema: .object([.init("type", .string("object")), .init("properties", .object([
            .init("provider", .object([.init("type", .string("string")), .init("minLength", .number(1))]))
          ])), .init("required", .array(mutation ? [.string("provider")] : [])), .init("additionalProperties", .bool(false))]),
          tier: mutation ? .act : .read)
        return BackendDeckToolsDefinition(spec: spec, title: mutation ? "Provider sign-in" : "AI setup") { context, args in
          try await self.invoke(spec: spec, args: args, context: context, access: access, perform: perform)
        }
      }
    }

    private func invoke(spec: BackendMCPTool, args: NativeRPCValue, context: BackendMCPCallContext,
      access: BackendDeckToolsAppAccess,
      perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Void) async throws -> BackendMCPToolReply {
      let mutation = spec.id.hasSuffix("sign_in"), tier: BackendMCPTier = spec.id.hasSuffix("sign_in") ? .act : .read
      guard context.allowedTools.contains(spec.id) || context.allowedTools.contains(spec.wireName),
        context.allowedTiers.contains(tier) else { throw Failure.notReady }
      try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: args)
      try cancelled(context)
      _ = try await access.caller(context)
      let scope = try await authority.call { try await self.owners.toolScope(context, args) }
      guard scope.subject == authority.subject, !scope.revision.isEmpty,
        args["provider"].string.map({ scope.providers.contains($0) }) ?? !mutation else { throw Failure.notReady }
      try await access.authorize(context, spec.id, args, tier, mutation ? "Open provider sign-in" : "Read AI setup", mutation)
      try cancelled(context)
      guard try await authority.call({ try await self.owners.toolScope(context, args) }) == scope else { throw Failure.staleCatalog }
      let output: NativeRPCValue
      if mutation {
        let provider = try args["provider"].requireString("provider", nonempty: true)
        let rpc = try await access.rpc(context)
        try cancelled(context)
        try await authority.check()
        // The one frozen dispatcher, with the original approved RPC scope, never nil.
        let id = UUID()
        let task = Task { try await perform(.providerSignIn(provider: provider), rpc) }
        actions[id] = task
        let observation = context.cancellation.observe { task.cancel() }
        defer {
          context.cancellation.removeObserver(observation)
          actions[id] = nil
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        output = .object([.init("requested", .bool(true))])
      } else {
        let snapshot = await snapshot()
        try cancelled(context)
        var settingsRows: [NativeRPCValue] = []
        for provider in scope.providers.sorted() {
          let status = await settings.status(provider: provider)
          settingsRows.append(.object([.init("provider", .string(provider)), .init("ready", .bool(status.ready))]))
        }
        let programs = snapshot.programs.programs.filter { scope.providers.contains($0.toolId) }
        let signIns = snapshot.signIns.rows.filter { scope.providers.contains($0.provider) }
        output = .object([
          .init("generation", snapshot.generation.map(NativeRPCValue.string) ?? .null),
          .init("settings", .array(settingsRows)),
          .init("programs", .array(programs.map { .object([.init("provider", .string($0.toolId)), .init("state", .string($0.state.rawValue))]) })),
          .init("signIns", .array(signIns.map { .object([.init("provider", .string($0.provider)), .init("profile", .string($0.profileId))]) }))
        ])
      }
      try cancelled(context)
      try await authority.check()
      try await access.record(context, spec.id, args, .object([.init("operation", .string(spec.id))]))
      return .value(output)
    }

    private func cancelled(_ context: BackendMCPCallContext) throws {
      try Task.checkCancellation()
      if context.cancellation.isCancelled { throw CancellationError() }
    }
  }
}

extension BackendArrivalW4AI {
  public static func requiredSettings(_ snapshot: BackendArrivalAISettings.Snapshot,
    for needed: SessionRequirements) -> Set<String> {
    let profiles = Set(needed.settingsProviders)
    return Set(snapshot.records.filter { record in
      guard record.beforeSession else { return false }
      if record.provider == "agents" {
        return !needed.settingsProviders.isEmpty && (record.scope != .project || record.files.first?.projectId == needed.projectId)
      }
      if record.scope == .project {
        return record.files.first?.projectId == needed.projectId && needed.settingsProviders.contains { $0.provider == record.provider }
      }
      return profiles.contains(.init(provider: record.provider, profileId: record.profileId))
    }.map(\.recordId))
  }

  /// One W4 observation combines existing owners' events. Cancellation removes
  /// their subscriptions and drains every forwarder; no lifecycle polling/pump.
  public static func observations(_ contributions: [Observation]) -> Observation {
    let stream = AsyncStream<Event>.makeStream()
    let tasks = contributions.map { contribution in
      Task {
        for await event in contribution.events {
          if Task.isCancelled { return }
          stream.continuation.yield(event)
        }
      }
    }
    return .init(events: stream.stream, cancel: {
      for task in tasks { task.cancel() }
      for contribution in contributions { await contribution.cancel() }
      for task in tasks { await task.value }
      stream.continuation.finish()
    })
  }

  /// This is only the person manager's owner map. It creates no keeper, Bin,
  /// removal callback or tool route, and refuses an ambiguous owner/item id.
  public static func manuals(_ contributions: [BackendArrivalComposition.ManualAccess]) -> BackendArrivalComposition.ManualAccess {
    .init(owners: {
      var result: [String: any CloudDeleteOwning] = [:]
      for contribution in contributions {
        for (id, owner) in try await contribution.owners() {
          guard result[id] == nil else { throw Failure.invalidEntry }
          result[id] = owner
        }
      }
      return result
    }, contents: {
      var result: [BackendCloudContents.Item] = []
      var seen = Set<String>()
      for contribution in contributions {
        for row in try await contribution.contents() {
          guard seen.insert(row.id).inserted else { throw Failure.invalidEntry }
          result.append(row)
        }
      }
      return result
    }, open: { id, version in
      var selected: BackendArrivalComposition.ManualAccess?
      for contribution in contributions {
        let rows = try await contribution.contents()
        guard rows.contains(where: { $0.id == id }) else { continue }
        guard selected == nil else { throw Failure.invalidEntry }
        selected = contribution
      }
      guard let selected else { return nil }
      return try await selected.open(id, version)
    }, useVersion: { id, version in
      var selected: BackendArrivalComposition.ManualAccess?
      for contribution in contributions {
        let rows = try await contribution.contents()
        guard rows.contains(where: { $0.id == id }) else { continue }
        guard selected == nil else { throw Failure.invalidEntry }
        selected = contribution
      }
      guard let selected else { throw Failure.ownerBindingUnavailable }
      try await selected.useVersion(id, version)
    })
  }
}
