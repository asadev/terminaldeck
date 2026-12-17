import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalTaskWriterJoinTests {
  private actor Gate {
    var entered = false
    var observer: CheckedContinuation<Void, Never>?
    var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
      entered = true
      observer?.resume(); observer = nil
      await withCheckedContinuation { waiter = $0 }
    }
    func started() async {
      if entered { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
  }

  private func value(_ source: CloudKindsTests.Side, destination: BackendCloudKindsTasks) async throws -> NativeRPCValue {
    _ = try await source.tasks.put(CloudKindsTests.task("joined", title: "Arrival task"), now: true)
    let cloud = try #require(try await source.taskOwner.cloudRecords()["task:local:joined"])
    let plan = try await destination.cloudPlan(entity: "task:local:joined", cloud: cloud)
    return try #require(plan.store)
  }

  @Test func accountRevokedWhileFieldMergeAwaitsCannotReachTheTaskWriter() async throws {
    let clock = CloudLeanFixture.Clock()
    let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
    let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
    defer { CloudKindsTests.cleanup(a, b) }
    let incoming = try await value(a, destination: b.taskOwner)
    let gate = Gate()
    let writer = BackendCloudKindsTasks(store: b.tasks, projects: { await gate.hold(); return [] }, kept: b.kept)
    writer.configureDeleteRule(gate: { true }, macNames: TasksEverywhereTests.names)
    let lifetime = CloudArrivalWriteLifetime()
    let work = Task {
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await writer.cloudWrite(entity: "task:local:joined", value: incoming, expecting: nil)
      }
    }
    await gate.started()
    lifetime.invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { try await work.value }
    #expect(try await b.tasks.byID("local:joined") == nil)
  }

  @Test func actualFieldMergeUsesTheFencedStoreAndKeepsTheArrivingTaskInert() async throws {
    let clock = CloudLeanFixture.Clock()
    let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
    let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
    defer { CloudKindsTests.cleanup(a, b) }
    let incoming = try await value(a, destination: b.taskOwner)
    let lifetime = CloudArrivalWriteLifetime()
    try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try await b.taskOwner.cloudWrite(entity: "task:local:joined", value: incoming, expecting: nil)
    }
    let row = try #require(try await b.tasks.byID("local:joined")?.value)
    #expect(row["title"].string == "Arrival task")
    #expect(row["sessionId"].isNullish && row["stopped"].bool == true)
    #expect(!TasksEverywhereTests.pumpWouldStart(row))
  }

  @Test func ordinaryLegacyFieldMergeKeepsItsExistingWriterPath() async throws {
    let clock = CloudLeanFixture.Clock()
    let a = try await TasksEverywhereTests.side(CloudLeanFixture.deviceA, clock)
    let b = try await TasksEverywhereTests.side(CloudLeanFixture.deviceB, clock)
    defer { CloudKindsTests.cleanup(a, b) }
    let incoming = try await value(a, destination: b.taskOwner)
    try await b.taskOwner.cloudWrite(entity: "task:local:joined", value: incoming, expecting: nil)
    #expect(try await b.tasks.byID("local:joined")?.value["title"].string == "Arrival task")
  }
}
