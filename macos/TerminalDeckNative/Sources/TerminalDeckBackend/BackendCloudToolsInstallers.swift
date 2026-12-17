import Foundation
import TerminalDeckNativeCore

public enum BackendCloudToolsInstallers {
  /// The existing official installers select their current release; they cannot promise an old pinned version.
  /// The caller supplies the same authorization callback used by the existing install actions.
  public static func codingAIs(_ installer: BackendAIToolInstaller) -> [String: CloudToolsInstaller] {
    Dictionary(uniqueKeysWithValues: BackendAIToolInstallPlan.tools.map { tool in
      (tool, CloudToolsInstaller(id: "ai-tools:" + tool, supportsVersion: { $0 == "*" }, perform: { _ in
        let status = try await installer.install(tool, upgrade: true)
        switch status.state {
        case "installed": return .completed
        case "running": return .started
        default: return .blocked
        }
      }))
    })
  }
}

extension BackendCloudToolsInstallers {
  /// L2g supplies the existing official-package/download and installer owners here. There is no
  /// default filesystem, network, shell or global-package-manager implementation in an inert lane.
  /// These callbacks must verify the pinned artifact BEFORE executing it; observe independently
  /// checks the installed executable/version/physical destination afterwards.
  public struct Arrival: Sendable {
    public let disposition: @Sendable (BackendArrivalPrograms.Manifest) async throws -> BackendArrivalPrograms.Disposition
    public let resolveOfficial: @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> BackendArrivalPrograms.Package
    public let observe: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Observation?
    public let authorize: @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool
    public let osConsent: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent
    /// Bind the existing coding-AI installer/runner with its app-owned destination. Never call the
    /// legacy wildcard/latest installer as a fallback for a pinned request or a global install.
    /// The file owner rechecks current local marks before atomic activation and confines all writes
    /// and extracted/symlink targets to Request.destination, as with the existing settings owner.
    public let stageVerified: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Artifact
    public let codingAI: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult
    public let helper: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult
    public let changed: @Sendable (BackendArrivalPrograms.Snapshot) async -> Void
    /// True only when the wanted program is already installed and matches its kept mark, read offline.
    public let confirmed: @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> Bool
    public init(disposition: @escaping @Sendable (BackendArrivalPrograms.Manifest) async throws -> BackendArrivalPrograms.Disposition,
                confirmed: @escaping @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> Bool = { _, _ in false },
                resolveOfficial: @escaping @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> BackendArrivalPrograms.Package,
                observe: @escaping @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Observation?,
                authorize: @escaping @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool,
                osConsent: @escaping @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent,
                stageVerified: @escaping @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Artifact,
                codingAI: @escaping @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult,
                helper: @escaping @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult,
                changed: @escaping @Sendable (BackendArrivalPrograms.Snapshot) async -> Void) {
      self.disposition = disposition; self.resolveOfficial = resolveOfficial; self.observe = observe; self.authorize = authorize
      self.osConsent = osConsent; self.stageVerified = stageVerified; self.codingAI = codingAI; self.helper = helper; self.changed = changed
      self.confirmed = confirmed
    }
  }
  public static func arrival(_ adapter: Arrival) -> BackendArrivalPrograms.Ports {
    .init(disposition: adapter.disposition, resolveOfficial: adapter.resolveOfficial, inspect: adapter.observe, authorize: adapter.authorize,
          osConsent: adapter.osConsent, stageVerified: adapter.stageVerified, install: { request, artifact in
            try await BackendAIToolInstaller.installArrival(request, artifact: artifact, codingAI: adapter.codingAI, helper: adapter.helper)
          }, changed: adapter.changed, confirmed: adapter.confirmed)
  }
  /// Feed the SAME coordinator to the existing tools catalog and installation actions. The catalog
  /// still owns its existing authorization and fresh observations; this adds no second MCP door.
  public static func arrivalCatalog(_ owner: BackendArrivalPrograms,
                                    manifests: [BackendArrivalPrograms.Manifest]) throws -> [String: CloudToolsInstaller] {
    guard Set(manifests.map(\.toolId)).count == manifests.count else { throw BackendArrivalPrograms.Failure.invalidManifest }
    for manifest in manifests { try BackendArrivalPrograms.validate(manifest) }
    return Dictionary(uniqueKeysWithValues: manifests.map { manifest in
      let installer = CloudToolsInstaller(id: "arrival-tools:" + manifest.toolId,
        supportsVersion: { $0 == "*" || $0 == manifest.version }, perform: { context in
          let status = try await owner.install(toolId: manifest.toolId, expectedManifest: manifest, context: context)
          if status.state == .ready { return .completed }
          return status.reason == .installing ? .started : .blocked
        })
      return (manifest.toolId, installer)
    })
  }
}

extension BackendAIToolInstaller {
  /// Typed entry to the existing installer owner. The caller cannot substitute an arbitrary command,
  /// a home directory, a provider auth file or an admin-password mechanism for a verified package.
  public nonisolated static func installArrival(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    codingAI: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult,
    helper: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult) async throws -> BackendArrivalPrograms.InstallResult {
    try Task.checkCancellation()
    guard !artifact.reference.isEmpty, artifact.sha256 == request.package.sha256 else { return .blocked }
    if BackendAIToolInstallPlan.tools.contains(request.manifest.toolId) {
      guard case .appOwned = request.destination, !request.manifest.requiresOSConsent else {
        return .blocked
      }
      return try await codingAI(request, artifact)
    }
    guard case .helper = request.destination else { return .blocked }
    return try await helper(request, artifact)
  }
}

extension BackendCloudToolsInstallers {
  /// Bind the retained installer's adapter and its one observation together.
  /// Native composition uses both in its existing W4 owner bundle, after
  /// enabled/entitled account discovery; it does not subscribe a second time.
  public struct HelperAttachment: Sendable {
    public let arrival: Arrival
    public let observation: BackendArrivalW4AI.Observation
  }

  public static func helperAttachment(installer: BackendAIToolInstaller,
    ownership: BackendAIToolInstaller.ArrivalOwnership,
    io: BackendAIToolInstaller.ArrivalIO = .official) async throws -> HelperAttachment {
    let adapter = await installer.arrival(ownership: ownership, io: io)
    let observation = try await installer.arrivalObservation(ownership: ownership)
    return helperAttachment(adapter, ownership: ownership, observation: observation,
      execute: { request, artifact, rpc in
        try await installer.arrivalInstall(request, artifact: artifact, rpc: rpc)
      })
  }

  // Fixture IO uses the same adapter boundary; production always supplies G48
  // on the retained installer above, never CloudToolsInstaller.perform(RPC).
  static func helperAttachment(_ adapter: Arrival,
    ownership: BackendAIToolInstaller.ArrivalOwnership,
    observation: BackendArrivalW4AI.Observation,
    execute: @escaping BackendArrivalHelperRoute.Execute) -> HelperAttachment {
    let route = BackendArrivalHelperRoute(root: ownership.toolsRoot, authority: ownership.authority,
      adapter: adapter, execute: execute, drain: observation.cancel)
    let helpers = Arrival(disposition: adapter.disposition, confirmed: adapter.confirmed, resolveOfficial: adapter.resolveOfficial,
      observe: { request in
        if BackendAIToolInstallPlan.tools.contains(request.manifest.toolId) { return try await adapter.observe(request) }
        return try await route.inspect(request)
      }, authorize: { request, rpc in
        if BackendAIToolInstallPlan.tools.contains(request.manifest.toolId) { return try await adapter.authorize(request, rpc) }
        return try await route.authorize(request, rpc: rpc)
      }, osConsent: { request in
        if BackendAIToolInstallPlan.tools.contains(request.manifest.toolId) { return try await adapter.osConsent(request) }
        return try await route.consent(request)
      }, stageVerified: { request in
        if BackendAIToolInstallPlan.tools.contains(request.manifest.toolId) { return try await adapter.stageVerified(request) }
        return try await route.stage(request)
      }, codingAI: adapter.codingAI, helper: { request, artifact in
        try await route.install(request, artifact: artifact)
      }, changed: adapter.changed)
    return .init(arrival: helpers, observation: .init(events: observation.events, cancel: { await route.stop() }))
  }
}
