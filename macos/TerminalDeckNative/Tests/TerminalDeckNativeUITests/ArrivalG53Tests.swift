import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Source-only lane: synthetic account keys and injected service ports, scratch stores only.
@MainActor
final class ArrivalG53Tests: XCTestCase {
  private nonisolated static let subject = "53000000-0000-4000-8000-000000000001"
  private nonisolated static let session = "53000000-0000-4000-8000-000000000002"
  private nonisolated static let root = Data(repeating: 53, count: 32)

  private final class State: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var active = true
    private var keyReads = 0
    func read() -> String? { lock.withLock { value } }
    func save(_ text: String?) { lock.withLock { value = text } }
    func current() -> Bool { lock.withLock { active } }
    func retire() { lock.withLock { active = false } }
    func key() -> Data { lock.withLock { keyReads += 1 }; return ArrivalG53Tests.root }
    func reads() -> Int { lock.withLock { keyReads } }
  }

  private actor Service: ArrivalHTTPPort, BackendCloudAccountHTTP {
    var requests: [String] = []
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      requests.append(request.url?.path ?? "")
      throw ArrivalFailure.unavailable
    }
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse {
      requests.append(request.url.path)
      throw ArrivalFailure.unavailable
    }
  }

  private struct Fixture: Sendable {
    let directory: URL
    let state: State
    let service: Service
    let identity: BackendCloudAccountIdentity
    let context: BackendArrivalComposition.AttachmentContext
    var engine: BackendArrivalComposition.Engine { context.engine }
    func close() async throws {
      await engine.stop()
      try FileManager.default.removeItem(at: directory)
    }
  }

  private func fixture(enabled: Bool = true, entitled: Bool = true,
    parts: (any ArrivalReceivePartPort)? = nil) async throws -> Fixture {
    let directory = Bundle(for: ArrivalG53Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g53-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let state = State(), service = Service()
    let base = try XCTUnwrap(URL(string: "https://g53.test/v1"))
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://g53.test/auth/v1",
      websiteStartURL: XCTUnwrap(URL(string: "https://g53.test/start")),
      storeAuthURL: XCTUnwrap(URL(string: "https://g53.test/auth/v1")), publishableKey: "fixture",
      deviceLabel: "G53 scratch", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { state.read() }, write: { state.save($0) }, remove: { state.save(nil) }),
      http: service, clock: { 1_000_000 })
    let claims = CloudValue(.object([
      .init("iss", .string(configuration.issuer)), .init("sub", .string(Self.subject)),
      .init("session_id", .string(Self.session)), .init("role", .string("authenticated")),
      .init("aud", .string("authenticated")), .init("iat", .number(1000)), .init("exp", .number(4600))
    ]))
    let token = "e30." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".fixture"
    try await identity.install(.init(accessToken: token, refreshToken: "synthetic-refresh", expiresAt: 4_600_000,
      user: .init(id: Self.subject, displayName: "Scratch"), capabilities: .closed))
    let device = try await identity.deviceRegistration()
    let capabilities = try caps(enabled: enabled, entitled: entitled)
    let subject = CloudSubject(issuer: configuration.issuer, sub: Self.subject)
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g53.test"]),
      subject: subject, auth: identity, http: service, discoverFromService: true,
      expectedDeviceId: device.deviceId, clock: { 1_000_000 })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: Self.session, capabilities: capabilities, transport: transport, brain: { _ in state.key() },
      local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
        read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable }), approved: { false })
    let lifetime = CloudArrivalWriteLifetime()
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
      current: { state.current() }, keyEpoch: { 1 }, disposition: { _ in .required }, writeLifetime: lifetime)
    let engine = try BackendArrivalComposition.Engine(subject: Self.subject, directory: directory,
      transport: transport, unlock: unlock, records: records, receivePartPort: parts)
    let context = BackendArrivalComposition.AttachmentContext(subject: Self.subject, device: device,
      directory: directory, capabilities: capabilities, transport: transport, engine: engine,
      lifetime: lifetime, current: { state.current() })
    return .init(directory: directory, state: state, service: service, identity: identity, context: context)
  }

  private func caps(enabled: Bool = true, entitled: Bool = true) throws -> ArrivalCapabilities {
    try .init(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: .init(1_048_576), maxParts: 100, transfersPerDevice: 2, transfersPerAccount: 4,
      openUploadsPerDevice: 2, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
      storageLimitBytes: .init(100_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
  }

  private func entry(_ id: String, kind: String = "project-folders", project: String? = nil,
    payload: CloudValue = CloudValue(.object([]))) throws -> ArrivalEntry {
    let bytes = try CloudArrivalWire.encode(payload)
    return .init(kind: kind, recordId: id, projectId: project, rootId: nil,
      versionId: UUID().uuidString.lowercased(), parents: [],
      originDeviceId: "53000000-0000-4000-8000-000000000003", modifiedAt: 100,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "g53-file", payload: payload,
      rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
  }

  private func refuses<T>(_ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await operation(); XCTFail("Unavailable authority or evidence was accepted", file: file, line: line) }
    catch { }
  }

  private actor Signals {
    var events: [String] = []
    func note(_ event: String) { events.append(event) }
  }

  private actor Latch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if opened { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() { opened = true; let pending = waiters; waiters.removeAll(); for waiter in pending { waiter.resume() } }
  }

  func testPreparationRetainsOneContentAndStageWithoutReadingSourcesOrKeys() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    try await f.engine.prepareArrivalContent(f.context)
    let one = try await f.engine.arrivalContent(), stage = try await f.engine.arrivalReceiveStage()
    try await f.engine.prepareArrivalContent(f.context)
    let two = try await f.engine.arrivalContent(), sameStage = try await f.engine.arrivalReceiveStage()
    XCTAssertTrue(one === two)
    XCTAssertTrue(stage === sameStage)
    XCTAssertEqual(f.state.reads(), 0)
    let requests = await f.service.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testConcurrentFactoryPreparationUsesTheSameRetainedObjects() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    async let first: Void = f.engine.prepareArrivalContent(f.context)
    async let second: Void = f.engine.prepareArrivalContent(f.context)
    _ = try await (first, second)
    let one = try await f.engine.arrivalContent()
    try await f.engine.prepareArrivalContent(f.context)
    let two = try await f.engine.arrivalContent()
    XCTAssertTrue(one === two)
  }

  func testUnpreparedEngineRefusesBothSharedAccessors() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    await refuses { try await f.engine.arrivalContent() }
    await refuses { try await f.engine.arrivalReceiveStage() }
    XCTAssertEqual(f.state.reads(), 0)
  }

  func testOffAndFreePreparationAreInert() async throws {
    // Expanded: off paid; enabled free; off free.
    for (enabled, entitled) in [(false, true), (true, false), (false, false)] {
      let f = try await fixture(enabled: enabled, entitled: entitled)
      await refuses { try await f.engine.prepareArrivalContent(f.context) }
      await refuses { try await f.engine.arrivalReceiveStage() }
      XCTAssertEqual(f.state.reads(), 0)
      let calls = await f.service.requests
      XCTAssertTrue(calls.isEmpty)
      try await f.close()
    }
  }

  func testPreparationRefusesForeignEngineDirectoryAndAccount() async throws {
    // Expanded: wrong engine, wrong directory, wrong subject, replacement account lifetime.
    let f = try await fixture(), other = try await fixture()
    addTeardownBlock { try await f.close(); try await other.close() }
    let c = f.context
    let alternatives: [BackendArrivalComposition.AttachmentContext] = [
      .init(subject: c.subject, device: c.device, directory: c.directory, capabilities: c.capabilities,
        transport: c.transport, engine: other.engine, lifetime: c.lifetime, current: c.current),
      .init(subject: c.subject, device: c.device, directory: c.directory.appendingPathComponent("wrong"), capabilities: c.capabilities,
        transport: c.transport, engine: f.engine, lifetime: c.lifetime, current: c.current),
      .init(subject: "53000000-0000-4000-8000-000000000099", device: c.device, directory: c.directory,
        capabilities: c.capabilities, transport: c.transport, engine: f.engine, lifetime: c.lifetime, current: c.current)
    ]
    for context in alternatives { await refuses { try await f.engine.prepareArrivalContent(context) } }
    try await f.engine.prepareArrivalContent(c)
    let replacement = BackendArrivalComposition.AttachmentContext(subject: c.subject, device: c.device, directory: c.directory,
      capabilities: c.capabilities, transport: c.transport, engine: f.engine, lifetime: .init(), current: c.current)
    await refuses { try await f.engine.prepareArrivalContent(replacement) }
    let held = try await f.engine.arrivalContent()
    try await f.engine.prepareArrivalContent(c)
    let preserved = try await f.engine.arrivalContent()
    XCTAssertTrue(held === preserved)
  }

  func testAccountRetirementAndAttachmentStopRefusePreviouslyObtainedStage() async throws {
    // Expanded: account switched; attachment lifetime retired while account remains current.
    for retireAccount in [true, false] {
      let f = try await fixture()
      try await f.engine.prepareArrivalContent(f.context)
      let stage = try await f.engine.arrivalReceiveStage()
      let bytes = Data("retained original".utf8)
      let original = ArrivalPinnedRangeStage.Original(sourceId: "g53-source", originalId: "g53-original",
        rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .brain, keyEpoch: 1)
      let id = try await stage.begin(original)
      try await stage.accept(stageId: id, offset: 0, bytes: bytes)
      if retireAccount { f.state.retire() } else { f.context.lifetime.invalidate() }
      await refuses { try await f.engine.prepareArrivalContent(f.context) }
      // The same account lifetime belongs to the final real stage write, not only a pre-read check.
      if retireAccount { await f.engine.stop() }
      await refuses { try await stage.finish(stageId: id) }
      try await f.close()
    }
  }

  func testAcceptedRangesReplayAndIndependentlyVerifyExactOriginal() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    try await f.engine.prepareArrivalContent(f.context)
    let stage = try await f.engine.arrivalReceiveStage()
    let bytes = Data((0..<8193).map { UInt8($0 % 251) })
    let original = ArrivalPinnedRangeStage.Original(sourceId: "g53-ranges", originalId: "original-ranges-1",
      rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .brain, keyEpoch: 1)
    let id = try await stage.begin(original)
    try await stage.accept(stageId: id, offset: 0, bytes: bytes.prefix(4096))
    try await stage.accept(stageId: id, offset: 0, bytes: bytes.prefix(4096))
    try await stage.accept(stageId: id, offset: 4096, bytes: bytes.dropFirst(4096))
    let verified = try await stage.finish(stageId: id)
    XCTAssertEqual(verified, original)
    let reopened = try await stage.read(stageId: id, offset: 4090, maximumBytes: 32)
    XCTAssertEqual(reopened, bytes.subdata(in: 4090..<4122))
  }

  func testRangeMismatchAndIncompleteOriginalCannotFinish() async throws {
    // Expanded: incomplete accepted material; wrong claimed hash; conflicting replay.
    for scenario in 0..<3 {
      let f = try await fixture()
      try await f.engine.prepareArrivalContent(f.context)
      let stage = try await f.engine.arrivalReceiveStage(), bytes = Data("range material".utf8)
      let original = ArrivalPinnedRangeStage.Original(sourceId: "g53-invalid", originalId: "invalid-\(scenario)",
        rawBytes: Int64(bytes.count), rawSha256: scenario == 1 ? String(repeating: "0", count: 64) : CloudSecretsCrypto.hash(bytes),
        storageClass: .brain, keyEpoch: 1)
      let id = try await stage.begin(original)
      if scenario == 0 { try await stage.accept(stageId: id, offset: 0, bytes: bytes.prefix(2)) }
      else { try await stage.accept(stageId: id, offset: 0, bytes: bytes) }
      if scenario == 2 {
        await refuses { try await stage.accept(stageId: id, offset: 0, bytes: Data(repeating: 8, count: bytes.count)) }
      } else { await refuses { try await stage.finish(stageId: id) } }
      try await stage.abandon(stageId: id)
      try await f.close()
    }
  }

  func testEngineStopDrainsItsStageAndRemainsTerminal() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    try await f.engine.prepareArrivalContent(f.context)
    let stage = try await f.engine.arrivalReceiveStage()
    let id = try await stage.begin(.init(sourceId: "g53-stop", originalId: "g53-stop-original", rawBytes: 0,
      rawSha256: CloudSecretsCrypto.hash(Data()), storageClass: .brain, keyEpoch: 1))
    async let first: Void = f.engine.stop()
    async let second: Void = f.engine.stop()
    _ = await (first, second)
    await refuses { try await stage.read(stageId: id, offset: 0, maximumBytes: 1) }
    await refuses { try await f.engine.arrivalContent() }
    await refuses { try await f.engine.prepareArrivalContent(f.context) }
  }

  func testOldEngineStopLeavesAnotherEnginesRangesUsable() async throws {
    let old = try await fixture(), new = try await fixture()
    addTeardownBlock { try await old.close(); try await new.close() }
    try await old.engine.prepareArrivalContent(old.context)
    try await new.engine.prepareArrivalContent(new.context)
    await old.engine.stop()
    let stage = try await new.engine.arrivalReceiveStage()
    let original = ArrivalPinnedRangeStage.Original(sourceId: "g53-new", originalId: "g53-current", rawBytes: 0,
      rawSha256: CloudSecretsCrypto.hash(Data()), storageClass: .brain, keyEpoch: 1)
    let id = try await stage.begin(original), result = try await stage.finish(stageId: id)
    XCTAssertEqual(result, original)
    XCTAssertTrue(new.context.lifetime.isActive)
  }

  private actor EvidenceOwner {
    var coverage: BackendArrivalDelegatedEvidence.Coverage = .failed(code: "unactivated")
    var reads = 0
    func facts() -> [BackendArrivalDelegatedEvidence.Fact] {
      reads += 1
      return [.init(sourceId: "g53-owner", kind: "code", projectId: "project-a", coverage: coverage)]
    }
    func ready(root: String) { coverage = .complete(items: 0, bytes: 0, root: root) }
  }

  func testEngineRetainsActualFailedAndTrueZeroEvidenceAcrossSourceReady() async throws {
    let f = try await fixture(), owner = EvidenceOwner()
    addTeardownBlock { try await f.close() }
    try await f.engine.attach(.init(id: "g53-evidence", event: { type in
      if type == "sources.ready" { try await owner.ready(root: ArrivalWholeSetProof.records([]).root) }
    }).withArrivalEvidence { await owner.facts() })
    let before = try await f.engine.arrivalEvidence(expectedSourceIds: ["g53-owner"])
    guard let beforeFact = before.first, case .failed(let code) = beforeFact.coverage else { return XCTFail("Unactivated owner became complete") }
    XCTAssertEqual(code, "unactivated")
    // Key refresh can fail independently; the later owner must still get its activation event.
    await refuses { try await f.engine.event("sources.ready") }
    let after = try await f.engine.arrivalEvidence(expectedSourceIds: ["g53-owner"])
    guard let afterFact = after.first, case .complete(let items, let bytes, _) = afterFact.coverage else { return XCTFail("True zero was not retained") }
    XCTAssertEqual(items, 0)
    XCTAssertEqual(bytes, 0)
    let reads = await owner.reads
    XCTAssertEqual(reads, 2)
  }

  func testExpectedDelegationClosureRejectsAbsentOwner() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    await refuses { try await f.engine.arrivalEvidence(expectedSourceIds: ["unactivated-owner"]) }
    let empty = try await f.engine.arrivalEvidence(expectedSourceIds: [])
    XCTAssertTrue(empty.isEmpty)
  }

  func testDuplicateDelegatedPartitionCannotBeAcknowledgedAcrossContributions() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    for id in ["one", "two"] {
      try await f.engine.attach(.init(id: "evidence-" + id).withArrivalEvidence {
        [.init(sourceId: "collision", kind: "code", projectId: "project-a", coverage: .complete(items: 0, bytes: 0,
          root: try ArrivalWholeSetProof.records([]).root))]
      })
    }
    await refuses { try await f.engine.arrivalEvidence(expectedSourceIds: ["collision"]) }
  }

  func testEvidenceReadCannotCompleteAfterAttachmentSetChanges() async throws {
    let f = try await fixture(), entered = Latch(), release = Latch()
    addTeardownBlock { try await f.close() }
    try await f.engine.attach(.init(id: "held-evidence").withArrivalEvidence {
      await entered.open(); await release.wait()
      return [.init(sourceId: "held", kind: "code", projectId: nil,
        coverage: .complete(items: 0, bytes: 0, root: try ArrivalWholeSetProof.records([]).root))]
    })
    let read = Task { try await f.engine.arrivalEvidence(expectedSourceIds: ["held"]) }
    await entered.wait()
    try await f.engine.attach(.init(id: "late-owner"))
    await release.open()
    await refuses { try await read.value }
  }

  func testSourceReadyContinuesAfterEarlierOwnerFails() async throws {
    let f = try await fixture(), signals = Signals()
    addTeardownBlock { try await f.close() }
    try await f.engine.attach(.init(id: "failed-owner", event: { _ in throw ArrivalFailure.unavailable }))
    try await f.engine.attach(.init(id: "late-owner", event: { await signals.note($0) }))
    await refuses { try await f.engine.event("sources.ready") }
    let events = await signals.events
    XCTAssertEqual(events, ["sources.ready"])
  }

  func testSourcesReadyRefreshesCurrentKeyFactsWithoutASecondDiscoveryProbe() async throws {
    let f = try await fixture(), refreshes = Signals()
    addTeardownBlock { try await f.close() }
    let capabilities = try caps()
    await f.engine.unlock.bindCapabilityRefresh {
      await refreshes.note("fresh-authenticated-answer")
      return .available(capabilities)
    }
    try await f.engine.event("sources.ready")
    let refreshed = await refreshes.events, paths = await f.service.requests
    XCTAssertEqual(refreshed, ["fresh-authenticated-answer"])
    XCTAssertTrue(paths.isEmpty)
  }

  func testOwnedAttachmentStopWaitsAndRunsOnceForConcurrentStops() async throws {
    let f = try await fixture(), entered = Latch(), release = Latch(), signals = Signals()
    addTeardownBlock { try await f.close() }
    try await f.engine.attach(.init(id: "subscription", stop: {
      await signals.note("unsubscribe")
      await entered.open(); await release.wait()
      await signals.note("drained")
    }))
    let first = Task { await f.engine.stop() }
    await entered.wait()
    let second = Task { await f.engine.stop(); await signals.note("second-returned") }
    await release.open()
    await first.value; await second.value
    let events = await signals.events
    XCTAssertEqual(events, ["unsubscribe", "drained", "second-returned"])
  }

  private func capturePorts(_ events: Signals, projects: [String]? = [],
    snapshot: @escaping @Sendable (String?, String) async throws -> ArrivalSourceSnapshot) -> BackendArrivalSourceRuntime.CapturePorts {
    .init(subject: Self.subject, check: {}, projects: { await events.note("registry"); return projects }, snapshot: snapshot)
  }

  private func snapshot(_ entries: [ArrivalEntry], complete: Bool = true) -> ArrivalSourceSnapshot {
    .init(scanComplete: complete, entries: AsyncThrowingStream { continuation in
      for entry in entries { continuation.yield(entry) }
      continuation.finish()
    })
  }

  func testCaptureUsesActualRegisteredProjectsAndRejectsMissingRegistry() async throws {
    let events = Signals(), value = try entry("project-original", project: "registered-a")
    let complete = snapshot([value]), zero = snapshot([])
    let ports = capturePorts(events, projects: ["registered-a"]) { project, _ in project == nil ? zero : complete }
    let result = try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: value.kind)], scope: nil, ports: ports)
    XCTAssertEqual(result, [value])
    let missing = capturePorts(events, projects: nil) { _, _ in XCTFail("Missing root was enumerated"); return zero }
    await refuses { try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: value.kind)], scope: nil, ports: missing) }
  }

  func testIncompleteFailedAndTrueZeroSnapshotsStayDistinct() async throws {
    // Expanded: true zero; incomplete zero; failed root.
    let events = Signals(), zero = snapshot([]), incomplete = snapshot([], complete: false)
    for scenario in 0..<3 {
      let ports = capturePorts(events) { _, _ in
        if scenario == 2 { throw ArrivalReceiveFailure.diskIO }
        return scenario == 0 ? zero : incomplete
      }
      if scenario == 0 {
        let result = try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: nil, ports: ports)
        XCTAssertTrue(result.isEmpty)
      } else {
        await refuses { try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: nil, ports: ports) }
      }
    }
  }

  func testCaptureRefusesForeignKindAndProjectInsteadOfRelabellingAnOriginal() async throws {
    // Expanded: wrong kind; wrong project.
    let events = Signals()
    let values = try [entry("wrong-kind", kind: "memory"), entry("wrong-project", kind: "code", project: "outside")]
    for value in values {
      let cut = snapshot([value])
      let ports = capturePorts(events) { _, _ in cut }
      await refuses { try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: nil, ports: ports) }
    }
  }

  func testRetiredAccountCannotReadNextEntryAfterSuspendedSourceSnapshot() async throws {
    let state = State(), entered = Latch(), release = Latch()
    let value = try entry("late-original", kind: "code"), cut = snapshot([value])
    let ports = BackendArrivalSourceRuntime.CapturePorts(subject: Self.subject,
      check: { guard state.current() else { throw CancellationError() } }, projects: { [] }, snapshot: { _, _ in
        await entered.open(); await release.wait(); return cut
      })
    let capture = Task { try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: nil, ports: ports) }
    await entered.wait(); state.retire(); await release.open()
    await refuses { try await capture.value }
  }

  func testUnreconstructableScopeRefusesBeforeRegistryOrOwnerRead() async throws {
    let events = Signals(), zero = snapshot([])
    let scope = BackendArrivalB10Scope(subject: Self.subject, revision: "original-grant-revision",
      rpc: .init(caller: .page, ownerID: "limited-ai"), projects: ["project-a"], folders: ["/scratch/project-a"], providers: [])
    let ports = capturePorts(events) { _, _ in XCTFail("Unreconstructable grant reached owner"); return zero }
    await refuses { try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: scope, ports: ports) }
    let calls = await events.events
    XCTAssertTrue(calls.isEmpty)
  }

  func testWrongAccountScopeCannotEnterActualSourceQueue() async throws {
    let f = try await fixture(), events = Signals()
    addTeardownBlock { try await f.close() }
    let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { [] },
      capture: { _ in await events.note("capture"); return [] }, pack: { entries, _ in entries }, publish: { _ in }))
    try await f.engine.bindSourceBatch(batch)
    let scope = BackendArrivalB10Scope(subject: "53000000-0000-4000-8000-000000000099", revision: "foreign",
      rpc: .init(caller: .page, ownerID: "foreign"), projects: nil, folders: nil, providers: nil)
    await refuses { try await f.engine.sourceChanged("code", scope: scope) }
    let calls = await events.events
    XCTAssertTrue(calls.isEmpty)
  }

  func testReplayRequeriesLateSourceKindsInsteadOfItsConstructionSnapshot() async throws {
    let f = try await fixture(), events = Signals(), hold = Latch()
    addTeardownBlock { await hold.open(); try await f.close() }
    let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { [] }, capture: { changes in
      for kind in changes.map(\.kind).sorted() { await events.note(kind) }
      return []
    }, pack: { entries, _ in entries }, publish: { _ in }), sleep: { _ in await hold.wait() })
    try await f.engine.bindSourceBatch(batch)
    try await BackendArrivalSourceRuntime.replay(f.context, batch: batch)
    await batch.retry()
    let first = await events.events
    XCTAssertFalse(first.contains("code"))
    let owner = SnapshotOwner(entries: [])
    try await f.engine.attach(.init(id: "late-code", sourceKinds: ["code"], source: owner))
    try await BackendArrivalSourceRuntime.replay(f.context, batch: batch)
    await batch.retry()
    let second = await events.events
    XCTAssertTrue(second.contains("code"))
  }

  private actor SnapshotOwner: ArrivalSourcePort {
    let entries: [ArrivalEntry]
    init(entries: [ArrivalEntry]) { self.entries = entries }
    func snapshot(projectId: String?, kind: String) -> ArrivalSourceSnapshot {
      .init(scanComplete: true, entries: AsyncThrowingStream { continuation in
        for entry in entries where entry.projectId == projectId && entry.kind == kind { continuation.yield(entry) }
        continuation.finish()
      })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data {
      let bytes = try CloudArrivalWire.encode(entry.payload)
      guard entries.contains(entry), offset.value <= bytes.count else { throw ArrivalFailure.identityMismatch }
      return bytes.subdata(in: Int(offset.value)..<min(bytes.count, Int(offset.value) + maximumBytes))
    }
  }

  func testFailedKindRetryPreservesKnownOriginalsAndNeverInventsDeleteIntent() async throws {
    let known = try entry("known-head", kind: "code"), fresh = try entry("fresh", kind: "rules")
    let owner = BatchOwner(known: [known], fresh: fresh), hold = Latch()
    let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { await owner.known }, capture: {
      try await owner.capture($0)
    }, pack: { entries, _ in entries }, publish: { try await owner.publish($0) }), sleep: { _ in await hold.wait() })
    await batch.changed(.init(projectId: nil, kind: "code"))
    await batch.changed(.init(projectId: nil, kind: "rules"))
    await batch.retry()
    let failed = await batch.failures, initial = await owner.known
    XCTAssertNotNil(failed["code"])
    XCTAssertTrue(initial.contains(known))
    await owner.ready()
    await batch.retry()
    let final = await owner.known, failures = await batch.failures
    XCTAssertTrue(final.contains(known))
    XCTAssertTrue(final.contains(fresh))
    XCTAssertTrue(failures.isEmpty)
    await batch.stop(); await hold.open()
  }

  private actor BatchOwner {
    var known: [ArrivalEntry]
    let fresh: ArrivalEntry
    private var activated = false
    init(known: [ArrivalEntry], fresh: ArrivalEntry) { self.known = known; self.fresh = fresh }
    func ready() { activated = true }
    func capture(_ changes: Set<ArrivalSourceChange>) throws -> [ArrivalEntry] {
      if changes.contains(where: { $0.kind == "code" }) {
        guard activated else { throw ArrivalFailure.unavailable }
        return known.filter { $0.kind == "code" }
      }
      return [fresh]
    }
    func publish(_ entries: [ArrivalEntry]) throws {
      known = try CloudArrivalAccountCatalog.union(known: known, observed: entries, intent: nil,
        deviceId: "53000000-0000-4000-8000-000000000003")
    }
  }

  func testNestedAbsentAndOffDiscoveryHaveNoFallbackProbeOrEngineFactory() async throws {
    // Expanded: absent nested field; explicitly off; free account.
    for scenario in 0..<3 {
      let f = try await fixture(), events = Signals()
      let answer: CloudValue
      if scenario == 0 { answer = CloudValue(.object([])) }
      else {
        let capability = try caps(enabled: scenario != 1, entitled: scenario != 2)
        answer = CloudValue(.object([.init("arrival", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(capability)))]))
      }
      let composition = BackendArrivalComposition(transport: f.context.transport, current: { true }, makeEngine: { _, _ in
        await events.note("factory"); return f.engine
      }, capabilityAnswer: { await events.note("capabilities"); return answer })
      let state = try await composition.discover()
      XCTAssertEqual(state, .legacy)
      _ = try await composition.discover()
      let calls = await events.events, paths = await f.service.requests
      XCTAssertEqual(calls, ["capabilities"])
      XCTAssertTrue(paths.isEmpty)
      await composition.stop(); try await f.close()
    }
  }

  func testEnabledNestedDiscoveryConstructsAndRetainsTheOneEngine() async throws {
    let f = try await fixture(), events = Signals()
    addTeardownBlock { try await f.close() }
    let answer = CloudValue(.object([.init("arrival", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(f.context.capabilities)))]))
    let composition = BackendArrivalComposition(transport: f.context.transport, current: { f.state.current() }, makeEngine: { _, _ in
      await events.note("factory"); return f.engine
    }, capabilityAnswer: { await events.note("shared-answer"); return answer })
    _ = try await composition.discover()
    _ = try await composition.discover()
    let engine = await composition.engine, calls = await events.events
    XCTAssertTrue(engine === f.engine)
    XCTAssertEqual(calls, ["shared-answer", "factory"])
    try await f.engine.event("sources.ready")
    let refreshed = await events.events, paths = await f.service.requests
    XCTAssertEqual(refreshed, ["shared-answer", "factory", "shared-answer"])
    XCTAssertTrue(paths.isEmpty)
    await composition.stop()
  }

  func testDiscoveryAccountSwitchAfterSharedAnswerNeverConstructsEngine() async throws {
    let f = try await fixture(), events = Signals(), entered = Latch(), release = Latch()
    addTeardownBlock { try await f.close() }
    let answer = CloudValue(.object([.init("arrival", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(f.context.capabilities)))]))
    let composition = BackendArrivalComposition(transport: f.context.transport, current: { f.state.current() }, makeEngine: { _, _ in
      await events.note("factory"); return f.engine
    }, capabilityAnswer: { await entered.open(); await release.wait(); return answer })
    let discovering = Task { try await composition.discover() }
    await entered.wait(); f.state.retire(); await release.open()
    await refuses { try await discovering.value }
    let calls = await events.events
    XCTAssertTrue(calls.isEmpty)
    await composition.stop()
  }

  func testManualBinContributionDoesNotEnterToolsOrSourceEvidence() async throws {
    let f = try await fixture(), events = Signals()
    addTeardownBlock { try await f.close() }
    try await f.engine.attach(.init(id: "person-only-bin", manual: .init(owners: {
      await events.note("bin"); return [:]
    }, contents: { await events.note("bin"); return [] }, open: { _, _ in await events.note("bin"); return nil })))
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .key) },
      knownFolder: { _, _ in throw ArrivalFailure.unavailable }, session: { _, _ in .null },
      runnableProject: { _, _ in throw ArrivalFailure.unavailable }, rpc: { _ in .init(caller: .page, ownerID: "ai") },
      authorize: { _, _, _, _, _, _ in XCTFail("Read-only contribution asked for approval") }, record: { _, _, _, _ in })
    let definitions = try await f.engine.routes.toolDefinitions(access: access)
    let evidence = try await f.engine.arrivalEvidence(expectedSourceIds: [])
    XCTAssertTrue(definitions.isEmpty)
    XCTAssertTrue(evidence.isEmpty)
    let calls = await events.events
    XCTAssertTrue(calls.isEmpty)
  }

  private func servingScope(allowCancellation: Bool = false, _ operation: @escaping @Sendable (BackendArrivalB10Scope, BackendMCPCancellation,
    BackendArrivalComposition.Engine) async throws -> Void) async throws {
    // Reuse the retained scratch native-graph fixture, not another implementation of authority.
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let context = f.context, joins = f.production.joins
    let cancellation = BackendMCPCancellation()
    let native = BackendMCPCallContext(sessionID: "g53-call", machineID: "", projectRoot: nil, attended: false,
      allowedTools: ["fixture.g53.source"], allowedTiers: [.read, .act, .alter], cancellation: cancellation)
    let keys = BackendDeckCoreSecurityAccessKeys(directory: f.directory.appendingPathComponent("serving-keys"))
    let created = try await keys.create(.object([.init("name", .string("G53 fixture")), .init("level", .string("full")),
      .init("folders", .array([.string(f.directory.path)]))]))
    let keyId = try XCTUnwrap(created["view"]["id"].string)
    let caller = await keys.caller(id: keyId, nameAtArrival: "G53 fixture", via: "this-mac")
    let table = BackendDeckCoreSecurityCallerTable()
    let registration = try await table.set(token: String(repeating: "5", count: 64),
      grant: .init(identity: "g53-authenticated-registration", attended: false, tools: native.allowedTools,
        cancellation: cancellation, caller: { caller }, keyID: keyId, via: "this-mac"))
    let matched = await table.match(authorization: "Bearer " + String(repeating: "5", count: 64))
    let grant = try XCTUnwrap(matched)
    let core = BackendDeckCoreSecurityCallContext(native: native, caller: caller, callID: UUID().uuidString,
      attended: false, granted: native.allowedTools, sessionLimits: .object([]), now: { 100 },
      startedByCopilot: { _ in false }, noteStarted: { _ in })
    try await joins.authenticated(grant: grant, cancellation: cancellation) {
      do {
        _ = try await joins.invokeNative(tool: "fixture.g53.source", handler: { call, arguments in
          let rpc = try await f.authority.rpc(call)
          try await f.authority.authorize(call, tool: "fixture.g53.source", arguments: arguments, tier: .act, sentence: "Retry")
          let commit = try f.authority.arrivalB10Commit(call, rpc: rpc, caller: caller)
          let revision = try BackendArrivalB10CallerScope.revision(identity: grant.identity, caller: caller,
            tools: grant.tools, native: call, limits: core.sessionLimits)
          let scope = BackendArrivalB10Scope(subject: context.shared.subject, revision: revision, rpc: rpc,
            projects: [], folders: caller.folders, providers: [], currentGrant: commit, projectFolders: [:])
          try await operation(scope, cancellation, context.shared.engine)
          return .value(.null)
        }, arguments: .object([]), context: core)
      } catch is CancellationError {
        if !allowCancellation || !cancellation.isCancelled { XCTFail("Unexpected serving-call cancellation") }
      } catch { XCTFail("Scratch serving authority refused new G53 case: \(error)") }
    }
    _ = await table.revoke(registration)
  }

  func testOriginalScopedRPCRevisionAndSelectionsSurviveTheActualQueue() async throws {
    let hold = Latch(), events = Signals()
    try await servingScope { scope, _, engine in
      let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { [] }, capture: { _ in
        guard let queued = BackendArrivalSourceBatch.retryScope else {
          XCTFail("Scoped work became account-wide"); throw ArrivalFailure.unavailable
        }
        try scope.requireSame(queued)
        XCTAssertEqual(queued.rpc.requestID, scope.rpc.requestID)
        XCTAssertEqual(queued.revision, scope.revision)
        XCTAssertEqual(queued.folders, scope.folders)
        XCTAssertEqual(queued.projects, scope.projects)
        XCTAssertEqual(queued.providers, scope.providers)
        await events.note("original-scope")
        return []
      }, pack: { entries, _ in entries }, publish: { _ in XCTFail("True zero cannot invent a publication") }),
        scoped: .init(known: { _ in [] }, pack: { entries, _, _ in entries },
          publish: { _, _ in XCTFail("True zero cannot invent a publication") }), sleep: { _ in await hold.wait() })
      try await engine.bindSourceBatch(batch)
      try await engine.sourceChanged("code", scope: scope)
      await batch.retry()
      await batch.stop()
    }
    await hold.open()
    let calls = await events.events
    XCTAssertEqual(calls, ["original-scope"])
  }

  func testRevokedOriginalGrantCannotReadAnOwnerAfterTheQueueWait() async throws {
    let hold = Latch(), events = Signals()
    try await servingScope(allowCancellation: true) { scope, cancellation, engine in
      let batch = BackendArrivalSourceBatch(ports: .init(check: {}, known: { [] }, capture: { _ in
        await events.note("owner-read"); return []
      }, pack: { entries, _ in entries }, publish: { _ in await events.note("mutation") }), scoped: .init(known: { _ in [] },
        pack: { entries, _, _ in entries }, publish: { _, _ in await events.note("mutation") }), sleep: { _ in await hold.wait() })
      try await engine.bindSourceBatch(batch)
      try await engine.sourceChanged("code", scope: scope)
      cancellation.cancel()
      await batch.retry()
      await batch.stop()
    }
    await hold.open()
    let calls = await events.events
    XCTAssertTrue(calls.isEmpty)
  }

  func testRestrictedCapturePassesOriginalScopeBeforeAnyRootEnumeration() async throws {
    let events = Signals()
    try await servingScope { scope, _, _ in
      let ports = BackendArrivalSourceRuntime.CapturePorts(subject: scope.subject, check: {}, projects: {
        XCTFail("A restricted retry enumerated the account registry"); return nil
      }, snapshot: { project, kind in
        let inherited = try XCTUnwrap(BackendArrivalSourceBatch.retryScope)
        try scope.requireSame(inherited)
        XCTAssertNil(project)
        XCTAssertEqual(kind, "code")
        await events.note("scoped-owner")
        return .init(scanComplete: true, entries: AsyncThrowingStream { $0.finish() })
      })
      let captured = try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
        try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: scope, ports: ports)
      }
      XCTAssertTrue(captured.isEmpty)
    }
    let calls = await events.events
    XCTAssertEqual(calls, ["scoped-owner"])
  }

  func testCommonContentRetainsAndReadsActualOwnerOriginalBytes() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    let value = try entry("authored-original", payload: CloudValue(.object([.init("body", .string("original bytes"))])))
    let owner = SnapshotOwner(entries: [value])
    try await f.engine.attach(.init(id: "actual-original", sourceKinds: [value.kind], source: owner))
    try await f.engine.prepareArrivalContent(f.context)
    let content = try await f.engine.arrivalContent()
    let original = try await content.retain(entry: value) { offset, maximum in
      try await owner.read(entry: value, offset: .init(offset), maximumBytes: maximum)
    }
    XCTAssertEqual(original.rawSha256, value.rawSha256)
    XCTAssertEqual(original.rawBytes, value.rawBytes.value)
    let bytes = try await content.read(original, offset: 0, maximumBytes: 4096)
    XCTAssertEqual(bytes, try CloudArrivalWire.encode(value.payload))
    try await content.registerAuthored(entry: value, original: original)
    let same = try await f.engine.arrivalContent()
    XCTAssertTrue(content === same)
  }

  private actor CatalogParts: ArrivalReceiveMeasuredPartPort {
    let key: CloudPublicJWK
    private var bundles: [String: ArrivalSealedBundle] = [:]
    init(key: CloudPublicJWK) { self.key = key }
    func add(_ bundle: ArrivalSealedBundle) { bundles[bundle.descriptor.bundleId] = bundle }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let bundle = bundles[bundleId] else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      try Task.checkCancellation()
      guard partNumber == 1, let bundle = bundles[descriptor.bundleId], bundle.descriptor == descriptor else {
        throw ArrivalFailure.checksumMismatch
      }
      return bundle.ciphertext
    }
    func downloadMeasured(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> ArrivalReceiveDownload {
      let start = DispatchTime.now().uptimeNanoseconds
      let bytes = try download(descriptor: descriptor, partNumber: partNumber)
      let end = DispatchTime.now().uptimeNanoseconds
      return .init(bytes: bytes, elapsedNanoseconds: end > start ? end - start : nil)
    }
  }
  private actor IndexBytes {
    var bytes = Data()
    func accept(_ bytes: Data) { self.bytes = bytes }
  }
  private func signedIndex(_ entries: [ArrivalEntry], signing: P256.Signing.PrivateKey,
    parts: CatalogParts, subject: String = ArrivalG53Tests.subject, generation: Int64 = 1, members: [ArrivalIndexMember] = []) async throws -> ArrivalIndexAnswer {
    let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: Set(entries.map(\.kind)), complete: true)
    let counter = try ArrivalCounter(generation)
    let header = ArrivalIndexHeader(projectId: nil, generation: counter, parentGenerations: [try .init(generation - 1)],
      scanComplete: true, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    var material = try CloudArrivalWire.encode(header) + Data([10])
    for entry in CloudArrivalAccountCatalog.ordered(entries) { material += try CloudArrivalWire.encode(entry) + Data([10]) }
    let data = material, sink = IndexBytes()
    let descriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "catalog",
      storageClass: .brain, keyEpoch: 1, createdBy: "53000000-0000-4000-8000-000000000003", createdAt: 100,
      format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: Self.root,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
        guard offset <= data.count else { throw ArrivalFailure.invalidLayout }
        return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, bytes in await sink.accept(bytes) })
    await parts.add(.init(descriptor: descriptor, ciphertext: await sink.bytes))
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: try .init(generation - 1), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "unsigned", members: members)
    let signature = CloudSecretsCrypto.encode(try signing.signature(for:
      CloudArrivalWire.indexSignatureMessage(subject: subject, request: request)).rawRepresentation)
    return .init(requestId: request.requestId, generation: counter, descriptorHash: request.descriptorHash,
      indexBundleIds: request.indexBundleIds, inventory: inventory, createdBy: descriptor.createdBy,
      signature: signature, members: members, publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation),
      committedAt: 200)
  }

  private struct Projection: ArrivalPlacementProjectionPort {
    let root: URL
    func destination(entry: ArrivalEntry) -> ArrivalPlacementDestination { .init(root: root, segments: [entry.recordId]) }
    func project(entry: ArrivalEntry, original: Read, write: Write) throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String { throw ArrivalReceiveFailure.unsupportedPlacement }
  }
  private struct PlacementOwner: ArrivalPlacementOwnerPort {
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      // This is the injected scratch file writer. Both final fences enclose the actual rename/readback.
      try account.withMutation { try attachment.withMutation(operation) }
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      CloudSecretsCrypto.hash(try Data(contentsOf: destination)) == entry.rawSha256
    }
  }

  func testAuthenticatedOrdinaryCatalogReachesActualPlacementWithoutProtectedRoot() async throws {
    let signing = P256.Signing.PrivateKey()
    let parts = CatalogParts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let f = try await fixture(parts: parts), signals = Signals()
    addTeardownBlock { try await f.close() }
    let value = try entry("ordinary-file"), answer = try await signedIndex([value], signing: signing, parts: parts)
    let destination = f.directory.appendingPathComponent("placed")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: destination),
      owner: PlacementOwner(account: f.context.lifetime, attachment: .init()))
    try await f.engine.attach(.init(id: "ordinary-writer", placementKinds: [value.kind], payloadTypes: [value.payloadType],
      placement: placement, catalog: { _, result in await signals.note(result == nil ? "metadata" : "placement") }))
    let result = try await f.engine.receive(answer, projectId: nil)
    XCTAssertEqual(result.receipts.count, 1)
    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(value.recordId)), try CloudArrivalWire.encode(value.payload))
    let events = await signals.events, cut = await f.engine.catalogClassCut
    XCTAssertEqual(events, ["metadata", "placement"])
    XCTAssertEqual(cut?.ordinaryEntries, [value])
    XCTAssertTrue(cut?.protectedVerified == true)
  }

  func testForeignPublicationCannotReplacePreviouslyVerifiedOrdinaryHead() async throws {
    let signing = P256.Signing.PrivateKey()
    let parts = CatalogParts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let f = try await fixture(parts: parts)
    addTeardownBlock { try await f.close() }
    let value = try entry("known-ordinary"), answer = try await signedIndex([value], signing: signing, parts: parts)
    _ = try await f.engine.receive(answer, projectId: nil)
    let foreign = try await signedIndex([value], signing: signing, parts: parts,
      subject: "53000000-0000-4000-8000-000000000099", generation: 2)
    await refuses { try await f.engine.receive(foreign, projectId: nil) }
    let catalog = await f.engine.catalog
    XCTAssertEqual(catalog?.generation, answer.generation)
    XCTAssertEqual(catalog?.entries, [value])
  }

  func testBothFinalPlacementFencesRejectCancellationAfterBytesWereStaged() async throws {
    // Expanded: account cancellation; attachment-only cancellation.
    for cancelAccount in [true, false] {
      let f = try await fixture(), attachment = CloudArrivalWriteLifetime()
      let destination = f.directory.appendingPathComponent("fenced")
      try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
      let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: destination),
        owner: PlacementOwner(account: f.context.lifetime, attachment: attachment))
      let value = try entry("fenced-original")
      try await placement.stage(entry: value)
      try await placement.write(entry: value, offset: .zero, bytes: CloudArrivalWire.encode(value.payload))
      if cancelAccount { f.context.lifetime.invalidate() } else { attachment.invalidate() }
      await refuses { try await placement.verifyAndCommit(entry: value) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent(value.recordId).path))
      try await f.close()
    }
  }


  private actor Reports {
    var values: [ArrivalProgressReport] = []
    func accept(_ report: ArrivalProgressReport) -> ArrivalProgressAccepted {
      values.append(report)
      return .init(requestId: report.requestId, accepted: true, reportSeq: report.reportSeq, asOf: 300)
    }
  }
  private func samples(_ f: Fixture, reports: Reports, parts: CatalogParts) -> BackendArrivalTransferSamples {
    let file = f.directory.appendingPathComponent("progress-journal")
    let reporter = BackendArrivalW7Progress(subject: Self.subject, deviceId: f.context.device.deviceId,
      lifetime: f.context.lifetime, ports: .init(check: { try f.context.lifetime.check() },
        fetch: { _, _, _ in XCTFail("A transfer event must not fetch whole-account progress"); throw ArrivalFailure.unavailable },
        presentation: { _ in .init() }, sign: {
          CloudSecretsCrypto.encode(try await f.identity.signDevicePayload($0))
        }, submit: { await reports.accept($0) }, save: { try $0.write(to: file, options: .atomic) },
        load: { FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil }, now: { 300 },
        descriptor: { try await parts.descriptor(bundleId: $0) }))
    return .init(reporter: reporter, lifetime: f.context.lifetime)
  }

  func testActualReceiverTransfersReachTheSingleSignedSampleReporter() async throws {
    let signing = P256.Signing.PrivateKey()
    let parts = CatalogParts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let f = try await fixture(parts: parts), reports = Reports()
    addTeardownBlock { try await f.close() }
    let source = try entry("sampled-ordinary"), bytes = try CloudArrivalWire.encode(source.payload)
    let manifest = ArrivalManifestSlice(entryId: source.recordId, versionId: source.versionId, fileOffset: .zero,
      partOffset: .zero, length: source.rawBytes, sha256: source.rawSha256)
    let bundle = try await CloudArrivalBundle(context: .init(subject: Self.subject, projectId: source.projectId, kind: source.kind,
      storageClass: source.storageClass, keyEpoch: source.keyEpoch, createdBy: source.originDeviceId, createdAt: 100)).seal(
        manifest: [manifest], rootKey: Self.root, signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
        read: { offset, maximum in bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum)) })
    await parts.add(bundle)
    let slice = ArrivalSlice(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero,
      length: source.rawBytes, sha256: source.rawSha256)
    let value = ArrivalEntry(kind: source.kind, recordId: source.recordId, projectId: source.projectId, rootId: nil,
      versionId: source.versionId, parents: source.parents, originDeviceId: source.originDeviceId, modifiedAt: source.modifiedAt,
      storageClass: source.storageClass, keyEpoch: source.keyEpoch, platforms: source.platforms, path: nil,
      payloadType: source.payloadType, payload: source.payload, rawBytes: source.rawBytes, rawSha256: source.rawSha256, slices: [slice])
    let answer = try await signedIndex([value], signing: signing, parts: parts,
      members: [.init(bundleId: bundle.descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash(bundle.descriptor))])
    try await f.engine.attach(.init(id: "unverified-placement", placementKinds: [value.kind], payloadTypes: [value.payloadType], placement: WrongReceipt()))
    try await f.engine.bindTransferSamples(samples(f, reports: reports, parts: parts))
    let result = try await f.engine.receive(answer, projectId: nil)
    XCTAssertTrue(result.receipts.isEmpty)
    XCTAssertEqual(result.retained.count, 1)
    let submitted = await reports.values
    XCTAssertFalse(submitted.isEmpty)
    XCTAssertTrue(submitted.contains { $0.sample.transferredBytes.value > 0 && $0.sample.activeMilliseconds > 0 })
    XCTAssertTrue(submitted.allSatisfy { $0.direction == "download" && $0.generation == answer.generation })
    XCTAssertTrue(submitted.allSatisfy { $0.rows.allSatisfy { $0.arrivedItems.value == 0 } })
  }

  func testSampleBindingIsExclusiveAndStoppedAccountCannotReport() async throws {
    let signing = P256.Signing.PrivateKey()
    let parts = CatalogParts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let f = try await fixture(parts: parts), reports = Reports()
    addTeardownBlock { try await f.close() }
    let answer = try await signedIndex([entry("retained-sample")], signing: signing, parts: parts)
    let sink = samples(f, reports: reports, parts: parts)
    try await f.engine.bindTransferSamples(sink)
    await refuses { try await f.engine.bindTransferSamples(sink) }
    _ = try await f.engine.receive(answer, projectId: nil)
    let selected = await f.engine.catalog
    let index = try XCTUnwrap(selected)
    let before = await reports.values.count
    await f.engine.stop()
    await refuses { try await sink.report(generation: index.generation, index: index, result: nil) }
    let after = await reports.values.count
    XCTAssertEqual(after, before)
  }

  private actor WrongReceipt: ArrivalPlacementPort {
    var committed = 0
    func stage(entry: ArrivalEntry) { }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) { }
    func verifyAndCommit(entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      committed += 1
      return .init(recordId: "foreign-original", versionId: entry.versionId, rawSha256: entry.rawSha256,
        normalizedSha256: entry.normalizedSha256)
    }
    func abandon(entry: ArrivalEntry) { }
  }

  func testWrongOriginalReceiptStaysWaitingRatherThanBecomingPhysicalEvidence() async throws {
    let signing = P256.Signing.PrivateKey()
    let parts = CatalogParts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let f = try await fixture(parts: parts), writer = WrongReceipt()
    addTeardownBlock { try await f.close() }
    let value = try entry("expected-original"), answer = try await signedIndex([value], signing: signing, parts: parts)
    try await f.engine.attach(.init(id: "wrong-receipt", placementKinds: [value.kind], payloadTypes: [value.payloadType],
      placement: writer))
    let result = try await f.engine.receive(answer, projectId: nil)
    XCTAssertTrue(result.receipts.isEmpty)
    XCTAssertEqual(result.retained.count, 1)
    let selected = await f.engine.catalog
    let index = try XCTUnwrap(selected)
    XCTAssertFalse(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result))
  }


  func testAllDisjointEvidenceContributionsRemainAvailableAtTheOneEngine() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    let root = try ArrivalWholeSetProof.records([]).root
    for (source, kind) in [("source-code", "code"), ("source-folders", "project-folders"), ("source-keys", "keys")] {
      try await f.engine.attach(.init(id: source).withArrivalEvidence {
        [.init(sourceId: source, kind: kind, projectId: nil, coverage: .complete(items: 0, bytes: 0, root: root))]
      })
    }
    let facts = try await f.engine.arrivalEvidence(expectedSourceIds: ["source-code", "source-folders", "source-keys"])
    XCTAssertEqual(Set(facts.map(\.sourceId)), ["source-code", "source-folders", "source-keys"])
    XCTAssertEqual(Set(facts.map(\.kind)), ["code", "project-folders", "keys"])
  }

  func testAcceptedPrefixSurvivesAReopenedScratchStage() async throws {
    let f = try await fixture()
    addTeardownBlock { try await f.close() }
    try await f.engine.prepareArrivalContent(f.context)
    let initial = try await f.engine.arrivalReceiveStage()
    let bytes = Data("restart preserves accepted original slices".utf8)
    let original = ArrivalPinnedRangeStage.Original(sourceId: "restart-source", originalId: "restart-original",
      rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .brain, keyEpoch: 1)
    let id = try await initial.begin(original)
    try await initial.accept(stageId: id, offset: 0, bytes: bytes.prefix(7))
    // No drain stands in for a crash: reopen the durable handle using the same account's real unlock.
    let unlock = await f.engine.unlock
    let reopened = try ArrivalPinnedRangeStage(directory: f.directory.appendingPathComponent("ranges", isDirectory: true),
      subject: Self.subject, unlock: unlock, lifetime: f.context.lifetime)
    try await reopened.accept(stageId: id, offset: 0, bytes: bytes.prefix(7))
    try await reopened.accept(stageId: id, offset: 7, bytes: bytes.dropFirst(7))
    let verified = try await reopened.finish(stageId: id)
    XCTAssertEqual(verified, original)
    await reopened.drain()
  }

  func testRevocationWhileScopedOwnerIsSuspendedDiscardsItsSnapshot() async throws {
    let entered = Latch(), release = Latch()
    try await servingScope(allowCancellation: true) { scope, cancellation, _ in
      let ports = BackendArrivalSourceRuntime.CapturePorts(subject: scope.subject, check: {},
        projects: { XCTFail("Restricted capture reached account registry"); return nil }, snapshot: { _, _ in
          await entered.open(); await release.wait()
          return .init(scanComplete: true, entries: AsyncThrowingStream { $0.finish() })
        })
      let task = Task {
        try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
          try await BackendArrivalSourceRuntime.capture([.init(projectId: nil, kind: "code")], scope: scope, ports: ports)
        }
      }
      await entered.wait(); cancellation.cancel(); await release.open()
      do { _ = try await task.value; XCTFail("Revoked original RPC accepted the suspended snapshot") }
      catch { }
    }
  }


  func testCompatibleEngineRevokesRecordWriterBeforeAwaitingAttachmentDrain() async throws {
    let f = try await fixture(), entered = Latch(), release = Latch()
    addTeardownBlock { try await f.close() }
    // The compatible initializer has no prepared content context to invalidate for it.
    try await f.engine.attach(.init(id: "held-detach", stop: {
      await entered.open(); await release.wait()
    }))
    let stopping = Task { await f.engine.stop() }
    await entered.wait()
    XCTAssertFalse(f.context.lifetime.isActive)
    await release.open()
    await stopping.value
  }

}
