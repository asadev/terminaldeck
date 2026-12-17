import Foundation
import Testing
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@objc(TDArrivalSeamProbe)
@MainActor
private final class SeamProbe: NSObject, NativeArrivalProjectsFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    throw ArrivalFailure.unavailable
  }
}

@Suite(.serialized)
struct ArrivalWaveSeamTests {
  private func records() -> BackendArrivalComposition.Records {
    .init(resolve: { _, _ in throw ArrivalFailure.unavailable }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
  }

  @Test @MainActor func missingWaveFactoriesAreInertAndRuntimeClassesAreDiscoverable() {
    #expect(NativeArrivalWave.factories(discover: { _ in nil }).isEmpty)
    #expect(NSClassFromString("TDArrivalSeamProbe") as? any NativeArrivalProjectsFactory.Type != nil)
    #expect(NSClassFromString("TDArrivalSeamProbe") as? any NativeArrivalCodeFactory.Type == nil)
  }

  @Test func defaultAttachmentAndEmptyRoutesHaveNoLifecycleWork() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    try await routes.attach(.init(id: "inert"))
    try await routes.start()
    try await routes.event("hello")
    try await routes.beforeLocalSession()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await routes.snapshot(projectId: nil, kind: "code") }
    await routes.stop()
    await #expect(throws: CancellationError.self) { try await routes.start() }
  }

  private actor Counts {
    var events: [String] = []
    func add(_ event: String) { events.append(event) }
  }

  @Test func eachAttachmentGetsTheSingleLifecycleAndBarrierCall() async throws {
    let routes = BackendArrivalComposition.Routes(records: records()), counts = Counts()
    try await routes.attach(.init(id: "wave", start: { await counts.add("start") },
      event: { await counts.add($0) }, beforeLocalSession: { await counts.add("barrier") },
      stop: { await counts.add("stop") }))
    try await routes.start()
    try await routes.event("arrival.changed")
    try await routes.beforeLocalSession()
    await routes.stop(); await routes.stop()
    #expect(await counts.events == ["start", "arrival.changed", "barrier", "stop"])
  }

  @Test func duplicateOwnersAndUnboundSourcesCannotClaimPlacementOrAbsence() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    try await routes.attach(.init(id: "one"))
    await #expect(throws: ArrivalFailure.invalidWire) { try await routes.attach(.init(id: "one")) }
    await #expect(throws: ArrivalFailure.invalidWire) { try await routes.attach(.init(id: "source", sourceKinds: ["code"])) }
    await #expect(throws: ArrivalFailure.invalidWire) { try await routes.attach(.init(id: "place", placementKinds: ["code"])) }
  }

  private struct EmptySource: ArrivalSourcePort {
    let complete: Bool
    func snapshot(projectId: String?, kind: String) throws -> ArrivalSourceSnapshot {
      .init(scanComplete: complete, entries: AsyncThrowingStream { $0.finish() })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data { throw ArrivalFailure.unavailable }
  }

  @Test func sourceCoverageKeepsExplicitZeroSeparateFromFailedEnumeration() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    try await routes.attach(.init(id: "zero", sourceKinds: ["code"], source: EmptySource(complete: true)))
    try await routes.attach(.init(id: "failed", sourceKinds: ["browser"], source: EmptySource(complete: false)))
    #expect(try await routes.snapshot(projectId: nil, kind: "code").scanComplete)
    #expect(try await routes.snapshot(projectId: nil, kind: "browser").scanComplete == false)
  }

  @Test func actionDispatchRefusesUnknownWorkAndCallsOneMatchingOwner() async throws {
    let routes = BackendArrivalComposition.Routes(records: records()), counts = Counts()
    await #expect(throws: ArrivalFailure.unavailable) { try await routes.perform(.open) }
    try await routes.attach(.init(id: "actions", action: { action, _ in
      guard case .providerSignIn(let provider) = action, provider == "synthetic" else { return false }
      await counts.add("sign-in")
      return true
    }))
    try await routes.perform(.providerSignIn(provider: "synthetic"))
    await #expect(throws: ArrivalFailure.unavailable) { try await routes.perform(.providerSignIn(provider: "other")) }
    #expect(await counts.events == ["sign-in"])
  }

  @Test @MainActor func defaultPresentationKeepsManualAndToolReadsDistinct() async throws {
    let presentation = NativeArrivalWavePresentation()
    #expect(presentation.profileProgress("synthetic-device") == nil)
    #expect(presentation.signIns().isEmpty)
    #expect(await presentation.deleteOwners().isEmpty)
    #expect(try await presentation.deleteTargets().isEmpty)
    #expect(presentation.browserPasswords == nil)
  }

  @Test func projectRegistryUnknownAndExplicitZeroAreDifferent() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    #expect(try await routes.projects() == nil)
    try await routes.attach(.init(id: "projects", projectIds: { [] }))
    #expect(try await routes.projects() == [])
  }

  @Test func twoManualRemovalOwnersAreRefused() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    let remove: @Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt = { _ in throw ArrivalFailure.unavailable }
    try await routes.attach(.init(id: "delete", removal: remove))
    await #expect(throws: ArrivalFailure.invalidWire) { try await routes.attach(.init(id: "second-delete", removal: remove)) }
  }
}
