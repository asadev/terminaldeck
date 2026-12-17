import Foundation
import TerminalDeckNativeCore

/// Socket hints choose work; they never supply a catalog, a requirement list or completion evidence.
public enum BackendArrivalE2Lifecycle {
  public enum Notice: Equatable, Sendable {
    case hello
    case catalog(ArrivalCounter?)
    case progress(deviceId: String, generation: ArrivalCounter, sequence: ArrivalCounter)
    case sourcesReady
    case ignored
  }

  public static func notice(_ event: CloudEvent) throws -> Notice {
    switch event.type {
    case "hello": return .hello
    case "sources.ready": return .sourcesReady
    case "arrival.changed":
      let payload = event.payload.raw
      // The type-only compatibility entry point cannot distinguish progress. It conservatively
      // refreshes content; the full-event entry point below preserves the service's distinction.
      if payload.fields?.isEmpty == true { return .catalog(nil) }
      guard let generation = payload["generation"].string else { throw ArrivalFailure.invalidWire }
      let target = try ArrivalCounter(decimal: generation)
      if payload.has("reportSeq") || payload.has("deviceId") {
        guard let device = payload["deviceId"].string, let sequence = payload["reportSeq"].string else {
          throw ArrivalFailure.invalidWire
        }
        try CloudArrivalWire.uuid(device)
        return .progress(deviceId: device, generation: target, sequence: try ArrivalCounter(decimal: sequence))
      }
      return .catalog(target)
    default: return .ignored
    }
  }

  /// The initial socket hello can race the account attachment. Only a subsequent hello is a
  /// reconnect; a bundle/progress hint never reopens discovery after a service-off answer.
  public struct Selection: Sendable {
    public private(set) var helloSeen = false
    public private(set) var discovered = false
    public private(set) var refreshPending = false
    public private(set) var sourcesPending = false
    public init() {}
    public mutating func hello() -> Bool {
      let reconnect = helloSeen
      helloSeen = true
      return reconnect
    }
    public mutating func queueRefresh() { refreshPending = true }
    public mutating func queueSources() { sourcesPending = true }
    public mutating func finishedDiscovery(succeeded: Bool) -> (refresh: Bool, sources: Bool) {
      discovered = succeeded
      let pending = (refreshPending, sourcesPending)
      refreshPending = false
      sourcesPending = false
      return pending
    }
  }

  public enum Failure: Error, Equatable, Sendable {
    case requirementsUnavailable, generationChanged
  }
  static func forwardProgress(to routes: BackendArrivalComposition.Routes) async throws {
    try await routes.progressChanged()
  }
}

/// Waits for the authenticated catalog callback AFTER W4 generated requirements, rather than
/// waiting for P3 downloads. W4 alone decides whether the real settings/program owners are ready.
public actor BackendArrivalE2Readiness {
  public typealias Prepare = @Sendable () async throws -> Void
  private var selected: ArrivalCounter?
  private var minimum: ArrivalCounter?
  private var revision = 0
  private var stopped = false
  private var installed = false
  private var installing: Task<Void, Error>?
  private var preparation: (id: UUID, task: Task<Void, Never>)?
  private var waiters: [UUID: CheckedContinuation<ArrivalCounter, Error>] = [:]

  public init() {}

  public func install(routes: BackendArrivalComposition.Routes) async throws {
    guard !stopped else { throw CancellationError() }
    if installed { return }
    let task: Task<Void, Error>
    if let installing { task = installing }
    else {
      task = Task {
        try await routes.attach(.init(id: "e2-authenticated-requirements", catalog: { [weak self] index, result in
          guard result == nil else { return }
          guard index.projectId == nil, index.scanComplete, index.inventory.complete,
            Set(["ai-settings", "ai-programs"]).isSubset(of: Set(index.inventory.kinds.map(\.kind))) else {
            await self?.invalidate()
            return
          }
          // This callback is appended after the wave's callback. It does not decode or replace
          // W4's requirements and never treats a local empty folder as proof of absence.
          try await self?.select(index.generation)
        }, stop: { [weak self] in await self?.stop() }))
      }
      installing = task
    }
    do { try await task.value }
    catch { installing = nil; throw error }
    installing = nil
    guard !stopped else { throw CancellationError() }
    installed = true
  }

  func select(_ generation: ArrivalCounter) throws {
    guard !stopped else { throw CancellationError() }
    guard minimum.map({ generation >= $0 }) ?? true else {
      throw BackendArrivalE2Lifecycle.Failure.generationChanged
    }
    selected = generation
    minimum = generation
    let pending = Array(waiters.values)
    waiters.removeAll()
    for waiter in pending { waiter.resume(returning: generation) }
  }

  public func invalidate(minimum: ArrivalCounter? = nil) {
    guard !stopped else { return }
    revision += 1
    selected = nil
    if let minimum { self.minimum = max(self.minimum ?? minimum, minimum) }
  }

  public func generation(prepare: @escaping Prepare) async throws -> ArrivalCounter {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    if let selected { return selected }
    let id = UUID()
    return try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        if Task.isCancelled || stopped { continuation.resume(throwing: CancellationError()); return }
        if let selected { continuation.resume(returning: selected); return }
        waiters[id] = continuation
        if preparation == nil {
          let attempt = UUID()
          let task = Task { [weak self] in
            do {
              try await prepare()
              await self?.finishedPreparation(attempt, error: nil)
            } catch { await self?.finishedPreparation(attempt, error: error) }
          }
          preparation = (attempt, task)
        }
      }
    }, onCancel: { Task { await self.cancelWaiter(id) } })
  }

  private func cancelWaiter(_ id: UUID) {
    waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
  }

  private func finishedPreparation(_ id: UUID, error: (any Error)?) {
    guard !stopped, preparation?.id == id else { return }
    preparation = nil
    guard selected == nil else { return }
    let pending = Array(waiters.values)
    waiters.removeAll()
    for waiter in pending {
      waiter.resume(throwing: error ?? BackendArrivalE2Lifecycle.Failure.requirementsUnavailable)
    }
  }

  public func ticket(_ generation: ArrivalCounter) throws -> Int {
    try confirm(generation)
    return revision
  }

  public func confirm(_ generation: ArrivalCounter, revision expected: Int? = nil) throws {
    try Task.checkCancellation()
    guard !stopped else { throw CancellationError() }
    guard selected == generation, expected == nil || expected == revision else {
      throw BackendArrivalE2Lifecycle.Failure.generationChanged
    }
  }

  public func stop() {
    guard !stopped else { return }
    stopped = true
    revision += 1
    selected = nil
    installing?.cancel(); installing = nil
    preparation?.task.cancel(); preparation = nil
    let waiting = Array(waiters.values)
    waiters.removeAll()
    for continuation in waiting { continuation.resume(throwing: CancellationError()) }
  }
}

extension BackendArrivalComposition.Engine {
  public func prepareE2Lifecycle() async throws {
    try await e2Readiness.install(routes: routes)
  }

  /// Additive full-event seam. Old callers keep their signature; no wave signature changes.
  public func event(_ event: CloudEvent) async throws {
    switch try BackendArrivalE2Lifecycle.notice(event) {
    case .hello: try await self.event("hello")
    case .catalog(let generation):
      // An old hint cannot invalidate an already selected newer target.
      if let generation, let catalog, generation < catalog.generation { return }
      await e2Readiness.invalidate(minimum: generation)
      try await self.event("arrival.changed")
    case .progress:
      try await refreshE2Progress()
    case .sourcesReady: try await self.event("sources.ready")
    case .ignored: break
    }
  }

  public func refreshE2Progress() async throws {
    // Existing attachments consume this lifecycle string. Bypass Engine.event so a progress
    // sample refreshes their views without reading or placing the content catalog again.
    try await BackendArrivalE2Lifecycle.forwardProgress(to: routes)
  }

  public func e2BeforeLocalSession() async throws {
    try await prepareE2Lifecycle()
    let kinds = try await routes.sourceKinds()
    guard Set(["ai-settings", "ai-programs"]).isSubset(of: kinds), let runner = catalogRunner else {
      throw BackendArrivalE2Lifecycle.Failure.requirementsUnavailable
    }
    let generation = try await e2Readiness.generation {
      _ = try await runner.refresh()
    }
    // The wave seam supplies the actual readiness owner. Never substitute a catalog count
    // or a locally synthesized provider list for settings/program/readback verification.
    let revision = try await e2Readiness.ticket(generation)
    try await routes.beforeLocalSession()
    try await e2Readiness.confirm(generation, revision: revision)
  }
}
