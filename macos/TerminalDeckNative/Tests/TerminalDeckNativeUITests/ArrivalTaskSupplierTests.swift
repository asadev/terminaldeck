import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Disposable actual task/keeper files and kernel children; no app or real account is opened.
final class ArrivalTaskSupplierTests: XCTestCase, @unchecked Sendable {
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data { Data(repeating: 31, count: 32) }
  }
  private struct Rig: Sendable {
    let root: URL
    let store: BackendTaskStore
    let records: CloudBrainAgentsStore
    let owner: BackendCloudKindsTasks
    let account: CloudBrainAgentsAccount
    let origins: CloudBrainRecordOrigins
    let lifetime: CloudArrivalWriteLifetime
    let content: BackendArrivalOriginalContent
    let stage: ArrivalPinnedRangeStage
    static func make() async throws -> Self {
      let root = Bundle(for: ArrivalTaskSupplierTests.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("arrival-task-supplier-" + UUID().uuidString)
      let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "a", count: 64), deviceID: ArrivalB9Fixtures.device)
      let cloud = root.appendingPathComponent("cloud")
      let records = try CloudBrainAgentsStore(directory: cloud.appendingPathComponent(account.subjectHash + "/kinds"),
        account: account, clock: .service { 1_800_000_000_000 })
      let origins = try CloudBrainRecordOrigins(cloudFolder: cloud, account: account.subjectHash)
      let store = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("tasks"), ownership: .exclusive))
      try await store.start(); try await store.cloudAttach(account)
      let owner = BackendCloudKindsTasks(store: store, projects: { [] })
      owner.configureDeleteRule(gate: { true }, macNames: { _ in "Synthetic" }, serviceTime: { 1_800_000_000_000 })
      _ = try owner.adapter(store: records, account: account, origins: origins)
      let lifetime = CloudArrivalWriteLifetime()
      try await store.arrivalActivate(account: account, keyEpoch: 1, lifetime: lifetime, enabled: { true })
      let stage = try ArrivalPinnedRangeStage(directory: root.appendingPathComponent("ranges"), subject: ArrivalB9Fixtures.subject,
        unlock: Unlock(), lifetime: lifetime)
      let content = try BackendArrivalOriginalContent(directory: root.appendingPathComponent("references"),
        subject: ArrivalB9Fixtures.subject, stage: stage, unlock: Unlock(), lifetime: lifetime,
        current: {}, disposition: { _ in .required }, changed: { _ in })
      return .init(root: root, store: store, records: records, owner: owner, account: account, origins: origins,
        lifetime: lifetime, content: content, stage: stage)
    }
    func close() async throws {
      await content.stop(); await stage.drain(); await store.cloudDetach(); try await store.stop()
      try FileManager.default.removeItem(at: root)
    }
    func files(_ operations: [CloudOperation] = []) -> BackendArrivalTaskLinks.Files {
      .init(store: store, content: content, stage: stage, subject: ArrivalB9Fixtures.subject, epoch: 1,
        check: { try lifetime.check() }, originals: { operations })
    }
  }

  private func task() throws -> BackendTaskRecord {
    let id = UUID().uuidString.lowercased()
    return try .init(.object([.init("id", .string("local:" + id)), .init("keyId", .string("local")),
      .init("externalTaskId", .string(id)), .init("local", .bool(true)), .init("title", .string("Supplier test"))]))
  }
  private func operation(_ task: BackendTaskRecord, file: NativeRPCValue, bytes: Data) throws -> CloudOperation {
    let revision = UUID().uuidString.lowercased(), id = try XCTUnwrap(file["id"].string)
    let cut = NativeRPCValue.object([.init("v", .number(1)), .init("taskId", .string(task.id)),
      .init("attachments", .array([.string(id)])), .init("runHistory", .array([])),
      .init("files", .array([.object([.init("id", .string(id)), .init("bytes", .string(String(bytes.count))),
        .init("sha256", .string(CloudSyncBytes.hash(bytes)))])]))])
    let fields: [String: NativeRPCValue] = ["id": .string(task.id), "keyId": .string("local"),
      "externalTaskId": task.value["externalTaskId"], "local": .bool(true), "title": .string("Original task"),
      "place": .string("tasks"), "$exists": .bool(true),
      "detail": .object([.init("comments", .array([])), .init("attachments", .array([file])), .init(BackendTaskArrivalLinks.cutKey, cut)])]
    let version = CloudBrainMergeVersion(table: BackendCloudKindsTasks.table.version,
      minTable: BackendCloudKindsTasks.table.version, baseline: false, fields: fields,
      stamps: Dictionary(uniqueKeysWithValues: fields.keys.map { ($0, .init(time: 1_800_000_000_000, op: revision)) }))
    let payload = CloudValue(version.payload())
    return .init(v: 1, opId: revision, originDevice: ArrivalB9Fixtures.device, domain: "tasks", entityId: "task:" + task.id,
      revision: revision, parents: [], kind: .put, source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: "task:" + task.id),
      createdAt: 1_800_000_000_000, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
  }

  func testActualTaskFileCrossesSharedCustodyAndReopensItsOwnerReceipt() async throws {
    let sender = try await Rig.make(), receiver = try await Rig.make()
    addTeardownBlock { try await sender.close(); try await receiver.close() }
    let row = try task(), bytes = Data("Original attachment, including its last byte.\n".utf8)
    let files = BackendTaskAttachments(persistence: await sender.store.persistence,
      authorizeSource: { URL(fileURLWithPath: $0) })
    // The upload clock reads fractional milliseconds; the V2 wire carries safe integers only.
    // Like every other time in this file, the fixture fixes the upload time.
    let metadata = try files.upload(row, name: "original.txt", mime: "text/plain", bytes: bytes, actor: "me")
      .setting("at", .number(1_800_000_000_000))
    let operation = try operation(row, file: metadata, bytes: bytes)
    let version = try CloudBrainMergeVersion(payload: operation.payload.raw)
    try sender.records.receive(CloudBrainRecordKey(domain: "tasks", entity: operation.entityId),
      [.init(node: .init(opId: operation.opId, parents: [], device: operation.originDevice,
        time: operation.createdAt, baseline: false), version: version)], table: BackendCloudKindsTasks.table)
    let source = sender.files([operation])
    let snapshot = try await source.snapshot(projectId: nil, kind: "tasks")
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    XCTAssertTrue(snapshot.scanComplete)
    let entry = try XCTUnwrap(entries.first)
    XCTAssertEqual(entries.count, 1)
    XCTAssertEqual(entry.versionId, operation.revision)
    let signed = try await ArrivalB9Fixtures.verified(entries)
    let destination = receiver.files()
    try await destination.attachment().catalog(signed.index, nil)
    try await destination.stage(entry: entry)
    let actualBytes = try await source.read(entry: entry, offset: .zero, maximumBytes: 64 * 1024)
    XCTAssertEqual(actualBytes, bytes)
    try await destination.write(entry: entry, offset: .zero, bytes: actualBytes)
    let receipt = try await destination.verifyAndCommit(entry: entry)
    let delivery = try await receiver.store.arrivalLinkDelivery()
    XCTAssertTrue(delivery.lease.account === receiver.lifetime)
    let reference = BackendArrivalTaskLinks.Reference(kind: .attachment, id: entry.recordId)
    let material = try await delivery.reopen(operation.entityId, reference)
    XCTAssertEqual(material.receipt, receipt)
    let reopened = try await material.read(0, 64 * 1024)
    let tail = try await material.read(Int64(bytes.count), 1)
    XCTAssertEqual(reopened, bytes)
    XCTAssertTrue(tail.isEmpty)
    let relative = try XCTUnwrap(metadata["file"].string)
    try FileManager.default.removeItem(at: receiver.root.appendingPathComponent("tasks/" + relative))
    do { _ = try await delivery.reopen(operation.entityId, reference); XCTFail("A saved receipt cannot replace the original bytes") }
    catch { }
  }

  func testRetiringOldDeliveryCannotDetachItsReplacement() async throws {
    let rig = try await Rig.make()
    addTeardownBlock { try await rig.close() }
    let old = try await rig.store.arrivalLinkAttachment(account: rig.lifetime)
    let oldDelivery = try await rig.store.arrivalLinkDelivery()
    old.invalidate()
    await rig.store.arrivalRetireLinkDelivery(account: rig.lifetime, attachment: old)
    try await rig.store.arrivalActivate(account: rig.account, keyEpoch: 1, lifetime: rig.lifetime, enabled: { true })
    let replacement = try await rig.store.arrivalLinkAttachment(account: rig.lifetime)
    XCTAssertFalse(old === replacement)
    await rig.store.arrivalRetireLinkDelivery(account: rig.lifetime, attachment: old)
    let delivery = try await rig.store.arrivalLinkDelivery()
    try await delivery.check()
    XCTAssertTrue(replacement.isActive)
    do { try await oldDelivery.check(); XCTFail("An old delivery cannot borrow the replacement attachment") } catch { }
  }

  func testRunHistoryReceiptReopensStoppedOriginalAndRejectsAnotherTask() async throws {
    let rig = try await Rig.make()
    addTeardownBlock { try await rig.close() }
    let row = try task()
    let record = BackendArrivalHistory.Record(category: .taskRun, id: "actual-run", value: CloudValue(.object([
      .init("id", .string("actual-run")), .init("agent_id", .string("fixture-agent")), .init("task_id", .string(row.id)),
      .init("session_id", .string("past-session")), .init("started_at", .number(1_800_000_000_000)), .init("running", .bool(true))])))
    let entry = try BackendArrivalHistory.entry(record, revision: .init(id: UUID().uuidString.lowercased(), parents: [],
      deviceId: rig.account.deviceID, modifiedAt: 1_800_000_000_000, keyEpoch: 1))
    let authority = BackendArrivalW5Browser.Authority(lifetime: rig.lifetime, current: {})
    let history = BackendArrivalHistory(ports: .init(inventory: { throw CloudFailure.unavailable }, authorize: {},
      disposition: { _ in .required }, isPublished: { _ in false }, filesVerified: { $0.files.isEmpty },
      mergeRetaining: { try await rig.store.arrivalHistoryMerge($0, authority: authority) },
      verify: { try await rig.store.arrivalHistoryVerify($0, authority: authority) }, removal: { _ in throw CloudFailure.unavailable }))
    let receipt = try await history.place(entry)
    let delivery = try await rig.store.arrivalLinkDelivery()
    let reference = BackendArrivalTaskLinks.Reference(kind: .runHistory, id: record.recordId)
    let material = try await delivery.reopen("task:" + row.id, reference)
    XCTAssertEqual(material.receipt, receipt)
    let reopened = try await material.read(0, 64 * 1024)
    XCTAssertEqual(reopened, try CloudWire.canonical(entry.payload))
    do { _ = try await delivery.reopen("task:local:another", reference); XCTFail("A run belongs to its original task") }
    catch { }
    rig.lifetime.invalidate()
    do { try await delivery.check(); XCTFail("The account was revoked") } catch { }
  }
}

final class ArrivalPhysicalSupplierTests: XCTestCase, @unchecked Sendable {
  func testRealNativeGroupIsStoppedOnPermitLossAndConfirmedBeforeRelease() async throws {
    let lease = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(), itemId: "owned-fixture",
      deviceId: ArrivalB9Fixtures.device, requestId: UUID().uuidString.lowercased(), definitionHash: String(repeating: "a", count: 64), fence: "1")
    let timing = BackendArrivalBackgroundTimingV2.live
    let permit = try BackendArrivalBackgroundPermitV2(lease: lease, expiresAt: timing.wall() + 180_000,
      sentAt: timing.now(), timing: timing)
    let invocation = BackendArrivalBackgroundInvocation(executable: "/bin/sh", arguments: ["-c", "/bin/sleep 60 & wait"],
      cwd: FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path, environment: [:], ports: [])
    let child = try BackendDevProcessExecutor().arrivalSpawn(invocation, runId: lease.leaseId, lease: lease,
      permit: permit, inheritedEnvironment: [:])
    let owned = try XCTUnwrap(child as? any BackendArrivalB8FencedChild)
    let exited = expectation(description: "exact group stopped")
    child.onExit { exited.fulfill() }
    XCTAssertNotNil(child.processID)
    XCTAssertFalse(child.confirmedExited)
    permit.invalidate()
    await fulfillment(of: [exited], timeout: 10)
    try await owned.fenceAndConfirmExit()
    XCTAssertTrue(child.confirmedExited)
    XCTAssertThrowsError(try permit.withLaunch {})
  }
}

final class ArrivalManagedSupplierTests: XCTestCase, @unchecked Sendable {
  private struct Sessions: BackendDevSessionAccess {
    func openShell(folder: String, context: NativeRPCContext) throws -> String { throw CloudFailure.unavailable }
    func type(sessionID: String, text: String, context: NativeRPCContext) throws { throw CloudFailure.unavailable }
    func output(sessionID: String, context: NativeRPCContext) -> String { "" }
    func alive(sessionID: String) -> Bool { false }
  }
  private struct Ports: BackendDevPortScanning {
    func scan(force: Bool) -> [BackendDevPort] { [] }
  }
  func testProductionSuppliersReadRetainedOriginalsAndRequireCurrentRegistration() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-managed-supplier-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let subject = ArrivalB9Fixtures.subject, account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: attachment, current: {})
    let scope = BackendArrivalB8OwnerScope(subject: subject, device: ArrivalB9Fixtures.device, epoch: 1,
      directory: root.appendingPathComponent("arrival"), fence: fence, required: { _ in true })
    let dev = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
      sessions: Sessions(), ports: Ports())
    try await dev.arrivalB8Bind(scope, file: scope.directory.appendingPathComponent("definitions.json"))
    let definition = try BackendArrivalBackgroundDefinition(itemId: "dev-root", name: "Real registered recipe", platform: "macos",
      program: ToolRef(toolId: "npm"), args: [.literal("run"), .literal("dev")],
      cwd: PortablePath(anchor: .project, projectId: "project", rootId: "root"))
    let original = try await dev.arrivalB8Admit(definition, device: scope.device, epoch: 1, fence: fence)
    let routines = BackendRoutinesStore(directory: root.appendingPathComponent("routines"))
    try routines.arrivalB8Bind(scope)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: definition.cwd, localPath: root.path)])
    let binding = try BackendArrivalManagedLaunchItems.retainedOwners(subject: subject, account: account, attachment: attachment,
      dev: dev, routines: routines, roots: { .init(revision: "actual-registry-cut", roots: [.init(projectId: "project", rootId: "root")]) },
      current: { try await fence.check() })
    let inventory = try await binding.inventory(paths: paths)
    XCTAssertEqual(inventory.map(\.original), [original])
    XCTAssertEqual(try inventory.first?.definition(), definition)
    attachment.invalidate()
    do { _ = try await binding.inventory(paths: paths); XCTFail("A detached registration cannot answer") } catch { }
  }
}
