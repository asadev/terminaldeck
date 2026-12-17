import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// L2g binds the existing owners here after the enabled account engine has opened.
/// An absent binding is inert, never a successful empty inventory or a process-local account lease.
@MainActor
enum NativeArrivalW6BackgroundBindings {
  static var owners: (@MainActor @Sendable (NativeArrivalWaveContext,
    BackendArrivalW6Background.Fence) async throws -> BackendArrivalW6Background.Owners)?
}

@objc(TDArrivalW6BackgroundFactory)
@MainActor
final class NativeArrivalW6BackgroundFactory: NSObject, NativeArrivalBackgroundFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    try await context.shared.check()
    guard context.owners != nil else { return .init(id: "w6") }
    guard let bind = NativeArrivalW6BackgroundBindings.owners else { return .init(id: "w6") }
    guard let registry = context.recordOwners?.registry else { throw ArrivalFailure.unavailable }
    let local = CloudArrivalWriteLifetime()
    let shared = context.shared
    let fence = BackendArrivalW6Background.Fence(account: shared.lifetime, local: local,
      current: { try await shared.check() })
    let owners: BackendArrivalW6Background.Owners
    do {
      owners = try await bind(context, fence)
    } catch {
      local.invalidate()
      throw error
    }
    do { try await fence.check() }
    catch {
      local.invalidate()
      await owners.detach()
      throw error
    }
    // The real registry is the sole exhaustive id authority. A damaged list throws; zero stays [].
    let bound = BackendArrivalW6Background.Owners(discovery: owners.discovery, background: owners.background,
      revision: owners.revision, projectIds: {
        try await fence.check()
        let projects = try await registry.cloudLeanProjects()
        try await fence.check()
        return projects.filter { $0.id != PROJProjects.independentID }.map(\.id)
      }, disposition: owners.disposition, apply: owners.apply, manual: owners.manual,
      changes: owners.changes, detach: {
        local.invalidate()
        await owners.detach()
      }, toolRead: owners.toolRead, catalog: owners.catalog)
    return makeBound(bound, active: true, lifetime: shared.lifetime,
      check: { try await fence.check() }, changed: { kind in
        try await fence.check()
        await shared.engine.sourceChanged(kind)
      }, attachment: local)
  }

  static func makeBound(_ owners: BackendArrivalW6Background.Owners?, active: Bool,
    lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
    changed: @escaping @Sendable (String) async throws -> Void,
    attachment: CloudArrivalWriteLifetime? = nil) -> BackendArrivalComposition.Attachment {
    guard active, let owners else { return .init(id: "w6") }
    return BackendArrivalW6Background(owners: owners, lifetime: lifetime, check: check, changed: changed, attachment: attachment).attachment()
  }
}
