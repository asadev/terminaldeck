import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// References to existing owners only. The protected-store closure is not evaluated until the
/// account's service advertises Arrival; an off answer cannot open keys or enumerate local data.
struct NativeArrivalLive: Sendable {
  let directory: URL
  let brain: @Sendable (Int) async throws -> Data
  let secrets: @Sendable () -> any CloudSecretsLocalKeyPort
  let approved: @Sendable () async throws -> Bool
  let records: BackendArrivalComposition.Records.Resolve
  let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
  var attachments: @Sendable (BackendArrivalComposition.AttachmentContext) async throws -> Void = { _ in }
}

/// Owned by NativeCloudBrainRegistration.Running, never by a view or another socket reader.
actor NativeArrivalCoordinator {
  let composition: BackendArrivalComposition
  private var discovery: Task<Void, Never>?
  private var stopped = false
  private var selection = BackendArrivalE2Lifecycle.Selection()
  private var pendingCatalog: CloudEvent?
  private var pendingProgress = false
  private let sourceReplay = NativeArrivalE2SourceReplay()
  private let launchGate = NativeArrivalE2LaunchGate()
  private var launchBinding: (BackendCoordinatedSessionLaunch, UUID)?

  init(composition: BackendArrivalComposition) {
    self.composition = composition
  }

  func attach() {
    discover(refresh: false)
  }
  func bindLaunch(_ launch: BackendCoordinatedSessionLaunch) async throws {
    guard !stopped else { throw CancellationError() }
    let id = UUID()
    await launch.bindArrivalReadiness(id: id, admitted: { [weak self] in
      guard let self else { throw CancellationError() }
      return try await self.admitLocalSession()
    }) { [weak self] in
      guard let self else { throw CancellationError() }
      try await self.beforeLocalSession()
    }
    guard !stopped else { await launch.clearArrivalReadiness(id: id); throw CancellationError() }
    launchBinding = (launch, id)
  }
  private func admitLocalSession() async throws -> Bool {
    let composition = composition
    try await launchGate.wait { _ = try await composition.discover() }
    guard !stopped else { throw CancellationError() }
    switch await composition.state {
    case .available: return true
    case .legacy: return false
    default: throw ArrivalFailure.unavailable
    }
  }
  func beforeLocalSession() async throws {
    guard try await admitLocalSession() else { return }
    if let engine = try await composition.waitForEngine() { try await engine.beforeLocalSession() }
  }

  func event(_ type: String) async {
    await event(CloudEvent(v: 1, type: type, id: "", payload: CloudValue(.object([]))))
  }

  func event(_ event: CloudEvent) async {
    guard !stopped else { return }
    do {
      let notice = try BackendArrivalE2Lifecycle.notice(event)
      switch notice {
      case .hello:
        let reconnect = selection.hello()
        if reconnect || !selection.discovered { discover(refresh: reconnect) }
      case .sourcesReady:
        guard case .available = await composition.state, let engine = await composition.engine else {
          selection.queueSources()
          return
        }
        await sourceReplay.request(engine)
      case .catalog, .progress:
        // Off means off. A content/progress hint is not a capability advertisement.
        guard case .available = await composition.state else { return }
        if discovery != nil {
          if case .progress = notice { pendingProgress = true }
          else if case .catalog(let incoming) = notice {
            if let saved = pendingCatalog,
              case .catalog(let previous) = try BackendArrivalE2Lifecycle.notice(saved),
              let previous, incoming == nil || incoming.map({ $0 < previous }) == true { return }
            pendingCatalog = event
          }
          return
        }
        if let engine = await composition.engine { try await engine.event(event) }
      case .ignored: break
      }
    } catch is CancellationError { }
    catch { CloudSyncDiagnostics.shared.report("Arrival event", error) }
  }

  private func discover(refresh: Bool) {
    guard !stopped else { return }
    if discovery != nil {
      if refresh { selection.queueRefresh() }
      return
    }
    if !refresh, selection.discovered { return }
    discovery = Task { [weak self, composition] in
      var succeeded = false
      do {
        try await composition.discover(refresh: refresh)
        if let engine = await composition.engine {
          try await engine.prepareE2Lifecycle()
          try await engine.resume()
        }
        succeeded = true
      }
      catch is CancellationError { }
      catch {
        // The legacy account's gate/keys/data are unaffected by an unavailable optional service.
        _ = CloudSyncDiagnostics.shared.report("Cloud arrival discovery", error)
      }
      await self?.finishedDiscovery(succeeded: succeeded)
    }
  }

  private func finishedDiscovery(succeeded: Bool) async {
    discovery = nil
    guard !stopped else { return }
    let pending = selection.finishedDiscovery(succeeded: succeeded)
    if pending.refresh {
      if pending.sources { selection.queueSources() }
      discover(refresh: true)
      return
    }
    guard case .available = await composition.state, let engine = await composition.engine else {
      if pending.sources { selection.queueSources() }
      pendingCatalog = nil; pendingProgress = false
      return
    }
    let catalog = pendingCatalog, progress = pendingProgress
    pendingCatalog = nil; pendingProgress = false
    do {
      if pending.sources {
        if let catalog, case .catalog(let minimum) = try BackendArrivalE2Lifecycle.notice(catalog) {
          await engine.e2Readiness.invalidate(minimum: minimum)
        }
        await sourceReplay.request(engine)
      } else if let catalog { try await engine.event(catalog) }
      if progress { try await engine.refreshE2Progress() }
    } catch is CancellationError { }
    catch { CloudSyncDiagnostics.shared.report("Arrival lifecycle replay", error) }
  }

  func stop() async {
    stopped = true
    discovery?.cancel()
    discovery = nil
    await launchGate.stop()
    await sourceReplay.stop()
    await composition.stop()
    if let (launch, id) = launchBinding { await launch.clearArrivalReadiness(id: id) }
    launchBinding = nil
  }
}
