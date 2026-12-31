import Foundation
import XCTest
import Darwin
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Written for the joined proof. Only synthetic owner receipts, scratch files and inert managers.
final class ArrivalG15Tests: XCTestCase, @unchecked Sendable {
  func testRepeatedVerifiedSnapshotDestinationHasOneReceiptAfterReconstruction() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let code = try scratch.code(), lifetime = CloudArrivalWriteLifetime()
    let binding = scratch.binding(code: code, lifetime: lifetime)
    let first = BackendArrivalSiblingOffers.Owner(binding: binding)
    try scratch.withRestore(lifetime) { try first.offer(scratch.result(), lifetime: lifetime) }
    first.stop()
    let before = try scratch.receiptBytes()
    let restartedCode = BackendCodeBackupLedger(file: scratch.codeFile)
    let restarted = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: restartedCode, lifetime: lifetime))
    try scratch.withRestore(lifetime) { try restarted.offer(scratch.result(), lifetime: lifetime) }
    let read = try XCTUnwrap(restarted.read(snapshot: G15Scratch.snapshot, destination: scratch.destination, lifetime: lifetime))
    XCTAssertEqual(read.snapshotId, G15Scratch.snapshot)
    XCTAssertEqual(try scratch.receiptBytes(), before)
    XCTAssertEqual(try scratch.receiptFiles().count, 1)
  }

  func testOfferRetainsNamesTypesOrderAndServiceReferencesWithoutStartingATurn() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in XCTFail("An offer must emit no process event") })
    let lifetime = CloudArrivalWriteLifetime(), code = try scratch.code()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: code, lifetime: lifetime))
    let first = try scratch.meta(id: "process-chat", tab: "stable-chat", name: "Retained failed work", chat: true)
    let second = try scratch.meta(id: "process-terminal", tab: "stable-terminal", name: "Original terminal", chat: false)
    let stateFile = scratch.root.appendingPathComponent("state.json")
    let state = try NativeStateStore(file: stateFile, ownership: .exclusive)
    let saved = try [first, second].map { try NativeRPCValue.parseJSON(JSONEncoder().encode($0)) }
    try await state.setOpenSessions(saved)
    let before = try BackendArrivalB6SessionRows.project(saved: saved, live: [], archived: [first, second], cloud: [], names: [:],
      serviceAliases: ["actual-service-ref": "stable-chat"])
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    await state.close()
    let restarted = try NativeStateStore(file: stateFile, ownership: .readOnly)
    let afterSaved = await restarted.getOpenSessions()
    let after = try BackendArrivalB6SessionRows.project(saved: afterSaved, live: [], archived: [first, second], cloud: [], names: [:],
      serviceAliases: ["actual-service-ref": "stable-chat"])
    XCTAssertEqual(after, before)
    XCTAssertEqual(after.rows.map(\.name), ["Retained failed work", "Original terminal"])
    XCTAssertEqual(after.rows.map(\.type), [.chat, .terminal])
    XCTAssertEqual(after.serviceAliases["actual-service-ref"], "stable-chat")
    let receipt = try scratch.receiptBytes()
    XCTAssertFalse(try NativeRPCValue.parseJSON(receipt).has("sessions"))
    XCTAssertTrue(manager.list().isEmpty)
  }

  func testRetryPreservesTheExistingReceiptBytes() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    let first = try scratch.receiptBytes()
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    XCTAssertEqual(try scratch.receiptBytes(), first)
  }

  func testDifferentVerifiedDestinationsGetIndependentIdempotenceKeys() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let other = try scratch.folder("other-destination"), lifetime = CloudArrivalWriteLifetime()
    let code = try scratch.code(destinations: [scratch.destination, other])
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: code, lifetime: lifetime))
    let result = scratch.result(destinations: [scratch.destination, other])
    try scratch.withRestore(lifetime) { try owner.offer(result, lifetime: lifetime) }
    try scratch.withRestore(lifetime) { try owner.offer(result, lifetime: lifetime) }
    XCTAssertNotNil(try owner.read(snapshot: G15Scratch.snapshot, destination: other, lifetime: lifetime))
    XCTAssertEqual(try scratch.receiptFiles().count, 2)
  }

  func testMissingRestoreAuthorityIsUnavailableBeforeAnyWrite() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    XCTAssertThrowsError(try CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try owner.offer(scratch.result(), lifetime: lifetime)
    })
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  func testWrongAccountLifetimeCannotReadOrCommitTheBoundOwner() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), foreign = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    XCTAssertThrowsError(try scratch.withRestore(foreign) { try owner.offer(scratch.result(), lifetime: foreign) })
    XCTAssertThrowsError(try owner.read(snapshot: G15Scratch.snapshot, destination: scratch.destination, lifetime: foreign))
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  func testWrongOriginalSnapshotRefusesRatherThanReturningAnEmptySuccess() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    XCTAssertThrowsError(try scratch.withRestore(lifetime) {
      try owner.offer(scratch.result(snapshot: "another-original"), lifetime: lifetime)
    })
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  func testPathEqualityWithoutAnOriginalCodeReceiptCannotVerify() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let code = BackendCodeBackupLedger(file: scratch.codeFile)
    XCTAssertThrowsError(try BackendArrivalSiblingOffers.verify(scratch.result(), destination: scratch.destination, code: code))
  }

  func testChangedDestinationNodeRejectsAReplacedDirectory() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let code = try scratch.code()
    try FileManager.default.moveItem(at: scratch.destination, to: scratch.root.appendingPathComponent("retained-original-directory"))
    try FileManager.default.createDirectory(at: scratch.destination, withIntermediateDirectories: false)
    XCTAssertThrowsError(try BackendArrivalSiblingOffers.verify(scratch.result(), destination: scratch.destination, code: code))
  }

  func testAccountRevokedInsideActualFinalCommitLeavesNoOffer() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let calls = G15Counter()
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      calls.increment()
      if calls.value == 3 { lifetime.invalidate() }
      try lifetime.withMutation(write)
    })
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: authority) {
      try owner.offer(scratch.result(), lifetime: lifetime)
    })
    XCTAssertTrue(try scratch.receiptFiles().isEmpty)
  }

  func testAttachmentRevokedInsideActualFinalCommitLeavesNoOffer() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let calls = G15Counter()
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      calls.increment()
      if calls.value == 3 { owner.stop() }
      try lifetime.withMutation(write)
    })
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: authority) {
      try owner.offer(scratch.result(), lifetime: lifetime)
    })
    XCTAssertTrue(try scratch.receiptFiles().isEmpty)
  }

  func testActualW4AttachmentRevocationIsCheckedInsideTheReceiptCommit() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), calls = G15Counter()
    let binding = scratch.binding(code: try scratch.code(), lifetime: lifetime)
    let owner = BackendArrivalSiblingOffers.Owner(binding: binding)
    let restore = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      calls.increment()
      if calls.value == 3 { binding.authority.stop() }
      try lifetime.withMutation(write)
    })
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: restore) { try owner.offer(scratch.result(), lifetime: lifetime) })
    XCTAssertTrue(try scratch.receiptFiles().isEmpty)
  }

  func testOldOwnerStopDoesNotDetachNewOwnerOrDrainUnrelatedSessions() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), code = try scratch.code()
    let old = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: code, lifetime: lifetime))
    let new = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: code, lifetime: lifetime))
    old.stop(); old.stop()
    try scratch.withRestore(lifetime) { try new.offer(scratch.result(), lifetime: lifetime) }
    XCTAssertNotNil(try new.read(snapshot: G15Scratch.snapshot, destination: scratch.destination, lifetime: lifetime))
    XCTAssertThrowsError(try old.read(snapshot: G15Scratch.snapshot, destination: scratch.destination, lifetime: lifetime))
    XCTAssertTrue(lifetime.isActive)
    // This owner has no subscriptions, receive stages or tasks: its synchronous operation is
    // fully drained when stop returns, and never owns a manager/process stop capability.
  }

  func testRetryStillEntersTheOriginalWriterAuthority() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), count = G15Counter()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      count.increment()
      try lifetime.withMutation(write)
    })
    for _ in 0..<2 {
      try scratch.withRestore(lifetime, authority: authority) { try owner.offer(scratch.result(), lifetime: lifetime) }
    }
    XCTAssertEqual(count.value, 6)
  }

  func testRevokedOriginalCallerIsRefusedBeforeAnyReceiptWrite() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { _ in
      throw NativeRPCError(code: "scope-changed", message: "Synthetic grant was revoked")
    })
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: authority) {
      try owner.offer(scratch.result(), lifetime: lifetime)
    })
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  func testPartialMultiDestinationCommitReplaysOnlyMissingReceipts() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let other = try scratch.folder("other"), lifetime = CloudArrivalWriteLifetime(), calls = G15Counter()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(destinations: [scratch.destination, other]), lifetime: lifetime))
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      calls.increment()
      if calls.value == 5 { throw CloudFailure.unavailable }
      try lifetime.withMutation(write)
    })
    let result = scratch.result(destinations: [scratch.destination, other])
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: authority) { try owner.offer(result, lifetime: lifetime) })
    XCTAssertEqual(try scratch.receiptFiles().count, 1)
    let firstBytes = try scratch.receiptBytes()
    try scratch.withRestore(lifetime) { try owner.offer(result, lifetime: lifetime) }
    XCTAssertEqual(try scratch.receiptFiles().count, 2)
    let kept = try scratch.receiptFiles().map { try Data(contentsOf: $0) }
    XCTAssertTrue(kept.contains(firstBytes))
  }

  func testExactOfferReadCannotReachBinThroughAnInjectedSnapshotPath() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let bin = try scratch.folder("bin"), secret = bin.appendingPathComponent("retained.json")
    let original = Data("synthetic manual-only bytes".utf8)
    try original.write(to: secret)
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    XCTAssertThrowsError(try owner.read(snapshot: "../bin/retained", destination: scratch.destination, lifetime: lifetime))
    XCTAssertEqual(try Data(contentsOf: secret), original)
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  func testAnExistingOSReceiptLeaseRefusesConcurrentMutationWithoutBlocking() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    let before = try scratch.receiptBytes()
    let lockFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: scratch.offers,
      includingPropertiesForKeys: nil).first { $0.pathExtension == "lock" })
    let fd = open(lockFile.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    XCTAssertGreaterThanOrEqual(fd, 0)
    guard fd >= 0 else { return }
    defer { flock(fd, LOCK_UN); close(fd) }
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    XCTAssertThrowsError(try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) })
    XCTAssertEqual(try scratch.receiptBytes(), before)
  }

  func testFailedFinalCommitDrainsItsExactLeaseAndLeavesNoTemporaryStage() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), calls = G15Counter()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let authority = ArrivalGitRestoreAuthority(disposition: { _ in .required }, commit: { write in
      calls.increment()
      if calls.value == 3 { throw CloudFailure.unavailable }
      try lifetime.withMutation(write)
    })
    XCTAssertThrowsError(try scratch.withRestore(lifetime, authority: authority) { try owner.offer(scratch.result(), lifetime: lifetime) })
    let files = try FileManager.default.contentsOfDirectory(at: scratch.offers, includingPropertiesForKeys: nil)
    XCTAssertFalse(files.contains { $0.lastPathComponent.hasPrefix(".offer-") || $0.pathExtension == "json" })
    let lockFile = try XCTUnwrap(files.first { $0.pathExtension == "lock" })
    let fd = open(lockFile.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    XCTAssertGreaterThanOrEqual(fd, 0)
    guard fd >= 0 else { return }
    defer { flock(fd, LOCK_UN); close(fd) }
    XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    // Reopening the OS lease succeeds only if the failed operation released its own descriptor.
  }

  func testCrashBeforeRenameDoesNotBecomeAPublishedOffer() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    _ = try scratch.folder("offers")
    try Data("interrupted stage".utf8).write(to: scratch.offers.appendingPathComponent(".offer-interrupted"))
    let ledger = BackendArrivalSiblingOfferLedger(directory: scratch.offers, subject: G15Scratch.subject)
    XCTAssertNil(try ledger.read(snapshot: G15Scratch.snapshot, destination: scratch.destination))
  }

  func testCorruptCommittedReceiptIsUnavailableAndIsNotOverwritten() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    let file = try XCTUnwrap(scratch.receiptFiles().first)
    let corrupted = Data("broken receipt".utf8)
    try corrupted.write(to: file)
    XCTAssertThrowsError(try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) })
    XCTAssertEqual(try Data(contentsOf: file), corrupted)
  }

  func testSwappedForeignReceiptIsRejectedDuringIndependentReadback() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    let file = try XCTUnwrap(scratch.receiptFiles().first)
    let raw = try NativeRPCValue.parseJSON(Data(contentsOf: file)).setting("subject", .string("foreign-account"))
    try raw.encodedJSON().write(to: file)
    XCTAssertThrowsError(try owner.read(snapshot: G15Scratch.snapshot, destination: scratch.destination, lifetime: lifetime))
  }

  func testOfferDirectorySymlinkCannotWriteOutsideItsOwner() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let outside = try scratch.folder("outside")
    try FileManager.default.createSymbolicLink(at: scratch.offers, withDestinationURL: outside)
    let lifetime = CloudArrivalWriteLifetime()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    XCTAssertThrowsError(try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) })
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  @MainActor
  func testMixedAliasesRetainProcessFieldsAndAuthoritativeOrder() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let chat = try scratch.meta(id: "process-chat", tab: "stable-chat", name: "Old name", chat: true)
    let terminal = try scratch.meta(id: "process-terminal", tab: "stable-terminal", name: "Old terminal", chat: false)
    let input = try [terminal, chat].map { try NativeRPCValue.parseJSON(JSONEncoder().encode($0)) }
    let projected = try NativeArrivalW4AIRows.rpc(input, cut: scratch.cut())
    XCTAssertEqual(projected.map { $0["id"].string }, ["process-chat", "process-terminal"])
    XCTAssertEqual(projected.map { $0["name"].string }, ["Retained failed work", "Original terminal"])
    XCTAssertEqual(projected.first?["cwd"].string, scratch.root.path)
    XCTAssertEqual(projected.first?["exitCode"].number, 1)
  }

  @MainActor
  func testStaleServiceAliasRejectsInputWithoutDiscardingFailedCoverage() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let bad = try scratch.service(ref: "actual-service-ref", id: "stale-tab", kind: "chat", name: "Retained failed work")
    XCTAssertThrowsError(try NativeArrivalW4AIRows.cloud([bad], cut: scratch.cut(), othersOnly: false))
    let good = try scratch.service(ref: "actual-service-ref", id: "stable-chat", kind: "chat", name: "Old name")
    let rows = try NativeArrivalW4AIRows.cloud([good], cut: scratch.cut(), othersOnly: true)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.ref, "actual-service-ref")
    XCTAssertEqual(rows.first?.status, "failed")
    XCTAssertEqual(rows.first?.machineName, "Synthetic source")
    XCTAssertEqual(rows.first?.name, "Retained failed work")
  }

  @MainActor
  func testConflictingProcessAliasesRefuseInsteadOfProducingDuplicateRows() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let cut = try scratch.cut()
    let first: NativeRPCValue = .object([.init("id", .string("process-chat"))])
    let second: NativeRPCValue = .object([.init("id", .string("stable-chat"))])
    XCTAssertThrowsError(try NativeArrivalW4AIRows.rpc([first, second], cut: cut))
  }

  @MainActor
  func testProductionRPCDoesNotInventLiveProcessesForRetainedOnlyRows() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let cut = try scratch.cut()
    XCTAssertTrue(try NativeArrivalW4AIRows.rpc([], cut: cut).isEmpty)
    let accountRows = try NativeArrivalW4AIRows.cloud([], cut: cut, othersOnly: false)
    XCTAssertEqual(accountRows.map(\.name), cut.rows.map(\.name))
    XCTAssertTrue(accountRows.allSatisfy { $0.machineOn == false })
  }

  @MainActor
  func testServiceCutDistinguishesTrueZeroFromIncompleteAndConflictingMetadata() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    XCTAssertTrue(try NativeCloudChats.arrivalSessionCut(open: [], earlier: []).rows.isEmpty)
    let first = try scratch.service(ref: "ref-one", id: "stable-chat", kind: "chat", name: "Original name")
    let conflict = try scratch.service(ref: "ref-two", id: "stable-chat", kind: "terminal", name: "Changed type")
    XCTAssertThrowsError(try NativeCloudChats.arrivalSessionCut(open: [first], earlier: [conflict]))
    let missing = try scratch.service(ref: "ref-missing", id: nil, kind: "chat", name: "No identity")
    XCTAssertThrowsError(try NativeCloudChats.arrivalSessionCut(open: [missing], earlier: []))
  }

  func testSavedLedgerOrderIncludesFailedArchivedAndAgentStartedSessions() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let archived = try scratch.meta(id: "process-chat", tab: "stable-chat", name: "Archived", chat: true)
    let live = try scratch.meta(id: "process-terminal", tab: "stable-terminal", name: "Live", chat: false)
    let saved: [NativeRPCValue] = [
      .object([.init("tabKey", .string("stable-chat")), .init("title", .string("Failed saved")), .init("chat", .bool(true))]),
      .object([.init("tabKey", .string("stable-terminal")), .init("title", .string("Live saved"))])
    ]
    let cut = try BackendArrivalB6SessionRows.project(saved: saved, live: [live], archived: [archived], cloud: [], names: [:])
    XCTAssertEqual(cut.rows.map(\.id), ["stable-chat", "stable-terminal"])
    XCTAssertEqual(cut.rows.map(\.name), ["Failed saved", "Live saved"])
    XCTAssertEqual(cut.rows.first?.type, .chat)
    XCTAssertEqual(cut.aliases["process-chat"], "stable-chat")
  }

  func testLiveAliasCollisionCannotHideASecondRunningSession() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let first = try scratch.meta(id: "process-a", tab: "one-tab", name: "A", chat: true)
    let second = try scratch.meta(id: "process-b", tab: "one-tab", name: "B", chat: true)
    XCTAssertThrowsError(try BackendArrivalB6SessionRows.project(saved: [], live: [first, second], archived: [], cloud: [], names: [:]))
  }

  func testLargeJobMetadataBeyondManifestLimitUsesBoundedReadsAndKeepsFullSession() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let large = String(repeating: "r", count: CloudArrivalWire.maximumManifestBytes + 4097)
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Full original name", chat: true)
    let bytes = try scratch.job(session: session, extra: .string(large))
    let reads = G15Counter()
    let decoded = try BackendArrivalJobMetadata.read(length: Int64(bytes.count)) { offset, count in
      XCTAssertLessThanOrEqual(count, BackendArrivalChatPaths.bufferBytes)
      reads.increment()
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
    }
    XCTAssertEqual(decoded.session, session)
    XCTAssertEqual(decoded.key, "job-key")
    XCTAssertGreaterThan(reads.value, 1)
  }

  func testLargeJobMetadataRunsThroughTheActualArchivedSessionOwner() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let root = try scratch.folder("session-chats"), folder = try scratch.folder("session-chats/job-key")
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Retained failed job", chat: true)
    let bytes = try scratch.job(session: session, extra: .string(String(repeating: "x", count: CloudArrivalWire.maximumManifestBytes + 1)))
    try bytes.write(to: folder.appendingPathComponent("job.json"))
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in XCTFail("Metadata must not start a turn") })
    let owner = BackendSessionChats(manager: manager, directory: root, publish: { _, _ in XCTFail("Metadata is inert") })
    let rows = try await owner.arrivalArchivedSessions()
    XCTAssertEqual(rows, [session])
    XCTAssertTrue(manager.list().isEmpty)
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("job.json")), bytes)
  }

  func testMetadataTokensSplitAtEveryByteBoundary() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Unicode ❯ 😀", chat: true)
    let bytes = try scratch.job(session: session, extra: .object([.init("nested", .array([.bool(true), .null, .number(-1.25e6)]))]))
    // Three expanded cases: single-byte, small prime, and native input blocks.
    for stride in [1, 7, BackendArrivalChatPaths.bufferBytes] {
      let row = try BackendArrivalJobMetadata.read(length: Int64(bytes.count)) { offset, count in
        bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + min(count, stride)))
      }
      XCTAssertEqual(row.session, session)
    }
  }

  func testEscapedRootFieldNamesAndSurrogatePairsDecodeAcrossBoundaries() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true)
    let encoded = String(decoding: try scratch.job(session: session, extra: .string("😀")), as: UTF8.self)
    let bytes = Data(encoded.replacingOccurrences(of: "\"key\"", with: "\"k\\u0065y\"")
      .replacingOccurrences(of: "😀", with: "\\uD83D\\uDE00").utf8)
    let row = try BackendArrivalJobMetadata.read(length: Int64(bytes.count)) { offset, _ in bytes.subdata(in: Int(offset)..<Int(offset) + 1) }
    XCTAssertEqual(row.session, session)
  }

  func testMalformedMetadataIsNeverACompleteEmptyArchive() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true)
    let valid = String(decoding: try scratch.job(session: session, extra: .null), as: UTF8.self)
    // Ten expanded cases. Every case has valid required fields; only the skipped value is bad.
    let examples = ["[1,]", "{\"x\":true,}", "01", "1e+", "\"\\uD800\"", "\"\\uDC00\"", "tru",
      "\"line\nraw\"", "[null false]", "{\"noColon\" true}"]
    for text in examples {
      let frozen = Data((String(valid.dropLast()) + ",\"future\":" + text + "}").utf8)
      XCTAssertThrowsError(try BackendArrivalJobMetadata.read(length: Int64(frozen.count)) { offset, count in
        frozen.subdata(in: Int(offset)..<min(frozen.count, Int(offset) + count))
      })
    }
  }

  func testDuplicateSelectedMetadataFieldsRefuseAnAmbiguousOwnerCut() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true)
    let valid = String(decoding: try scratch.job(session: session, extra: .null), as: UTF8.self)
    // Two expanded cases; escaped spelling still counts as a duplicate selected property.
    for extra in [",\"k\\u0065y\":\"other\"", ",\"session\":" + String(decoding: try JSONEncoder().encode(session), as: UTF8.self)] {
      let bytes = Data((String(valid.dropLast()) + extra + "}").utf8)
      XCTAssertThrowsError(try BackendArrivalJobMetadata.read(length: Int64(bytes.count)) { offset, count in
        bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
      })
    }
  }

  func testDeepSkippedMetadataUsesHeapGrammarStateWithoutAHistorySizeCap() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let expected = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true)
    let valid = String(decoding: try scratch.job(session: expected, extra: .null), as: UTF8.self)
    let nested = String(repeating: "[", count: 1024) + "null" + String(repeating: "]", count: 1024)
    let bytes = Data((String(valid.dropLast()) + ",\"future\":" + nested + "}").utf8)
    let decoded = try BackendArrivalJobMetadata.read(length: Int64(bytes.count)) { offset, count in
      bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
    }
    XCTAssertEqual(decoded.session, expected)
  }

  func testTruncatedIncrementalReaderRefusesWithoutReturningPartialMetadata() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let bytes = try scratch.job(session: scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true), extra: .null)
    XCTAssertThrowsError(try BackendArrivalJobMetadata.read(length: Int64(bytes.count + 1)) { offset, count in
      if offset >= bytes.count { return Data() }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
    })
  }

  func testMalformedSkippedUTF8RefusesEvenWhenSelectedFieldsAreValid() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let session = try scratch.meta(id: "archive-job", tab: "archive-tab", name: "Original", chat: true)
    let valid = try scratch.job(session: session, extra: .null)
    var bytes = Data(valid.dropLast())
    bytes.append(Data(",\"extra\":\"".utf8))
    bytes.append(contentsOf: [0xED, 0xA0, 0x80])
    bytes.append(Data("\"}".utf8))
    let frozen = bytes
    XCTAssertThrowsError(try BackendArrivalJobMetadata.read(length: Int64(frozen.count)) { offset, count in
      frozen.subdata(in: Int(offset)..<min(frozen.count, Int(offset) + count))
    })
  }

  func testNeverCreatedArchiveIsTrueZeroButANonDirectoryRootIsUnavailable() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
    // A freshly signed-in Mac has not created its lazy chat folder yet: that is a real zero.
    let missing = BackendSessionChats(manager: manager, directory: scratch.root.appendingPathComponent("missing"), publish: { _, _ in })
    let none = try await missing.arrivalArchivedSessions()
    XCTAssertTrue(none.isEmpty)
    let file = scratch.root.appendingPathComponent("not-a-folder")
    try Data("x".utf8).write(to: file)
    let wrong = BackendSessionChats(manager: manager, directory: file, publish: { _, _ in })
    do { _ = try await wrong.arrivalArchivedSessions(); XCTFail("A file root is failed coverage, not zero") } catch {}
    let empty = BackendSessionChats(manager: manager, directory: try scratch.folder("empty"), publish: { _, _ in })
    let rows = try await empty.arrivalArchivedSessions()
    XCTAssertTrue(rows.isEmpty)
  }

  func testSymlinkArchiveRootCannotManufactureZeroCoverage() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let empty = try scratch.folder("empty"), link = scratch.root.appendingPathComponent("linked-archive")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: empty)
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
    let owner = BackendSessionChats(manager: manager, directory: link, publish: { _, _ in })
    do { _ = try await owner.arrivalArchivedSessions(); XCTFail("A linked root is unavailable") } catch {}
  }

  func testBrokenJobSymlinkIsUnavailableRatherThanAnEmptyInventory() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let root = try scratch.folder("session-chats"), folder = try scratch.folder("session-chats/job-key")
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("job.json"),
      withDestinationURL: scratch.root.appendingPathComponent("missing-original"))
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
    let owner = BackendSessionChats(manager: manager, directory: root, publish: { _, _ in })
    do { _ = try await owner.arrivalArchivedSessions(); XCTFail("A broken link is failed coverage") } catch {}
  }

  func testCancelledTaskCannotCrossIntoTheFinalOfferWriter() async throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(), latch = G15Latch()
    let owner = BackendArrivalSiblingOffers.Owner(binding: scratch.binding(code: try scratch.code(), lifetime: lifetime))
    let task = Task {
      await latch.pause()
      try scratch.withRestore(lifetime) { try owner.offer(scratch.result(), lifetime: lifetime) }
    }
    await latch.started()
    task.cancel()
    await latch.release()
    do { try await task.value; XCTFail("A cancelled task must not retain an offer") } catch is CancellationError {} catch { XCTFail("Unexpected cancellation error") }
    XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.offers.path))
  }

  @MainActor
  func testPresentationUsesAliasesAndOldDetachCannotClearANewerCut() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let old = NativeArrivalW4AIPresentation(report: { _ in XCTFail("Old attachment must be inert") })
    let new = NativeArrivalW4AIPresentation(report: { _ in XCTFail("Valid projection must not report failure") })
    old.attach(); new.attach()
    defer { new.detach() }
    let cut = try scratch.cut(), lifetime = CloudArrivalWriteLifetime()
    new.update(scratch.snapshot(rows: cut.rows), lifetime: lifetime, cut: cut)
    old.projectionFailed(); old.detach()
    let input = try scratch.service(ref: "actual-service-ref", id: "stable-chat", kind: "chat", name: "Old name")
    let projected = NativeArrivalWavePresentation.shared.accountSessionRows([input], true)
    XCTAssertEqual(projected.first?.name, "Retained failed work")
    XCTAssertEqual(projected.first?.ref, input.ref)
    XCTAssertNil(new.problem)
  }

  @MainActor
  func testRevokedPresentationDoesNotProjectAFormerAccountsRows() throws {
    let scratch = try G15Scratch()
    defer { scratch.remove() }
    let presentation = NativeArrivalW4AIPresentation(report: { _ in XCTFail("Revocation is inert") })
    presentation.attach()
    defer { presentation.detach() }
    let cut = try scratch.cut(), lifetime = CloudArrivalWriteLifetime()
    presentation.update(scratch.snapshot(rows: cut.rows), lifetime: lifetime, cut: cut)
    lifetime.invalidate()
    let input = try scratch.service(ref: "actual-service-ref", id: "stable-chat", kind: "chat", name: "Original input")
    XCTAssertEqual(NativeArrivalWavePresentation.shared.accountSessionRows([input], true), [input])
  }

  @MainActor
  func testOffLegacyFreeAndAbsentOwnersRemainInert() async throws {
    // Four expanded admission cases. No factory/source/key/provider supplier may be touched.
    for (enabled, entitled, hasOwners) in [(false, true, true), (false, false, true), (true, false, true), (true, true, false)] {
      let calls = G15Counter()
      let attachment = try await NativeArrivalW4AI.admitted(enabled: enabled, entitled: entitled, hasOwners: hasOwners) {
        calls.increment()
        return .init(id: "unexpected")
      }
      XCTAssertEqual(attachment.id, "w4")
      XCTAssertEqual(calls.value, 0)
    }
  }

  @MainActor
  func testActiveAdmissionReachesItsOwnerExactlyOnce() async throws {
    let calls = G15Counter()
    let attachment = try await NativeArrivalW4AI.admitted(enabled: true, entitled: true, hasOwners: true) {
      calls.increment()
      return .init(id: "real-injected-owner")
    }
    XCTAssertEqual(attachment.id, "real-injected-owner")
    XCTAssertEqual(calls.value, 1)
  }
}

private actor G15Latch {
  private var began = false
  private var waiting: CheckedContinuation<Void, Never>?
  private var observer: CheckedContinuation<Void, Never>?
  func pause() async {
    began = true
    observer?.resume(); observer = nil
    await withCheckedContinuation { waiting = $0 }
  }
  func started() async {
    if began { return }
    await withCheckedContinuation { observer = $0 }
  }
  func release() { waiting?.resume(); waiting = nil }
}

private final class G15Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = 0
  var value: Int { lock.withLock { stored } }
  func increment() { lock.withLock { stored += 1 } }
}

private struct G15Scratch: Sendable {
  static let subject = "synthetic-g15-account"
  static let snapshot = "original-snapshot"
  static let repository = "original-repository"
  let root: URL
  var destination: URL { root.appendingPathComponent("destination") }
  var offers: URL { root.appendingPathComponent("offers") }
  var codeFile: URL { root.appendingPathComponent("code-ledger.json") }
  init() throws {
    // The owner takes a folder only under its standard name, and macOS calls "/var/..." the standard name of "/private/var/...".
    root = FileManager.default.temporaryDirectory.standardizedFileURL
      .appendingPathComponent("arrival-g15-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("destination"), withIntermediateDirectories: true)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  @discardableResult func folder(_ path: String) throws -> URL {
    let url = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  func cut() throws -> BackendArrivalB6SessionRows.Cut {
    try BackendArrivalB6SessionRows.Cut(rows: [
      .init(id: "stable-chat", name: "Retained failed work", type: .chat, provider: .claude, providerConversationId: "original-conversation"),
      .init(id: "stable-terminal", name: "Original terminal", type: .terminal, provider: .codex)
    ], aliases: ["process-chat": "stable-chat", "process-terminal": "stable-terminal"],
      serviceAliases: ["actual-service-ref": "stable-chat"]).validated()
  }
  func result(snapshot: String = G15Scratch.snapshot, destinations: [URL]? = nil) -> ArrivalGitRestoreResult {
    .init(snapshotId: snapshot, destinations: destinations ?? [destination], conflicts: [], inertLinks: [],
      usedSibling: true, retainedFiles: [], workingConflicts: [])
  }
  func code(destinations: [URL]? = nil) throws -> BackendCodeBackupLedger {
    let ledger = BackendCodeBackupLedger(file: codeFile)
    for (index, destination) in (destinations ?? [self.destination]).enumerated() {
      let identity = "original-tree-" + String(index)
      let alias = try BackendCodeBackupLedger.ArrivalAlias(kind: .worktree,
        path: PortablePath(anchor: .project, projectId: "project", rootId: "root", segments: [identity]),
        node: BackendArrivalB2CodeOwners.directoryIdentity(destination))
      try ledger.arrivalImport(.init(repositoryId: Self.repository, identity: identity,
        revision: Self.snapshot, parents: ["original-parent"], aliases: [alias]))
    }
    return ledger
  }
  func binding(code: BackendCodeBackupLedger, lifetime: CloudArrivalWriteLifetime) -> BackendArrivalSiblingOffers.Binding {
    .init(id: UUID(), subject: Self.subject, directory: offers, lifetime: lifetime, code: code,
      authority: .init(subject: Self.subject, deviceId: "15000000-0000-4000-8000-000000000015", lifetime: lifetime, check: {}))
  }
  func withRestore<T>(_ lifetime: CloudArrivalWriteLifetime, authority: ArrivalGitRestoreAuthority? = nil,
    _ operation: () throws -> T) rethrows -> T {
    let reserved = authority ?? ArrivalGitRestoreAuthority(disposition: { _ in .required },
      commit: { write in try lifetime.withMutation(write) })
    return try ArrivalGitRestoreAuthority.$current.withValue(reserved) {
      try CloudArrivalWriteLifetime.$current.withValue(lifetime, operation: operation)
    }
  }
  func receiptFiles() throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: offers, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
  }
  func receiptBytes() throws -> Data { try Data(contentsOf: XCTUnwrap(receiptFiles().first)) }
  func meta(id: String, tab: String, name: String, chat: Bool) throws -> BackendSessionMeta {
    let raw: NativeRPCValue = .object([
      .init("id", .string(id)), .init("cwd", .string(root.path)), .init("title", .string(name)),
      .init("provider", .string("claude")), .init("createdAt", .number(10)), .init("resumed", .bool(true)),
      .init("tabKey", .string(tab)), .init("chat", .bool(chat)), .init("exitCode", .number(1)), .init("origin", .string("app"))
    ])
    return try JSONDecoder().decode(BackendSessionMeta.self, from: raw.encodedJSON())
  }
  func service(ref: String, id: String?, kind: String, name: String) throws -> BackendCloudSessionsRead.Row {
    let raw: NativeRPCValue = .object([
      .init("ref", .string(ref)), .init("sessionId", id.map(NativeRPCValue.string) ?? .null), .init("name", .string(name)),
      .init("kind", .string(kind)), .init("status", .string("failed")), .init("machine", .string("synthetic-device")),
      .init("machineName", .string("Synthetic source")), .init("machineOn", .bool(false))
    ])
    return try JSONDecoder().decode(BackendCloudSessionsRead.Row.self, from: raw.encodedJSON())
  }
  func snapshot(rows: [BackendArrivalAppChats.SessionRow]) -> BackendArrivalW4AI.Snapshot {
    .init(generation: "1", settings: .init(generation: "1", ready: true, verified: 0, waiting: [:]),
      programs: .init(generation: "1", inventoryKnown: true, programs: []),
      signIns: .init(generation: "1", inventoryKnown: true, statuses: [], rows: []), rows: rows)
  }
  func job(session: BackendSessionMeta, extra: NativeRPCValue) throws -> Data {
    let raw = try NativeRPCValue.parseJSON(JSONEncoder().encode(session))
    let job = try NativeRPCValue.parseJSON(JSONEncoder().encode(BackendTeamChatJob(fromID: "synthetic-starter",
      fromName: "Starter", agentID: "synthetic-agent", agentName: "Agent", title: "Original job")))
    var fields: [NativeRPCValue.Field] = [.init("key", .string("job-key")), .init("session", raw),
      .init("job", job), .init("failed", .bool(true))]
    if extra.string != nil || extra == .null { fields.append(.init("result", extra)) }
    else { fields.append(.init("result", .null)); fields.append(.init("future", extra)) }
    return try NativeRPCValue.object(fields).encodedJSON()
  }
}
