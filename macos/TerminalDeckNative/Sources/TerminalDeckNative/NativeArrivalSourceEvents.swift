import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// A tap on the app's existing ordered fanout, not another filesystem watcher or socket reader.
@MainActor
enum NativeArrivalSourceEvents {
  static func attach(_ context: BackendArrivalComposition.AttachmentContext, batch: BackendArrivalSourceBatch) async throws {
    guard let owners = NativeArrivalWave.liveOwners?() else { return }
    let subscription = try await observe(owners.root.registry, current: { try await context.check() },
      changed: { await batch.changed(.init(projectId: nil, kind: $0)) })
    do { try await context.engine.attach(.init(id: "native-source-fanout", stop: { await subscription.cancelAndWait() })) }
    catch { await subscription.cancelAndWait(); throw error }
  }
  static func observe(_ registry: NativeChannelRegistry,
    current: @escaping @Sendable () async throws -> Void,
    changed: @escaping @Sendable (String) async -> Void) async throws -> NativeRPCSubscription {
    try await registry.subscribeAll(ownerID: "arrival-sources:" + UUID().uuidString) { event in
      // Retired observers cannot make an unrelated local edit fail.
      do { try await current() } catch { return }
      for kind in BackendArrivalSourceRuntime.changedKinds(channel: event.channel) { await changed(kind) }
    }
  }

}
