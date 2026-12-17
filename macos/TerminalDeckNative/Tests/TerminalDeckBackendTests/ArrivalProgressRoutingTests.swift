import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalProgressRoutingTests {
  private actor Probe {
    var calls: [String] = []
    func add(_ value: String) { calls.append(value) }
  }
  @Test func progressDoesNotWakeContentOrKeyObservers() async throws {
    let records = BackendArrivalComposition.Records(resolve: { _, _ in [] }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
    let routes = BackendArrivalComposition.Routes(records: records), probe = Probe()
    try await routes.attach(.init(id: "content", event: { _ in await probe.add("content") }))
    var progress = BackendArrivalComposition.Attachment(id: "progress", event: { _ in await probe.add("legacy-event") })
    progress.progress = { await probe.add("progress") }
    try await routes.attach(progress)
    try await BackendArrivalE2Lifecycle.forwardProgress(to: routes)
    #expect(await probe.calls == ["progress"])
    await routes.stop()
    await #expect(throws: CancellationError.self) { try await BackendArrivalE2Lifecycle.forwardProgress(to: routes) }
  }
}
