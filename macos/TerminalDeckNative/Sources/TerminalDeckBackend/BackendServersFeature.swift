import Foundation
import TerminalDeckNativeCore

/// Inputs belonging to existing owners stay explicit. None is reconstructed
/// from a server draft or granted because a dependency was omitted.
public struct BackendServersFeatureInputs: Sendable {
    public let dataRoot: URL, keyRoot: URL, scratchRoot: URL
    public let storagePolicy: BackendServersStoragePolicy, sshPolicy: BackendServersSSHPolicy
    public let cipher: BackendBrowserPasswordsCipher
    public let registry: NativeChannelRegistry, ownPorts: BackendDevOwnPorts
    public let authorize: BackendServersCoordinator.Authorize
    public let ipc: BackendServersIPCHooks
    public let resolveMCP: BackendServersTools.Resolve
    public let sessionLeases: BackendDeckToolsSessionsElsewhereLeases
    public let windowEndpoint: @Sendable (BackendServersWindowReachKind) async -> BackendServersWindowLocalEnd?
    public let hookToken: @Sendable () -> String?
    public let remoteContext: @Sendable (String, Bool) -> BackendServersWindowRemoteContext?
    public let openInBrowser: (@Sendable (String) async throws -> Void)?
    public let hostPackage: @Sendable () -> BackendServersHostPackage?
    public let machineLink: (@Sendable (String) async -> BackendServersHostLinkOutcome)?
    public let machineReaching: (@Sendable (String, Int) async -> Bool)?
    public let controls: (any BackendServersAgentControls)?
    public let report: @Sendable (NativeRPCError) -> Void
    /// The person's home folder for their own SSH settings; nil turns SSH
    /// settings off. Only ssh itself reads key files named there.
    public let sshHome: URL?
    /// The earlier (Electron) app's key, for saved sign-ins it sealed; nil for the dev copy and tests.
    public let earlierKey: BackendServersEarlierAppKey?
    public init(dataRoot: URL, keyRoot: URL, scratchRoot: URL, storagePolicy: BackendServersStoragePolicy,
                sshPolicy: BackendServersSSHPolicy, cipher: BackendBrowserPasswordsCipher,
                registry: NativeChannelRegistry, ownPorts: BackendDevOwnPorts,
                authorize: @escaping BackendServersCoordinator.Authorize, ipc: BackendServersIPCHooks,
                resolveMCP: @escaping BackendServersTools.Resolve, sessionLeases: BackendDeckToolsSessionsElsewhereLeases,
                windowEndpoint: @escaping @Sendable (BackendServersWindowReachKind) async -> BackendServersWindowLocalEnd?,
                hookToken: @escaping @Sendable () -> String?,
                remoteContext: @escaping @Sendable (String, Bool) -> BackendServersWindowRemoteContext?,
                openInBrowser: (@Sendable (String) async throws -> Void)?, hostPackage: @escaping @Sendable () -> BackendServersHostPackage?,
                machineLink: (@Sendable (String) async -> BackendServersHostLinkOutcome)?,
                machineReaching: (@Sendable (String, Int) async -> Bool)?, controls: (any BackendServersAgentControls)?,
                report: @escaping @Sendable (NativeRPCError) -> Void, sshHome: URL? = nil, earlierKey: BackendServersEarlierAppKey? = nil) {
        self.sshHome = sshHome; self.earlierKey = earlierKey
        self.dataRoot = dataRoot; self.keyRoot = keyRoot; self.scratchRoot = scratchRoot
        self.storagePolicy = storagePolicy; self.sshPolicy = sshPolicy; self.cipher = cipher
        self.registry = registry; self.ownPorts = ownPorts; self.authorize = authorize; self.ipc = ipc; self.resolveMCP = resolveMCP
        self.sessionLeases = sessionLeases; self.windowEndpoint = windowEndpoint; self.hookToken = hookToken; self.remoteContext = remoteContext
        self.openInBrowser = openInBrowser; self.hostPackage = hostPackage; self.machineLink = machineLink; self.machineReaching = machineReaching
        self.controls = controls; self.report = report
    }
}

/// Inert assembly, followed by an explicit registry/tool installation. The
/// exclusive app owner supplies real adapters and keeps this object alive.
/// This file does not choose a live data root or start SSH during construction.
public actor BackendServersFeature {
    public nonisolated let room: BackendServersCoordinator, connections: BackendServersConnections
    public nonisolated let ipc: BackendServersIPC, shells: BackendServersShells, reach: BackendServersReach
    public nonisolated let windowDrives: BackendServersWindowDrives, windowReach: BackendServersWindowReachPool
    /// SRVFILES #120: the Files view and galleries.
    public nonisolated let files: BackendServersFiles
    private let resolveIPC: @Sendable (NativeRPCContext) async throws -> BackendServersCaller
    private let credentials: BackendServersCredentials
    private var arrivalCredentialReferences: (subject: String, read: @Sendable () throws -> [String: [String]])?
    /// Kept only for `cloudSecrets(sourceId:)` below.
    private let store: BackendServersStore
    /// Keys travel: his home, only for `cloudSSHKeys(folder:)` (nil = SSH settings off).
    private let sshHome: URL?
    private let registry: NativeChannelRegistry, reachChannels: BackendServersReachChannels
    private let resolveMCP: BackendServersTools.Resolve
    private let stateEvents: BackendServersStateEvents
    private let delivery: Task<Void, Never>
    private var tokens: [NativeRPCSubscription] = [], registrationOwner: String?
    private var toolInstallation: (server: BackendNativeMCPServer, owner: String)?
    private var stopped = false
    public init(_ input: BackendServersFeatureInputs) {
        let ssh = BackendServersSSH(scratchRoot: input.scratchRoot, policy: input.sshPolicy, sshHome: input.sshHome,
                                    agentSocket: input.sshHome == nil ? nil : BackendServersSSH.personAgentSocket())
        let credentials = BackendServersCredentials(dataRoot: input.dataRoot, cipher: input.cipher, policy: input.storagePolicy, keyValidator: ssh.keyValidator(),
                                                    earlierKey: input.earlierKey)
        let store = BackendServersStore(dataRoot: input.dataRoot, policy: input.storagePolicy, credentialOwner: credentials)
        let connections = BackendServersConnections(store: store, credentials: credentials, dialer: ssh)
        let grants = BackendServersGrants(assistantName: BackendSharedBrand.assistant, knows: { (try? store.get($0)) != nil })
        let journal = BackendServersFileJournal(storageDirectory: input.dataRoot, policy: input.storagePolicy)
        let room = BackendServersCoordinator(store: store, connections: connections, grants: grants, journal: journal,
            storageDirectory: input.dataRoot, authorize: input.authorize,
            download: { server, remote, local in try await connections.download(server, remotePath: remote, localPath: local) })
        let stateEvents = BackendServersStateEvents(), registry = input.registry, report = input.report
        let setups = BackendServersSetups(.init(runScript: { try await connections.runScript($0, script: $1) },
            openTunnel: { await BackendServersSetupTunnel.open(serverId: $0, port: $1, connections: connections) }, openInBrowser: input.openInBrowser,
            broadcast: { state in
                if state.step == .done || state.step == .idle { room.invalidateFromEvent(state.serverId) }
                stateEvents.append("servers:setup:changed", state.wireValue)
            }))
        let hosts = BackendServersHosts(.init(runScript: { try await connections.runScript($0, script: $1) },
            linkThisComputer: input.machineReaching == nil ? nil : input.machineLink, whenReaching: input.machineReaching,
            putFile: { server, local, name in
                try await connections.putFile(server, localPath: local, name: name, folder: BackendSharedBrand.name)
            }, hostPackage: input.hostPackage,
            broadcast: { state in stateEvents.append("servers:host:changed", state.wireValue) }))
        let windowReach = BackendServersWindowReachPool(connections: connections, endpoint: input.windowEndpoint)
        let windowDrives = BackendServersWindowDrives(.init(allowed: { (try? store.drivesWindows($0)) == true },
            claudeOn: { BackendServersSetupRules.agentOn(try await room.measured($0), id: .claude) },
            run: { try await connections.run($0, argv: $1) }, runScript: { try await connections.runScript($0, script: $1) },
            reach: { await windowReach.reach($0, kind: $1) }, letGo: { await windowReach.letGo($0, kind: $1) },
            mint: { try await input.sessionLeases.prepare(allowed: $0) }, hookEndpoint: input.hookToken, remoteContext: input.remoteContext))
        let shells = BackendServersShells(room: room, connections: connections, store: store,
            hooks: .init(arm: { await windowDrives.arm($0, shellId: $1).wireValue },
                disarm: { await windowDrives.disarm($0) }, cancelSetup: { await setups.cancel($0, closing: $1) },
                whyNot: { await windowDrives.whyNot($0) }, belonging: { await windowDrives.belonging($0)?.wireValue },
                publish: { context, channel, value in try await registry.publish(channel, arguments: [value], ownerID: context.ownerID) },
                report: report, controls: input.controls))
        let reach = BackendServersReach(connections: connections, ownPorts: input.ownPorts, servers: { try store.list() },
            facts: { try await room.measured($0) }, tunnelsDropped: { await room.invalidate($0) })
        let hooks = input.ipc
        let ipcHooks = BackendServersIPCHooks(resolve: hooks.resolve, pickKey: hooks.pickKey, uploadFile: hooks.uploadFile,
            uploadDirectory: hooks.uploadDirectory, appVersion: hooks.appVersion, linkStanding: hooks.linkStanding, redial: hooks.redial,
            revokeWindows: { await windowDrives.revoke($0); await hooks.revokeWindows($0) },
            forgetReach: { await reach.closeServer($0); await hooks.forgetReach($0) })
        self.sshHome = input.sshHome
        self.room = room; self.connections = connections; self.shells = shells; self.reach = reach; self.windowDrives = windowDrives; self.windowReach = windowReach
        self.credentials = credentials; self.store = store; self.registry = registry; self.resolveMCP = input.resolveMCP; self.stateEvents = stateEvents
        self.ipc = BackendServersIPC(room: room, shells: shells, store: store, credentials: credentials,
            keys: BackendServersKeyFileOffers(keyRoot: input.keyRoot), setups: setups, hosts: hosts, hooks: ipcHooks,
            sshHome: input.sshHome)
        reachChannels = BackendServersReachChannels(room: room, reach: reach, resolve: input.ipc.resolve)
        resolveIPC = input.ipc.resolve
        let files = BackendServersFiles(store: store, transport: BackendServersFilesLive(connections: connections), dataRoot: input.dataRoot,
            policy: input.storagePolicy, check: { try await room.check($0, $1) },
            publish: { channel, value in try? await registry.publish(channel, arguments: [value]) }, authorizeUpload: hooks.uploadFile)
        self.files = files
        delivery = Task {
            for await event in stateEvents.stream {
                guard !Task.isCancelled else { break }
                do { try await registry.publish(event.channel, arguments: [event.value]) }
                catch { report(NativeRPCError(code: "servers-state-event", message: "A server setup or host state subscriber disconnected.")) }
            }
        }
    }
    /// Cloud saved passwords (lane V) read and add saved sign-ins through this feature's ONE live credentials
    /// owner and server list: no file is copied and there is no second writer. The owner object stays private;
    /// what is handed out is lane V's logical store over it. Nothing runs unless Cloud calls this.
    public nonisolated func cloudSecrets(sourceId: String) -> BackendCloudSecretsServerPort {
        BackendCloudSecretsServerPort(sourceId: sourceId, credentials: credentials, servers: store)
    }
    /// Keys travel (Security seat, 15 Nov): what each server that signs in through his SSH settings needs, for saved
    /// passwords. His SSH folder is only read (`ssh -G` for that name, its key files, its known-host lines); copies from
    /// his other devices live in `folder` (the app's own) and the one dialer uses them through the shared box.
    public nonisolated func cloudSSHKeys(folder: BackendCloudKeysSSHFolder) -> BackendCloudKeysSSHStore? {
        guard let home = sshHome else { return nil }
        let store = self.store
        BackendServersSSHTravelledBox.shared.set(folder)
        let resolver = BackendDockerMCPServerSSHConfig()
        return BackendCloudKeysSSHStore(servers: { try store.list().filter { $0.sshAlias != nil } },
            resolve: { alias in try await resolver.resolve(alias: alias, home: home) },
            trusted: { host, port in await BackendServersSSH.trustedHostKeys(home: home, host: host, port: port) },
            addServer: { id, value in
                let definition = value.server
                try store.cloudAddIfAbsent(id: id, name: definition.name, address: value.hostname, port: value.port, username: value.user,
                    projectId: definition.projectId, lookOnly: definition.lookOnly == true,
                    hostKey: definition.hostKeyFingerprint.map { (algorithm: definition.hostKeyAlgorithm ?? "", fingerprint: $0) },
                    sshAlias: value.alias)
            }, folder: folder)
    }
    public func registerChannels(ownerID: String) async throws {
        guard !stopped, registrationOwner == nil else { throw NativeRPCError(code: "already-installed", message: "This server facade is stopped or already installed.") }
        registrationOwner = ownerID
        // Outside the Files view, AI apps and devices listing a folder keep the same folder limits.
        let files = self.files
        await ipc.setFolderGuard { id, path in try await files.resolve(id, path) }
        do {
            tokens = try await ipc.register(on: registry, ownerID: ownerID)
            guard !stopped else { throw CancellationError() }
            try await reachChannels.register(on: registry, ownerID: ownerID)
            guard !stopped else { throw CancellationError() }
            try await BackendServersFilesChannels.register(on: registry, ownerID: ownerID, files: files, resolve: resolveIPC)
            guard !stopped else { throw CancellationError() }
        } catch { await removeChannels(installationOwner: ownerID); throw error }
    }
    public func registerTools(on server: BackendNativeMCPServer, ownerID: String = "native-servers-tools") async throws {
        guard !stopped, toolInstallation == nil else { throw CancellationError() }
        toolInstallation = (server, ownerID)
        do {
            try await BackendServersTools.register(on: server, ownerID: ownerID, room: room, resolve: resolveMCP)
            try await BackendServersFilesTools.register(on: server, ownerID: ownerID, files: files, resolve: resolveMCP)
            guard !stopped else { await server.removeTools(ownerID: ownerID); throw CancellationError() }
        } catch { toolInstallation = nil; throw error }
    }
    public func disconnectOwner(_ owner: String) async { await shells.disconnectOwner(owner); await room.disconnectOwner(owner) }
    public func stop() async {
        guard !stopped else { return }; stopped = true
        if let tools = toolInstallation { toolInstallation = nil; await tools.server.removeTools(ownerID: tools.owner) }
        await ipc.beginStopping(); await room.beginStopping(); await removeChannels()
        await shells.beginStopping(); await ipc.stopFlows(); await windowDrives.stop(); await shells.stop()
        await windowReach.stop(); await reach.stop(); await ipc.stop()
        credentials.close(); stateEvents.finish(); delivery.cancel()
        await delivery.value
    }
    private func removeChannels(installationOwner: String? = nil) async {
        guard let owner = installationOwner ?? registrationOwner else { return }
        if registrationOwner == owner { registrationOwner = nil }
        for token in tokens { await token.cancelAndWait() }; tokens = []
        for channel in BackendServersIPC.channels.union(Set(BackendServersReachChannels.channels)) { await registry.removeHandler(channel, ownerID: owner) }
        await BackendServersFilesChannels.remove(from: registry, ownerID: owner)
    }
}

/// One ordered state delivery task, rather than racing per-change tasks.
final class BackendServersStateEvents: @unchecked Sendable {
    struct Event: Sendable { let channel: String, value: NativeRPCValue }
    let stream: AsyncStream<Event>
    private let continuation: AsyncStream<Event>.Continuation
    init() { let pair = AsyncStream<Event>.makeStream(); stream = pair.stream; continuation = pair.continuation }
    func append(_ channel: String, _ value: NativeRPCValue) { continuation.yield(.init(channel: channel, value: value)) }
    func finish() { continuation.finish() }
}

extension BackendServersFeature {
  /// SAME saved-server owner used by the screen, SSH and logical secrets graph; no new store is opened.
  public nonisolated func arrivalB8Store() -> BackendServersStore { store }
}

extension BackendServersFeature {
  public func arrivalB8Read(context: NativeRPCContext, projects: Set<String>? = nil) async throws -> [BackendArrivalServer] {
    let caller = try await resolveIPC(context)
    try await room.check(caller, .init(operation: "servers:list", tier: .read))
    let saved = try store.arrivalB8Saved()
    let selected = saved.filter { row in
      let keyAllowed = !BackendDockerMCPServerKeyScope.enabled || caller.kind != .key
        || (caller.keyID.map { row.aiKeyIDs?.contains($0) == true } ?? false)
      return keyAllowed && (projects?.contains(row.resolvedProjectId) ?? true)
    }
    try await room.check(caller, .init(operation: "servers:list", tier: .read))
    return try selected.map { try BackendServersStore.arrivalProjection($0, identityOnly: true) }
  }
}

extension BackendServersFeature {
  /// B3 supplies a pure snapshot from the SAME activated credentials/reference graph. The legacy
  /// cloudRecords() read can migrate/repair, so it is deliberately not a discovery observation.
  public func arrivalB8InstallCredentialDiscovery(subject: String,
    read: @escaping @Sendable () throws -> [String: [String]]) {
    arrivalCredentialReferences = (subject, read)
  }
  public func arrivalB8Capture(subject: String, device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence) throws -> [BackendArrivalServer] {
    guard !stopped, let binding = arrivalCredentialReferences, binding.subject == subject else {
      throw BackendArrivalB8Failure.ownerUnavailable
    }
    let refs = try binding.read()
    guard refs.isEmpty else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try store.arrivalB8Capture(device: device, epoch: epoch, fence: fence, credentialReferences: refs)
  }
}

/// Opaque custody identity only. Scalar selectors are declared by the saved-server format owner.
public struct BackendArrivalServerCredentialReference: Sendable, Hashable {
  public let serverId: String
  public let reference: String
  public let field: String?
  public init(serverId: String, reference: String, field: String?) {
    self.serverId = serverId
    self.reference = reference
    self.field = field
  }
}

extension BackendServersFeature {
  /// The retained graph supplies its already-admitted saved-server originals. Reading those heads
  /// never calls capture(), use(keys:), arrivalOriginal(), or the legacy migrating credential reader.
  public func arrivalB8InstallCredentialDiscovery(subject: String, account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime, graph: BackendCloudSecretsGraph) async throws {
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    let (_, _, owners) = try await graph.arrivalOwners()
    guard let owner = owners.first(where: { $0.sourceId == "servers" }) as? BackendProjectSecretFilesSavedDeleteOwner,
      owner.domain == .server else { throw BackendArrivalB8Failure.ownerUnavailable }
    let graphFence = try await graph.arrivalMutationFence()
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    try credentials.arrivalInstallReferences(subject: subject, account: account, attachment: attachment,
      graphFence: graphFence, metadataWriter: { [weak owner] operation in
        guard let owner else { throw BackendArrivalB8Failure.ownerUnavailable }
        return try await owner.arrivalWithWriter(operation)
      }, read: { [weak owner] in
        guard let owner else { throw BackendArrivalB8Failure.ownerUnavailable }
        try await owner.arrivalReady()
        return try await owner.arrivalKnown().flatMap { original in
          try BackendArrivalW3Keys.Value.logical(original).validate()
          let record = original.record
          guard record.sourceId == "servers", record.domain == CloudSecretsDomain.server.rawValue,
            original.identity.recordId == "servers:" + record.recordId else { throw BackendArrivalB8Failure.changed }
          let value = try BackendCloudSecretsRecords.decode(BackendCloudSecretsServerValue.self, record, source: "servers", domain: .server)
          let credential = try value.credential()
          return BackendServersCredentials.arrivalFields(credential).sorted().map {
            BackendArrivalServerCredentialReference(serverId: record.recordId, reference: original.identity.versionId, field: $0)
          }
        }
      }, resolve: { [weak owner] reference in
        guard let owner else { throw BackendArrivalB8Failure.ownerUnavailable }
        try await owner.arrivalReady()
        let matches = try await owner.arrivalKnown().filter { $0.identity.versionId == reference }
        guard matches.count == 1, let original = matches.first else { throw BackendArrivalB8Failure.ownerUnavailable }
        return original.record
      })
  }

  func arrivalInstallReferences(subject: String, account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime,
    read: @escaping @Sendable () async throws -> [BackendArrivalServerCredentialReference],
    resolve: @escaping @Sendable (String) async throws -> CloudSecretRecord) throws {
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    try credentials.arrivalInstallReferences(subject: subject, account: account, attachment: attachment,
      read: read, resolve: resolve)
  }

  public func arrivalB8EndCredentialDiscovery(account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime) {
    credentials.arrivalEndReferences(account: account, attachment: attachment)
  }

  public func arrivalCredentialReferenceSnapshot() async throws -> [BackendArrivalServerCredentialReference] {
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    return try await credentials.arrivalReferenceSnapshot().references
  }

  public func arrivalB8Capture(subject: String, device: String, epoch: Int,
    fence: BackendArrivalW6Background.Fence) async throws -> [BackendArrivalServer] {
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    let credentials = self.credentials, store = self.store
    let owner = try credentials.arrivalReferenceOwner()
    guard let writer = owner.metadataWriter else { throw BackendArrivalB8Failure.ownerUnavailable }
    _ = try await writer {
      let snapshot = try await credentials.arrivalReferenceSnapshot()
      guard snapshot.owner === owner else { throw BackendArrivalB8Failure.changed }
      _ = try store.arrivalB8Capture(subject: subject, device: device, epoch: epoch, fence: fence, credentialSnapshot: snapshot)
      return .init(recordId: "definitions", outcome: .applied)
    }
    return try store.arrivalB8CapturedProjection(fence: fence)
  }

  /// Definitions wait for their sealed credentials to arrive. No key, session or remote process is created here.
  public func arrivalB8Apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence,
    required: @escaping @Sendable () throws -> Bool) async throws -> ArrivalPlacementReceipt {
    guard !stopped else { throw BackendArrivalB8Failure.ownerUnavailable }
    let credentials = self.credentials, store = self.store
    let projection = try JSONDecoder().decode(BackendArrivalServer.self, from: CloudWire.canonical(entry.payload))
    if projection.credentialRefs.isEmpty {
      _ = try store.arrivalB8Apply(entry, fence: fence, required: required)
    } else {
      let owner = try credentials.arrivalReferenceOwner()
      guard let writer = owner.metadataWriter else { throw BackendArrivalB8Failure.ownerUnavailable }
      let placed = try await writer {
        let snapshot = try await credentials.arrivalImportReferences(serverId: projection.serverId,
          references: projection.credentialRefs)
        guard snapshot.owner === owner else { throw BackendArrivalB8Failure.changed }
        let receipt = try store.arrivalB8Apply(entry, fence: fence, required: required, credentialSnapshot: snapshot)
        return .init(recordId: receipt.recordId, outcome: .applied)
      }
      guard placed.recordId == entry.recordId, placed.outcome == .applied else { throw BackendArrivalB8Failure.changed }
    }
    return try store.arrivalB8ObservedPlacement(entry, fence: fence)
  }

}

/// Carries existing authorities across staging awaits; only a real owner's synchronous commit acquires them.
/// There is no grant, lease, storage or host authority manufactured by this adapter.
public enum BackendArrivalServerTokenWriter {
  @TaskLocal public static var callerScope: BackendArrivalB10Scope?
  private struct Roots: Sendable {
    let account: CloudArrivalWriteLifetime
    let reservation: BackendPROJRegistry.ArrivalRootReservation
  }
  @TaskLocal private static var roots: Roots?
  @TaskLocal private static var committing = false
  @TaskLocal private static var accountHeld = false
  @TaskLocal private static var rootHeld = false
  @TaskLocal private static var heldFences: Set<ObjectIdentifier> = []

  public static func withRegisteredRoots<T: Sendable>(registry: BackendPROJRegistry, projectIds: [String],
    expectedRevision: String, lifetime: CloudArrivalWriteLifetime,
    operation: @Sendable () async throws -> T) async throws -> T {
    let reservation = try await registry.arrivalReserveRoots(projectIds: projectIds,
      expectedRevision: expectedRevision, lifetime: lifetime)
    do {
      let result = try await $roots.withValue(.init(account: lifetime, reservation: reservation), operation: operation)
      await reservation.release()
      return result
    } catch {
      await reservation.release()
      throw error
    }
  }

  #if TD_HOST_ACCOUNT_BRIDGE
  private struct Hosted: Sendable {
    let authority: BackendHOSTAccountControlAuthority
    let context: BackendHOSTAccountControlContext
  }
  @TaskLocal private static var hosted: Hosted?
  public static func withHostAuthority<T: Sendable>(_ authority: BackendHOSTAccountControlAuthority,
    context: BackendHOSTAccountControlContext, operation: @Sendable () async throws -> T) async throws -> T {
    try await $hosted.withValue(.init(authority: authority, context: context), operation: operation)
  }
  #endif

  static func withFence<T>(_ fence: BackendArrivalW6Background.Fence, operation: () throws -> T) throws -> T {
    if let authority = BackendArrivalW3Keys.mutationAuthority, authority.account !== fence.account {
      throw BackendArrivalB8Failure.changed
    }
    if let current = CloudArrivalWriteLifetime.current, current !== fence.account { throw BackendArrivalB8Failure.changed }
    if committing {
      guard heldFences.contains(ObjectIdentifier(fence.account)) else { throw BackendArrivalB8Failure.changed }
      return try fence.withAttachmentMutation(account: fence.account, operation)
    }
    func perform() throws -> T { try $accountHeld.withValue(true) { try withMutation(operation) } }
    if let roots {
      guard roots.account === fence.account else { throw BackendArrivalB8Failure.changed }
      return try roots.reservation.withCommit {
        try $rootHeld.withValue(true) { try fence.withAttachmentMutation(account: fence.account, perform) }
      }
    }
    return try fence.withMutation {
      try CloudArrivalWriteLifetime.$current.withValue(fence.account, operation: perform)
    }
  }

  static func withMutation<T>(_ operation: () throws -> T) throws -> T {
    var fences = BackendArrivalW3Keys.additionalOwnerFences
    if let authority = BackendArrivalW3Keys.mutationAuthority { fences += [authority.account, authority.attachment] }
    if let account = CloudArrivalWriteLifetime.current { fences.append(account) }
    if let roots { fences.append(roots.account) }
    let requested = Set(fences.map(ObjectIdentifier.init))
    if committing {
      guard requested.isSubset(of: heldFences) else { throw BackendArrivalB8Failure.changed }
      return try operation()
    }
    func granted() throws -> T {
      #if TD_HOST_ACCOUNT_BRIDGE
      func commit() throws -> T {
        if let hosted { return try hosted.authority.arrivalWithCommit(context: hosted.context, operation: operation) }
        return try operation()
      }
      #else
      func commit() throws -> T { try operation() }
      #endif
      func perform() throws -> T {
        try $heldFences.withValue(requested) { try $committing.withValue(true, operation: commit) }
      }
      if let callerScope { return try callerScope.withCurrentGrant(perform) }
      return try perform()
    }
    if let roots, !rootHeld {
      let account = BackendArrivalW3Keys.mutationAuthority?.account ?? CloudArrivalWriteLifetime.current
      guard account == nil || account === roots.account else { throw BackendArrivalB8Failure.changed }
      return try roots.reservation.withCommit {
        try CloudArrivalWriteLifetime.$current.withValue(roots.account) {
          try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount {
            try CloudArrivalWriteLifetime.$current.withValue(nil, operation: granted)
          }
        }
      }
    }
    if accountHeld {
      return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount {
        try CloudArrivalWriteLifetime.$current.withValue(nil, operation: granted)
      }
    }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation(granted)
  }
}
