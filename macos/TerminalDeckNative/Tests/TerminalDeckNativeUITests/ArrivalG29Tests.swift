import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore
/// Write-only owner/transport fixtures. No real account, Keychain, provider, child or service is opened.
@Suite(.serialized)
final class ArrivalG29Tests: @unchecked Sendable {
  private static let device = "29000000-0000-4000-8000-000000000001"
  private static let otherDevice = "29000000-0000-4000-8000-000000000002"
  private static let original = "29000000-0000-4000-8000-000000000003"
  private static let leaseId = "29000000-0000-4000-8000-000000000004"
  private static let subject = "29000000-0000-4000-8000-000000000005"
  private static let rootId = "29000000-0000-4000-8000-000000000006"
  private static let hash = String(repeating: "a", count: 64)
  private static func uuid() -> String { UUID().uuidString.lowercased() }
  private final class Time: @unchecked Sendable {
    private let lock = NSLock()
    private var tick: Int64 = 0
    private var wallOffset: Int64 = 1_000_000
    private var waits: [UUID: (Int64, CheckedContinuation<Void, Error>)] = [:]
    private var cancelled: Set<UUID> = []
    var now: Int64 { lock.withLock { tick } }
    var wall: Int64 { lock.withLock { tick + wallOffset } }
    func wallSkew(_ amount: Int64) { lock.withLock { wallOffset += amount } }
    func advance(_ ms: Int64) {
      let ready = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
        tick += ms
        let ready = waits.filter { $0.value.0 <= tick }
        for key in ready.keys { waits[key] = nil }
        return ready.values.map { $0.1 }
      }
      for continuation in ready { continuation.resume() }
    }
    func sleep(_ ms: Int64) async throws {
      let id = UUID()
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
          let fail = lock.withLock { () -> Bool in
            if cancelled.remove(id) != nil || Task.isCancelled { return true }
            waits[id] = (tick + max(1, ms), continuation)
            return false
          }
          if fail { continuation.resume(throwing: CancellationError()) }
        }
      } onCancel: {
        let continuation = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
          if let waiting = self.waits.removeValue(forKey: id) { return waiting.1 }
          self.cancelled.insert(id)
          return nil
        }
        continuation?.resume(throwing: CancellationError())
      }
    }
    var timing: BackendArrivalBackgroundTimingV2 {
      .init(now: { self.now }, wall: { self.wall }, sleep: { try await self.sleep($0) })
    }
  }
  private actor Service: ArrivalHTTPPort {
    struct Request: Sendable {
      let operation: String
      let body: CloudValue
    }
    let time: Time
    var generation: Int64 = 0
    var lease: BackendArrivalBackgroundLeaseV2?
    var since: Int64 = 0
    var expiry: Int64 = 0
    var fence: Int64 = 0
    var requests: [Request] = []
    var httpPaths: [String] = []
    var receipts: [String: (String, CloudValue)] = [:]
    var refuse: String?
    var loseNextReply = false
    var conflictNextRenew = false
    var staleRenew = false
    var replyDelay: Int64 = 0
    var corrupt: String?
    var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    var releaseCount = 0
    init(_ time: Time) { self.time = time }
    func configure(refuse: String? = nil, loseReply: Bool = false, conflictRenew: Bool = false,
      staleRenew: Bool = false, delay: Int64 = 0, corrupt: String? = nil) {
      self.refuse = refuse
      loseNextReply = loseReply
      conflictNextRenew = conflictRenew
      self.staleRenew = staleRenew
      replyDelay = delay
      self.corrupt = corrupt
    }
    func externalGeneration(_ value: Int64) { generation = value }
    func namedOwner() {
      lease = .init(leaseId: ArrivalG29Tests.leaseId, itemId: "owned", deviceId: ArrivalG29Tests.otherDevice,
        requestId: ArrivalG29Tests.uuid(), definitionHash: ArrivalG29Tests.hash, fence: "9")
      since = time.wall - 4_000
      expiry = time.wall + 120_000
      fence = 9
    }
    func loseOwnership() { expiry = time.wall }
    func waitRelease() async {
      if releaseCount > 0 { return }
      await withCheckedContinuation { releaseWaiters.append($0) }
    }
    private func name(_ operation: ArrivalBackgroundOperation) -> String {
      switch operation { case .claim: "claim"
        case .renew: "renew"
        case .isCurrent: "is-current"
        case .release: "release" }
    }
    private func failure(_ code: String, id: String, status: Int = 409) -> ArrivalFailure {
      .remote(status: status, detail: .init(code: code, retryable: false, requestId: id,
        currentGeneration: try? ArrivalCounter(generation)))
    }
    func wire(_ operation: ArrivalBackgroundOperation, _ body: CloudValue) throws -> CloudValue {
      let op = name(operation), raw = body.raw
      let id = try raw["requestId"].requireString("requestId", nonempty: true)
      requests.append(.init(operation: op, body: body))
      if let refuse { throw failure(refuse, id: id, status: refuse == "not_found" ? 404 : 403) }
      let fingerprint = op + String(decoding: try CloudWire.canonical(body), as: UTF8.self)
      if op != "is-current", let saved = receipts[id] {
        guard saved.0 == fingerprint else { throw failure("request_id_reused", id: id) }
        return saved.1
      }
      if op == "renew", conflictNextRenew {
        conflictNextRenew = false
        generation += 1
        throw failure("generation_changed", id: id)
      }
      if op != "is-current" {
        guard raw["generation"].string == String(generation) else { throw failure("generation_changed", id: id) }
        generation += 1
      }
      var answer = NativeRPCValue.object([.init("v", .number(2)), .init("requestId", .string(id)),
        .init("generation", .string(String(generation)))])
      if op == "claim" {
        if lease != nil, expiry > time.wall {
          answer = answer.setting("acquired", .bool(false)).setting("running", running())
        } else {
          fence += 1
          since = time.wall
          expiry = since + 180_000
          let next = BackendArrivalBackgroundLeaseV2(leaseId: ArrivalG29Tests.uuid(),
            itemId: try raw["itemId"].requireString("item"), deviceId: try raw["deviceId"].requireString("device"),
            requestId: id, definitionHash: try raw["definitionHash"].requireString("hash"), fence: String(fence))
          lease = next
          let receipt = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(next))
          answer = answer.setting("acquired", .bool(true)).setting("lease", receipt.raw)
            .setting("since", .number(Double(since))).setting("expiresAt", .number(Double(expiry)))
            .setting("renewAfterMs", .number(30_000))
        }
      } else {
        let candidate = try JSONDecoder().decode(BackendArrivalBackgroundLeaseV2.self,
          from: CloudWire.canonical(CloudValue(raw["lease"])))
        let current = candidate == lease && expiry > time.wall
        if op == "release" {
          if current { expiry = time.wall }
          answer = answer.setting("released", .bool(current))
          releaseCount += 1
          let waiters = releaseWaiters
          releaseWaiters.removeAll()
          for waiter in waiters { waiter.resume() }
        } else {
          if op == "renew", current, !staleRenew { expiry = time.wall + 180_000 }
          answer = answer.setting("current", .bool(current))
            .setting("expiresAt", current ? .number(Double(expiry)) : .null).setting("renewAfterMs", .number(30_000))
          if !current, expiry > time.wall, lease != nil { answer = answer.setting("running", running()) }
        }
      }
      if let corrupt {
        switch corrupt {
        case "echo": answer = answer.setting("requestId", .string(ArrivalG29Tests.uuid()))
        case "device": answer = answer.setting("lease", answer["lease"].setting("deviceId", .string(ArrivalG29Tests.otherDevice)))
        case "item": answer = answer.setting("lease", answer["lease"].setting("itemId", .string("foreign")))
        case "original": answer = answer.setting("lease", answer["lease"].setting("requestId", .string(ArrivalG29Tests.original)))
        case "hash": answer = answer.setting("lease", answer["lease"].setting("definitionHash", .string(String(repeating: "b", count: 64))))
        case "fence": answer = answer.setting("lease", answer["lease"].removing("fence"))
        case "generation": answer = answer.setting("generation", .number(Double(generation)))
        case "extra": answer = answer.setting("discardMe", .bool(true))
        case "expiry": answer = answer.setting("expiresAt", .number(Double(since)))
        default: throw ArrivalFailure.invalidWire
        }
      }
      let value = CloudValue(answer)
      if op != "is-current" { receipts[id] = (fingerprint, value) }
      if replyDelay > 0 { time.advance(replyDelay) }
      if loseNextReply { loseNextReply = false
        throw URLError(.networkConnectionLost) }
      return value
    }
    private func running() -> NativeRPCValue {
      .object([.init("deviceId", .string(lease?.deviceId ?? ArrivalG29Tests.otherDevice)),
        .init("deviceName", .string("Other fixture computer")), .init("since", .number(Double(since))),
        .init("expiresAt", .number(Double(expiry)))])
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      guard request.httpMethod == "POST", let url = request.url, url.host == "arrival-g29.test", url.query == nil,
        let bytes = request.httpBody else { throw ArrivalFailure.invalidWire }
      httpPaths.append(url.path)
      let operation: ArrivalBackgroundOperation
      switch url.path {
      case "/v1/arrival/background/claim": operation = .claim
      case "/v1/arrival/background/renew": operation = .renew
      case "/v1/arrival/background/is-current": operation = .isCurrent
      case "/v1/arrival/background/release": operation = .release
      default: throw ArrivalFailure.invalidWire
      }
      let input = try CloudArrivalWire.decode(CloudValue.self, from: bytes)
      do {
        let body = try wire(operation, input)
        return .init(status: 200, body: try CloudWire.canonical(body))
      } catch ArrivalFailure.remote(let status, let detail) {
        struct Failure: Encodable { let error: ArrivalErrorDetail }
        return .init(status: status, body: try CloudWire.canonical(Failure(error: detail)))
      }
    }
  }
  private actor Execution: BackendArrivalBackgroundExecutionV2 {
    var starts: [BackendArrivalBackgroundLeaseV2] = []
    var fences: [BackendArrivalBackgroundLeaseV2] = []
    var permits: [any BackendArrivalBackgroundLaunchPermit] = []
    var events: [BackendArrivalBackground.Event] = []
    var uncertain = false
    var canConfirm = true
    var notStarted = false
    var confirmGate: Gate?
    var acknowledgementGate: Gate?
    var fenceWaiters: [CheckedContinuation<Void, Never>] = []
    func configure(uncertain: Bool = false, canConfirm: Bool = true, notStarted: Bool = false,
      gate: Gate? = nil, acknowledgement: Gate? = nil) {
      self.uncertain = uncertain
      self.canConfirm = canConfirm
      self.notStarted = notStarted
      confirmGate = gate
      acknowledgementGate = acknowledgement
    }
    func waitFenced() async {
      if !fences.isEmpty { return }
      await withCheckedContinuation { fenceWaiters.append($0) }
    }
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { true }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { true }
    func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart {
      let result: BackendArrivalBackgroundStart = try permit.withLaunch {
        starts.append(lease)
        permits.append(permit)
        if uncertain { throw URLError(.networkConnectionLost) }
        return notStarted ? .notStarted : .started(runId: "fixture-run")
      }
      if let acknowledgementGate { await acknowledgementGate.pause() }
      return result
    }
    func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws {
      fences.append(lease)
      let waiters = fenceWaiters
      fenceWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
      if let confirmGate { await confirmGate.pause() }
      guard canConfirm else { throw ArrivalFailure.unavailable }
    }
    func event(_ value: BackendArrivalBackground.Event) { events.append(value) }
    func managed(_ lease: BackendArrivalBackgroundLeaseV2, permit: any BackendArrivalBackgroundLaunchPermit,
      callback: Bool = true, waiting: Bool = false) async throws -> BackendArrivalBackgroundManagedV2 {
      permits.append(permit)
      if waiting { return .init(outcome: .waiting(.disabled), fenceAndConfirmExit: nil) }
      let confirm: (@Sendable () async throws -> Void)?
      if callback {
        confirm = { try await self.fenceAndConfirmExitV2(lease: lease) }
      } else { confirm = nil }
      if let confirm {
        let physical = try #require(permit as? any BackendArrivalBackgroundPhysicalPermitV2)
        try physical.registerExecutionFence(confirm)
      }
      try permit.withLaunch { starts.append(lease) }
      if let acknowledgementGate { await acknowledgementGate.pause() }
      return .init(outcome: .running(runId: "fixture-managed"), fenceAndConfirmExit: confirm)
    }
  }
  private actor Gate {
    var entered = false
    var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    var blocked: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true
      for waiter in enteredWaiters { waiter.resume() }
      enteredWaiters.removeAll()
      await withCheckedContinuation { blocked = $0 }
    }
    func waitEntered() async {
      if entered { return }
      await withCheckedContinuation { enteredWaiters.append($0) }
    }
    func open() { blocked?.resume()
      blocked = nil }
  }
  private actor DefinitionSource {
    private var values: [BackendArrivalBackgroundDefinition]
    private var failed = false
    init(_ values: [BackendArrivalBackgroundDefinition]) { self.values = values }
    func set(_ values: [BackendArrivalBackgroundDefinition], failed: Bool = false) { self.values = values
      self.failed = failed }
    func read() throws -> [BackendArrivalBackgroundDefinition] {
      if failed { throw ArrivalFailure.unavailable }
      return values
    }
  }
  private struct Fixture: Sendable {
    let time: Time
    let service: Service
    let client: BackendArrivalBackgroundAccountClient
    let execution: Execution
    let background: BackendArrivalBackground
    let definition: BackendArrivalBackgroundDefinition
    let paths: BackendArrivalPaths
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let fence: BackendArrivalW6Background.Fence
    let source: DefinitionSource
  }
  private func fixture(managed: Bool = false, callback: Bool = true, waiting: Bool = false,
    w6: Bool = false) throws -> Fixture {
    let time = Time(), service = Service(time), execution = Execution()
    if w6 { time.wallSkew(Int64(Date().timeIntervalSince1970 * 1_000) - time.wall) }
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
    let client = try BackendArrivalBackgroundAccountClient(deviceId: Self.device,
      current: { try account.check() }, wire: { try await service.wire($0, $1) })
    let root = try PortablePath(anchor: .project, projectId: "registered", rootId: Self.rootId)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: root, localPath: "/fixture/g29/project")],
      inspect: { _ in .ordinary }, entries: { _ in [] }, tool: { _ in "/fixture/g29/bin/tool" })
    let definition = try BackendArrivalBackgroundDefinition(itemId: "owned", name: "Owned project item",
      platform: "macos", program: .init(toolId: "fixture-tool"), args: [.literal("a; $(literal)")], cwd: root)
    let source = DefinitionSource([definition])
    let managedOwner: (@Sendable (BackendArrivalBackgroundDefinition, String, BackendArrivalBackgroundLeaseV2,
      any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2?)?
    if managed {
      managedOwner = { _, _, lease, permit in
        try await execution.managed(lease, permit: permit, callback: callback, waiting: waiting)
      }
    } else { managedOwner = nil }
    let ports = BackendArrivalBackground.PortsV2(definitions: { try await source.read() }, paths: { paths },
      authorize: { _ in true }, secret: { _ in nil }, lease: client, execution: execution,
      changed: { await execution.event($0) }, managed: managedOwner)
    let background: BackendArrivalBackground
    if w6 {
      background = try BackendArrivalW6Background.backgroundV2(deviceId: Self.device, ports: ports, fence: fence,
        launch: { invocation, lease, permit, _ in try await execution.startV2(invocation, lease: lease, permit: permit) })
    } else { background = try .init(deviceId: Self.device, ports: ports, timing: time.timing) }
    return .init(time: time, service: service, client: client, execution: execution, background: background,
      definition: definition, paths: paths, account: account, attachment: attachment, fence: fence, source: source)
  }
  private func acquire(_ client: any BackendArrivalBackgroundClaimsV2, hash: String = ArrivalG29Tests.hash,
    generation: String = "0", id: String = ArrivalG29Tests.uuid()) async throws -> BackendArrivalBackgroundLeaseV2 {
    guard case .acquired(let lease, _, _, _, _) = try await client.claim(itemId: "owned", deviceId: Self.device,
      requestId: id, definitionHash: hash, generation: generation) else { throw ArrivalFailure.unavailable }
    return lease
  }
  private func close(_ f: Fixture) async { await f.background.stopV2()
    await f.client.stop() }
  @Test func exactFourOperationsPreserveFenceAndIndependentGeneration() async throws {
    let f = try fixture()
    let lease = try await acquire(f.client)
    let observe = try await f.client.isCurrent(lease, requestId: Self.uuid())
    f.time.advance(30_000)
    let renewal = try await f.client.renew(lease, requestId: Self.uuid(), generation: observe.generation)
    let release = try await f.client.release(lease, requestId: Self.uuid(), generation: renewal.generation)
    #expect(lease.fence == "1")
    #expect(observe.generation == "1")
    #expect(renewal.generation == "2")
    #expect(release.generation == "3")
    #expect(release.released)
    let requests = await f.service.requests
    #expect(requests.map(\.operation) == ["claim", "is-current", "renew", "release"])
    for request in requests.dropFirst() {
      #expect(request.body.raw["lease"]["requestId"].string == lease.requestId)
      #expect(request.body.raw["lease"]["fence"].string == lease.fence)
      #expect(request.body.raw["requestId"].string != lease.requestId)
    }
    #expect(requests[1].body.raw["generation"] == .missing)
    #expect(requests[2].body.raw["generation"].string == "1")
    await close(f)
  }
  @Test(arguments: ["echo", "device", "item", "original", "hash", "fence", "generation", "extra", "expiry"])
  func malformedOrForeignAcquisitionCannotAuthorizeExecution(_ corruption: String) async throws {
    let f = try fixture()
    await f.service.configure(corrupt: corruption)
    let result = try await f.background.restored(itemId: "owned", requestId: Self.original)
    #expect(result == .waiting(.ownershipUnavailable))
    #expect(await f.execution.starts.isEmpty)
    await close(f)
  }
  @Test(arguments: ["", "01", "-1", "1.0", "1e3", "9223372036854775808"])
  func invalidGenerationIsRefusedBeforeWire(_ generation: String) async throws {
    let f = try fixture()
    await #expect(throws: (any Error).self) { _ = try await self.acquire(f.client, generation: generation) }
    #expect(await f.service.requests.isEmpty)
    await close(f)
  }
  @Test func exactRetryReplaysOriginalBodyAndNeverExtendsOriginalDeadline() async throws {
    let f = try fixture()
    await f.service.configure(loseReply: true)
    let id = Self.uuid(), sent = f.time.now
    let lease = try await acquire(f.client, id: id)
    let first = await f.service.requests
    #expect(first.count == 2)
    #expect(first[0].body == first[1].body)
    let expiry = await f.service.expiry
    let permit = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: expiry, sentAt: sent, timing: f.time.timing)
    f.time.advance(176_000)
    let replay = try await acquire(f.client, id: id)
    #expect(replay == lease)
    #expect(await f.service.expiry == expiry)
    #expect(throws: (any Error).self) { try permit.withLaunch { Issue.record("An old answer launched") } }
    #expect(throws: (any Error).self) { try permit.acknowledge(expiresAt: expiry, sentAt: f.time.now) }
    await close(f)
  }
  @Test func sameUUIDChangedBodyIsRefusedByRealClientServiceBoundary() async throws {
    let f = try fixture()
    let id = Self.uuid()
    _ = try await acquire(f.client, id: id)
    await #expect(throws: (any Error).self) {
      _ = try await self.acquire(f.client, hash: String(repeating: "b", count: 64), id: id)
    }
    #expect(await f.service.generation == 1)
    await close(f)
  }
  @Test func claimConflictUsesFreshUUIDAndReturnedGeneration() async throws {
    let f = try fixture()
    await f.service.externalGeneration(41)
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .running(runId: "fixture-run"))
    let rows = await f.service.requests.filter { $0.operation == "claim" }
    #expect(rows.count == 2)
    #expect(rows[0].body.raw["generation"].string == "0")
    #expect(rows[1].body.raw["generation"].string == "41")
    #expect(rows[0].body.raw["requestId"] != rows[1].body.raw["requestId"])
    #expect(rows.allSatisfy { $0.body.raw["requestId"].string != Self.original })
    await close(f)
  }
  @Test func busyOwnerRetainsNameSinceAndMutationGeneration() async throws {
    let f = try fixture()
    await f.service.namedOwner()
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .waiting(.alreadyRunning))
    let running = try #require(await f.background.runningElsewhereV2(itemId: "owned"))
    #expect(running.deviceName == "Other fixture computer")
    #expect(running.since == 996_000)
    #expect(await f.execution.events.last?.runningElsewhere == running)
    #expect(await f.service.generation == 1)
    #expect(await f.execution.starts.isEmpty)
    await close(f)
  }
  @Test func busyExpiryRetryIsNewWorkRatherThanOldSuccessReplay() async throws {
    let f = try fixture()
    await f.service.namedOwner()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    // A reconnect is the same production event re-entry; no stale operation UUID is reused.
    await f.background.suspendV2()
    f.time.advance(121_000)
    await f.background.resumeV2()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let rows = await f.service.requests.filter { $0.operation == "claim" }
    #expect(rows.count >= 2)
    #expect(Set(rows.compactMap { $0.body.raw["requestId"].string }).count == rows.count)
    #expect(await f.execution.starts.count == 1)
    await close(f)
  }
  @Test func renewalConflictReadsFreshOwnerThenRenewsWithNewUUIDOnly() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    await f.service.configure(conflictRenew: true)
    f.time.advance(1_000)
    #expect(await f.background.renewV2(lease: lease))
    let rows = await f.service.requests
    let renews = rows.filter { $0.operation == "renew" }
    #expect(renews.count == 2)
    #expect(renews[0].body.raw["generation"].string == "1")
    #expect(renews[1].body.raw["generation"].string == "2")
    #expect(renews[0].body.raw["requestId"] != renews[1].body.raw["requestId"])
    #expect(rows.filter { $0.operation == "is-current" }.count == 2)
    #expect(renews.allSatisfy { $0.body.raw["lease"]["fence"].string == lease.fence })
    await close(f)
  }
  @Test(arguments: ["device_revoked", "not_found", "storage_not_entitled"])
  func authOrRouteLossFencesExactOwnedExecution(_ code: String) async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    let permit = try #require(await f.execution.permits.first)
    await f.service.configure(refuse: code)
    #expect(!(await f.background.renewV2(lease: lease)))
    #expect(await f.execution.fences == [lease])
    #expect(throws: (any Error).self) { try permit.withLaunch {} }
    #expect(await f.service.requests.filter { $0.operation == "renew" }.count == 1)
    await close(f)
  }
  @Test func lostCurrentAndFalseReleaseAdvanceGenerationWithoutLaunchingReplacement() async throws {
    let f = try fixture()
    let lease = try await acquire(f.client)
    await f.service.loseOwnership()
    let observed = try await f.client.isCurrent(lease, requestId: Self.uuid())
    let renewed = try await f.client.renew(lease, requestId: Self.uuid(), generation: observed.generation)
    let released = try await f.client.release(lease, requestId: Self.uuid(), generation: renewed.generation)
    #expect(!observed.current)
    #expect(observed.expiresAt == nil)
    #expect(!renewed.current)
    #expect(renewed.generation == "2")
    #expect(!released.released)
    #expect(released.generation == "3")
    #expect(await f.execution.starts.isEmpty)
    await close(f)
  }
  @Test(arguments: [Int64(176_000), Int64(180_001), Int64(420_000)])
  func delayedClaimNeverLaunchesPastConservativeAcknowledgedDeadline(_ delay: Int64) async throws {
    let f = try fixture()
    await f.service.configure(delay: delay)
    let result = try await f.background.restored(itemId: "owned", requestId: Self.original)
    #expect(result == .waiting(.leaseLost))
    #expect(await f.execution.starts.isEmpty)
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test(arguments: [Int64(-900_000), Int64(0), Int64(900_000)])
  func wallClockUncertaintyCannotExtendSendTimeBound(_ skew: Int64) throws {
    let time = Time()
    let lease = BackendArrivalBackgroundLeaseV2(leaseId: Self.leaseId, itemId: "owned", deviceId: Self.device,
      requestId: Self.uuid(), definitionHash: Self.hash, fence: "1")
    time.wallSkew(skew)
    if skew > 0 {
      #expect(throws: (any Error).self) {
        _ = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: 1_180_000, sentAt: 0, timing: time.timing)
      }
    } else {
      let permit = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: 1_180_000, sentAt: 0, timing: time.timing)
      #expect(permit.monotonicDeadline <= 175_000)
      time.advance(180_001)
      #expect(throws: (any Error).self) { try permit.withLaunch {} }
    }
  }
  @Test func currentReadCannotExtendAcknowledgedExpiry() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    let permit = try #require(await f.execution.permits.first as? BackendArrivalBackgroundPermitV2)
    let original = permit.monotonicDeadline
    f.time.advance(1_000)
    _ = try await f.client.renew(lease, requestId: Self.uuid(), generation: "1")
    let fresh = try await f.client.isCurrent(lease, requestId: Self.uuid())
    #expect(fresh.current)
    #expect(fresh.expiresAt != permit.acknowledgedExpiresAt)
    #expect(permit.monotonicDeadline == original)
    await close(f)
  }
  @Test func oldRenewalSuccessCannotRearmRunningPermit() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    await f.service.configure(staleRenew: true)
    #expect(!(await f.background.renewV2(lease: lease)))
    #expect(await f.execution.fences == [lease])
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test func uncertainSpawnRetainsClaimUntilExactExitCanBeConfirmed() async throws {
    let f = try fixture()
    await f.execution.configure(uncertain: true, canConfirm: false)
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .waiting(.startUnconfirmed))
    #expect(await f.service.releaseCount == 0)
    let lease = try #require(await f.execution.starts.first)
    await f.execution.configure(canConfirm: true)
    await f.background.executionEndedV2(lease: lease)
    #expect(await f.service.releaseCount == 1)
    #expect(await f.execution.starts.count == 1)
    await close(f)
  }
  @Test func releaseWaitsForRealOwnerConfirmationRatherThanCancellation() async throws {
    let f = try fixture()
    let gate = Gate()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    await f.execution.configure(gate: gate)
    let closing = Task { await f.background.stopV2() }
    await gate.waitEntered()
    #expect(await f.service.releaseCount == 0)
    await gate.open()
    await closing.value
    #expect(await f.service.releaseCount == 1)
    await f.client.stop()
  }
  @Test func staleExitCallbackCannotReleaseReplacementFence() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let first = try #require(await f.execution.starts.first)
    await f.background.executionEndedV2(lease: first)
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let second = try #require(await f.execution.starts.last)
    #expect(first.fence != second.fence)
    let count = await f.service.releaseCount
    await f.background.executionEndedV2(lease: first)
    #expect(await f.service.releaseCount == count)
    #expect(await f.service.lease == second)
    await close(f)
  }
  @Test func managedRoutineReceivesOneCommonLeasePermitAndExitCallback() async throws {
    let f = try fixture(managed: true)
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .running(runId: "fixture-managed"))
    #expect(await f.service.requests.filter { $0.operation == "claim" }.count == 1)
    let lease = try #require(await f.execution.starts.first)
    await f.background.stopV2()
    #expect(await f.execution.fences == [lease])
    #expect(await f.service.releaseCount == 1)
    await f.client.stop()
  }
  @Test func managedRunningWithoutRealExitCapabilityRemainsUnavailableAndRetained() async throws {
    let f = try fixture(managed: true, callback: false)
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .waiting(.startUnconfirmed))
    #expect(await f.service.releaseCount == 0)
    let permit = try #require(await f.execution.permits.first)
    #expect(throws: (any Error).self) { try permit.withLaunch {} }
    await close(f)
  }
  @Test func managedWaitingMayOmitExitCallbackAndReleaseUnstartedClaim() async throws {
    let f = try fixture(managed: true, callback: false, waiting: true)
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .waiting(.disabled))
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test func w6WrappersForwardV2ReceiptGenerationAndPhysicalPermit() async throws {
    let f = try fixture(w6: true)
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    let permit = try #require(await f.execution.permits.first as? BackendArrivalW6Background.LaunchPermitV2)
    #expect(permit.lease == lease)
    #expect(permit.lease.requestId != Self.original)
    #expect(permit.acknowledgedExpiresAt > 0)
    #expect(permit.remainingMilliseconds > 0)
    #expect(permit.owner is BackendArrivalBackgroundPermitV2)
    await close(f)
  }
  @Test(arguments: [false, true])
  func bothAccountAndAttachmentFenceFinalCallback(_ cancelAccount: Bool) async throws {
    let f = try fixture(w6: true)
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let permit = try #require(await f.execution.permits.first)
    if cancelAccount { f.account.invalidate() } else { f.attachment.invalidate() }
    var committed = false
    #expect(throws: (any Error).self) { try permit.withLaunch { committed = true } }
    #expect(!committed)
    await close(f)
  }
  @Test func legacyW6CannotSilentlyEraseAnActualV2Client() throws {
    let f = try fixture()
    let old = BackendArrivalBackground.Ports(definitions: { [f.definition] }, paths: { f.paths },
      authorize: { _ in true }, secret: { _ in nil }, lease: f.client, execution: f.execution, changed: { _ in })
    #expect(throws: (any Error).self) {
      _ = try BackendArrivalW6Background.background(deviceId: Self.device, ports: old, fence: f.fence,
        launch: { _, _, _ in .notStarted })
    }
  }
  @Test func fiveFieldLeaseAPIRefusesRatherThanManufacturingFence() async throws {
    let f = try fixture()
    await #expect(throws: (any Error).self) {
      _ = try await f.client.claim(itemId: "owned", deviceId: Self.device, requestId: Self.uuid(), definitionHash: Self.hash)
    }
    #expect(await f.service.requests.isEmpty)
    await close(f)
  }
  @Test func sleepInvalidatesEveryLaterLaunchAndWakeUsesFreshClaim() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let old = try #require(await f.execution.permits.first)
    await f.background.suspendV2()
    #expect(throws: (any Error).self) { try old.withLaunch {} }
    #expect(try await f.background.restored(itemId: "owned", requestId: Self.original) == .waiting(.disabled))
    f.time.advance(181_000)
    await f.background.resumeV2()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let leases = await f.execution.starts
    #expect(leases.count == 2)
    #expect(leases[0].fence != leases[1].fence)
    await close(f)
  }
  @Test func naturalExitSignalUsesCommonConfirmationAndRelease() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let permit = try #require(await f.execution.permits.first as? any BackendArrivalBackgroundPhysicalPermitV2)
    permit.executionEnded()
    await f.service.waitRelease()
    #expect(await f.execution.fences.count == 1)
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test func deadClientNeverCallsTransportAndStopDrainsOnlyItsRequests() async throws {
    let f = try fixture()
    await f.client.stop()
    await #expect(throws: (any Error).self) { _ = try await self.acquire(f.client) }
    #expect(await f.service.requests.isEmpty)
    let another = try BackendArrivalBackgroundAccountClient(deviceId: Self.device, current: {},
      wire: { try await f.service.wire($0, $1) })
    _ = try await acquire(another)
    #expect(await f.service.requests.count == 1)
    await another.stop()
    await f.background.stopV2()
  }
  @Test func inventoryFailureIsDistinctFromExhaustiveZero() async throws {
    let f = try fixture()
    let zero = BackendArrivalBackground.PortsV2(definitions: { [] }, paths: { f.paths }, authorize: { _ in true },
      secret: { _ in nil }, lease: f.client, execution: f.execution, changed: { _ in })
    let empty = try BackendArrivalBackground(deviceId: Self.device, ports: zero, timing: f.time.timing)
    #expect(try await empty.capture().isEmpty)
    let failed = BackendArrivalBackground.PortsV2(definitions: { throw ArrivalFailure.unavailable }, paths: { f.paths },
      authorize: { _ in true }, secret: { _ in nil }, lease: f.client, execution: f.execution, changed: { _ in })
    let unavailable = try BackendArrivalBackground(deviceId: Self.device, ports: failed, timing: f.time.timing)
    await #expect(throws: (any Error).self) { _ = try await unavailable.capture() }
    #expect(await f.service.requests.isEmpty)
    await empty.stopV2()
    await unavailable.stopV2()
    await close(f)
  }
  @Test func realProcessExecutorRefusesExpiredPermitBeforeAnySpawn() throws {
    let time = Time()
    let lease = BackendArrivalBackgroundLeaseV2(leaseId: Self.leaseId, itemId: "owned", deviceId: Self.device,
      requestId: Self.uuid(), definitionHash: Self.hash, fence: "1")
    let permit = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: time.wall + 180_000,
      sentAt: time.now, timing: time.timing)
    time.advance(180_001)
    let invocation = BackendArrivalBackgroundInvocation(executable: "/fixture/never-executed", arguments: [],
      cwd: "/fixture", environment: [:], ports: [])
    #expect(throws: (any Error).self) {
      _ = try BackendDevProcessExecutor().arrivalSpawn(invocation, runId: "expired", lease: lease,
        permit: permit, inheritedEnvironment: [:])
    }
  }
  private struct Auth: CloudAuthenticationPort {
    let device: CloudDeviceRegistration
    func credentials() async throws -> CloudAuthSession {
      .init(accessToken: "g29-synthetic-bearer", refreshToken: "g29-synthetic-refresh", expiresAt: Int64.max,
        user: .init(id: ArrivalG29Tests.subject, displayName: "Fixture account"), capabilities: .init(features: []))
    }
    func deviceRegistration() async throws -> CloudDeviceRegistration { device }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64,
      requestId: String) async throws -> CloudRequestProof {
      #expect(method == "POST")
      #expect(pathAndQuery.hasPrefix("/v1/arrival/background/"))
      #expect(try CloudArrivalWire.decode(CloudValue.self, from: body).raw["requestId"].string == requestId)
      return .init(deviceId: device.deviceId, time: timestamp, requestId: requestId, signature: "g29-synthetic-proof")
    }
  }
  private struct NoIdentityHTTP: BackendCloudAccountHTTP {
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw ArrivalFailure.unavailable }
  }
  @MainActor
  private final class NativeOwnerGraph {
    let directory: URL
    let root: BackendCompositionRoot
    let state: BackendCompositionState
    let context: NativeArrivalWaveContext
    let service: Service
    init(enabled: Bool = true, entitled: Bool = true, owners: Bool = true, wireEnabled: Bool = true) async throws {
      let directory = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g29-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      self.directory = directory
      let home = directory.appendingPathComponent("fixture-home")
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      let environment = ["HOME": home.path, "PATH": directory.appendingPathComponent("no-programs").path]
      let store = try NativeStateStore(file: directory.appendingPathComponent("state.json"), ownership: .exclusive)
      root = try BackendCompositionRoot(dataRoot: directory, state: store, environment: environment, home: home.path)
      state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: directory,
        registry: root.registry, copilotRoot: { _ in directory.appendingPathComponent("fixture-hoot").path })
      let config = try CloudAccountConfiguration(baseURL: #require(URL(string: "https://arrival-g29.test/v1")),
        issuer: "https://arrival-g29.test/auth/v1", websiteStartURL: #require(URL(string: "https://arrival-g29.test/start")),
        storeAuthURL: #require(URL(string: "https://arrival-g29.test/auth/v1")), publishableKey: "fixture-public",
        deviceLabel: "Fixture computer", appVersion: "fixture", environment: .fixture)
      let identity = BackendCloudAccountIdentity(configuration: config,
        store: .init(read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable },
          remove: { throw ArrivalFailure.unavailable }), http: NoIdentityHTTP())
      let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
      let device = CloudDeviceRegistration(deviceId: ArrivalG29Tests.device, label: "Fixture computer", platform: .macos,
        appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
      let time = Time()
      time.wallSkew(Int64(Date().timeIntervalSince1970 * 1_000) - time.wall)
      service = Service(time)
      let transport = try CloudArrivalTransport(endpoint: .init(base: config.baseURL, environment: .test,
        objectHosts: ["arrival-g29.test"]), subject: .init(issuer: config.issuer, sub: ArrivalG29Tests.subject),
        auth: Auth(device: device), http: service, switches: .init(arrivalV2: wireEnabled), expectedDeviceId: device.deviceId)
      let caps = try ArrivalCapabilities(requestId: ArrivalG29Tests.uuid(), protocolName: "td-arrival-2", enabled: enabled,
        storageEntitled: entitled, formats: ["td-bundle-2", "td-index-2"], maxPartBytes: .init(1024), maxParts: 100,
        transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2, controlBodyBytes: 4096,
        storageLimitBytes: .init(10000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      let subject = CloudSubject(issuer: config.issuer, sub: ArrivalG29Tests.subject)
      let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
        sessionId: "fixture-session", capabilities: caps, transport: transport, brain: { _ in throw ArrivalFailure.unavailable },
        local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId, read: { throw ArrivalFailure.unavailable },
          write: { _ in throw ArrivalFailure.unavailable }), approved: { throw ArrivalFailure.unavailable })
      let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
        current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
      let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: directory.appendingPathComponent("arrival"),
        transport: transport, unlock: unlock, records: records)
      let accountConfig = try BackendAccountConfiguration(dataDirectory: directory, homeDirectory: home,
        appName: "G29 Fixture", appID: "g29fixture", helperExecutable: directory.appendingPathComponent("no-helper"),
        inheritedEnvironment: environment)
      let production = try NativeCompositionProduction(root: root, state: state,
        engineConfiguration: .init(source: .unavailable(.bundledEngine("g29-fixture")), dataRoot: directory),
        window: { nil }, showProject: { _ in false }, whereWindow: { .null }, report: { _ in }, arrivalConfiguration: accountConfig)
      context = .init(shared: .init(subject: subject.sub, device: device, directory: directory.appendingPathComponent("arrival"),
        capabilities: caps, transport: transport, engine: engine, lifetime: .init(), current: { true }), identity: identity,
        configuration: config, dataRoot: directory, recordOwners: nil, secretOwners: nil,
        owners: owners ? .init(root: root, production: production, browser: { throw ArrivalFailure.unavailable }) : nil)
    }
    func close() async throws {
      await NativeArrivalBackgroundClaimBinding.stop(context)
      context.shared.lifetime.invalidate()
      await context.shared.engine.stop()
      await state.stop()
      try await root.shutdown()
      await root.state.close()
      try FileManager.default.removeItem(at: directory)
    }
  }
  @Test @MainActor func nativeFactoryRetainsSameV2ClientAndUsesAllFourSignedRoutes() async throws {
    let graph = try await NativeOwnerGraph()
    let first = try await NativeArrivalBackgroundClaimBinding.make(graph.context)
    let second = try await NativeArrivalBackgroundClaimBinding.make(graph.context)
    let a = try #require(first as? BackendArrivalBackgroundAccountClient)
    let b = try #require(second as? BackendArrivalBackgroundAccountClient)
    #expect(a === b)
    let lease = try await acquire(first)
    let read = try await second.isCurrent(lease, requestId: Self.uuid())
    let renewal = try await first.renew(lease, requestId: Self.uuid(), generation: read.generation)
    _ = try await first.release(lease, requestId: Self.uuid(), generation: renewal.generation)
    #expect(await graph.service.httpPaths == ["/v1/arrival/background/claim", "/v1/arrival/background/is-current",
      "/v1/arrival/background/renew", "/v1/arrival/background/release"])
    try await graph.close()
  }
  @Test(arguments: ["off", "free", "absent"])
  @MainActor func nativeOffFreeAndAbsentOwnersRefuseBeforeHTTP(_ mode: String) async throws {
    let graph = try await NativeOwnerGraph(enabled: mode != "off", entitled: mode != "free", owners: mode != "absent")
    await #expect(throws: (any Error).self) { _ = try await NativeArrivalBackgroundClaimBinding.make(graph.context) }
    #expect(await graph.service.httpPaths.isEmpty)
    try await graph.close()
  }
  @Test @MainActor func unactivatedTransportNeverFallsBackToAnUnsignedOrLegacyClaim() async throws {
    let graph = try await NativeOwnerGraph(wireEnabled: false)
    let client = try await NativeArrivalBackgroundClaimBinding.make(graph.context)
    await #expect(throws: (any Error).self) { _ = try await self.acquire(client) }
    #expect(await graph.service.httpPaths.isEmpty)
    try await graph.close()
  }
  @Test @MainActor func nativeFactoryThroughRealClaimBoundaryAndW6KeepsManagedAuthority() async throws {
    let graph = try await NativeOwnerGraph(), f = try fixture()
    let client = try await NativeArrivalBackgroundClaimBinding.make(graph.context)
    // G30 is supplied by g30; this test deliberately requires its real V2 conformance after join.
    let claims: any BackendArrivalBackgroundClaimsV2 = BackendArrivalB8ClaimBoundary(owner: client)
    let local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: graph.context.shared.lifetime, local: local, current: {})
    let ports = BackendArrivalBackground.PortsV2(definitions: { [f.definition] }, paths: { f.paths },
      authorize: { _ in true }, secret: { _ in nil }, lease: claims, execution: f.execution,
      changed: { await f.execution.event($0) }, managed: { _, original, lease, permit in
        #expect(original == Self.original)
        #expect(lease.requestId != original)
        let physical = try #require(permit as? any BackendArrivalBackgroundPhysicalPermitV2)
        #expect(physical.lease == lease)
        #expect(physical.remainingMilliseconds > 0)
        return try await f.execution.managed(lease, permit: permit)
      })
    let background = try BackendArrivalW6Background.backgroundV2(deviceId: Self.device, ports: ports, fence: fence,
      launch: { _, _, _, _ in Issue.record("A managed routine reached dev launch")
        return .notStarted })
    #expect(try await background.restored(itemId: "owned", requestId: Self.original) == .running(runId: "fixture-managed"))
    await background.stopV2()
    #expect(await graph.service.requests.filter { $0.operation == "claim" }.count == 1)
    #expect(await graph.service.releaseCount == 1)
    await close(f)
    try await graph.close()
  }
  private struct NoSessions: BackendDevSessionAccess {
    func openShell(folder: String, context: NativeRPCContext) async throws -> String { throw ArrivalFailure.unavailable }
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws { throw ArrivalFailure.unavailable }
    func output(sessionID: String, context: NativeRPCContext) async throws -> String { throw ArrivalFailure.unavailable }
    func alive(sessionID: String) async -> Bool { false }
  }
  private struct NoPorts: BackendDevPortScanning {
    func scan(force: Bool) async throws -> [BackendDevPort] { [] }
  }
  private final class Child: BackendArrivalB8Child, @unchecked Sendable {
    private var identifier = ""
    var runId: String { lock.withLock { identifier } }
    func bindRun(_ id: String) { lock.withLock { identifier = id } }
    private let lock = NSLock()
    private var exited = false
    private var callback: (@Sendable () -> Void)?
    var confirmedExited: Bool { lock.withLock { exited } }
    func onExit(_ callback: @escaping @Sendable () -> Void) { lock.withLock { self.callback = callback } }
    func exit() {
      let callback = lock.withLock { () -> (@Sendable () -> Void)? in
        exited = true
        let saved = self.callback
        self.callback = nil
        return saved
      }
      callback?()
    }
  }
  private final class SpawnEvidence: @unchecked Sendable {
    private let lock = NSLock()
    private var receipts: [BackendArrivalBackgroundLeaseV2] = []
    let child = Child()
    func spawn(_ lease: BackendArrivalBackgroundLeaseV2, _ permit: any BackendArrivalBackgroundLaunchPermit) throws -> any BackendArrivalB8Child {
      let physical = try #require(permit as? any BackendArrivalBackgroundPhysicalPermitV2)
      try physical.registerExecutionFence { [child] in child.exit() }
      try permit.withLaunch { child.bindRun(lease.leaseId); lock.withLock { receipts.append(lease) } }
      return child
    }
    var leases: [BackendArrivalBackgroundLeaseV2] { lock.withLock { receipts } }
  }
  private struct DevExecution: BackendArrivalBackgroundExecutionV2 {
    let owner: BackendDevServers
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { true }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { true }
    func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart { throw ArrivalFailure.unavailable }
    func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws {
      try await owner.arrivalFenceAndConfirmExit(lease: lease)
    }
  }
  @Test @MainActor func nativeFactoryThroughClaimBoundaryW6AndActualDevReservationPreservesFence() async throws {
    let graph = try await NativeOwnerGraph()
    let client = try await NativeArrivalBackgroundClaimBinding.make(graph.context)
    let claims: any BackendArrivalBackgroundClaimsV2 = BackendArrivalB8ClaimBoundary(owner: client)
    let local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: graph.context.shared.lifetime, local: local, current: {})
    let files = BackendFilesystemService(authority: .init(scope: { _ in .local }))
    let dev = BackendDevServers(files: files, sessions: NoSessions(), ports: NoPorts())
    let scope = BackendArrivalB8OwnerScope(subject: Self.subject, device: Self.device, epoch: 1,
      directory: graph.directory.appendingPathComponent("arrival"), fence: fence, required: { _ in true })
    try await dev.arrivalB8Bind(scope, file: graph.directory.appendingPathComponent("background.json"))
    let cwd = try PortablePath(anchor: .project, projectId: "registered", rootId: Self.rootId)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: cwd, localPath: graph.directory.path)],
      inspect: { _ in .ordinary }, entries: { _ in [] }, tool: { _ in "/usr/bin/true" })
    let itemId = "dev-" + Self.rootId
    let definition = try BackendArrivalBackgroundDefinition(itemId: itemId, name: "Fixture dev item", platform: "macos",
      program: .init(toolId: "npm"), args: [.literal("run"), .literal("dev")], cwd: cwd)
    let original = try await dev.arrivalB8Admit(definition, device: Self.device, epoch: 1, fence: fence)
    let evidence = SpawnEvidence()
    let execution = DevExecution(owner: dev)
    let ports = BackendArrivalBackground.PortsV2(definitions: { [definition] }, paths: { paths },
      authorize: { _ in true }, secret: { _ in nil }, lease: claims, execution: execution,
      changed: { _ in })
    let background = try BackendArrivalW6Background.backgroundV2(deviceId: Self.device, ports: ports, fence: fence,
      launch: { invocation, lease, permit, finalFence in
        try await dev.arrivalLaunchV2(invocation, lease: lease, permit: permit, account: Self.subject, fence: finalFence,
          currentInvocation: { invocation }, required: { true }, spawn: { _, _, receipt, physicalPermit in
            #expect(receipt == lease)
            return try evidence.spawn(receipt, physicalPermit)
          })
      })
    #expect(try await background.restored(itemId: itemId, requestId: original.versionId) == .running(runId: evidence.child.runId))
    let receipt = try #require(evidence.leases.first)
    #expect(receipt.requestId != original.versionId)
    #expect(receipt.definitionHash == original.rawSha256)
    #expect(receipt.fence == "1")
    evidence.child.exit()
    await background.executionEndedV2(lease: receipt)
    #expect(await graph.service.releaseCount == 1)
    await background.stopV2()
    try await graph.close()
  }
  private actor AttachmentProbe {
    let stream: AsyncStream<String>
    let continuation: AsyncStream<String>.Continuation
    var detached = 0
    var applied = 0
    var manualReads = 0
    init() { let pair = AsyncStream<String>.makeStream()
      stream = pair.stream
      continuation = pair.continuation }
    func detach() { detached += 1
      continuation.finish() }
    func manual() { manualReads += 1 }
    func apply(_ entry: ArrivalEntry, fence: BackendArrivalW6Background.Fence, gate: Gate?) async throws -> ArrivalPlacementReceipt {
      if let gate { await gate.pause() }
      return try fence.withMutation {
        applied += 1
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
      }
    }
  }
  private func adapter(_ f: Fixture, probe: AttachmentProbe, gate: Gate? = nil,
    scoped: [String]? = nil) throws -> BackendArrivalW6Background {
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: { .init(records: [], locations: []) },
      sessionFolders: { Issue.record("Session folders became discovery authority")
        return [] }, servers: { [] }, devices: { [] },
      canonicalDirectory: { _ in nil }, mappedDestination: { _, _ in nil }), home: URL(fileURLWithPath: "/fixture/home"),
      deck: URL(fileURLWithPath: "/fixture/deck"), occupied: { _ in false })
    let reader: (@Sendable (String, NativeRPCContext) async throws -> NativeRPCValue)?
    if let scoped {
      reader = { _, _ in .object([.init("items", .array(scoped.map { .object([.init("itemId", .string($0))]) }))]) }
    } else { reader = nil }
    let owners = BackendArrivalW6Background.Owners(discovery: discovery, background: f.background,
      revision: { _ in .init(versionId: Self.original, parents: [], originDeviceId: Self.device, modifiedAt: 1, keyEpoch: 1) },
      projectIds: { [] }, disposition: { _ in .required }, apply: { entry, _, fence in
        try await probe.apply(entry, fence: fence, gate: gate)
      }, manual: .init(owners: { await probe.manual()
      return [:] }, contents: { await probe.manual()
      return [] }),
      changes: { await probe.stream }, detach: { await probe.detach() }, toolRead: reader)
    return .init(owners: owners, lifetime: f.account, check: { try await f.fence.check() }, changed: { _ in }, attachment: f.attachment)
  }
  private func entry(_ f: Fixture) throws -> ArrivalEntry {
    let bytes = try CloudWire.canonical(f.definition)
    return try .init(kind: "background", recordId: "owned", projectId: nil, rootId: nil, versionId: Self.original,
      parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "td-arrival-definition-2", payload: JSONDecoder().decode(CloudValue.self, from: bytes),
      rawBytes: .init(Int64(bytes.count)), rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), slices: [])
  }
  @Test(arguments: [false, true])
  func finalPlacementReservationChecksBothAccountAndAttachment(_ account: Bool) async throws {
    let f = try fixture(), probe = AttachmentProbe(), gate = Gate()
    let adapter = try adapter(f, probe: probe, gate: gate), entry = try entry(f)
    try await adapter.stage(entry: entry)
    try await adapter.write(entry: entry, offset: .zero, bytes: CloudWire.canonical(entry.payload))
    let commit = Task { try await adapter.verifyAndCommit(entry: entry) }
    await gate.waitEntered()
    if account { f.account.invalidate() } else { f.attachment.invalidate() }
    await gate.open()
    await #expect(throws: (any Error).self) { _ = try await commit.value }
    #expect(await probe.applied == 0)
    await adapter.stop()
    await close(f)
  }
  @Test func w6StopDrainsOneSubscriptionAbandonsStageAndFencesV2Execution() async throws {
    let f = try fixture(), probe = AttachmentProbe()
    let adapter = try adapter(f, probe: probe), entry = try entry(f)
    try await adapter.start()
    try await adapter.stage(entry: entry)
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    await adapter.stop()
    await adapter.stop()
    #expect(await probe.detached == 1)
    #expect(await f.service.releaseCount == 1)
    await #expect(throws: (any Error).self) { _ = try await adapter.verifyAndCommit(entry: entry) }
    #expect(await probe.applied == 0)
    await close(f)
  }
  @Test func wrongVerifiedOriginalCannotUnlockV2ClaimOrPhysicalLaunch() async throws {
    let f = try fixture(), probe = AttachmentProbe()
    let adapter = try adapter(f, probe: probe), entry = try entry(f)
    try await adapter.acceptCatalog([entry], receipts: [.init(recordId: entry.recordId,
      versionId: Self.uuid(), rawSha256: entry.rawSha256)])
    try await adapter.event("connected")
    #expect(await f.service.requests.isEmpty)
    #expect(await f.execution.starts.isEmpty)
    await adapter.stop()
    await close(f)
  }
  @Test func v2AttachmentToolsCannotEnumerateBinOrAcquireManualOwners() async throws {
    let f = try fixture(), probe = AttachmentProbe()
    let adapter = try adapter(f, probe: probe)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "fixture-session") },
      knownFolder: { _, _ in throw ArrivalFailure.unavailable }, session: { _, _ in throw ArrivalFailure.unavailable },
      runnableProject: { _, _ in throw ArrivalFailure.unavailable },
      rpc: { _ in .init(caller: .nativeApp, ownerID: "g29-fixture") }, authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let tools = try await adapter.tools(access: access)
    #expect(Set(tools.map(\.id)) == ["cloud.arrival.background", "cloud.arrival.servers"])
    for tool in tools {
      let denied = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
        attended: true, allowedTools: [], allowedTiers: [.read], cancellation: .init())
      await #expect(throws: (any Error).self) { _ = try await tool.handler(denied, .object([])) }
    }
    #expect(await probe.manualReads == 0)
    #expect(await f.service.requests.isEmpty)
    await adapter.stop()
    await close(f)
  }
  @Test(arguments: [false, true])
  func physicalOrManagedFenceRunsBeforeWithheldLaunchAcknowledgement(_ managed: Bool) async throws {
    let f = try fixture(managed: managed), gate = Gate()
    await f.execution.configure(acknowledgement: gate)
    let launching = Task { try await f.background.restored(itemId: "owned", requestId: Self.original) }
    await gate.waitEntered()
    let stopping = Task { await f.background.stopV2() }
    await f.execution.waitFenced()
    #expect(await f.service.releaseCount == 0)
    await gate.open()
    await stopping.value
    _ = try await launching.value
    #expect(await f.service.releaseCount == 1)
    await f.client.stop()
  }
  @Test(arguments: ["removed", "failed", "duplicate"])
  func renewalCannotRetainExecutionAfterOwnerDefinitionAuthorityDisappears(_ mode: String) async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    await f.source.set(mode == "duplicate" ? [f.definition, f.definition] : [], failed: mode == "failed")
    #expect(!(await f.background.renewV2(lease: lease)))
    #expect(await f.execution.fences == [lease])
    #expect(await f.service.requests.filter { $0.operation == "renew" }.isEmpty)
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test func completeVerifiedCatalogRetirementFencesThisTravelledDefinition() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    await f.background.retainV2(itemIds: [])
    #expect(await f.execution.fences == [lease])
    #expect(await f.service.releaseCount == 1)
    await close(f)
  }
  @Test(arguments: [Int64.max, Int64(-1)])
  func invalidMonotonicTimestampRefusesWithoutArithmeticTrap(_ sent: Int64) throws {
    let time = Time()
    let lease = BackendArrivalBackgroundLeaseV2(leaseId: Self.leaseId, itemId: "owned", deviceId: Self.device,
      requestId: Self.uuid(), definitionHash: Self.hash, fence: "1")
    #expect(throws: (any Error).self) {
      _ = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: time.wall + 180_000,
        sentAt: sent, timing: time.timing)
    }
  }
  private struct NoopPermit: BackendArrivalBackgroundLaunchPermit {
    func withLaunch<T>(_ operation: () throws -> T) throws -> T { try operation() }
  }
  @Test func w6RejectsPermitWithoutRealReceiptAndDeadlineCapability() throws {
    let f = try fixture()
    #expect(throws: (any Error).self) { _ = try BackendArrivalW6Background.LaunchPermitV2(owner: NoopPermit(), fence: f.fence) }
  }
  @Test func managedFinalCommitRequiresAnActualPreRegisteredExitFence() throws {
    let time = Time()
    let lease = BackendArrivalBackgroundLeaseV2(leaseId: Self.leaseId, itemId: "owned", deviceId: Self.device,
      requestId: Self.uuid(), definitionHash: Self.hash, fence: "1")
    let permit = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: time.wall + 180_000,
      sentAt: 0, timing: time.timing)
    try permit.requireManagedFence()
    var committed = false
    #expect(throws: (any Error).self) { try permit.withLaunch { committed = true } }
    #expect(!committed)
    permit.invalidate()
    #expect(throws: (any Error).self) { try permit.registerExecutionFence { throw ArrivalFailure.unavailable } }
  }

  @Test(arguments: [false, true])
  func namedBusyOwnerToolMetadataStaysInsideActualScopedRows(_ includesOwned: Bool) async throws {
    let f = try fixture(), probe = AttachmentProbe()
    await f.service.namedOwner()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let adapter = try adapter(f, probe: probe, scoped: includesOwned ? ["owned"] : ["other"])
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "fixture-session") },
      knownFolder: { _, _ in throw ArrivalFailure.unavailable }, session: { _, _ in throw ArrivalFailure.unavailable },
      runnableProject: { _, _ in throw ArrivalFailure.unavailable },
      rpc: { _ in .init(caller: .nativeApp, ownerID: "g29-scoped-fixture") },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let tool = try #require(try await adapter.tools(access: access).first { $0.id == "cloud.arrival.background" })
    let call = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
      attended: false, allowedTools: [tool.id], allowedTiers: [.read], cancellation: .init())
    let before = await f.service.requests.count
    let reply = try await tool.handler(call, .object([]))
    #expect(!reply.isError)
    let row = try #require(reply.structuredContent?["items"].elements?.first)
    if includesOwned {
      #expect(row["runningElsewhere"]["deviceName"].string == "Other fixture computer")
      #expect(row["runningElsewhere"]["since"].number == 996_000)
    } else { #expect(row["runningElsewhere"] == .missing) }
    #expect(await f.service.requests.count == before)
    #expect(await probe.manualReads == 0)
    await adapter.stop()
    await close(f)
  }

  @Test(arguments: ["device_revoked", "not_found", "storage_not_entitled"])
  func anotherRequestLosingAccountAuthorityRevokesRunningPermitBeforeItsNextRenewal(_ code: String) async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    let permit = try #require(await f.execution.permits.first)
    await f.service.configure(refuse: code)
    await #expect(throws: (any Error).self) { _ = try await f.client.isCurrent(lease, requestId: Self.uuid()) }
    #expect(throws: (any Error).self) { try permit.withLaunch {} }
    await f.execution.waitFenced()
    #expect(await f.service.requests.filter { $0.operation == "renew" }.isEmpty)
    await close(f)
  }

  @Test func freshLostObservationRevokesOnlyItsExactImmutableLease() async throws {
    let f = try fixture()
    _ = try await f.background.restored(itemId: "owned", requestId: Self.original)
    let lease = try #require(await f.execution.starts.first)
    let permit = try #require(await f.execution.permits.first)
    await f.service.loseOwnership()
    let lost = try await f.client.isCurrent(lease, requestId: Self.uuid())
    #expect(!lost.current)
    #expect(throws: (any Error).self) { try permit.withLaunch {} }
    await f.execution.waitFenced()
    await close(f)
  }
}
