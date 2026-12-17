import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

enum NativeArrivalE3PolicyBinding {
  static func attach(_ graph: BackendCloudSecretsGraph, arrival: NativeArrivalCoordinator) async {
    await graph.bindArrivalPolicy { [weak arrival] strict, legacy in
      guard let arrival else { throw CancellationError() }
      let composition = arrival.composition
      let state = try await composition.discover()
      guard case .available = state, await composition.transport.hasEscrowCapability() else {
        return try await legacy.apply()
      }
      guard let engine = try await composition.waitForEngine() else { throw ArrivalFailure.unavailable }
      return try await BackendArrivalE3PolicyAction.perform(strict, recovery: engine.unlock.e3Recovery, legacy: legacy)
    }
  }
}
