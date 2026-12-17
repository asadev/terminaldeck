import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeArrivalB4Signing {
  struct Owners: Sendable {
    let signing: BackendArrivalW3Keys.SigningOwner
    let provisioning: BackendArrivalW3Keys.ProvisioningOwner
    let manual: BackendArrivalComposition.ManualAccess
  }

  static func make(_ context: NativeArrivalWaveContext,
    secrets: BackendArrivalB3SecretAccess) async throws -> Owners {
    let shared = context.shared
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled,
      let owners = context.owners, context.secretOwners != nil else { throw ArrivalFailure.unavailable }
    try await shared.check()
    let paths = try await NativeArrivalB1Files.paths(context)
    let files = try await NativeArrivalB1Files.fileAuthority(context)
    let appName = owners.production.configuration.appName
    // This is a protected-item namespace, never a logical record identity. It survives a
    // fresh authentication registration while keeping another user-data directory separate.
    let localScope = shared.subject + ":" + NativeCloudAccountHash.hash(context.dataRoot.path)
    let lifetime = shared.lifetime
    let dataRoot = context.dataRoot
    let roots = RootOwner()
    let writer: BackendArrivalB4SigningCustody.Writer = { entry, destination, operation in
      if let lease = BackendArrivalB4SigningCustody.currentDeleteLease {
        guard lease.account === lifetime else { throw CancellationError() }
        try files.withCapture(sourceId: "arrival-native-signing") {
          try lease.withMutation {
            try finalMutationUnderAccount(lifetime, operation: operation)
          }
        }
        return
      }
      if let entry, let destination {
        _ = try files.withPlacement(entry: entry, destination: destination, lifetime: lifetime) {
          try finalMutationUnderAccount(lifetime, operation: operation)
          return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
        }
      } else {
        try files.withCapture(sourceId: "arrival-native-signing") {
          try finalMutationUnderAccount(lifetime, operation: operation)
        }
      }
    }
    let custody = BackendArrivalB4SigningCustody(environment: .init(
      device: shared.device.deviceId, deviceName: shared.device.label, paths: paths,
      pointer: .protectedItem(appName: appName, account: localScope),
      seal: { try await secrets.seal($0) }, open: { try await secrets.open($0) },
      check: { try await shared.check() },
      enabled: { NativeCloudSyncChoices.isOn(.secrets, dataRoot: dataRoot) }, writer: writer,
      configuredRoots: {
        throw BackendNativeSigningOwner.Failure.unavailable(.configuredRoots)
      }, serviceTime: {
        // NativeProjectSecretFiles' existing clock is authenticated service time. Missing clock
        // is unavailable, never action time or the local wall clock for retention.
        try await shared.check()
        guard let identity = await NativeProjectSecretFiles.deleteIdentity(), identity.at > 0,
          identity.mac.lowercased() == shared.device.deviceId.lowercased() else { throw ArrivalFailure.unavailable }
        try await shared.check()
        return identity.at
      }, changed: { await shared.engine.sourceChanged("keys") }))
    let owner = try BackendNativeSigningOwner(paths: paths, custody: custody,
      access: .init(seal: { try await secrets.seal($0) }, open: { try await secrets.open($0) },
        check: { try await shared.check() }, capture: { operation in
          try files.withCapture(sourceId: "arrival-native-signing", operation: operation)
        }))
    try custody.bindNativeOwner(owner)
    try roots.bind(owner)
    try await shared.check()
    return recovering(signing: await owner.signingPorts(), provisioning: await owner.provisioningPorts(),
      manual: try await owner.manualAccess(), recover: {
        try await shared.check()
        try await owner.arrivalRecoverWrites()
        try await shared.check()
      })
  }

  /// A weak link to the SAME native actor, installed before any callback can run. The
  /// returned ports retain it; the root callback must not form owner -> custody -> owner.
  final class RootOwner: @unchecked Sendable {
    private let lock = NSLock()
    private weak var owner: BackendNativeSigningOwner?
    func bind(_ owner: BackendNativeSigningOwner) throws {
      try lock.withLock {
        guard self.owner == nil else { throw BackendNativeSigningOwner.Failure.changed }
        self.owner = owner
      }
    }
    func current() throws -> BackendNativeSigningOwner {
      try lock.withLock {
        guard let owner else { throw BackendNativeSigningOwner.Failure.unavailable(.configuredRoots) }
        return owner
      }
    }
  }

  /// Recovery belongs to g40/g41's existing prepared/placed journal. Construction remains
  /// inert; discovery, actual placement and person reads settle that journal before use.
  nonisolated static func recovering(signing: BackendArrivalW3Keys.SigningOwner,
    provisioning: BackendArrivalW3Keys.ProvisioningOwner, manual: BackendArrivalComposition.ManualAccess,
    recover: @escaping @Sendable () async throws -> Void) -> Owners {
    let capture = signing.capture
    let place = signing.place
    let profiles = provisioning.capture
    let profilePlace = provisioning.place
    return .init(signing: .init(capture: .init(discover: {
      try await recover()
      return try await capture.discover()
    }, disposition: capture.disposition, export: capture.export, seal: capture.seal,
      identity: capture.identity, captured: { try await capture.captured?($0) }),
      place: .init(paths: place.paths, isMac: place.isMac, disposition: place.disposition,
        retain: place.retain, withWriter: { operation in
          try await recover()
          return try await place.withWriter(operation)
        }, exists: place.exists, managedPassword: place.managedPassword,
        createIsolated: place.createIsolated, open: place.open, materializePassword: place.materializePassword,
        secure: place.secure, stage: place.stage, discard: place.discard, security: place.security)),
      provisioning: .init(capture: .init(discover: {
        try await recover()
        return try await profiles.discover()
      }, keys: profiles.keys, captured: { try await profiles.captured?($0) }),
        place: .init(paths: profilePlace.paths, isMac: profilePlace.isMac,
          disposition: profilePlace.disposition, withWriter: { operation in
            try await recover()
            return try await profilePlace.withWriter(operation)
          }, retain: profilePlace.retain, open: profilePlace.open, commit: profilePlace.commit)),
      manual: .init(owners: manual.owners, contents: {
        try await recover()
        return try await manual.contents()
      }, open: { id, version in
        try await recover()
        return try await manual.open(id, version)
      }, useVersion: { item, version in
        try await recover()
        try await manual.useVersion(item, version)
      }))
  }

  /// B1 records the account lock acquired by its actual file writer. Reuse that acquisition
  /// and let S15 add the key attachment/final owner checks, preserving its transitive fences.
  /// This also acquires the account if called directly, rather than trusting a TaskLocal tag.
  nonisolated static func finalMutationUnderAccount(_ account: CloudArrivalWriteLifetime,
    operation: () throws -> Void) throws {
    try Task.checkCancellation()
    if let scope = BackendArrivalW3Keys.mutationAuthority {
      guard scope.account === account, scope.attachment !== account else { throw CancellationError() }
    }
    if let current = CloudArrivalWriteLifetime.current, current !== account { throw CancellationError() }
    try BackendArrivalB1FileAuthority.withMutation(account: account) {
      try CloudArrivalWriteLifetime.$current.withValue(nil) {
        try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
      }
    }
  }
}
