import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

/// Written only. All stores, identities, receipts and execution ports below are synthetic.
@MainActor
final class ArrivalG82Tests: XCTestCase {
  private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Int] = [:]
    func hit(_ key: String) { lock.withLock { values[key, default: 0] += 1 } }
    func count(_ key: String) -> Int { lock.withLock { values[key, default: 0] } }
  }
  private actor Gate {
    private var entered = false
    private var released = false
    private var entries: [CheckedContinuation<Void, Never>] = []
    private var exits: [CheckedContinuation<Void, Never>] = []
    func enter() async {
      entered = true
      let waiting = entries
      entries.removeAll()
      for waiter in waiting { waiter.resume() }
      if !released { await withCheckedContinuation { exits.append($0) } }
    }
    func wait() async { if !entered { await withCheckedContinuation { entries.append($0) } } }
    func release() {
      released = true
      let waiting = exits
      exits.removeAll()
      for waiter in waiting { waiter.resume() }
    }
  }
  private actor Outbox: CloudOutboxPort {
    private(set) var operations: [CloudOperation] = []
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) -> CloudLocalReceipt {
      self.operations += operations
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1)
    }
    func coverage(sourceId: String) throws -> CloudCoverage { throw CloudFailure.unavailable }
    func flush() -> [CloudReceipt] { [] }
    func restoreProgress() throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
    func contextReady(projectId: String) throws -> CloudContextReady { throw CloudFailure.unavailable }
    func register(adapter: any CloudDomainAdapter) throws { throw CloudFailure.unavailable }
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func pull() -> [CloudImportReceipt] { [] }
    func setPaused(_ paused: Bool) {}
  }
  private final class Permit: BackendArrivalBackgroundLaunchPermit, @unchecked Sendable {
    let lifetime = CloudArrivalWriteLifetime()
    let probe = Probe()
    func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      try lifetime.withMutation { probe.hit("launch"); return try operation() }
    }
  }
  private actor Claims: BackendArrivalBackgroundClaimsV2 {
    let probe: Probe
    private var generation = 0
    private var held: BackendArrivalBackgroundLeaseV2?
    private var expiresAt: Int64?
    init(_ probe: Probe) { self.probe = probe }
    func wire(_ operation: ArrivalBackgroundOperation, _ body: CloudValue) throws -> CloudValue {
      let raw = body.raw
      let request = try raw["requestId"].requireString("requestId", nonempty: true)
      var answer = NativeRPCValue.object([.init("v", .number(2)), .init("requestId", .string(request))])
      switch operation {
      case .claim:
        let result = try claim(itemId: raw["itemId"].requireString("itemId"),
          deviceId: raw["deviceId"].requireString("deviceId"), requestId: request,
          definitionHash: raw["definitionHash"].requireString("definitionHash"),
          generation: raw["generation"].requireString("generation"))
        guard case .acquired(let lease, let since, let expiry, let renew, let generation) = result else {
          throw ArrivalFailure.invalidWire
        }
        let receipt = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(lease))
        answer = answer.setting("acquired", .bool(true)).setting("lease", receipt.raw)
          .setting("since", .number(Double(since))).setting("expiresAt", .number(Double(expiry)))
          .setting("renewAfterMs", .number(Double(renew))).setting("generation", .string(generation))
      case .renew, .isCurrent, .release:
        let lease = try JSONDecoder().decode(BackendArrivalBackgroundLeaseV2.self,
          from: CloudWire.canonical(CloudValue(raw["lease"])))
        switch operation {
        case .release:
          let result = try release(lease, requestId: request, generation: raw["generation"].requireString("generation"))
          answer = answer.setting("released", .bool(result.released)).setting("generation", .string(result.generation))
        case .renew, .isCurrent:
          let result: BackendArrivalBackgroundObservationV2
          if case .renew = operation {
            result = try renew(lease, requestId: request, generation: raw["generation"].requireString("generation"))
          } else { result = isCurrent(lease, requestId: request) }
          answer = answer.setting("current", .bool(result.current)).setting("generation", .string(result.generation))
            .setting("expiresAt", result.expiresAt.map { .number(Double($0)) } ?? .null)
            .setting("renewAfterMs", result.renewAfterMs.map { .number(Double($0)) } ?? .null)
        case .claim: throw ArrivalFailure.invalidWire
        }
      }
      return CloudValue(answer)
    }
    func claim(itemId: String, deviceId: String, requestId: String, definitionHash: String,
      generation: String) throws -> BackendArrivalBackgroundClaimV2 {
      probe.hit("claimV2")
      guard generation == String(self.generation) else { throw BackendArrivalB8Failure.changed }
      self.generation += 1
      let now = CloudSyncBytes.now()
      let lease = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(), itemId: itemId,
        deviceId: deviceId, requestId: requestId, definitionHash: definitionHash, fence: "9007199254740993")
      held = lease
      expiresAt = now + 180_000
      return .acquired(lease: lease, since: now, expiresAt: now + 180_000,
        renewAfterMs: 30_000, generation: String(self.generation))
    }
    func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) throws -> BackendArrivalBackgroundObservationV2 {
      probe.hit("renewV2")
      guard held == lease, generation == String(self.generation) else { throw BackendArrivalB8Failure.changed }
      self.generation += 1
      expiresAt = CloudSyncBytes.now() + 180_000
      return .init(current: true, expiresAt: expiresAt, renewAfterMs: 30_000,
        generation: String(self.generation), running: nil)
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
      requestId: String) -> BackendArrivalBackgroundObservationV2 {
      probe.hit("currentV2")
      return .init(current: held == lease, expiresAt: held == lease ? expiresAt : nil,
        renewAfterMs: held == lease ? 30_000 : nil, generation: String(generation), running: nil)
    }
    func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) throws -> BackendArrivalBackgroundReleaseV2 {
      probe.hit("releaseV2")
      guard held == lease, generation == String(self.generation) else { throw BackendArrivalB8Failure.changed }
      self.generation += 1
      held = nil
      expiresAt = nil
      return .init(released: true, generation: String(self.generation))
    }
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) throws -> BackendArrivalBackgroundClaim {
      probe.hit("legacy"); throw BackendArrivalB8Failure.accountClaimUnavailable
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) throws -> Bool {
      probe.hit("legacy"); throw BackendArrivalB8Failure.accountClaimUnavailable
    }
    func release(_ lease: BackendArrivalBackgroundLease) throws {
      probe.hit("legacy"); throw BackendArrivalB8Failure.accountClaimUnavailable
    }
  }
  private struct Execution: BackendArrivalBackgroundExecutionV2 {
    let probe: Probe
    func executableAvailable(_ executable: String, cwd: String) -> Bool { true }
    func portsAvailable(_ ports: [Int]) -> Bool { true }
    func start(_ invocation: BackendArrivalBackgroundInvocation,
      lease: BackendArrivalBackgroundLease) throws -> BackendArrivalBackgroundStart {
      probe.hit("legacy"); throw BackendArrivalB8Failure.ownerUnavailable
    }
    func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) throws -> BackendArrivalBackgroundStart {
      probe.hit("unboundStart"); throw BackendArrivalB8Failure.ownerUnavailable
    }
    func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) { probe.hit("confirmedExit") }
  }

  private struct Auth: CloudAuthenticationPort {
    let subject: String
    let device: CloudDeviceRegistration
    func credentials() -> CloudAuthSession {
      .init(accessToken: "synthetic-token", refreshToken: "synthetic-refresh", expiresAt: 5_000,
        user: .init(id: subject, displayName: "Synthetic"), capabilities: .closed)
    }
    func deviceRegistration() -> CloudDeviceRegistration { device }
    func signRequest(method: String, pathAndQuery: String, body: Data,
      timestamp: Int64, requestId: String) -> CloudRequestProof {
      .init(deviceId: device.deviceId, time: timestamp, requestId: requestId, signature: "synthetic:" + pathAndQuery)
    }
  }
  private actor DiscoveryService: ArrivalHTTPPort {
    private(set) var paths: [String] = []
    let reply: @Sendable (URLRequest) throws -> ArrivalHTTPResponse
    init(reply: @escaping @Sendable (URLRequest) throws -> ArrivalHTTPResponse) { self.reply = reply }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      guard let path = request.url?.path, path == "/v1/capabilities",
        request.value(forHTTPHeaderField: "X-TD-Signature") == "synthetic:" + path else {
        throw ArrivalFailure.invalidWire
      }
      paths.append(path)
      return try reply(request)
    }
  }

  @MainActor private final class Rig {
    // Reuse the existing scratch composition fixture; no existing test or assertion is edited.
    let base: ArrivalB10CompositionTests.Fixture
    let running: NativeCloudBrainRegistration.Running
    let wave: NativeArrivalWaveContext
    let task: BackendTaskStore
    let home: URL
    var sources: NativeArrivalRetainedSources?
    init(enabled: Bool = true, entitled: Bool = true, taskPresent: Bool = true) async throws {
      base = try await .init(enabled: enabled, entitled: entitled,
        directory: Bundle(for: ArrivalG82Tests.self).bundleURL.deletingLastPathComponent()
          .appendingPathComponent("arrival-g82-" + UUID().uuidString))
      let directory = base.directory.resolvingSymlinksInPath()
      home = directory.appendingPathComponent("home")
      task = BackendTaskStore(persistence: try .init(directory: directory.appendingPathComponent("tasks"), ownership: .exclusive))
      try await task.start()
      let records = NativeCloudRecordsLive(registry: BackendPROJRegistry(fileURL: directory.appendingPathComponent("projects.json")), roster: nil, defaultProvider: { "claude" },
        projectsChanged: {}, agentsChanged: {}, taskStore: taskPresent ? task : nil)
      let originalDevice = base.context.shared.device
      let device = CloudDeviceRegistration(deviceId: UUID().uuidString.lowercased(), label: "Synthetic",
        platform: .macos, appVersion: "fixture", signPublicJwk: originalDevice.signPublicJwk,
        wrapPublicJwk: originalDevice.wrapPublicJwk)
      let shared = BackendArrivalComposition.AttachmentContext(subject: base.context.shared.subject,
        device: device, directory: base.context.shared.directory, capabilities: base.context.shared.capabilities,
        transport: base.context.shared.transport, engine: base.context.shared.engine,
        lifetime: base.context.shared.lifetime, current: { true })
      wave = .init(shared: shared, identity: base.context.identity,
        configuration: base.context.configuration, dataRoot: directory, recordOwners: records,
        secretOwners: nil, owners: base.context.owners)
      let hash = NativeCloudApplication.subjectHash(issuer: wave.configuration.issuer, userId: wave.shared.subject)
      let account = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: wave.shared.device.deviceId)
      try await task.cloudAttach(account)
      let content = try CloudSyncContent(subject: wave.shared.subject, epoch: 1, keyProvider: { _ in Data(repeating: 7, count: 32) })
      running = .init(context: .init(engine: Outbox(), deviceId: wave.shared.device.deviceId,
        subjectHash: hash, dataRoot: directory, displayName: "Synthetic", records: records, content: content))
    }
    func activateTaskWriter() async throws {
      let hash = NativeCloudApplication.subjectHash(issuer: wave.configuration.issuer, userId: wave.shared.subject)
      let account = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: wave.shared.device.deviceId)
      let directory = wave.dataRoot
      let taskRecords = try CloudBrainAgentsStore(directory: directory.appendingPathComponent("cloud/" + hash + "/kinds"),
        account: account, clock: .service { 1_800_000_000_000 })
      let taskOwner = BackendCloudKindsTasks(store: task, projects: { [] })
      taskOwner.configureDeleteRule(gate: { true }, macNames: { _ in "Synthetic" }, serviceTime: { 1_800_000_000_000 })
      _ = try taskOwner.adapter(store: taskRecords, account: account,
        origins: CloudBrainRecordOrigins(cloudFolder: directory.appendingPathComponent("cloud"), account: hash))
    }
    func owners() async throws -> NativeArrivalRetainedSources {
      let made = try await running.arrivalSourceOwners(wave, home: home)
      sources = made
      return made
    }
    func close() async throws {
      if let sources {
        await running.arrivalDetachSources(lifetime: wave.shared.lifetime, generation: sources.generation)
      }
      await task.cloudDetach()
      try await task.stop()
      try await base.close()
    }
  }
  private func rig(enabled: Bool = true, entitled: Bool = true, taskPresent: Bool = true) async throws -> Rig {
    let rig = try await Rig(enabled: enabled, entitled: entitled, taskPresent: taskPresent)
    addTeardownBlock { try await rig.close() }
    return rig
  }
  private func fails(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected refusal", file: file, line: line) }
    catch { XCTAssertFalse(String(describing: type(of: error)).isEmpty, file: file, line: line) }
  }
  private nonisolated static func definition() throws -> BackendArrivalBackgroundDefinition {
    try .init(itemId: "routine-fixture", name: "Fixture", platform: "macos", program: .init(toolId: "fixture"),
      args: [], cwd: PortablePath(anchor: .home))
  }
  private nonisolated static func lease() -> BackendArrivalBackgroundLeaseV2 {
    .init(leaseId: "82000000-0000-4000-8000-000000000001", itemId: "routine-fixture",
      deviceId: "82000000-0000-4000-8000-000000000002", requestId: "82000000-0000-4000-8000-000000000003",
      definitionHash: String(repeating: "a", count: 64), fence: "9007199254740993")
  }
  private nonisolated static func links() -> BackendArrivalRecords.TaskLinks {
    .init(comments: CloudValue(.array([.object([.init("id", .string("original-comment")), .init("body", .string("Original text"))])])),
      attachments: ["uploaded-original-file"], runHistory: ["original-run-file"])
  }
  private nonisolated static func operation() throws -> CloudOperation {
    let value = CloudValue(.object([.init("title", .string("Original"))]))
    let revision = "82000000-0000-4000-8000-000000000004"
    return .init(v: 1, opId: revision, originDevice: lease().deviceId, domain: "tasks", entityId: "task-original",
      revision: revision, parents: ["82000000-0000-4000-8000-000000000005"], kind: .put,
      source: .init(sourceId: "task-store", recordId: "local:original"), createdAt: 1_800_000_000_000,
      payload: value, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(value)))
  }
  private nonisolated static func history(_ category: BackendArrivalHistory.Category, complete: Bool = true,
    items: Int = 0, probe: Probe = Probe()) -> BackendArrivalB7HistoryOwner {
    .init(categories: [category], inventory: {
      probe.hit("inventory")
      return .init(entries: [], coverage: [.init(category: category, items: items, complete: complete)])
    }, filesVerified: { _ in true }, mergeRetaining: { _ in throw ArrivalFailure.unavailable },
      verify: { _ in false }, removal: { _ in throw ArrivalFailure.unavailable },
      changes: { AsyncThrowingStream { $0.finish() } })
  }

  // Expanded cases: 1
  func testActualPathArchiveAndTaskOwnersAreRetainedOnce() async throws {
    let rig = try await rig(), first = try await rig.owners(), second = try await rig.owners()
    XCTAssertTrue(first.paths === second.paths)
    XCTAssertTrue(first.archive === second.archive)
    XCTAssertTrue(first.task === rig.task && second.task === rig.task)
    let retained = try BackendCloudBrainPaths.arrivalRetained(subject: .init(issuer: rig.wave.configuration.issuer,
      sub: rig.wave.shared.subject), deviceId: rig.wave.shared.device.deviceId)
    XCTAssertTrue(retained === first.paths)
    XCTAssertEqual(first.archive.subjectHash, NativeCloudApplication.subjectHash(issuer: rig.wave.configuration.issuer,
      userId: rig.wave.shared.subject))
  }

  // Expanded cases: 3
  func testOffFreeAndAbsentOwnerDoNotConstructAnArchive() async throws {
    for mode in 0..<3 {
      let rig = try await rig(enabled: mode != 0, entitled: mode != 1, taskPresent: mode != 2)
      await fails { _ = try await rig.owners() }
      let folder = rig.wave.dataRoot.appendingPathComponent("cloud")
      XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
  }

  // Expanded cases: 1
  func testDifferentAccountLifetimeCannotBorrowRetainedOwners() async throws {
    let rig = try await rig(), sources = try await rig.owners()
    await fails { _ = try await rig.running.arrivalBindingOwners(subjectHash: rig.base.context.configuration.issuer,
      lifetime: rig.wave.shared.lifetime) }
    let hash = NativeCloudApplication.subjectHash(issuer: rig.wave.configuration.issuer, userId: rig.wave.shared.subject)
    await fails { _ = try await rig.running.arrivalBindingOwners(subjectHash: hash, lifetime: .init()) }
    XCTAssertNoThrow(try sources.generation.check())
  }

  // Expanded cases: 2
  func testAccountAndAttachmentRetirementRefuseSourceAccess() async throws {
    for account in [true, false] {
      let rig = try await rig(), sources = try await rig.owners()
      if account { rig.wave.shared.lifetime.invalidate() } else { sources.generation.invalidate() }
      await fails { _ = try await rig.owners() }
    }
  }

  // Expanded cases: 1
  func testOldDetachCannotRetireAnotherAccountGraph() async throws {
    let old = try await rig(), newer = try await rig()
    let first = try await old.owners(), second = try await newer.owners()
    await newer.running.arrivalDetachSources(lifetime: old.wave.shared.lifetime, generation: first.generation)
    let stillCurrent = try await newer.owners()
    XCTAssertTrue(stillCurrent.paths === second.paths)
    XCTAssertTrue(stillCurrent.task === second.task)
    XCTAssertNoThrow(try second.generation.check())
  }

  // Expanded cases: 1
  func testExactDetachRevokesOnlyItsOwnGeneration() async throws {
    let rig = try await rig(), sources = try await rig.owners()
    await rig.running.arrivalDetachSources(lifetime: rig.wave.shared.lifetime, generation: sources.generation)
    XCTAssertThrowsError(try sources.generation.check())
    XCTAssertNoThrow(try rig.wave.shared.lifetime.check())
    await fails { _ = try await rig.running.arrivalTaskLinkSupplier(lifetime: rig.wave.shared.lifetime) }
  }

  // Expanded cases: 1
  func testUnactivatedProductionAccessorsRefuseActualStores() async throws {
    let rig = try await rig()
    await fails { _ = try await rig.base.production.arrivalConversationArchive(rig.wave) }
    await fails { _ = try await rig.base.production.arrivalPathOwner(rig.wave) }
    XCTAssertThrowsError(try rig.base.production.arrivalTaskStore(rig.wave))
    XCTAssertThrowsError(try rig.base.production.arrivalHootChatStore(rig.wave))
  }

  // Expanded cases: 1
  func testBindingRequiresTheExactAccountEngineAndRetiresSynchronously() async throws {
    let first = try await rig(), other = try await rig(), sources = try await first.owners()
    let binding = NativeArrivalProductionBinding(context: first.wave, running: first.running,
      sources: sources, hoot: nil)
    XCTAssertNoThrow(try binding.require(first.wave))
    XCTAssertThrowsError(try binding.require(other.wave))
    binding.stop()
    XCTAssertThrowsError(try binding.require(first.wave))
    XCTAssertNoThrow(try other.wave.shared.lifetime.check())
  }

  // Expanded cases: 1
  func testNativeInstallsRealTaskLinkSupplierWithoutFabricatingUnknownOriginal() async throws {
    let rig = try await rig()
    _ = try await rig.owners()
    try await rig.wave.shared.engine.prepareArrivalContent(rig.wave.shared)
    try await rig.activateTaskWriter()
    try await rig.running.arrivalInstallTaskLinks(rig.wave.shared)
    let supplier = try await rig.running.arrivalTaskLinkSupplier(lifetime: rig.wave.shared.lifetime)
    try await supplier.check()
    // An unknown original must stay unavailable, rather than manufacture an empty link set.
    XCTAssertThrowsError(try supplier.original(Self.operation()))
    let tasks = try await rig.task.all()
    XCTAssertTrue(tasks.isEmpty)
  }

  // Expanded cases: 1
  func testNativeLinkWrapperPreservesOriginalCommentsUploadedFilesAndRuns() async throws {
    let probe = Probe(), operation = try Self.operation(), expected = Self.links()
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { actual in
      guard actual == operation else { throw CloudFailure.versionChanged }
      probe.hit("capture"); return expected
    }, ready: { _, links in try BackendArrivalE2Tasks.equal(links, expected) }, readback: { _ in expected })
    let bound = NativeArrivalTaskLinkBinding.bind(owner, account: .init(), attachment: .init())
    let actual = try bound.original(operation)
    XCTAssertTrue(try BackendArrivalE2Tasks.equal(actual, expected))
    let verified = try await bound.verify("local:original", expected)
    XCTAssertTrue(verified)
    XCTAssertEqual(probe.count("capture"), 1)
  }

  // Expanded cases: 1
  func testWrongOriginalCannotFallBackToTodaysTaskLinks() async throws {
    let expected = try Self.operation()
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { operation in
      guard operation == expected else { throw CloudFailure.versionChanged }
      return Self.links()
    }, ready: { _, _ in true }, readback: { _ in Self.links() })
    let bound = NativeArrivalTaskLinkBinding.bind(owner, account: .init(), attachment: .init())
    let wrong = CloudOperation(v: expected.v, opId: UUID().uuidString.lowercased(), originDevice: expected.originDevice,
      domain: expected.domain, entityId: expected.entityId, revision: UUID().uuidString.lowercased(), parents: [],
      kind: .put, source: expected.source, createdAt: expected.createdAt, payload: expected.payload, payloadHash: expected.payloadHash)
    XCTAssertThrowsError(try bound.original(wrong))
  }

  // Expanded cases: 1
  func testReadbackCannotEchoAReadyReceiptForDifferentFiles() async throws {
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { _ in Self.links() }, ready: { _, _ in true },
      readback: { _ in .init(comments: Self.links().comments, attachments: [], runHistory: Self.links().runHistory) })
    let bound = NativeArrivalTaskLinkBinding.bind(owner, account: .init(), attachment: .init())
    let verified = try await bound.verify("local:original", Self.links())
    XCTAssertFalse(verified)
  }

  // Expanded cases: 2
  func testRevocationAcrossLinkDeliveryDoesNotReachReadback() async throws {
    for revokeAccount in [true, false] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), gate = Gate(), probe = Probe()
      let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { _ in Self.links() }, ready: { _, _ in
        await gate.enter(); return true
      }, readback: { _ in probe.hit("readback"); return Self.links() })
      let bound = NativeArrivalTaskLinkBinding.bind(owner, account: account, attachment: attachment)
      let work = Task { try await bound.verify("local:original", Self.links()) }
      await gate.wait()
      if revokeAccount { account.invalidate() } else { attachment.invalidate() }
      await gate.release()
      await fails { _ = try await work.value }
      XCTAssertEqual(probe.count("readback"), 0)
    }
  }

  // Expanded cases: 1
  func testRevokedCaptureDoesNotCallTheOriginalOwner() throws {
    let account = CloudArrivalWriteLifetime(), probe = Probe()
    let owner = BackendArrivalE2Tasks.Links(check: {}, capture: { _ in probe.hit("capture"); return Self.links() },
      ready: { _, _ in true }, readback: { _ in Self.links() })
    let bound = NativeArrivalTaskLinkBinding.bind(owner, account: account, attachment: .init())
    account.invalidate()
    XCTAssertThrowsError(try bound.original(Self.operation()))
    XCTAssertEqual(probe.count("capture"), 0)
  }

  // Expanded cases: 1
  func testManagedRoutineReceivesTheSameFullLeaseAndPhysicalPermit() async throws {
    let lease = Self.lease(), permit = Permit(), probe = Probe(), definition = try Self.definition()
    let result = try await NativeArrivalB8Background.managedV2(definition, request: "retained-original-version",
      lease: lease, permit: permit, restore: { received, request, actual, physical in
        guard received == definition, request == "retained-original-version", actual == lease,
          let same = physical as? Permit, same === permit else { throw BackendArrivalB8Failure.changed }
        try physical.withLaunch { probe.hit("run") }
        return .init(outcome: .running(runId: "owned-task-run"), fenceAndConfirmExit: { probe.hit("exit") })
      })
    let managed = try XCTUnwrap(result), exit = try XCTUnwrap(managed.fenceAndConfirmExit)
    XCTAssertEqual(managed.outcome, .running(runId: "owned-task-run"))
    try await exit()
    XCTAssertEqual(probe.count("run"), 1)
    XCTAssertEqual(probe.count("exit"), 1)
    XCTAssertEqual(permit.probe.count("launch"), 1)
  }

  // Expanded cases: 1
  func testManagedRunningWithoutRealExitConfirmationIsUnavailable() async throws {
    await fails {
      _ = try await NativeArrivalB8Background.managedV2(Self.definition(), request: "original", lease: Self.lease(),
        permit: Permit(), restore: { _, _, _, _ in .init(outcome: .running(runId: "unconfirmed"), fenceAndConfirmExit: nil) })
    }
  }

  // Expanded cases: 2
  func testManagedWaitingAndUnknownDefinitionsDoNotAcquireAnotherClaim() async throws {
    for known in [true, false] {
      let permit = Permit()
      let result = try await NativeArrivalB8Background.managedV2(Self.definition(), request: "original", lease: Self.lease(),
        permit: permit, restore: { _, _, _, _ in
          known ? .init(outcome: .waiting(.disabled), fenceAndConfirmExit: nil) : nil
        })
      if known { XCTAssertEqual(result?.outcome, .waiting(.disabled)) } else { XCTAssertNil(result) }
      XCTAssertEqual(permit.probe.count("launch"), 0)
    }
  }

  // Expanded cases: 1
  func testV2W6LaunchKeepsFenceOperationIdentityAndPermitUntilConfirmedUnstarted() async throws {
    let probe = Probe(), claims = Claims(probe), definition = try Self.definition()
    let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: local, current: {})
    let client = try BackendArrivalBackgroundAccountClient(deviceId: Self.lease().deviceId,
      current: { try account.check() }, wire: { try await claims.wire($0, $1) })
    addTeardownBlock { await client.stop() }
    let original = UUID().uuidString.lowercased()
    let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: home.path)],
      tool: { _ in "/synthetic/never-spawn" })
    let ports = BackendArrivalBackground.PortsV2(definitions: { [definition] }, paths: { paths }, authorize: { _ in true },
      secret: { _ in nil }, lease: client, execution: Execution(probe: probe), changed: { _ in })
    let background = try BackendArrivalW6Background.backgroundV2(deviceId: Self.lease().deviceId, ports: ports,
      fence: fence, launch: { _, lease, permit, actualFence in
        guard lease.itemId == definition.itemId, lease.fence == "9007199254740993",
          lease.requestId != original, UUID(uuidString: lease.requestId) != nil,
          lease.definitionHash == CloudSyncBytes.hash(try CloudWire.canonical(definition)),
          actualFence.account === account else { throw BackendArrivalB8Failure.changed }
        return try permit.withLaunch { probe.hit("launch"); return .notStarted }
      })
    _ = try await background.restored(itemId: definition.itemId, requestId: original)
    XCTAssertEqual(probe.count("launch"), 1)
    XCTAssertEqual(probe.count("claimV2"), 1)
    XCTAssertEqual(probe.count("releaseV2"), 1)
    XCTAssertEqual(probe.count("legacy"), 0)
    XCTAssertEqual(probe.count("unboundStart"), 0)
  }

  // Expanded cases: 1
  func testNativeV2FactoryIsInertForMissingEnabledAccountTransport() async throws {
    let rig = try await rig(enabled: false)
    await fails { _ = try await NativeArrivalBackgroundClaimBinding.make(rig.wave) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: rig.wave.dataRoot.appendingPathComponent("cloud").path))
  }

  // Expanded cases: 3
  func testHistoryDistinguishesTrueZeroFromFailedAndIncorrectCoverage() async throws {
    for mode in 0..<3 {
      let owner = Self.history(.deployRun, complete: mode != 1, items: mode == 2 ? 1 : 0)
      let combined = try NativeArrivalB8Background.historyOwners([owner], check: {})
      if mode == 0 {
        let inventory = try await combined.inventory()
        XCTAssertTrue(inventory.entries.isEmpty)
        XCTAssertEqual(inventory.coverage, [.init(category: .deployRun, items: 0, complete: true)])
      } else { await fails { _ = try await combined.inventory() } }
    }
  }

  // Expanded cases: 1
  func testDuplicateHistoryCategoriesFailBeforeAnyOwnerRead() throws {
    let probe = Probe(), owner = Self.history(.routineReport, probe: probe)
    XCTAssertThrowsError(try NativeArrivalB8Background.historyOwners([owner, owner], check: {}))
    XCTAssertEqual(probe.count("inventory"), 0)
  }

  // Expanded cases: 1
  func testRestrictedHistoryWithoutOwnerPartitionRefusesBeforeEnumeration() async throws {
    let rig = try await rig(), probe = Probe()
    let combined = try NativeArrivalB8Background.historyOwners([Self.history(.deployRun, probe: probe)], check: {})
    let scope = BackendArrivalB10Scope(subject: rig.wave.shared.subject, revision: "fixture-grant",
      rpc: try rig.base.authority.localContext(), projects: ["project-one"], folders: nil, providers: nil)
    XCTAssertThrowsError(try combined.arrivalScoped(scope))
    XCTAssertEqual(probe.count("inventory"), 0)
  }

  // Expanded cases: 1
  func testHistoryObservationFinishesAndDrainsEverySource() async throws {
    let probe = Probe()
    let relay = NativeArrivalB8HistoryStream(sources: ["one", "two"].map { name in
      { @Sendable in AsyncThrowingStream { output in probe.hit(name); output.yield(name); output.finish() } }
    }, check: {})
    var values = Set<String>()
    while let next = try await relay.next() { values.insert(next) }
    await relay.stop()
    XCTAssertEqual(values, ["one", "two"])
    XCTAssertEqual(probe.count("one"), 1)
    XCTAssertEqual(probe.count("two"), 1)
  }

  // Expanded cases: 1
  func testCancelledHistoryPullDrainsItsOwnedSubscription() async throws {
    let probe = Probe(), gate = Gate()
    let relay = NativeArrivalB8HistoryStream(sources: [{
      AsyncThrowingStream { output in
        output.onTermination = { _ in probe.hit("terminated") }
        Task { await gate.release() }
      }
    }], check: {})
    let consumer = Task { try await relay.next() }
    await gate.enter()
    consumer.cancel()
    await fails { _ = try await consumer.value }
    await relay.stop()
    XCTAssertEqual(probe.count("terminated"), 1)
  }

  private nonisolated static func pathEntry() throws -> ArrivalEntry {
    try .init(kind: "project-folders", recordId: "fixture-root-directory", projectId: "fixture-project",
      rootId: "82000000-0000-4000-8000-000000000009", versionId: lease().requestId, parents: [],
      originDeviceId: lease().deviceId, modifiedAt: 100, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      path: PortablePath(anchor: .project, projectId: "fixture-project", rootId: "82000000-0000-4000-8000-000000000009"),
      payloadType: "td-arrival-project-file-1", payload: CloudValue(.object([.init("type", .string("directory"))])),
      rawBytes: .zero, rawSha256: CloudSyncBytes.hash(Data()), slices: [])
  }
  private nonisolated static func pathPlan(_ directory: URL) -> CloudPathPlan {
    .init(planId: lease().leaseId, projectId: "fixture-project", rootId: "82000000-0000-4000-8000-000000000009",
      destination: directory.path, digest: String(repeating: "b", count: 64), conflicts: [])
  }

  // Expanded cases: 1
  func testPathMappingNeedsAuthenticatedCutReceiptAndIndependentOwnerReadback() async throws {
    let entry = try Self.pathEntry(), verified = try await ArrivalB9Fixtures.verified([entry]), probe = Probe()
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
    let proof = NativeArrivalPathVerification(subject: ArrivalB9Fixtures.subject, account: .init(), attachment: .init(),
      verifyEntry: { actual, target in
        probe.hit("verify")
        return actual == entry && target == directory && FileManager.default.fileExists(atPath: target.path)
      })
    let received = ArrivalReceiveResult(receipts: [.init(recordId: entry.recordId, versionId: entry.versionId,
      rawSha256: entry.rawSha256)], retained: [], retryParts: [])
    try await proof.catalog(verified.index, result: received)
    let result = try await proof.verify(Self.pathPlan(directory), receipt: .init(verified: true,
      counts: .init(domains: 1, records: 1, files: 0, bytes: 0, blocked: 0), reasons: []))
    XCTAssertTrue(result)
    XCTAssertEqual(probe.count("verify"), 1)
  }

  // Expanded cases: 3
  func testMissingWrongAndDuplicatePathReceiptsCannotAuthorizeMapping() async throws {
    let entry = try Self.pathEntry(), verified = try await ArrivalB9Fixtures.verified([entry])
    let good = ArrivalPlacementReceipt(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    let wrong = ArrivalPlacementReceipt(recordId: entry.recordId, versionId: UUID().uuidString.lowercased(), rawSha256: entry.rawSha256)
    for receipts in [[], [wrong], [good, good]] {
      let probe = Probe()
      let proof = NativeArrivalPathVerification(subject: ArrivalB9Fixtures.subject, account: .init(), attachment: .init(),
        verifyEntry: { _, _ in probe.hit("verify"); return true })
      try await proof.catalog(verified.index, result: .init(receipts: receipts, retained: [], retryParts: []))
      let result = try await proof.verify(Self.pathPlan(FileManager.default.temporaryDirectory), receipt: .init(verified: true,
        counts: .init(domains: 1, records: 1, files: 0, bytes: 0, blocked: 0), reasons: []))
      XCTAssertFalse(result)
      XCTAssertEqual(probe.count("verify"), 0)
    }
  }

  // Expanded cases: 1
  func testWrongAccountCatalogCannotReachThePathVerifier() async throws {
    let verified = try await ArrivalB9Fixtures.verified([Self.pathEntry()]), probe = Probe()
    let proof = NativeArrivalPathVerification(subject: ArrivalB9Fixtures.otherSubject, account: .init(), attachment: .init(),
      verifyEntry: { _, _ in probe.hit("verify"); return true })
    await fails { try await proof.catalog(verified.index, result: .init(receipts: [], retained: [], retryParts: [])) }
    XCTAssertEqual(probe.count("verify"), 0)
  }

  // Expanded cases: 1
  func testNativeDiscoveryUsesOneAuthenticatedNestedCapabilityAnswer() async throws {
    let rig = try await rig(), base = try XCTUnwrap(URL(string: "https://g82.test/v1"))
    let auth = Auth(subject: rig.wave.shared.subject, device: rig.wave.shared.device), template = rig.wave.shared.capabilities
    let service = DiscoveryService { request in
      guard let id = request.value(forHTTPHeaderField: "X-TD-Request") else { throw ArrivalFailure.invalidWire }
      let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(template))
      let answer = CloudValue(.object([.init("arrival", raw.raw.setting("requestId", .string(id))
        .setting("unlock", raw.raw["unlock"].setting("policyVersion", .string("1"))))]))
      return .init(status: 200, body: try CloudArrivalWire.encode(answer))
    }
    let wire = try NativeArrivalAccountDiscoveryHTTP(base: base, subject: rig.wave.shared.subject,
      deviceId: rig.wave.shared.device.deviceId, auth: auth, upstream: service, current: { true })
    let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g82.test"]),
      subject: .init(issuer: rig.wave.configuration.issuer, sub: rig.wave.shared.subject), auth: auth,
      http: wire, discoverFromService: true, expectedDeviceId: rig.wave.shared.device.deviceId, clock: { 1_000 })
    try wire.bind { [weak transport] answer in
      guard let transport else { throw CancellationError() }
      return try await transport.arrivalUseCapabilityAnswer(answer)
    }
    let result = try await transport.capabilities()
    guard case .available(let capabilities) = result else { return XCTFail("Expected the authenticated enabled answer") }
    XCTAssertTrue(capabilities.enabled && capabilities.storageEntitled)
    let paths = await service.paths
    XCTAssertEqual(paths, ["/v1/capabilities"])
    await transport.stop()
  }

  // Expanded cases: 3
  func testAbsentOffAndFreeNestedAnswersNeverProbeAnotherRoute() async throws {
    for mode in 0..<3 {
      let rig = try await rig(), base = try XCTUnwrap(URL(string: "https://g82.test/v1"))
      let auth = Auth(subject: rig.wave.shared.subject, device: rig.wave.shared.device), template = rig.wave.shared.capabilities
      let service = DiscoveryService { request in
        guard let id = request.value(forHTTPHeaderField: "X-TD-Request") else { throw ArrivalFailure.invalidWire }
        let original = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(template))
        let nested = original.raw.setting("requestId", .string(id))
          .setting("unlock", original.raw["unlock"].setting("policyVersion", .string("1")))
          .setting(mode == 1 ? "enabled" : "storageEntitled", .bool(false))
        let answer = CloudValue(mode == 0 ? .object([]) : .object([.init("arrival", nested)]))
        return .init(status: 200, body: try CloudArrivalWire.encode(answer))
      }
      let wire = try NativeArrivalAccountDiscoveryHTTP(base: base, subject: rig.wave.shared.subject,
        deviceId: rig.wave.shared.device.deviceId, auth: auth, upstream: service, current: { true })
      let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["g82.test"]),
        subject: .init(issuer: rig.wave.configuration.issuer, sub: rig.wave.shared.subject), auth: auth,
        http: wire, discoverFromService: true, expectedDeviceId: rig.wave.shared.device.deviceId, clock: { 1_000 })
      try wire.bind { [weak transport] answer in
        guard let transport else { throw CancellationError() }
        return try await transport.arrivalUseCapabilityAnswer(answer)
      }
      if case .available(let capabilities) = try await transport.capabilities() {
        XCTAssertFalse(capabilities.enabled && capabilities.storageEntitled)
      }
      let paths = await service.paths
      XCTAssertEqual(paths, ["/v1/capabilities"])
      XCTAssertFalse(FileManager.default.fileExists(atPath: rig.wave.dataRoot.appendingPathComponent("cloud").path))
      await transport.stop()
    }
  }

  // Expanded cases: 1
  func testAccountLossDuringCapabilityReplyCannotActivateItsConsumer() async throws {
    let rig = try await rig(), base = try XCTUnwrap(URL(string: "https://g82.test/v1"))
    let lifetime = CloudArrivalWriteLifetime(), probe = Probe()
    let service = DiscoveryService { _ in
      lifetime.invalidate()
      return .init(status: 200, body: try CloudArrivalWire.encode(CloudValue(.object([]))))
    }
    let wire = try NativeArrivalAccountDiscoveryHTTP(base: base, subject: rig.wave.shared.subject,
      deviceId: rig.wave.shared.device.deviceId, auth: Auth(subject: rig.wave.shared.subject, device: rig.wave.shared.device),
      upstream: service, current: { lifetime.isActive })
    try wire.bind { _ in probe.hit("activated"); return .legacy }
    var request = URLRequest(url: try XCTUnwrap(URL(string: base.absoluteString + "/arrival/capabilities")))
    request.httpMethod = "GET"
    request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "X-TD-Request")
    request.setValue("1000", forHTTPHeaderField: "X-TD-Time")
    await fails { _ = try await wire.send(request, maximumResponseBytes: 4096) }
    XCTAssertEqual(probe.count("activated"), 0)
  }

  // Expanded cases: 1
  func testUnactivatedWitnessDoorCannotEnumerateAnyOwnerOrBin() async throws {
    let rig = try await rig(), probe = Probe()
    let door = BackendCloudDeleteDoor(targets: { probe.hit("targets"); return [] },
      owners: { probe.hit("owners"); return [:] }, thisMac: { nil }, gateOpen: { true })
    XCTAssertThrowsError(try rig.base.production.arrivalDeletionDoor(rig.wave, existing: door))
    XCTAssertEqual(probe.count("targets"), 0)
    XCTAssertEqual(probe.count("owners"), 0)
  }

  // Expanded cases: 2
  func testPathReadbackCannotCommitAcrossAccountOrAttachmentCancellation() async throws {
    let entry = try Self.pathEntry(), verified = try await ArrivalB9Fixtures.verified([entry])
    for revokeAccount in [true, false] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), gate = Gate()
      let proof = NativeArrivalPathVerification(subject: ArrivalB9Fixtures.subject, account: account, attachment: attachment,
        verifyEntry: { _, _ in await gate.enter(); return true })
      try await proof.catalog(verified.index, result: .init(receipts: [.init(recordId: entry.recordId,
        versionId: entry.versionId, rawSha256: entry.rawSha256)], retained: [], retryParts: []))
      let work = Task { try await proof.verify(Self.pathPlan(FileManager.default.temporaryDirectory),
        receipt: .init(verified: true, counts: .init(domains: 1, records: 1, files: 0, bytes: 0, blocked: 0), reasons: [])) }
      await gate.wait()
      if revokeAccount { account.invalidate() } else { attachment.invalidate() }
      await gate.release()
      await fails { _ = try await work.value }
    }
  }

  // Expanded cases: 7
  func testProtectedCatchupFilesAndSetupBodiesStayByteIdentical() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for (relative, expected) in Self.preserved {
      let bytes = try Data(contentsOf: root.appendingPathComponent(relative))
      XCTAssertEqual(CloudSyncBytes.hash(bytes), expected, relative)
    }
    let registration = try String(contentsOf: root.appendingPathComponent(
      "macos/TerminalDeckNative/Sources/TerminalDeckNative/NativeCloudBrainRegistration.swift"), encoding: .utf8)
    for (function, expected) in Self.setupBodies {
      XCTAssertEqual(CloudSyncBytes.hash(Data(try Self.body(function, in: registration).utf8)), expected, function)
    }
  }
  private nonisolated static func body(_ name: String, in source: String) throws -> String {
    guard let start = source.range(of: "private func " + name + "("),
      let open = source[start.lowerBound...].firstIndex(of: "{") else { throw ArrivalFailure.unavailable }
    var depth = 0
    for index in source[open...].indices {
      if source[index] == "{" { depth += 1 }
      if source[index] == "}" {
        depth -= 1
        if depth == 0 { return String(source[start.lowerBound...index]) }
      }
    }
    throw ArrivalFailure.unavailable
  }
  // Hashes last set 27 Nov (d5547866b); renewed 14 Dec on the Reviewer's sign-off (final2/REVIEW-SYNC-PARK.md,
  // "REVIEW DAMAGED FILES", Frozen hashes). Basis: the Reviewer signs 03a5973f0 and 0e40f8101 (park rule F1/F2,
  // CloudSyncEngine), 66fd450f4 (the reportStep line in enableOnce) and 055470eab (28 Nov progress counts,
  // CloudSyncEngine); the 27 Nov changes (4cbef2a68 and 44c0c409b in CloudSyncEngine, e049deaf3 in
  // BackendCloudBootFilesApply, d4563a22e in BackendCloudBrainFilesImport, and the six step lines added to
  // enableOnce) were covered in the join 7D review (notes/sign-in-everything-comes-20261126/REVIEW-JOIN-7D.md).
  // Renewed 14 Dec with the fresh-start fix (final2/FRESH-START-FIX.md): CloudSyncEngine (the waiting-pack catch-up
  // yields at its slice end; a DEBUG test seam) and BackendCloudBootFilesApply (swap guard counts "updated" and guards
  // the next-version paths; AI instruction files newest wins). For the Reviewer's read of that note.
  // Renewed 14 Dec with the sync drain (final2/SYNC-DRAIN.md, "Frozen file"): CloudSyncEngine gains ONE public entry,
  // `leaveOutQueued`, a pass-through to CloudSyncStore.leaveOut; no line of the send, fetch, apply or catch-up paths changed.
  // Renewed 14 Dec with the uploader and drain fixes (final2/SYNC-DRAIN.md, "Fixes A, B, M1, M2"): CloudSyncEngine gains
  // ONE public read, `backlogWaits` (does a later kind-waiting pack of a kind still wait; reads kind_waiting_packs
  // only); no line of the send, fetch, apply or catch-up paths changed. BackendCloudBootFilesApply: M1 (an arriving
  // AI-app bin or cache record is answered "applied" with nothing done, instead of refused and parked for ever; the
  // rest of its pack goes through the unchanged path as a pack of its own) and B (a version from the kind-waiting
  // backlog goes to history; only the newest of each file is decided once, by the unchanged `useNewest`).
  // Renewed 14 Dec on the Reviewer's word (after INSTALL YES for d6f1a3f18): `decideBacklog` decides each held file on
  // its own (`decideBacklogRow`, the same body); one that throws stays held, is logged once per launch, the rest go on.
  // Renewed 15 Dec with the CPU fix (final2/SYNC-CPU.md), for the Reviewer's read of that note: CloudSyncEngine changes in
  // TWO places. (1) The coverage taken again after a fetch asks the saved-password owners only when the fetch brought saved
  // passwords, a retry was asked for, or 15 minutes passed (`secretsInventoryDue`); every other owner is asked as before.
  // (2) The queue read of one pack reads 32 records first and stops there when they already hold four packs' worth
  // (`pendingForOnePack`). What is sent, its order, the fetch, the apply, the catch-up and the park rules are unchanged.
  // Renewed 15 Dec with "level again" (final2/SYNC-DRAIN.md, "Built: lane/r12-cloud-counts"), for the Reviewer's read of that
  // note: (1) in `pullOwned` the feed loop has its own slice (`feedEnd`) instead of what the kind-waiting catch-up left of the
  // shared one; (2) `settleIfNext`: an own pack, acknowledged and read back, is settled at once when it is the very next
  // position, by the same two store calls the fetch uses. The catch-up itself, its order, the apply and the park rules are
  // unchanged.
  // And with the contents read (same note, Part 2): `contents(limit:)` runs the store's read beside the engine instead of on it,
  // and two askers share one read. It is a read for the Cloud page and the phones' copy; no sync path calls it.
  // Renewed 15 Dec with the disk writes fix (final2/SYNC-WRITES.md), for the Reviewer's read of that note: (1) the coverage
  // taken again after a fetch passes over an owner that cannot answer (`askedInventory(passOver:)`), so a stopped chats owner
  // no longer turns a finished fetch into a failed step with a back-off; at setup every owner's answer is still needed.
  // (2) `recordFailure` writes its line for a cancellation too, unless this step itself was stopped. What is sent, fetched and
  // applied, the order, the back-off times, the catch-up and the park rules are unchanged.
  // Renewed 15 Dec with the first read (final2/SYNC-WRITES.md, part 10), for the Reviewer's read of that note: (1) `firstRead`:
  // an owner waits for an ordinary fetch instead of being refused while sync is busy. It holds no step and makes no fetch of
  // its own: `pullOwned` only notes where the feed ended and who is through, `retryKindWaiting` only counts, and the next
  // fetch is asked for while someone waits. (2) `withdraw`: the kinds of a stopped owner are taken off when no step runs, so
  // their records wait for the kind. What is sent, its order, the slices, the apply and the park rules are unchanged.
  // Renewed 15 Dec with the long stop (final2/SYNC-WRITES.md, part 11), for the Reviewer's read of that note: `hold` and
  // `takeAgain`. A held kind counts as not taken (`kindsNotTaken`), so its packs wait on the existing list and are read when
  // it is taken again; an owner that waits for its first read of a held kind is told "unavailable". Nothing else changed.
  // Renewed 15 Dec for the Reviewer's M1 (REVIEW-SYNC-WRITES.md, addendum 3): the retry of parked records leaves a record of
  // a held kind parked, as it does for a kind without an owner. One condition, nothing else.
  // BackendCloudBootFilesApply renewed 15 Dec (final2/SYNC-WRITES.md, part 12, the AI files swap loop): a version from the
  // kind-waiting backlog that the engine took into the copy as the next version is held like one it kept beside; a held one
  // already in the copy is decided by the look's one rule; `successor` never writes over his newer file and gives the file
  // the version's own time. The write itself, its guards and the kept versions are unchanged.
  // Renewed again 15 Dec for the Reviewer's M1 and M2 (REVIEW-AI-SWAP.md): the plain next-version write passes the version's
  // own time too, and a held file's waiting time counts from its first held version (held_at is no longer renewed).
  // And once more (test run of 88dcea630): `applyPrepared` marks that it runs, so the new time rule never writes this Mac's copy
  // inside a pack's own apply (its receipt is verified against that copy); the look decides it.
  // BackendCloudBootFilesApply renewed 15 Dec (final2/SYNC-WRITES.md, part 15): `note` writes the pack's boot_versions and
  // boot_origin rows in one transaction at its start instead of one synced commit per record; the same rows, nothing else.
  // CloudSyncGiveBack renewed 15 Dec (final2/SYNC-WRITES.md, part 15): `releasedOnAcknowledge` names the AI files (I09) beside
  // the project folders. The release, its transaction and its conditions are unchanged; only the set of kinds grew.
  // Renewed 15 Dec with the idle reads (code/td-native-shell/macos/night/codex/r12-cpu-keys-result.md), for the Reviewer's
  // read of that note: CloudSyncEngine skips three reads that could only come back empty. (1) `retryKindWaiting` does not
  // read the kind-waiting list again while no row was added (`CloudSyncStore.waitingListsAdded`) and the kinds taken and
  // held are the same since a read that found none to take; it then does exactly the empty pass. (2) `pullOwned` does not
  // read the lists for this Mac's own packs again while no row was added since a look that found none. (3) `flushQueue`
  // reads a pack waiting to be committed and the next queued records only when a record is queued (`hasQueued`). What is
  // sent, fetched and applied, the order, the slices, the catch-up and the park rules are unchanged.
  // Renewed 26 Dec (lane/s31-small): the four sums had not been renewed since 15 Dec (the import file: 27 Nov) although the
  // files changed in finished work. Nothing was changed for this renewal. What changed since each old sum, for the
  // Reviewer (`git log 035f55379..`, `086770ff3..`, `eb527effb..`, `d4563a22e..` of the file):
  // - CloudSyncEngine: 32 commits, 16 to 25 Dec (migration catch-up, fix9 to fix12, the d24 speed work with up to three packs
  //   on the way and an own release after a restart, five file pieces per pack, only waiting rows read). Its send, release
  //   and catch-up paths DID change.
  // - CloudSyncGiveBack: one commit, 8ae5418da (25 Dec), ten lines.
  // - BackendCloudBootFilesApply: 8 commits, 16 to 25 Dec (backlog decisions through read failures, the newest-file rule for
  //   held versions, parked history, freed held history, only changed instruction folders looked at).
  // - BackendCloudBrainFilesImport: 5 commits, 22 and 23 Dec (key-file read-back, parked history, instruction assets, guards
  //   of project history, arrivals kept).
  // CloudSetupSteps and the two setup functions are byte-identical to before.
  // Renewed 26 Dec for the join of four lanes the Reviewer read (Mac 0.23.7.28):
  // - CloudSyncEngine: lane/s31-load (two uploads under way, one question confirms several packs, one save per sent pack, the
  //   carried number of waiting bytes), lane/s31-copies (`compactIfDue` counts empty space inside pages), lane/s31-space-mac
  //   (`nameSpaceIfDue`, cleared packs leave the lists), and after the join: the question reaches no position, an outdated
  //   measurement is dropped, a pack whose position was cleared is confirmed by its receipt.
  // - CloudSyncGiveBack: lane/s31-copies (`emptyInsidePages`, a read of its own; nothing else changed).
  // Renewed 31 Dec (T10): two sums had not been renewed although the files changed in finished, reviewed work, so this test
  // was red for nothing.
  // - CloudSyncEngine: cd3675e0d, 122f060d7, 3baa51f2c, 4a0fff2dd, 4f5eca7ab, ee580b081 (26 to 30 Dec: a sent pack is
  //   decoded once, quieter looks, the two lists of project files in portions, the word "off"), and 31 Dec `saySwitchedOnAgain` (T9): one
  //   small question when project folders are on again. What is sent, fetched and applied is unchanged by it.
  // - BackendCloudBootFilesApply: 107d871dc (30 Dec): a place with a file that stays out of step rests too.
  // The other three files and the two setup functions are byte-identical to before.
  // Renewed once more 31 Dec, wave 2 of the same lane:
  // - CloudSyncEngine (row 26): the two space lists are compared with the Cloud's at every turn, a passing refusal is asked again soon.
  // - BackendCloudBootFilesApply (row 29): a refused record says why; a fault of another file no longer refuses it.
  // - BackendCloudBrainFilesImport (row 38): `readiness()` no longer counts old versions that lost a pack.
  // Renewed 31 Dec for the join of fourteen lanes the Reviewer read (Mac 0.23.9):
  // - CloudSyncEngine: lane idle (ca14aa471: confirmed records are counted once, then only the new ones) and lane space
  //   (6b108970a, row 32: the looks at key files ask for the Cloud's receipts in pages). What is sent and applied is the same.
  // - BackendCloudBrainFilesImport: lane space (e9c368692, row 25: saves of one placed file that belong together are one save).
  // Renewed 31 Dec for the join of Mac 0.23.10 (each change read by the Reviewer):
  // - CloudSyncEngine: dffc33d66, 10d6d3a9a and a6e32d8dd (in 0.23.9: saved-password packs no key opens no longer keep a Mac
  //   waiting), 45874fba1 (a database rewrite starts only when its temporary files fit) and 50f84a5d5 (the Code row's short
  //   line). What is sent, fetched and applied is the same.
  private static let preserved: [(String, String)] = [
    ("macos/TerminalDeckNative/Sources/TerminalDeckNativeCore/CloudSyncEngine.swift", "3a477df65e052567644f3f7600b7f022310ddd9656fc3d8374cacd10d4213bda"),
    ("macos/TerminalDeckNative/Sources/TerminalDeckNativeCore/CloudSyncGiveBack.swift", "a9c5cedd7b1a6a43c500f635ac23e88d2dbd960e9bcf1daf2d8f62eb4daa052f"),
    ("macos/TerminalDeckNative/Sources/TerminalDeckNativeCore/CloudSetupSteps.swift", "2c7068c4d37123caa00a259de01f43bcf62f4428cf89b28fc89f9f9d4873745a"),
    ("macos/TerminalDeckNative/Sources/TerminalDeckBackend/BackendCloudBootFilesApply.swift", "8535c96a73349352aaf301d3db81ad4522ba76e2491ee87aa6328e56025589dd"),
    ("macos/TerminalDeckNative/Sources/TerminalDeckBackend/BackendCloudBrainFilesImport.swift", "5eee3435ea0649537c3226cb6ec2213367f63dadbbf4420e670380c058a2bd12")
  ]
  private static let setupBodies: [(String, String)] = [
    ("enableOnce", "61936a3fe96cca17766710aa027b0e497275aa432ffb4c4a6ea3cc697c398468"),
    ("scheduleSetupRetry", "54c909e73e0a3bf711690a9675ecd39f08e3f4b9c9fb0d0a8158bb2a0f4c0cdd")
  ]
}
