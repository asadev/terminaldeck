import Foundation
import CryptoKit
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Installed by B10 as a resolver only. No store, key, process or roster is opened by registration.
@MainActor
enum NativeArrivalB8Background {
  /// Registration retains a resolver only. The enabled account supplies the signed V2 client.
  static var accountClaims: (@MainActor @Sendable (NativeArrivalWaveContext) async throws
    -> any BackendArrivalBackgroundLeasePort)? = { try await NativeArrivalBackgroundClaimBinding.make($0) }

  static func make(_ context: NativeArrivalWaveContext,
    fence: BackendArrivalW6Background.Fence) async throws -> BackendArrivalW6Background.Owners {
    try await context.shared.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let live = context.owners, let registry = context.recordOwners?.registry,
      let files = live.production.files, let dev = files.dev, let routines = live.production.routinesOwner,
      let authority = live.production.authority, let serversFeature = live.production.serversOwner,
      live.root.state.ownership == .exclusive else { throw BackendArrivalB8Failure.ownerUnavailable }
    let servers = try live.production.arrivalB8Servers()
    let accounts = try await NativeArrivalB1Files.accountOwners(context)
    let scope = BackendArrivalB8OwnerScope(subject: context.shared.subject, device: context.shared.device.deviceId,
      epoch: context.shared.capabilities.unlock.brainEpoch, directory: context.shared.directory, fence: fence, required: { kind in
        guard let choice = NativeArrivalW8DeleteFactory.choice(for: kind) else { return true }
        return NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot)
      })
    try await registry.arrivalB8Bind(scope, legacyParents: { project in
      guard let records = accounts.records else { throw BackendArrivalB8Failure.ownerUnavailable }
      let key = try CloudBrainRecordKey(domain: BackendCloudLeanProjects.domain,
        entity: BackendCloudLeanProjects.kind.entity(project))
      let graph = try records.store.graph(key)
      guard graph.missing(from: graph.heads).isEmpty else { throw BackendArrivalB8Failure.incompleteInventory }
      return graph.heads
    })
    let legacy = try CloudBrainAgentsAccount(subjectHash: NativeCloudApplication.subjectHash(issuer: context.configuration.issuer,
      userId: context.shared.subject), deviceID: scope.device)
    try await registry.arrivalB8AdoptLegacyRoots(legacy, fence: fence)
    try await offMain { try servers.arrivalB8Bind(scope) }
    try await dev.arrivalB8Bind(scope, file: context.shared.directory.appendingPathComponent("background-definitions.json"))
    try await offMain { try routines.store.arrivalB8Bind(scope) }
    let known = try await registry.arrivalB8Known(fence: fence)
    let paths = try await NativeArrivalB1Files.paths(context)
    let rpc = try authority.localContext()
    try await dev.arrivalB8CaptureRecipes(known, paths: paths, context: rpc, scope: scope)
    guard let factory = accountClaims else { throw BackendArrivalB8Failure.accountClaimUnavailable }
    let client = try await factory(context)
    guard let claims = client as? any BackendArrivalBackgroundClaimsV2 else {
      throw BackendArrivalB8Failure.accountClaimUnavailable
    }
    try await fence.check()
    let observation = NativeArrivalB8Subscriptions()
    let deck = try await offMain { URL(fileURLWithPath: try paths.project(PortablePath(anchor: .deck))) }
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: {
      try await fence.check()
      guard try scope.required("projects") else { throw ArrivalFailure.unavailable }
      return try await registry.arrivalB8Capture(device: scope.device, epoch: scope.epoch, fence: fence)
    }, sessionFolders: { [] }, servers: {
      try await fence.check()
      return try await serversFeature.arrivalB8Capture(subject: scope.subject, device: scope.device, epoch: scope.epoch, fence: fence)
    }, devices: {
      let rows = try await roster(context)
      try await registry.arrivalB8CaptureDevices(rows, device: scope.device, epoch: scope.epoch, fence: fence)
      return rows
    }, canonicalDirectory: { path in try await offMain { try canonical(path) } },
      mappedDestination: { project, root in
        let current = try await NativeArrivalB1Files.paths(context)
        return current.anchors.first { $0.identity.projectId == project && $0.identity.rootId == root }?.localPath
      }), home: live.production.configuration.homeDirectory,
      deck: deck, occupied: { FileManager.default.fileExists(atPath: $0) })
    let execution = NativeArrivalB8Execution(ports: files.ports, dev: dev)
    let registrations = try BackendArrivalManagedLaunchItems.retainedOwners(subject: context.shared.subject,
      account: context.shared.lifetime, attachment: fence.attachment, dev: dev, routines: routines.store,
      roots: {
        let current = try await registry.arrivalB8Known(fence: fence)
        let roots = Set(current.locations.map { BackendArrivalManagedLaunchItems.Root(projectId: $0.projectId, rootId: $0.rootId) })
        let rows = current.locations.map { [$0.projectId, $0.rootId, $0.path] }.sorted { $0.lexicographicallyPrecedes($1) }
        return .init(revision: hash(try CloudWire.canonical(rows)), roots: roots)
      }, current: { try await fence.check() })
    let definitions: @Sendable () async throws -> [BackendArrivalBackgroundDefinition] = {
      try await fence.check()
      let currentPaths = try await NativeArrivalB1Files.paths(context)
      let known = try await registry.arrivalB8Known(fence: fence)
      try await dev.arrivalB8CaptureRecipes(known, paths: currentPaths, context: rpc, scope: scope)
      let all = try await BackendArrivalManagedLaunchItems.withBinding(registrations) {
        try await BackendArrivalManagedLaunchItems.definitions(context: context.shared, paths: currentPaths)
      }
      guard Set(all.map(\.itemId)).count == all.count else { throw BackendArrivalB8Failure.incompleteInventory }
      return all
    }
    let secret: @Sendable (String) async throws -> String? = { reference in
      try await fence.check()
      let secrets = try await NativeArrivalB3Secrets.access(context)
      let declarations = try await serversFeature.arrivalCredentialReferenceSnapshot()
      let declared = declarations.filter { $0.reference == reference }
      let fields = Set(declared.compactMap(\.field))
      guard fields.isEmpty || declared.allSatisfy({ $0.field != nil }) else { throw BackendArrivalB8Failure.incompleteInventory }
      let value: String
      if fields.count == 1, let field = fields.first {
        value = try await secrets.scalar(reference: reference, field: field)
      } else {
        guard fields.isEmpty else { throw BackendArrivalB8Failure.incompleteInventory }
        let record = try await secrets.credential(reference: reference)
        // A whole scalar is already unambiguous; structured records need their format owner's selector.
        guard let scalar = record.payload.raw.string else { throw BackendArrivalB8Failure.ownerUnavailable }
        value = scalar
      }
      try await fence.check()
      return value
    }
    let background = try BackendArrivalW6Background.backgroundV2(deviceId: scope.device,
      ports: .init(definitions: definitions, paths: { try await NativeArrivalB1Files.paths(context) },
        authorize: { definition in
          try await fence.check()
          // U03 is automatic for a retained owned definition; no new person approval is invented.
          return try await definitions().contains(definition)
        }, secret: secret,
        lease: claims, execution: execution, changed: { _ in await context.shared.engine.sourceChanged("background") },
        managed: { definition, request, lease, permit in
          try await fence.check()
          return try await managedV2(definition, request: request, lease: lease, permit: permit,
            restore: { definition, request, lease, permit in
              try await routines.arrivalRestoreV2(definition, request: request, lease: lease, permit: permit)
            })
        }),
      fence: fence, launch: { invocation, claim, permit, launchFence in
        try await dev.arrivalLaunchV2(invocation, lease: claim, permit: permit,
          account: scope.subject, fence: launchFence, currentInvocation: {
            guard let current = try await definitions().first(where: { $0.itemId == claim.itemId }),
              hash(try CloudWire.canonical(current)) == claim.definitionHash else { throw BackendArrivalB8Failure.changed }
            let currentPaths = try await NativeArrivalB1Files.paths(context)
            return try await resolve(current, paths: currentPaths, secret: secret)
          }, required: { try scope.required("background") }, spawn: { invocation, id, lease, launchPermit in
            try files.processExecutor.arrivalSpawn(invocation, runId: id, lease: lease,
              permit: launchPermit, inheritedEnvironment: files.inheritedEnvironment)
          })
      })
    let manual = BackendArrivalComposition.ManualAccess(owners: {
      try await fence.check()
      var result: [String: any CloudDeleteOwning] = ["servers": servers, "background": dev, "routine": routines.store,
        "dashboard": files.dashboards, "routineReport": routines.reports]
      if let project = accounts.records?.projects { result["project"] = project }
      return result
    }, contents: {
      try await fence.check()
      let devices = try await roster(context)
      let names = Dictionary(uniqueKeysWithValues: devices.map { ($0.deviceId, $0.name) })
      let known = try await registry.arrivalB8ReadKnown()
      let projectNames = Dictionary(uniqueKeysWithValues: known.records.map { ($0.projectId, $0.name) })
      let projects = await registry.arrivalB8Contents(deviceNames: names, projectNames: projectNames)
      let saved = await offMainValue { servers.arrivalB8Contents(deviceNames: names, projectNames: projectNames) }
      return projects + saved + (await dev.arrivalB8Contents(deviceNames: names, projectNames: projectNames))
        + (try await files.dashboards.arrivalB8Contents(deviceNames: names, projectNames: projectNames)) + (try await routines.reports.arrivalB8Contents(deviceNames: names, projectNames: projectNames))
        + (try await offMain { try routines.store.arrivalB8Contents(deviceNames: names, projectNames: projectNames) })
    }, open: { id, version in
      try await fence.check()
      guard version == nil else { throw BackendArrivalB8Failure.ownerUnavailable }
      if id.hasPrefix("projects:") || id.hasPrefix("devices:") { return try await registry.arrivalB8Open(id, version: version) }
      if id.hasPrefix("servers:") { return try await offMain { try servers.arrivalB8Open(id, version: version) } }
      if id.hasPrefix("background:routine-") { return try await offMain { try routines.store.arrivalB8Open(id, version: version) } }
      if id.hasPrefix("background:") { return try await dev.arrivalB8Open(id, version: version) }
      if id.hasPrefix("app-history:") {
        if let bytes = try await files.dashboards.arrivalB8Open(id, version: version) { return bytes }
        return try await routines.reports.arrivalB8Open(id, version: version)
      }
      return nil
    }, useVersion: { id, version in
      try await fence.check()
      throw BackendArrivalB8Failure.ownerUnavailable
    })
    return .init(discovery: discovery, background: background, revision: { record in
      try await fence.check()
      switch record.kind {
      case "projects", "devices": return try await registry.arrivalB8Revision(record)
      case "servers": return try await offMain { try servers.arrivalB8Revision(record) }
      case "background":
        if record.recordId.hasPrefix("routine-") { return try await offMain { try routines.store.arrivalB8Revision(record) } }
        return try await dev.arrivalB8Revision(record)
      default: throw ArrivalFailure.invalidWire
      }
    }, projectIds: { try await registry.cloudLeanProjects().filter { $0.id != PROJProjects.independentID }.map(\.id) },
      disposition: { entry in
        try await fence.check()
        if let choice = NativeArrivalW8DeleteFactory.choice(for: entry.kind),
          !NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot) { return .syncOff }
        try accounts.generation.check()
        let mark: CloudDeleteMark?
        if entry.kind == "projects" {
          guard let owner = accounts.records?.projects else { throw BackendArrivalB8Failure.ownerUnavailable }
          mark = try await owner.arrivalW8Mark(entry,
            lease: .init(account: context.shared.lifetime, attachment: accounts.generation))
        } else if entry.kind == "servers" { mark = servers.arrivalB8Mark(entry) }
        else if entry.kind == "background", entry.recordId.hasPrefix("routine-") {
          mark = try await offMain { try routines.store.arrivalB8Mark(entry) }
        } else if entry.kind == "background" { mark = await dev.arrivalB8Mark(entry) }
        else { mark = nil }
        switch mark?.mark {
        case .notOnThisMac: return .notOnThisDevice
        case .onlyOnThisMac: return .onlyOnThisDevice
        case nil: return .required
        }
      }, apply: { entry, bytes, commitFence in
        guard bytes == (try CloudWire.canonical(entry.payload)) else { throw ArrivalFailure.invalidWire }
        try await commitFence.check()
        switch entry.kind {
        case "projects": return try await registry.arrivalB8Apply(entry, fence: commitFence, required: { try scope.required("projects") })
        case "servers": return try await offMain { try servers.arrivalB8Apply(entry, fence: commitFence, required: { try scope.required("servers") }) }
        case "devices":
          guard let observed = try await roster(context).first(where: { $0.deviceId == entry.recordId }) else { throw BackendArrivalB8Failure.ownerUnavailable }
          return try await registry.arrivalB8VerifyDevice(entry, observed: observed, fence: commitFence)
        case "background":
          if entry.recordId.hasPrefix("routine-") {
            let currentPaths = try await NativeArrivalB1Files.paths(context)
            return try await offMain { try routines.store.arrivalB8Apply(entry, paths: currentPaths, fence: commitFence) }
          }
          return try await dev.arrivalB8Apply(entry, fence: commitFence, required: { try scope.required("background") })
        default: throw ArrivalFailure.invalidWire
        }
      }, manual: manual, changes: {
        try await fence.check()
        return await observation.start(streams: [registry.arrivalB8Changes(), servers.arrivalB8Changes(),
          await dev.arrivalB8Changes(), routines.store.arrivalB8Changes()])
      }, detach: { await observation.stop() }, toolRead: { tool, rpc in
        try await fence.check()
        let readDefinitions: @Sendable (Set<String>?, [String]?) async throws -> [BackendArrivalBackgroundDefinition] = { projects, folders in
          let paths = try await NativeArrivalB1Files.paths(context)
          let managed = try await offMain { try routines.store.arrivalB8ReadDefinitions(paths: paths, projects: projects, folders: folders) }
          return try await dev.arrivalB8ReadDefinitions(paths: paths, projects: projects, folders: folders) + managed
        }
        return try await scopedRead(context, toolId: tool, rpc: rpc, definitions: readDefinitions)
      }, catalog: { index in
        try await fence.check()
        try await registry.arrivalB8Catalog(index, fence: fence)
        try await offMain { try servers.arrivalB8Catalog(index, fence: fence) }
        try await dev.arrivalB8Catalog(index, fence: fence)
        try await offMain { try routines.store.arrivalB8Catalog(index, fence: fence) }
        try await files.dashboards.arrivalB8Catalog(index, fence: fence)
        try await routines.reports.arrivalB8Catalog(index, fence: fence)
      })
  }

  nonisolated static func managedV2(_ definition: BackendArrivalBackgroundDefinition,
    request: String, lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit,
    restore: @Sendable (BackendArrivalBackgroundDefinition, String, BackendArrivalBackgroundLeaseV2,
      any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2?)
    async throws -> BackendArrivalBackgroundManagedV2? {
    guard let managed = try await restore(definition, request, lease, permit) else { return nil }
    if case .running = managed.outcome, managed.fenceAndConfirmExit == nil {
      // An unconfirmed owner must not be treated as an unstarted item and released.
      throw BackendArrivalB8Failure.unconfirmedStart
    }
    return managed
  }

  static func discoveryRead(_ context: NativeArrivalWaveContext, toolId: String,
    rpc: NativeRPCContext) async throws -> NativeRPCValue {
    try await scopedRead(context, toolId: toolId, rpc: rpc, definitions: nil)
  }

  private static func scopedRead(_ context: NativeArrivalWaveContext, toolId: String, rpc: NativeRPCContext,
    definitions: (@Sendable (Set<String>?, [String]?) async throws -> [BackendArrivalBackgroundDefinition])?) async throws -> NativeRPCValue {
    try await context.shared.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled else { throw ArrivalFailure.unavailable }
    guard let production = context.owners?.production, let authority = production.authority,
      let registry = context.recordOwners?.registry else { throw BackendArrivalB8Failure.ownerUnavailable }
    let scope: BackendArrivalB10Scope?
    if rpc.caller == .nativeApp { try authority.requireLocalUI(rpc); scope = nil }
    else {
      let call = try await authority.nativeCaller(rpc)
      scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
      guard scope?.subject == context.shared.subject, scope?.rpc.requestID == rpc.requestID else { throw CancellationError() }
    }
    let result: NativeRPCValue
    switch toolId {
    case "cloud.arrival.projects":
      let known = try await registry.arrivalB8ReadKnown(projects: scope?.projects, folders: scope?.folders)
      result = .object([.init("projects", try NativeRPCValue.parseJSON(CloudWire.canonical(known.records)))])
    case "cloud.arrival.devices":
      guard scope?.projects == nil, scope?.folders == nil, scope?.providers == nil else { throw ArrivalFailure.unavailable }
      let devices = try await roster(context)
      result = .object([.init("devices", try NativeRPCValue.parseJSON(CloudWire.canonical(devices)))])
    case "cloud.arrival.servers":
      guard let owner = production.serversOwner else { throw BackendArrivalB8Failure.ownerUnavailable }
      // This owner has project queries, not folder partitions. A folder grant cannot widen to a project.
      guard scope?.folders == nil else { throw ArrivalFailure.unavailable }
      let rows = try await owner.arrivalB8Read(context: rpc, projects: scope?.projects)
      result = .object([.init("servers", .array(rows.map { .object([.init("serverId", .string($0.serverId)),
        .init("name", .string($0.name)), .init("host", .string($0.host)), .init("port", .number(Double($0.port)))]) }))])
    case "cloud.arrival.background":
      // S13 provides provider grants, but no ToolRef-to-provider authority map. Do not guess one.
      guard scope?.providers == nil else { throw ArrivalFailure.unavailable }
      guard let definitions else { throw BackendArrivalB8Failure.ownerUnavailable }
      let rows = try await definitions(scope?.projects, scope?.folders)
      result = .object([.init("items", .array(rows.map { .object([.init("itemId", .string($0.itemId)),
        .init("name", .string($0.name)), .init("platform", .string($0.platform))]) }))])
    default: throw ArrivalFailure.invalidWire
    }
    if let scope {
      let call = try await authority.nativeCaller(rpc)
      let current = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
      try scope.requireSame(current)
      try await context.shared.check()
      return try scope.withCurrentGrant { result }
    }
    try await context.shared.check()
    return result
  }

  private static func roster(_ context: NativeArrivalWaveContext) async throws -> [BackendArrivalDevice] {
    try await context.shared.check()
    let snapshot = NativeCloudAccount.shared.snapshot
    guard snapshot.phase == .signedIn, snapshot.problem == nil, snapshot.trustNotice == nil,
      snapshot.devices.contains(where: { $0.deviceId == context.shared.device.deviceId && $0.status == .active
        && $0.signPublicJwk == context.shared.device.signPublicJwk && $0.wrapPublicJwk == context.shared.device.wrapPublicJwk }) else {
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    let active = snapshot.devices.filter { $0.status == .active && $0.supersededBy == nil }
    guard Set(active.map { $0.deviceId.lowercased() }).count == active.count,
      active.allSatisfy({ !$0.shownName.isEmpty }) else { throw ArrivalFailure.invalidWire }
    for row in active { try CloudArrivalWire.uuid(row.deviceId) }
    return active.map {
      .init(deviceId: $0.deviceId, name: $0.shownName, platform: $0.platform.rawValue,
        lastSeenAt: $0.lastSeenAt, role: $0.role ?? ($0.isViewer ? "viewer" : "peer"))
    }
  }

  private nonisolated static func hash(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  private nonisolated static func canonical(_ path: String) throws -> String? {
    try BackendArrivalDiscovery.validateLocalPathForB8(path)
    let url = URL(fileURLWithPath: path, isDirectory: true)
    do {
      let info = try url.resourceValues(forKeys: [.isDirectoryKey])
      guard info.isDirectory == true else { return nil }
      return url.resolvingSymlinksInPath().standardizedFileURL.path
    } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile { return nil }
  }
  private nonisolated static func resolve(_ definition: BackendArrivalBackgroundDefinition,
    paths: BackendArrivalPaths, secret: @Sendable (String) async throws -> String?) async throws -> BackendArrivalBackgroundInvocation {
    let command = try paths.invocation(definition.program, arguments: definition.args)
    var environment: [String: String] = [:]
    for (key, value) in definition.env {
      switch value {
      case .literal(let text): environment[key] = text
      case .path(let path): environment[key] = try paths.project(path)
      case .secretRef(let id):
        guard let value = try await secret(id) else { throw BackendArrivalB8Failure.ownerUnavailable }
        environment[key] = value
      }
    }
    return .init(executable: command.executable, arguments: command.arguments, cwd: try paths.project(definition.cwd),
      environment: environment, ports: definition.ports)
  }
  private nonisolated static func offMain<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let task = Task.detached { try operation() }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }
  private nonisolated static func offMainValue<T: Sendable>(_ operation: @escaping @Sendable () -> T) async -> T {
    let task = Task.detached { operation() }
    return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
  }
}

struct NativeArrivalB8Execution: BackendArrivalBackgroundExecutionV2 {
  let ports: BackendDevPortDiscovery
  let dev: BackendDevServers
  func executableAvailable(_ executable: String, cwd: String) async throws -> Bool {
    FileManager.default.isExecutableFile(atPath: executable)
  }
  func portsAvailable(_ requested: [Int]) async throws -> Bool {
    let current = Set(try await ports.scan(force: true).map(\.port))
    return requested.allSatisfy { !current.contains($0) }
  }
  func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart {
    // G79 owns the final launch callback. Calling this unbound path cannot bypass its reservation.
    throw BackendArrivalB8Failure.ownerUnavailable
  }
  func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws {
    try await dev.arrivalFenceAndConfirmExit(lease: lease)
  }
  func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart {
    // Only the W6 helper's final fenced launch may invoke the actual owner.
    throw BackendArrivalB8Failure.ownerUnavailable
  }
}

private actor NativeArrivalB8Subscriptions {
  private var tasks: [Task<Void, Never>] = []
  private var output: AsyncStream<String>.Continuation?
  private var stopped = false
  func start(streams: [AsyncStream<String>]) -> AsyncStream<String> {
    guard !stopped, tasks.isEmpty else { return AsyncStream { $0.finish() } }
    let (stream, continuation) = AsyncStream<String>.makeStream()
    output = continuation
    tasks = streams.map { input in Task {
      for await kind in input {
        guard !Task.isCancelled else { return }
        continuation.yield(kind)
      }
    } }
    return stream
  }
  deinit {
    for task in tasks { task.cancel() }
    output?.finish()
  }
  func stop() async {
    stopped = true
    let active = tasks
    tasks = []
    for task in active { task.cancel() }
    output?.finish()
    output = nil
    for task in active { await task.value }
  }
}

extension NativeArrivalB8Background {
  static func history(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW5Browser.Authority) async throws -> BackendArrivalB7HistoryOwner {
    try await context.shared.check()
    try await authority.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners?.root.state.ownership == .exclusive,
      let production = context.owners?.production, let routines = production.routinesOwner,
      let files = production.files, let registry = context.recordOwners?.registry else { throw ArrivalFailure.unavailable }
    let shared = context.shared
    let dataRoot = context.dataRoot
    let fence = authority.backgroundFence
    let scope = BackendArrivalB8OwnerScope(subject: shared.subject, device: shared.device.deviceId,
      epoch: shared.capabilities.unlock.brainEpoch, directory: shared.directory, fence: fence, required: { kind in
        guard let choice = NativeArrivalW8DeleteFactory.choice(for: kind) else { return true }
        return NativeCloudSyncChoices.isOn(choice, dataRoot: dataRoot)
      })
    let accounts = try await NativeArrivalB1Files.accountOwners(context)
    // W5 asks for history before W6 is attached. Bind the same retained writers to
    // W5's actual attachment so history cannot borrow a later wave's lifetime.
    try await registry.arrivalB8Bind(scope, legacyParents: { project in
      guard let records = accounts.records else { throw BackendArrivalB8Failure.ownerUnavailable }
      let key = try CloudBrainRecordKey(domain: BackendCloudLeanProjects.domain,
        entity: BackendCloudLeanProjects.kind.entity(project))
      let graph = try records.store.graph(key)
      guard graph.missing(from: graph.heads).isEmpty else { throw BackendArrivalB8Failure.incompleteInventory }
      return graph.heads
    })
    try await offMain { try routines.store.arrivalB8Bind(scope) }
    let legacy = try CloudBrainAgentsAccount(subjectHash: NativeCloudApplication.subjectHash(issuer: context.configuration.issuer,
      userId: shared.subject), deviceID: shared.device.deviceId)
    let locations: @Sendable (BackendArrivalB10Scope?) async throws -> [BackendArrivalDiscovery.RootLocation] = { caller in
      try await authority.check()
      if let caller {
        guard caller.subject == shared.subject, caller.providers == nil else { throw BackendArrivalB8Failure.ownerUnavailable }
        try caller.withCurrentGrant {}
      }
      let revision = try registry.arrivalB1RootRevision()
      let known = try await registry.arrivalB8HistoryRoots(authority: authority, legacyAccount: legacy)
      guard try registry.arrivalB1RootRevision() == revision else { throw BackendArrivalB8Failure.changed }
      let selected = known.locations.filter { root in
        guard caller?.projects?.contains(root.projectId) != false else { return false }
        guard let folders = caller?.folders else { return true }
        return folders.contains { folder in
          root.path == folder || root.path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
            || folder.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/")
        }
      }
      if let caller { try caller.withCurrentGrant {} }
      try await authority.check()
      return selected
    }
    // Adopt registered root identities before pinning revisions in the read supplier.
    _ = try await registry.arrivalB8HistoryRoots(authority: authority, legacyAccount: legacy)
    try await routines.arrivalBindHistory(.init(subject: shared.subject, device: shared.device.deviceId,
      epoch: shared.capabilities.unlock.brainEpoch, keeperDirectory: shared.directory, authority: authority,
      dashboard: files.dashboards, locations: locations,
      required: { [.dashboard, .routineReport].contains($0) }, reserveLocation: { expected in
        try await authority.check()
        let revision = try registry.arrivalB1RootRevision()
        let current = try await locations(nil)
        guard current.contains(expected), try registry.arrivalB1RootRevision() == revision else {
          throw BackendArrivalB8Failure.changed
        }
        let reservation = try await registry.arrivalReserveRoots(projectIds: [expected.projectId],
          expectedRevision: revision, lifetime: shared.lifetime)
        return BackendRoutinesArrivalHistoryReservation(reservation)
      }))
    let routine = try await routines.arrivalHistory(lifetime: context.shared.lifetime)
    try await context.shared.check()
    try await authority.check()
    guard routine.categories == [.dashboard, .routineReport] else {
      throw BackendArrivalB7Failure.missingCategory
    }
    return try historyOwners([routine], check: {
      try await context.shared.check()
      try await authority.check()
    })
  }

  /// Category routing composes the actual writers; no capped display list or repair-on-read path is used.
  nonisolated static func historyOwners(_ owners: [BackendArrivalB7HistoryOwner],
    check: @escaping @Sendable () async throws -> Void) throws -> BackendArrivalB7HistoryOwner {
    var routes: [BackendArrivalHistory.Category: BackendArrivalB7HistoryOwner] = [:]
    for owner in owners {
      guard !owner.categories.isEmpty else { throw BackendArrivalB7Failure.missingCategory }
      for category in owner.categories {
        guard routes.updateValue(owner, forKey: category) == nil else { throw BackendArrivalB7Failure.duplicateCategory }
      }
    }
    let byCategory = routes
    let categories = Set(byCategory.keys)
    let combined = BackendArrivalB7HistoryOwner(categories: categories, inventory: {
      try await check()
      var entries: [ArrivalEntry] = []
      var coverage: [BackendArrivalHistory.Coverage] = []
      var originals = Set<String>()
      for owner in owners {
        let cut = try await owner.inventory()
        var counts: [BackendArrivalHistory.Category: Int] = [:]
        for entry in cut.entries {
          let record = try BackendArrivalHistory.record(entry)
          guard owner.categories.contains(record.category),
            originals.insert(entry.kind + "\n" + entry.recordId + "\n" + entry.versionId).inserted else {
            throw BackendArrivalB7Failure.damagedOwner
          }
          counts[record.category, default: 0] += 1
        }
        guard Set(cut.coverage.map(\.category)) == owner.categories,
          cut.coverage.count == owner.categories.count,
          cut.coverage.allSatisfy({ $0.complete && $0.items == counts[$0.category, default: 0] }) else {
          throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
        entries += cut.entries
        coverage += cut.coverage
      }
      try await check()
      return .init(entries: entries, coverage: coverage)
    }, filesVerified: { record in
      try await check()
      guard let owner = byCategory[record.category] else { throw BackendArrivalB7Failure.missingCategory }
      let answer = try await owner.filesVerified(record)
      try await check()
      return answer
    }, mergeRetaining: { restoration in
      try await check()
      guard !restoration.running, !restoration.enqueue,
        let owner = byCategory[restoration.record.category] else { throw BackendArrivalB7Failure.damagedOwner }
      return try await owner.mergeRetaining(restoration)
    }, verify: { restoration in
      try await check()
      guard let owner = byCategory[restoration.record.category] else { throw BackendArrivalB7Failure.missingCategory }
      let answer = try await owner.verify(restoration)
      try await check()
      return answer
    }, removal: { entry in
      try await check()
      let record = try BackendArrivalHistory.record(entry)
      guard let owner = byCategory[record.category] else { throw BackendArrivalB7Failure.missingCategory }
      try await owner.removal(entry)
    }, changes: {
      try await check()
      let relay = NativeArrivalB8HistoryStream(sources: owners.map(\.changes), check: check)
      return AsyncThrowingStream(unfolding: { try await relay.next() })
    })
    return combined.withArrivalScope { scope in
      // Each real supplier receives the original scope before its inventory is ever called.
      try historyOwners(owners.map { try $0.arrivalScoped(scope) }, check: check)
    }
  }
}

/// The consumer's cancelled next() drains all observations before returning.
actor NativeArrivalB8HistoryStream {
  private let sources: [@Sendable () async throws -> AsyncThrowingStream<String, Error>]
  private let check: @Sendable () async throws -> Void
  private var task: Task<Void, Never>?
  private var iterator: AsyncThrowingStream<String, Error>.Iterator?
  private var stopped = false
  init(sources: [@Sendable () async throws -> AsyncThrowingStream<String, Error>],
    check: @escaping @Sendable () async throws -> Void) {
    self.sources = sources
    self.check = check
  }
  func next() async throws -> String? {
    guard !stopped else { return nil }
    if iterator == nil {
      let (stream, output) = AsyncThrowingStream<String, Error>.makeStream()
      let sources = sources, check = check
      task = Task {
        do {
          try await withThrowingTaskGroup(of: Void.self) { group in
            for source in sources {
              group.addTask {
                try await check()
                for try await kind in try await source() {
                  try Task.checkCancellation()
                  try await check()
                  output.yield(kind)
                }
              }
            }
            try await group.waitForAll()
          }
          output.finish()
        } catch { output.finish(throwing: error) }
      }
      iterator = stream.makeAsyncIterator()
    }
    guard var current = iterator else { return nil }
    do {
      let value = try await current.next(isolation: self)
      iterator = current
      if value == nil || Task.isCancelled { await stop() }
      try Task.checkCancellation()
      return value
    } catch { await stop(); throw error }
  }
  func stop() async {
    stopped = true
    let active = task
    task = nil
    active?.cancel()
    await active?.value
    iterator = nil
  }
  deinit { task?.cancel() }
}
