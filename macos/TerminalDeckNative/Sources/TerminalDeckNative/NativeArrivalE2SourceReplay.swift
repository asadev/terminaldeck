import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Setup must be able to finish while P3 receives are still running. Own one replay task and
/// coalesce only another readiness edge that arrived during it; there is no idle retry timer.
actor NativeArrivalE2SourceReplay {
  private var work: Task<Void, Never>?
  private var again = false
  private var stopped = false

  func request(_ engine: BackendArrivalComposition.Engine) {
    guard !stopped else { return }
    if work != nil { again = true; return }
    work = Task { [weak self] in
      do { try await engine.event("sources.ready") }
      catch is CancellationError { }
      catch { CloudSyncDiagnostics.shared.report("Arrival sources-ready replay", error) }
      await self?.finished(engine)
    }
  }
  private func finished(_ engine: BackendArrivalComposition.Engine) {
    work = nil
    guard !stopped, again else { return }
    again = false
    request(engine)
  }
  func stop() {
    stopped = true
    again = false
    work?.cancel(); work = nil
  }
}
