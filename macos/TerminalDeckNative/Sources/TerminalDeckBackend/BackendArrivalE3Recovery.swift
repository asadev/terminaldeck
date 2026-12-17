import Foundation
import TerminalDeckNativeCore

/// The sign-in binding owns no key material or timer. A retry is driven by the existing
/// account/catalogue lifecycle, and all storage remains in the protected-store owner.
public actor BackendArrivalE3Recovery {
  public typealias Context = @Sendable () async throws -> ArrivalUnlockContext
  public typealias Refresh = @Sendable () async throws -> Void
  public typealias Policy = @Sendable (ArrivalPolicyRequest) async throws -> ArrivalPolicyAnswer
  public typealias Authorize = @Sendable (_ strict: Bool) async throws -> Void

  private let context: Context
  private let refresh: Refresh
  private let local: any CloudSecretsLocalKeyPort
  private let unlock: BackendArrivalUnlock
  private let keys: any CloudDeviceKeyPort
  private let policy: Policy
  private let wrapper: any ArrivalEscrowWrappingPort
  private var busy = false
  private var pending: (context: ArrivalUnlockContext, request: ArrivalPolicyRequest)?

  public init(context: @escaping Context, refresh: @escaping Refresh,
    local: any CloudSecretsLocalKeyPort, unlock: BackendArrivalUnlock,
    keys: any CloudDeviceKeyPort, policy: @escaping Policy,
    wrapper: any ArrivalEscrowWrappingPort = ArrivalRSAEscrowWrapper()) {
    self.context = context; self.refresh = refresh; self.local = local
    self.unlock = unlock; self.keys = keys; self.policy = policy; self.wrapper = wrapper
  }

  /// Existing approved holders remain usable when the separate escrow capability is off.
  /// This read needs no made-up service vault version and gives a fresh device no authority.
  public static func existingRoot(subject: CloudSubject, device: CloudDeviceRegistration,
    capabilities: ArrivalCapabilities, approved: Bool, keyEpoch: Int,
    local: any CloudSecretsLocalKeyPort, current: @Sendable () async throws -> Bool) async throws -> Data? {
    let unlock = capabilities.unlock
    guard capabilities.enabled, capabilities.storageEntitled, approved,
      ["account", "devicesOnly"].contains(unlock.mode), keyEpoch > 0, keyEpoch <= unlock.epoch
    else { return nil }
    guard unlock.mode == "devicesOnly" || unlock.recovery?.recoveryPublicJwk == nil ||
      unlock.wrappingKeyId == nil || unlock.wrappingPublicKeySpki == nil ||
      unlock.serviceSigningKeyId == nil || unlock.serviceSigningPublicJwk == nil else { return nil }
    try Task.checkCancellation()
    guard try await current(), let held = try await local.read() else { return nil }
    guard held.subject == subject, held.deviceId == device.deviceId,
      held.epoch == unlock.epoch, held.acknowledged != false, held.root.count == 32 else { throw CloudFailure.secretsLocked }
    let saved: CloudSecretsLocalKey?
    if keyEpoch == held.epoch { saved = held }
    else { saved = try await local.archived(epoch: keyEpoch) }
    try Task.checkCancellation()
    guard try await current() else { throw ArrivalUnlockFailure.staleContext }
    guard let saved else { return nil }
    guard saved.subject == subject, saved.deviceId == device.deviceId,
      saved.epoch == keyEpoch, saved.acknowledged != false, saved.root.count == 32 else { throw CloudFailure.secretsLocked }
    return saved.root
  }

  private func snapshot() async throws -> ArrivalUnlockContext {
    try Task.checkCancellation()
    let value = try await context()
    try Task.checkCancellation()
    guard value.active, value.enabled else { throw ArrivalFailure.featureDisabled }
    guard value.capabilities.epoch > 0 else { throw ArrivalUnlockFailure.missingRoot }
    guard ["account", "devicesOnly"].contains(value.capabilities.mode) else { throw ArrivalFailure.invalidWire }
    guard let recovery = value.recoveryPublicKey, value.recoveryWords != nil,
      value.recoveryVersion != nil else { throw ArrivalUnlockFailure.missingRecoveryMetadata }
    guard recovery.kty == "OKP", recovery.crv == "Ed25519", recovery.y == nil
    else { throw ArrivalFailure.invalidWire }
    _ = try CloudSecretsCrypto.decode(recovery.x, count: 32)
    if value.capabilities.mode == "account" {
      guard value.capabilities.wrappingKeyId != nil, value.capabilities.wrappingPublicKeySpki != nil,
        value.capabilities.serviceSigningKeyId != nil, value.capabilities.serviceSigningPublicJwk != nil
      else { throw ArrivalUnlockFailure.waitingForEscrow }
    }
    return value
  }

  private func check(_ expected: ArrivalUnlockContext) async throws {
    guard try await snapshot() == expected else { throw ArrivalUnlockFailure.staleContext }
  }

  private func held(_ expected: ArrivalUnlockContext, epoch: Int) async throws -> Data? {
    guard expected.approvedSource else { return nil }
    guard let current = try await local.read() else { return nil }
    try await check(expected)
    guard current.subject == expected.subject, current.deviceId == expected.target.deviceId,
      current.epoch <= expected.capabilities.epoch, current.root.count == 32 else { throw CloudFailure.secretsLocked }
    guard current.epoch == expected.capabilities.epoch, current.acknowledged != false else { return nil }
    let saved: CloudSecretsLocalKey?
    if epoch == current.epoch { saved = current }
    else { saved = try await local.archived(epoch: epoch) }
    try await check(expected)
    guard let saved else { return nil }
    guard saved.subject == expected.subject, saved.deviceId == expected.target.deviceId,
      saved.epoch == epoch, saved.acknowledged != false, saved.root.count == 32 else { throw CloudFailure.secretsLocked }
    return saved.root
  }

  /// A bounded refetch repairs a stale policy or late metadata. A continuing wait is returned
  /// to the existing retry owner; it never becomes a create/reset/recovery-word operation.
  public func prepare() async throws {
    guard !busy else { throw ArrivalFailure.unavailable }
    busy = true
    defer { busy = false }
    for attempt in 0..<2 {
      do {
        let current = try await snapshot()
        if var root = try await held(current, epoch: current.capabilities.epoch) {
          defer { root.resetBytes(in: 0..<root.count) }
          if current.capabilities.mode == "account", !current.capabilities.escrowReady {
            try await unlock.escrow()
            try await refresh()
            let updated = try await snapshot()
            guard Self.sameKey(current, updated), updated.capabilities.mode == "account",
              updated.policyVersion == current.policyVersion, updated.capabilities.escrowReady
            else { throw ArrivalUnlockFailure.staleContext }
          }
          return
        }
        guard current.capabilities.mode == "account" else { throw ArrivalUnlockFailure.waitingForDevice }
        guard current.capabilities.escrowReady else { throw ArrivalUnlockFailure.waitingForEscrow }
        try await unlock.signIn(storageClasses: [.secrets])
        return
      } catch {
        guard attempt == 0, Self.needsRefresh(error) else { throw error }
        try Task.checkCancellation()
        try await refresh()
      }
    }
  }

  public func rootKey(keyEpoch: Int) async throws -> Data {
    let current = try await snapshot()
    guard keyEpoch > 0, keyEpoch <= current.capabilities.epoch else { throw ArrivalUnlockFailure.missingRoot }
    if let root = try await held(current, epoch: keyEpoch) { return root }
    guard !busy else { throw ArrivalFailure.unavailable }
    busy = true
    defer { busy = false }
    // Even an approved source opens the current release before a missing retained root.
    // The existing unlock owner validates the service author, target, AAD, canary and ack.
    guard current.capabilities.mode == "account" else { throw ArrivalUnlockFailure.waitingForDevice }
    do { return try await unlock.rootKey(storageClass: .secrets, keyEpoch: keyEpoch) }
    catch CloudFailure.secretsLocked {
      try await unlock.signIn(storageClasses: [.secrets])
      return try await unlock.rootKey(storageClass: .secrets, keyEpoch: keyEpoch)
    }
  }

  /// The page/tool supplies its existing approval tier here, with no default authorizer.
  /// Strict-route proof is checked by the service against its actual current-epoch spare.
  /// This action never runs from prepare(), so arrival cannot turn strict protection on/off.
  public func setStrictPolicy(_ strict: Bool, authorize: Authorize) async throws -> ArrivalPolicyAnswer {
    guard !busy else { throw ArrivalFailure.unavailable }
    busy = true
    defer { busy = false }
    let authorized = try await snapshot()
    try await authorize(strict)
    try await check(authorized)
    for attempt in 0..<2 {
      let current = try await snapshot()
      guard Self.sameKey(authorized, current), current.approvedSource,
        var root = try await held(current, epoch: current.capabilities.epoch)
      else { throw CloudFailure.secretsLocked }
      defer { root.resetBytes(in: 0..<root.count) }
      let mode = strict ? "devicesOnly" : "account"
      let request: ArrivalPolicyRequest
      if let saved = pending, Self.sameKey(saved.context, current), saved.request.mode == mode,
        saved.request.expectedPolicyVersion == current.policyVersion ||
          (saved.request.expectedPolicyVersion.value < Int64.max &&
           saved.request.expectedPolicyVersion.value + 1 == current.policyVersion.value && current.capabilities.mode == mode) {
        request = saved.request
      } else {
        pending = nil
        if strict {
          let id = UUID().uuidString.lowercased()
          let unsigned = ArrivalPolicyRequest(requestId: id, expectedPolicyVersion: current.policyVersion,
            mode: mode, signature: "")
          let signature = try await CloudArrivalUnlock.signature(unsigned, operation: "policy", sub: current.subject.sub, keys: keys)
          request = .init(requestId: id, expectedPolicyVersion: current.policyVersion, mode: mode, signature: signature)
        } else {
          request = try await CloudArrivalUnlock.accountPolicy(root: root, sub: current.subject.sub,
            policyVersion: current.policyVersion, capabilities: current.capabilities, keys: keys, wrapper: wrapper)
        }
        try await check(current)
        pending = (current, request)
      }
      try await check(current)
      do {
        let answer = try await policy(request)
        try await check(current)
        try ArrivalE3PolicyValidation.answer(answer, request: request)
        try await refresh()
        let updated = try await snapshot()
        guard Self.sameKey(current, updated), updated.policyVersion == answer.policyVersion,
          updated.capabilities.mode == answer.mode, updated.capabilities.escrowReady == answer.escrowReady
        else { throw ArrivalUnlockFailure.staleContext }
        pending = nil
        await unlock.signOut()
        return answer
      } catch {
        if case ArrivalFailure.remote(_, let detail) = error, detail.code == "key_changed" {
          pending = nil
          try await refresh()
          throw ArrivalUnlockFailure.staleContext
        }
        if case ArrivalFailure.remote(_, let detail) = error, detail.code == "policy_changed" {
          pending = nil
          guard attempt == 0 else { throw error }
          try await refresh()
          continue
        }
        throw error
      }
    }
    throw ArrivalUnlockFailure.staleContext
  }

  private static func sameKey(_ a: ArrivalUnlockContext, _ b: ArrivalUnlockContext) -> Bool {
    a.subject == b.subject && a.sessionId == b.sessionId && a.target == b.target &&
      a.capabilities.epoch == b.capabilities.epoch && a.recoveryVersion == b.recoveryVersion &&
      a.recoveryPublicKey == b.recoveryPublicKey && a.recoveryWords == b.recoveryWords
  }

  private static func needsRefresh(_ error: any Error) -> Bool {
    if let failure = error as? ArrivalUnlockFailure {
      return [.missingRoot, .missingRecoveryMetadata, .waitingForEscrow].contains(failure)
    }
    if case ArrivalFailure.remote(_, let detail) = error {
      return ["policy_changed", "key_changed", "escrow_missing"].contains(detail.code)
    }
    return false
  }
}
