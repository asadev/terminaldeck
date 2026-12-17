import Foundation
import TerminalDeckNativeCore

/// Device-only progress from the existing provider/profile owners. No auth file, refresh token,
/// key, account name or provider output enters these values or the ordinary Cloud inventory.
public actor BackendArrivalProgramSignIns {
  public struct Requirement: Hashable, Codable, Sendable {
    public let provider: String
    public let profileId: String
    public init(provider: String, profileId: String = "default") {
      self.provider = provider; self.profileId = profileId
    }
  }
  public enum Inspection: Equatable, Sendable {
    case signedIn, notRequired
    /// Only the LOCAL provider adapter can return this, after determining that its rotating
    /// subscription credential cannot be copied safely. A manifest's presence is not this evidence.
    case deviceBoundRotatingSignIn
    /// Static/API/GitHub credentials keep using the existing keys/credential merge automatically.
    /// Missing/locked credentials wait for that owner; they never manufacture a sign-in button.
    case safeCredentialsWaiting
    case unavailable
  }
  public enum Waiting: String, Codable, Sendable {
    case unchecked, providerSignIn, safeCredentials, unavailable, opening, approval, cancelled
  }
  public struct Status: Equatable, Sendable {
    public let requirement: Requirement
    public let ready: Bool
    public let waiting: Waiting?
  }
  /// The §3 ai-signins row is strictly a local projection, not transferred source state.
  public struct Row: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case signedIn, needsSignIn }
    public let provider: String
    public let profileId: String
    public let state: State
    public let deviceId: String
  }
  public struct Snapshot: Equatable, Sendable {
    public let generation: String?
    public let inventoryKnown: Bool
    public let statuses: [Status]
    /// Only pending provider-owned sign-ins belong on the existing arrival page. Successful rows
    /// disappear; repeated refreshes do not append duplicates or start another provider flow.
    public let rows: [Row]
    public var ready: Bool { generation != nil && inventoryKnown && statuses.allSatisfy(\.ready) }
  }
  public enum Failure: Error, Equatable, Sendable { case invalidRequirement, unknownProvider, busy, notReady }
  public struct Ports: Sendable {
    public let inspect: @Sendable (Requirement) async throws -> Inspection
    /// Bind the same existing permission gate as the person-facing action. The MCP owner supplies
    /// the caller context; no boolean from a tool request is treated as the person's press.
    public let authorize: @Sendable (Requirement, NativeRPCContext?) async throws -> Bool
    /// Open ONLY the provider's own sign-in. Do not send input, start a session/turn, or enrol a key.
    public let openProviderSignIn: @Sendable (Requirement) async throws -> Void
    public let openProviderSignInWithContext: (@Sendable (Requirement, NativeRPCContext?) async throws -> Void)?
    public let inspectWithContext: (@Sendable (Requirement, NativeRPCContext?) async throws -> Inspection)?
    public let changed: @Sendable (Snapshot) async -> Void
    public init(inspect: @escaping @Sendable (Requirement) async throws -> Inspection,
                authorize: @escaping @Sendable (Requirement, NativeRPCContext?) async throws -> Bool,
                openProviderSignIn: @escaping @Sendable (Requirement) async throws -> Void,
                changed: @escaping @Sendable (Snapshot) async -> Void) {
      self.init(inspect: inspect, authorize: authorize, openProviderSignIn: openProviderSignIn,
        changed: changed, openProviderSignInWithContext: nil, inspectWithContext: nil)
    }
    public init(inspect: @escaping @Sendable (Requirement) async throws -> Inspection,
                authorize: @escaping @Sendable (Requirement, NativeRPCContext?) async throws -> Bool,
                openProviderSignIn: @escaping @Sendable (Requirement) async throws -> Void,
                changed: @escaping @Sendable (Snapshot) async -> Void,
                openProviderSignInWithContext: (@Sendable (Requirement, NativeRPCContext?) async throws -> Void)?,
                inspectWithContext: (@Sendable (Requirement, NativeRPCContext?) async throws -> Inspection)? = nil) {
      self.inspect = inspect; self.authorize = authorize
      self.openProviderSignIn = openProviderSignIn; self.changed = changed
      self.openProviderSignInWithContext = openProviderSignInWithContext
      self.inspectWithContext = inspectWithContext
    }
  }
  private let deviceId: String
  private let ports: Ports
  private var generation: String?
  private var requirements: Set<Requirement>?
  private var inspections: [Requirement: Inspection] = [:]
  private var waiting: [Requirement: Waiting] = [:]
  private var inFlight: Set<Requirement> = []

  public init(deviceId: String, ports: Ports) throws {
    guard Self.text(deviceId) else { throw Failure.invalidRequirement }
    self.deviceId = deviceId; self.ports = ports
  }
  public func begin(generation: String, requirements: [Requirement]?) throws {
    guard inFlight.isEmpty else { throw Failure.busy }
    guard Self.text(generation), requirements?.allSatisfy({ Self.text($0.provider) && Self.text($0.profileId) }) ?? true else {
      throw Failure.invalidRequirement
    }
    self.generation = generation; self.requirements = requirements.map(Set.init)
    inspections = [:]; waiting = [:]
  }
  public func status() -> Snapshot {
    let ordered = (requirements ?? []).sorted { a, b in
      a.provider == b.provider ? a.profileId < b.profileId : a.provider < b.provider
    }
    let statuses = ordered.map { requirement in
      let reason = waiting[requirement] ?? Self.reason(inspections[requirement])
      return Status(requirement: requirement, ready: reason == nil, waiting: reason)
    }
    let rows = ordered.filter { inspections[$0] == .deviceBoundRotatingSignIn }.map {
      Row(provider: $0.provider, profileId: $0.profileId, state: .needsSignIn, deviceId: deviceId)
    }
    return Snapshot(generation: generation, inventoryKnown: requirements != nil, statuses: statuses, rows: rows)
  }
  /// Called on restored safe credentials, a provider auth event, installer completion or explicit retry.
  /// Inspecting status never opens sign-in, copies auth.json or starts an AI turn.
  @discardableResult public func refresh(_ requirement: Requirement) async throws -> Status {
    try await refresh(requirement, context: nil)
  }
  @discardableResult public func refresh(_ requirement: Requirement, context: NativeRPCContext?) async throws -> Status {
    try require(requirement)
    guard inFlight.insert(requirement).inserted else { return current(requirement) }
    defer { inFlight.remove(requirement) }
    do {
      try Task.checkCancellation()
      inspections[requirement] = try await inspect(requirement, context: context)
      try Task.checkCancellation()
      waiting[requirement] = nil
    } catch {
      inspections[requirement] = nil
      waiting[requirement] = error is CancellationError ? .cancelled : .unavailable
      await ports.changed(status())
      if error is CancellationError { throw error }
      return current(requirement)
    }
    await ports.changed(status())
    return current(requirement)
  }
  /// The single pressed action, shared by the existing Cloud page and its provider_sign_in tool.
  /// A safe-credential wait is never converted into a subscription sign-in by this action.
  @discardableResult public func signIn(_ requirement: Requirement, context: NativeRPCContext? = nil) async throws -> Status {
    try require(requirement)
    guard inFlight.insert(requirement).inserted else { return current(requirement) }
    defer { inFlight.remove(requirement) }
    do {
      try Task.checkCancellation()
      let before = try await inspect(requirement, context: context)
      try Task.checkCancellation()
      inspections[requirement] = before; waiting[requirement] = nil
      guard before == .deviceBoundRotatingSignIn else {
        await ports.changed(status()); return current(requirement)
      }
      waiting[requirement] = .opening
      await ports.changed(status())
      guard try await ports.authorize(requirement, context) else {
        waiting[requirement] = .approval
        await ports.changed(status()); return current(requirement)
      }
      try Task.checkCancellation()
      // Approval may have waited while the provider or safe-key owner completed sign-in elsewhere.
      let authorized = try await inspect(requirement, context: context)
      try Task.checkCancellation()
      inspections[requirement] = authorized
      if authorized == .deviceBoundRotatingSignIn {
        if let open = ports.openProviderSignInWithContext { try await open(requirement, context) }
        else { try await ports.openProviderSignIn(requirement) }
        try Task.checkCancellation()
        inspections[requirement] = try await inspect(requirement, context: context)
        try Task.checkCancellation()
      }
      waiting[requirement] = nil
    } catch {
      inspections[requirement] = nil
      waiting[requirement] = error is CancellationError ? .cancelled : .unavailable
      await ports.changed(status())
      if error is CancellationError { throw error }
      return current(requirement)
    }
    await ports.changed(status())
    return current(requirement)
  }
  public func beforeFirstLocalSession(provider: String, profileId: String = "default") throws {
    let requirement = Requirement(provider: provider, profileId: profileId)
    try require(requirement)
    guard current(requirement).ready, !inFlight.contains(requirement) else { throw Failure.notReady }
  }
  private func inspect(_ requirement: Requirement, context: NativeRPCContext?) async throws -> Inspection {
    if let inspect = ports.inspectWithContext { return try await inspect(requirement, context) }
    return try await ports.inspect(requirement)
  }
  private func require(_ requirement: Requirement) throws {
    guard requirements?.contains(requirement) == true else { throw Failure.unknownProvider }
  }
  private func current(_ requirement: Requirement) -> Status {
    let reason = waiting[requirement] ?? Self.reason(inspections[requirement])
    return Status(requirement: requirement, ready: reason == nil, waiting: reason)
  }
  private nonisolated static func text(_ value: String) -> Bool {
    !value.isEmpty && !value.contains(where: { $0.isNewline || $0 == "\0" })
  }
  private nonisolated static func reason(_ value: Inspection?) -> Waiting? {
    switch value {
    case .signedIn, .notRequired: return nil
    case .deviceBoundRotatingSignIn: return .providerSignIn
    case .safeCredentialsWaiting: return .safeCredentials
    case .unavailable: return .unavailable
    case nil: return .unchecked
    }
  }
}
