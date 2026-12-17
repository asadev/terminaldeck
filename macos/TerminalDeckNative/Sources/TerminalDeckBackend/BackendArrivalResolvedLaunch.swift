import Foundation
import TerminalDeckNativeCore

/// A pending launch, not a runnable command or a write permit. Metadata never
/// crosses RPC and never gives an AI access to manual owners or the Bin.
public struct BackendArrivalResolvedLaunch: Sendable {
  public let input: BackendCreateSessionInput
  public let requirements: BackendArrivalW4AI.SessionRequirements

  /// G52's value initializer does not mint proof of an owner selection.
  public init(input: BackendCreateSessionInput,
    requirements: BackendArrivalW4AI.SessionRequirements) {
    self.input = input
    self.requirements = requirements
    proof = nil
  }

  /// Supplied by the retained profile/settings and registered-project owners.
  /// `complete` covers the project's helper declarations, including true zero.
  /// projectRevision is the actual project/helper declaration revision, not a
  /// clock or a revision inferred from this working directory.
  /// A manifest is retained in full: changing a helper version/package while
  /// waiting cannot silently change what this launch was waiting for.
  public struct Snapshot: Equatable, Sendable {
    public let subject: String
    public let input: BackendCreateSessionInput
    public let login: BackendAccountProfile?
    public let home: BackendAccountProfile?
    public let projectRevision: String
    public let helpers: [BackendArrivalPrograms.Manifest]
    public let complete: Bool
    public init(subject: String, input: BackendCreateSessionInput, login: BackendAccountProfile?,
      home: BackendAccountProfile? = nil, projectRevision: String,
      helpers: [BackendArrivalPrograms.Manifest], complete: Bool) {
      self.subject = subject
      self.input = input
      self.login = login
      self.home = home
      self.projectRevision = projectRevision
      self.helpers = helpers
      self.complete = complete
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.subject == rhs.subject && lhs.input == rhs.input && lhs.projectRevision == rhs.projectRevision &&
        lhs.complete == rhs.complete && sameAccount(lhs.login, rhs.login) && sameAccount(lhs.home, rhs.home) &&
        lhs.helpers.sorted { $0.toolId < $1.toolId } == rhs.helpers.sorted { $0.toolId < $1.toolId }
    }
    private static func sameAccount(_ lhs: BackendAccountProfile?, _ rhs: BackendAccountProfile?) -> Bool {
      switch (lhs, rhs) {
      case (nil, nil): return true
      case let (lhs?, rhs?):
        // Usage timestamps, labels and colours do not redirect a launch.
        return lhs.id == rhs.id && lhs.provider == rhs.provider && lhs.configDir == rhs.configDir &&
          lhs.system == rhs.system && lhs.loginStore == rhs.loginStore && lhs.keptSlots == rhs.keptSlots
      default: return false
      }
    }
  }

  /// Installation is inert. Native G03/G43 binds the SAME retained owners only
  /// after authenticated enabled/entitled activation. select may select once;
  /// current must read those exact IDs/roots/original manifests under the
  /// original caller grant, refusing unknown coverage or revoked authority.
  public struct Owners: Sendable {
    public let authority: BackendArrivalW4AI.Authority
    public let capabilities: ArrivalCapabilities?
    public let select: @Sendable (BackendCreateSessionInput, BackendProviderSpec, BackendLaunchContext) async throws -> Snapshot
    public let current: @Sendable (Snapshot, BackendLaunchContext) async throws -> Snapshot
    public init(authority: BackendArrivalW4AI.Authority, capabilities: ArrivalCapabilities?,
      select: @escaping @Sendable (BackendCreateSessionInput, BackendProviderSpec, BackendLaunchContext) async throws -> Snapshot,
      current: @escaping @Sendable (Snapshot, BackendLaunchContext) async throws -> Snapshot) {
      self.authority = authority
      self.capabilities = capabilities
      self.select = select
      self.current = current
    }
  }

  private struct Proof: Sendable {
    let resolver: BackendNativeProviders
    let metadata: BackendProviderSpec
    let snapshot: Snapshot
    let authority: BackendArrivalW4AI.Authority
    let check: @Sendable () async throws -> Void
  }
  private let proof: Proof?
  @TaskLocal public static var current: BackendArrivalResolvedLaunch?

  fileprivate init(snapshot: Snapshot, requirements: BackendArrivalW4AI.SessionRequirements,
    metadata: BackendProviderSpec, authority: BackendArrivalW4AI.Authority, resolver: BackendNativeProviders,
    check: @escaping @Sendable () async throws -> Void) {
    input = snapshot.input
    self.requirements = requirements
    proof = Proof(resolver: resolver, metadata: metadata, snapshot: snapshot, authority: authority, check: check)
  }

  public func revalidate() async throws {
    guard let proof else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try await proof.check()
  }

  /// G44 carries this scope across E9 and through AGS/launcher. It supplies S7's
  /// existing exact requirements; no extra task, observer, lease or pump exists.
  public func withValue<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
    try await revalidate()
    return try await Self.$current.withValue(self) {
      try await BackendArrivalB5LaunchScope.$requirements.withValue(requirements, operation: operation)
    }
  }

  /// Scalar launch composition may add permissions/argv. Selection may not
  /// redirect the project, provider, selected login or transcript home.
  public func requireInput(_ actual: BackendCreateSessionInput) throws {
    guard proof != nil, actual.provider == input.provider, actual.profileId == input.profileId,
      actual.homeProfileId == input.homeProfileId, actual.projectId == input.projectId,
      actual.cwd == input.cwd, actual.shellAgent == input.shellAgent,
      actual.taskID == input.taskID, actual.agentProfileID == input.agentProfileID,
      actual.agentInstructions == input.agentInstructions else { throw BackendArrivalW4AI.Failure.staleCatalog }
  }

  /// Called by the launch consumer before spawn, inside its actual owner
  /// transaction. This is a comparison, not acquisition of a new writer lease.
  public func requireAccount(_ actual: BackendAccountLaunch, provider: BackendProviderSpec) throws {
    guard let proof else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try proof.authority.checkSynchronous()
    guard provider.id == proof.metadata.id else { throw BackendSessionFailure.providerMismatch }
    let selected = proof.snapshot
    guard let login = selected.login else {
      guard actual.profile == nil, actual.homeProfileID == nil else { throw BackendArrivalW4AI.Failure.staleCatalog }
      return
    }
    let home = selected.home ?? login
    // The legacy Gemini system route has no profile in its launch value.
    let permitsNil = provider.id == "gemini" && login.system
    guard actual.profile?.id == login.id || (permitsNil && actual.profile == nil),
      actual.homeProfileID == (home.id == login.id ? nil : home.id) else { throw BackendArrivalW4AI.Failure.staleCatalog }
    if let variable = BackendAccountProfile.configEnvironment(provider.id), let directory = actual.environment[variable] {
      guard URL(fileURLWithPath: directory).standardizedFileURL.path == URL(fileURLWithPath: home.configDir).standardizedFileURL.path else {
        throw BackendArrivalW4AI.Failure.staleCatalog
      }
    } else if !home.system {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
  }

  func requireResolver(_ resolver: BackendNativeProviders) throws {
    guard let proof, proof.resolver === resolver else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
  }

  func providerMetadata() throws -> BackendProviderSpec {
    guard let proof else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    return proof.metadata
  }
}

extension BackendNativeProviders {
  public func bindArrivalMetadata(id: UUID, owners: BackendArrivalResolvedLaunch.Owners) throws {
    guard let capabilities = owners.capabilities, capabilities.enabled, capabilities.storageEntitled else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    guard arrivalMetadataOwners == nil else { throw BackendArrivalW4AI.Failure.busy }
    arrivalMetadataOwners = (id, UUID(), owners)
  }

  /// Exact attachment identity prevents an old stop from clearing a newer owner.
  public func clearArrivalMetadata(id: UUID) {
    if arrivalMetadataOwners?.id == id { arrivalMetadataOwners = nil }
  }

  public func arrivalResolve(_ input: BackendCreateSessionInput,
    context: BackendLaunchContext) async throws -> BackendArrivalResolvedLaunch {
    guard let binding = arrivalMetadataOwners else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    try await binding.owners.authority.check()
    try requireArrivalBinding(binding.id, generation: binding.generation)
    let metadata = try await arrivalProviderMetadata(input)
    try requireArrivalBinding(binding.id, generation: binding.generation)
    try await binding.owners.authority.check()
    try requireArrivalBinding(binding.id, generation: binding.generation)
    var selectedInput = input
    selectedInput.provider = metadata.id
    let selected = try await binding.owners.select(selectedInput, metadata, context)
    try await binding.owners.authority.check()
    try requireArrivalBinding(binding.id, generation: binding.generation)
    try Self.validateArrivalSnapshot(selected, requested: selectedInput, authority: binding.owners.authority)
    let requirements = try BackendArrivalB5LaunchScope.resolved(selected.input, provider: metadata,
      context: context, projectPrograms: Set(selected.helpers.map(\.toolId)))
    let resolved = BackendArrivalResolvedLaunch(snapshot: selected, requirements: requirements,
      metadata: metadata, authority: binding.owners.authority, resolver: self, check: { [self] in
        try await revalidateArrival(bindingID: binding.id, generation: binding.generation, selected: selected, metadata: metadata, context: context)
      })
    try await resolved.revalidate()
    return resolved
  }

  private func requireArrivalBinding(_ id: UUID, generation: UUID) throws {
    try Task.checkCancellation()
    guard arrivalMetadataOwners?.id == id, arrivalMetadataOwners?.generation == generation else { throw CancellationError() }
  }

  private func revalidateArrival(bindingID: UUID, generation: UUID, selected: BackendArrivalResolvedLaunch.Snapshot,
    metadata: BackendProviderSpec, context: BackendLaunchContext) async throws {
    try requireArrivalBinding(bindingID, generation: generation)
    guard let owners = arrivalMetadataOwners?.owners else { throw CancellationError() }
    try await owners.authority.check()
    try requireArrivalBinding(bindingID, generation: generation)
    // Explicit provider prevents a changed global default from selecting again.
    let provider = try await arrivalProviderMetadata(selected.input)
    guard provider.id == metadata.id, provider.command == metadata.command,
      provider.args == metadata.args, provider.resumeArgs == metadata.resumeArgs else { throw BackendArrivalW4AI.Failure.staleCatalog }
    try await owners.authority.check()
    try requireArrivalBinding(bindingID, generation: generation)
    let current = try await owners.current(selected, context)
    try await owners.authority.check()
    try requireArrivalBinding(bindingID, generation: generation)
    guard current.complete else { throw BackendArrivalW4AI.Failure.incompleteSource }
    guard current == selected else { throw BackendArrivalW4AI.Failure.staleCatalog }
  }

  private static func validateArrivalSnapshot(_ selected: BackendArrivalResolvedLaunch.Snapshot,
    requested: BackendCreateSessionInput, authority: BackendArrivalW4AI.Authority) throws {
    guard selected.complete else { throw BackendArrivalW4AI.Failure.incompleteSource }
    guard selected.subject == authority.subject,
      !selected.projectRevision.isEmpty, !selected.projectRevision.contains("\0"),
      let project = selected.input.projectId, !project.isEmpty, !project.contains("\0") else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    var permitted = requested
    permitted.projectId = selected.input.projectId
    permitted.profileId = selected.input.profileId
    permitted.homeProfileId = selected.input.homeProfileId
    guard selected.input == permitted,
      requested.projectId == nil || requested.projectId == selected.input.projectId,
      requested.profileId == nil || requested.profileId == selected.input.profileId,
      requested.homeProfileId == nil || requested.homeProfileId == selected.input.homeProfileId else {
      throw BackendArrivalW4AI.Failure.staleCatalog
    }
    if BackendCreateSessionInput.chatProviders.contains(selected.input.provider ?? "") {
      guard let login = selected.login, login.id == selected.input.profileId,
        login.provider == selected.input.provider, validArrivalProfile(login) else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
      if let home = selected.home {
        guard home.id == selected.input.homeProfileId, home.provider == login.provider,
          validArrivalProfile(home) else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
      } else if let homeID = selected.input.homeProfileId, homeID != login.id {
        throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
      }
    } else {
      guard selected.login == nil, selected.home == nil, selected.input.profileId == nil,
        selected.input.homeProfileId == nil else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
    }
    guard Set(selected.helpers.map(\.toolId)).count == selected.helpers.count else { throw BackendArrivalW4AI.Failure.incompleteSource }
    for helper in selected.helpers { try BackendArrivalPrograms.validate(helper) }
  }

  private static func validArrivalProfile(_ profile: BackendAccountProfile) -> Bool {
    !profile.id.isEmpty && !profile.id.contains(where: { $0.isNewline || $0 == "\0" }) &&
      profile.configDir.hasPrefix("/") && !profile.configDir.contains("\0")
  }
}
