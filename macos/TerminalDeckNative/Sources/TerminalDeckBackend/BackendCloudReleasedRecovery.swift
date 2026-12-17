import Foundation
import TerminalDeckNativeCore

/// The released saved-password graph borrows only the existing key-recovery owner.
/// No Arrival engine, catalogue, task links or content delivery is constructed here.
public actor BackendCloudReleasedRecovery {
  private let identity: BackendCloudAccountIdentity
  private let subject: CloudSubject
  private let device: CloudDeviceRegistration
  private let session: CloudAuthSession
  private let transport: CloudArrivalTransport
  private let local: any CloudSecretsLocalKeyPort
  private let refresh: @Sendable () async throws -> ArrivalCapabilityState
  private let approved: @Sendable () async throws -> Bool
  private var owner: BackendArrivalComposition.AccountUnlock?
  private var stopped = false
  private var opening: (UUID, Task<Void, Error>)?

  public init(identity: BackendCloudAccountIdentity, subject: CloudSubject,
    device: CloudDeviceRegistration, session: CloudAuthSession, transport: CloudArrivalTransport,
    local: any CloudSecretsLocalKeyPort,
    refresh: @escaping @Sendable () async throws -> ArrivalCapabilityState,
    approved: @escaping @Sendable () async throws -> Bool) {
    self.identity = identity; self.subject = subject; self.device = device; self.session = session
    self.transport = transport; self.local = local; self.refresh = refresh; self.approved = approved
  }

  public func prepare() async throws {
    guard !stopped else { throw CancellationError() }
    if let opening { return try await opening.1.value }
    let id = UUID(), task = Task { try await self.prepareNow() }
    opening = (id, task)
    defer { if opening?.0 == id { opening = nil } }
    try await task.value
  }
  private func prepareNow() async throws {
    guard !stopped else { throw CancellationError() }
    let state = try await refresh()
    guard !stopped else { throw CancellationError() }
    // A service without recovery leaves the released device handover exactly as it was.
    guard case .available(let capabilities) = state,
      await transport.hasEscrowCapability(), ["account", "devicesOnly"].contains(capabilities.unlock.mode) else { return }
    let recovery: BackendArrivalComposition.AccountUnlock
    if let owner {
      recovery = owner
      try await recovery.acceptCapabilities(capabilities)
    } else {
      recovery = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject,
        device: device, sessionId: try BackendArrivalComposition.sessionId(session),
        capabilities: capabilities, transport: transport, brain: { _ in throw CloudFailure.unavailable },
        local: local, approved: approved, recoveryOnly: true)
      await recovery.bindCapabilityRefresh(refresh)
      owner = recovery
    }
    guard !stopped else { await recovery.stop(); throw CancellationError() }
    if capabilities.unlock.mode == "account" { try await recovery.e3Recovery.prepare() }
  }

  public func setStrictPolicy(_ strict: Bool, legacy: CloudRecoveryPolicyLegacyChange) async throws -> Bool {
    try await prepare()
    guard !stopped else { throw CancellationError() }
    guard let owner, await transport.hasEscrowCapability() else { return try await legacy.apply() }
    return try await BackendArrivalE3PolicyAction.perform(strict, recovery: owner.e3Recovery, legacy: legacy)
  }

  public func stop() async {
    stopped = true
    opening?.1.cancel(); opening = nil
    await owner?.stop()
    owner = nil
  }
}
