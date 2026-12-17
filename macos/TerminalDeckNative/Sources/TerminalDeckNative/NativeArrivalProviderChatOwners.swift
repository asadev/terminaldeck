import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// G18 adds no resolver, store or implicit source activation. In particular, the legacy
/// explicitlyContinue launcher must never be used as a raw-chat restoration supplier.
@MainActor
enum NativeArrivalProviderChatOwners {
  enum Unavailable: Error, Equatable, Sendable {
    case retainedNativePlacementOwner
  }

  static func placement(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority, archive: BackendCloudConversationArchive,
    secrets: BackendArrivalB3SecretAccess) async throws -> BackendArrivalChats.PlacePorts {
    try await admitted(context, authority: authority)
    guard let production = context.owners?.production,
      try await production.arrivalConversationArchive(context) === archive else { throw ArrivalFailure.identityMismatch }
    // G75 exposes the retained archive, but no declared provider at this cut exposes the
    // ordinary native home's synchronous current/prepare/association writer or a G06-backed
    // immutable synchronous pin. A new archive, a global resolver or a plaintext range cache
    // here would silently substitute a different owner. Keep that precise capability absent.
    throw Unavailable.retainedNativePlacementOwner
  }

  /// Constructor for the actual retained graph, not a production stand-in. The graph supplies
  /// native writer callbacks and pins; the adapter below supplies reservation/CAS/readback,
  /// shared original custody and attachment-scoped stop. No default callback claims success.
  static func placement(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority, archive: BackendCloudConversationArchive,
    secrets: BackendArrivalB3SecretAccess,
    native: BackendCloudConversationArrivalPlacement.NativePorts) async throws -> BackendArrivalChats.PlacePorts {
    try await admitted(context, authority: authority)
    guard native.archive === archive, let production = context.owners?.production,
      try await production.arrivalConversationArchive(context) === archive else { throw ArrivalFailure.identityMismatch }
    let content = try await context.shared.engine.arrivalContent()
    // Access, rather than construct, the one engine-owned receive stage. Native receive pins
    // must be backed by this same prepared account graph, with class and epoch intact.
    let stage = try await context.shared.engine.arrivalReceiveStage()
    let files = try await NativeArrivalB1Files.fileAuthority(context)
    let paths = try await NativeArrivalB1Files.paths(context)
    guard let deleteOwner = NativeCloudChats.shared.deleteOwner else { throw BackendArrivalB6Unavailable.rawKeeperTransactions }
    let keeper = try await deleteOwner.arrivalRawKeeper(content: content, lifetime: context.shared.lifetime)
    try await admitted(context, authority: authority)
    let runtime = try BackendCloudConversationArrivalPlacement(authority: authority, paths: paths,
      files: files, content: content, stage: stage, keeper: keeper, native: native)
    do {
      // No new source list or tool registry: the existing W4/g64 owns both. This contributes
      // only the cancellation/drain hook to the SAME engine's attachment lifecycle.
      try await context.shared.engine.attach(.init(id: "provider-chat-placement", stop: { await runtime.stop() }))
      try await context.shared.check()
      return runtime.ports()
    } catch {
      await runtime.stop()
      throw error
    }
  }

  private static func admitted(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority) async throws {
    try admission(enabled: context.shared.capabilities.enabled,
      storageEntitled: context.shared.capabilities.storageEntitled,
      subject: context.shared.subject, deviceId: context.shared.device.deviceId,
      lifetime: context.shared.lifetime, authority: authority, hasOwners: context.owners != nil)
    try await context.shared.check()
    try await authority.check()
  }

  nonisolated static func admission(enabled: Bool, storageEntitled: Bool, subject: String,
    deviceId: String, lifetime: CloudArrivalWriteLifetime,
    authority: BackendArrivalW4AI.Authority, hasOwners: Bool = true) throws {
    guard enabled, storageEntitled, hasOwners else { throw ArrivalFailure.unavailable }
    guard authority.subject == subject, authority.deviceId == deviceId,
      authority.lifetime === lifetime else { throw ArrivalFailure.identityMismatch }
    try authority.checkSynchronous()
  }
}
