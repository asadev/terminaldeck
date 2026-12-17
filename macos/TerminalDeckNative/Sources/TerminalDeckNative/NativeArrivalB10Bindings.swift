import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Account-neutral references only. The enabled-account wave is the sole construction door.
@MainActor
enum NativeArrivalB10Bindings {
  struct Resolvers {
    let files: NativeArrivalW1ProjectsOwners.Resolve
    let code: NativeArrivalW2CodeBindings.Resolve
    let secrets: @MainActor @Sendable (NativeArrivalWaveContext) async throws -> BackendArrivalW3Keys.Bindings?
    let ai: NativeArrivalW4AI.Bind
    let browser: NativeArrivalW5BrowserFactory.BindOwners
    let background: @MainActor @Sendable (NativeArrivalWaveContext, BackendArrivalW6Background.Fence)
      async throws -> BackendArrivalW6Background.Owners

    static var production: Self {
      .init(files: NativeArrivalB1Files.make, code: NativeArrivalB2Code.make,
        secrets: NativeArrivalB3Secrets.make, ai: NativeArrivalB5AI.make,
        browser: NativeArrivalB7Browser.make, background: NativeArrivalB8Background.make)
    }
  }

  static func install() { install(.production) }

  static func install(_ resolvers: Resolvers) {
    NativeArrivalW1ProjectsOwners.resolve = resolvers.files
    NativeArrivalW2CodeBindings.resolve = resolvers.code
    NativeArrivalW3KeysOwners.resolve = resolvers.secrets
    NativeArrivalW4AI.bindOwners = resolvers.ai
    NativeArrivalW5BrowserFactory.bindOwners = resolvers.browser
    NativeArrivalW6BackgroundBindings.owners = resolvers.background
  }

  static func callerScope(_ context: NativeArrivalWaveContext,
    call: BackendMCPCallContext, arguments: NativeRPCValue) async throws -> BackendArrivalB10Scope {
    let owners = try await current(context, call: call)
    let joins = owners.production.joins
    let authority = try joins.authority()
    let grant = try await joins.arrivalB10Grant(call)
    let rpc = try await authority.rpc(call)
    let (tool, _) = try await joins.nativeTool(call)
    let caller = grant.caller
    let unrestricted = caller.kind == .local || caller.kind == .key && caller.folders == nil
    var registered: [PROJProject] = []
    var rootRevision: String?
    if !unrestricted {
      guard let registry = context.recordOwners?.registry else { throw ArrivalFailure.unavailable }
      let before = try registry.arrivalB1RootRevision()
      registered = try await registry.cloudLeanProjects()
      guard try registry.arrivalB1RootRevision() == before else { throw ArrivalFailure.unavailable }
      rootRevision = before
    }
    let folders: [String]?
    switch caller.kind {
    case .local: folders = nil
    case .key: folders = caller.folders
    case .session:
      guard let session = authority.prepared.manager.list().first(where: { $0.id == caller.sessionID && $0.exitCode == nil }) else {
        throw ArrivalFailure.unavailable
      }
      folders = try BackendAgentProjectAccess.roots(caller: caller, cwd: session.cwd, projects: registered)
    case .remote:
      let scope = try await authority.filesystemScope(rpc)
      guard !scope.unrestricted else { throw ArrivalFailure.unavailable }
      folders = Array(Set(scope.readRoots.map(\.path))).sorted()
    }
    // A missing provider-grant projection is not an empty provider inventory.
    // Refuse provider reads/actions before their owners run; other domains receive
    // no account-wide provider capability from this folder-bound scope.
    let providers: Set<String>? = unrestricted ? nil : []
    let needsProviders = arguments["provider"].string != nil || tool.hasPrefix("cloud.arrival.ai.")
      || tool == "cloud.arrival.provider_sign_in"
    if needsProviders, providers != nil {
      throw NativeRPCError(code: "scope-unavailable", message: "The serving caller has no provider-scoped Arrival capability.")
    }
    var projects: Set<String>?
    if !unrestricted {
      guard let folders else { throw ArrivalFailure.unavailable }
      projects = Set(registered.filter { project in
        project.id != PROJProjects.independentID && !project.folders.isEmpty
          && project.folders.allSatisfy { path in folders.contains { BackendCompositionAuthority.within(path, $0) } }
      }.map(\.id))
    }
    var partitions: [String: [String]] = [:]
    for project in registered {
      guard partitions.updateValue(project.folders, forKey: project.id) == nil else { throw ArrivalFailure.unavailable }
    }
    let projectFolders = unrestricted ? nil : partitions
    if let project = arguments["project"].string, let projects, !projects.contains(project) {
      guard let selected = arguments["folder"].string, let folders,
        folders.contains(where: { BackendCompositionAuthority.within(selected, $0) }),
        projectFolders?[project]?.contains(where: { BackendCompositionAuthority.within(selected, $0) }) == true else {
        throw NativeRPCError(code: "not-granted", message: "That project is outside this caller's current grant.")
      }
    }
    if let folder = arguments["folder"].string { _ = try await authority.knownFolder(folder, native: call) }
    _ = try await current(context, call: call)
    let fresh = try await joins.arrivalB10Grant(call)
    guard fresh.revision == grant.revision else { throw CancellationError() }
    if let rootRevision {
      guard let registry = context.recordOwners?.registry,
        try registry.arrivalB1RootRevision() == rootRevision else { throw ArrivalFailure.unavailable }
    }
    let revision = try BackendArrivalB10CallerScope.digest(.object([
      .init("grant", .string(grant.revision)), .init("roots", rootRevision.map(NativeRPCValue.string) ?? .null),
      .init("projects", projects.map { .array($0.sorted().map(NativeRPCValue.string)) } ?? .null),
      .init("folders", folders.map { .array($0.sorted().map(NativeRPCValue.string)) } ?? .null),
      .init("providers", providers.map { .array($0.sorted().map(NativeRPCValue.string)) } ?? .null)
    ]))
    let commit = try await joins.arrivalB10Commit(call, rpc: rpc, expected: grant)
    let expectedRoots = rootRevision
    let registry = context.recordOwners?.registry
    _ = try await current(context, call: call)
    return .init(subject: context.shared.subject, revision: revision, rpc: rpc,
      projects: projects, folders: folders, providers: providers,
      currentGrant: commit.map { serving in
        BackendArrivalB10GrantCommit { operation in
          // The actual writer already holds its exact account AND attachment fences.
          // G35 adds credential authority there; acquiring the account lifetime again
          // would recursively re-enter a lifetime already held by that writer.
          try serving.withCurrentGrant {
            if let expectedRoots {
              guard let registry, try registry.arrivalB1RootRevision() == expectedRoots else { throw ArrivalFailure.unavailable }
            }
            try operation()
          }
        }
      }, projectFolders: projectFolders)
  }

  static func deletionActor(_ context: NativeArrivalWaveContext,
    call: BackendMCPCallContext) async throws -> CloudDeleteActor {
    let owners = try await current(context, call: call)
    let device = context.shared.device
    let actor = try await owners.production.joins.arrivalB10DeletionActor(call,
      deviceID: device.deviceId, deviceName: device.displayName ?? device.label)
    _ = try await current(context, call: call)
    return actor
  }

  static func codeProgress(_ context: NativeArrivalWaveContext, status: BackendArrivalCode.Status) async {
    do {
      let shared = context.shared
      try await shared.check()
      guard shared.capabilities.enabled, shared.capabilities.storageEntitled, let owners = context.owners else { return }
      guard let slot = owners.production.arrivalB10ProgressOwner else { throw ArrivalFailure.unavailable }
      guard slot.subject == shared.subject, slot.lifetime === shared.lifetime else { return }
      try await slot.code(status)
    } catch is CancellationError {
      // Retired accounts cannot change the current account's presentation.
    } catch {
      context.owners?.production.report("Arrival code progress could not be delivered to the current progress owner.")
    }
  }

  private static func current(_ context: NativeArrivalWaveContext,
    call: BackendMCPCallContext) async throws -> NativeArrivalWaveOwners {
    try Task.checkCancellation()
    guard !call.cancellation.isCancelled else { throw CancellationError() }
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let owners = context.owners else { throw ArrivalFailure.unavailable }
    try await context.shared.check()
    guard !call.cancellation.isCancelled else { throw CancellationError() }
    return owners
  }
}

/// Retains the SAME W7 actor and presentation binding, never a second progress reporter.
@MainActor
final class NativeArrivalB10ProgressOwner {
  let subject: String
  let lifetime: CloudArrivalWriteLifetime
  let progress: BackendArrivalW7Progress
  let binding: NativeArrivalW7ProgressBinding

  init(subject: String, lifetime: CloudArrivalWriteLifetime,
    progress: BackendArrivalW7Progress, binding: NativeArrivalW7ProgressBinding) {
    self.subject = subject
    self.lifetime = lifetime
    self.progress = progress
    self.binding = binding
  }

  func code(_ status: BackendArrivalCode.Status) async throws {
    try lifetime.check()
    try await progress.codeStatus(status)
    try lifetime.check()
    try await binding.event("arrival.changed")
  }
}
