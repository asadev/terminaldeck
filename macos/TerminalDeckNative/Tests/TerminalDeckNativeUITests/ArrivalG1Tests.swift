import Foundation
import Darwin
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Write-only owner fixtures. Every path, identity and receipt belongs to this test's scratch tree.
final class ArrivalG1Tests: XCTestCase, @unchecked Sendable {
  private final class Choice: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    func set(_ value: Bool) { lock.withLock { self.value = value } }
    func read() -> Bool { lock.withLock { value } }
  }
  private actor Stage {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var entered: [CheckedContinuation<Void, Never>] = []
    private var open = false
    private var started = false
    func suspend() async {
      started = true
      let listeners = entered; entered = []
      listeners.forEach { $0.resume() }
      if !open { await withCheckedContinuation { waiting.append($0) } }
    }
    func waitEntered() async {
      if !started { await withCheckedContinuation { entered.append($0) } }
    }
    func finish() {
      open = true
      let listeners = waiting; waiting = []
      listeners.forEach { $0.resume() }
    }
    var drained: Bool { waiting.isEmpty && entered.isEmpty }
  }
  private actor Outbox: CloudOutboxPort {
    let stage: Stage?
    private(set) var queued: [CloudOperation] = []
    init(stage: Stage? = nil) { self.stage = stage }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
      await stage?.suspend()
      queued += operations
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1000)
    }
    func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unavailable }
    func flush() async throws -> [CloudReceipt] { throw CloudFailure.unavailable }
    func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
    func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unavailable }
    func register(adapter: any CloudDomainAdapter) async throws { throw CloudFailure.unavailable }
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
    func pull() async throws -> [CloudImportReceipt] { throw CloudFailure.unavailable }
    func setPaused(_ paused: Bool) async throws { throw CloudFailure.unavailable }
  }
  private struct Fixture: Sendable {
    static let subject = "11000000-0000-4000-8000-000000000001"
    static let device = "11000000-0000-4000-8000-000000000002"
    static let hash = CloudSyncBytes.hash(Data(("https://fixture.test\n" + subject).utf8))
    let root: URL
    let file: URL
    let folder: URL
    let accountRoot: URL
    let registry: BackendPROJRegistry
    let owner: BackendCloudLeanProjects
    let adapter: CloudBrainRecordAdapter
    let lifetime: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let fence: BackendArrivalW6Background.Fence
    let scope: BackendArrivalB8OwnerScope
    let choice: Choice
    static func make(root supplied: URL? = nil, folders: Bool = true) async throws -> Self {
      let root = (supplied ?? Bundle(for: ArrivalG1Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g1-" + UUID().uuidString.lowercased())).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let folder = root.appendingPathComponent("project")
      let file = root.appendingPathComponent("projects.json")
      if folders, !FileManager.default.fileExists(atPath: file.path) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
      let registry = BackendPROJRegistry(fileURL: file)
      if !FileManager.default.fileExists(atPath: file.path) {
        _ = try await registry.save(.init(id: "project", name: "Original", folders: folders ? [folder.path] : []))
      }
      let accountRoot = root.appendingPathComponent("cloud/" + hash)
      let account = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: device)
      let store = try CloudBrainAgentsStore(directory: accountRoot.appendingPathComponent("a2"), account: account, clock: .service { 1000 })
      let owner = BackendCloudLeanProjects(registry: registry, deleteStateRoot: root.appendingPathComponent("project-marks"))
      let adapter = try owner.adapter(store: store, account: account,
        origins: CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: hash))
      owner.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture Mac" }, serviceTime: { 1000 })
      let lifetime = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), choice = Choice()
      let fence = BackendArrivalW6Background.Fence(account: lifetime, local: attachment, current: {})
      let scope = BackendArrivalB8OwnerScope(subject: subject, device: device, epoch: 1,
        directory: accountRoot.appendingPathComponent("arrival"), fence: fence, required: { _ in choice.read() })
      if FileManager.default.fileExists(atPath: root.appendingPathComponent("code-backup.json").path) {
        await registry.arrivalBindMoveLedger(BackendCodeBackupLedger(file: root.appendingPathComponent("code-backup.json")))
      }
      try await registry.arrivalB8Bind(scope)
      if try await owner.notHere().isEmpty {
        _ = try await registry.arrivalB8Capture(device: device, epoch: 1, fence: fence)
      }
      return .init(root: root, file: file, folder: folder, accountRoot: accountRoot, registry: registry,
        owner: owner, adapter: adapter, lifetime: lifetime, attachment: attachment, fence: fence, scope: scope, choice: choice)
    }
    func reserve(_ projects: [String] = ["project"]) async throws -> BackendPROJRegistry.ArrivalRootReservation {
      try await registry.arrivalReserveRoots(projectIds: projects, expectedRevision: registry.arrivalB1RootRevision(), lifetime: lifetime)
    }
    func project() async throws -> PROJProject {
      guard let project = try await registry.projects().first(where: { $0.id == "project" }) else { throw CloudFailure.unavailable }
      return project
    }
    func original() throws -> ArrivalEntry {
      let keeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: scope.directory))
      guard let original = try BackendArrivalB8Keep.head(keeper, kind: "registry", id: "definitions", subject: scope.subject)?.active["projects:project"] else { throw CloudFailure.unavailable }
      return original
    }
    func incoming(name: String = "Imported") throws -> ArrivalEntry {
      let parent = try original()
      let current = try JSONDecoder().decode(BackendArrivalProject.self, from: CloudWire.canonical(parent.payload))
      let definition = BackendArrivalProject(projectId: "project", name: name, roots: current.roots)
      return try BackendArrivalB8Records.definition(kind: "projects", id: "project", project: "project",
        value: BackendArrivalB8Records.payload(definition), device: Self.device, epoch: 1, parent: parent, at: parent.modifiedAt + 1)
    }
    func paths(stage: Stage? = nil) throws -> BackendCloudBrainPaths {
      try BackendCloudBrainPaths(file: accountRoot.appendingPathComponent("paths.json"), allowedRoots: [root],
        subject: CloudSubject(issuer: "https://fixture.test", sub: Self.subject), deviceId: Self.device,
        outbox: Outbox(stage: stage), verifyRestore: { _, _ in true }, registry: registry, lifetime: lifetime)
    }
    func rootId() async throws -> String {
      guard let root = try await registry.cloudProjectRoots().first(where: { $0.projectID == "project" }) else { throw CloudFailure.unavailable }
      return root.rootID
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
  }
  private func refuse<T>(_ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await operation(); XCTFail("Expected the actual owner to refuse", file: file, line: line) }
    catch {
      XCTAssertTrue(error is BackendArrivalB8Failure || error is CloudFailure || error is CancellationError
        || error is BackendArrivalW8Delete.Failure || error is ArrivalPathFailure || error is ArrivalFailure,
        "Unexpected failure type: \(type(of: error))", file: file, line: line)
    }
  }

  // Six expanded owner races: two real staged root writers × three ordinary project writers.
  func testStagedRootEditAndImportExcludeSaveRemoveAndLead() async throws {
    for imported in [false, true] {
      for writer in 0..<3 {
        let f = try await Fixture.make(folders: false)
        let before = try f.registry.arrivalB1RootRevision()
        let reservation = try await f.reserve()
        let stage = Stage()
        let incoming = try f.incoming()
        let staged = Task {
          await stage.suspend()
          if imported {
            _ = try await f.registry.arrivalB8Apply(incoming, fence: f.fence, required: { true }, reservation: reservation)
          } else {
            var project = try await f.project(); project.folders = [f.root.appendingPathComponent("chosen").path]
            _ = try await f.registry.arrivalSave(project, reservation: reservation)
          }
          await reservation.release()
        }
        await stage.waitEntered()
        switch writer {
        case 0: await refuse { try await f.registry.save(.init(id: "project", name: "Racer")) }
        case 1: await refuse { try await f.registry.cloudDeleteEntryOnly("project") }
        default: await refuse { try await f.registry.setLead(projectID: "project", lead: "session:fixture", leadName: "Racer") }
        }
        XCTAssertEqual(try f.registry.arrivalB1RootRevision(), before)
        await stage.finish(); try await staged.value
        XCTAssertNotEqual(try f.registry.arrivalB1RootRevision(), before)
        let project = try await f.project()
        XCTAssertEqual(project.name, imported ? "Imported" : "Original")
        XCTAssertEqual(project.lead, "")
        let drained = await stage.drained; XCTAssertTrue(drained)
        try f.remove()
      }
    }
  }
  func testOrdinaryLeadAndMetadataEditsInvalidateOldRootRevision() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let revision = try f.registry.arrivalB1RootRevision()
    _ = try await f.registry.setLead(projectID: "project", lead: "session:fixture", leadName: "Fixture")
    await refuse { try await f.registry.arrivalReserveRoots(projectIds: ["project"], expectedRevision: revision, lifetime: f.lifetime) }
    let newer = try f.registry.arrivalB1RootRevision()
    var project = try await f.project(); project.name = "New name"
    _ = try await f.registry.save(project)
    XCTAssertNotEqual(try f.registry.arrivalB1RootRevision(), newer)
  }
  func testTwoRegistryInstancesCannotOverwriteACommittedRevision() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let second = BackendPROJRegistry(fileURL: f.file)
    _ = try await second.projects()
    var project = try await f.project(); project.name = "Winner"
    _ = try await f.registry.save(project)
    await refuse { try await second.save(.init(id: "project", name: "Stale")) }
    let current = try await f.project(); XCTAssertEqual(current.name, "Winner")
  }
  func testChoiceChangedDuringStageRefusesActualSave() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve(); await Task.yield(); f.choice.set(false)
    var project = try await f.project(); project.name = "Must not commit"
    await refuse { try await f.registry.arrivalSave(project, reservation: reservation) }
    await reservation.release()
    let current = try await f.project(); XCTAssertEqual(current.name, "Original")
  }
  func testRealCloudOnlyMarkChangedDuringStageRefusesActualSave() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve()
    _ = try await f.owner.deleteItems([.init(id: "project:project", kind: "project", name: "Original")], scope: .cloud,
      by: .init(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased()))
    var project = try await f.project(); project.name = "Must not commit"
    await refuse { try await f.registry.arrivalSave(project, reservation: reservation) }
    await reservation.release()
    let marks = try await f.owner.notHere(); XCTAssertEqual(marks.first?.mark, .onlyOnThisMac)
    let current = try await f.project(); XCTAssertEqual(current.name, "Original")
  }
  func testAccountCancellationAtFinalOwnerCommit() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve(); f.lifetime.invalidate()
    let before = try Data(contentsOf: f.file)
    await refuse { try await f.registry.arrivalSave(PROJProject(id: "project", name: "Forbidden"), reservation: reservation) }
    XCTAssertEqual(try Data(contentsOf: f.file), before)
    await reservation.release()
  }
  func testAttachmentCancellationAtFinalOwnerCommit() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve(); f.attachment.invalidate()
    XCTAssertThrowsError(try reservation.withCommit { XCTFail("Retired attachment entered the writer") })
    await reservation.release()
  }
  func testTaskCancellationAtFinalOwnerCommit() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve(), stage = Stage()
    let task = Task {
      await stage.suspend()
      return try reservation.withCommit { 1 }
    }
    await stage.waitEntered(); task.cancel(); await stage.finish()
    await refuse { try await task.value }
    await reservation.release()
    let drained = await stage.drained; XCTAssertTrue(drained)
  }
  func testProjectSubscriptionCancellationDrainsOnlyItsOwnListener() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let first = f.registry.arrivalB8Changes(), second = f.registry.arrivalB8Changes(), stage = Stage()
    let a = Task { for await _ in first {} }
    let b = Task { for await _ in second { await stage.suspend() } }
    XCTAssertEqual(f.registry.arrivalProjectSubscriberCount, 2)
    a.cancel(); await a.value
    XCTAssertEqual(f.registry.arrivalProjectSubscriberCount, 1)
    var project = try await f.project(); project.name = "Still observed"
    _ = try await f.registry.save(project)
    await stage.waitEntered(); b.cancel(); await stage.finish(); await b.value
    XCTAssertEqual(f.registry.arrivalProjectSubscriberCount, 0)
    let drained = await stage.drained; XCTAssertTrue(drained)
  }
  func testReadOnlyW8QueriesDoNotCommitAnotherRegistryCut() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let before = try Data(contentsOf: f.file), revision = try f.registry.arrivalB1RootRevision()
    let lease = BackendArrivalW8Delete.Lease(account: f.lifetime, attachment: f.attachment)
    _ = try await f.owner.arrivalW8Perform(.pending, lease: lease)
    _ = try await f.owner.arrivalW8Perform(.notHere, lease: lease)
    _ = try await f.owner.arrivalW8Perform(.binGroups, lease: lease)
    XCTAssertEqual(try Data(contentsOf: f.file), before)
    XCTAssertEqual(try f.registry.arrivalB1RootRevision(), revision)
  }
  func testReleaseDrainsTheExactInFlightCommit() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let reservation = try await f.reserve()
    let entered = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
    let worker = Task.detached {
      try reservation.withCommit {
        entered.signal()
        guard finish.wait(timeout: .now() + 5) == .success else { throw CloudFailure.unavailable }
        return 42
      }
    }
    XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
    let release = Task.detached { await reservation.release() }
    finish.signal()
    let value = try await worker.value; XCTAssertEqual(value, 42); await release.value
    XCTAssertThrowsError(try reservation.withCommit { 0 })
    let next = try await f.reserve(); await next.release()
  }
  func testOldReleaseCannotReleaseANewerClaim() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let old = try await f.reserve(); await old.release()
    let current = try await f.reserve(); await old.release()
    await refuse { try await f.registry.save(.init(id: "project", name: "Unreserved")) }
    XCTAssertEqual(try current.withCommit { 7 }, 7)
    await current.release()
  }
  func testForeignRegistryReservationCannotSave() async throws {
    let first = try await Fixture.make(), second = try await Fixture.make()
    defer { try? first.remove(); try? second.remove() }
    let reservation = try await first.reserve()
    await refuse { try await second.registry.arrivalSave(.init(id: "project", name: "Foreign"), reservation: reservation) }
    await reservation.release()
  }
  func testReservationRequiresExactAccountLifetimeIdentity() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    await refuse { try await f.registry.arrivalReserveRoots(projectIds: ["project"], expectedRevision: f.registry.arrivalB1RootRevision(), lifetime: CloudArrivalWriteLifetime()) }
  }
  func testAbsentArrivalOwnerIsInertAndUnavailable() async throws {
    let root = Bundle(for: ArrivalG1Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g1-inert-" + UUID().uuidString.lowercased())
    let registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    await refuse { try await registry.arrivalReserveRoots(projectIds: ["project"], expectedRevision: "unknown", lifetime: CloudArrivalWriteLifetime()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("projects.json").path))
    if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
  }
  func testMissingMarkOwnerNeverBecomesRequired() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let registry = BackendPROJRegistry(fileURL: f.file)
    try await registry.arrivalB8Bind(f.scope)
    await refuse { try await registry.arrivalReserveRoots(projectIds: ["project"], expectedRevision: registry.arrivalB1RootRevision(), lifetime: f.lifetime) }
  }
  func testSyncOffCannotAcquireReservation() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    f.choice.set(false)
    let before = try Data(contentsOf: f.file)
    await refuse { try await f.reserve() }
    XCTAssertEqual(try Data(contentsOf: f.file), before)
  }
  // Three expanded input boundaries, none of which may mint an unregistered root.
  func testUnknownIndependentAndEmptyProjectSelectionsRefuse() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    for ids in [[String](), ["unknown"], [PROJProjects.independentID]] {
      await refuse { try await f.reserve(ids) }
    }
  }
  func testUnreadableRegistryDoesNotBecomeZeroInventory() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    try Data("not-json".utf8).write(to: f.file)
    await refuse { try await f.reserve() }
    XCTAssertThrowsError(try f.registry.arrivalB1RootRevision())
  }
  func testPartlyUnreadableRegistryRefusesReservation() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    var value = try NativeRPCValue.parseJSON(Data(contentsOf: f.file))
    value = value.setting("projects", .array((value["projects"].elements ?? []) + [.string("bad-row")]))
    try value.encodedJSON().write(to: f.file)
    await refuse { try await f.reserve() }
  }
  func testTrueZeroInventoryRemainsDistinctFromFailedRead() async throws {
    let root = Bundle(for: ArrivalG1Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g1-zero-" + UUID().uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json"))
    let zero = try await registry.arrivalB8ReadKnown()
    XCTAssertTrue(zero.records.isEmpty); XCTAssertTrue(zero.locations.isEmpty)
    XCTAssertThrowsError(try registry.arrivalB1RootRevision())
  }
  func testNewRegistryProcessRecoversCrashClaimAndPreservesReceipts() async throws {
    let variable = "TD_ARRIVAL_G1_CRASH_ROOT"
    if let path = ProcessInfo.processInfo.environment[variable] {
      let f = try await Fixture.make(root: URL(fileURLWithPath: path))
      let reservation = try await f.reserve()
      try withExtendedLifetime(reservation) {
        try Data("claimed".utf8).write(to: f.root.appendingPathComponent("child-claimed"))
        _exit(0)
      }
    }
    let f = try await Fixture.make(); defer { try? f.remove() }
    let before = try Data(contentsOf: f.file), revision = try f.registry.arrivalB1RootRevision()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["-XCTest", "TerminalDeckNativeUITests.ArrivalG1Tests/testNewRegistryProcessRecoversCrashClaimAndPreservesReceipts", Bundle(for: ArrivalG1Tests.self).bundleURL.path]
    child.environment = ProcessInfo.processInfo.environment.merging([variable: f.root.path]) { _, child in child }
    child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
    try child.run(); child.waitUntilExit()
    XCTAssertEqual(child.terminationStatus, 0)
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("child-claimed").path))
    let reloaded = try await Fixture.make(root: f.root)
    let reservation = try await reloaded.reserve(); await reservation.release()
    XCTAssertEqual(try reloaded.registry.arrivalB1RootRevision(), revision)
    XCTAssertEqual(try Data(contentsOf: f.file), before)
  }
  func testImportedOriginalIsRetainedAcrossRegistryReconstruction() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let incoming = try f.incoming()
    _ = try await f.registry.arrivalB8Apply(incoming, fence: f.fence, required: { true })
    let reloaded = try await Fixture.make(root: f.root)
    XCTAssertEqual(try reloaded.original(), incoming)
  }
  func testCaptureDoesNotMintAnotherOriginalForUnchangedProject() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let first = try f.original()
    _ = try await f.registry.arrivalB8Capture(device: Fixture.device, epoch: 1, fence: f.fence)
    XCTAssertEqual(try f.original(), first)
  }
  func testPathOwnerHoldsRootReservationAcrossOutboxAwait() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let stage = Stage(), paths = try f.paths(stage: stage), root = try await f.rootId()
    let before = try f.registry.arrivalB1RootRevision()
    let publishing = Task { try await paths.publishLocal(projectId: "project", rootId: root, path: f.folder.path) }
    await stage.waitEntered()
    await refuse { try await f.registry.useFolder(projectID: "project", folder: f.root.appendingPathComponent("racer").path) }
    await stage.finish(); let map = try await publishing.value
    XCTAssertEqual(map.rootId, root)
    XCTAssertNotEqual(try f.registry.arrivalB1RootRevision(), before)
    let current = try await paths.map(projectId: "project", rootId: root, deviceId: Fixture.device)
    XCTAssertEqual(current, map)
    let drained = await stage.drained; XCTAssertTrue(drained)
  }
  func testPathOwnerRefusesCancelledAttachmentAfterOutboxAwait() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let stage = Stage(), paths = try f.paths(stage: stage), root = try await f.rootId()
    let publishing = Task { try await paths.publishLocal(projectId: "project", rootId: root, path: f.folder.path) }
    await stage.waitEntered(); f.attachment.invalidate(); await stage.finish()
    await refuse { try await publishing.value }
    let current = try await paths.map(projectId: "project", rootId: root, deviceId: Fixture.device)
    XCTAssertNil(current)
    let drained = await stage.drained; XCTAssertTrue(drained)
  }
  func testLegacyPathOwnerRetainsItsExistingOptionalInitializer() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let paths = try BackendCloudBrainPaths(file: f.accountRoot.appendingPathComponent("legacy-paths.json"), allowedRoots: [f.root],
      subject: CloudSubject(issuer: "https://legacy.test", sub: Fixture.subject), deviceId: Fixture.device,
      outbox: Outbox(), verifyRestore: { _, _ in true })
    let map = try await paths.publishLocal(projectId: "project", rootId: UUID().uuidString.lowercased(), path: f.folder.path)
    XCTAssertEqual(map.canonicalPath, f.folder.path)
    XCTAssertThrowsError(try BackendCloudBrainPaths.arrivalRetained(subject: .init(issuer: "https://legacy.test", sub: Fixture.subject), deviceId: Fixture.device))
  }
  func testActivationUpgradesTheSameRetainedPathOwner() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let subject = CloudSubject(issuer: "https://fixture.test", sub: Fixture.subject)
    let paths = try BackendCloudBrainPaths(file: f.accountRoot.appendingPathComponent("paths.json"), allowedRoots: [f.root],
      subject: subject, deviceId: Fixture.device, outbox: Outbox(), verifyRestore: { _, _ in true })
    XCTAssertThrowsError(try BackendCloudBrainPaths.arrivalRetained(subject: subject, deviceId: Fixture.device))
    try await paths.arrivalBindRegistry(f.registry, lifetime: f.lifetime)
    let retained = try BackendCloudBrainPaths.arrivalRetained(subject: subject, deviceId: Fixture.device)
    XCTAssertTrue(retained === paths)
    let revision = try f.registry.arrivalB1RootRevision(), root = try await f.rootId()
    _ = try await retained.publishLocal(projectId: "project", rootId: root, path: f.folder.path)
    XCTAssertNotEqual(try f.registry.arrivalB1RootRevision(), revision)
  }
  func testUnactivatedLegacyProjectWriterCallbackIsPreserved() async throws {
    let root = Bundle(for: ArrivalG1Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g1-legacy-" + UUID().uuidString.lowercased())
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.json"))
    _ = try await registry.save(.init(id: "project", name: "Legacy"))
    let called = Choice(); called.set(false)
    let owner = BackendCloudLeanProjects(registry: registry, deleteStateRoot: root.appendingPathComponent("marks"), removeEntry: { id in
      called.set(true)
      try await registry.cloudDeleteEntryOnly(id)
    })
    try await owner.removeFromThisMac("project")
    XCTAssertTrue(called.read())
    let projects = try await registry.projects(); XCTAssertFalse(projects.contains { $0.id == "project" })
  }
  func testW8ActualRegistryRemovalIsAtomicAndKeepsFolderMap() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let original = try f.original(), before = try f.registry.arrivalB1RootRevision()
    let actor = CloudDeleteActor(by: .ai, mac: Fixture.device, macName: "Fixture", session: "fixture-session", agent: "Fixture AI", at: 1000, group: UUID().uuidString.lowercased())
    let lease = BackendArrivalW8Delete.Lease(account: f.lifetime, attachment: f.attachment)
    let result = try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [original], .everywhere, actor), lease: lease)
    guard case .group(let group) = result else { return XCTFail("Expected the actual removal group") }
    XCTAssertEqual(group.by, .ai); XCTAssertEqual(group.session, "fixture-session")
    let projects = try await f.registry.projects(); XCTAssertFalse(projects.contains { $0.id == "project" })
    XCTAssertNotEqual(try f.registry.arrivalB1RootRevision(), before)
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.folder.path))
    guard case .pending(let pending) = try await f.owner.arrivalW8Perform(.pending, lease: lease) else { return XCTFail("Expected retained publication") }
    XCTAssertEqual(pending.count, 1); XCTAssertEqual(pending[0].intent.by, "ai")
  }
  func testW8WrongOriginalCannotRemoveCurrentProject() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let stale = try f.incoming(name: "Never adopted")
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased())
    await refuse {
      try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [stale], .everywhere, actor),
        lease: .init(account: f.lifetime, attachment: f.attachment))
    }
    let current = try await f.project(); XCTAssertEqual(current.name, "Original")
  }
  func testW8CancelledAttachmentCannotRemoveCurrentProject() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original(), cancelled = CloudArrivalWriteLifetime(); cancelled.invalidate()
    await refuse {
      try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [entry], .everywhere,
        .init(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased())),
        lease: .init(account: f.lifetime, attachment: cancelled))
    }
    let current = try await f.project(); XCTAssertEqual(current.name, "Original")
  }
  func testAIBinRequestsRefuseBeforeAnyOwnerOrHistoryAccess() async throws {
    let count = Choice(); count.set(false)
    let lifetime = CloudArrivalWriteLifetime()
    let coordinator = BackendArrivalW8Delete(subject: Fixture.subject, deviceId: Fixture.device, lifetime: lifetime,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { count.set(true); throw CloudFailure.unavailable }, manuals: { count.set(true); throw CloudFailure.unavailable },
        history: { _, _ in count.set(true); throw CloudFailure.unavailable }, publish: { _, _ in throw CloudFailure.unavailable },
        sourceChanged: { _ in }, macName: { _ in "Fixture" }))
    await refuse { try await coordinator.contents(allowBin: false) }
    await refuse { try await coordinator.open("project:project", version: nil, allowBin: false) }
    await refuse { try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await refuse { try await coordinator.putBack("group", projectId: nil, allowBin: false) }
    XCTAssertFalse(count.read())
  }
  func testRootAndRealMarkLedgerRecoverAnInterruptedCommit() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original()
    let action = BackendArrivalW8Delete.OwnerAction.delete([.init(id: "project:project", kind: "project", name: "Original")],
      [entry], .cloud, .init(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased()))
    await refuse {
      try await f.registry.arrivalProjectAction(action, lease: .init(account: f.lifetime, attachment: f.attachment),
        serviceNow: 1000, marks: []) { _, commit in
          try commit()
          throw CloudFailure.unavailable
        }
    }
    XCTAssertThrowsError(try f.registry.arrivalB1RootRevision())
    let recovered = try await Fixture.make(root: f.root)
    let marks = try await recovered.owner.notHere()
    XCTAssertEqual(marks.first?.item.id, "project:project")
    XCTAssertEqual(marks.first?.mark, .onlyOnThisMac)
    XCTAssertNoThrow(try recovered.registry.arrivalB1RootRevision())
    await refuse { try await recovered.reserve() }
  }
  func testRecoveryNeverOverwritesANewerRealLocalMark() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original()
    let action = BackendArrivalW8Delete.OwnerAction.delete([.init(id: "project:project", kind: "project", name: "Original")],
      [entry], .cloud, .init(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased()))
    await refuse {
      try await f.registry.arrivalProjectAction(action, lease: .init(account: f.lifetime, attachment: f.attachment),
        serviceNow: 1000, marks: []) { _, commit in try commit(); throw CloudFailure.unavailable }
    }
    let database = try BackendCloudBrainFilesDatabase(path: f.root.appendingPathComponent("project-marks/state.sqlite").path, engineTables: false)
    let state = try CloudDeleteState(files: database)
    let newer = CloudDeleteMark(place: "project:project", mark: .notOnThisMac, at: 2000)
    try state.putMark(newer)
    await refuse { try await Fixture.make(root: f.root) }
    XCTAssertEqual(try state.mark(at: "project:project"), newer)
  }
  func testPathOwnerRejectsForeignSubjectBeforeOutboxEnqueue() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let outbox = Outbox()
    let paths = try BackendCloudBrainPaths(file: f.accountRoot.appendingPathComponent("foreign.json"), allowedRoots: [f.root],
      subject: .init(issuer: "https://fixture.test", sub: UUID().uuidString.lowercased()), deviceId: Fixture.device,
      outbox: outbox, verifyRestore: { _, _ in true }, registry: f.registry, lifetime: f.lifetime)
    let root = try await f.rootId()
    await refuse { try await paths.publishLocal(projectId: "project", rootId: root, path: f.folder.path) }
    let queued = await outbox.queued; XCTAssertTrue(queued.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.accountRoot.appendingPathComponent("foreign.json").path))
  }
  func testW8PendingTombstonesMatchTheCommonPublisherExactly() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original()
    let actor = CloudDeleteActor(by: .ai, mac: Fixture.device, macName: "Fixture", session: "session", at: 1000, group: UUID().uuidString.lowercased())
    let expected = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor)
    let lease = BackendArrivalW8Delete.Lease(account: f.lifetime, attachment: f.attachment)
    _ = try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [entry], .everywhere, actor), lease: lease)
    guard case .pending(let pending) = try await f.owner.arrivalW8Perform(.pending, lease: lease), let row = pending.first else { return XCTFail("Pending receipt missing") }
    XCTAssertEqual(row.entries, expected.entries); XCTAssertEqual(row.intent, expected.intent)
  }
  func testWrongPublicationReceiptCannotAcknowledgeRemoval() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original()
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased())
    let lease = BackendArrivalW8Delete.Lease(account: f.lifetime, attachment: f.attachment)
    _ = try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [entry], .everywhere, actor), lease: lease)
    guard case .pending(let pending) = try await f.owner.arrivalW8Perform(.pending, lease: lease), let row = pending.first else { return XCTFail("Pending receipt missing") }
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try .init(1), parentGeneration: .zero,
      descriptorHash: String(repeating: "a", count: 64), inventory: .init(complete: true, items: .zero, bytes: .zero,
        root: String(repeating: "b", count: 64), kinds: []), sequence: try .init(1), committedAt: 1000)
    await refuse { try await f.owner.arrivalW8Perform(.published(row, receipt), lease: lease) }
    guard case .pending(let after) = try await f.owner.arrivalW8Perform(.pending, lease: lease) else { return XCTFail("Pending receipt disappeared") }
    XCTAssertEqual(after, pending)
  }
  func testW8RestoreAuthorsANewDescendantAndKeepsCurrentFolders() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let entry = try f.original()
    let actor = CloudDeleteActor(by: .person, mac: Fixture.device, macName: "Fixture", at: 1000, group: UUID().uuidString.lowercased())
    let publication = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor)
    let lease = BackendArrivalW8Delete.Lease(account: f.lifetime, attachment: f.attachment)
    _ = try await f.owner.arrivalW8Perform(.delete([.init(id: "project:project", kind: "project", name: "Original")], [entry], .everywhere, actor), lease: lease)
    guard case .entries(let restored) = try await f.owner.arrivalW8Perform(.restore([entry], publication.entries, actor.group), lease: lease), let new = restored.first else { return XCTFail("Restored entry missing") }
    XCTAssertNotEqual(new.versionId, entry.versionId)
    XCTAssertTrue(new.parents.contains(entry.versionId))
    XCTAssertTrue(new.parents.contains(publication.entries[0].versionId))
    let project = try await f.project(); XCTAssertEqual(project.folders, [f.folder.path])
  }
  func testSuccessfulMoveReceiptRejectsLaterStaleRootRevision() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let (id, target) = try await moveFixture(f)
    let ledger = BackendCodeBackupLedger(file: f.root.appendingPathComponent("code-backup.json"))
    guard let repository = try ledger.arrivalAliases().first?.repositoryId else { return XCTFail("Adopted repository missing") }
    let resource = try BackendArrivalB2CodeOwners.directoryIdentity(target)
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: repository, resourceIdentity: "wrong-resource"))
    var project = try await f.project(); project.name = "After the move"
    _ = try await f.registry.save(project)
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: repository, resourceIdentity: resource))
  }
  func testMoveRecoveryReplaysTheActualRegisteredRename() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    try Data("kept across restart".utf8).write(to: f.folder.appendingPathComponent("file.txt"))
    let before = try BackendArrivalB2CodeOwners.directoryIdentity(f.folder)
    await refuse {
      try await self.moveFixture(f, move: { source, destination in
        try FileManager.default.moveItem(at: source, to: destination)
        throw CloudFailure.unavailable
      })
    }
    XCTAssertThrowsError(try f.registry.arrivalB1RootRevision())
    let recovered = try await Fixture.make(root: f.root)
    let project = try await recovered.project(), destination = f.root.appendingPathComponent("moved")
    XCTAssertEqual(project.folders, [destination.path])
    XCTAssertEqual(try BackendArrivalB2CodeOwners.directoryIdentity(destination), before)
    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file.txt")), Data("kept across restart".utf8))
    XCTAssertNoThrow(try recovered.registry.arrivalB1RootRevision())
  }
  func testMoveReceiptCannotBeUsedAfterAnotherAccountBinds() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let (id, target) = try await moveFixture(f)
    let ledger = BackendCodeBackupLedger(file: f.root.appendingPathComponent("code-backup.json"))
    guard let repository = try ledger.arrivalAliases().first?.repositoryId else { return XCTFail("Repository missing") }
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let scope = BackendArrivalB8OwnerScope(subject: "another-synthetic-account", device: Fixture.device, epoch: 1,
      directory: f.root.appendingPathComponent("cloud/" + String(repeating: "9", count: 64) + "/arrival"),
      fence: .init(account: account, local: attachment, current: {}), required: { _ in true })
    try await f.registry.arrivalB8Bind(scope)
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: repository,
      resourceIdentity: BackendArrivalB2CodeOwners.directoryIdentity(target)))
  }
  private func moveFixture(_ f: Fixture, samePath: Bool = false,
    move: @Sendable (URL, URL) throws -> Void = { source, destination in
      try FileManager.default.moveItem(at: source, to: destination)
    }) async throws -> (String, URL) {
    let root = try await f.rootId(), target = samePath ? f.folder : f.root.appendingPathComponent("moved")
    let ledger = BackendCodeBackupLedger(file: f.root.appendingPathComponent("code-backup.json"))
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: root)
    let node = try BackendArrivalB2CodeOwners.directoryIdentity(f.folder)
    let repository = try ledger.arrivalAdmit(.init(kind: .worktree, path: path, node: node)).repositoryId
    let exclusion = BackendArrivalB1FileAuthority.Exclusion()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [f.folder, target], exclusion: exclusion,
      account: f.lifetime, check: {})
    let files = BackendArrivalB1FileAuthority(locks: .init(directory: f.root.appendingPathComponent("file-locks")),
      source: { sourceId in
        guard sourceId == "fixture-project" else { throw CloudFailure.invalidRequest }
        return binding
      }, destination: { _, _ in throw CloudFailure.unavailable }, repository: { _, _ in throw CloudFailure.unavailable })
    let reservation = try await f.reserve()
    do {
      let id = try await f.registry.arrivalMoveRegisteredRoot(projectId: "project", rootId: root,
        repositoryId: repository, destination: target, ledger: ledger, sourceId: "fixture-project", files: files, reservation: reservation, move: move)
      await reservation.release()
      try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: repository, resourceIdentity: BackendArrivalB2CodeOwners.directoryIdentity(target))
      return (id, target)
    } catch { await reservation.release(); throw error }
  }
  func testRegisteredRenameAuthorsADurableMoveReceipt() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    try Data("original bytes".utf8).write(to: f.folder.appendingPathComponent("file.txt"))
    try FileManager.default.createSymbolicLink(atPath: f.folder.appendingPathComponent("link").path, withDestinationPath: "file.txt")
    let (_, target) = try await moveFixture(f)
    XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("file.txt")), Data("original bytes".utf8))
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: target.appendingPathComponent("link").path), "file.txt")
    let project = try await f.project(); XCTAssertEqual(project.folders, [target.path])
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.folder.path))
  }
  /// 27 Nov 2026 (JOIN-7): a copy is another folder to the disk, and taking it over for the original's repository was left
  /// out of the app on purpose; nothing in the app asks for such a copy. It is refused, and the original's receipt stays as it was.
  func testVerifiedCopyImportIsRefusedAndAdoptsNothing() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let root = try await f.rootId(), destination = f.root.appendingPathComponent("copied")
    let bytes = Data("original code across a copy".utf8)
    try bytes.write(to: f.folder.appendingPathComponent("file.txt"))
    try FileManager.default.createSymbolicLink(atPath: f.folder.appendingPathComponent("link").path, withDestinationPath: "file.txt")
    let ledger = BackendCodeBackupLedger(file: f.root.appendingPathComponent("code-backup.json"))
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: root)
    let before = try ledger.arrivalAdmit(.init(kind: .worktree, path: path, node: BackendArrivalB2CodeOwners.directoryIdentity(f.folder)))
    await f.registry.arrivalBindMoveLedger(ledger)
    let paths = try BackendCloudBrainPaths(file: f.accountRoot.appendingPathComponent("paths.json"), allowedRoots: [f.root],
      subject: .init(issuer: "https://fixture.test", sub: Fixture.subject), deviceId: Fixture.device, outbox: Outbox(),
      verifyRestore: { plan, receipt in
        guard receipt.verified, plan.rootId == root else { return false }
        let target = URL(fileURLWithPath: plan.destination)
        let observed = try Data(contentsOf: target.appendingPathComponent("file.txt"))
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: target.appendingPathComponent("link").path)
        try BackendCloudBrainMemoryHash.synchronize(target.appendingPathComponent("file.txt"))
        try BackendCloudBrainMemoryHash.synchronizeDirectory(target)
        return CloudSyncBytes.hash(observed) == CloudSyncBytes.hash(bytes) && link == "file.txt"
      }, registry: f.registry, lifetime: f.lifetime)
    let plan = try await paths.planMapping(projectId: "project", rootId: root, destination: destination.path)
    try FileManager.default.copyItem(at: f.folder, to: destination)
    try FileManager.default.removeItem(at: f.folder)
    do {
      _ = try await paths.commitMapping(planDigest: plan.digest,
        receipt: .init(verified: true, counts: .init(domains: 1, records: 1, files: 2, bytes: Int64(bytes.count), blocked: 0), reasons: []))
      XCTFail("A copy was taken over")
    } catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
    let resource = try BackendArrivalB2CodeOwners.directoryIdentity(destination)
    XCTAssertNotEqual(resource, before.aliases[0].node)
    XCTAssertEqual(try ledger.arrivalAliases(), [before])
    let raw = try NativeRPCValue.parseJSON(Data(contentsOf: f.file))
    guard let receipt = raw["arrivalMoves"].fields?.first else { return XCTFail("Registry move receipt missing") }
    XCTAssertNotEqual(receipt.value["adopted"].bool, true)
    XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("file.txt")), bytes)
  }
  func testUnverifiedCopyCannotAuthorAMoveAssociation() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    let root = try await f.rootId(), destination = f.root.appendingPathComponent("unverified")
    let ledger = BackendCodeBackupLedger(file: f.root.appendingPathComponent("code-backup.json"))
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: root)
    let original = try ledger.arrivalAdmit(.init(kind: .worktree, path: path, node: BackendArrivalB2CodeOwners.directoryIdentity(f.folder)))
    await f.registry.arrivalBindMoveLedger(ledger)
    let paths = try BackendCloudBrainPaths(file: f.accountRoot.appendingPathComponent("paths.json"), allowedRoots: [f.root],
      subject: .init(issuer: "https://fixture.test", sub: Fixture.subject), deviceId: Fixture.device, outbox: Outbox(),
      verifyRestore: { _, _ in false }, registry: f.registry, lifetime: f.lifetime)
    let plan = try await paths.planMapping(projectId: "project", rootId: root, destination: destination.path)
    try FileManager.default.copyItem(at: f.folder, to: destination)
    await refuse { try await paths.commitMapping(planDigest: plan.digest,
      receipt: .init(verified: true, counts: .init(domains: 1, records: 1, files: 0, bytes: 0, blocked: 0), reasons: [])) }
    XCTAssertEqual(try ledger.arrivalAliases(), [original])
    let raw = try NativeRPCValue.parseJSON(Data(contentsOf: f.file)); XCTAssertNil(raw["arrivalMoves"].fields?.first)
    let current = try await f.project(); XCTAssertEqual(current.folders, [f.folder.path])
  }
  func testEqualPathCannotAuthorMoveReceipt() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    await refuse { try await self.moveFixture(f, samePath: true) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.folder.path))
  }
  func testFabricatedAndWrongRepositoryMoveReceiptsRefuse() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(UUID().uuidString.lowercased(), repositoryId: "fabricated", resourceIdentity: "same-path"))
    let (id, target) = try await moveFixture(f)
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: "foreign", resourceIdentity: BackendArrivalB2CodeOwners.directoryIdentity(target)))
    XCTAssertThrowsError(try f.registry.arrivalVerifyMoveReceipt(id, repositoryId: "foreign", resourceIdentity: "fabricated"))
  }
  func testChangedMoveBytesRemainUnsettledWithoutFalseReceipt() async throws {
    let f = try await Fixture.make(); defer { try? f.remove() }
    try Data("before".utf8).write(to: f.folder.appendingPathComponent("file.txt"))
    await refuse {
      try await self.moveFixture(f, move: { source, target in
        try FileManager.default.copyItem(at: source, to: target)
        try Data("corrupted".utf8).write(to: target.appendingPathComponent("file.txt"))
        try FileManager.default.removeItem(at: source)
      })
    }
    XCTAssertThrowsError(try f.registry.arrivalB1RootRevision())
    XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path + ".arrival-move.json"))
  }
}
