import Foundation
import TerminalDeckNativeCore
import TerminalDeckBackend

/// A fresh source lifetime for each signed-in graph, even when account assembly is reused.
final class NativeCloudReleasedSecretLifetime: @unchecked Sendable {
  private let lock = NSLock()
  private var held: CloudArrivalWriteLifetime?
  func begin() -> CloudArrivalWriteLifetime {
    lock.withLock {
      held?.invalidate()
      let made = CloudArrivalWriteLifetime()
      held = made
      return made
    }
  }
  func current() throws -> CloudArrivalWriteLifetime {
    try lock.withLock {
      guard let held else { throw CloudFailure.unavailable }
      try held.check()
      return held
    }
  }
}

extension NativeCloudReleasedSecretLifetime {
  static func observe(_ registry: NativeChannelRegistry, lifetime: CloudArrivalWriteLifetime,
    changed: @escaping @Sendable (String) -> Void) -> Task<Void, Never> {
    Task {
      let subscription = try? await registry.subscribeAll(ownerID: "released-secret-sources:" + UUID().uuidString) { event in
        guard lifetime.isActive else { return }
        if event.channel == "ags:changed" { changed("agent-settings") }
        if ["project-registry:changed", "projects:changed", "proj:changed"].contains(event.channel)
          || event.channel == BackendCloudLeanRecords.displayEvent && event.arguments.first?.string == "projects" {
          changed("key-files")
          changed("instruction-secrets")
        }
      }
      guard let subscription else { return }
      let pending = AsyncStream<Void> { _ in }
      for await _ in pending { }
      await subscription.cancelAndWait()
    }
  }
}
