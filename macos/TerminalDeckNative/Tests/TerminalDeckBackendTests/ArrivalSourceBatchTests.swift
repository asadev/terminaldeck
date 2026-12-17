import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalSourceBatchTests {
  private actor Gate {
    var milliseconds: [Int64] = []
    var released = false
    var waiting: CheckedContinuation<Void, Never>?
    var observer: CheckedContinuation<Void, Never>?
    func sleep(_ milliseconds: Int64) async {
      if released || Task.isCancelled { return }
      self.milliseconds.append(milliseconds)
      observer?.resume(); observer = nil
      await withCheckedContinuation { waiting = $0 }
    }
    func parked() async { if milliseconds.isEmpty { await withCheckedContinuation { observer = $0 } } }
    func release() { released = true; waiting?.resume(); waiting = nil }
  }
  private actor IO {
    let entries: [ArrivalEntry]
    var known: [ArrivalEntry]?
    var captures: [Set<ArrivalSourceChange>] = []
    var posts = 0
    var failed = Set<String>()
    var current = true
    var published: CheckedContinuation<Void, Never>?
    init(entries: [ArrivalEntry], known: [ArrivalEntry]?) { self.entries = entries; self.known = known }
    func capture(_ changes: Set<ArrivalSourceChange>) throws -> [ArrivalEntry] {
      captures.append(changes)
      guard failed.isDisjoint(with: changes.map(\.kind)) else { throw CloudFailure.unavailable }
      return entries.filter { Set(changes.map(\.kind)).contains($0.kind) }
    }
    func post(_ entries: [ArrivalEntry]) { posts += 1; known = entries; published?.resume(); published = nil }
    func posted() async { if posts == 0 { await withCheckedContinuation { published = $0 } } }
    func fail(_ kinds: Set<String>) { failed = kinds }
    func revoke() { current = false }
  }
  private func entry(_ kind: String) throws -> ArrivalEntry {
    let payload = CloudValue(.object([])), bytes = try CloudArrivalWire.encode(payload)
    return .init(kind: kind, recordId: "synthetic-" + kind, projectId: nil, rootId: nil, versionId: UUID().uuidString.lowercased(),
      parents: [], originDeviceId: "22222222-2222-4222-8222-222222222222", modifiedAt: 1, storageClass: .brain,
      keyEpoch: 1, platforms: [.macos], payloadType: "record", payload: payload, rawBytes: try .init(Int64(bytes.count)),
      rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
  }
  private func make(_ io: IO, gate: Gate) -> BackendArrivalSourceBatch {
    .init(ports: .init(check: { guard await io.current else { throw CancellationError() } }, known: { await io.known },
      capture: { try await io.capture($0) }, pack: { entries, _ in entries }, publish: { await io.post($0) }),
      sleep: { await gate.sleep($0) })
  }
  @Test func constructionDoesNothingAndSourceEventsShareTheTenSecondWindow() async throws {
    let io = IO(entries: try [entry("memory"), entry("settings")], known: []), gate = Gate(), batch = make(io, gate: gate)
    #expect(await io.captures.isEmpty)
    await batch.changed(.init(projectId: nil, kind: "memory"))
    await batch.changed(.init(projectId: nil, kind: "memory"))
    await batch.changed(.init(projectId: nil, kind: "settings"))
    await gate.parked()
    #expect(await gate.milliseconds == [10_000])
    #expect(await io.posts == 0)
    await gate.release(); await io.posted()
    #expect(await io.captures.count == 2)
    #expect(await io.posts == 1)
    await batch.stop()
  }
  @Test func anUnchangedIncomingVersionCannotCreateAnUploadFeedbackLoop() async throws {
    let value = try entry("memory"), io = IO(entries: [value], known: [value]), gate = Gate(), batch = make(io, gate: gate)
    await batch.changed(.init(projectId: nil, kind: "memory"))
    await batch.retry()
    #expect(await io.posts == 0)
    #expect(await batch.state == .idle)
    await batch.stop(); await gate.release()
  }
  @Test func oneFailedKindStaysPendingWhileAHealthyKindCanPublish() async throws {
    let io = IO(entries: try [entry("memory"), entry("settings")], known: []), gate = Gate(), batch = make(io, gate: gate)
    await io.fail(["settings"])
    await batch.changed(.init(projectId: nil, kind: "memory")); await batch.changed(.init(projectId: nil, kind: "settings"))
    await batch.retry()
    #expect(await io.posts == 1)
    #expect(await batch.state == .failed(["settings"]))
    await io.fail([]); await batch.retry()
    #expect(await io.posts == 2)
    #expect(await batch.state == .idle)
    await batch.stop(); await gate.release()
  }
  @Test func aRevokedAccountCannotCaptureOrPublishTheQueuedWork() async throws {
    let io = IO(entries: try [entry("memory")], known: []), gate = Gate(), batch = make(io, gate: gate)
    await batch.changed(.init(projectId: nil, kind: "memory")); await io.revoke(); await batch.retry()
    #expect(await io.captures.isEmpty)
    #expect(await io.posts == 0)
    await batch.stop(); await gate.release()
    #expect(await batch.state == .stopped)
  }
  @Test func eventClassificationIgnoresUnrelatedMessagesAndRetainsTheActualRecordOwners() {
    #expect(BackendArrivalSourceRuntime.changedKinds(channel: "memory:changed") == ["memory"])
    #expect(BackendArrivalSourceRuntime.changedKinds(channel: "prefs:changed") == ["settings"])
    #expect(BackendArrivalSourceRuntime.changedKinds(channel: "tasks:changed") == ["tasks", "seats"])
    #expect(BackendArrivalSourceRuntime.changedKinds(channel: "browser:bounds").isEmpty)
    #expect(BackendArrivalSourceRuntime.changedKinds(channel: "arrival.changed").isEmpty)
  }
}
