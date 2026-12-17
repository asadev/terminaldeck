import Foundation
import TerminalDeckNativeCore

/// An optional capability of the existing profile/credential owner, never an
/// assertion in a travelled manifest or a boolean supplied by a tool caller.
/// The native status probes do not currently implement this capability.
public protocol BackendArrivalProviderCredentialOwning: Sendable {
  /// Resolve only the selected profile, checking this SAME serving capability
  /// at the actual owner's read, before loading any profile/credential data.
  func arrivalProfile(_ requirement: BackendArrivalProgramSignIns.Requirement,
    scope: BackendArrivalB10Scope) async throws -> BackendAccountProfile?

  /// A scoped read returns current status plus evidence for this profile only,
  /// under the original grant; it cannot first enumerate the whole vault.
  func arrivalCredential(profile: BackendAccountProfile,
    rpc: NativeRPCContext, scope: BackendArrivalB10Scope?) async throws -> BackendArrivalProviderEvidence.Credential

  /// The real owner holds its profile/credential reservation, compares the
  /// expected profile and original credential receipt, then calls operation.
  /// No lock may survive an await. An absent reservation must throw unavailable.
  func withArrivalSignIn<T>(profile: BackendAccountProfile,
    credential: BackendArrivalProviderEvidence.Credential,
    operation: () throws -> T) throws -> T
}

public enum BackendArrivalProviderEvidence {
  public enum Failure: Error, Equatable, Sendable {
    case providerEvidenceUnavailable, profileReservationUnavailable
    case invalidEntry, profileUnavailable, credentialChanged, callerChanged
    case unsupportedAction, ownLoginConfirmationRequired
  }

  public struct Credential: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case portable, machineBoundRotating, notRequired, unavailable }
    public enum State: String, Equatable, Sendable { case signedIn = "signed-in", signedOut = "signed-out", unknown }
    public let provider: String
    public let profileId: String
    /// An original revision/receipt issued and checked by the credential owner.
    /// It is never a token, a filename, a timestamp, or a Cloud entry assertion.
    public let revision: String
    public let kind: Kind
    /// Current provider status from the same selected owner. Scoped callers
    /// must not reach the legacy whole-vault summaries in read(profile).
    public let state: State

    // Only backend credential owners construct evidence. Native consumers and
    // RPC callers can consume it, but cannot mint a provider capability.
    init(provider: String, profileId: String, revision: String, kind: Kind, state: State = .unknown) {
      self.provider = provider
      self.profileId = profileId
      self.revision = revision
      self.kind = kind
      self.state = state
    }

    func validate(for profile: BackendAccountProfile) throws {
      guard provider == profile.provider, profileId == profile.id else {
        throw Failure.credentialChanged
      }
      if kind == .unavailable { return }
      guard !revision.isEmpty, !revision.contains(where: { $0.isNewline || $0 == "\0" }) else { throw Failure.credentialChanged }
    }
  }

  /// Requirements are checks for the selected profiles, not credential
  /// exceptions. Only inspect's machineBoundRotating answer can create the
  /// existing ProgramSignIns needsSignIn row. Unknown evidence stays waiting.
  public static func requirements(owner: BackendAppAccountSignInService,
    entries: [ArrivalEntry], rpc: NativeRPCContext) async throws -> [BackendArrivalProgramSignIns.Requirement] {
    try await withRPC(rpc) { try await owner.arrivalRequirements(entries: entries, rpc: rpc) }
  }

  public static func observation(owner: BackendAppAccountSignInService,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalW4AI.Observation {
    try lifetime.check()
    let observation = try await owner.arrivalObservation(lifetime: lifetime)
    do {
      try lifetime.check()
      return observation
    } catch {
      await observation.cancel()
      throw error
    }
  }

  /// Native assembly supplies the SAME serving scope used by the existing
  /// W9 call. Resolving it cannot create a caller, a session, or a wider grant.
  /// No new tool or approval door is introduced here.
  public static func ports(owner: BackendAppAccountSignInService,
    authority: BackendArrivalW4AI.Authority, readScope: BackendArrivalB10Scope,
    callerScope: @escaping @Sendable (NativeRPCContext) async throws -> BackendArrivalB10Scope,
    changed: @escaping @Sendable (BackendArrivalProgramSignIns.Snapshot) async -> Void) -> BackendArrivalProgramSignIns.Ports {
    let resolve: @Sendable (BackendArrivalProgramSignIns.Requirement, NativeRPCContext?) async throws -> BackendArrivalB10Scope = { requirement, rpc in
      try await authority.check()
      let scope: BackendArrivalB10Scope
      if let rpc {
        scope = try await callerScope(rpc)
        try sameRPC(scope.rpc, rpc)
      } else { scope = readScope }
      try requireScope(scope, requirement: requirement, subject: authority.subject)
      try scope.withCurrentGrant {}
      try await authority.check()
      return scope
    }
    let inspect: @Sendable (BackendArrivalProgramSignIns.Requirement, NativeRPCContext?) async throws -> BackendArrivalProgramSignIns.Inspection = { requirement, rpc in
      let scope = try await resolve(requirement, rpc)
      let result = try await Self.$readScope.withValue(scope) {
        try await withRPC(scope.rpc) { try await owner.arrivalInspection(requirement, rpc: scope.rpc) }
      }
      try scope.withCurrentGrant {}
      try await authority.check()
      return result
    }
    return .init(inspect: { try await inspect($0, nil) }, authorize: { requirement, rpc in
      guard let rpc else { return false }
      let scope = try await resolve(requirement, rpc)
      let authorized = try await Self.$readScope.withValue(scope) {
        try await withRPC(scope.rpc) { try await owner.arrivalAuthorize(requirement, rpc: scope.rpc) }
      }
      try scope.withCurrentGrant {}
      try await authority.check()
      return authorized
    }, openProviderSignIn: { _ in
      throw Failure.callerChanged
    }, changed: { snapshot in
      do {
        try await authority.check()
        try readScope.withCurrentGrant {}
        await changed(snapshot)
      } catch { return }
    }, openProviderSignInWithContext: { requirement, rpc in
      guard let rpc else { throw Failure.callerChanged }
      let scope = try await resolve(requirement, rpc)
      try await Self.$readScope.withValue(scope) {
        try await withRPC(rpc) { try await owner.arrivalOpen(requirement, rpc: rpc, authority: authority, scope: scope) }
      }
    }, inspectWithContext: inspect)
  }

  private static func withRPC<T: Sendable>(_ rpc: NativeRPCContext,
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    #if TD_HOST_ACCOUNT_BRIDGE
    return try await BackendHOSTProfileScope.withContext(rpc, operation: operation)
    #else
    return try await operation()
    #endif
  }

  static func sameRPC(_ left: NativeRPCContext, _ right: NativeRPCContext) throws {
    guard left.caller == right.caller, left.ownerID == right.ownerID,
      left.requestID == right.requestID, left.origin == right.origin,
      left.capabilities == right.capabilities else { throw Failure.callerChanged }
  }

  static func requireScope(_ scope: BackendArrivalB10Scope,
    requirement: BackendArrivalProgramSignIns.Requirement, subject: String) throws {
    guard scope.subject == subject,
      scope.providers?.contains(requirement.provider) ?? true else {
      throw NativeRPCError(code: "not-granted", message: "This caller cannot access that provider login.")
    }
  }

  static func candidates(_ entries: [ArrivalEntry]) throws -> [BackendArrivalProgramSignIns.Requirement] {
    struct Identity: Hashable { let kind: String; let record: String }
    var result = Set<BackendArrivalProgramSignIns.Requirement>()
    var originals: [Identity: ArrivalEntry] = [:]
    for entry in entries {
      // Refuse before opening any payload, profile, history, or credential.
      guard entry.removed == nil else { throw Failure.invalidEntry }
      try entry.validate()
      let identity = Identity(kind: entry.kind, record: entry.recordId)
      if let prior = originals[identity], prior != entry { throw Failure.invalidEntry }
      originals[identity] = entry
      switch entry.kind {
      case "ai-settings":
        let record: BackendArrivalAISettings.Record
        do {
          record = try CloudWire.decode(BackendArrivalAISettings.Record.self,
            from: CloudWire.canonical(entry.payload), maximumBytes: CloudArrivalWire.maximumManifestBytes)
          try BackendArrivalAISettings.validate(record)
        } catch { throw Failure.invalidEntry }
        guard record.recordId == entry.recordId else { throw Failure.invalidEntry }
        // Project/shared rules do not choose a provider account.
        if record.scope != .project, record.provider != "agents" {
          try add(provider: record.provider, profileId: record.profileId, to: &result)
        }
      case "chats":
        let record = try BackendArrivalChats.decode(entry)
        for profile in record.profileIds {
          try add(provider: record.provider.rawValue, profileId: profile, to: &result)
        }
      default:
        // A program manifest, static key, MCP/server/GitHub credential or app
        // chat never asserts that a provider login is required.
        break
      }
    }
    return result.sorted { ($0.provider, $0.profileId) < ($1.provider, $1.profileId) }
  }

  private static func add(provider: String, profileId: String,
    to result: inout Set<BackendArrivalProgramSignIns.Requirement>) throws {
    guard ["claude", "codex", "gemini"].contains(provider), !profileId.isEmpty,
      !profileId.contains(where: { $0.isNewline || $0 == "\0" }) else { throw Failure.invalidEntry }
    result.insert(.init(provider: provider, profileId: profileId))
  }

  struct Action: Sendable {
    let authority: BackendArrivalW4AI.Authority
    let scope: BackendArrivalB10Scope
    let rpc: NativeRPCContext
    let profile: BackendAccountProfile
    let credential: Credential
    let owner: any BackendArrivalProviderCredentialOwning

    func commit<T>(profile: BackendAccountProfile, rpc: NativeRPCContext,
      authorize: @Sendable (NativeRPCContext) throws -> Void,
      operation: () throws -> T) throws -> T {
      try sameRPC(self.rpc, rpc)
      guard self.profile == profile else { throw Failure.credentialChanged }
      try credential.validate(for: profile)
      guard credential.kind == .machineBoundRotating, credential.state == .signedOut else { throw Failure.credentialChanged }
      try requireScope(scope, requirement: .init(provider: profile.provider, profileId: profile.id), subject: authority.subject)
      try authority.checkSynchronous()
      return try scope.withCurrentGrant {
        try authority.withMutation {
          do {
            return try owner.withArrivalSignIn(profile: profile, credential: credential) {
              try authorize(rpc)
              return try operation()
            }
          } catch is CancellationError { throw CancellationError() }
          catch let failure as Failure { throw failure }
          catch { throw Failure.profileReservationUnavailable }
        }
      }
    }
  }

  @TaskLocal static var action: Action?
  @TaskLocal static var readScope: BackendArrivalB10Scope?

  /// A coalesced change hint with no forwarding task. Cancellation discards a
  /// queued hint as well as waking an outstanding next(), so detach drains the
  /// subscription instead of leaving AsyncStream's finished buffer readable.
  final class Subscription: @unchecked Sendable {
    private let lock = NSLock()
    private let lifetime: CloudArrivalWriteLifetime
    private var pending = false
    private var closed = false
    private var waiter: CheckedContinuation<BackendArrivalW4AI.Event?, Never>?

    init(lifetime: CloudArrivalWriteLifetime) { self.lifetime = lifetime }

    var events: AsyncStream<BackendArrivalW4AI.Event> {
      AsyncStream(unfolding: { await self.next() }, onCancel: { self.finish() })
    }

    func emit() throws {
      let next = try lifetime.withMutation {
        try lock.withLock { () throws -> CheckedContinuation<BackendArrivalW4AI.Event?, Never>? in
          guard !closed else { throw CancellationError() }
          if let next = waiter { waiter = nil; return next }
          pending = true
          return nil
        }
      }
      next?.resume(returning: .providerChanged)
    }

    func finish() {
      let next = lock.withLock {
        closed = true
        pending = false
        defer { waiter = nil }
        return waiter
      }
      next?.resume(returning: nil)
    }

    private func next() async -> BackendArrivalW4AI.Event? {
      let event: BackendArrivalW4AI.Event? = await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          do {
            try lifetime.withMutation {
              lock.withLock {
                if closed || Task.isCancelled { continuation.resume(returning: nil) }
                else if pending { pending = false; continuation.resume(returning: .providerChanged) }
                else if waiter == nil { waiter = continuation }
                else { continuation.resume(returning: nil) }
              }
            }
          } catch { continuation.resume(returning: nil) }
        }
      } onCancel: { self.finish() }
      do {
        return try lifetime.withMutation { lock.withLock { closed ? nil : event } }
      } catch { return nil }
    }
  }
}

/// Enter the existing flow actor BEFORE acquiring any synchronous authority.
/// begin() starts the child synchronously, so the real launch and registration
/// occur inside the same account, attachment, caller and profile reservation.
func backendArrivalBeginSignIn(flows: isolated BackendAccountSignInFlows,
  action: BackendArrivalProviderEvidence.Action?, profile: BackendAccountProfile,
  provider: String, runnable: String, arguments: [String], environment: [String: String], cwd: String,
  rpc: NativeRPCContext, authorize: @Sendable (NativeRPCContext) throws -> Void,
  begin: @escaping BackendAppAccountSignInService.BeginFlow) throws -> BackendAccountSignInFlow {
  let operation = { try begin(flows, profile, provider, runnable, arguments, environment, cwd) }
  if let action { return try action.commit(profile: profile, rpc: rpc, authorize: authorize, operation: operation) }
  return try operation()
}
