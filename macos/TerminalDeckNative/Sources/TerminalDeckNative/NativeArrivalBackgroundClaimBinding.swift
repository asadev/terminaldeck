import AppKit
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore
/// G78: one real signed client per authenticated account lifetime, shared by dev items and routines.
/// Installation is inert; make runs only after the existing capabilities/entitlement gate.
@MainActor
enum NativeArrivalBackgroundClaimBinding {
  private struct Retained {
    let subject: String
    let device: String
    let lifetime: CloudArrivalWriteLifetime
    let client: BackendArrivalBackgroundAccountClient
    let power: PowerObservation
  }
  private static var retained: [ObjectIdentifier: Retained] = [:]
  static func make(_ context: NativeArrivalWaveContext) async throws -> any BackendArrivalBackgroundClaimsV2 {
    let shared = context.shared
    try await shared.check()
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled,
      let owners = context.owners, owners.root.state.ownership == .exclusive else { throw ArrivalFailure.unavailable }
    let key = ObjectIdentifier(shared.lifetime)
    if let existing = retained[key] {
      guard existing.subject == shared.subject, existing.device == shared.device.deviceId,
        existing.lifetime === shared.lifetime else { throw ArrivalFailure.identityMismatch }
      return existing.client
    }
    // The transport is the already configured, authenticated own-account device transport (G74).
    // Missing G74 is an integration error; there is no URLSession/endpoint/legacy lease fallback here.
    let client = try BackendArrivalBackgroundAccountClient(deviceId: shared.device.deviceId,
      current: { try await shared.check() }, wire: { operation, body in
        try await shared.check()
        return try await shared.transport.background(operation, body: body)
      })
    let power = PowerObservation { type in
      do { try await shared.engine.routes.event(type) }
      catch is CancellationError { throw CancellationError() }
      catch {
        // A failed lifecycle hint is lost authority, never silent permission to keep renewing.
        await client.stop()
        throw error
      }
    }
    // The MainActor serializes construction, but shared.check can suspend. Recheck before retaining.
    do { try await shared.check() }
    catch { await power.stop()
      await client.stop()
      throw error }
    if let existing = retained[key] {
      await power.stop()
      await client.stop()
      guard existing.subject == shared.subject, existing.device == shared.device.deviceId else { throw ArrivalFailure.identityMismatch }
      return existing.client
    }
    retained[key] = Retained(subject: shared.subject, device: shared.device.deviceId,
      lifetime: shared.lifetime, client: client, power: power)
    return client
  }
  /// The account lifecycle calls this after its W6 attachment has fenced/drained physical execution.
  /// Removing by lifetime identity cannot stop a later sign-in's client.
  static func stop(_ context: NativeArrivalWaveContext) async {
    let key = ObjectIdentifier(context.shared.lifetime)
    guard let own = retained[key], own.lifetime === context.shared.lifetime,
      own.subject == context.shared.subject, own.device == context.shared.device.deviceId else { return }
    retained[key] = nil
    await own.power.stop()
    await own.client.stop()
  }
  @MainActor
  private final class PowerObservation {
    private var tokens: [NSObjectProtocol] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var tail: Task<Void, Never>?
    private var stopped = false
    init(event: @escaping @Sendable (String) async throws -> Void) {
      let center = NSWorkspace.shared.notificationCenter
      for (notification, type) in [(NSWorkspace.willSleepNotification, "arrival.background.suspend"),
        (NSWorkspace.didWakeNotification, "arrival.background.wake")] {
        tokens.append(center.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
          MainActor.assumeIsolated { self?.enqueue(type, event: event) }
        })
      }
    }
    private func enqueue(_ type: String, event: @escaping @Sendable (String) async throws -> Void) {
      guard !stopped else { return }
      let id = UUID(), previous = tail
      let task = Task { [weak self] in
        defer { self?.tasks[id] = nil }
        await previous?.value
        guard !Task.isCancelled else { return }
        do { try await event(type) }
        catch { return } // The callback has closed failed client authority or the account is cancelled.
      }
      tasks[id] = task
      tail = task
    }
    func stop() async {
      stopped = true
      for token in tokens { NSWorkspace.shared.notificationCenter.removeObserver(token) }
      tokens.removeAll()
      let pending = Array(tasks.values)
      for task in pending { task.cancel() }
      for task in pending { await task.value }
      tasks.removeAll()
      tail = nil
    }
  }
}
