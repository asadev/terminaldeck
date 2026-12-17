import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeArrivalB5AI {
  enum Unavailable: Error, Equatable, Sendable {
    case settingsOwner, currentHookOwner, hostedHookFinalMutation, providerEvidence
  }

  static func make(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority) async throws -> BackendArrivalW4AI.Owners {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let production = context.owners?.production else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try await check(context, authority: authority)
    guard production.agentSettings != nil else { throw Unavailable.settingsOwner }
    _ = try production.arrivalB5Installer()
    // G73 is prepared by enabled account activation, before any wave factory. Never attach
    // another content owner here, including when a late source is still unavailable.
    _ = try await context.shared.engine.arrivalContent()
    let secrets = try await NativeArrivalB3Secrets.access(context)
    let shared = try await NativeArrivalSharedAIOwners.make(context, authority: authority, secrets: secrets)
    try await check(context, authority: authority)
    return try await make(context, authority: authority, shared: shared)
  }

  private static func check(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority) async throws {
    guard authority.subject == context.shared.subject,
      authority.lifetime === context.shared.lifetime else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try await context.shared.check()
    try await authority.check()
  }

  /// Required capabilities of the existing common/keeper owners. These have no
  /// defaults: missing ranges, originals, active inventory, marks or keepers
  /// cannot be represented by a complete empty source or a successful no-op.
  struct SharedOwners: Sendable {
    let entries: BackendArrivalW4AI.Entries
    let bytes: BackendArrivalW4AI.Bytes
    let additionalSettings: @Sendable () async throws -> BackendArrivalAISettings.Inventory
    let material: @Sendable (String) async throws -> BackendArrivalKeys.Sealed
    let captureAsset: @Sendable (BackendArrivalAISettings.Source) async throws -> BackendArrivalAISettings.Asset
    let placeAsset: @Sendable (BackendArrivalAISettings.AssetPlacement) async throws -> BackendArrivalAISettings.AssetReadBack
    let readAsset: @Sendable (BackendArrivalAISettings.AssetPlacement) async throws -> BackendArrivalAISettings.AssetReadBack
    let retainSettings: @Sendable (BackendArrivalAISettings.OwnedOriginal) throws -> Void
    let programDisposition: @Sendable (BackendArrivalPrograms.Manifest) async throws -> BackendArrivalPrograms.Disposition
    let authorizeInstall: @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool
    let consent: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent
    let installerMutation: @Sendable (BackendArrivalPrograms.Request, () throws -> Void) throws -> Void
    let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    let signInRequirements: @Sendable ([ArrivalEntry]) async throws -> [BackendArrivalProgramSignIns.Requirement]
    let providerObservation: @Sendable () async throws -> BackendArrivalW4AI.Observation
    let lifecycle: @Sendable (String) async throws -> [BackendArrivalW4AI.Event]
    let settingsManual: BackendArrivalComposition.ManualAccess?
    let programsManual: BackendArrivalComposition.ManualAccess?
  }

  static func make(_ context: NativeArrivalWaveContext, authority: BackendArrivalW4AI.Authority,
    shared: SharedOwners) async throws -> BackendArrivalW4AI.Owners {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let owners = context.owners, let sessions = owners.production.sessions,
      let settings = owners.production.agentSettings?.store,
      let security = owners.production.authority else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try await check(context, authority: authority)
    let installer = try owners.production.arrivalB5Installer()
    let files = try await NativeArrivalB1Files.fileAuthority(context)
    let paths = try await NativeArrivalB1Files.paths(context)
    let secrets = try await NativeArrivalB3Secrets.access(context)
    let chats = try await NativeArrivalB6Chats.make(context, authority: authority, secrets: secrets)
    try await authority.check()
    let rpc = try security.localContext()
    #if TD_HOST_ACCOUNT_BRIDGE
    guard let hooks = sessions.hookInstallation else { throw Unavailable.hostedHookFinalMutation }
    #else
    let hooks = sessions.hookInstallation
    #endif
    let declarations = await hooks.arrivalDeclarations()
    let capture: @Sendable (String, () throws -> Void) throws -> Void = { id, work in
      try files.withCapture(sourceId: id, operation: work)
    }
    let settingsCapture = BackendArrivalAISettings.CapturePorts(inventory: {
      try await authority.check()
      let homes = try await providerHomes(sessions: sessions, rpc: rpc)
      // The current B1 projection contains only registered project identities;
      // no session working folder is promoted to a project/root here.
      let currentPaths = try await NativeArrivalB1Files.paths(context)
      let projects = currentPaths.anchors.compactMap { anchor -> BackendCloudBrainProjectRoot? in
        guard anchor.identity.anchor == .project, let project = anchor.identity.projectId,
          let root = anchor.identity.rootId else { return nil }
        return .init(projectId: project, rootId: root, path: URL(fileURLWithPath: anchor.localPath))
      }
      let inventory = try await Self.inventory(homes: homes, projects: projects, paths: currentPaths, declarations: { source, file in
        var result: [BackendArrivalAISettings.Binding] = []
        try capture(source.id) { result = try declarations(source, file) }
        return result
      })
      let additional = try await shared.additionalSettings()
      guard additional.complete else { throw BackendArrivalAISettings.Failure.incompleteInventory }
      let sources = inventory.sources + additional.sources
      guard Set(sources.map(\.id)).count == sources.count,
        Set(sources.map(\.file)).count == sources.count else { throw BackendArrivalAISettings.Failure.duplicateIdentity }
      return .init(sources: sources, complete: true)
    }, read: { source in
      try BackendArrivalAISettings.ownedRead(source, paths: paths, withCapture: capture)
    }, disposition: { id in
      let entries = try await shared.entries.current()
      guard let entry = entries.first(where: { $0.kind == "ai-settings" && $0.recordId == id }) else {
        // First admission needs a durable original in the real kind owner.
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
      }
      switch try await shared.disposition(entry) {
      case .required: return .active
      case .notOnThisDevice: return .keepPublished
      case .onlyOnThisDevice, .syncOff: return .withheld
      }
    }, lock: { input in
      guard CloudSecretsCrypto.hash(input.bytes) == input.sha256 else { throw ArrivalFailure.checksumMismatch }
      let material = try await secrets.seal(input.bytes)
      guard material.rawBytes == Int64(input.bytes.count), material.rawSha256 == input.sha256 else {
        throw ArrivalFailure.checksumMismatch
      }
      return material.reference
    }, asset: shared.captureAsset, paths: paths)
    let settingsPlace = BackendArrivalAISettings.PlacePorts(paths: paths, current: { id in
      let entries = try await shared.entries.current()
      guard let entry = entries.first(where: { $0.kind == "ai-settings" && $0.recordId == id }) else {
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
      }
      switch try await shared.disposition(entry) {
      case .notOnThisDevice: return .notOnThisDevice
      case .onlyOnThisDevice, .syncOff: return .onlyOnThisDevice
      case .required: break
      }
      let record = try shared.entries.settingsRecord(entry)
      guard let file = record.files.first else { throw BackendArrivalW4AI.Failure.invalidEntry }
      return try await settings.arrivalCurrentSettings(subject: authority.subject, recordID: id,
        destination: URL(fileURLWithPath: paths.project(file)), withCapture: capture)
    }, unlock: { reference in
      let material = try await shared.material(reference)
      guard material.reference == reference else { throw ArrivalFailure.identityMismatch }
      return try await secrets.open(material)
    }, instanceHook: { try await hooks.arrivalInstanceHook($0) }, commit: { placement in
      let original = try await shared.entries.settingsEntry(placement.record)
      guard try shared.entries.settingsRecord(original) == placement.record else { throw CloudFailure.versionChanged }
      try await settings.arrivalCommit(placement, originalEntry: original, authority: authority,
        withPlacement: { entry, destination, work in
          try files.withPlacement(entry: entry, destination: destination, lifetime: authority.lifetime, operation: work)
        }, retain: shared.retainSettings)
    }, readBack: { placement in
      try BackendArrivalAISettings.ownedReadBack(placement, paths: paths, withCapture: capture)
    }, asset: shared.placeAsset, readAsset: shared.readAsset)
    let ownership = BackendAIToolInstaller.ArrivalOwnership(toolsRoot: context.dataRoot.appendingPathComponent("tools", isDirectory: true),
      authority: authority, disposition: shared.programDisposition, authorize: shared.authorizeInstall,
      consent: shared.consent, withOwnerMutation: shared.installerMutation)
    let installation = InstallBinding(authority: authority)
    let programPorts = installation.ports(await installer.arrival(ownership: ownership),
      codingAI: { request, artifact, rpc in
        try await installer.arrivalInstall(request, artifact: artifact, rpc: rpc)
      }, helper: { request, artifact, rpc in
        try await BackendArrivalHelperInstall.install(request, artifact: artifact, rpc: rpc,
          lifetime: authority.lifetime)
      })
    let evidence = ProviderRequirements(authority: authority)
    let auth = providerAuth(authority: authority, readContext: rpc, evidence: evidence,
      invoke: { channel, args, rpc in try await sessions.signIn.invoke(channel, args: args, context: rpc) })
    let manual = BackendArrivalW4AI.manuals([shared.settingsManual, shared.programsManual, chats.manual].compactMap { $0 })
    return .init(settingsCapture: settingsCapture, settingsPlace: settingsPlace, installer: programPorts,
      providerAuth: auth, chatsCapture: chats.chatsCapture, chatsPlace: chats.chatsPlace,
      appCapture: chats.appCapture, appPlace: chats.appPlace, entries: shared.entries, bytes: shared.bytes,
      disposition: shared.disposition, signInRequirements: { entries in
        try await evidence.read(entries, using: shared.signInRequirements)
      },
      localSessionRequirements: { try BackendArrivalB5LaunchScope.current() }, sessionRows: chats.sessionRows,
      whatsApp: chats.whatsApp, withSessionMove: chats.withSessionMove,
      observe: {
        try await observe(check: { try await authority.check() }, acquire: [
          { try await installer.arrivalObservation(ownership: ownership) },
          { await settings.arrivalObservation() },
          { try await chats.observe() },
          { try await shared.providerObservation() }
        ], stopped: { await installation.stop() })
      }, lifecycle: shared.lifecycle, manual: manual, toolScope: { call, args in
        // Resolve caller/account/grant revision before any provider or owner read.
        let scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: args)
        guard scope.subject == authority.subject, scope.projects == nil, scope.folders == nil else {
          // W4's frozen status shape has no project/folder partitions.
          throw NativeRPCError(code: "not-granted", message: "This AI setup view requires a matching provider scope.")
        }
        return try scope.withCurrentGrant {
          .init(subject: scope.subject, revision: scope.revision,
            providers: scope.providers ?? Set(BackendAIToolInstallPlan.tools))
        }
      }, report: { _ in await MainActor.run { owners.production.report("AI setup could not be verified.") } })
  }

  /// Acquire subscriptions in order and unwind only this attempt if a later supplier fails.
  /// A newer account's observers and the shared installer itself are never stopped here.
  nonisolated static func observe(check: @escaping @Sendable () async throws -> Void,
    acquire: [@Sendable () async throws -> BackendArrivalW4AI.Observation],
    stopped: @escaping @Sendable () async -> Void) async throws -> BackendArrivalW4AI.Observation {
    var owned: [BackendArrivalW4AI.Observation] = []
    do {
      try await check()
      for supplier in acquire {
        owned.append(try await supplier())
        try await check()
      }
    } catch {
      for observation in owned.reversed() { await observation.cancel() }
      await stopped()
      throw error
    }
    let merged = BackendArrivalW4AI.observations(owned)
    let drain = ObservationDrain(cancel: merged.cancel, stopped: stopped)
    return .init(events: merged.events, cancel: { await drain.stop() })
  }

  actor ObservationDrain {
    private let cancel: @Sendable () async -> Void
    private let stopped: @Sendable () async -> Void
    private var draining: Task<Void, Never>?
    init(cancel: @escaping @Sendable () async -> Void, stopped: @escaping @Sendable () async -> Void) {
      self.cancel = cancel
      self.stopped = stopped
    }
    func stop() async {
      if let draining {
        await draining.value
        return
      }
      let cancel = cancel
      let stopped = stopped
      let task = Task {
        await cancel()
        await stopped()
      }
      draining = task
      await task.value
    }
  }

  /// Only an original RPC handoff, not another installer or durable execution owner. The
  /// coordinator's install callback has no RPC parameter, so bind it to the exact approved
  /// Request here and consume it once. A nil RPC is retained only for an approved lifecycle call.
  actor InstallBinding {
    typealias Execute = @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact,
      NativeRPCContext?) async throws -> BackendArrivalPrograms.Observation
    private struct Admission: Sendable {
      let request: BackendArrivalPrograms.Request
      let rpc: NativeRPCContext?
    }
    private let authority: BackendArrivalW4AI.Authority
    private var attempts: [String: UUID] = [:]
    private var admitted: [String: Admission] = [:]
    private var stopped = false

    init(authority: BackendArrivalW4AI.Authority) { self.authority = authority }

    nonisolated func ports(_ base: BackendCloudToolsInstallers.Arrival,
      codingAI: @escaping Execute, helper: @escaping Execute) -> BackendCloudToolsInstallers.Arrival {
      .init(disposition: base.disposition, resolveOfficial: base.resolveOfficial, observe: base.observe,
        authorize: { request, rpc in try await self.authorize(request, rpc: rpc, using: base.authorize) },
        osConsent: base.osConsent, stageVerified: base.stageVerified,
        codingAI: { request, artifact in try await self.execute(request, artifact: artifact, using: codingAI) },
        helper: { request, artifact in try await self.execute(request, artifact: artifact, using: helper) },
        changed: base.changed)
    }

    private func authorize(_ request: BackendArrivalPrograms.Request, rpc: NativeRPCContext?,
      using authorize: @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool) async throws -> Bool {
      try await authority.check()
      guard !stopped else { throw CancellationError() }
      let tool = request.manifest.toolId
      let attempt = UUID()
      attempts[tool] = attempt
      admitted[tool] = nil
      do {
        let allowed = try await authorize(request, rpc)
        try await authority.check()
        guard !stopped, attempts[tool] == attempt else { throw CancellationError() }
        attempts[tool] = nil
        if allowed { admitted[tool] = Admission(request: request, rpc: rpc) }
        return allowed
      } catch {
        if attempts[tool] == attempt {
          attempts[tool] = nil
          admitted[tool] = nil
        }
        throw error
      }
    }

    private func execute(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
      using execute: Execute) async throws -> BackendArrivalPrograms.InstallResult {
      try await authority.check()
      guard !stopped else { throw CancellationError() }
      guard let admission = admitted[request.manifest.toolId], admission.request == request,
        !artifact.reference.isEmpty, artifact.sha256 == request.package.sha256 else {
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
      }
      admitted[request.manifest.toolId] = nil
      let observed = try await execute(request, artifact, admission.rpc)
      try await authority.check()
      guard !stopped, observed.packageVerified, observed.executableVerified,
        observed.packageSHA256 == request.package.sha256, observed.version == request.package.version,
        request.manifest.executableNames.contains(observed.executableName), observed.executable.isFileURL else {
        throw BackendArrivalW4AI.Failure.invalidEntry
      }
      if case .appOwned(let root) = request.destination {
        let prefix = root.standardizedFileURL.path + "/"
        guard observed.executable.standardizedFileURL.path.hasPrefix(prefix) else {
          throw BackendArrivalW4AI.Failure.invalidEntry
        }
      }
      return .completed
    }

    func stop() {
      stopped = true
      attempts.removeAll()
      admitted.removeAll()
    }
  }

  private nonisolated static func inventory(homes: [BackendCloudBrainProviderHome], projects: [BackendCloudBrainProjectRoot],
    paths: BackendArrivalPaths, declarations: @escaping @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding]) async throws
    -> BackendArrivalAISettings.Inventory {
    // A non-main actor owns disk enumeration, rather than blocking the UI actor.
    try await InventoryReader().read(homes: homes, projects: projects, paths: paths, declarations: declarations)
  }
  private actor InventoryReader {
    func read(homes: [BackendCloudBrainProviderHome], projects: [BackendCloudBrainProjectRoot], paths: BackendArrivalPaths,
      declarations: @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding]) throws -> BackendArrivalAISettings.Inventory {
      try BackendArrivalAISettings.ownedInventory(homes: homes, projects: projects, paths: paths, declarations: declarations)
    }
  }
  private static func providerHomes(sessions: BackendCompositionSessions, rpc: NativeRPCContext) async throws -> [BackendCloudBrainProviderHome] {
    let read: @Sendable () async throws -> [BackendCloudBrainProviderHome] = {
      let profiles = try await sessions.profiles.list(provider: nil)
      let homes = profiles.filter { BackendAIToolInstallPlan.tools.contains($0.provider) }.map {
        BackendCloudBrainProviderHome(provider: $0.provider, profileId: $0.id, home: URL(fileURLWithPath: $0.configDir))
      }
      let configuration = await sessions.agentSettingsAccountConfiguration()
      return homes + [.init(provider: "agents", profileId: "shared", home: configuration.homeDirectory.appendingPathComponent(".agents", isDirectory: true))]
    }
    #if TD_HOST_ACCOUNT_BRIDGE
    return try await BackendHOSTProfileScope.withContext(rpc, operation: read)
    #else
    return try await read()
    #endif
  }

  /// Cache only the provider owner's attested requirement projection, supplied with the
  /// already selected entries. Inspection never fetches a whole-account inventory to filter it.
  actor ProviderRequirements {
    private let authority: BackendArrivalW4AI.Authority
    private var requirements: Set<BackendArrivalProgramSignIns.Requirement>?
    private var selection = UUID()
    init(authority: BackendArrivalW4AI.Authority) { self.authority = authority }

    func read(_ entries: [ArrivalEntry],
      using read: @Sendable ([ArrivalEntry]) async throws -> [BackendArrivalProgramSignIns.Requirement]) async throws
      -> [BackendArrivalProgramSignIns.Requirement] {
      try await authority.check()
      let selection = UUID()
      self.selection = selection
      requirements = nil
      let values = try await read(entries)
      try await authority.check()
      guard self.selection == selection else {
        throw BackendArrivalW4AI.Failure.staleCatalog
      }
      requirements = Set(values)
      return values
    }

    func requiresSignIn(_ requirement: BackendArrivalProgramSignIns.Requirement) async throws -> Bool {
      try await authority.check()
      guard let requirements else { throw Unavailable.providerEvidence }
      return requirements.contains(requirement)
    }
  }

  nonisolated static func providerAuth(authority: BackendArrivalW4AI.Authority,
    readContext: NativeRPCContext, evidence: ProviderRequirements,
    invoke: @escaping @Sendable (String, [NativeRPCValue], NativeRPCContext) async throws -> NativeRPCValue)
    -> BackendArrivalProgramSignIns.Ports {
    let inspect: @Sendable (BackendArrivalProgramSignIns.Requirement, NativeRPCContext?) async throws -> BackendArrivalProgramSignIns.Inspection = { requirement, rpc in
      try await authority.check()
      let value = try await invoke("profiles:signin", [.string(requirement.profileId),
        .object([.init("provider", .string(requirement.provider)), .init("refresh", .bool(true))])], rpc ?? readContext)
      try await authority.check()
      guard value["provider"].string == requirement.provider, value["profileId"].string == requirement.profileId else {
        throw BackendArrivalW4AI.Failure.invalidEntry
      }
      if value["state"].string == "signed-in" { return .signedIn }
      // A signed-out/unknown answer is not evidence of an unsafe rotating token. G03/G53's
      // provider-bound requirement projection is the only source of that classification.
      return try await evidence.requiresSignIn(requirement) ? .deviceBoundRotatingSignIn : .unavailable
    }
    return .init(inspect: { try await inspect($0, nil) }, authorize: { requirement, rpc in
      try await authority.check()
      guard rpc != nil else { return false }
      return try await evidence.requiresSignIn(requirement)
    }, openProviderSignIn: { _ in throw Unavailable.providerEvidence }, changed: { _ in },
      openProviderSignInWithContext: { requirement, rpc in
        guard let rpc else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
        try await authority.check()
        guard try await evidence.requiresSignIn(requirement) else { throw Unavailable.providerEvidence }
        // This is the original approved RPC. The existing owner retains own-login consent,
        // provider limits and final action authorization in both compile configurations.
        _ = try await invoke("profiles:signin-start", [.string(requirement.profileId)], rpc)
        try await authority.check()
      }, inspectWithContext: inspect)
  }

  static func requiredFiles(_ context: NativeArrivalWaveContext) async throws {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let production = context.owners?.production, let sessions = production.sessions,
      let security = production.authority else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    guard let mutation = BackendArrivalW4AI.mutationAuthority,
      mutation.subject == context.shared.subject, mutation.lifetime === context.shared.lifetime,
      BackendArrivalAISettings.fileMutation != nil else {
      // This signature has no explicit attachment parameter. A caller must
      // carry its actual final-write authority, rather than just an account.
      throw Unavailable.currentHookOwner
    }
    _ = try security.localContext()
    #if TD_HOST_ACCOUNT_BRIDGE
    guard let hooks = sessions.hookInstallation else {
      // Existing hooks:sync transports RPC/attachment approval, but has no
      // final Arrival account+attachment write fence. No new host channel/restart.
      throw Unavailable.hostedHookFinalMutation
    }
    #else
    let hooks = sessions.hookInstallation
    #endif
    try await check(context, authority: mutation)
    let requirements = try BackendArrivalB5LaunchScope.current()
    let targets = Set(requirements.settingsProviders)
    try await mutation.call {
      for target in targets.sorted(by: { ($0.provider, $0.profileId) < ($1.provider, $1.profileId) }) {
        try await hooks.arrivalAlign(provider: target.provider, profileId: target.profileId, authority: mutation)
      }
    }
    try await check(context, authority: mutation)
  }
}
