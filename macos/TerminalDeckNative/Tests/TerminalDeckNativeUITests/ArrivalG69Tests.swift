import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Synthetic owner-bound fixtures only. No command, account transport or native child
/// is started. Physical expiry/wake proof is deliberately not supplied by these doubles.
final class ArrivalG69Tests: XCTestCase, @unchecked Sendable {
  private static let deviceA = "69000000-0000-4000-8000-000000000001"
  private static let deviceB = "69000000-0000-4000-8000-000000000002"
  private enum Failure: Error, Equatable { case authority, scan, ambiguous, reused, conflict }

  private final class Permit: BackendArrivalBackgroundLaunchPermit, @unchecked Sendable {
    let lease: BackendArrivalBackgroundLeaseV2
    private let lock = NSLock()
    private var active = true
    private var clock: Int64 = 0
    private let deadline: Int64 = 100
    private var uses = 0
    init(_ lease: BackendArrivalBackgroundLeaseV2) { self.lease = lease }
    func revoke() { lock.withLock { active = false } }
    func wake(at tick: Int64) { lock.withLock { clock = tick } }
    var consumptions: Int { lock.withLock { uses } }
    func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard active, clock < deadline else { throw Failure.authority }
        uses += 1
        return try operation()
      }
    }
  }

  private final class Child: BackendArrivalB8Child, @unchecked Sendable {
    let runId: String
    private let lock = NSLock()
    private var ended = false
    private var callback: (@Sendable () -> Void)?
    init(_ runId: String) { self.runId = runId }
    var confirmedExited: Bool { lock.withLock { ended } }
    func onExit(_ callback: @escaping @Sendable () -> Void) {
      let notify = lock.withLock { () -> Bool in
        if ended { return true }
        self.callback = callback
        return false
      }
      if notify { callback() }
    }
    func confirmExit() {
      let notify = lock.withLock { () -> (@Sendable () -> Void)? in
        ended = true
        let notify = callback
        callback = nil
        return notify
      }
      notify?()
    }
  }

  private final class Spawn: @unchecked Sendable {
    enum Mode: Equatable { case child, ambiguous, wrongRun, exited }
    private let lock = NSLock()
    private var attempts = 0
    private var receipts: [BackendArrivalBackgroundLeaseV2] = []
    private var children: [Child] = []
    let mode: Mode
    init(mode: Mode = .child) { self.mode = mode }
    var count: Int { lock.withLock { attempts } }
    var received: [BackendArrivalBackgroundLeaseV2] { lock.withLock { receipts } }
    func child() throws -> Child { try lock.withLock { try XCTUnwrap(children.last) } }
    func start(_ invocation: BackendArrivalBackgroundInvocation, _ id: String,
      _ lease: BackendArrivalBackgroundLeaseV2,
      _ permit: any BackendArrivalBackgroundLaunchPermit) throws -> any BackendArrivalB8Child {
      guard let exact = permit as? Permit, exact.lease == lease else { throw Failure.authority }
      return try permit.withLaunch {
        try lock.withLock {
          attempts += 1
          receipts.append(lease)
          if mode == .ambiguous { throw Failure.ambiguous }
          let child = Child(mode == .wrongRun ? "wrong-run" : id)
          if mode == .exited { child.confirmExit() }
          children.append(child)
          return child
        }
      }
    }
  }

  private actor Gate {
    private var entered = false
    private var open = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var waits: [CheckedContinuation<Void, Never>] = []
    func pause() async {
      entered = true
      let arrivals = self.arrivals
      self.arrivals = []
      arrivals.forEach { $0.resume() }
      if !open { await withCheckedContinuation { waits.append($0) } }
    }
    func waitEntered() async {
      if !entered { await withCheckedContinuation { arrivals.append($0) } }
    }
    func resume() {
      open = true
      let waits = self.waits
      self.waits = []
      waits.forEach { $0.resume() }
    }
  }

  private actor Sessions: BackendDevSessionAccess {
    let gate: Gate?
    private(set) var opens = 0
    init(gate: Gate? = nil) { self.gate = gate }
    func openShell(folder: String, context: NativeRPCContext) async throws -> String {
      opens += 1
      if let gate { await gate.pause() }
      throw Failure.authority
    }
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws { throw Failure.authority }
    func output(sessionID: String, context: NativeRPCContext) async throws -> String { throw Failure.authority }
    func alive(sessionID: String) async -> Bool { false }
  }

  private actor Ports: BackendDevPortScanning {
    var rows: [BackendDevPort] = []
    var fails = false
    private(set) var reads = 0
    func set(occupied: Int? = nil, fails: Bool = false) {
      self.fails = fails
      rows = occupied.map { [.init(port: $0, process: "synthetic", guessed: false, ours: false,
        ipv4: true, ipv6: true, pid: nil, parentPID: nil)] } ?? []
    }
    func scan(force: Bool) async throws -> [BackendDevPort] {
      reads += 1
      if fails { throw Failure.scan }
      return rows
    }
  }

  /// Only models arbitration to exercise two *real dev owners* with different
  /// devices. It is not a production claim supplier or a service implementation.
  private actor Claims {
    private var generation = 0
    private var held: BackendArrivalBackgroundLeaseV2?
    func claim(_ entry: ArrivalEntry, device: String, generation expected: Int) throws -> BackendArrivalBackgroundLeaseV2? {
      guard expected == generation else { throw Failure.conflict }
      generation += 1
      guard held == nil else { return nil }
      let lease = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(),
        itemId: entry.recordId, deviceId: device, requestId: UUID().uuidString.lowercased(),
        definitionHash: entry.rawSha256, fence: "1")
      held = lease
      return lease
    }
  }

  private struct Fixture: Sendable {
    let root: URL
    let file: URL
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let fence: BackendArrivalW6Background.Fence
    let scope: BackendArrivalB8OwnerScope
    let owner: BackendDevServers
    let ports: Ports
    let sessions: Sessions
    let definition: BackendArrivalBackgroundDefinition
    let entry: ArrivalEntry
    let lease: BackendArrivalBackgroundLeaseV2
    let permit: Permit
    let spawn: Spawn
    let invocation: BackendArrivalBackgroundInvocation

    static func make(device: String = ArrivalG69Tests.deviceA, mode: Spawn.Mode = .child,
      sessionGate: Gate? = nil) async throws -> Self {
      let root = Bundle(for: ArrivalG69Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g69-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      do {
        let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
        let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
        let scope = BackendArrivalB8OwnerScope(subject: "g69-synthetic-account", device: device,
          epoch: 1, directory: root.appendingPathComponent("arrival"), fence: fence, required: { _ in true })
        let file = scope.directory.appendingPathComponent("definitions.json")
        let ports = Ports(), sessions = Sessions(gate: sessionGate)
        let owner = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
          sessions: sessions, ports: ports)
        try await owner.arrivalB8Bind(scope, file: file)
        let definition = try BackendArrivalBackgroundDefinition(itemId: "dev-root", name: "Project server",
          platform: "macos", program: ToolRef(toolId: "npm"), args: [.literal("run"), .literal("dev")],
          cwd: PortablePath(anchor: .project, projectId: "project", rootId: "root"), ports: [41969])
        let entry = try await owner.arrivalB8Admit(definition, device: device, epoch: 1, fence: fence)
        let lease = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(),
          itemId: entry.recordId, deviceId: device, requestId: UUID().uuidString.lowercased(),
          definitionHash: entry.rawSha256, fence: "1")
        return .init(root: root, file: file, account: account, attachment: attachment, fence: fence,
          scope: scope, owner: owner, ports: ports, sessions: sessions, definition: definition, entry: entry,
          lease: lease, permit: Permit(lease), spawn: Spawn(mode: mode), invocation: .init(
            executable: "/usr/bin/true", arguments: ["run", "dev"], cwd: root.path, environment: [:], ports: [41969]))
      } catch {
        try FileManager.default.removeItem(at: root)
        throw error
      }
    }
    func cleanup() throws { try FileManager.default.removeItem(at: root) }
    func launch(lease: BackendArrivalBackgroundLeaseV2? = nil,
      permit: Permit? = nil, invocation: BackendArrivalBackgroundInvocation? = nil,
      account: String? = nil, fence: BackendArrivalW6Background.Fence? = nil,
      current: (@Sendable () async throws -> BackendArrivalBackgroundInvocation)? = nil,
      required: @Sendable () throws -> Bool = { true }) async throws -> BackendArrivalBackgroundStart {
      let value = invocation ?? self.invocation
      return try await owner.arrivalLaunchV2(value, lease: lease ?? self.lease, permit: permit ?? self.permit,
        account: account ?? scope.subject, fence: fence ?? self.fence,
        currentInvocation: current ?? { value }, required: required, spawn: spawn.start)
    }
    func changedLease(leaseId: String? = nil, itemId: String? = nil, deviceId: String? = nil,
      requestId: String? = nil, hash: String? = nil, fence: String? = nil) -> BackendArrivalBackgroundLeaseV2 {
      .init(leaseId: leaseId ?? lease.leaseId, itemId: itemId ?? lease.itemId,
        deviceId: deviceId ?? lease.deviceId, requestId: requestId ?? lease.requestId,
        definitionHash: hash ?? lease.definitionHash, fence: fence ?? lease.fence)
    }
  }

  private func failure<T>(_ operation: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async -> (any Error)? {
    do {
      _ = try await operation()
      XCTFail("The operation must refuse", file: file, line: line)
      return nil
    } catch { return error }
  }

  func testFreshClaimUUIDIsIndependentOfRetainedOriginal() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    XCTAssertNotEqual(f.entry.versionId, f.lease.requestId)
    let outcome = try await f.launch()
    XCTAssertEqual(outcome, .started(runId: f.lease.leaseId))
    XCTAssertEqual(f.spawn.received, [f.lease])
    XCTAssertEqual(f.spawn.count, 1)
    XCTAssertGreaterThanOrEqual(f.permit.consumptions, 2)
    let saved = try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: f.file))
    XCTAssertEqual(saved.active["background:dev-root"], f.entry)
  }

  func testExactReceiptDeduplicatesAtRealOwner() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let first = try await f.launch(), replay = try await f.launch()
    XCTAssertEqual(first, replay)
    XCTAssertEqual(f.spawn.count, 1)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
  }

  func testEveryImmutableReceiptFieldCannotReplaceLiveOwner() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let replacements = [
      f.changedLease(leaseId: UUID().uuidString.lowercased()),
      f.changedLease(itemId: "dev-other"), f.changedLease(deviceId: Self.deviceB),
      f.changedLease(requestId: UUID().uuidString.lowercased()),
      f.changedLease(hash: String(repeating: "0", count: 64)), f.changedLease(fence: "2")
    ]
    for replacement in replacements {
      _ = await failure { try await f.launch(lease: replacement, permit: Permit(replacement)) }
    }
    XCTAssertEqual(f.spawn.count, 1)
    XCTAssertFalse(try f.spawn.child().confirmedExited)
  }

  func testSameBytesWithDifferentActualOriginalStillRefusesFinalCommit() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let other = try BackendArrivalBackgroundDefinition(itemId: f.definition.itemId, name: "Edited name",
      platform: "macos", program: f.definition.program, args: f.definition.args,
      cwd: f.definition.cwd, ports: f.definition.ports)
    let gate = Gate()
    let task = Task { try await f.launch(current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    _ = try await f.owner.arrivalB8Admit(other, device: f.scope.device, epoch: 1, fence: f.fence)
    let replacement = try await f.owner.arrivalB8Admit(f.definition, device: f.scope.device, epoch: 1, fence: f.fence)
    XCTAssertEqual(replacement.rawSha256, f.entry.rawSha256)
    XCTAssertNotEqual(replacement.versionId, f.entry.versionId)
    await gate.resume()
    let outcome = try await task.value
    XCTAssertEqual(outcome, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testInvocationIsResolvedAgainAfterPortAwait() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let calls = Counter()
    let outcome = try await f.launch(current: {
      if calls.increment() == 1 { return f.invocation }
      return .init(executable: f.invocation.executable, arguments: ["run", "serve"], cwd: f.root.path,
        environment: [:], ports: f.invocation.ports)
    })
    XCTAssertEqual(outcome, .notStarted)
    XCTAssertEqual(calls.value, 2)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testOriginalArgumentsEnvironmentAndPortsCannotBeSubstituted() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let values = [
      BackendArrivalBackgroundInvocation(executable: "/usr/bin/true", arguments: ["run", "start"],
        cwd: f.root.path, environment: [:], ports: f.invocation.ports),
      .init(executable: "/usr/bin/true", arguments: f.invocation.arguments,
        cwd: f.root.path, environment: ["PORT": "41969"], ports: f.invocation.ports),
      .init(executable: "/usr/bin/true", arguments: f.invocation.arguments,
        cwd: f.root.path, environment: [:], ports: [41970])
    ]
    for value in values { _ = await failure { try await f.launch(invocation: value) } }
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testWrongAccountDeviceAndActualAccountLifetimeCannotReachSpawner() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = await failure { try await f.launch(account: "other-account") }
    _ = await failure { try await f.launch(lease: f.changedLease(deviceId: Self.deviceB)) }
    let foreign = BackendArrivalW6Background.Fence(account: CloudArrivalWriteLifetime(),
      local: CloudArrivalWriteLifetime(), current: {})
    _ = await failure { try await f.launch(fence: foreign) }
    let reads = await f.ports.reads
    XCTAssertEqual(reads, 0)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testAccountAndAttachmentCancellationAfterAwaitPreventsFinalSpawn() async throws {
    for revokeAccount in [true, false] {
      let f = try await Fixture.make()
      defer { try? f.cleanup() }
      let outcome = try await f.launch(current: {
        if revokeAccount { f.account.invalidate() } else { f.attachment.invalidate() }
        return f.invocation
      })
      XCTAssertEqual(outcome, .notStarted)
      XCTAssertEqual(f.spawn.count, 0)
      let owned = await f.owner.arrivalB8OwnedRuns()
      XCTAssertEqual(owned, 0)
    }
  }

  func testFinalLocalChoiceIsCheckedAfterAllSuspensions() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let outcome = try await f.launch(required: { false })
    XCTAssertEqual(outcome, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testReplacementAttachmentCannotInheritSuspendedLaunchReservation() async throws {
    let f = try await Fixture.make(), gate = Gate()
    defer { try? f.cleanup() }
    let pending = Task { try await f.launch(current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    let fence = BackendArrivalW6Background.Fence(account: f.account,
      local: CloudArrivalWriteLifetime(), current: {})
    let replacement = BackendArrivalB8OwnerScope(subject: f.scope.subject, device: f.scope.device,
      epoch: 1, directory: f.scope.directory, fence: fence, required: { _ in true })
    try await f.owner.arrivalB8Bind(replacement, file: f.file)
    await gate.resume()
    let outcome = try await pending.value
    XCTAssertEqual(outcome, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testExpiredSleepWakePartitionAuthAndDroppedRenewalCannotStart() async throws {
    // These cases exercise the adapter's consumption of a refused permit. They
    // do not claim to implement or prove G29's service/deadline coordinator.
    for event in ["expiry", "sleep-wake", "partition", "auth-loss", "dropped-renewal"] {
      let f = try await Fixture.make()
      defer { try? f.cleanup() }
      if event == "expiry" || event == "sleep-wake" { f.permit.wake(at: 100) }
      else { f.permit.revoke() }
      let outcome = try await f.launch()
      XCTAssertEqual(outcome, .notStarted, event)
      XCTAssertEqual(f.spawn.count, 0, event)
    }
  }

  func testHistoricalStartedReplayCannotBypassExpiredPermit() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    f.permit.wake(at: 100)
    let error = await failure { try await f.launch() }
    XCTAssertEqual(error as? Failure, .authority)
    XCTAssertEqual(f.spawn.count, 1)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
  }

  func testTwoSyntheticDevicesCompeteAndOnlyExactActiveReceiptReachesOwner() async throws {
    let a = try await Fixture.make(), b = try await Fixture.make(device: Self.deviceB)
    defer { try? a.cleanup(); try? b.cleanup() }
    let claims = Claims()
    let gate = Gate()
    let pending = Task { await gate.pause(); return try await claims.claim(a.entry, device: Self.deviceA, generation: 0) }
    let acquired = try await claims.claim(b.entry, device: Self.deviceB, generation: 0)
    let winner = try XCTUnwrap(acquired)
    await gate.resume()
    let error = await failure { try await pending.value }
    XCTAssertEqual(error as? Failure, .conflict)
    let busy = try await claims.claim(a.entry, device: Self.deviceA, generation: 1)
    XCTAssertNil(busy)
    let outcome = try await b.launch(lease: winner, permit: Permit(winner))
    XCTAssertEqual(outcome, .started(runId: winner.leaseId))
    XCTAssertEqual(b.spawn.received, [winner])
    XCTAssertEqual(a.spawn.count, 0)
  }

  func testAmbiguousSpawnRetainsSameReservationUntilExitCanBeProved() async throws {
    let f = try await Fixture.make(mode: .ambiguous)
    defer { try? f.cleanup() }
    let first = await failure { try await f.launch() }
    XCTAssertEqual(first as? Failure, .ambiguous)
    let replay = await failure { try await f.launch() }
    XCTAssertEqual(replay as? BackendArrivalB8Failure, .unconfirmedStart)
    let confirmation = await failure { try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease) }
    XCTAssertEqual(confirmation as? BackendArrivalB8Failure, .unconfirmedStart)
    XCTAssertEqual(f.spawn.count, 1)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
  }

  func testWrongChildRunIdentityIsRetainedAndNeverReportedStarted() async throws {
    let f = try await Fixture.make(mode: .wrongRun)
    defer { try? f.cleanup() }
    let error = await failure { try await f.launch() }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .unconfirmedStart)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
    try f.spawn.child().confirmExit()
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease)
    let remaining = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(remaining, 0)
  }

  func testImmediateChildExitDoesNotReturnAStartedSuccess() async throws {
    let f = try await Fixture.make(mode: .exited)
    defer { try? f.cleanup() }
    let error = await failure { try await f.launch() }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .unconfirmedStart)
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 0)
  }

  func testLiveChildCannotBeCalledConfirmedWhenNativeFencingIsUnavailable() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let error = await failure { try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease) }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable)
    XCTAssertFalse(try f.spawn.child().confirmedExited)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
    _ = await failure { try await f.launch() }
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testConfirmedExactExitRemainsCallableAfterAccountAndAttachmentRevocation() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    f.account.invalidate()
    f.attachment.invalidate()
    try f.spawn.child().confirmExit()
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease)
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 0)
  }

  func testOldConfirmationCannotFenceReplacementReceipt() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let old = try f.spawn.child()
    old.confirmExit()
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease)
    let replacement = f.changedLease(leaseId: UUID().uuidString.lowercased(),
      requestId: UUID().uuidString.lowercased(), fence: "2")
    _ = try await f.launch(lease: replacement, permit: Permit(replacement))
    let error = await failure { try await f.owner.arrivalFenceAndConfirmExit(lease: f.lease) }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .changed)
    let replacementChild = try f.spawn.child()
    XCTAssertFalse(replacementChild.confirmedExited)
    let replay = try await f.launch(lease: replacement, permit: Permit(replacement))
    XCTAssertEqual(replay, .started(runId: replacement.leaseId))
    XCTAssertEqual(f.spawn.count, 2)
  }

  func testForeignConfirmationNeverTouchesOtherItemOrSharedSession() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    try await f.owner.arrivalFenceAndConfirmExit(lease: f.changedLease(itemId: "unrelated"))
    XCTAssertFalse(try f.spawn.child().confirmedExited)
    let opens = await f.sessions.opens
    XCTAssertEqual(opens, 0)
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testOrdinaryStartUsesSameFolderReservationDuringV2Await() async throws {
    let f = try await Fixture.make(), gate = Gate()
    defer { try? f.cleanup() }
    let pending = Task { try await f.launch(current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    let status = try await f.owner.start(folder: f.root.path,
      context: .init(caller: .nativeApp, ownerID: BackendCompositionRoot.appOwnerID))
    XCTAssertEqual(status["status"].string, "starting")
    let opens = await f.sessions.opens
    XCTAssertEqual(opens, 0)
    await gate.resume()
    _ = try await pending.value
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testV2CannotEnterWhileOrdinaryShellStartOwnsFolder() async throws {
    let gate = Gate(), f = try await Fixture.make(sessionGate: gate)
    defer { try? f.cleanup() }
    try Data(#"{"scripts":{"dev":"synthetic-command"}}"#.utf8).write(to: f.root.appendingPathComponent("package.json"))
    let ordinary = Task { try await f.owner.start(folder: f.root.path,
      context: .init(caller: .nativeApp, ownerID: BackendCompositionRoot.appOwnerID)) }
    await gate.waitEntered()
    let error = await failure { try await f.launch() }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .busy)
    await gate.resume()
    _ = try await ordinary.value
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testSecondItemCannotUseAlreadyReservedFolder() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let other = try BackendArrivalBackgroundDefinition(itemId: "dev-other", name: "Other project root",
      platform: "macos", program: f.definition.program, args: f.definition.args,
      cwd: PortablePath(anchor: .project, projectId: "project", rootId: "other"), ports: f.definition.ports)
    let entry = try await f.owner.arrivalB8Admit(other, device: f.scope.device, epoch: 1, fence: f.fence)
    let lease = f.changedLease(leaseId: UUID().uuidString.lowercased(), itemId: entry.recordId,
      requestId: UUID().uuidString.lowercased(), hash: entry.rawSha256)
    let error = await failure { try await f.launch(lease: lease, permit: Permit(lease)) }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .busy)
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testLegacyLaunchCannotBypassV2FolderReservation() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let other = try BackendArrivalBackgroundDefinition(itemId: "dev-legacy", name: "Legacy root",
      platform: "macos", program: f.definition.program, args: f.definition.args,
      cwd: PortablePath(anchor: .project, projectId: "project", rootId: "legacy"), ports: f.definition.ports)
    let entry = try await f.owner.arrivalB8Admit(other, device: f.scope.device, epoch: 1, fence: f.fence)
    let legacy = BackendArrivalBackgroundLease(leaseId: "legacy", itemId: entry.recordId,
      deviceId: f.scope.device, requestId: entry.versionId, definitionHash: entry.rawSha256)
    let error = await failure {
      try await f.owner.arrivalB8Launch(f.invocation, lease: legacy, account: f.scope.subject,
        fence: f.fence, claims: UnavailableClaims(), currentInvocation: { f.invocation },
        required: { true }, spawn: { _, _ in throw Failure.reused })
    }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .busy)
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testFailedPortObservationCannotBecomeACompleteNoProcessLaunch() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    await f.ports.set(fails: true)
    let outcome = try await f.launch()
    XCTAssertEqual(outcome, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 0)
  }

  func testOccupiedPortAndMissingExecutableDoNotAttemptSpawn() async throws {
    for occupied in [true, false] {
      let f = try await Fixture.make()
      defer { try? f.cleanup() }
      if occupied { await f.ports.set(occupied: 41969) }
      let invocation = BackendArrivalBackgroundInvocation(executable: occupied ? "/usr/bin/true" : f.root.appendingPathComponent("absent").path,
        arguments: f.invocation.arguments, cwd: f.root.path, environment: [:], ports: f.invocation.ports)
      let outcome = try await f.launch(invocation: invocation)
      XCTAssertEqual(outcome, .notStarted)
      XCTAssertEqual(f.spawn.count, 0)
    }
  }

  func testNativeBoundaryRefusesBeforeAnySpawnWithValidPermit() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let executor = BackendDevProcessExecutor()
    XCTAssertThrowsError(try executor.arrivalSpawn(f.invocation, runId: "owner-chosen-run",
      lease: f.lease, permit: f.permit, inheritedEnvironment: [:])) { error in
      XCTAssertEqual(error as? BackendDevProcessExecutor.ArrivalSpawnUnavailable, .nativeGroupFencing)
    }
    XCTAssertEqual(f.permit.consumptions, 1)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testNativeUnavailabilityIsAProvenNotStartedAtActualDevOwner() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let executor = BackendDevProcessExecutor()
    let outcome = try await f.owner.arrivalLaunchV2(f.invocation, lease: f.lease, permit: f.permit,
      account: f.scope.subject, fence: f.fence, currentInvocation: { f.invocation }, required: { true },
      spawn: { invocation, run, lease, permit in
        try executor.arrivalSpawn(invocation, runId: run, lease: lease, permit: permit, inheritedEnvironment: [:])
      })
    XCTAssertEqual(outcome, .notStarted)
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 0)
  }

  func testMalformedV2ReceiptNeverReachesPermitOrProcessBoundary() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let malformed = [f.changedLease(leaseId: "legacy"), f.changedLease(deviceId: "device"),
      f.changedLease(requestId: "69000000-0000-4000-8000-ABCDEFABCDEF"), f.changedLease(itemId: ""),
      f.changedLease(hash: String(repeating: "F", count: 64)), f.changedLease(fence: "0"),
      f.changedLease(fence: "01"), f.changedLease(fence: "9223372036854775808")]
    for lease in malformed {
      XCTAssertThrowsError(try BackendDevProcessExecutor().arrivalSpawn(f.invocation,
        runId: "fixture", lease: lease, permit: f.permit, inheritedEnvironment: [:]))
    }
    XCTAssertEqual(f.permit.consumptions, 0)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testArbitraryAdmittedCommandIsNotDevOwnership() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let arbitrary = try BackendArrivalBackgroundDefinition(itemId: "personal-job", name: "Personal",
      platform: "macos", program: ToolRef(toolId: "shell"), args: [], cwd: PortablePath(anchor: .home))
    let entry = try await f.owner.arrivalB8Admit(arbitrary, device: f.scope.device, epoch: 1, fence: f.fence)
    let lease = f.changedLease(itemId: entry.recordId, hash: entry.rawSha256)
    _ = await failure { try await f.launch(lease: lease, permit: Permit(lease)) }
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testAbsentOwnerAndCorruptInventoryAreDistinctFromTrueZero() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let owner = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
      sessions: Sessions(), ports: Ports())
    let absent = await failure { try await owner.arrivalB8Definitions() }
    XCTAssertEqual(absent as? BackendArrivalB8Failure, .ownerUnavailable)
    let emptyFile = f.root.appendingPathComponent("empty/definitions.json")
    try await owner.arrivalB8Bind(f.scope, file: emptyFile)
    let zero = try await owner.arrivalB8Definitions()
    XCTAssertTrue(zero.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: emptyFile.path))
    try FileManager.default.createDirectory(at: emptyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("corrupt".utf8).write(to: emptyFile)
    let corrupt = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
      sessions: Sessions(), ports: Ports())
    _ = await failure { try await corrupt.arrivalB8Bind(f.scope, file: emptyFile) }
    _ = await failure { try await corrupt.arrivalB8Definitions() }
    // A failed rebind must also retire the previous scope on an already-active
    // owner. Its legacy entry point cannot reuse the previous valid records.
    _ = await failure { try await f.owner.arrivalB8Bind(f.scope, file: emptyFile) }
    _ = await failure { try await f.owner.arrivalB8Definitions() }
    let legacy = BackendArrivalBackgroundLease(leaseId: "legacy", itemId: f.entry.recordId,
      deviceId: f.scope.device, requestId: f.entry.versionId, definitionHash: f.entry.rawSha256)
    let calls = Counter()
    let error = await failure {
      try await f.owner.arrivalB8Launch(f.invocation, lease: legacy, account: f.scope.subject,
        fence: f.fence, claims: UnavailableClaims(), currentInvocation: { f.invocation },
        required: { true }, spawn: { _, _ in _ = calls.increment(); throw Failure.reused })
    }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable)
    XCTAssertEqual(calls.value, 0)
  }

  func testRetainedBinDefinitionCannotBeLaunchedOrReadAsAnActiveDefinition() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let actor = CloudDeleteActor(by: .person, mac: Self.deviceA, macName: "Synthetic Mac", at: 1000,
      group: UUID().uuidString.lowercased())
    _ = try await f.owner.arrivalB8Legacy(.delete([BackendArrivalB8Records.item(f.entry)], [f.entry], .everywhere, actor))
    let rows = try await f.owner.arrivalB8Definitions()
    XCTAssertTrue(rows.isEmpty)
    _ = await failure { try await f.launch() }
    XCTAssertEqual(f.spawn.count, 0)
    let records = try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: f.file))
    XCTAssertEqual(records.bins["background:dev-root"]?.entry, f.entry)
  }

  func testCloudOnlyLocalMarkPreventsAutomaticLaunch() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    let actor = CloudDeleteActor(by: .person, mac: Self.deviceA, macName: "Synthetic Mac", at: 1000,
      group: UUID().uuidString.lowercased())
    _ = try await f.owner.arrivalB8Legacy(.delete([BackendArrivalB8Records.item(f.entry)], [f.entry], .cloud, actor))
    _ = await failure { try await f.launch() }
    XCTAssertEqual(f.spawn.count, 0)
    let mark = await f.owner.arrivalB8Mark(f.entry)
    XCTAssertEqual(mark?.mark, .onlyOnThisMac)
  }

  func testOwnerStopDuringPreparationRefusesWithoutOpeningOrStoppingSessions() async throws {
    let f = try await Fixture.make(), gate = Gate()
    defer { try? f.cleanup() }
    let pending = Task { try await f.launch(current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    await f.owner.stop()
    await gate.resume()
    let outcome = try await pending.value
    XCTAssertEqual(outcome, .notStarted)
    let opens = await f.sessions.opens
    XCTAssertEqual(opens, 0)
    XCTAssertEqual(f.spawn.count, 0)
  }

  func testConcurrentExactStartSharesReservationBeforeProcessHandoff() async throws {
    let f = try await Fixture.make(), gate = Gate()
    defer { try? f.cleanup() }
    let pending = Task { try await f.launch(current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    let error = await failure { try await f.launch() }
    XCTAssertEqual(error as? BackendArrivalB8Failure, .unconfirmedStart)
    await gate.resume()
    let outcome = try await pending.value
    XCTAssertEqual(outcome, .started(runId: f.lease.leaseId))
    XCTAssertEqual(f.spawn.count, 1)
  }

  func testAttachmentStopDrainsSubscriptionAndStageWhileRetainingV2Custody() async throws {
    let f = try await Fixture.make()
    defer { try? f.cleanup() }
    _ = try await f.launch()
    let subscription = Subscription()
    let paths = try BackendArrivalPaths(anchors: [.init(identity: f.definition.cwd, localPath: f.root.path)])
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(
      projects: { .init(records: [], locations: []) }, sessionFolders: { [] }, servers: { [] }, devices: { [] },
      canonicalDirectory: { $0 }, mappedDestination: { _, _ in nil }),
      home: f.root, deck: f.root.appendingPathComponent("deck"), occupied: { _ in false })
    let background = try BackendArrivalBackground(deviceId: f.scope.device,
      ports: .init(definitions: { try await f.owner.arrivalB8Definitions() }, paths: { paths },
        authorize: { _ in false }, secret: { _ in nil }, lease: UnavailableClaims(),
        execution: UnavailableExecution(), changed: { _ in }))
    let owners = BackendArrivalW6Background.Owners(discovery: discovery, background: background,
      revision: { try await f.owner.arrivalB8Revision($0) }, projectIds: { [] }, disposition: { _ in .required },
      apply: { entry, _, fence in try await f.owner.arrivalB8Apply(entry, fence: fence, required: { true }) },
      manual: .init(), changes: { subscription.stream }, detach: { _ = subscription.detach.increment() })
    let wrapper = BackendArrivalW6Background(owners: owners, lifetime: f.account,
      check: {}, changed: { _ in }, attachment: f.attachment)
    try await wrapper.start()
    let bytes = try CloudWire.canonical(f.entry.payload)
    try await wrapper.stage(entry: f.entry)
    try await wrapper.write(entry: f.entry, offset: .zero, bytes: bytes)
    await wrapper.stop()
    await wrapper.stop()
    XCTAssertEqual(subscription.terminated.value, 1)
    XCTAssertEqual(subscription.detach.value, 1)
    _ = await failure { try await wrapper.verifyAndCommit(entry: f.entry) }
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 1)
    XCTAssertFalse(try f.spawn.child().confirmedExited)
    XCTAssertEqual(f.spawn.count, 1)
  }

  private final class Subscription: Sendable {
    let stream: AsyncStream<String>
    let continuation: AsyncStream<String>.Continuation
    let terminated = Counter()
    let detach = Counter()
    init() {
      let pair = AsyncStream<String>.makeStream()
      stream = pair.stream
      continuation = pair.continuation
      let terminated = self.terminated
      continuation.onTermination = { _ in _ = terminated.increment() }
    }
  }

  private struct UnavailableClaims: BackendArrivalBackgroundLeasePort {
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) async throws -> BackendArrivalBackgroundClaim { throw Failure.authority }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool { throw Failure.authority }
    func release(_ lease: BackendArrivalBackgroundLease) async throws { throw Failure.authority }
  }

  private struct UnavailableExecution: BackendArrivalBackgroundExecutionPort {
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { throw Failure.authority }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { throw Failure.authority }
    func start(_ invocation: BackendArrivalBackgroundInvocation,
      lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart { throw Failure.authority }
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() -> Int { lock.withLock { count += 1; return count } }
  }
}
