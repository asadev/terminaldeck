import Foundation
import Testing
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

struct ArrivalSourceEventTests {
  private actor Seen { var kinds: [String] = []; func add(_ kind: String) { kinds.append(kind) } }
  @Test @MainActor func theExistingOrderedFanoutForwardsOnlyRelevantSourceEvents() async throws {
    let registry = NativeChannelRegistry(), seen = Seen()
    let observer = try await NativeArrivalSourceEvents.observe(registry, current: {}, changed: { await seen.add($0) })
    try await registry.publish("memory:changed", arguments: [])
    try await registry.publish("browser:bounds", arguments: [])
    try await registry.publish("prefs:changed", arguments: [])
    #expect(await seen.kinds == ["memory", "settings"])
    await observer.cancelAndWait()
  }
  @Test @MainActor func aRetiredAccountObserverDoesNotFailThePersonsLocalEdit() async throws {
    let registry = NativeChannelRegistry(), seen = Seen()
    let observer = try await NativeArrivalSourceEvents.observe(registry, current: { throw CancellationError() }, changed: { await seen.add($0) })
    try await registry.publish("memory:changed", arguments: [])
    #expect(await seen.kinds.isEmpty)
    await observer.cancelAndWait()
  }
  @Test @MainActor func cancellationRemovesOnlyTheNewSourceSubscription() async throws {
    let registry = NativeChannelRegistry(), seen = Seen()
    let observer = try await NativeArrivalSourceEvents.observe(registry, current: {}, changed: { await seen.add($0) })
    await observer.cancelAndWait()
    try await registry.publish("memory:changed", arguments: [])
    #expect(await seen.kinds.isEmpty)
  }
}
