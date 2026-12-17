import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The app composition may hand over its existing owners here. This is deliberately a resolver,
/// not a second store constructor: every returned port is bound to the supplied account lifetime.
/// The frozen owner seam does not yet export loose/signing writer and revision capabilities.
@MainActor
enum NativeArrivalW3KeysOwners {
  typealias Resolve = @MainActor @Sendable (NativeArrivalWaveContext) async throws -> BackendArrivalW3Keys.Bindings?
  static var resolve: Resolve?
}

@objc(TDArrivalW3KeysFactory)
@MainActor
final class NativeArrivalW3KeysFactory: NSObject, NativeArrivalKeysFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    return try await make(enabled: shared.capabilities.enabled,
      entitled: shared.capabilities.storageEntitled,
      ownersAvailable: context.owners != nil && context.secretOwners != nil,
      resolve: {
        guard let resolve = NativeArrivalW3KeysOwners.resolve else { return nil }
        return try await resolve(context)
      }, lifetime: shared.lifetime, check: { try await shared.check() }, unlock: {
        try await shared.check()
        // Refresh only on actual capture/placement work. C retains the authenticated policy,
        // recovery facts and historical roots and performs the single existing release/ack path.
        guard case .available(let capabilities) = try await shared.transport.capabilities(),
          capabilities.enabled, capabilities.storageEntitled else { throw ArrivalFailure.featureDisabled }
        try await shared.check()
        try await shared.engine.unlock.acceptCapabilities(capabilities)
        _ = try await shared.engine.unlock.rootKey(storageClass: .secrets, keyEpoch: capabilities.unlock.epoch)
        try await shared.check()
        return capabilities.unlock.epoch
      }, changed: { await shared.engine.sourceChanged("keys") })
  }

  /// Factored gate lets synthetic tests prove off-service/no-owner construction without an
  /// account, protected store, service, provider configuration or native security invocation.
  static func make(enabled: Bool, entitled: Bool, ownersAvailable: Bool,
    resolve: @MainActor @Sendable () async throws -> BackendArrivalW3Keys.Bindings?,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
    unlock: @escaping @Sendable () async throws -> Int,
    changed: @escaping @Sendable () async -> Void) async throws -> BackendArrivalComposition.Attachment {
    guard enabled, entitled, ownersAvailable else { return .init(id: "w3") }
    try await check()
    try lifetime.check()
    guard let bindings = try await resolve() else { return .init(id: "w3") }
    do {
      try await check()
      try lifetime.check()
    } catch {
      await bindings.detach()
      throw error
    }
    let session = BackendArrivalW3Keys.Session(bindings: bindings, lifetime: lifetime,
      check: check, unlock: unlock, changed: changed)
    return await session.attachment()
  }
}
