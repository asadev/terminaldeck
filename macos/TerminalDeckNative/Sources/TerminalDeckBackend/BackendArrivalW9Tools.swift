import Foundation
import TerminalDeckNativeCore

/// Registers the kind owners' bound definitions, without owning their data or manual file manager.
public actor BackendArrivalW9Tools {
  public typealias Definitions = @Sendable (BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition]
  public typealias Catalogue = @Sendable ([BackendDeckToolsDefinition]) throws -> Void

  public let ownerID: String
  private let server: BackendNativeMCPServer
  private let access: BackendDeckToolsAppAccess
  private let definitions: Definitions
  private let catalogue: Catalogue
  private let detach: @Sendable () -> Void
  private let catalogueChanged: @Sendable () async throws -> Void
  private let reportDetachFailure: @Sendable () -> Void
  private let checkAccount: @Sendable () async throws -> Void
  private let lifetime: CloudArrivalWriteLifetime
  private let registrationLifetime = CloudArrivalWriteLifetime()
  private var installing: Task<Void, Error>?
  private var catalogueUpdate: Task<Void, Error>?
  private var started = false
  private var stopped = false
  private var calls: [UUID: (task: Task<BackendMCPToolReply, Error>, key: ObjectIdentifier)] = [:]
  /// Calls (by their cancellation handle) that are waiting on a person's approval right now.
  private var approving: Set<ObjectIdentifier> = []

  public init(ownerID: String, server: BackendNativeMCPServer, access: BackendDeckToolsAppAccess,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
    definitions: @escaping Definitions, catalogue: @escaping Catalogue,
    detach: @escaping @Sendable () -> Void,
    catalogueChanged: @escaping @Sendable () async throws -> Void = {},
    reportDetachFailure: @escaping @Sendable () -> Void = {}) {
    self.ownerID = ownerID
    self.server = server
    self.access = access
    self.lifetime = lifetime
    self.checkAccount = check
    self.definitions = definitions
    self.catalogue = catalogue
    self.detach = detach
    self.catalogueChanged = catalogueChanged
    self.reportDetachFailure = reportDetachFailure
  }

  /// The lifetime is also held by the serving actor during its actual catalogue mutation.
  public func start() async throws {
    try await check()
    if started { return }
    let work: Task<Void, Error>
    if let installing { work = installing }
    else {
      work = Task { try await self.install() }
      installing = work
    }
    do {
      try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
      try await check()
      started = true
      installing = nil
    } catch {
      await stop()
      throw error
    }
  }

  private func install() async throws {
    try await check()
    let supplied = try await definitions(guardedAccess())
    try await check()
    // These withdrawn tools must not return through a contributor or a wire alias.
    let excluded = BackendCloudManagerTools.retiredIDs.union([
      "cloud.arrival.run_here", "cloud.arrival.background_start"
    ])
    let names = excluded.union(excluded.map { $0.replacingOccurrences(of: ".", with: "_") })
    let allowed = supplied.filter { definition in
      Set([definition.id, definition.wireName] + definition.aliases).isDisjoint(with: names)
    }
    // Validate the complete set before either serving catalogue changes. An incomplete/failed
    // contribution throws, rather than being interpreted as authority to remove account data.
    _ = try BackendDeckToolsSupport.areas(definitions: allowed)
    _ = try BackendDeckCoreCatalogueRegistry(metadata: allowed.map(\.catalogueMetadata))
    let wrapped = allowed.map { definition in
      BackendDeckToolsDefinition(spec: definition.spec, title: definition.title, index: definition.index,
        aliases: definition.aliases, audience: definition.audience, keyIndex: definition.keyIndex,
        keyGrant: definition.keyGrant) { [self] context, arguments in
          try await invoke(definition, context: context, arguments: arguments)
        }
    }
    try await check()
    try lifetime.withMutation {
      try registrationLifetime.withMutation { try catalogue(wrapped) }
    }
    try await server.arrivalW9Replace(ownerID: ownerID, definitions: wrapped,
      lifetime: lifetime, registrationLifetime: registrationLifetime)
    try await check()
    try await notifyCatalogue()
    try await check()
  }

  /// A host may already be accepting sessions when this account attaches. Order its snapshots
  /// so an in-flight registration refresh cannot reinstall withdrawn names after stop.
  private func notifyCatalogue() async throws {
    let previous = catalogueUpdate, changed = catalogueChanged
    let task = Task {
      if let previous { _ = await previous.result }
      try Task.checkCancellation()
      try await changed()
    }
    catalogueUpdate = task
    try await task.value
  }

  private func check() async throws {
    try Task.checkCancellation()
    try registrationLifetime.check()
    try lifetime.check()
    try await checkAccount()
    try lifetime.check()
    try registrationLifetime.check()
  }

  private func check(_ context: BackendMCPCallContext) async throws {
    if context.cancellation.isCancelled { throw CancellationError() }
    try await check()
    if context.cancellation.isCancelled { throw CancellationError() }
  }

  /// The same access instance supplies scope, consent, RPC tickets and the one core audit row.
  /// In particular, an action receives the original RPC ticket after approval, never UI authority.
  private func guardedAccess() -> BackendDeckToolsAppAccess {
    let base = access
    return .init(caller: { [self] context in
      try await check(context)
      let caller = try await base.caller(context)
      try await check(context)
      return caller
    }, knownFolder: { [self] context, path in
      try await check(context)
      let folder = try await base.knownFolder(context, path)
      try await check(context)
      return folder
    }, session: { [self] context, id in
      try await check(context)
      let session = try await base.session(context, id)
      try await check(context)
      return session
    }, runnableProject: { [self] context, path in
      try await check(context)
      let project = try await base.runnableProject(context, path)
      try await check(context)
      return project
    }, rpc: { [self] context in
      try await check(context)
      let rpc = try await base.rpc(context)
      try await check(context)
      return rpc
    }, authorize: { [self] context, id, arguments, tier, sentence, owner in
      try await check(context)
      await approval(context, waiting: true)
      do { try await base.authorize(context, id, arguments, tier, sentence, owner) }
      catch { await approval(context, waiting: false); throw error }
      await approval(context, waiting: false)
      try await check(context)
    }, record: { [self] context, id, arguments, summary in
      try await check(context)
      try await base.record(context, id, arguments, summary)
    }, now: base.now)
  }

  private func approval(_ context: BackendMCPCallContext, waiting: Bool) {
    let key = ObjectIdentifier(context.cancellation)
    if waiting { approving.insert(key) } else { approving.remove(key) }
  }

  private func invoke(_ definition: BackendDeckToolsDefinition, context: BackendMCPCallContext,
    arguments: NativeRPCValue) async throws -> BackendMCPToolReply {
    try await check(context)
    guard BackendMCPToolNames.permits(definition.id, granted: context.allowedTools)
        || BackendMCPToolNames.permits(definition.wireName, granted: context.allowedTools),
      context.allowedTiers.contains(definition.tier) else {
      throw NativeRPCError(code: "not-granted", message: "This arrival tool is outside your existing access.")
    }
    try BackendDeckCoreCatalogueSchema.check(tool: definition.spec, arguments: arguments)
    _ = try await access.caller(context)
    try await check(context)
    let id = UUID(), lifetime = self.lifetime
    let task = Task {
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await definition.handler(context, arguments)
      }
    }
    calls[id] = (task, ObjectIdentifier(context.cancellation))
    let observer = context.cancellation.observe { task.cancel() }
    defer {
      context.cancellation.removeObserver(observer)
      calls[id] = nil
    }
    return try await withTaskCancellationHandler {
      let reply = try await task.value
      try await check(context)
      return reply
    } onCancel: { task.cancel() }
  }

  public func stop() async {
    guard !stopped else { return }
    stopped = true
    registrationLifetime.invalidate()
    let pending = installing
    installing = nil
    pending?.cancel()
    catalogueUpdate?.cancel()
    let active = Array(calls.values)
    calls.removeAll()
    for call in active { call.task.cancel() }
    // Invalidate before detaching; both catalogue writers hold registrationLifetime, so neither can register
    // after detach. The install task is not awaited: its failure path calls stop as well.
    detach()
    await server.removeTools(ownerID: ownerID)
    do { try await notifyCatalogue() }
    catch { reportDetachFailure() }
    catalogueUpdate = nil
    // Drain the owner work this registration already started, so the next account never overlaps it. A call
    // still waiting on a person's approval is not waited for (stop, and sign-out, must not hang on a person):
    // after the answer its own check fails on the invalidated lifetime, before any owner work.
    for call in active where !approving.contains(call.key) { _ = await call.task.result }
  }
}

extension BackendNativeMCPServer {
  /// Run the existing replaceTools mutation on its own actor while account revocation is locked.
  /// A check on a different actor before awaiting this one would leave a sign-out race.
  func arrivalW9Replace(ownerID: String, definitions: [BackendDeckToolsDefinition],
    lifetime: CloudArrivalWriteLifetime, registrationLifetime: CloudArrivalWriteLifetime) throws {
    try lifetime.withMutation {
      try registrationLifetime.withMutation {
        try replaceTools(ownerID: ownerID, tools: definitions.map { ($0.spec, $0.handler) })
      }
    }
  }
}
