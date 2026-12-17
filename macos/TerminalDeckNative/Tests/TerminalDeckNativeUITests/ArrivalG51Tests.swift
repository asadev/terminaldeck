import Foundation
import CryptoKit
import Testing
import SQLite3
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Synthetic keys, HTTP answers and scratch custody only. No provider, Keychain, native
/// app, real account or service is consulted. These tests are written, not executed here.
@Suite(.serialized)
struct ArrivalG51Tests {
  private let subject = "10000000-0000-4000-8000-000000000051"
  private let other = "20000000-0000-4000-8000-000000000051"
  private let device = "30000000-0000-4000-8000-000000000051"
  private let blockBytes = 1_048_576

  private final class Scratch: @unchecked Sendable {
    let directory = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g51-" + UUID().uuidString)
    init() throws { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    deinit { try? FileManager.default.removeItem(at: directory) }
    func sql(_ command: String) throws {
      var db: OpaquePointer?
      guard sqlite3_open_v2(directory.appendingPathComponent("arrival-range-stages.sqlite").path, &db,
        SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db else { throw ArrivalFailure.unavailable }
      defer { sqlite3_close(db) }
      guard sqlite3_exec(db, command, nil, nil, nil) == SQLITE_OK else { throw ArrivalFailure.unavailable }
    }
  }
  private actor Gate {
    private var arrived = false
    private var released = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    func park() async {
      arrived = true
      let values = observers; observers.removeAll(); for value in values { value.resume() }
      if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func entered() async { if !arrived { await withCheckedContinuation { observers.append($0) } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
  }
  private actor Unlock: ArrivalUnlockPort {
    var calls: [(CloudStorageClass, Int)] = []
    var gate: Gate?
    var unavailable = false
    var alternate = false
    func hold(_ gate: Gate?) { self.gate = gate }
    func refuse(_ value: Bool) { unavailable = value }
    func wrongKey() { alternate = true }
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      calls.append((storageClass, keyEpoch))
      if let gate { await gate.park() }
      guard !unavailable else { throw ArrivalFailure.unavailable }
      return Data(repeating: alternate ? 91 : (storageClass == .brain ? 17 : 29), count: 32)
    }
  }
  private func original(_ data: Data, storage: CloudStorageClass = .secrets, epoch: Int = 3,
    source: String = "provider-archive", id: String = "original-accepted") -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: source, originalId: id, rawBytes: Int64(data.count), rawSha256: CloudSecretsCrypto.hash(data), storageClass: storage, keyEpoch: epoch)
  }
  private func stage(_ scratch: Scratch, unlock: Unlock = Unlock(), account: CloudArrivalWriteLifetime = .init(),
    subject: String? = nil) throws -> ArrivalPinnedRangeStage {
    try .init(directory: scratch.directory, subject: subject ?? self.subject, unlock: unlock, lifetime: account)
  }
  private func refuses(_ operation: () async throws -> Void) async {
    do { try await operation(); Issue.record("Expected refusal") } catch { }
  }
  private func waitForDrain(_ stage: ArrivalPinnedRangeStage) async {
    // Scheduling coordination only; assertions below inspect real durable bytes, not this probe.
    for _ in 0..<10_000 {
      if await stage.isDraining { return }
      await Task.yield()
    }
    Issue.record("Drain did not acquire its attachment fence")
  }

  @Test(arguments: [CloudStorageClass.brain, .secrets])
  func acceptedReplayKeepsOriginalAndBytes(storage: CloudStorageClass) async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("retained exact bytes".utf8)
    let value = original(bytes, storage: storage), id = try await owner.begin(value)
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    #expect(try await owner.finish(stageId: id) == value)
    #expect(try await owner.read(stageId: id, offset: 0, maximumBytes: 100) == bytes)
    #expect(try await owner.begin(value) == id)
    await owner.drain()
  }

  @Test(arguments: [0, 1, 7])
  func alteredOverlapRollsBackEntireAcceptance(offset: Int) async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("abcdefgh".utf8)
    let id = try await owner.begin(original(bytes))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes.prefix(4))
    var incoming = bytes
    incoming[offset] = 255
    if offset < 4 {
      await refuses { try await owner.accept(stageId: id, offset: 0, bytes: incoming) }
      await refuses { _ = try await owner.read(stageId: id, offset: 4, maximumBytes: 1) }
      try await owner.accept(stageId: id, offset: 4, bytes: bytes.suffix(4))
      #expect(try await owner.finish(stageId: id) == original(bytes))
    } else {
      try await owner.accept(stageId: id, offset: 4, bytes: incoming.suffix(4))
      await refuses { _ = try await owner.finish(stageId: id) }
    }
    await owner.drain()
  }

  @Test(arguments: [Int64(-1), 9, Int64.max])
  func invalidOffsetsNeverAcceptOrRead(offset: Int64) async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("12345678".utf8)
    let id = try await owner.begin(original(bytes))
    await refuses { try await owner.accept(stageId: id, offset: offset, bytes: Data([1])) }
    await refuses { _ = try await owner.read(stageId: id, offset: offset, maximumBytes: 1) }
    await refuses { _ = try await owner.finish(stageId: id) }
    await owner.drain()
  }

  @Test func beyondEndAndOverflowingReadRequestsAreBounded() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data(repeating: 7, count: blockBytes + 9)
    let id = try await owner.begin(original(bytes))
    await refuses { try await owner.accept(stageId: id, offset: Int64(bytes.count), bytes: Data([0])) }
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    #expect(try await owner.read(stageId: id, offset: 0, maximumBytes: Int.max).count == blockBytes)
    #expect(try await owner.read(stageId: id, offset: Int64(blockBytes), maximumBytes: Int.max).count == 9)
    #expect(try await owner.read(stageId: id, offset: Int64(bytes.count), maximumBytes: 1).isEmpty)
    await refuses { _ = try await owner.read(stageId: id, offset: 0, maximumBytes: 0) }
    await owner.drain()
  }

  @Test func sparseReverseOrderAndMatchingPartialOverlapCompleteWithoutZeroFill() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("abcdefghij".utf8)
    let value = original(bytes), id = try await owner.begin(value)
    try await owner.accept(stageId: id, offset: 7, bytes: bytes.suffix(3))
    await refuses { _ = try await owner.read(stageId: id, offset: 0, maximumBytes: 10) }
    await refuses { _ = try await owner.finish(stageId: id) }
    try await owner.accept(stageId: id, offset: 2, bytes: bytes.subdata(in: 2..<9))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes.prefix(4))
    #expect(try await owner.finish(stageId: id) == value)
    await owner.drain()
  }

  @Test func restartResumesTheSameDurableHandleAndIndependentHash() async throws {
    let scratch = try Scratch(), bytes = Data(repeating: 43, count: blockBytes + 13), value = original(bytes)
    let first = try stage(scratch), id = try await first.begin(value)
    try await first.accept(stageId: id, offset: 0, bytes: bytes.prefix(blockBytes))
    await first.drain()
    let second = try stage(scratch)
    #expect(try await second.begin(value) == id)
    #expect(try await second.read(stageId: id, offset: 0, maximumBytes: 31) == bytes.prefix(31))
    await refuses { _ = try await second.finish(stageId: id) }
    try await second.accept(stageId: id, offset: Int64(blockBytes), bytes: bytes.suffix(13))
    #expect(try await second.finish(stageId: id) == value)
    await second.drain()
  }

  @Test func declaredHashIsNeverAnInputEcho() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), desired = original(Data("authentic".utf8))
    let id = try await owner.begin(desired)
    try await owner.accept(stageId: id, offset: 0, bytes: Data("different".utf8))
    await refuses { _ = try await owner.finish(stageId: id) }
    await owner.drain()
  }

  @Test func changedImmutableIdentityRefusesAfterRestart() async throws {
    let scratch = try Scratch(), first = try stage(scratch), bytes = Data("1234".utf8)
    let value = original(bytes), id = try await first.begin(value)
    try await first.accept(stageId: id, offset: 0, bytes: bytes)
    await first.drain()
    let second = try stage(scratch)
    await refuses { _ = try await second.begin(original(Data("different".utf8))) }
    await refuses { _ = try await second.begin(original(bytes, storage: .brain)) }
    await refuses { _ = try await second.begin(original(bytes, epoch: 4)) }
    #expect(try await second.finish(stageId: id) == value)
    await second.drain()
  }

  @Test func emptyOriginalIsExplicitlyVerifiedRatherThanAnIncompleteScan() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), value = original(Data())
    let id = try await owner.begin(value)
    #expect(try await owner.finish(stageId: id) == value)
    #expect(try await owner.read(stageId: id, offset: 0, maximumBytes: 1).isEmpty)
    await owner.drain()
  }

  @Test func protectedDiskRowsContainNoPlaintextIdentityBytesOrCoverage() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("synthetic-secret-body-not-for-plaintext-staging".utf8)
    let value = original(bytes, source: "private-source-marker", id: "private-original-marker")
    let id = try await owner.begin(value)
    try await owner.accept(stageId: id, offset: 3, bytes: bytes.subdata(in: 3..<15))
    for file in try FileManager.default.contentsOfDirectory(at: scratch.directory, includingPropertiesForKeys: nil) {
      let disk = try Data(contentsOf: file)
      for marker in [bytes, Data(value.sourceId.utf8), Data(value.originalId.utf8), Data(value.rawSha256.utf8)] {
        #expect(disk.range(of: marker) == nil)
      }
    }
    await owner.drain()
  }

  @Test func corruptedStoredBlockAndSwappedStageBlockRefuseReadAndFinish() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("abcdefgh".utf8)
    let id = try await owner.begin(original(bytes)), otherId = try await owner.begin(original(bytes, id: "another-original"))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    try await owner.accept(stageId: otherId, offset: 0, bytes: bytes)
    try scratch.sql("UPDATE blocks SET sealed = (SELECT sealed FROM blocks WHERE stage = '\(otherId)' LIMIT 1) WHERE stage = '\(id)'")
    await refuses { _ = try await owner.read(stageId: id, offset: 0, maximumBytes: 1) }
    await refuses { _ = try await owner.finish(stageId: id) }
    #expect(try await owner.finish(stageId: otherId) == original(bytes, id: "another-original"))
    try scratch.sql("UPDATE blocks SET sealed = zeroblob(length(sealed)) WHERE stage = '\(otherId)'")
    await refuses { _ = try await owner.finish(stageId: otherId) }
    await owner.drain()
  }

  @Test func aCommittedFinishedStageIsRehashedOnEveryReopen() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("abcdef".utf8)
    let id = try await owner.begin(original(bytes))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    _ = try await owner.finish(stageId: id)
    await owner.drain()
    try scratch.sql("DELETE FROM blocks")
    let reopened = try stage(scratch)
    await refuses { _ = try await reopened.finish(stageId: id) }
    await reopened.drain()
  }

  @Test func wrongAccountRefusesBeforeUnlockAndWrongKeyCannotOpenCustody() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("secret".utf8)
    let id = try await owner.begin(original(bytes))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    await owner.drain()
    let unlock = Unlock(), wrongAccount = try stage(scratch, unlock: unlock, subject: other)
    await refuses { _ = try await wrongAccount.read(stageId: id, offset: 0, maximumBytes: 1) }
    #expect(await unlock.calls.isEmpty)
    await unlock.wrongKey()
    let wrongKey = try stage(scratch, unlock: unlock)
    await refuses { _ = try await wrongKey.finish(stageId: id) }
    await wrongAccount.drain(); await wrongKey.drain()
  }

  @Test func abandonIsDurableIdempotentAndRebeginUsesADifferentTransferHandle() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("retained".utf8), value = original(bytes)
    let id = try await owner.begin(value), otherId = try await owner.begin(original(bytes, id: "other"))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    try await owner.accept(stageId: otherId, offset: 0, bytes: bytes)
    try await owner.abandon(stageId: id); try await owner.abandon(stageId: id)
    await refuses { _ = try await owner.finish(stageId: id) }
    #expect(try await owner.finish(stageId: otherId) == original(bytes, id: "other"))
    let fresh = try await owner.begin(value)
    #expect(fresh != id)
    await refuses { _ = try await owner.finish(stageId: fresh) }
    await owner.drain()
    let reopened = try stage(scratch)
    await refuses { try await reopened.accept(stageId: id, offset: 0, bytes: bytes) }
    #expect(try await reopened.begin(value) == fresh)
    await reopened.drain()
  }

  @Test func abandonFencesAnAcceptSuspendedOnUnlock() async throws {
    let scratch = try Scratch(), unlock = Unlock(), owner = try stage(scratch, unlock: unlock), bytes = Data("abcd".utf8)
    let id = try await owner.begin(original(bytes)), gate = Gate()
    await unlock.hold(gate)
    let writing = Task { try await owner.accept(stageId: id, offset: 0, bytes: bytes) }
    await gate.entered(); await unlock.hold(nil)
    let probe = FactoryProbe()
    let abandoning = Task { try await owner.abandon(stageId: id); await probe.called() }
    for _ in 0..<10_000 {
      if await owner.isAbandoning(id) { break }
      await Task.yield()
    }
    #expect(await owner.isAbandoning(id))
    #expect(await probe.calls == 0)
    await gate.release()
    await refuses { try await writing.value }
    try await abandoning.value
    #expect(await probe.calls == 1)
    await owner.drain()
  }

  @Test func drainWaitsForOwnedUnlockAndCannotCommitAcrossAttachmentRetirement() async throws {
    let scratch = try Scratch(), unlock = Unlock(), account = CloudArrivalWriteLifetime()
    let owner = try stage(scratch, unlock: unlock, account: account), bytes = Data("abcd".utf8), gate = Gate()
    let id = try await owner.begin(original(bytes))
    await unlock.hold(gate)
    let writing = Task { try await owner.accept(stageId: id, offset: 0, bytes: bytes) }
    await gate.entered()
    let probe = FactoryProbe()
    let draining = Task { await owner.drain(); await probe.called() }
    await waitForDrain(owner)
    #expect(await probe.calls == 0)
    await gate.release(); await refuses { try await writing.value }; await draining.value
    #expect(await probe.calls == 1)
    #expect(account.isActive)
    await unlock.hold(nil)
    let replacement = try stage(scratch, unlock: unlock, account: account)
    await refuses { _ = try await replacement.finish(stageId: id) }
    try await replacement.accept(stageId: id, offset: 0, bytes: bytes)
    #expect(try await replacement.finish(stageId: id) == original(bytes))
    await owner.drain()
    #expect(try await replacement.read(stageId: id, offset: 0, maximumBytes: 4) == bytes)
    await replacement.drain()
  }

  @Test func accountRetirementRejectsTheFinalWriteAfterUnlockReturns() async throws {
    let scratch = try Scratch(), unlock = Unlock(), account = CloudArrivalWriteLifetime()
    let owner = try stage(scratch, unlock: unlock, account: account), bytes = Data("abcd".utf8), gate = Gate()
    let id = try await owner.begin(original(bytes))
    await unlock.hold(gate)
    let writing = Task { try await owner.accept(stageId: id, offset: 0, bytes: bytes) }
    await gate.entered(); account.invalidate(); await gate.release()
    await refuses { try await writing.value }; await owner.drain()
    let current = try stage(scratch)
    await refuses { _ = try await current.finish(stageId: id) }
    await current.drain()
  }

  @Test func taskCancellationRejectsAcceptanceAndDoesNotInvalidateAnotherOwner() async throws {
    let scratch = try Scratch(), unlock = Unlock(), owner = try stage(scratch, unlock: unlock), bytes = Data("abcd".utf8), gate = Gate()
    let id = try await owner.begin(original(bytes))
    await unlock.hold(gate)
    let writing = Task { try await owner.accept(stageId: id, offset: 0, bytes: bytes) }
    await gate.entered(); writing.cancel(); await gate.release()
    await refuses { try await writing.value }; await unlock.hold(nil)
    await refuses { _ = try await owner.finish(stageId: id) }
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    #expect(try await owner.finish(stageId: id) == original(bytes))
    await owner.drain()
  }

  @Test func interruptedSQLiteTransactionDoesNotInventAcceptedBytes() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("abcd".utf8)
    let id = try await owner.begin(original(bytes))
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    try scratch.sql("BEGIN IMMEDIATE; DELETE FROM blocks;")
    // Closing the external scratch connection without COMMIT rolls back the simulated crash.
    #expect(try await owner.finish(stageId: id) == original(bytes))
    await owner.drain()
  }

  @Test func constructionAndUnavailableUnlockNeverCreateStagingFiles() async throws {
    let scratch = try Scratch(), unlock = Unlock(), root = scratch.directory.appendingPathComponent("not-opened")
    let owner = try ArrivalPinnedRangeStage(directory: root, subject: subject, unlock: unlock, lifetime: .init())
    #expect(!FileManager.default.fileExists(atPath: root.path))
    #expect(await unlock.calls.isEmpty)
    await unlock.refuse(true)
    await refuses { _ = try await owner.begin(original(Data([1]))) }
    #expect(!FileManager.default.fileExists(atPath: root.path))
    await owner.drain()
  }

  @Test func symlinkAndHardlinkDestinationsAreRefusedWithoutTouchingTargets() async throws {
    let scratch = try Scratch(), outside = try Scratch(), link = scratch.directory.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.directory)
    let owner = try ArrivalPinnedRangeStage(directory: link, subject: subject, unlock: Unlock(), lifetime: .init())
    await refuses { _ = try await owner.begin(original(Data([1]))) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: outside.directory.path).isEmpty)
    let sentinel = outside.directory.appendingPathComponent("keep"), bytes = Data("sentinel".utf8)
    try bytes.write(to: sentinel)
    try FileManager.default.linkItem(at: sentinel, to: scratch.directory.appendingPathComponent("arrival-range-stages.sqlite"))
    let hardlinkOwner = try stage(scratch)
    await refuses { _ = try await hardlinkOwner.begin(original(Data([1]))) }
    #expect(try Data(contentsOf: sentinel) == bytes)
    await owner.drain(); await hardlinkOwner.drain()
  }

  @Test func originalSizeHasNoSmallFileOrPackageCeiling() async throws {
    let scratch = try Scratch(), owner = try stage(scratch)
    let value = ArrivalPinnedRangeStage.Original(sourceId: "large-original-owner", originalId: "large-original",
      rawBytes: Int64.max, rawSha256: CloudSecretsCrypto.hash(Data()), storageClass: .secrets, keyEpoch: 3)
    let id = try await owner.begin(value)
    try await owner.accept(stageId: id, offset: Int64.max - 1, bytes: Data([51]))
    #expect(try await owner.read(stageId: id, offset: Int64.max - 1, maximumBytes: Int.max) == Data([51]))
    await refuses { _ = try await owner.finish(stageId: id) }
    await owner.drain()
  }

  private actor QueueOwner {
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    var rows: [ArrivalEntry]
    var knownRows: [ArrivalEntry]?
    var captures: [BackendArrivalB10Scope?] = []
    var knownScopes: [BackendArrivalB10Scope] = []
    var packScopes: [BackendArrivalB10Scope] = []
    var published: [(BackendArrivalB10Scope?, [ArrivalEntry])] = []
    var unscopedReads = 0
    var rejected = Set<String>()
    var failedKinds = Set<String>()
    var captureGate: Gate?
    var packGate: Gate?
    init(_ rows: [ArrivalEntry], known: [ArrivalEntry]? = []) { self.rows = rows; knownRows = known }
    func fail(_ kinds: Set<String>) { failedKinds = kinds }
    func revoke(_ revision: String) { rejected.insert(revision) }
    func holdCapture(_ gate: Gate?) { captureGate = gate }
    func holdPack(_ gate: Gate?) { packGate = gate }
    func check(_ scope: BackendArrivalB10Scope) throws {
      try account.check(); try attachment.check()
      guard !scope.revision.isEmpty, !rejected.contains(scope.revision) else { throw CancellationError() }
    }
    func legacyKnown() -> [ArrivalEntry]? { unscopedReads += 1; return knownRows }
    func known(_ scope: BackendArrivalB10Scope) throws -> [ArrivalEntry]? {
      try check(scope)
      #expect(BackendArrivalSourceBatch.retryScope == nil)
      knownScopes.append(scope)
      return knownRows
    }
    func capture(_ changes: Set<ArrivalSourceChange>) async throws -> [ArrivalEntry] {
      let scope = BackendArrivalSourceBatch.retryScope
      if let scope { try check(scope) }
      captures.append(scope)
      if let captureGate { await captureGate.park() }
      if let scope { try check(scope) }
      guard failedKinds.isDisjoint(with: changes.map(\.kind)) else { throw ArrivalReceiveFailure.incompleteScan }
      return rows.filter { row in
        changes.contains(where: { $0.kind == row.kind && ($0.projectId == nil || $0.projectId == row.projectId) })
          && (scope?.projects == nil || scope?.projects?.contains(row.projectId ?? "") == true)
      }
    }
    func pack(_ entries: [ArrivalEntry], scope: BackendArrivalB10Scope) async throws -> [ArrivalEntry] {
      try check(scope)
      #expect(BackendArrivalSourceBatch.retryScope == nil)
      packScopes.append(scope)
      if let packGate { await packGate.park() }
      try check(scope)
      return entries
    }
    func post(_ entries: [ArrivalEntry], scope: BackendArrivalB10Scope?) throws {
      // This injected test owner models the *actual* final synchronous writer. A pre/post
      // check at SourceBatch cannot substitute for the caller's G35/owner transaction.
      try account.withMutation {
        try attachment.withMutation {
          if let scope {
            guard !rejected.contains(scope.revision) else { throw CancellationError() }
            #expect(BackendArrivalSourceBatch.retryScope == nil)
          }
          published.append((scope, entries))
        }
      }
    }
  }
  private func entry(_ kind: String = "chats", project: String = "project-a") throws -> ArrivalEntry {
    let payload = CloudValue(.object([])), bytes = try CloudArrivalWire.encode(payload)
    return .init(kind: kind, recordId: "original-record-" + kind, projectId: project, rootId: nil,
      versionId: "40000000-0000-4000-8000-000000000051", parents: [], originDeviceId: device,
      modifiedAt: 51, storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "record",
      payload: payload, rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
  }
  private func scope(_ revision: String = "grant-a", project: String = "project-a", request: UUID = UUID()) -> BackendArrivalB10Scope {
    .init(subject: subject, revision: revision,
      rpc: .init(caller: .pairedDevice, ownerID: "synthetic-owner", requestID: request,
        origin: URL(string: "https://g51.test"), capabilities: ["cloud.read", "cloud.write"]),
      projects: [project], folders: ["/synthetic/project/subfolder"], providers: ["codex"])
  }
  private func batch(_ owner: QueueOwner, timer: Gate, scoped: Bool = true) -> BackendArrivalSourceBatch {
    let ports = BackendArrivalSourceBatch.Ports(check: { try owner.account.check(); try owner.attachment.check() },
      known: { await owner.legacyKnown() }, capture: { try await owner.capture($0) },
      pack: { rows, _ in rows }, publish: { try await owner.post($0, scope: nil) })
    let scopedPorts = BackendArrivalSourceBatch.ScopedPorts(check: { try await owner.check($0) },
      known: { try await owner.known($0) }, pack: { rows, _, scope in try await owner.pack(rows, scope: scope) },
      publish: { rows, scope in try await owner.post(rows, scope: scope) })
    if scoped { return .init(ports: ports, scoped: scopedPorts, sleep: { _ in await timer.park() }) }
    return .init(ports: ports, sleep: { _ in await timer.park() })
  }

  @Test func scopedQueuePreservesExactRPCSelectionsAndOriginalAcrossRetry() async throws {
    let row = try entry(), owner = QueueOwner([row]), timer = Gate(), queue = batch(owner, timer: timer), access = scope()
    await owner.fail(["chats"])
    try await queue.changed(.init(projectId: "project-a", kind: "chats"), scope: access)
    await queue.retry()
    #expect(await queue.state == .failed(["chats"]))
    #expect(await owner.published.isEmpty)
    await owner.fail([]); await queue.retry()
    let captures = await owner.captures
    #expect(captures.count == 2)
    for captured in captures { try access.requireSame(#require(captured)) }
    let posts = await owner.published
    #expect(posts.count == 1)
    try access.requireSame(#require(posts.first?.0))
    #expect(posts.first?.1 == [row])
    #expect(await owner.unscopedReads == 0)
    #expect(await queue.state == .idle)
    #expect(BackendArrivalSourceBatch.retryScope == nil)
    await queue.stop(); await timer.release()
  }

  @Test func twoCallerScopesAndAnAccountEventNeverMergeAuthority() async throws {
    let a = try entry(), b = try entry(project: "project-b"), owner = QueueOwner([a, b]), timer = Gate()
    let queue = batch(owner, timer: timer), first = scope(), second = scope("grant-b", project: "project-b")
    try await queue.changed(.init(projectId: "project-a", kind: "chats"), scope: first)
    try await queue.changed(.init(projectId: "project-b", kind: "chats"), scope: second)
    await queue.changed(.init(projectId: nil, kind: "chats"))
    await queue.retry()
    let captures = await owner.captures, posts = await owner.published
    #expect(captures.count == 3)
    #expect(captures.filter { $0 == nil }.count == 1)
    #expect(Set(captures.compactMap { $0?.revision }) == ["grant-a", "grant-b"])
    #expect(posts.count == 3)
    for (access, rows) in posts {
      if let access { #expect(rows.allSatisfy { access.projects?.contains($0.projectId ?? "") == true }) }
    }
    await queue.stop(); await timer.release()
  }

  @Test func sameRevisionWithDifferentRPCDoesNotCollapseIntoOneCaller() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer)
    let a = scope(), b = scope()
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: a)
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: b)
    await queue.retry()
    let captures = await owner.captures.compactMap { $0 }
    #expect(Set(captures.map { $0.rpc.requestID }) == [a.rpc.requestID, b.rpc.requestID])
    await queue.stop(); await timer.release()
  }

  @Test func unchangedScopedOriginalNeverCreatesANewVersionOrPublication() async throws {
    let row = try entry(), owner = QueueOwner([row], known: [row]), timer = Gate(), queue = batch(owner, timer: timer)
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope())
    await queue.retry(); await queue.retry()
    #expect(await owner.published.isEmpty)
    #expect(await owner.captures.count == 1)
    #expect(await owner.packScopes.isEmpty)
    #expect(await queue.state == .idle)
    await queue.stop(); await timer.release()
  }

  @Test func absentScopedOwnerRefusesBeforeAnyLegacyInventory() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer, scoped: false)
    await refuses { try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope()) }
    await queue.retry()
    #expect(await owner.captures.isEmpty)
    #expect(await owner.unscopedReads == 0)
    #expect(await owner.published.isEmpty)
    await queue.stop(); await timer.release()
  }

  @Test func revokedAndWrongProjectScopeNeverReadAnOwner() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer), access = scope()
    await owner.revoke(access.revision)
    await refuses { try await queue.changed(.init(projectId: nil, kind: "chats"), scope: access) }
    await refuses { try await queue.changed(.init(projectId: "project-b", kind: "chats"), scope: scope("other")) }
    #expect(await owner.knownScopes.isEmpty)
    #expect(await owner.captures.isEmpty)
    await queue.stop(); await timer.release()
  }

  @Test func revocationWhileQueuedRefusesBeforeEvenScopedKnownRead() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer), access = scope()
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: access)
    await owner.revoke(access.revision); await queue.retry()
    #expect(await owner.knownScopes.isEmpty)
    #expect(await owner.unscopedReads == 0)
    #expect(await owner.published.isEmpty)
    #expect(await queue.state == .failed(["chats"]))
    await queue.stop(); await timer.release()
  }

  @Test(arguments: [false, true])
  func finalScopedCommitIsFencedForAccountAndAttachment(attachment: Bool) async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer), gate = Gate()
    await owner.holdPack(gate)
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope())
    let sending = Task { await queue.retry() }
    await gate.entered()
    if attachment { owner.attachment.invalidate() } else { owner.account.invalidate() }
    await gate.release(); await sending.value
    #expect(await owner.published.isEmpty)
    #expect(await queue.state == .failed(["chats"]))
    await queue.stop(); await timer.release()
  }

  @Test func originalGrantRevokedDuringPackCannotReachPublication() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer), gate = Gate(), access = scope()
    await owner.holdPack(gate)
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: access)
    let sending = Task { await queue.retry() }
    await gate.entered(); await owner.revoke(access.revision); await gate.release(); await sending.value
    #expect(await owner.published.isEmpty)
    #expect(await owner.unscopedReads == 0)
    await queue.stop(); await timer.release()
  }

  @Test func stopDrainsOnlyItsPendingCaptureAndCannotPublishAfterward() async throws {
    let owner = QueueOwner(try [entry()]), timer = Gate(), queue = batch(owner, timer: timer), gate = Gate()
    await owner.holdCapture(gate)
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope())
    let sending = Task { await queue.retry() }
    await gate.entered()
    let probe = FactoryProbe()
    let stopping = Task { await queue.stop(); await probe.called() }
    for _ in 0..<10_000 {
      if await queue.state == .stopped { break }
      await Task.yield()
    }
    #expect(await queue.state == .stopped)
    #expect(await probe.calls == 0)
    await gate.release(); await sending.value; await stopping.value; await timer.release()
    #expect(await probe.calls == 1)
    #expect(await owner.published.isEmpty)
    await refuses { try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope()) }
    #expect(owner.account.isActive && owner.attachment.isActive)
    let replacementTimer = Gate(), replacement = batch(owner, timer: replacementTimer)
    await owner.holdCapture(nil)
    try await replacement.changed(.init(projectId: nil, kind: "chats"), scope: scope())
    await replacement.retry()
    #expect(await owner.published.count == 1)
    await queue.stop()
    #expect(await replacement.state == .idle)
    await replacement.stop(); await replacementTimer.release()
  }

  @Test func trueZeroInventoryDiffersFromFailedIncompleteCapture() async throws {
    let owner = QueueOwner([]), timer = Gate(), queue = batch(owner, timer: timer)
    await owner.fail(["chats"])
    try await queue.changed(.init(projectId: nil, kind: "chats"), scope: scope())
    await queue.retry()
    #expect(await queue.state == .failed(["chats"]))
    #expect(await owner.published.isEmpty)
    await owner.fail([]); await queue.retry()
    #expect(await queue.state == .idle)
    #expect(await owner.published.isEmpty)
    #expect(await owner.captures.count == 2)
    await queue.stop(); await timer.release()
  }

  @Test func legacyCallbackAPIStillWorksWithoutAnyScopedSupplier() async throws {
    let row = try entry(), owner = QueueOwner([row]), timer = Gate(), queue = batch(owner, timer: timer, scoped: false)
    await queue.changed(.init(projectId: nil, kind: "chats")); await queue.retry()
    let posts = await owner.published
    #expect(posts.count == 1 && posts.first?.0 == nil)
    #expect(posts.first?.1 == [row])
    #expect(await owner.unscopedReads == 1)
    await queue.stop(); await timer.release()
  }

  private struct Auth: CloudAuthenticationPort {
    let subject: String
    let device: String
    func credentials() async throws -> CloudAuthSession {
      .init(accessToken: "synthetic-access", refreshToken: "synthetic-refresh", expiresAt: Int64.max,
        user: .init(id: subject, displayName: "Scratch"), capabilities: .init(features: [], storageEntitled: true))
    }
    func deviceRegistration() async throws -> CloudDeviceRegistration {
      let bytes = P256.Signing.PrivateKey().publicKey.x963Representation
      let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: CloudSecretsCrypto.encode(Data(bytes[1..<33])),
        y: CloudSecretsCrypto.encode(Data(bytes[33..<65])))
      return .init(deviceId: device, label: "Scratch Mac", platform: .macos, appVersion: "test", signPublicJwk: key, wrapPublicJwk: key)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
      .init(deviceId: device, time: timestamp, requestId: requestId,
        signature: CloudSecretsCrypto.encode(Data(repeating: 1, count: 64)))
    }
  }
  private actor HTTP: ArrivalHTTPPort {
    let mode: String
    var requests = 0
    init(_ mode: String) { self.mode = mode }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      requests += 1
      if mode == "legacy" { return .init(status: 404, body: Data()) }
      let id = try #require(request.value(forHTTPHeaderField: "x-td-request"))
      let capabilities = try ArrivalCapabilities(requestId: id, protocolName: "td-arrival-2",
        enabled: true, storageEntitled: mode != "free", formats: ["td-bundle-2", "td-index-2"],
        maxPartBytes: .init(1024), maxParts: 100, transfersPerDevice: 2, transfersPerAccount: 4,
        openUploadsPerDevice: 2, controlBodyBytes: 4096, storageLimitBytes: .init(10_000), storedBytes: .zero,
        reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      return .init(status: 200, body: try CloudArrivalWire.encode(capabilities))
    }
  }
  private actor FactoryProbe {
    var calls = 0
    func called() { calls += 1 }
  }
  private func transport(_ mode: String, http: HTTP) throws -> CloudArrivalTransport {
    try .init(endpoint: .init(base: #require(URL(string: "https://g51.test/v1")), environment: .test, objectHosts: ["g51.test"]),
      subject: .init(issuer: "https://g51.test/auth/v1", sub: subject), auth: Auth(subject: subject, device: device),
      http: http, switches: .init(arrivalV2: mode != "off"), clock: { 1000 })
  }

  @Test(arguments: ["off", "legacy", "free"])
  func negotiationDoesNotActivateStagingForOffLegacyOrFree(mode: String) async throws {
    let scratch = try Scratch(), root = scratch.directory.appendingPathComponent("stage"), http = HTTP(mode)
    let probe = FactoryProbe(), unlock = Unlock(), sub = subject
    let composition = BackendArrivalComposition(transport: try transport(mode, http: http), current: { true }, makeEngine: { _, _ in
      await probe.called()
      _ = try ArrivalPinnedRangeStage(directory: root, subject: sub, unlock: unlock, lifetime: .init())
      throw ArrivalFailure.unavailable
    })
    #expect(try await composition.discover() == .legacy)
    #expect(await probe.calls == 0)
    #expect(await unlock.calls.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.path))
    #expect(await http.requests == (mode == "off" ? 0 : 1))
    await composition.stop()
  }

  @Test func availableNegotiationWithAbsentEngineOwnerRemainsUnavailableToWaiters() async throws {
    let http = HTTP("enabled"), composition = BackendArrivalComposition(transport: try transport("enabled", http: http), current: { true })
    _ = try await composition.discover()
    await refuses { _ = try await composition.waitForEngine() }
    #expect(await composition.engine == nil)
    await composition.stop()
  }

  @Test func enabledFactoryCanReachActualScratchStageWithoutBeingAPlacementReceipt() async throws {
    let scratch = try Scratch(), http = HTTP("enabled"), unlock = Unlock(), probe = FactoryProbe(), sub = subject
    let bytes = Data("owned raw input".utf8), value = original(bytes)
    let composition = BackendArrivalComposition(transport: try transport("enabled", http: http), current: { true }, makeEngine: { _, _ in
      await probe.called()
      let stage = try ArrivalPinnedRangeStage(directory: scratch.directory, subject: sub, unlock: unlock, lifetime: .init())
      let id = try await stage.begin(value)
      try await stage.accept(stageId: id, offset: 0, bytes: bytes)
      #expect(try await stage.finish(stageId: id) == value)
      await stage.drain()
      // No engine/owner commit was supplied in this probe. Negotiation must not turn
      // successful staging into successful placement or manufacture a ready engine.
      throw ArrivalFailure.unavailable
    })
    await refuses { _ = try await composition.discover() }
    #expect(await probe.calls == 1)
    #expect(await composition.state == .unavailable)
    let reopened = try stage(scratch), id = try await reopened.begin(value)
    #expect(try await reopened.read(stageId: id, offset: 0, maximumBytes: 100) == bytes)
    await reopened.drain(); await composition.stop()
  }

  @Test func anUnboundOrMalformedPublicationReceiptCannotReleaseVerifiedStageBytes() async throws {
    let scratch = try Scratch(), owner = try stage(scratch), bytes = Data("kept until actual owner acceptance".utf8)
    let value = original(bytes), id = try await owner.begin(value)
    try await owner.accept(stageId: id, offset: 0, bytes: bytes)
    #expect(try await owner.finish(stageId: id) == value)
    let row = try entry(), actor = CloudDeleteActor(by: .ai, mac: device, macName: "Scratch Mac",
      session: "Scratch session", at: 51, group: "50000000-0000-4000-8000-000000000051")
    let publication = try BackendArrivalW8Delete.publication([row], scope: .everywhere, actor: actor)
    let pending = BackendArrivalW8Delete.PendingPublication(entries: publication.entries, intent: publication.intent)
    try pending.validate()
    let inventory = ArrivalInventory(complete: true, items: .zero, bytes: .zero,
      root: CloudSecretsCrypto.hash(Data()), kinds: [])
    let unbound = try ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: .init(1),
      parentGeneration: .zero, descriptorHash: CloudSecretsCrypto.hash(Data()), inventory: inventory,
      sequence: .init(1), committedAt: 99)
    await refuses { try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: unbound) }
    let malformed = ArrivalIndexPublished(requestId: unbound.requestId, generation: .zero, parentGeneration: .zero,
      descriptorHash: unbound.descriptorHash, inventory: inventory, sequence: .zero, committedAt: 99)
    await refuses { _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: malformed) }
    #expect(try await owner.read(stageId: id, offset: 0, maximumBytes: 100) == bytes)
    await owner.drain()
  }

  @Test func noAIBinRouteCanReachTheManualOwnerOrHistory() async throws {
    let probe = FactoryProbe()
    let ports = BackendArrivalW8Delete.Ports(check: { await probe.called() }, syncEnabled: { _ in true },
      mark: { _, _ in await probe.called(); throw ArrivalFailure.unavailable },
      target: { _ in await probe.called(); throw ArrivalFailure.unavailable },
      owners: { await probe.called(); throw ArrivalFailure.unavailable },
      manuals: { await probe.called(); throw ArrivalFailure.unavailable },
      history: { _, _ in await probe.called(); throw ArrivalFailure.unavailable },
      publish: { _, _ in await probe.called(); throw ArrivalFailure.unavailable }, sourceChanged: { _ in await probe.called() }, macName: { $0 })
    let coordinator = BackendArrivalW8Delete(subject: subject, deviceId: device, lifetime: .init(), ports: ports)
    await refuses { _ = try await coordinator.contents(allowBin: false) }
    await refuses { _ = try await coordinator.open("unknown", version: nil, allowBin: false) }
    await refuses { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await refuses { _ = try await coordinator.putBack("unknown", projectId: nil, allowBin: false) }
    #expect(await probe.calls == 0)
    await coordinator.stop()
  }
}
