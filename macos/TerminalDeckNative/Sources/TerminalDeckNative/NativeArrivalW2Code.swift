import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The existing owner graph fills this once during assembly. It is deliberately optional:
/// loading the runtime class or discovering an off service never opens a store or starts Git.
@MainActor
enum NativeArrivalW2CodeBindings {
  typealias Resolve = @MainActor @Sendable (NativeArrivalWaveContext) async throws -> BackendArrivalW2Code.Owners?
  static var resolve: Resolve?
}

@MainActor
@objc(TDArrivalW2CodeFactory)
final class NativeArrivalW2CodeFactory: NSObject, NativeArrivalCodeFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled,
      context.owners != nil, let resolve = NativeArrivalW2CodeBindings.resolve else { return .init(id: "w2") }
    try await shared.check()
    guard let owners = try await resolve(context) else { return .init(id: "w2") }
    try await shared.check()
    let services = await services(context)
    return BackendArrivalW2Code.make(services: services, owners: owners)
  }

  /// The same resources in plain and ShippedHost. No access to a concrete legacy account,
  /// broker, hook server or host-only session implementation crosses either compile boundary.
  static func services(_ context: NativeArrivalWaveContext) async -> BackendArrivalW2Code.Services {
    let shared = context.shared
    let identity = context.identity
    let journal = await shared.engine.journal
    let sender = await shared.engine.sender
    let parts = await shared.engine.receiveParts
    return .init(enabled: shared.capabilities.enabled && shared.capabilities.storageEntitled,
      account: .init(subject: shared.subject, deviceId: shared.device.deviceId,
        deviceName: shared.device.displayName ?? shared.device.label), directory: shared.directory,
      lifetime: shared.lifetime, check: { try await shared.check() },
      epoch: {
        try await shared.check()
        // A rotation is read through the existing authenticated transport on work, never by a timer.
        guard case .available(let capabilities) = try await shared.transport.capabilities(),
          capabilities.enabled, capabilities.storageEntitled else { throw ArrivalFailure.featureDisabled }
        try await shared.check()
        try await shared.engine.updateCapabilities(capabilities)
        return capabilities.unlock.epoch
      }, root: { epoch in
        try await shared.check()
        let root = try await shared.engine.unlock.rootKey(storageClass: .secrets, keyEpoch: epoch)
        try await shared.check()
        return root
      }, signer: { bytes in
        try await shared.check()
        let signature = try await identity.signDevicePayload(bytes, deviceId: shared.device.deviceId)
        try await shared.check()
        return BackendCloudAccountIdentity.base64(signature)
      }, journal: journal, sender: sender, parts: parts,
      publish: { entries in
        try await shared.check()
        let published = try await shared.engine.publish(entries)
        try await shared.check()
        return .init(generation: published.generation, targetRoot: published.inventory.root)
      }, sourceChanged: { await shared.engine.sourceChanged("code") }, engine: shared.engine)
  }
}
