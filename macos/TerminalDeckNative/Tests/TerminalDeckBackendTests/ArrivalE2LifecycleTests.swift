import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// WRITE-ONLY evidence: these methods are written and have not been executed.
@Suite("ArrivalE2LifecycleTests")
struct ArrivalE2LifecycleTests {
  private let device = "10000000-0000-4000-8000-000000000001"
  private func event(_ type: String, _ fields: [NativeRPCValue.Field] = []) -> CloudEvent {
    .init(v: 1, type: type, id: "synthetic", payload: CloudValue(.object(fields)))
  }
  private func generation(_ value: Int64) throws -> ArrivalCounter { try .init(value) }

  @Test func initialHelloIsNotAReconnect() {
    var state = BackendArrivalE2Lifecycle.Selection()
    let first = state.hello()
    #expect(!first)
    #expect(state.helloSeen)
    let reconnect = state.hello()
    #expect(reconnect)
  }

  @Test func attachmentBeforeHelloKeepsTheInitialDiscovery() {
    var state = BackendArrivalE2Lifecycle.Selection()
    _ = state.finishedDiscovery(succeeded: true)
    let first = state.hello()
    #expect(!first)
    #expect(state.discovered)
  }

  @Test func reconnectAndSourcesDuringDiscoveryAreRetainedOnce() {
    var state = BackendArrivalE2Lifecycle.Selection()
    state.queueRefresh(); state.queueRefresh(); state.queueSources()
    let first = state.finishedDiscovery(succeeded: true)
    #expect(first.refresh && first.sources)
    let second = state.finishedDiscovery(succeeded: true)
    #expect(!second.refresh && !second.sources)
  }

  @Test func failedDiscoveryDoesNotBecomeAnAcceptedOffAnswer() {
    var state = BackendArrivalE2Lifecycle.Selection()
    _ = state.finishedDiscovery(succeeded: false)
    #expect(!state.discovered)
  }

  @Test func catalogueHintRetainsItsDecimalGeneration() throws {
    #expect(try BackendArrivalE2Lifecycle.notice(event("arrival.changed", [.init("generation", .string("42"))]))
      == .catalog(generation(42)))
  }

  @Test func progressHintSelectsNoCatalogueWork() throws {
    let notice = try BackendArrivalE2Lifecycle.notice(event("arrival.changed", [
      .init("generation", .string("42")), .init("deviceId", .string(device)), .init("reportSeq", .string("8"))]))
    #expect(try notice == .progress(deviceId: device, generation: generation(42), sequence: generation(8)))
  }

  @Test func typeOnlyCompatibilityIsConservative() throws {
    #expect(try BackendArrivalE2Lifecycle.notice(event("arrival.changed")) == .catalog(nil))
    #expect(try BackendArrivalE2Lifecycle.notice(event("hello")) == .hello)
    #expect(try BackendArrivalE2Lifecycle.notice(event("sources.ready")) == .sourcesReady)
    #expect(try BackendArrivalE2Lifecycle.notice(event("devices")) == .ignored)
  }

  @Test func partialProgressAndMalformedGenerationAreRefused() {
    #expect(throws: (any Error).self) {
      try BackendArrivalE2Lifecycle.notice(event("arrival.changed", [.init("generation", .string("01"))]))
    }
    #expect(throws: (any Error).self) {
      try BackendArrivalE2Lifecycle.notice(event("arrival.changed", [
        .init("generation", .string("1")), .init("reportSeq", .string("2"))]))
    }
    #expect(throws: (any Error).self) {
      try BackendArrivalE2Lifecycle.notice(event("arrival.changed", [
        .init("generation", .string("1")), .init("deviceId", .string("not-a-device")), .init("reportSeq", .string("2"))]))
    }
  }

  @Test func unknownCatalogCannotReleaseTheFirstSession() async {
    let barrier = BackendArrivalE2Readiness()
    await #expect(throws: BackendArrivalE2Lifecycle.Failure.requirementsUnavailable) {
      _ = try await barrier.generation(prepare: {})
    }
    await barrier.stop()
  }

  @Test func catalogFailureIsNotAnEmptyRequirementsList() async {
    let barrier = BackendArrivalE2Readiness()
    await #expect(throws: CloudFailure.secretsLocked) {
      _ = try await barrier.generation { throw CloudFailure.secretsLocked }
    }
    await barrier.stop()
  }

  @Test func authenticatedRequirementsReleaseBeforeOldChatTransferFinishes() async throws {
    let barrier = BackendArrivalE2Readiness(), transfer = Gate()
    let selected = try generation(3)
    let waiter = Task {
      try await barrier.generation {
        try await barrier.select(selected)
        await transfer.hold()
      }
    }
    #expect(try await waiter.value == selected)
    #expect(await transfer.released == false)
    try await barrier.confirm(selected)
    await transfer.release()
    await barrier.stop()
  }

  @Test func concurrentLaunchesShareOnePreparation() async throws {
    let barrier = BackendArrivalE2Readiness(), began = Gate(), finish = Gate(), calls = Counter()
    let selected = try generation(4)
    let prepare: BackendArrivalE2Readiness.Prepare = {
      await calls.increment()
      await began.release()
      await finish.hold()
      try await barrier.select(selected)
    }
    let first = Task { try await barrier.generation(prepare: prepare) }
    await began.hold()
    let second = Task { try await barrier.generation(prepare: prepare) }
    await finish.release()
    #expect(try await first.value == selected)
    #expect(try await second.value == selected)
    #expect(await calls.value == 1)
    await barrier.stop()
  }

  @Test func cancelOneLaunchDoesNotCancelTheSharedPreparation() async throws {
    let barrier = BackendArrivalE2Readiness(), began = Gate(), finish = Gate()
    let selected = try generation(5)
    let prepare: BackendArrivalE2Readiness.Prepare = {
      await began.release(); await finish.hold(); try await barrier.select(selected)
    }
    let first = Task { try await barrier.generation(prepare: prepare) }
    await began.hold()
    let second = Task { try await barrier.generation(prepare: prepare) }
    first.cancel()
    await #expect(throws: CancellationError.self) { _ = try await first.value }
    await finish.release()
    #expect(try await second.value == selected)
    await barrier.stop()
  }

  @Test func stoppingWakesPendingLaunchAndRejectsLateSelection() async throws {
    let barrier = BackendArrivalE2Readiness(), began = Gate(), finish = Gate()
    let selected = try generation(6)
    let waiter = Task { try await barrier.generation { await began.release(); await finish.hold() } }
    await began.hold()
    await barrier.stop()
    await #expect(throws: CancellationError.self) { _ = try await waiter.value }
    await #expect(throws: CancellationError.self) { try await barrier.select(selected) }
    await finish.release()
  }

  @Test func newerTargetRejectsAnOlderInflightCatalog() async throws {
    let barrier = BackendArrivalE2Readiness()
    await barrier.invalidate(minimum: try generation(9))
    await #expect(throws: BackendArrivalE2Lifecycle.Failure.generationChanged) {
      try await barrier.select(generation(8))
    }
    try await barrier.select(generation(9))
    try await barrier.confirm(generation(9))
    await barrier.stop()
  }

  @Test func catalogChangeDuringOwnerReadinessRevokesTheLaunch() async throws {
    let barrier = BackendArrivalE2Readiness()
    try await barrier.select(generation(10))
    await barrier.invalidate()
    await #expect(throws: BackendArrivalE2Lifecycle.Failure.generationChanged) {
      try await barrier.confirm(generation(10))
    }
    await barrier.stop()
  }

  @Test func failedGenerationCanRetryOnTheNextLaunch() async throws {
    let barrier = BackendArrivalE2Readiness()
    await #expect(throws: CloudFailure.unavailable) { _ = try await barrier.generation { throw CloudFailure.unavailable } }
    let selected = try generation(11)
    #expect(try await barrier.generation { try await barrier.select(selected) } == selected)
    await barrier.stop()
  }

  @Test func canceledLaunchNeverInvokesPreparation() async throws {
    let barrier = BackendArrivalE2Readiness(), release = Gate(), calls = Counter()
    let task = Task {
      await release.hold()
      return try await barrier.generation { await calls.increment() }
    }
    task.cancel(); await release.release()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(await calls.value == 0)
    await barrier.stop()
  }

  private func links(_ attachments: [String] = ["original-file"], runs: [String] = ["original-run"]) -> BackendArrivalRecords.TaskLinks {
    .init(comments: CloudValue(.array([.object([.init("id", .string("comment-original")),
      .init("value", .string("Original comment")), .init("changedAt", .number(10))])])),
      attachments: attachments, runHistory: runs)
  }

  @Test func taskLinksPreserveCommentsAttachmentAndRunIdentities() throws {
    let original = links()
    try BackendArrivalE2Tasks.validate(original)
    #expect(try BackendArrivalE2Tasks.equal(original, links()))
    #expect(try !BackendArrivalE2Tasks.equal(original, links(["different-file"])))
    #expect(try !BackendArrivalE2Tasks.equal(original, links(runs: ["different-run"])))
  }

  @Test func duplicateOrUnsafeTaskReferencesAreRefused() {
    #expect(throws: (any Error).self) { try BackendArrivalE2Tasks.validate(links(["duplicate", "duplicate"])) }
    #expect(throws: (any Error).self) { try BackendArrivalE2Tasks.validate(links(runs: [""])) }
    let invalid = BackendArrivalRecords.TaskLinks(comments: CloudValue(.object([])), attachments: [], runHistory: [])
    #expect(throws: (any Error).self) { try BackendArrivalE2Tasks.validate(invalid) }
  }

  @Test func taskReadbackCannotClaimAnUnplacedHistoryLink() async throws {
    let original = links(), reads = Counter()
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { _ in original }, ready: { _, _ in false }, readback: { _ in
      await reads.increment(); return original
    })
    #expect(try await !owner.verify("task:local:one", original))
    #expect(await reads.value == 0)
  }

  @Test func taskReadbackRequiresTheExactStoredMetadata() async throws {
    let original = links(), changed = links(runs: ["other-history"])
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { _ in original }, ready: { _, _ in true }, readback: { _ in changed })
    #expect(try await !owner.verify("task:local:one", original))
  }

  @Test func revokedConcreteTaskWriterCannotMutateRows() async throws {
    let store = BackendTaskStore(persistence: try .init(directory: URL(fileURLWithPath: "/synthetic-e2-unused"), ownership: .memory))
    try await store.start()
    let lifetime = CloudArrivalWriteLifetime(); lifetime.invalidate()
    let value = taskValue()
    await #expect(throws: CancellationError.self) {
      try await store.arrivalE2Write(value, trash: false, lifetime: lifetime)
    }
    #expect(try await store.all(includeTrash: true).isEmpty)
  }

  @Test func concreteTaskWriterReadsBackCommentsAndLinksWithoutStartingWork() async throws {
    let store = BackendTaskStore(persistence: try .init(directory: URL(fileURLWithPath: "/synthetic-e2-unused"), ownership: .memory))
    try await store.start()
    let value = taskValue()
    try await store.arrivalE2Write(value, trash: false, lifetime: CloudArrivalWriteLifetime())
    let actual = try #require(try await store.all(includeTrash: true).first)
    #expect(actual.value == value)
    #expect(actual.sessionID == nil && actual.process == "stopped")
  }

  @Test func sameGenerationReselectionCannotAcceptAnOlderReadinessTicket() async throws {
    let barrier = BackendArrivalE2Readiness()
    let selected = try generation(12)
    try await barrier.select(selected)
    let ticket = try await barrier.ticket(selected)
    await barrier.invalidate()
    try await barrier.select(selected)
    await #expect(throws: BackendArrivalE2Lifecycle.Failure.generationChanged) {
      try await barrier.confirm(selected, revision: ticket)
    }
    await barrier.stop()
  }

  private func taskValue() -> NativeRPCValue {
    .object([.init("id", .string("local:10000000-0000-4000-8000-000000000009")), .init("keyId", .string("local")),
      .init("externalTaskId", .string("10000000-0000-4000-8000-000000000009")), .init("local", .bool(true)),
      .init("title", .string("Synthetic task")), .init("project", .string("")),
      .init("process", .string("stopped")), .init("stopped", .bool(true)),
      .init("assignee", .object([.init("kind", .string("none"))])),
      .init("detail", .object([.init("comments", links().comments.raw),
        .init("attachments", .array([.string("original-file")])), .init("runHistory", .array([.string("original-run")]))]))])
  }

  @Test func sourceCaptureFailureIsReportedWithoutInventingAnEmptySet() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let ports = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in throw CloudFailure.unavailable },
      pack: { entries, _ in entries }, publish: { _ in }))
    await #expect(throws: CloudFailure.unavailable) { _ = try await ports.capture([.init(projectId: nil, kind: "tasks")]) }
    #expect(await statuses.values.last == .init(phase: .waiting, failedKinds: ["tasks"]))
    await reporter.stop()
  }

  @Test func packingFailureKeepsTheFailedKindVisible() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let ports = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in [] },
      pack: { _, _ in throw CloudFailure.secretsLocked }, publish: { _ in }))
    let entry = try entry()
    await #expect(throws: CloudFailure.secretsLocked) { _ = try await ports.pack([entry], []) }
    #expect(await statuses.values.last == .init(phase: .waiting, failedKinds: ["tasks"]))
    await reporter.stop()
  }

  @Test func publicationFailureCannotReportPublished() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let ports = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in [] },
      pack: { entries, _ in entries }, publish: { _ in throw CloudFailure.unavailable }))
    await #expect(throws: CloudFailure.unavailable) { try await ports.publish([entry()]) }
    #expect(await statuses.values.last == .init(phase: .waiting, failedKinds: ["tasks"]))
    #expect(await !statuses.values.contains { $0.phase == .published })
    await reporter.stop()
  }

  @Test func successfulPublicationDoesNotClearAnotherFailedSource() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let ports = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in throw CloudFailure.unavailable },
      pack: { entries, _ in entries }, publish: { _ in }))
    await #expect(throws: CloudFailure.unavailable) { _ = try await ports.capture([.init(projectId: nil, kind: "memory")]) }
    try await ports.publish([entry()])
    #expect(await statuses.values.last == .init(phase: .waiting, failedKinds: ["memory"]))
    await reporter.stop()
  }

  @Test func stoppedUploadReporterDoesNoOutsideWork() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }, calls = Counter()
    let ports = reporter.wrapping(.init(check: { await calls.increment() }, known: { nil }, capture: { _ in await calls.increment(); return [] },
      pack: { entries, _ in entries }, publish: { _ in await calls.increment() }))
    await reporter.stop()
    await #expect(throws: CancellationError.self) { try await ports.check() }
    await #expect(throws: CancellationError.self) { _ = try await ports.capture([]) }
    await #expect(throws: CancellationError.self) { try await ports.publish([]) }
    #expect(await calls.value == 0)
    #expect(await statuses.values.last?.phase == .stopped)
  }

  @Test func zeroRecordPublicationFailureStillNamesItsSource() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let ports = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in [] },
      pack: { entries, _ in entries }, publish: { _ in throw CloudFailure.unavailable }))
    _ = try await ports.capture([.init(projectId: nil, kind: "tasks")])
    await #expect(throws: CloudFailure.unavailable) { try await ports.publish([]) }
    #expect(await statuses.values.last == .init(phase: .waiting, failedKinds: ["tasks"]))
    await reporter.stop()
  }

  @Test func recaptureCannotClearFailureBeforePublicationAcknowledgement() async throws {
    let statuses = Statuses(), reporter = BackendArrivalE2UploadReporting { await statuses.append($0) }
    let failing = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in throw CloudFailure.unavailable },
      pack: { entries, _ in entries }, publish: { _ in }))
    await #expect(throws: CloudFailure.unavailable) { _ = try await failing.capture([.init(projectId: nil, kind: "tasks")]) }
    let succeeding = reporter.wrapping(.init(check: {}, known: { nil }, capture: { _ in [] },
      pack: { entries, _ in entries }, publish: { _ in }))
    _ = try await succeeding.capture([.init(projectId: nil, kind: "tasks")])
    #expect(await statuses.values.last?.failedKinds == ["tasks"])
    try await succeeding.publish([])
    #expect(await statuses.values.last == .init(phase: .published))
    await reporter.stop()
  }

  private func entry() throws -> ArrivalEntry {
    let payload = CloudValue(.object([.init("taskId", .string("task-one"))]))
    let bytes = try CloudWire.canonical(payload)
    return try .init(kind: "tasks", recordId: "task-one", projectId: nil, rootId: nil, versionId: "version-one", parents: [],
      originDeviceId: device, modifiedAt: 10, storageClass: .brain, keyEpoch: 1,
      platforms: [.macos], payloadType: "synthetic-task", payload: payload,
      rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
  }

  private actor Gate {
    var released = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
      if released { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
      released = true
      let pending = waiters; waiters.removeAll()
      for waiter in pending { waiter.resume() }
    }
  }
  private actor Counter {
    var value = 0
    func increment() { value += 1 }
  }
  private actor Statuses {
    var values: [BackendArrivalE2UploadReporting.Status] = []
    func append(_ status: BackendArrivalE2UploadReporting.Status) { values.append(status) }
  }
}
