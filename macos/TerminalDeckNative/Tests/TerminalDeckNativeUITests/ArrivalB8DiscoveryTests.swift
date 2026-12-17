import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

final class ArrivalB8DiscoveryTests: XCTestCase, @unchecked Sendable {
  private let device = "b8100000-0000-4000-8000-000000000001"
  private struct Disk {
    let root: URL
    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("b8-discovery-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
    func folder(_ name: String) throws -> URL {
      let value = root.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
      return value
    }
  }
  private func scope(_ disk: Disk, subject: String = "fixture-account", account: CloudArrivalWriteLifetime = .init(),
    local: CloudArrivalWriteLifetime = .init()) -> BackendArrivalB8OwnerScope {
    .init(subject: subject, device: device, epoch: 1, directory: disk.root.appendingPathComponent(subject + "/arrival"),
      fence: .init(account: account, local: local, current: {}), required: { _ in true })
  }
  private func authority(_ account: CloudArrivalWriteLifetime = .init()) -> BackendArrivalW5Browser.Authority {
    .init(lifetime: account, current: {})
  }
  private func discovery(_ known: BackendArrivalDiscovery.KnownProjects,
    sessions: @escaping @Sendable () async throws -> [BackendArrivalDiscovery.SessionFolder] = { [] },
    canonical: @escaping @Sendable (String) async throws -> String? = { $0 }) throws -> BackendArrivalDiscovery {
    try BackendArrivalW6Background.discovery(ports: .init(projects: { known }, sessionFolders: sessions,
      servers: { [] }, devices: { [] }, canonicalDirectory: canonical, mappedDestination: { _, _ in nil }),
      home: URL(fileURLWithPath: "/fixture-home"), deck: URL(fileURLWithPath: "/fixture-deck"), occupied: { _ in false })
  }
  private func historyAuthority(_ disk: Disk) throws -> (BackendDashboardStore, BackendArrivalW5Browser.Authority) {
    let owner = try BackendDashboardStore(userData: disk.root, ownership: .exclusive), guarder = authority()
    return (owner, guarder)
  }
  private func reports(_ disk: Disk) -> BackendRoutines21Reports {
    BackendRoutines21Reports(directory: disk.root.appendingPathComponent("reports"),
      delivery: BackendRoutines21Delivery(directory: disk.root.appendingPathComponent("connections"),
        secrets: BackendConnectedTasksMemorySecrets()))
  }

  func testTrulyEmptyRegistryIsDistinctFromUnavailable() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    let known = try await registry.arrivalB8ReadKnown()
    XCTAssertTrue(known.records.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: disk.root.appendingPathComponent("projects.json").path))
  }
  func testDamagedRegistryReadThrowsWithoutRepairWrite() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = disk.root.appendingPathComponent("projects.json")
    try Data("broken".utf8).write(to: file)
    let before = try FileManager.default.contentsOfDirectory(atPath: disk.root.path)
    do { _ = try await BackendPROJRegistry(fileURL: file).arrivalB8ReadKnown(); XCTFail("Damaged is unavailable") } catch {}
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.root.path), before)
    XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
  }
  func testPartiallyUnreadableRegistryNeverReturnsPartialCoverage() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = disk.root.appendingPathComponent("projects.json")
    let row = PROJProject(id: "project", name: "Project").wireValue
    try NativeRPCValue.object([.init("projects", .array([row, .number(8)]))]).encodedJSON().write(to: file)
    do { _ = try await BackendPROJRegistry(fileURL: file).arrivalB8ReadKnown(); XCTFail("One bad row refuses completeness") } catch {}
  }
  func testIndependentIsExcludedEvenWhenEdited() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    _ = try await registry.save(.init(id: PROJProjects.independentID, name: "My Independent"))
    let known = try await registry.arrivalB8ReadKnown()
    XCTAssertTrue(known.records.isEmpty)
  }
  func testRootMappingRevisionChangesAndIdentitySurvivesRename() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let first = try disk.folder("first"), second = try disk.folder("renamed")
    let registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    _ = try await registry.save(.init(id: "project", name: "Project", folders: [first.path]))
    let before = try await registry.arrivalB8ReadKnown(), cut = try registry.arrivalB1RootRevision()
    _ = try await registry.useFolder(projectID: "project", folder: second.path)
    let after = try await registry.arrivalB8ReadKnown(), nextCut = try registry.arrivalB1RootRevision()
    XCTAssertEqual(before.locations.first?.rootId, after.locations.first?.rootId)
    XCTAssertNotEqual(cut, nextCut)
    XCTAssertEqual(after.locations.first?.path, second.path)
  }
  func testProjectRenamePreservesRootIdentity() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let folder = try disk.folder("root"), registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    _ = try await registry.save(.init(id: "project", name: "Old", folders: [folder.path]))
    let first = try await registry.arrivalB8ReadKnown()
    _ = try await registry.save(.init(id: "project", name: "New", folders: [folder.path]))
    let second = try await registry.arrivalB8ReadKnown()
    XCTAssertEqual(first.locations.first?.rootId, second.locations.first?.rootId)
    XCTAssertEqual(second.records.first?.name, "New")
  }
  func testS11RootRevisionIsDurableAcrossRegistryInstances() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = disk.root.appendingPathComponent("projects.json"), registry = BackendPROJRegistry(fileURL: file)
    _ = try await registry.save(.init(id: "project", name: "Project", folders: [try disk.folder("root").path]))
    let first = try registry.arrivalB1RootRevision(), second = try BackendPROJRegistry(fileURL: file).arrivalB1RootRevision()
    XCTAssertEqual(first, second)
  }
  func testSessionFoldersAreNeverConsultedByW6Discovery() async throws {
    let d = try discovery(.init(records: [], locations: []), sessions: { throw BackendArrivalB8Failure.changed })
    let rows = try await d.projects()
    XCTAssertTrue(rows.records.isEmpty)
    XCTAssertTrue(rows.recentFolders.isEmpty)
  }
  func testKnownRootsHaveNoAgeCutoff() async throws {
    let rootId = UUID().uuidString
    let known = BackendArrivalDiscovery.KnownProjects(records: [.init(projectId: "old", name: "Old",
      roots: [.init(rootId: rootId, relativeName: "old")], lastWorkedAt: 0)],
      locations: [.init(projectId: "old", rootId: rootId, path: "/fixture-old")])
    let rows = try await discovery(known).projects()
    XCTAssertEqual(rows.records.count, 1)
    XCTAssertEqual(rows.scanRoots, ["/fixture-old"])
  }
  func testMissingKnownRootIsUnavailableNotCompleteZero() async throws {
    let rootId = UUID().uuidString
    let known = BackendArrivalDiscovery.KnownProjects(records: [.init(projectId: "project", name: "Project",
      roots: [.init(rootId: rootId, relativeName: "root")])], locations: [])
    let rows = try await discovery(known).projects()
    XCTAssertFalse(rows.scanComplete)
    XCTAssertEqual(rows.unavailableRoots.count, 1)
  }
  func testScopedRegistryReadUsesProjectAndFolderIntersection() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    for id in ["one", "two", "three"] {
      _ = try await registry.save(.init(id: id, name: id, folders: [try disk.folder(id).path]))
    }
    let rows = try await registry.arrivalB8ReadKnown(projects: ["one", "two"], folders: [disk.root.appendingPathComponent("one").path])
    XCTAssertEqual(rows.records.map(\.projectId), ["one"])
  }
  func testSavedServerReadDoesNotBackfillOrRepair() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let owner = BackendServersStore(dataRoot: disk.root, policy: .init(mayRead: true, mayWrite: true))
    _ = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
    let before = try Data(contentsOf: owner.file), names = try FileManager.default.contentsOfDirectory(atPath: disk.root.path)
    let rows = try owner.arrivalB8Saved()
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(try Data(contentsOf: owner.file), before)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.root.path), names)
  }
  func testMalformedServerListRefusesTruncation() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let owner = BackendServersStore(dataRoot: disk.root, policy: .init(mayRead: true, mayWrite: true))
    try NativeRPCValue.object([.init("servers", .array([.object([.init("id", .string("broken"))])]))]).encodedJSON().write(to: owner.file)
    XCTAssertThrowsError(try owner.arrivalB8Saved())
  }
  func testSavedServersPreserveOriginalRevisionOnReplay() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let s = scope(disk), owner = BackendServersStore(dataRoot: disk.root, policy: .init(mayRead: true, mayWrite: true))
    _ = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
    try owner.arrivalB8Bind(s)
    let rows = try owner.arrivalB8Capture(device: device, epoch: 1, fence: s.fence)
    let row = try XCTUnwrap(rows.first), value = try BackendArrivalB8Records.payload(row)
    let record = BackendArrivalDefinitionSource.Record(kind: "servers", recordId: row.serverId, projectId: nil,
      payload: value, rawSha256: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(value)))
    let first = try owner.arrivalB8Revision(record)
    _ = try owner.arrivalB8Capture(device: UUID().uuidString.lowercased(), epoch: 7, fence: s.fence)
    let second = try owner.arrivalB8Revision(record)
    XCTAssertEqual(first.versionId, second.versionId)
    XCTAssertEqual(first.originDeviceId, second.originDeviceId)
    XCTAssertEqual(first.keyEpoch, second.keyEpoch)
  }
  func testServerImportDoesNotGrantKeysOrWindowControl() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let s = scope(disk), owner = BackendServersStore(dataRoot: disk.root, policy: .init(mayRead: true, mayWrite: true), serverAccessEnabled: true)
    try owner.arrivalB8Bind(s)
    let row = BackendArrivalServer(serverId: "server", name: "Fixture", host: "fixture.invalid", port: 22,
      settings: CloudValue(.object([.init("username", .string("fixture")), .init("aiKeyIDs", .array([.string("foreign")])),
        .init("drivesWindows", .bool(true))])), credentialRefs: [])
    let entry = try BackendArrivalB8Records.definition(kind: "servers", id: row.serverId, project: nil,
      value: BackendArrivalB8Records.payload(row), device: device, epoch: 1, parent: nil, at: 1)
    _ = try owner.arrivalB8Apply(entry, fence: s.fence, required: { true })
    let saved = try XCTUnwrap(owner.get("server"))
    XCTAssertFalse(saved.drivesWindows)
    XCTAssertEqual(saved.aiKeyIDs, [])
    XCTAssertEqual(saved.credential, .none)
  }
  func testLiveDeviceProjectionHasNoPrivateIdentityFields() throws {
    let row = BackendArrivalDevice(deviceId: device, name: "Fixture", platform: "macos", lastSeenAt: 5, role: "peer")
    let raw = try BackendArrivalB8Records.payload(row).raw
    XCTAssertEqual(Set(raw.fields?.map(\.key) ?? []), ["deviceId", "name", "platform", "lastSeenAt", "role"])
  }
  func testDevicePlacementRequiresIndependentLiveProjection() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let s = scope(disk), registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    try await registry.arrivalB8Bind(s)
    let original = BackendArrivalDevice(deviceId: device, name: "Fixture", platform: "macos", lastSeenAt: 1, role: "peer")
    let entry = try BackendArrivalB8Records.definition(kind: "devices", id: device, project: nil,
      value: BackendArrivalB8Records.payload(original), device: device, epoch: 1, parent: nil, at: 1)
    let different = BackendArrivalDevice(deviceId: device, name: "Other", platform: "macos", lastSeenAt: 2, role: "peer")
    do { _ = try await registry.arrivalB8VerifyDevice(entry, observed: different, fence: s.fence); XCTFail("A payload is not roster authority") } catch {}
  }
  func testCompleteRoutineReadExceedsUIRoutineLimit() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let owner = BackendRoutinesStore(directory: disk.root)
    for index in 0..<105 {
      _ = try owner.save(.init(id: "routine-\(index)", name: "Routine", triggers: [.manual], folder: disk.root.path, prompt: "Fixture", enabled: false))
    }
    let rows = try owner.arrivalB8List()
    XCTAssertEqual(rows.count, 105)
    XCTAssertTrue(rows.allSatisfy(\.ok))
  }
  func testUnreadableRoutineDirectoryIsNotEmptyCoverage() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = disk.root.appendingPathComponent("not-a-directory")
    try Data().write(to: file)
    XCTAssertThrowsError(try BackendRoutinesStore(directory: file).arrivalB8List())
  }
  func testRoutineReportCaptureDoesNotRepairOrphanQuestions() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let directory = try disk.folder("reports"), file = directory.appendingPathComponent("routine-reports.json")
    let question = NativeRPCValue.object([.init("id", .string("question-fixture")), .init("kind", .string("question")),
      .init("status", .string("pending")), .init("jobId", .string("fixture-job")), .init("at", .number(1))])
    try NativeRPCValue.array([question]).encodedJSON().write(to: file)
    let before = try Data(contentsOf: file), owner = reports(disk)
    let captured = try await owner.arrivalB8ReadAll()
    XCTAssertEqual(captured["routine"], [question])
    XCTAssertEqual(try Data(contentsOf: file), before)
  }
  func testRoutineReportInventoryHasNoFiveHundredDisplayCap() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = try disk.folder("reports").appendingPathComponent("routine-reports.json")
    let rows = (0..<530).map { NativeRPCValue.object([.init("id", .string("report-\($0)")), .init("kind", .string("report")), .init("text", .string("Fixture"))]) }
    try NativeRPCValue.array(rows).encodedJSON().write(to: file)
    let result = try await reports(disk).arrivalB8ReadAll()
    XCTAssertEqual(result["routine"]?.count, 530)
  }
  func testReportCapturePreservesAdmittedOriginalAcrossAccounts() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = try disk.folder("reports").appendingPathComponent("routine-reports.json")
    try NativeRPCValue.array([.object([.init("id", .string("report")), .init("at", .number(1)), .init("text", .string("Fixture"))])]).encodedJSON().write(to: file)
    let owner = reports(disk), guarder = authority()
    try await owner.arrivalB8BindHistory(subject: "one", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("one/arrival"), authority: guarder)
    let first = try await owner.arrivalB8Capture(device: device, epoch: 1, subject: "one", authority: guarder)
    try await owner.arrivalB8BindHistory(subject: "two", device: device, epoch: 2,
      keeperDirectory: disk.root.appendingPathComponent("two/arrival"), authority: guarder)
    _ = try await owner.arrivalB8Capture(device: UUID().uuidString.lowercased(), epoch: 2, subject: "two", authority: guarder)
    try await owner.arrivalB8BindHistory(subject: "one", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("one/arrival"), authority: guarder)
    let replay = try await owner.arrivalB8Capture(device: UUID().uuidString.lowercased(), epoch: 9, subject: "one", authority: guarder)
    XCTAssertEqual(first, replay)
  }
  func testDashboardReadDoesNotMaskCorruption() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let folder = try disk.folder("dashboards")
    try Data("broken".utf8).write(to: folder.appendingPathComponent("broken.json"))
    let (owner, _) = try historyAuthority(disk)
    do { _ = try await owner.arrivalB8ReadAll(); XCTFail("Corruption is unavailable") } catch {}
  }
  func testDashboardCaptureUsesRegisteredRootIdentity() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let project = try disk.folder("project"), (owner, guarder) = try historyAuthority(disk), root = UUID().uuidString
    try await owner.save(projectPath: project.path, layout: .object([.init("widgets", .array([]))]))
    try await owner.arrivalB8BindHistory(subject: "fixture", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("account/arrival"), authority: guarder)
    let entries = try await owner.arrivalB8Capture(locations: [.init(projectId: "project", rootId: root, path: project.path)],
      device: device, epoch: 1, subject: "fixture", authority: guarder)
    let entry = try XCTUnwrap(entries.first), record = try BackendArrivalHistory.record(entry)
    XCTAssertEqual(record.id, root)
    XCTAssertEqual(record.projectId, "project")
    XCTAssertNil(record.value.raw["layout"]["projectPath"].string)
  }
  func testUnregisteredDashboardIsFailedCoverageRatherThanOmitted() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let (owner, guarder) = try historyAuthority(disk)
    try await owner.save(projectPath: disk.root.path, layout: .object([.init("widgets", .array([]))]))
    try await owner.arrivalB8BindHistory(subject: "fixture", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("account/arrival"), authority: guarder)
    do { _ = try await owner.arrivalB8Capture(locations: [], device: device, epoch: 1, subject: "fixture", authority: guarder); XCTFail("Unowned layout cannot disappear") }
    catch {}
  }
  func testRemoteUnavailableIsNotEmptyDeployHistory() async throws {
    let owner = BackendAppsStore(runtime: .init(execute: { _, _, _, _, _ in throw BackendArrivalB8Failure.ownerUnavailable }))
    do { _ = try await owner.arrivalB8DeploymentRows("server"); XCTFail("Offline is unavailable") } catch {}
  }
  func testDeploymentRowsComeFromAuthoritativeUncappedAppState() async throws {
    let rows = (0..<75).map { NativeRPCValue.object([.init("id", .string("deploy-\($0)")), .init("createdAt", .number(Double($0)))]) }
    let record = NativeRPCValue.object([.init("id", .string("app")), .init("name", .string("App")), .init("deployments", .array(rows))])
    let bytes = try record.encodedJSON()
    let runtime = BackendAppsRuntime(execute: { _, command, _, _, _ in
      if command.contains("stat -c") { return .init(code: 0, stdout: "fixture-root") }
      guard let range = command.range(of: "td-apps-"), let end = command[range.lowerBound...].firstIndex(of: "'") else { throw BackendArrivalB8Failure.changed }
      let marker = String(command[range.lowerBound..<end])
      return .init(code: 0, stdout: "\n" + marker + " app\n" + String(decoding: bytes, as: UTF8.self))
    })
    let result = try await BackendAppsStore(runtime: runtime).arrivalB8DeploymentRows("server")
    XCTAssertEqual(result.count, 75)
  }
  func testHistoryOriginalsDoNotRestampInertImportedRows() throws {
    let record = BackendArrivalHistory.Record(category: .routineReport, id: "report",
      value: CloudValue(.object([.init("running", .bool(true)), .init("text", .string("Fixture"))])))
    var archive = BackendArrivalB8Records()
    let first = try archive.admitHistory(record, device: device, epoch: 1, at: 1)
    let inert = BackendArrivalHistory.Record(category: .routineReport, id: "report", value: CloudValue(ArrivalBrowserHistoryRecords.inert(record.value.raw)))
    let replay = try archive.admitHistory(inert, device: UUID().uuidString.lowercased(), epoch: 9, at: 900)
    XCTAssertEqual(first, replay)
  }
  func testRoutineImportIsDisabledAndDoesNotStartScheduler() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let owner = BackendRoutinesStore(directory: disk.root.appendingPathComponent("routines")), s = scope(disk)
    try owner.arrivalB8Bind(s)
    let routine = BackendRoutinesRoutine(id: "routine", name: "Routine", triggers: [.manual], folder: disk.root.path, prompt: "Fixture", enabled: true)
    let definition = try BackendArrivalBackgroundDefinition(itemId: "routine-routine", name: "Routine", platform: "macos",
      program: ToolRef(toolId: "routines"), args: [], cwd: PortablePath(anchor: .home),
      schedule: CloudValue(.object([.init("owner", .string("routine")), .init("routine", routine.wire.removing("folder"))])))
    let entry = try BackendArrivalB8Records.definition(kind: "background", id: definition.itemId, project: nil,
      value: BackendArrivalB8Records.payload(definition), device: device, epoch: 1, parent: nil, at: 1)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: disk.root.path)])
    _ = try owner.arrivalB8Apply(entry, paths: paths, fence: s.fence)
    XCTAssertEqual(try owner.read("routine").routine?.enabled, false)
    let captured = try owner.arrivalB8Definitions(paths: paths)
    XCTAssertEqual(captured, [definition])
  }
  func testCredentialReferenceGapRefusesCompleteServerCapture() throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let s = scope(disk), owner = BackendServersStore(dataRoot: disk.root, policy: .init(mayRead: true, mayWrite: true))
    let row = try owner.add(.init(name: "Fixture", address: "fixture.invalid", username: "fixture"))
    _ = try owner.setCredentialKind(row.id, credential: .password)
    try owner.arrivalB8Bind(s)
    XCTAssertThrowsError(try owner.arrivalB8Capture(device: device, epoch: 1, fence: s.fence)) { error in
      XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable)
    }
  }
  func testProjectCommitRefusesMissingActualMarkOwnerCapability() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let s = scope(disk), registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    try await registry.arrivalB8Bind(s)
    let project = BackendArrivalProject(projectId: "project", name: "Project", roots: [])
    let entry = try BackendArrivalB8Records.definition(kind: "projects", id: "project", project: "project",
      value: BackendArrivalB8Records.payload(project), device: device, epoch: 1, parent: nil, at: 1)
    do { _ = try await registry.arrivalB8Apply(entry, fence: s.fence, required: { true }); XCTFail("No final mark owner capability") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
    let rows = try await registry.cloudLeanProjects()
    XCTAssertFalse(rows.contains { $0.id == "project" })
  }
  func testProjectImportReplaysOriginalWithInjectedActualWriterPolicy() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let initial = scope(disk), registry = BackendPROJRegistry(fileURL: disk.root.appendingPathComponent("projects.json"))
    let hash = CloudSyncBytes.hash(Data(initial.subject.utf8))
    let account = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: device)
    let safeRoot = Bundle(for: ArrivalB8DiscoveryTests.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("arrival-b8-marks-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: safeRoot, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: safeRoot) }
    let directory = try account.directory(owner: safeRoot, namespace: "records")
    let graph = try CloudBrainAgentsStore(directory: directory, account: account, clock: .service { 100 })
    let lean = BackendCloudLeanProjects(registry: registry, deleteStateRoot: safeRoot.appendingPathComponent("marks"))
    _ = try lean.adapter(store: graph, account: account,
      origins: CloudBrainRecordOrigins(cloudFolder: safeRoot.appendingPathComponent("cloud"), account: hash))
    lean.configureDeleteRule(gate: { true }, macNames: { _ in "Fixture" }, serviceTime: { 100 })
    let s = BackendArrivalB8OwnerScope(subject: initial.subject, device: initial.device, epoch: initial.epoch,
      directory: directory.appendingPathComponent("arrival"), fence: initial.fence, required: { _ in true })
    try await registry.arrivalB8Bind(s)
    await registry.arrivalB8InstallCommitPolicy(subject: s.subject, required: { _ in true })
    let project = BackendArrivalProject(projectId: "project", name: "Project", roots: [.init(rootId: UUID().uuidString.lowercased(), relativeName: "root")])
    let entry = try BackendArrivalB8Records.definition(kind: "projects", id: "project", project: "project",
      value: BackendArrivalB8Records.payload(project), device: device, epoch: 1, parent: nil, at: 1)
    _ = try await registry.arrivalB8Apply(entry, fence: s.fence, required: { true })
    let record = BackendArrivalDefinitionSource.Record(kind: "projects", recordId: "project", projectId: "project",
      payload: entry.payload, rawSha256: entry.rawSha256)
    let revision = try await registry.arrivalB8Revision(record)
    XCTAssertEqual(revision.versionId, entry.versionId)
    let known = try await registry.arrivalB8Known(fence: s.fence)
    XCTAssertEqual(known.records.first?.roots, project.roots)
    XCTAssertTrue(known.locations.isEmpty)
  }
  func testReportImportIsInertAndRetainsItsOriginalEntry() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let guarder = authority(), owner = reports(disk)
    try await owner.arrivalB8BindHistory(subject: "fixture", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("account/arrival"), authority: guarder)
    let record = BackendArrivalHistory.Record(category: .routineReport, id: ArrivalBrowserHistoryRecords.identity(["routine", "question"]), value: CloudValue(.object([
      .init("routineId", .string("routine")), .init("row", .object([.init("id", .string("question")),
        .init("kind", .string("question")), .init("status", .string("pending")), .init("running", .bool(true)),
        .init("jobId", .string("fixture")), .init("text", .string("Fixture"))]))])))
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: device, modifiedAt: 1, keyEpoch: 1))
    let history = BackendArrivalHistory(ports: .init(inventory: { throw BackendArrivalB8Failure.ownerUnavailable }, authorize: {},
      disposition: { _ in .required }, isPublished: { _ in false }, filesVerified: { $0.files.isEmpty },
      mergeRetaining: { try await owner.arrivalB8Merge($0, authority: guarder, subject: "fixture", required: { true }) },
      verify: { try await owner.arrivalB8Verify($0, subject: "fixture") }, removal: { _ in throw BackendArrivalB8Failure.ownerUnavailable }))
    let receipt = try await history.place(entry)
    XCTAssertEqual(receipt.versionId, entry.versionId)
    let saved = try await owner.arrivalB8ReadAll(), visible = try await owner.reports("routine")
    XCTAssertEqual(saved["routine"]?.count, 1)
    XCTAssertEqual(visible.count, 1)
    XCTAssertNil(saved["routine"]?.first?["running"].bool)
    let captured = try await owner.arrivalB8Capture(device: device, epoch: 1, subject: "fixture", authority: guarder)
    XCTAssertEqual(captured, [entry])
  }
  func testHistoryWriterChecksAttachmentInsideFinalSave() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let account = CloudArrivalWriteLifetime(), guarder = authority(account), owner = reports(disk)
    try await owner.arrivalB8BindHistory(subject: "fixture", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("account/arrival"), authority: guarder)
    let record = BackendArrivalHistory.Record(category: .routineReport, id: ArrivalBrowserHistoryRecords.identity(["routine", "report"]), value: CloudValue(.object([
      .init("routineId", .string("routine")), .init("row", .object([.init("id", .string("report")), .init("text", .string("Fixture"))]))])))
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: device, modifiedAt: 1, keyEpoch: 1))
    let history = BackendArrivalHistory(ports: .init(inventory: { throw BackendArrivalB8Failure.ownerUnavailable }, authorize: {},
      disposition: { _ in .required }, isPublished: { _ in false }, filesVerified: { _ in true },
      mergeRetaining: { restoration in account.invalidate(); return try await owner.arrivalB8Merge(restoration,
        authority: guarder, subject: "fixture", required: { true }) }, verify: { _ in true }, removal: { _ in }))
    do { _ = try await history.place(entry); XCTFail("Account changed at actual writer") } catch { XCTAssertTrue(error is CancellationError) }
    let rows = try await owner.arrivalB8ReadAll()
    XCTAssertTrue(rows.isEmpty)
  }
  func testHistoryManualRowsUseNamesInsteadOfDeviceIds() throws {
    let record = BackendArrivalHistory.Record(category: .dashboard, id: "dashboard", projectId: "project",
      value: CloudValue(.object([.init("layout", .object([.init("widgets", .array([]))]))])))
    var records = BackendArrivalB8Records()
    _ = try records.admitHistory(record, device: device, epoch: 1, at: 1)
    let rows = records.contents(deviceNames: [device: "Fixture Mac"], projectNames: ["project": "Fixture project"])
    XCTAssertEqual(rows.first?.changedBy, "Fixture Mac")
    XCTAssertEqual(rows.first?.place, "Fixture project")
  }

  func testAncestorWinsBeforeClockAndStaleMaterialIsRetained() throws {
    let value = CloudValue(.object([.init("name", .string("Fixture"))]))
    let first = try BackendArrivalB8Records.definition(kind: "servers", id: "server", project: nil,
      value: value, device: device, epoch: 1, parent: nil, at: 100)
    let descendant = try BackendArrivalB8Records.definition(kind: "servers", id: "server", project: nil,
      value: CloudValue(.object([.init("name", .string("Changed"))])), device: device, epoch: 1, parent: first, at: 1)
    var records = BackendArrivalB8Records()
    XCTAssertTrue(try records.adopt(first))
    XCTAssertTrue(try records.adopt(descendant))
    XCTAssertFalse(try records.adopt(first))
    XCTAssertEqual(records.active["servers:server"], descendant)
    XCTAssertTrue(records.versions["servers:server"]?.contains(first) == true)
  }
  func testKeeperPurgeDoesNotPretendToEraseOrdinaryKeeperMaterial() throws {
    var records = BackendArrivalB8Records()
    XCTAssertThrowsError(try records.perform(.purge([.init(id: "servers:server", kind: "servers", name: "Fixture")]),
      device: device, epoch: 1)) { error in XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
  }
  func testReportReadSurfaceDoesNotExposeKeeperOrBinMetadata() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let file = try disk.folder("reports").appendingPathComponent("routine-reports.json")
    try NativeRPCValue.array([.object([.init("id", .string("report")), .init("kind", .string("report")),
      .init("text", .string("Fixture")), .init("_arrivalB8", .object([.init("private", .string("keeper"))]))])]).encodedJSON().write(to: file)
    let rows = try await reports(disk).reports("routine")
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?["_arrivalB8"], .missing)
  }
  func testDashboardReadSurfaceDoesNotExposeKeeperMetadata() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let (owner, guarder) = try historyAuthority(disk), path = try disk.folder("project").path
    try await owner.save(projectPath: path, layout: .object([.init("widgets", .array([]))]))
    try await owner.arrivalB8BindHistory(subject: "fixture", device: device, epoch: 1,
      keeperDirectory: disk.root.appendingPathComponent("account/arrival"), authority: guarder)
    _ = try await owner.arrivalB8Capture(locations: [.init(projectId: "project", rootId: UUID().uuidString.lowercased(), path: path)],
      device: device, epoch: 1, subject: "fixture", authority: guarder)
    let current = try await owner.load(projectPath: path)
    XCTAssertEqual(current["_arrivalB8"], .missing)
  }
  func testMalformedHistoryTimeCannotTrapOnIntegerConversion() throws {
    for value in [NativeRPCValue.number(-1), .number(1e100), .number(1.5)] {
      XCTAssertThrowsError(try BackendArrivalB8HistoryMetadata.timestamp(value))
    }
  }
  func testLegacyRegistryRootReceiptIsAdoptedWithoutAnArchivePump() async throws {
    let disk = try Disk()
    defer { try? disk.remove() }
    let folder = try disk.folder("root"), file = disk.root.appendingPathComponent("projects.json"), registry = BackendPROJRegistry(fileURL: file)
    let s = scope(disk), id = UUID().uuidString
    _ = try await registry.save(.init(id: "project", name: "Project", folders: [folder.path]))
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "a", count: 64), deviceID: device)
    let directory = try account.directory(owner: disk.root, namespace: "projects")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try NativeRPCValue.object([.init("roots", .array([.object([.init("projectId", .string("project")),
      .init("rootId", .string(id)), .init("path", .string(folder.path))])]))]).encodedJSON().write(to: directory.appendingPathComponent("roots.json"))
    try await registry.arrivalB8Bind(s)
    let old = try registry.arrivalB1RootRevision()
    try await registry.arrivalB8AdoptLegacyRoots(account, fence: s.fence)
    let known = try await registry.arrivalB8Known(fence: s.fence), next = try registry.arrivalB1RootRevision()
    XCTAssertEqual(known.locations.first?.rootId, id)
    XCTAssertNotEqual(old, next)
    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("ledger.sqlite").path))
  }

}
