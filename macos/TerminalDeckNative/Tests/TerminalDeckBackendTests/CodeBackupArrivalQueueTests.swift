import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private actor CodeBackupArrivalFetchGate {
  private let delay: Duration
  private(set) var calls = 0
  private(set) var active = 0
  init(delay: Duration = .seconds(60)) { self.delay = delay }
  func fetch() async throws -> CloudLocalBlob {
    calls += 1; active += 1
    defer { active -= 1 }
    try await Task.sleep(for: delay)
    throw CloudFailure.unavailable
  }
}
private actor CodeBackupArrivalRoots {
  private var values: [String: URL] = [:]
  func set(_ values: [String: URL]) { self.values = values }
  func get() -> [String: URL] { values }
}

final class CodeBackupArrivalQueueTests: XCTestCase, @unchecked Sendable {
  private func base() throws -> URL {
    let path = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("code-arrival-queue/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    return path
  }
  private func operation() throws -> CloudOperation {
    let project = "fixture-code", root = BackendCloudCodeBackup.mainRoot
    let slot = try CloudBackupDigest.of([project, root]), id = UUID().uuidString.lowercased()
    let reference = CloudBlobRef(blobId: UUID().uuidString.lowercased(), sha256: String(repeating: "a", count: 64),
      md5: String(repeating: "b", count: 32), bytes: 1, storageClass: .brain, purpose: .backup, keyEpoch: 1)
    let payload = CloudValue(try NativeRPCValue.parseJSON(CloudWire.canonical(reference)))
    return .init(v: 1, opId: id, originDevice: UUID().uuidString.lowercased(), domain: "backup", entityId: slot,
      revision: id, parents: [], kind: .put, projectId: project, rootId: root,
      source: .init(sourceId: slot, recordId: id), createdAt: CloudSyncBytes.now() - 86_400_000,
      payload: payload, payloadHash: try CloudBackupDigest.of(payload))
  }
  private func owner(_ base: URL, roots: CodeBackupArrivalRoots, fetch: CodeBackupArrivalFetchGate) throws -> BackendCloudCodeBackup {
    let folder = base.appendingPathComponent("Project"), state = base.appendingPathComponent("state")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    let content = try CloudSyncContent(subject: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", epoch: 1, keyProvider: { _ in Data(repeating: 5, count: 32) })
    return try BackendCloudCodeBackup(directory: state, deviceId: UUID().uuidString.lowercased(), brain: content,
      secrets: content, outbox: CaptureTestOutbox(), fetch: { _, _ in try await fetch.fetch() },
      projects: { [.init(id: "fixture-code", name: "Fixture", folders: [folder.path])] },
      roots: { _ in await roots.get() }, recover: { _, _, _, _, _ in XCTFail("a suspended download cannot publish") })
  }

  func testImportReleasesQueueWithoutFetchingOldFilesAndKeepsDurablePendingCoverage() async throws {
    let base = try base(); defer { try? FileManager.default.removeItem(at: base) }
    let gate = CodeBackupArrivalFetchGate(), roots = CodeBackupArrivalRoots()
    let owner = try owner(base, roots: roots, fetch: gate), op = try operation()
    await roots.set([CloudProjectFoldersRules.key(projectId: "fixture-code"): base.appendingPathComponent("Project")])
    let prepared = try await owner.validateIncoming([op], files: [])
    let receipt = try await owner.applyPrepared(prepared, origin: .init(deviceId: op.originDevice, sequence: .init(1)))
    let calls = await gate.calls
    XCTAssertEqual(calls, 0)
    XCTAssertEqual(receipt.results.map(\.status), [.applied])
    XCTAssertEqual(receipt.counts.records, 1)
    XCTAssertEqual(receipt.counts.files, 0)
    XCTAssertEqual(receipt.counts.blocked, 0)
    let sources = try await owner.sourceInventory()
    XCTAssertEqual(sources.first { $0.sourceId == op.entityId }?.complete, false)
    XCTAssertFalse(sources.first { $0.sourceId == op.entityId }?.blockedReasons.isEmpty ?? true)
    let verification = try await owner.verify(receipt)
    XCTAssertTrue(verification.verified)
    let reopened = try self.owner(base, roots: roots, fetch: gate)
    let snapshot = try await reopened.snapshot(cut: .init(snapshotId: UUID().uuidString, at: 1, watermarks: [:]))
    XCTAssertEqual(snapshot.operations, [op])
    let repeated = try await reopened.applyPrepared(prepared, origin: .init(deviceId: op.originDevice, sequence: .init(1)))
    XCTAssertEqual(repeated, receipt)
    await owner.stop(); await reopened.stop()
  }

  func testStopCancelsSeparateArrivalAndLeavesNewerLocalWorkUntouched() async throws {
    let base = try base(); defer { try? FileManager.default.removeItem(at: base) }
    let gate = CodeBackupArrivalFetchGate(), roots = CodeBackupArrivalRoots()
    let owner = try owner(base, roots: roots, fetch: gate), folder = base.appendingPathComponent("Project")
    let local = folder.appendingPathComponent("newer.swift"), bytes = Data("synthetic newer local work".utf8)
    try bytes.write(to: local)
    try await owner.start() // no resolved roots yet, so no competing local capture
    await roots.set([CloudProjectFoldersRules.key(projectId: "fixture-code"): folder])
    let op = try operation(), prepared = try await owner.validateIncoming([op], files: [])
    let clock = ContinuousClock(), start = clock.now
    let receipt = try await owner.applyPrepared(prepared, origin: .init(deviceId: op.originDevice, sequence: .init(2)))
    XCTAssertLessThan(start.duration(to: clock.now), .seconds(1), "the import must not wait for the 60-second object download")
    XCTAssertEqual(receipt.counts.files, 0)
    let deadline = clock.now.advanced(by: .seconds(2))
    while await gate.active == 0, clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let active = await gate.active, sources = try await owner.sourceInventory()
    XCTAssertEqual(active, 1)
    XCTAssertEqual(sources.first { $0.sourceId == op.entityId }?.complete, false)
    await owner.stop()
    let stopped = clock.now.advanced(by: .seconds(2))
    while await gate.active > 0, clock.now < stopped { try await Task.sleep(for: .milliseconds(10)) }
    let remaining = await gate.active
    XCTAssertEqual(remaining, 0)
    XCTAssertEqual(try Data(contentsOf: local), bytes)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["newer.swift"])
  }

  func testRecoveryFailureSurvivesRestartWithoutHoldingTheImportedIndex() async throws {
    let base = try base(); defer { try? FileManager.default.removeItem(at: base) }
    let gate = CodeBackupArrivalFetchGate(delay: .milliseconds(10)), roots = CodeBackupArrivalRoots()
    let owner = try owner(base, roots: roots, fetch: gate)
    try await owner.start()
    await roots.set([CloudProjectFoldersRules.key(projectId: "fixture-code"): base.appendingPathComponent("Project")])
    let op = try operation(), prepared = try await owner.validateIncoming([op], files: [])
    let receipt = try await owner.applyPrepared(prepared, origin: .init(deviceId: op.originDevice, sequence: .init(3)))
    XCTAssertEqual(receipt.counts.blocked, 0)
    var reasons: [String] = []
    let clock = ContinuousClock(), deadline = clock.now.advanced(by: .seconds(2))
    while clock.now < deadline {
      reasons = try await owner.sourceInventory().flatMap(\.blockedReasons)
      if reasons.contains(where: { $0.contains(Self.unreachable) }) { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(reasons.contains { $0.contains(Self.unreachable) })
    let reopened = try self.owner(base, roots: roots, fetch: gate)
    let afterRestart = try await reopened.sourceInventory().flatMap(\.blockedReasons)
    XCTAssertTrue(afterRestart.contains { $0.contains(Self.unreachable) })
    await owner.stop(); await reopened.stop()
  }

  /// fix11 C24: this was "CloudFailure.unavailable" on his Cloud page; the cause is now said in plain words.
  static let unreachable = "your Cloud cannot be reached right now."

  /// fix11 C24: each failing arrival pass added its line again (the list only grew), and the lines named code words and
  /// the project's id. Two failing passes now leave one line, in plain words, with the project's name.
  func testTwoFailingArrivalPassesLeaveOnePlainLineWithTheProjectsName() async throws {
    let base = try base(); defer { try? FileManager.default.removeItem(at: base) }
    let gate = CodeBackupArrivalFetchGate(delay: .milliseconds(10)), roots = CodeBackupArrivalRoots()
    let owner = try owner(base, roots: roots, fetch: gate)
    try await owner.start()
    await roots.set([CloudProjectFoldersRules.key(projectId: "fixture-code"): base.appendingPathComponent("Project")])
    func lines() async throws -> [String] {
      try await owner.sourceInventory().first { $0.sourceId == "code-backup" }?.blockedReasons ?? []
    }
    let clock = ContinuousClock()
    for pass in 1...2 {
      let op = try operation(), prepared = try await owner.validateIncoming([op], files: [])
      _ = try await owner.applyPrepared(prepared, origin: .init(deviceId: op.originDevice, sequence: .init(pass == 1 ? 11 : 12)))
      let deadline = clock.now.advanced(by: .seconds(3))
      while clock.now < deadline {
        let calls = await gate.calls, active = await gate.active
        if calls >= pass, active == 0 { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .milliseconds(300))
    }
    let calls = await gate.calls
    XCTAssertEqual(calls, 2, "Two arrival passes ran.")
    let said = try await lines()
    XCTAssertEqual(said.filter { $0.hasPrefix("Code for Fixture is waiting: ") }.count, 1, "\(said)")
    XCTAssertTrue(said.contains { $0.contains(Self.unreachable) }, "\(said)")
    for line in said {
      XCTAssertFalse(line.contains("CloudBackupError") || line.contains("CloudFailure") || line.contains("fixture-code"), line)
    }
    await owner.stop()
  }

  func testEveryFailureIsSaidInPlainWords() {
    let backup: [CloudBackupError] = [.unsafePath, .changedDuringRead, .unsupportedFile, .invalidManifest, .limitExceeded,
      .destinationChanged, .alreadyExists, .readbackFailed, .unavailable, .incomplete]
    let cloud: [CloudFailure] = [.invalidRequest, .unsupportedFormat, .unsafeConfiguration, .unavailable, .gateClosed, .storageRequired,
      .checksumMismatch, .idReused, .versionChanged, .secretsLocked, .deviceRevoked, .budgetPaused]
    let said = backup.map { BackendCloudCodeBackup.reason($0) } + cloud.map { BackendCloudCodeBackup.reason($0) } + [BackendCloudCodeBackup.reason(CocoaError(.fileNoSuchFile))]
    for line in said {
      XCTAssertFalse(line.contains("Error") || line.contains("Failure") || line.contains("_"), line)
      XCTAssertTrue(BackendCloudPageWords.isPlain(line), line)
    }
    XCTAssertEqual(Set(backup.map { BackendCloudCodeBackup.reason($0) }).count, backup.count, "Two causes never read as one.")
    XCTAssertEqual(BackendCloudCodeBackup.name(.init(id: "terminal-deck", name: "Terminal Deck", folders: [])), "Terminal Deck")
    // A private kind that fails is named as itself, not as "Saved passwords".
    let privateWork = CloudSecretRecord(sourceId: "instruction-secrets", recordId: "notes.md", domain: "app", payload: .init(.null))
    let line = BackendCloudSecretApplyFailure.reason(CloudFailure.unavailable, record: privateWork, stage: "apply")
    XCTAssertTrue(line.hasPrefix("Private AI work and instructions apply refused (saved item, "), line)
    XCTAssertFalse(line.contains("Saved passwords") || line.contains("saved password"), line)
    XCTAssertFalse(line.contains("CloudFailure"), line)
    // Its cause is plain words too, whatever stopped it, and never the error's own text (it can hold a secret).
    let remote = CloudFailure.remote(.init(code: "secret_in_code", message: "sk-secret-in-message", retryable: true, requestId: "req-1"))
    let causes: [any Error] = [CloudFailure.unavailable, remote, ArrivalPathFailure.unknownRoot, BackendArrivalAISettingsFields.Failure.malformed,
      BackendArrivalAISettings.Failure.verificationFailed, CancellationError(), CocoaError(.fileNoSuchFile)]
    for cause in causes {
      let said = BackendCloudSecretApplyFailure.reason(cause, record: privateWork, stage: "apply")
      XCTAssertFalse(said.contains("CloudFailure") || said.contains("path.") || said.contains("field.") || said.contains("settings."), said)
      XCTAssertFalse(said.contains("secret_in_code") || said.contains("sk-secret-in-message"), said)
      XCTAssertTrue(BackendCloudPageWords.isPlain(said), said)
    }
  }
}
