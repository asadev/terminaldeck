import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

// Scratch SQLite marks, real file reservations and encrypted range stages only.
// The retained B3 fixtures use synthetic roots and injected account/provider ports.
@MainActor
final class ArrivalG54Tests: XCTestCase {
  private typealias W3 = BackendArrivalW3Keys
  private typealias Keys = BackendArrivalKeys

  private func reject(_ operation: () async throws -> Void,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected owner refusal", file: file, line: line) }
    catch { }
  }
  private func collect(_ package: W3.PackageRanges, maximum: Int = 17) async throws -> Data {
    var bytes = Data()
    while Int64(bytes.count) < package.rawBytes {
      bytes.append(try await package.read(offset: Int64(bytes.count), maximumBytes: maximum))
    }
    return bytes
  }
  private func package(_ bytes: Data) throws -> W3.PackageRanges {
    let record = try G54Files.record(bytes)
    return try .init(value: .file(record), read: { material, offset, maximum in
      guard material == record.sealed else { throw W3.Failure.changed }
      return bytes.subdata(in: Int(offset)..<(Int(offset) + maximum))
    })
  }

  // Eight wire-size cases, including all base64 tails and common range boundaries.
  func testCanonicalRangesPreserveExistingPackageWire() async throws {
    for length in [0, 1, 2, 3, 4, 262_143, 262_144, 262_145] {
      let raw = Data((0..<length).map { UInt8($0 % 251) })
      let ranged = try package(raw)
      let encoded = try await collect(ranged, maximum: 65_537)
      let material = try XCTUnwrap(ranged.value.materials.first)
      let legacy = W3.Package(value: ranged.value, materials: [.init(sealed: material, bytes: raw)])
      XCTAssertEqual(encoded, try CloudWire.canonical(legacy))
      let entry = try await ranged.entry()
      XCTAssertEqual(entry.rawSha256, Keys.Disk.hash(encoded))
      XCTAssertEqual(entry.rawBytes.value, Int64(encoded.count))
    }
  }
  // Eleven arbitrary offsets cross JSON/base64/material boundaries without prefix reads.
  func testUnalignedRangesMatchIndependentCanonicalBytes() async throws {
    let raw = Data(repeating: 0xf1, count: 513)
    let ranged = try package(raw)
    let body = try await collect(ranged)
    for offset in [0, 1, 2, 13, 14, 15, 16, 17, 255, 683, body.count - 1] {
      let actual = try await ranged.read(offset: Int64(offset), maximumBytes: 29)
      XCTAssertEqual(actual, body.subdata(in: offset..<min(body.count, offset + 29)))
    }
  }
  func testPackageRejectsNegativeRangeAndReturnsExactEOF() async throws {
    let ranged = try package(Data([1]))
    await reject { _ = try await ranged.read(offset: -1, maximumBytes: 1) }
    await reject { _ = try await ranged.read(offset: 0, maximumBytes: 0) }
    let eof = try await ranged.read(offset: ranged.rawBytes, maximumBytes: 1)
    XCTAssertTrue(eof.isEmpty)
  }
  func testFragmentedOwnerRangesAreReadWithoutAWholeBodyFallback() async throws {
    let bytes = Data(repeating: 0x27, count: 8195)
    let record = try G54Files.record(bytes)
    let package = try W3.PackageRanges(value: .file(record), read: { _, offset, maximum in
      bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + min(31, maximum)))
    })
    let entry = try await package.entry()
    let body = try await collect(package)
    let decoded = try await W3.PackageRanges.decode(entry: entry) { offset, maximum in
      body.subdata(in: Int(offset)..<min(body.count, Int(offset) + min(37, maximum)))
    }
    XCTAssertEqual(decoded.value, package.value)
  }
  func testWrongMaterialDigestNeverProducesSourceEntry() async throws {
    let record = try G54Files.record(Data([1, 2, 3]))
    let ranged = try W3.PackageRanges(value: .file(record), read: { _, _, maximum in Data(repeating: 8, count: maximum) })
    await reject { _ = try await ranged.entry() }
  }
  func testShortMaterialReadIsNotCompleteInventory() async throws {
    let record = try G54Files.record(Data([1, 2, 3]))
    let ranged = try W3.PackageRanges(value: .file(record), read: { _, _, _ in Data() })
    await reject { _ = try await ranged.entry() }
  }
  func testDecodeChecksOriginalMetadataAsWellAsBytes() async throws {
    let ranged = try package(Data([4, 5, 6]))
    let entry = try await ranged.entry()
    let wrongValue = try G54Files.record(Data([4, 5, 6]), version: UUID().uuidString.lowercased())
    let wrong = try W3.PackageRanges.entry(value: .file(wrongValue), length: entry.rawBytes.value, hash: entry.rawSha256)
    await reject { _ = try await W3.PackageRanges.decode(entry: wrong) { try await ranged.read(offset: $0, maximumBytes: $1) } }
  }
  func testDecodeRejectsAChangedBase64Byte() async throws {
    let ranged = try package(Data([5, 6, 7]))
    let entry = try await ranged.entry()
    var corrupted = try await collect(ranged)
    let needle = Data("BQYH".utf8)
    let range = try XCTUnwrap(corrupted.range(of: needle))
    corrupted[range.lowerBound] = UInt8(ascii: "A")
    let body = corrupted
    await reject {
      _ = try await W3.PackageRanges.decode(entry: entry) { offset, maximum in
        body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum))
      }
    }
  }
  func testLargePackageDecodesFromEncryptedStageWithoutWholeBodyOpen() async throws {
    let directory = G54Files.temporary()
    defer { try? FileManager.default.removeItem(at: directory) }
    let length = 12 * 1024 * 1024 + 2
    var digest = SHA256()
    var position = 0
    while position < length {
      let count = min(65_536, length - position)
      digest.update(data: Data(repeating: 0x35, count: count))
      position += count
    }
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    let material = Keys.Sealed(reference: "g54-original", rawBytes: Int64(length), rawSha256: hash)
    let record = try G54Files.record(Data(), material: material)
    let probe = G54RangeProbe()
    let package = try W3.PackageRanges(value: .file(record), read: { _, _, maximum in
      await probe.saw(maximum)
      return Data(repeating: 0x35, count: maximum)
    })
    let entry = try await package.entry()
    let lifetime = CloudArrivalWriteLifetime()
    let stage = try ArrivalPinnedRangeStage(directory: directory, subject: B3Fixture.subject.sub,
      unlock: B3IndexRoot(root: Data(repeating: 0x61, count: 32)), lifetime: lifetime)
    let original = ArrivalPinnedRangeStage.Original(sourceId: entry.recordId, originalId: entry.versionId,
      rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: .secrets, keyEpoch: 1)
    let handle = try await stage.begin(original)
    var offset: Int64 = 0
    while offset < entry.rawBytes.value {
      let chunk = try await package.read(offset: offset, maximumBytes: 262_144)
      try await stage.accept(stageId: handle, offset: offset, bytes: chunk)
      // Lost acknowledgements replay exactly the already accepted slice.
      try await stage.accept(stageId: handle, offset: offset, bytes: chunk)
      offset += Int64(chunk.count)
    }
    let finished = try await stage.finish(stageId: handle)
    XCTAssertEqual(finished, original)
    let decoded = try await W3.PackageRanges.decode(entry: entry) { offset, maximum in
      await probe.saw(maximum)
      return try await stage.read(stageId: handle, offset: offset, maximumBytes: maximum)
    }
    XCTAssertEqual(decoded.value, .file(record))
    let tail = try await decoded.readMaterial(material, offset: Int64(length - 5), maximumBytes: 9)
    XCTAssertEqual(tail, Data(repeating: 0x35, count: 5))
    let largest = await probe.maximum
    XCTAssertLessThanOrEqual(largest, CloudArrivalBundle.readBufferBytes)
    try await stage.abandon(stageId: handle)
  }
  func testReceiveStageReopensSameOriginalAfterReconstruction() async throws {
    let directory = G54Files.temporary()
    defer { try? FileManager.default.removeItem(at: directory) }
    let package = try package(Data(repeating: 0x45, count: 8195))
    let entry = try await package.entry()
    let key = B3IndexRoot(root: Data(repeating: 0x32, count: 32))
    let first = try ArrivalPinnedRangeStage(directory: directory, subject: B3Fixture.subject.sub,
      unlock: key, lifetime: .init())
    let original = ArrivalPinnedRangeStage.Original(sourceId: entry.recordId, originalId: entry.versionId,
      rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256, storageClass: .secrets, keyEpoch: 1)
    let handle = try await first.begin(original)
    let body = try await collect(package, maximum: 4096)
    try await first.accept(stageId: handle, offset: 0, bytes: body)
    _ = try await first.finish(stageId: handle)
    let reopened = try ArrivalPinnedRangeStage(directory: directory, subject: B3Fixture.subject.sub,
      unlock: key, lifetime: .init())
    let decoded = try await W3.PackageRanges.decode(entry: entry) {
      try await reopened.read(stageId: handle, offset: $0, maximumBytes: $1)
    }
    XCTAssertEqual(decoded.value, package.value)
    try await reopened.abandon(stageId: handle)
  }
  func testAbandonCannotDrainAnotherTransfer() async throws {
    let directory = G54Files.temporary()
    defer { try? FileManager.default.removeItem(at: directory) }
    let stage = try ArrivalPinnedRangeStage(directory: directory, subject: B3Fixture.subject.sub,
      unlock: B3IndexRoot(root: Data(repeating: 0x22, count: 32)), lifetime: .init())
    let bytes = Data([7, 8, 9])
    let one = ArrivalPinnedRangeStage.Original(sourceId: "owner-one", originalId: UUID().uuidString.lowercased(),
      rawBytes: 3, rawSha256: Keys.Disk.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let two = ArrivalPinnedRangeStage.Original(sourceId: "owner-two", originalId: UUID().uuidString.lowercased(),
      rawBytes: 3, rawSha256: Keys.Disk.hash(bytes), storageClass: .secrets, keyEpoch: 1)
    let a = try await stage.begin(one), b = try await stage.begin(two)
    try await stage.accept(stageId: b, offset: 0, bytes: bytes)
    try await stage.abandon(stageId: a)
    let finished = try await stage.finish(stageId: b)
    XCTAssertEqual(finished, two)
    try await stage.abandon(stageId: b)
  }
  func testFileAdapterConstructionDoesNotResolveOrReadAnOwner() throws {
    let files = try G54Files()
    defer { files.cleanup() }
    _ = W3.FileAccess(paths: files.paths, authority: files.authority, lifetime: files.account,
      registration: { _ in XCTFail("Construction reached a source"); throw W3.Failure.ownerUnavailable })
    XCTAssertFalse(FileManager.default.fileExists(atPath: files.root.appendingPathComponent("locks").path))
  }
  func testCaptureHoldsRealOSReservationAcrossSuspension() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    try files.seed(Data([1, 2, 3]))
    let locks = BackendArrivalB1FileAuthority.Locks(directory: files.root.appendingPathComponent("locks"))
    let bytes = try await files.access.capture(location: files.location, expecting: nil) { pinned in
      await Task.yield()
      XCTAssertThrowsError(try locks.withWriter(at: files.destination) { })
      return try pinned.read(offset: 0, maximumBytes: 3)
    }
    XCTAssertEqual(bytes, Data([1, 2, 3]))
    XCTAssertNoThrow(try locks.withWriter(at: files.destination) { })
  }
  func testBusyOrdinaryWriterRefusesBeforeCapture() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    await files.owner.exclusion.enterOrdinary()
    await reject { _ = try await files.access.capture(location: files.location, expecting: nil) { _ in XCTFail("Busy owner read"); return 0 } }
    files.owner.exclusion.left()
  }
  // Two durable mark variants, re-read after asynchronous preparation at final commit.
  func testLocalMarksChangedDuringPreparationPreventLooseWrite() async throws {
    for mark in [CloudLocalMark.notOnThisMac, .onlyOnThisMac] {
      let files = try G54Files()
      defer { files.cleanup() }
      await reject {
        try await files.access.withReservation(location: files.location, expecting: nil, entry: nil) { reservation in
          try files.owner.mark(mark)
          try reservation.withCommit { XCTFail("A local mark was ignored") }
        }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
    }
  }
  func testChoiceChangedDuringPreparationPreventsCommit() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    await reject {
      try await files.access.withReservation(location: files.location, expecting: nil, entry: nil) { reservation in
        try files.owner.choice(false)
        try reservation.withCommit { XCTFail("Choice loss was ignored") }
      }
    }
  }
  func testOriginalChangedDuringPreparationPreventsCommit() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let original = try G54Files.record(Data([1]))
    try files.owner.original(original.identity)
    await reject {
      try await files.access.withReservation(location: files.location, expecting: original.identity, entry: nil) { reservation in
        try files.owner.original(nil)
        try reservation.withCommit { XCTFail("A stale original was accepted") }
      }
    }
  }
  // The two independent lifetimes each reject at the real final callback.
  func testBothFinalFileFencesRejectCancellation() async throws {
    for cancelAccount in [true, false] {
      let files = try G54Files()
      defer { files.cleanup() }
      await reject {
        try await W3.$mutationAuthority.withValue(.init(account: files.account, attachment: files.attachment)) {
          try await files.access.withReservation(location: files.location, expecting: nil, entry: nil) { reservation in
            (cancelAccount ? files.account : files.attachment).invalidate()
            try reservation.withCommit { XCTFail("A retired owner wrote") }
          }
        }
      }
    }
  }
  func testWrongAccountCannotBorrowRegisteredFileOwner() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let foreign = W3.FileAccess(paths: files.paths, authority: files.authority, lifetime: .init(), registration: { _ in files.registration })
    await reject { try await foreign.withReservation(location: files.location, expecting: nil, entry: nil) { _ in XCTFail("Foreign account") } }
  }
  func testMissingOwnerAndOldHostRemainUnavailable() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let unavailable = W3.FileAccess(paths: files.paths, authority: files.authority, lifetime: files.account,
      registration: { _ in throw W3.Failure.ownerUnavailable })
    await reject { try await unavailable.withReservation(location: files.location, expecting: nil, entry: nil) { _ in XCTFail("Absent owner") } }
    let oldHost = W3.FileRegistration(sourceId: "synthetic-old-host", binding: .init(roots: [files.root],
      exclusion: files.owner.exclusion, account: files.account, check: { throw ArrivalReceiveFailure.ownerBusy }), state: { _, _ in .required })
    let access = W3.FileAccess(paths: files.paths, authority: files.authority, lifetime: files.account, registration: { _ in oldHost })
    await reject { try await access.withReservation(location: files.location, expecting: nil, entry: nil) { _ in XCTFail("Old host assumed idle") } }
  }
  func testCaptureRejectsReplacedInode() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    try files.seed(Data([1]))
    await reject {
      _ = try await files.access.capture(location: files.location, expecting: nil) { pinned in
        let replacement = files.destination.appendingPathExtension("incoming")
        try Data([1]).write(to: replacement)
        guard rename(replacement.path, files.destination.path) == 0 else { throw W3.Failure.changed }
        return try pinned.read(offset: 0, maximumBytes: 1)
      }
    }
  }
  func testUnknownQ3PurposeTravelsAsUnchangedProtectedKeyFile() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let source = Data([0x30, 0x82, 0, 7, 0xfe, 0xfa])
    let record = try G54Files.record(source)
    let retained = G54RangeProbe()
    let outcome = try await files.access.place(record, replacing: nil, retain: { value in
      XCTAssertEqual(value, record)
      await retained.saw(1)
    }, read: { _, offset, maximum in source.subdata(in: Int(offset)..<(Int(offset) + maximum)) })
    XCTAssertEqual(outcome, .applied)
    XCTAssertEqual(try Data(contentsOf: files.destination), source)
    var info = stat()
    XCTAssertEqual(lstat(files.destination.path, &info), 0)
    XCTAssertEqual(info.st_mode & 0o777, 0o600)
    XCTAssertEqual(record.storageClass, .secrets)
    let retainedCount = await retained.calls
    XCTAssertEqual(retainedCount, 1)
  }
  func testDifferingUnadmittedLocalFileSurvivesIncomingConflict() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    try files.seed(Data([2]))
    let record = try G54Files.record(Data([3]))
    let retained = G54RangeProbe()
    let outcome = try await files.access.place(record, replacing: nil, retain: { _ in await retained.saw(1) },
      read: { _, _, _ in XCTFail("Conflict opened raw material"); return Data([3]) })
    let retentions = await retained.calls
    XCTAssertEqual(retentions, 1)
    XCTAssertEqual(outcome, .keptVersion)
    XCTAssertEqual(try Data(contentsOf: files.destination), Data([2]))
  }
  func testKnownAncestorReplacementVerifiesActualDestination() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let old = try G54Files.record(Data([2]))
    try files.seed(Data([2]))
    try files.owner.original(old.identity)
    let current = try G54Files.record(Data([9]), version: UUID().uuidString.lowercased(), parents: [old.identity.versionId])
    let outcome = try await files.access.place(current, replacing: old, retain: { _ in }, read: { _, _, _ in Data([9]) })
    XCTAssertEqual(outcome, .applied)
    XCTAssertEqual(try Data(contentsOf: files.destination), Data([9]))
  }
  func testHandDeletedExpectedOriginalIsNotRecreated() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let old = try G54Files.record(Data([2]))
    try files.owner.original(old.identity)
    let current = try G54Files.record(Data([9]), version: UUID().uuidString.lowercased(), parents: [old.identity.versionId])
    await reject { _ = try await files.access.place(current, replacing: old, retain: { _ in }, read: { _, _, _ in Data([9]) }) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
  }
  func testFailedRetentionPreventsDestinationCreation() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let record = try G54Files.record(Data([1]))
    await reject { _ = try await files.access.place(record, replacing: nil, retain: { _ in throw CloudFailure.unavailable }, read: { _, _, _ in XCTFail("Read before retain"); return Data([1]) }) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
  }
  func testWrongRawMaterialCannotBeAcknowledgedAsPlaced() async throws {
    let files = try G54Files()
    defer { files.cleanup() }
    let record = try G54Files.record(Data([1]))
    await reject { _ = try await files.access.place(record, replacing: nil, retain: { _ in }, read: { _, _, _ in Data([2]) }) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
  }
  func testSplitFieldProjectionSharesFinalOriginalAndChoiceReservation() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let files = try G54Files()
    defer { files.cleanup() }
    let source = Data("{\"name\":\"fixture\",\"key\":\"synthetic-only\"}".utf8)
    try files.seed(source)
    let declarations: [String: BackendArrivalAISettings.Field] = ["/key": .init(value: .init(.string("synthetic-only")),
      changedAt: 147, by: B3Fixture.device, bindings: [.init(pointer: "", projection: .secret("declared-key"))])]
    await reject {
      _ = try await files.access.capture(location: files.location, expecting: nil) { pinned in
        let raw = try pinned.read(offset: 0, maximumBytes: source.count)
        let projection = try await BackendArrivalDeclaredFields.project(bytes: raw, format: .json,
          declarations: declarations, secrets: fixture.access)
        XCTAssertFalse(String(decoding: projection.ordinary, as: UTF8.self).contains("synthetic-only"))
        XCTAssertEqual(projection.protectedFields.count, 1)
        try files.owner.choice(false)
        return projection
      }
    }
  }
  func testW3AndW4CombinedFencesRejectEitherAttachmentLoss() async throws {
    for stopW3 in [true, false] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let w4 = BackendArrivalW4AI.Authority(subject: B3Fixture.subject.sub, deviceId: B3Fixture.device,
        lifetime: account, check: {})
      await reject {
        try await W3.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          try await w4.call {
            if stopW3 { attachment.invalidate() } else { w4.stop() }
            try BackendArrivalW4AI.withCurrentOwnerMutation { XCTFail("Stopped compound attachment wrote") }
          }
        }
      }
      XCTAssertTrue(account.isActive)
    }
  }
  func testCombinedOwnerWritesWhenBothAttachmentsAreLive() async throws {
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let w4 = BackendArrivalW4AI.Authority(subject: B3Fixture.subject.sub, deviceId: B3Fixture.device,
      lifetime: account, check: {})
    let result = try await W3.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try await w4.call { try BackendArrivalW4AI.withCurrentOwnerMutation { 54 } }
    }
    XCTAssertEqual(result, 54)
  }
  func testCurrentAccountCannotBeReplacedInsideCombinedAuthority() async {
    let w4 = BackendArrivalW4AI.Authority(subject: B3Fixture.subject.sub, deviceId: B3Fixture.device,
      lifetime: .init(), check: {})
    await reject {
      try await W3.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
        try await w4.call { try BackendArrivalW4AI.withCurrentOwnerMutation { XCTFail("Different account") } }
      }
    }
  }
  func testProjectOwnerExportsItsActualOrdinaryExclusion() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let project = try await B3ProjectFixture.make(fixture)
    let root = project.file.deletingLastPathComponent()
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: .init(anchor: .project, projectId: "fixture-project", rootId: "fixture-root"), localPath: root.path)
    ])
    try await project.owner.arrivalConfigure(deviceId: B3Fixture.device, paths: paths)
    let binding = try await project.owner.arrivalFileBinding(lifetime: fixture.lifetime)
    let barrier = B3Barrier()
    await project.projects.hold(barrier)
    let capture = Task { try await project.owner.capture() }
    await barrier.waitForEntry()
    XCTAssertThrowsError(try binding.exclusion.withExclusive {})
    await barrier.release()
    _ = try await capture.value
    XCTAssertNoThrow(try binding.exclusion.withExclusive {})
  }
  func testProjectPublicationRejectsReceiptWithoutMatchingPending() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let project = try await B3ProjectFixture.make(fixture)
    let originals = try await project.owner.arrivalCapture(deviceId: B3Fixture.device, epoch: 1,
      file: .init(anchor: .deck, segments: ["keys", "logical", "project-files"]))
    let original = try XCTUnwrap(originals.first)
    let entry = try BackendArrivalB3SecretAccess.entry(original)
    let actor = CloudDeleteActor(by: .person, mac: B3Fixture.device, macName: "Fixture", at: 147, group: UUID().uuidString.lowercased())
    let publication = try BackendArrivalW8Delete.publication([entry], scope: .cloud, actor: actor)
    let pending = BackendArrivalW8Delete.PendingPublication(entries: publication.entries, intent: publication.intent)
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try .init(1), parentGeneration: .zero,
      descriptorHash: String(repeating: "0", count: 64), inventory: .init(complete: true, items: .zero, bytes: .zero, root: Keys.Disk.hash(Data()), kinds: []), sequence: try .init(1), committedAt: 147)
    let lease = BackendArrivalW8Delete.Lease(account: fixture.lifetime, attachment: .init())
    await reject { _ = try await project.owner.arrivalW8Perform(.recordPublication(pending, receipt), lease: lease) }
    let known = try await project.owner.arrivalKnown()
    XCTAssertEqual(known, originals)
  }
  // Four gated/absent native configurations: no source, provider, crypto or network read.
  func testNativeOffLegacyFreeAndAbsentOwnerRemainInert() async throws {
    for mode in ["off", "legacy", "free", "absent-owner"] {
      let native = try await G54Native.make(enabled: mode != "off" && mode != "legacy", entitled: mode != "free")
      defer { native.cleanup() }
      let binding = try await NativeArrivalB3Secrets.make(native.context)
      XCTAssertNil(binding)
      let calls = await native.http.calls
      XCTAssertEqual(calls, 0)
      await native.context.shared.engine.stop()
    }
  }
  func testActiveSourceUsesOneEngineContentAndNeverWholeMaterialOpen() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let material = try await fixture.access.seal(Data(repeating: 0x31, count: 1_048_579))
    let record = try G54Files.record(Data(), material: material)
    try await fixture.access.retain(.file(record))
    let native = try await G54Native.make(account: fixture.lifetime)
    defer { native.cleanup() }
    try await native.context.shared.engine.prepareArrivalContent(native.context.shared)
    let first = try await native.context.shared.engine.arrivalContent()
    try await native.context.shared.engine.prepareArrivalContent(native.context.shared)
    let second = try await native.context.shared.engine.arrivalContent()
    XCTAssertTrue(first === second)
    let rig = try await G54Session.make(fixture, native: native)
    let snapshot = try await rig.session.snapshot(projectId: nil, kind: "keys")
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    XCTAssertTrue(snapshot.scanComplete)
    let entry = try XCTUnwrap(entries.first)
    let original = try W3.PackageRanges(value: .file(record), read: { try await fixture.access.read($0, offset: $1, maximumBytes: $2) })
    let expectedEntry = try await original.entry()
    XCTAssertEqual(entry, expectedEntry)
    let actual = try await rig.session.read(entry: entry, offset: .zero, maximumBytes: 99)
    let expected = try await original.read(offset: 0, maximumBytes: 99)
    XCTAssertEqual(actual, expected)
    await rig.session.stop()
    await native.context.shared.engine.stop()
  }
  func testFailedDiscoveryAndTrueZeroRemainDifferentEvidence() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let native = try await G54Native.make(account: fixture.lifetime)
    defer { native.cleanup() }
    try await native.context.shared.engine.prepareArrivalContent(native.context.shared)
    let zero = try await G54Session.make(fixture, native: native)
    let failed = try await G54Session.make(fixture, native: native, failDiscovery: true)
    let emptySnapshot = try await zero.session.snapshot(projectId: nil, kind: "keys")
    let failedSnapshot = try await failed.session.snapshot(projectId: nil, kind: "keys")
    XCTAssertTrue(emptySnapshot.scanComplete)
    XCTAssertFalse(failedSnapshot.scanComplete)
    await zero.session.stop()
    await failed.session.stop()
    await native.context.shared.engine.stop()
  }
  func testStopDrainsOnlyItsStageAndExactSubscription() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let native = try await G54Native.make(account: fixture.lifetime)
    defer { native.cleanup() }
    try await native.context.shared.engine.prepareArrivalContent(native.context.shared)
    let first = try await G54Session.make(fixture, native: native)
    let second = try await G54Session.make(fixture, native: native)
    let packageA = try package(Data([1, 2, 3]))
    let packageB = try W3.PackageRanges(value: .file(G54Files.record(Data([4]), version: UUID().uuidString.lowercased())),
      read: { _, _, _ in Data([4]) })
    let a = try await packageA.entry(), b = try await packageB.entry()
    try await first.session.start()
    try await first.session.stage(entry: a)
    try await second.session.stage(entry: b)
    await first.session.stop()
    await first.session.stop()
    let cancellations = await first.probe.cancellations
    XCTAssertEqual(cancellations, 1)
    let body = try await collect(packageB)
    try await second.session.write(entry: b, offset: .zero, bytes: body)
    let failures = await first.session.stageCleanupFailures
    XCTAssertEqual(failures, 0)
    await second.session.stop()
    await native.context.shared.engine.stop()
  }
  func testReceivedBodyIsRegisteredBeforeItsStageIsReleased() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let material = try await fixture.access.seal(Data([1, 3, 5, 7]))
    let record = try G54Files.record(Data(), material: material)
    let native = try await G54Native.make(account: fixture.lifetime)
    defer { native.cleanup() }
    try await native.context.shared.engine.prepareArrivalContent(native.context.shared)
    let rig = try await G54Session.make(fixture, native: native)
    let package = try W3.PackageRanges(value: .file(record), read: { try await fixture.access.read($0, offset: $1, maximumBytes: $2) })
    let entry = try await package.entry()
    let body = try await collect(package)
    try await rig.session.stage(entry: entry)
    try await rig.session.write(entry: entry, offset: .zero, bytes: body)
    let receipt = try await rig.session.verifyAndCommit(entry: entry)
    XCTAssertEqual(receipt.rawSha256, entry.rawSha256)
    let snapshot = try await rig.session.snapshot(projectId: nil, kind: "keys")
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    XCTAssertEqual(entries, [entry])
    let reopened = try await G54Session.make(fixture, native: native)
    let again = try await reopened.session.snapshot(projectId: nil, kind: "keys")
    var restored: [ArrivalEntry] = []
    for try await entry in again.entries { restored.append(entry) }
    XCTAssertEqual(restored, [entry])
    await rig.session.stop()
    await reopened.session.stop()
    await native.context.shared.engine.stop()
  }
  func testKeyToolsHaveNoBinRouteOrManualOwnerRead() async throws {
    let fixture = try await B3Fixture.make()
    defer { try? fixture.cleanup() }
    let rig = try await B3SessionFixture.make(fixture)
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "fixture" },
      session: { _, _ in .object([]) }, runnableProject: { _, _ in "fixture" }, rpc: { _ in throw CloudFailure.unavailable },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let definitions = try await rig.session.tools(access: access)
    XCTAssertEqual(Set(definitions.map(\.id)), ["cloud.arrival.keys.status", "cloud.arrival.keys.retry"])
    let status = try XCTUnwrap(definitions.first { $0.id.hasSuffix("status") })
    let call = BackendMCPCallContext(sessionID: "g54-session", machineID: "g54-machine", projectRoot: nil,
      attended: true, allowedTools: [status.id], allowedTiers: [.read], cancellation: .init())
    _ = try await status.handler(call, .object([]))
    let binReads = await rig.calls.binReads
    XCTAssertEqual(binReads, 0)
    await rig.session.stop()
  }

}

private actor G54RangeProbe {
  private(set) var maximum = 0
  private(set) var calls = 0
  func saw(_ count: Int) { maximum = max(maximum, count); calls += 1 }
}

private struct G54Files: Sendable {
  let root: URL
  let destination: URL
  let location: BackendArrivalKeys.Location
  let owner: G54DiskOwner
  let account: CloudArrivalWriteLifetime
  let attachment: CloudArrivalWriteLifetime
  let paths: BackendArrivalPaths
  let authority: BackendArrivalB1FileAuthority
  let registration: BackendArrivalW3Keys.FileRegistration
  let access: BackendArrivalW3Keys.FileAccess
  init(account: CloudArrivalWriteLifetime = .init()) throws {
    let root = Self.temporary()
    try FileManager.default.createDirectory(at: root.appendingPathComponent("keys"), withIntermediateDirectories: true)
    self.root = root
    let targetLocation = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["keys", "unknown-purpose.key"]))
    location = targetLocation
    destination = root.appendingPathComponent("keys/unknown-purpose.key")
    let attachment = CloudArrivalWriteLifetime()
    self.account = account
    self.attachment = attachment
    let owner = try G54DiskOwner(root: root)
    self.owner = owner
    let paths = try BackendArrivalPaths(anchors: [.init(identity: .init(anchor: .home), localPath: root.path)])
    self.paths = paths
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [root.appendingPathComponent("keys")],
      exclusion: owner.exclusion, account: account, attachment: attachment,
      resolveDestination: { entry in
        guard let path = entry.path else { throw BackendArrivalW3Keys.Failure.invalidPackage }
        return URL(fileURLWithPath: try paths.project(path))
      }, validateEntry: { entry in
        if let entry {
          guard entry.kind == "keys", entry.path == targetLocation.file, entry.recordId == "g54-key" else {
            throw BackendArrivalW3Keys.Failure.invalidPackage
          }
        }
      }, check: {})
    let registration = BackendArrivalW3Keys.FileRegistration(sourceId: "g54-actual-key-owner", binding: binding,
      state: { location, expected in try owner.state(location, expecting: expected) },
      replacement: { incoming, expected in incoming.identity.parents.contains(expected.identity.versionId) })
    self.registration = registration
    let authority = BackendArrivalB1FileAuthority(locks: .init(directory: root.appendingPathComponent("locks")),
      source: { id in guard id == registration.sourceId else { throw CloudFailure.unavailable }; return binding },
      destination: { _, _ in binding }, repository: { _, _ in throw CloudFailure.unavailable })
    self.authority = authority
    access = .init(paths: paths, authority: authority, lifetime: account, registration: { _ in registration })
  }
  static func temporary() -> URL {
    Bundle(for: ArrivalG54Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("ArrivalG54-" + UUID().uuidString)
  }
  static func record(_ bytes: Data, version: String = "50505050-5050-4050-8050-505050505050", parents: [String] = [],
    material: BackendArrivalKeys.Sealed? = nil) throws -> BackendArrivalKeys.Record {
    .init(identity: .init(recordId: "g54-key", versionId: version, parents: parents, originDeviceId: B3Fixture.device, modifiedAt: 147),
      location: .init(file: try .init(anchor: .home, segments: ["keys", "unknown-purpose.key"])),
      sealed: material ?? .init(reference: "g54-reference", rawBytes: Int64(bytes.count), rawSha256: BackendArrivalKeys.Disk.hash(bytes)), keyEpoch: 1)
  }
  func seed(_ bytes: Data) throws {
    try bytes.write(to: destination)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
  }
  func cleanup() { try? FileManager.default.removeItem(at: root) }
}

// Durable test state uses the released mark owner on its actual scratch SQLite connection.
// The mutex merely serializes this injected synchronous test port; production gets the real owner binding.
private final class G54DiskOwner: @unchecked Sendable {
  let exclusion = BackendArrivalB1FileAuthority.Exclusion()
  private let lock = NSLock()
  private let database: BackendCloudBrainFilesDatabase
  private let marks: CloudDeleteState
  init(root: URL) throws {
    database = try .init(path: root.appendingPathComponent("owner.sqlite").path, engineTables: false)
    marks = try .init(files: database)
    try database.exec("CREATE TABLE g54_state(key TEXT PRIMARY KEY,body BLOB NOT NULL)")
  }
  func state(_ location: BackendArrivalKeys.Location, expecting expected: BackendArrivalKeys.Identity?) throws -> BackendArrivalKeys.LocalState {
    try lock.withLock {
      let bytes = try database.first("SELECT body FROM g54_state WHERE key='original'")?.data(0)
      let original = try bytes.map { try JSONDecoder().decode(BackendArrivalKeys.Identity.self, from: $0) }
      guard original == expected else { throw CloudFailure.versionChanged }
      if let mark = try marks.mark(at: location.file.template) { return mark.mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice }
      if try database.first("SELECT 1 FROM g54_state WHERE key='off'") != nil { return .syncOff }
      return .required
    }
  }
  func currentOriginal() throws -> BackendArrivalKeys.Identity? {
    try lock.withLock {
      let bytes = try database.first("SELECT body FROM g54_state WHERE key='original'")?.data(0)
      return try bytes.map { try JSONDecoder().decode(BackendArrivalKeys.Identity.self, from: $0) }
    }
  }
  func mark(_ mark: CloudLocalMark) throws {
    try lock.withLock { try marks.putMark(.init(place: "${TD_HOME}/keys/unknown-purpose.key", mark: mark, at: 147)) }
  }
  func choice(_ on: Bool) throws {
    try lock.withLock {
      if on { try database.run("DELETE FROM g54_state WHERE key='off'") }
      else { try database.run("INSERT OR REPLACE INTO g54_state(key,body) VALUES('off',?)", [.blob(Data([1]))]) }
    }
  }
  func original(_ identity: BackendArrivalKeys.Identity?) throws {
    try lock.withLock {
      if let identity { try database.run("INSERT OR REPLACE INTO g54_state(key,body) VALUES('original',?)", [.blob(try CloudWire.canonical(identity))]) }
      else { try database.run("DELETE FROM g54_state WHERE key='original'") }
    }
  }
}

private actor G54NoHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
  private(set) var calls = 0
  func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse {
    calls += 1
    throw CloudFailure.unavailable
  }
  func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
    calls += 1
    throw CloudFailure.unavailable
  }
}
private struct G54Native: Sendable {
  let context: NativeArrivalWaveContext
  let http: G54NoHTTP
  let root: URL
  @MainActor static func make(enabled: Bool = true, entitled: Bool = true,
    account: CloudArrivalWriteLifetime = .init()) async throws -> Self {
    let root = G54Files.temporary()
    let base = try XCTUnwrap(URL(string: "https://g54.test/v1"))
    let issuer = "https://issuer.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: issuer,
      websiteStartURL: XCTUnwrap(URL(string: "https://g54.test/start")), storeAuthURL: XCTUnwrap(URL(string: issuer)),
      publishableKey: "synthetic-public", deviceLabel: "Fixture", appVersion: "fixture", environment: .fixture)
    let http = G54NoHTTP()
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: http)
    let now = Int64(Date().timeIntervalSince1970)
    let sessionId = "60606060-6060-4060-8060-606060606060"
    let claims = CloudValue(.object([.init("iss", .string(issuer)), .init("sub", .string(B3Fixture.subject.sub)),
      .init("aud", .string("authenticated")), .init("role", .string("authenticated")),
      .init("iat", .number(Double(now))), .init("exp", .number(Double(now + 3600))), .init("session_id", .string(sessionId))]))
    let token = "fixture." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".fixture"
    try await identity.install(.init(accessToken: token, refreshToken: "synthetic-refresh", expiresAt: (now + 3600) * 1000,
      user: .init(id: B3Fixture.subject.sub, displayName: "Fixture"), capabilities: .closed))
    let device = try await identity.deviceRegistration()
    let subject = CloudSubject(issuer: issuer, sub: B3Fixture.subject.sub)
    let capabilities = ArrivalCapabilities(requestId: sessionId, protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32,
      openUploadsPerDevice: 16, controlBodyBytes: 4_194_304, storageLimitBytes: try .init(1_000_000_000),
      storedBytes: .zero, reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let endpoint = try CloudSyncEndpoint(base: base, environment: .test, objectHosts: ["g54.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: http)
    let local = B3LocalKeys()
    try await local.saveVerified(.init(subject: subject, deviceId: device.deviceId, epoch: 1, version: CloudSequence(1),
      root: Data(repeating: 0x42, count: 32), recoveryPublicKey: device.signPublicJwk, acknowledged: true, recoveryWords: false))
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: sessionId, capabilities: capabilities, transport: transport, brain: { _ in Data(repeating: 0x41, count: 32) },
      local: local, approved: { true })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw CloudFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: root, transport: transport,
      unlock: unlock, records: records)
    let shared = BackendArrivalComposition.AttachmentContext(subject: subject.sub, device: device, directory: root,
      capabilities: capabilities, transport: transport, engine: engine, lifetime: account, current: { true })
    return .init(context: .init(shared: shared, identity: identity, configuration: configuration, dataRoot: root,
      recordOwners: nil, secretOwners: nil, owners: nil), http: http, root: root)
  }
  func cleanup() { try? FileManager.default.removeItem(at: root) }
}
private actor G54Subscription {
  private(set) var cancellations = 0
  func cancelled() { cancellations += 1 }
}
private struct G54Session: Sendable {
  let session: BackendArrivalW3Keys.Session
  let probe: G54Subscription
  static func make(_ fixture: B3Fixture, native: G54Native, failDiscovery: Bool = false) async throws -> Self {
    typealias W3 = BackendArrivalW3Keys
    let files = try G54Files(account: fixture.lifetime)
    let paths = files.paths
    let keys = BackendArrivalKeys.CapturePorts(disposition: { _ in .keepPublished },
      seal: { _ in throw CloudFailure.unavailable }, identity: { _, _ in throw CloudFailure.unavailable })
    let signing = W3.SigningOwner(capture: .init(discover: { .init(candidates: []) },
      disposition: { _ in throw CloudFailure.unavailable }, export: { _ in throw CloudFailure.unavailable },
      seal: { _ in throw CloudFailure.unavailable }, identity: { _, _ in throw CloudFailure.unavailable }),
      place: .init(paths: paths, disposition: { _ in throw CloudFailure.unavailable }, retain: { _ in throw CloudFailure.unavailable },
        withWriter: { _ in throw CloudFailure.unavailable }, exists: { _ in throw CloudFailure.unavailable },
        managedPassword: { _ in throw CloudFailure.unavailable }, createIsolated: { _, _ in throw CloudFailure.unavailable },
        open: { _ in throw CloudFailure.unavailable }, materializePassword: { _ in throw CloudFailure.unavailable },
        secure: { _, _ in throw CloudFailure.unavailable }, stage: { _ in throw CloudFailure.unavailable }, discard: { _ in },
        security: { _ in throw CloudFailure.unavailable }))
    let provisioning = W3.ProvisioningOwner(capture: .init(discover: { .init(files: []) }, keys: keys),
      place: .init(paths: paths, disposition: { _ in throw CloudFailure.unavailable }, withWriter: { _ in throw CloudFailure.unavailable },
        retain: { _ in throw CloudFailure.unavailable }, open: { _ in throw CloudFailure.unavailable }, commit: { _, _, _ in throw CloudFailure.unavailable }))
    let ranges = try await W3.Ranges(engine: native.context.shared.engine, secrets: fixture.access, retain: { package in
      for material in package.value.materials {
        var offset: Int64 = 0
        while offset < material.rawBytes {
          let raw = try await package.readMaterial(material, offset: offset, maximumBytes: 262_144)
          let reopened = try await fixture.access.read(material, offset: offset, maximumBytes: raw.count)
          guard raw == reopened else { throw CloudFailure.checksumMismatch }
          offset += Int64(raw.count)
        }
      }
      try await fixture.access.retain(package.value)
    })
    let (events, continuation) = AsyncStream<Void>.makeStream()
    let probe = G54Subscription()
    let loose = W3.LooseOwner(discover: {
      if failDiscovery { throw CloudFailure.unavailable }
      return .init(locations: [], waiting: [], excluded: 0)
    }, capture: keys, place: .init(paths: paths, disposition: { _ in .required }, retain: { _ in },
      commit: { record, _ in
        let identity = try files.owner.currentOriginal()
        let known = try await fixture.access.known()
        let previous = known.compactMap { value -> BackendArrivalKeys.Record? in
          if case .file(let value) = value, value.identity == identity { return value }
          return nil
        }.first
        let outcome = try await files.access.place(record, replacing: previous,
          retain: { try await fixture.access.retain(.file($0)) },
          read: { try await fixture.access.read($0, offset: $1, maximumBytes: $2) })
        if outcome == .applied || outcome == .alreadyPresent { try files.owner.original(record.identity) }
        return outcome
      }), withWriter: { try await $0() })
    let bindings = W3.Bindings(loose: loose, signing: signing, provisioning: provisioning, logical: [],
      known: { try await fixture.access.known() }, open: { _ in XCTFail("Whole material open on range path"); throw CloudFailure.unavailable },
      retain: { _ in XCTFail("Whole package retention on range path"); throw CloudFailure.unavailable },
      disposition: { _ in .required }, entryDisposition: { _ in .required }, catalog: { _, _ in },
      changes: { .init(events: events, stop: { continuation.finish(); await probe.cancelled() }) }, detach: { files.cleanup() },
      manual: .init(), toolScope: { _, _ in .init(revision: "fixture", records: []) }, toolRetry: { _, _ in }, ranges: ranges)
    return .init(session: .init(bindings: bindings, lifetime: fixture.lifetime, check: {}, unlock: { 1 }, changed: {}), probe: probe)
  }
}
