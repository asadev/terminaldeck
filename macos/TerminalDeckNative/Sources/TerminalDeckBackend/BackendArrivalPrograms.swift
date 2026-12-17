import Foundation
import TerminalDeckNativeCore

/// Inert until L2g binds the authenticated catalog, existing installer and local tool discovery.
/// Manifests describe packages, never commands, provider homes or credentials.
public actor BackendArrivalPrograms {
  public enum Source: String, Codable, Equatable, Sendable { case vendor, npm, brew, winget }
  public struct Verification: Codable, Equatable, Sendable {
    public let sha256: String?
    public init(sha256: String? = nil) { self.sha256 = sha256 }
  }
  public struct Manifest: Codable, Equatable, Sendable {
    public let toolId: String
    public let source: Source
    public let package: String
    public let version: String?
    public let platformPackages: [String: String]
    public let executableNames: [String]
    public let verification: Verification
    public let requiresOSConsent: Bool
    public init(toolId: String, source: Source, package: String, version: String? = nil,
                platformPackages: [String: String] = [:], executableNames: [String],
                verification: Verification = .init(), requiresOSConsent: Bool = false) {
      self.toolId = toolId; self.source = source; self.package = package; self.version = version
      self.platformPackages = platformPackages; self.executableNames = executableNames
      self.verification = verification; self.requiresOSConsent = requiresOSConsent
    }
  }
  /// Returned by a LOCAL official-package resolver, not trusted merely because a Cloud manifest said so.
  /// artifactId is an opaque reference to a verified vendor/registry artifact, never shell text.
  public struct Package: Equatable, Sendable {
    public let source: Source
    public let package: String
    public let version: String
    public let sha256: String
    public let artifactId: String
    public init(source: Source, package: String, version: String, sha256: String, artifactId: String) {
      self.source = source; self.package = package; self.version = version
      self.sha256 = sha256; self.artifactId = artifactId
    }
  }
  public enum Destination: Equatable, Sendable {
    /// Existing installer must constrain ALL writes, including links/extraction, to this app-owned root.
    case appOwned(URL)
    /// Helpers use the existing package owner. Privilege is never supplied by this coordinator.
    case helper
  }
  public struct Request: Equatable, Sendable {
    public let operationId: UUID
    public let manifest: Manifest
    public let package: Package
    public let platform: String
    public let destination: Destination
  }
  /// Package digest is independently checked on downloaded bytes; executable verification includes a
  /// fresh runnable/version probe and physical path containment (including symlink targets) by discovery.
  /// A package-manager exit code or echoed manifest is not an observation.
  public struct Observation: Equatable, Sendable {
    public let version: String
    public let packageSHA256: String
    public let executableName: String
    public let executable: URL
    public let packageVerified: Bool
    public let executableVerified: Bool
    public init(version: String, packageSHA256: String, executableName: String, executable: URL,
                packageVerified: Bool, executableVerified: Bool) {
      self.version = version; self.packageSHA256 = packageSHA256; self.executableName = executableName
      self.executable = executable; self.packageVerified = packageVerified; self.executableVerified = executableVerified
    }
  }
  /// The existing download owner returns this only after streaming/hash verification of the exact
  /// official package bytes. The reference stays device-local and is never exported as content.
  public struct Artifact: Equatable, Sendable {
    public let reference: String
    public let sha256: String
    public init(reference: String, sha256: String) { self.reference = reference; self.sha256 = sha256 }
  }
  /// Read from the released per-device kind switch/local mark owner; never stored in a manifest.
  public enum Disposition: Equatable, Sendable { case required, notOnThisDevice, syncOff }
  public enum InstallResult: Equatable, Sendable { case completed, started, blocked }
  public enum Consent: Equatable, Sendable { case satisfied, waiting }
  public enum Waiting: String, Codable, Sendable {
    case inventory, missing, installing, unavailable, unsupported, untrustedPackage, version, checksum
    case executable, destination, approval, osConsent, installFailed, cancelled, notOnThisDevice, syncOff
  }
  public enum State: String, Codable, Sendable { case ready, waiting }
  public struct Status: Equatable, Sendable {
    public let toolId: String
    public let state: State
    public let reason: Waiting?
    public let retryable: Bool
  }
  public struct Snapshot: Equatable, Sendable {
    public let generation: String?
    public let inventoryKnown: Bool
    public let programs: [Status]
    public var ready: Bool { generation != nil && inventoryKnown && programs.allSatisfy { $0.state == .ready } }
    /// Excluded programs are not reported as physically installed/verified.
    public var requiredSetComplete: Bool {
      generation != nil && inventoryKnown && programs.allSatisfy {
        $0.state == .ready || $0.reason == .notOnThisDevice || $0.reason == .syncOff
      }
    }
  }
  public enum Failure: Error, Equatable, Sendable { case invalidManifest, unknownProgram, busy, notReady, selectionChanged }
  public struct Ports: Sendable {
    public let disposition: @Sendable (Manifest) async throws -> Disposition
    public let resolveOfficial: @Sendable (Manifest, String) async throws -> Package
    public let inspect: @Sendable (Request) async throws -> Observation?
    /// Reuse the existing person/seat gate for requested actions and authenticated lifecycle authority
    /// for automatic arrival. nil context is lifecycle, not an approval flag supplied by an AI.
    public let authorize: @Sendable (Request, NativeRPCContext?) async throws -> Bool
    /// Only the existing Homebrew/system consent owner may ask macOS for its password. No app sheet,
    /// sudo, askpass, credential bytes or simulated key presses pass through these ports.
    public let osConsent: @Sendable (Request) async throws -> Consent
    public let stageVerified: @Sendable (Request) async throws -> Artifact
    public let install: @Sendable (Request, Artifact) async throws -> InstallResult
    public let changed: @Sendable (Snapshot) async -> Void
    /// An installed program at the wanted version, confirmed from disk without the network.
    public let confirmed: @Sendable (Manifest, String) async throws -> Bool
    public init(disposition: @escaping @Sendable (Manifest) async throws -> Disposition,
                resolveOfficial: @escaping @Sendable (Manifest, String) async throws -> Package,
                inspect: @escaping @Sendable (Request) async throws -> Observation?,
                authorize: @escaping @Sendable (Request, NativeRPCContext?) async throws -> Bool,
                osConsent: @escaping @Sendable (Request) async throws -> Consent,
                stageVerified: @escaping @Sendable (Request) async throws -> Artifact,
                install: @escaping @Sendable (Request, Artifact) async throws -> InstallResult,
                changed: @escaping @Sendable (Snapshot) async -> Void,
                confirmed: @escaping @Sendable (Manifest, String) async throws -> Bool = { _, _ in false }) {
      self.disposition = disposition; self.resolveOfficial = resolveOfficial; self.inspect = inspect; self.authorize = authorize
      self.osConsent = osConsent; self.stageVerified = stageVerified; self.install = install; self.changed = changed
      self.confirmed = confirmed
    }
    public func confirming(_ also: @escaping @Sendable (Manifest) async -> Bool) -> Ports {
      let confirmed = confirmed
      return .init(disposition: disposition, resolveOfficial: resolveOfficial, inspect: inspect, authorize: authorize,
        osConsent: osConsent, stageVerified: stageVerified, install: install, changed: changed,
        confirmed: { manifest, platform in
          if try await confirmed(manifest, platform) { return true }
          return await also(manifest)
        })
    }
  }

  private let platform: String
  private let toolsRoot: URL
  private let ports: Ports
  private var generation: String?
  private var manifests: [String: Manifest]?
  private var statuses: [String: Status] = [:]
  private var inFlight: Set<String> = []
  private var pending: [String: UUID] = [:]
  private var activeRequests: [String: UUID] = [:]
  private var completionObserved: Set<UUID> = []
  private var selection = UUID()
  private var failures: [String: String] = [:]

  public init(platform: String, appToolsRoot: URL, ports: Ports) throws {
    guard platform == "macos-arm64" || platform == "macos-x86_64", Self.absolute(appToolsRoot) else {
      throw Failure.invalidManifest
    }
    self.platform = platform; toolsRoot = appToolsRoot; self.ports = ports
  }
  /// Unknown inventory stays waiting; an explicit empty inventory is known. Replacing a selection
  /// while its installer owns a write is refused, so an old account cannot finish into a new one.
  public func begin(generation: String, manifests: [Manifest]?) throws {
    guard inFlight.isEmpty, pending.isEmpty else { throw Failure.busy }
    guard !generation.isEmpty else { throw Failure.invalidManifest }
    if let manifests {
      guard Set(manifests.map(\.toolId)).count == manifests.count else { throw Failure.invalidManifest }
      for manifest in manifests { try Self.validate(manifest) }
    }
    self.generation = generation
    self.manifests = manifests.map { Dictionary(uniqueKeysWithValues: $0.map { ($0.toolId, $0) }) }
    statuses = [:]; selection = UUID()
  }
  public func status() -> Snapshot {
    Snapshot(generation: generation, inventoryKnown: manifests != nil,
             programs: (manifests ?? [:]).keys.sorted().map { statuses[$0] ?? Self.waiting($0, .missing) })
  }
  /// Released catch-up cannot supply a person's store purchase or macOS password. Keep one
  /// truthful waiting row without resolving or executing a package on their behalf.
  @discardableResult public func waitForPerson(toolId: String) async throws -> Status {
    guard let manifest = manifests?[toolId], manifest.requiresOSConsent else { throw Failure.invalidManifest }
    guard !inFlight.contains(toolId), pending[toolId] == nil else { throw Failure.busy }
    if let current = statuses[toolId], current.reason == .osConsent { return current }
    return await report(toolId, reason: .osConsent)
  }
  /// Event-driven recheck after installer completion, a tool/path change or a retry. Never polls.
  @discardableResult public func verify(toolId: String) async throws -> Status {
    guard inFlight.insert(toolId).inserted else { return Self.waiting(toolId, .installing) }
    let pendingId = pending[toolId]
    defer {
      inFlight.remove(toolId)
      if let pendingId { completionObserved.remove(pendingId) }
    }
    let token = selection
    do {
      let request = try await request(toolId, token: token)
      let observation = try await ports.inspect(request)
      try await requirePlacement(request.manifest, token: token)
      let reason = Self.reason(observation, request: request)
      if reason == nil { pending[toolId] = nil }
      return await report(toolId, reason: pending[toolId] != nil ? .installing : reason)
    } catch {
      try check(token, cancellation: false)
      if error is CancellationError {
        if let operationId = pending[toolId], completionObserved.contains(operationId) { pending[toolId] = nil }
        _ = await report(toolId, reason: .cancelled); throw error
      }
      if let failure = error as? Failure { throw failure }
      return await report(toolId, reason: Self.reason(error))
    }
  }
  /// Bind the existing installer's finished/failed event here, including a background failure with
  /// no executable. It releases the pending fence and performs fresh verification, without polling.
  @discardableResult public func installerDidFinish(toolId: String, operationId: UUID) async throws -> Status {
    guard manifests?[toolId] != nil else { throw Failure.unknownProgram }
    guard pending[toolId] == operationId || activeRequests[toolId] == operationId else {
      return statuses[toolId] ?? Self.waiting(toolId, .missing)
    }
    if inFlight.contains(toolId) {
      // A synchronous finish event can arrive before install returns .started. Keep that event;
      // the active operation performs verification once its own outside callback returns.
      completionObserved.insert(operationId)
      return Self.waiting(toolId, .installing)
    }
    pending[toolId] = nil
    return try await verify(toolId: toolId)
  }
  /// Only this path changes packages. It shares the existing installer gate and never launches an AI.
  @discardableResult public func install(toolId: String, expectedManifest: Manifest? = nil, context: NativeRPCContext? = nil) async throws -> Status {
    if let expectedManifest, manifests?[toolId] != expectedManifest { throw Failure.selectionChanged }
    if pending[toolId] != nil { return Self.waiting(toolId, .installing) }
    guard inFlight.insert(toolId).inserted else { return Self.waiting(toolId, .installing) }
    defer {
      inFlight.remove(toolId)
      if let operationId = activeRequests.removeValue(forKey: toolId) { completionObserved.remove(operationId) }
    }
    let token = selection
    do {
      if let manifest = manifests?[toolId], try await ports.confirmed(manifest, platform) {
        // Already installed at the wanted version: confirmed from disk, no network and no rebuild.
        try await requirePlacement(manifest, token: token)
        note(toolId, reason: nil)
        return await report(toolId, reason: nil)
      }
      let request = try await request(toolId, token: token)
      let before = try await ports.inspect(request)
      try await requirePlacement(request.manifest, token: token)
      if Self.reason(before, request: request) == nil { note(toolId, reason: nil); return await report(toolId, reason: nil) }
      // Invalidate a prior ready observation before an outside action can suspend.
      _ = await report(toolId, reason: .installing)
      guard try await ports.authorize(request, context) else { return await report(toolId, reason: .approval) }
      try await requirePlacement(request.manifest, token: token)
      if request.manifest.requiresOSConsent {
        guard try await ports.osConsent(request) == .satisfied else { return await report(toolId, reason: .osConsent) }
        try check(token)
      }
      let artifact = try await ports.stageVerified(request)
      try check(token)
      guard Self.text(artifact.reference), artifact.sha256 == request.package.sha256 else {
        return await report(toolId, reason: .checksum)
      }
      try await requirePlacement(request.manifest, token: token)
      activeRequests[toolId] = request.operationId
      let result = try await ports.install(request, artifact)
      if result == .started { pending[toolId] = request.operationId }
      try check(token)
      switch result {
      case .started: return await report(toolId, reason: .installing)
      case .blocked:
        note(toolId, reason: .installFailed)
        return await report(toolId, reason: .installFailed)
      case .completed:
        let after = try await ports.inspect(request)
        try await requirePlacement(request.manifest, token: token)
        note(toolId, reason: Self.reason(after, request: request))
        return await report(toolId, reason: Self.reason(after, request: request))
      }
    } catch {
      try check(token, cancellation: false)
      if error is CancellationError {
        if let operationId = pending[toolId], completionObserved.contains(operationId) { pending[toolId] = nil }
        _ = await report(toolId, reason: .cancelled); throw error
      }
      if let failure = error as? Failure { throw failure }
      note(toolId, reason: Self.reason(error), error: error)
      return await report(toolId, reason: Self.reason(error))
    }
  }
  /// One log line with the real cause each time a program's failure changes; none while it repeats.
  private func note(_ toolId: String, reason: Waiting?, error: Error? = nil) {
    guard let reason, ![.installing, .approval, .osConsent, .cancelled, .notOnThisDevice, .syncOff].contains(reason) else {
      if reason == nil { failures[toolId] = nil }
      return
    }
    let line = toolId + " could not be installed (" + reason.rawValue
      + (error.flatMap { $0 is Rejected ? nil : ": " + String(describing: $0) } ?? "") + ")"
    guard failures[toolId] != line else { return }
    failures[toolId] = line
    CloudSyncDiagnostics.shared.info("AI programs on this Mac: " + line)
  }
  /// Bind this barrier at session construction, alongside the existing settings and provider owners.
  /// An unrelated helper's P2 install never blocks a verified provider; project helper requirements
  /// still use the existing CloudToolsCatalog. No start/send/resume-turn callback exists here.
  public func beforeFirstLocalSession(provider: String, profileId: String = "default",
                                      settings: BackendArrivalAISettings, signIns: BackendArrivalProgramSignIns) async throws {
    let token = selection
    guard generation != nil, manifests?[provider] != nil,
          statuses[provider]?.state == .ready, !inFlight.contains(provider), pending[provider] == nil else { throw Failure.notReady }
    let settingsStatus = await settings.status()
    let signInStatus = await signIns.status()
    guard settingsStatus.generation == generation, signInStatus.generation == generation else { throw Failure.notReady }
    try await settings.beforeFirstLocalSession(provider: provider, profileId: profileId)
    try await signIns.beforeFirstLocalSession(provider: provider, profileId: profileId)
    try check(token)
    let currentSettings = await settings.status()
    let currentSignIns = await signIns.status()
    try check(token)
    guard currentSettings.generation == generation, currentSettings.ready,
          currentSignIns.generation == generation,
          currentSignIns.statuses.contains(where: { $0.requirement.provider == provider && $0.requirement.profileId == profileId && $0.ready }),
          statuses[provider]?.state == .ready, !inFlight.contains(provider), pending[provider] == nil else { throw Failure.notReady }
  }

  private func request(_ toolId: String, token: UUID) async throws -> Request {
    guard let manifest = manifests?[toolId] else { throw Failure.unknownProgram }
    try await requirePlacement(manifest, token: token)
    if manifest.source == .winget || (BackendAIToolInstallPlan.tools.contains(toolId) && manifest.requiresOSConsent) {
      throw Rejected(reason: .unsupported)
    }
    try Task.checkCancellation()
    let package = try await ports.resolveOfficial(manifest, platform)
    try check(token)
    guard package.source == manifest.source,
          package.package == (manifest.platformPackages[platform] ?? manifest.package),
          Self.text(package.version), !["*", "latest"].contains(package.version),
          manifest.version == nil || manifest.version == package.version,
          Self.hash(package.sha256), Self.text(package.artifactId) else { throw Rejected(reason: .untrustedPackage) }
    if let expected = manifest.verification.sha256, expected != package.sha256 { throw Rejected(reason: .checksum) }
    let destination: Destination = BackendAIToolInstallPlan.tools.contains(toolId)
      ? .appOwned(toolsRoot.appendingPathComponent(toolId, isDirectory: true)) : .helper
    return Request(operationId: UUID(), manifest: manifest, package: package, platform: platform, destination: destination)
  }
  private func requirePlacement(_ manifest: Manifest, token: UUID) async throws {
    try check(token)
    let disposition = try await ports.disposition(manifest)
    try check(token)
    switch disposition {
    case .required: return
    case .notOnThisDevice: throw Rejected(reason: .notOnThisDevice)
    case .syncOff: throw Rejected(reason: .syncOff)
    }
  }
  private func check(_ token: UUID, cancellation: Bool = true) throws {
    guard selection == token else { throw Failure.selectionChanged }
    if cancellation { try Task.checkCancellation() }
  }
  private func report(_ toolId: String, reason: Waiting?) async -> Status {
    let value = reason.map { Self.waiting(toolId, $0) } ?? Status(toolId: toolId, state: .ready, reason: nil, retryable: false)
    statuses[toolId] = value
    await ports.changed(status())
    // A finish may arrive during publication too. Consume it before releasing this operation's
    // fence; a second report cannot recurse on the same id because pending is cleared first.
    if let operationId = pending[toolId], completionObserved.remove(operationId) != nil {
      pending[toolId] = nil
      do {
        let request = try await request(toolId, token: selection)
        let observation = try await ports.inspect(request)
        try await requirePlacement(request.manifest, token: selection)
        return await report(toolId, reason: Self.reason(observation, request: request))
      } catch {
        return await report(toolId, reason: error is CancellationError ? .cancelled : Self.reason(error))
      }
    }
    return value
  }
  private struct Rejected: Error { let reason: Waiting }
  private nonisolated static func reason(_ error: Error) -> Waiting {
    (error as? Rejected)?.reason ?? .unavailable
  }
  private nonisolated static func reason(_ observation: Observation?, request: Request) -> Waiting? {
    guard let observation else { return .missing }
    guard observation.packageVerified, observation.packageSHA256 == request.package.sha256 else { return .checksum }
    guard observation.version == request.package.version else { return .version }
    guard observation.executableVerified, request.manifest.executableNames.contains(observation.executableName),
          absolute(observation.executable) else { return .executable }
    if case .appOwned(let root) = request.destination {
      guard observation.executable.path.hasPrefix(root.path + "/") else { return .destination }
    }
    return nil
  }
  private nonisolated static func waiting(_ id: String, _ reason: Waiting) -> Status {
    Status(toolId: id, state: .waiting, reason: reason, retryable: reason != .notOnThisDevice && reason != .syncOff)
  }
  private nonisolated static func text(_ value: String) -> Bool {
    !value.isEmpty && !value.contains(where: { $0.isNewline || $0 == "\0" })
  }
  private nonisolated static func leaf(_ value: String) -> Bool {
    text(value) && value != "." && value != ".." && !value.hasPrefix("-") && !value.contains("/") && !value.contains("\\")
  }
  private nonisolated static func hash(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private nonisolated static func absolute(_ value: URL) -> Bool {
    value.isFileURL && value.path.hasPrefix("/") && value.path != "/" && !value.path.contains("\0")
      && value.standardizedFileURL.path == value.path
  }
  public nonisolated static func validate(_ manifest: Manifest) throws {
    guard leaf(manifest.toolId), text(manifest.package),
          !manifest.executableNames.isEmpty, manifest.executableNames.allSatisfy(leaf),
          Set(manifest.executableNames).count == manifest.executableNames.count,
          manifest.platformPackages.allSatisfy({ text($0.key) && text($0.value) }),
          manifest.version.map({ text($0) && $0 != "*" && $0 != "latest" }) ?? true,
          manifest.verification.sha256.map(hash) ?? true else { throw Failure.invalidManifest }
  }
}
