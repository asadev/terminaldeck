import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Written fixtures for the later joined proof. No real process, service, Keychain or provider is used.
final class ArrivalB8BackgroundTests: XCTestCase, @unchecked Sendable {
  private let device = "b8000000-0000-4000-8000-000000000001"

  private actor Claims: BackendArrivalBackgroundLeasePort {
    enum Mode: Equatable, Sendable { case available, busy, foreign, unavailable }
    var mode = Mode.available
    var held: BackendArrivalBackgroundLease?
    var releases = 0
    var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    func set(_ mode: Mode) { self.mode = mode }
    func claim(itemId: String, deviceId: String, requestId: String, definitionHash: String) async throws -> BackendArrivalBackgroundClaim {
      if mode == .unavailable { throw BackendArrivalB8Failure.accountClaimUnavailable }
      if mode == .busy { return .busy }
      if let held {
        return held.itemId == itemId && held.deviceId == deviceId && held.requestId == requestId
          && held.definitionHash == definitionHash ? .acquired(held) : .busy
      }
      let lease = BackendArrivalBackgroundLease(leaseId: UUID().uuidString.lowercased(), itemId: itemId,
        deviceId: mode == .foreign ? UUID().uuidString.lowercased() : deviceId, requestId: requestId, definitionHash: definitionHash)
      held = lease
      return .acquired(lease)
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool { held == lease }
    func release(_ lease: BackendArrivalBackgroundLease) async throws {
      guard held == lease else { throw BackendArrivalB8Failure.changed }
      releases += 1
      held = nil
      let waiters = releaseWaiters
      releaseWaiters = []
      waiters.forEach { $0.resume() }
    }
    func waitReleased() async {
      if releases > 0 { return }
      await withCheckedContinuation { releaseWaiters.append($0) }
    }
  }
  private actor Ports: BackendDevPortScanning {
    var occupied: [Int] = []
    var fail = false
    func set(occupied: [Int] = [], fail: Bool = false) { self.occupied = occupied; self.fail = fail }
    func scan(force: Bool) async throws -> [BackendDevPort] {
      if fail { throw BackendArrivalB8Failure.ownerUnavailable }
      return occupied.map { .init(port: $0, process: "fixture", guessed: false, ours: false,
        ipv4: true, ipv6: true, pid: nil, parentPID: nil) }
    }
  }
  private struct Sessions: BackendDevSessionAccess {
    func openShell(folder: String, context: NativeRPCContext) async throws -> String { throw BackendArrivalB8Failure.ownerUnavailable }
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws { throw BackendArrivalB8Failure.ownerUnavailable }
    func output(sessionID: String, context: NativeRPCContext) async throws -> String { "" }
    func alive(sessionID: String) async -> Bool { false }
  }
  private final class Child: BackendArrivalB8Child, @unchecked Sendable {
    let runId: String
    private let lock = NSLock()
    private var callback: (@Sendable () -> Void)?
    private var ended = false
    init(_ id: String) { runId = id }
    var confirmedExited: Bool { lock.withLock { ended } }
    func onExit(_ callback: @escaping @Sendable () -> Void) { lock.withLock { self.callback = callback } }
    func exit() {
      let callback = lock.withLock { () -> (@Sendable () -> Void)? in
        ended = true
        let result = self.callback
        self.callback = nil
        return result
      }
      callback?()
    }
  }
  private final class Spawn: @unchecked Sendable {
    private let lock = NSLock()
    private var children: [Child] = []
    private var attempted = 0
    private var uncertainValue = false
    var uncertain: Bool {
      get { lock.withLock { uncertainValue } }
      set { lock.withLock { uncertainValue = newValue } }
    }
    func start(_ invocation: BackendArrivalBackgroundInvocation, _ id: String) throws -> any BackendArrivalB8Child {
      try lock.withLock {
        attempted += 1
        if uncertainValue { throw BackendArrivalB8Failure.unconfirmedStart }
        let child = Child(id)
        children.append(child)
        return child
      }
    }
    var count: Int { lock.withLock { attempted } }
    func first() throws -> Child {
      try lock.withLock {
        guard let child = children.first else { throw BackendArrivalB8Failure.changed }
        return child
      }
    }
  }
  private struct Fixture: Sendable {
    let root: URL
    let account: CloudArrivalWriteLifetime
    let local: CloudArrivalWriteLifetime
    let fence: BackendArrivalW6Background.Fence
    let scope: BackendArrivalB8OwnerScope
    let owner: BackendDevServers
    let ports: Ports
    let claims: Claims
    let spawn: Spawn
    let entry: ArrivalEntry
    let invocation: BackendArrivalBackgroundInvocation
    static func make(device: String, port: Int? = nil) async throws -> Self {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b8-" + UUID().uuidString.lowercased())
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
      let fence = BackendArrivalW6Background.Fence(account: account, local: local, current: {})
      let scope = BackendArrivalB8OwnerScope(subject: "fixture-account", device: device, epoch: 1,
        directory: root.appendingPathComponent("account/arrival"), fence: fence, required: { _ in true })
      let ports = Ports()
      let files = BackendFilesystemService(authority: .init(scope: { _ in .local }))
      let owner = BackendDevServers(files: files, sessions: Sessions(), ports: ports)
      try await owner.arrivalB8Bind(scope, file: scope.directory.appendingPathComponent("definitions.json"))
      let definition = try BackendArrivalBackgroundDefinition(itemId: "fixture-server", name: "Fixture",
        platform: "macos", program: ToolRef(toolId: "fixture"), args: [], cwd: PortablePath(anchor: .home), ports: port.map { [$0] } ?? [])
      let entry = try await owner.arrivalB8Admit(definition, device: device, epoch: 1, fence: fence)
      return .init(root: root, account: account, local: local, fence: fence, scope: scope, owner: owner,
        ports: ports, claims: Claims(), spawn: Spawn(), entry: entry,
        invocation: .init(executable: "/usr/bin/true", arguments: [], cwd: root.path,
          environment: [:], ports: port.map { [$0] } ?? []))
    }
    func lease() async throws -> BackendArrivalBackgroundLease {
      guard case .acquired(let lease) = try await claims.claim(itemId: entry.recordId, deviceId: scope.device,
        requestId: entry.versionId, definitionHash: entry.rawSha256) else { throw BackendArrivalB8Failure.busy }
      return lease
    }
    func launch(_ lease: BackendArrivalBackgroundLease,
      current: (@Sendable () async throws -> BackendArrivalBackgroundInvocation)? = nil) async throws -> BackendArrivalBackgroundStart {
      try await owner.arrivalB8Launch(invocation, lease: lease, account: scope.subject, fence: fence,
        claims: claims, currentInvocation: current ?? { invocation }, required: { true }, spawn: spawn.start)
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
  }

  func testD1AbsentIsUnavailable() async throws {
    let boundary = BackendArrivalB8ClaimBoundary(owner: nil)
    do { _ = try await boundary.claim(itemId: "item", deviceId: device, requestId: UUID().uuidString.lowercased(), definitionHash: "hash"); XCTFail("D1 is absent") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .accountClaimUnavailable) }
  }
  func testD1SuppliedBusyIsDistinct() async throws {
    let claims = Claims()
    await claims.set(.busy)
    let result = try await BackendArrivalB8ClaimBoundary(owner: claims).claim(itemId: "item", deviceId: device,
      requestId: UUID().uuidString.lowercased(), definitionHash: "hash")
    XCTAssertEqual(result, .busy)
  }
  func testExternalSeamReplaysOnlyExactIdentity() async throws {
    let claims = Claims(), request = UUID().uuidString
    let first = try await claims.claim(itemId: "item", deviceId: device, requestId: request, definitionHash: "a")
    let second = try await claims.claim(itemId: "item", deviceId: device, requestId: request, definitionHash: "a")
    let mismatch = try await claims.claim(itemId: "item", deviceId: device, requestId: request, definitionHash: "b")
    XCTAssertEqual(first, second)
    XCTAssertEqual(mismatch, .busy)
  }
  func testTwoDevicesCompeteAtDeclaredExternalSeam() async throws {
    let claims = Claims(), request = UUID().uuidString
    _ = try await claims.claim(itemId: "item", deviceId: device, requestId: request, definitionHash: "a")
    let second = try await claims.claim(itemId: "item", deviceId: UUID().uuidString.lowercased(), requestId: request, definitionHash: "a")
    XCTAssertEqual(second, .busy)
  }
  func testActualOwnerDeduplicatesSameClaim() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    let first = try await f.launch(lease), second = try await f.launch(lease)
    XCTAssertEqual(first, second)
    XCTAssertEqual(f.spawn.count, 1)
  }
  func testActualOwnerRejectsDifferentRequestWhileOwned() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    _ = try await f.launch(lease)
    let other = BackendArrivalBackgroundLease(leaseId: "other", itemId: lease.itemId, deviceId: lease.deviceId,
      requestId: UUID().uuidString.lowercased(), definitionHash: lease.definitionHash)
    do { _ = try await f.launch(other); XCTFail("Existing child owns the item") } catch {}
    XCTAssertEqual(f.spawn.count, 1)
  }
  func testPortRaceIsCheckedInsideActualLaunchReservation() async throws {
    let f = try await Fixture.make(device: device, port: 42001)
    defer { try? f.remove() }
    let lease = try await f.lease()
    await f.ports.set(occupied: [42001])
    let result = try await f.launch(lease)
    XCTAssertEqual(result, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testFailedPortObservationProvesNoAttemptOccurred() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    await f.ports.set(fail: true)
    let result = try await f.launch(lease)
    XCTAssertEqual(result, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testAccountSwitchImmediatelyBeforeSpawnRefusesMutation() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    let result = try await f.launch(lease, current: { f.account.invalidate(); return f.invocation })
    XCTAssertEqual(result, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testAttachmentSwitchImmediatelyBeforeSpawnRefusesMutation() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    let result = try await f.launch(lease, current: { f.local.invalidate(); return f.invocation })
    XCTAssertEqual(result, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testChangedInvocationDoesNotSpawn() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    let result = try await f.launch(lease, current: {
      .init(executable: f.invocation.executable, arguments: ["different"], cwd: f.invocation.cwd, environment: [:], ports: [])
    })
    XCTAssertEqual(result, .notStarted)
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testAmbiguousStartRetainsFenceAndCannotDuplicate() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    f.spawn.uncertain = true
    let lease = try await f.lease()
    for _ in 0..<2 {
      do { _ = try await f.launch(lease); XCTFail("Ambiguous starts retain ownership") } catch {}
    }
    let owned = await f.owner.arrivalB8OwnedRuns(), released = await f.claims.releases
    XCTAssertEqual(owned, 1)
    XCTAssertEqual(released, 0)
    XCTAssertEqual(f.spawn.count, 1)
  }
  func testConfirmedExitReleasesExactClaim() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    _ = try await f.launch(lease)
    try f.spawn.first().exit()
    await f.claims.waitReleased()
    await f.owner.arrivalB8DrainExits()
    let owned = await f.owner.arrivalB8OwnedRuns(), released = await f.claims.releases
    XCTAssertEqual(owned, 0)
    XCTAssertEqual(released, 1)
  }
  func testAttachmentDetachLeavesRunningChildOwned() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease()
    _ = try await f.launch(lease)
    f.local.invalidate()
    let child = try f.spawn.first(), owned = await f.owner.arrivalB8OwnedRuns(), released = await f.claims.releases
    XCTAssertFalse(child.confirmedExited)
    XCTAssertEqual(owned, 1)
    XCTAssertEqual(released, 0)
  }
  func testManualVersionUseHonorsOriginalAttachmentFence() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    f.local.invalidate()
    do { try await f.owner.arrivalB8Use("background:" + f.entry.recordId, version: f.entry.versionId, fence: f.fence); XCTFail("Detached") }
    catch {}
  }
  func testW8AndW6UseOneAccountLock() throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), w8 = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
    let lease = BackendArrivalW8Delete.Lease(account: account, attachment: w8)
    let value = try lease.withMutation { try fence.withAttachmentMutation(account: account) { 17 } }
    XCTAssertEqual(value, 17)
  }
  func testForeignAccountCannotEnterAttachmentMutation() throws {
    let fence = BackendArrivalW6Background.Fence(account: CloudArrivalWriteLifetime(), local: CloudArrivalWriteLifetime(), current: {})
    XCTAssertThrowsError(try fence.withAttachmentMutation(account: CloudArrivalWriteLifetime()) { 1 })
  }
  func testDurableBackgroundAdmissionReplaysOriginal() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let definitions = try await f.owner.arrivalB8Definitions()
    let definition = try XCTUnwrap(definitions.first)
    let replay = try await f.owner.arrivalB8Admit(definition, device: UUID().uuidString.lowercased(), epoch: 8, fence: f.fence)
    XCTAssertEqual(replay, f.entry)
  }
  func testOriginalMetadataSurvivesOwnerReopen() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let reopened = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })), sessions: Sessions(), ports: f.ports)
    try await reopened.arrivalB8Bind(f.scope, file: f.scope.directory.appendingPathComponent("definitions.json"))
    let payload = f.entry.payload
    let record = BackendArrivalDefinitionSource.Record(kind: "background", recordId: f.entry.recordId,
      projectId: nil, payload: payload, rawSha256: f.entry.rawSha256)
    let revision = try await reopened.arrivalB8Revision(record)
    XCTAssertEqual(revision.versionId, f.entry.versionId)
    XCTAssertEqual(revision.originDeviceId, f.entry.originDeviceId)
    XCTAssertEqual(revision.keyEpoch, f.entry.keyEpoch)
  }
  func testOwnerChangesUnsubscribeExactly() async {
    let notices = BackendArrivalB8Notices(), stream = notices.stream()
    let task = Task { for await _ in stream { if Task.isCancelled { break } } }
    XCTAssertEqual(notices.count, 1)
    task.cancel()
    await task.value
    XCTAssertEqual(notices.count, 0)
  }
  func testSourceCannotInferDefinitionsFromProcesses() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-empty-" + UUID().uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })), sessions: Sessions(), ports: Ports())
    let fence = BackendArrivalW6Background.Fence(account: CloudArrivalWriteLifetime(), local: CloudArrivalWriteLifetime(), current: {})
    let scope = BackendArrivalB8OwnerScope(subject: "empty", device: device, epoch: 1, directory: root, fence: fence, required: { _ in true })
    try await owner.arrivalB8Bind(scope, file: root.appendingPathComponent("definitions.json"))
    let rows = try await owner.arrivalB8Definitions()
    XCTAssertTrue(rows.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("definitions.json").path))
  }
  func testAtomicOwnerJournalRejectsChangedBeforeImage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-journal-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("row.json")
    try Data("newer".utf8).write(to: file)
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.commit([.init(name: "row.json", before: Data("old".utf8), after: Data("incoming".utf8))], directory: root, subject: "fixture"))
    XCTAssertEqual(try Data(contentsOf: file), Data("newer".utf8))
  }
  func testAtomicOwnerJournalPublishesWholeLocalCut() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-journal-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let writes = (0..<3).map { BackendArrivalB8AtomicFiles.Write(name: "row-\($0).json", before: nil, after: Data("\($0)".utf8)) }
    try BackendArrivalB8AtomicFiles.commit(writes, directory: root, subject: "fixture")
    for write in writes { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(write.name)), write.after) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(BackendArrivalB8AtomicFiles.journalName).path))
  }
  func testAtomicOwnerJournalRefusesTraversal() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString.lowercased())
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.commit([.init(name: "../escape", before: nil, after: Data())], directory: root, subject: "fixture"))
  }
  private actor Gate {
    private var entered = false
    private var opened = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func pause() async {
      entered = true
      entryWaiters.forEach { $0.resume() }
      entryWaiters = []
      if !opened { await withCheckedContinuation { waiters.append($0) } }
    }
    func waitEntered() async { if !entered { await withCheckedContinuation { entryWaiters.append($0) } } }
    func open() { opened = true; waiters.forEach { $0.resume() }; waiters = [] }
  }
  func testConcurrentStartsShareActualExclusiveReservation() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = try await f.lease(), gate = Gate()
    let first = Task { try await f.launch(lease, current: { await gate.pause(); return f.invocation }) }
    await gate.waitEntered()
    do { _ = try await f.launch(lease); XCTFail("The first reservation still owns launch") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .unconfirmedStart) }
    await gate.open()
    let result = try await first.value
    XCTAssertEqual(result, .started(runId: lease.leaseId))
    XCTAssertEqual(f.spawn.count, 1)
  }
  func testDefinitionHashMismatchCannotReachSpawner() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let lease = BackendArrivalBackgroundLease(leaseId: "foreign", itemId: f.entry.recordId, deviceId: device,
      requestId: f.entry.versionId, definitionHash: String(repeating: "0", count: 64))
    do { _ = try await f.launch(lease); XCTFail("A different definition is not this launch") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
    XCTAssertEqual(f.spawn.count, 0)
  }
  func testRoutineReadProjectionDoesNotMutateSavedDefinition() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-routine-read-" + UUID().uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = BackendRoutinesStore(directory: root)
    _ = try owner.save(.init(id: "routine", name: "Routine", triggers: [.manual], folder: root.path, prompt: "Fixture", enabled: false))
    let file = URL(fileURLWithPath: try owner.routineFilePath("routine")), before = try Data(contentsOf: file)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path)])
    let rows = try owner.arrivalB8ReadDefinitions(paths: paths)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(try Data(contentsOf: file), before)
  }
  func testDetachedFenceRejectsUnstartedRoutineMutation() throws {
    let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: local, current: {})
    let permit = BackendArrivalB8RoutinePermit(commit: { operation in try fence.withMutation(operation) }, exited: {})
    local.invalidate()
    XCTAssertThrowsError(try permit.withSpawn { XCTFail("Detached routine cannot start") })
  }
  func testSourceWrapperUsesSameAttachmentLifetimeAsWriter() async throws {
    let f = try await Fixture.make(device: device)
    defer { try? f.remove() }
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: { .init(records: [], locations: []) },
      sessionFolders: { [] }, servers: { [] }, devices: { [] }, canonicalDirectory: { $0 }, mappedDestination: { _, _ in nil }),
      home: f.root, deck: f.root.appendingPathComponent("deck"), occupied: { _ in false })
    let execution = EmptyExecution()
    let background = try BackendArrivalBackground(deviceId: device, ports: .init(definitions: { try await f.owner.arrivalB8Definitions() },
      paths: { try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: f.root.path)]) },
      authorize: { _ in false }, secret: { _ in nil }, lease: f.claims, execution: execution, changed: { _ in }))
    let owners = BackendArrivalW6Background.Owners(discovery: discovery, background: background,
      revision: { try await f.owner.arrivalB8Revision($0) }, projectIds: { [] }, disposition: { _ in .required },
      apply: { entry, _, fence in try await f.owner.arrivalB8Apply(entry, fence: fence, required: { true }) },
      manual: .init(), changes: { await f.owner.arrivalB8Changes() }, detach: {})
    let coordinator = BackendArrivalW6Background(owners: owners, lifetime: f.account, check: {}, changed: { _ in }, attachment: f.local)
    await coordinator.stop()
    XCTAssertThrowsError(try f.fence.withMutation { 1 })
    let owned = await f.owner.arrivalB8OwnedRuns()
    XCTAssertEqual(owned, 0)
  }
  private struct EmptyExecution: BackendArrivalBackgroundExecutionPort {
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { false }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { false }
    func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart {
      throw BackendArrivalB8Failure.ownerUnavailable
    }
  }

  func testRoutineReadSurfaceHasNoPrivateKeeperPayload() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-visible-" + UUID().uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = BackendRoutinesStore(directory: root)
    let raw = "# Routine\n\nwhen: manual\nin: " + root.path + "\nenabled: no\narrival-b8: private-bin-payload\n\n---\n\nFixture prose\n"
    _ = try owner.saveText("routine", text: raw)
    let reply = owner.readText("routine")
    XCTAssertFalse(reply.text?.contains("private-bin-payload") == true)
    XCTAssertTrue(reply.text?.contains("Fixture prose") == true)
    XCTAssertNil(try owner.read("routine").routine?.unknown["arrival-b8"])
  }

}
