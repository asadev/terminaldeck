import Foundation
import Testing
@testable import TerminalDeckNative

@Suite(.serialized)
struct ArrivalLaunchGateTests {
  private actor Preparation {
    var calls = 0
    var entered = false
    var observer: CheckedContinuation<Void, Never>?
    var held: CheckedContinuation<Void, Never>?
    func run() async {
      calls += 1; entered = true; observer?.resume(); observer = nil
      await withCheckedContinuation { held = $0 }
    }
    func started() async {
      if entered { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { held?.resume(); held = nil }
  }
  private func two(_ gate: NativeArrivalE2LaunchGate) async {
    for _ in 0..<10_000 { if await gate.pendingCount == 2 { return }; await Task.yield() }
    Issue.record("Both synthetic launch callers did not enter the gate")
  }
  @Test func concurrentLaunchesShareDiscoveryPreparation() async throws {
    let gate = NativeArrivalE2LaunchGate(), preparation = Preparation()
    let first = Task { try await gate.wait { await preparation.run() } }
    await preparation.started()
    let second = Task { try await gate.wait { await preparation.run() } }
    await two(gate)
    await preparation.release()
    try await first.value; try await second.value
    #expect(await preparation.calls == 1)
    await gate.stop()
  }
  @Test func cancellingOneLaunchDoesNotCancelAnotherPreparation() async throws {
    let gate = NativeArrivalE2LaunchGate(), preparation = Preparation()
    let first = Task { try await gate.wait { await preparation.run() } }
    await preparation.started()
    let second = Task { try await gate.wait { await preparation.run() } }
    await two(gate)
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    await preparation.release()
    try await second.value
    #expect(await preparation.calls == 1)
    await gate.stop()
  }
  @Test func stopWakesLaunchWithoutWaitingForAnUnresponsiveOutsideCall() async throws {
    let gate = NativeArrivalE2LaunchGate(), preparation = Preparation()
    let work = Task { try await gate.wait { await preparation.run() } }
    await preparation.started()
    await gate.stop()
    await #expect(throws: CancellationError.self) { try await work.value }
    await preparation.release()
    await #expect(throws: CancellationError.self) { try await gate.wait {} }
  }
}
