import CryptoKit
import Foundation
import Synchronization
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// These tests require the real joined G06 implementation. No production supplier is replaced
/// by a fake cache, unlock root, native sign-in, provider profile, installed app or Cloud account.
@Suite(.serialized)
struct ArrivalG5Tests {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let other = "44444444-4444-4444-8444-444444444444"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let version = "11111111-1111-4111-8111-111111111111"

  private final class Box<Value: Sendable>: Sendable {
    let value: Mutex<Value>
    init(_ initial: Value) { value = Mutex(initial) }
  }

  private struct Synthetic: Sendable {
    let length: Int64
    var salt: UInt8 = 17
    func bytes(_ offset: Int64, _ maximum: Int) -> Data {
      guard offset >= 0, offset < length else { return Data() }
      let count = Int(min(Int64(maximum), length - offset))
      return Data((0..<count).map { UInt8((offset + Int64($0)) % 251) &+ salt })
    }
    var hash: String {
      var digest = SHA256(), offset: Int64 = 0
      while offset < length {
        let bytes = bytes(offset, 65_536)
        digest.update(data: bytes)
        offset += Int64(bytes.count)
      }
      return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
  }
  private actor RawOwner {
    var source: Synthetic
    var reads: [(Int64, Int)] = []
    var failAt: Int64?
    var truncateAt: Int64?
    var corruptAt: Int64?
    var grow = false
    var oversize = false
    var chunkLimit: Int?
    init(_ source: Synthetic) { self.source = source }
    func read(_ offset: Int64, _ maximum: Int) throws -> Data {
      reads.append((offset, maximum))
      if let failAt, offset >= failAt { throw ArrivalFailure.unavailable }
      if let truncateAt, offset >= truncateAt { return Data() }
      if oversize { return Data(repeating: 3, count: maximum + 1) }
      if grow, offset == source.length { return Data([9]) }
      var bytes = source.bytes(offset, min(maximum, chunkLimit ?? maximum))
      if let corruptAt, offset <= corruptAt, corruptAt < offset + Int64(bytes.count) {
        bytes[Int(corruptAt - offset)] ^= 1
      }
      return bytes
    }
    func failing(at: Int64?) { failAt = at }
    func truncating(at: Int64?) { truncateAt = at }
    func corrupting(at: Int64?) { corruptAt = at }
    func growing() { grow = true }
    func oversized() { oversize = true }
    func shortChunks(_ size: Int) { chunkLimit = size }
    func resetReads() { reads.removeAll() }
  }
  private actor Keys: ArrivalUnlockPort {
    var calls: [(CloudStorageClass, Int)] = []
    var deny = false
    var currentEpoch = 1
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      calls.append((storageClass, keyEpoch))
      guard !deny, (1...currentEpoch).contains(keyEpoch) else { throw ArrivalFailure.unavailable }
      return Data(repeating: UInt8(keyEpoch + (storageClass == .secrets ? 40 : 8)), count: 32)
    }
    func lock() { deny = true }
    func rotate() { currentEpoch = 2 }
  }
  private actor Policy {
    var active = true
    var mark = ArrivalLocalDisposition.required
    var changes: [String] = []
    var currentReads = 0
    func check() throws { currentReads += 1; guard active else { throw CancellationError() } }
    func disposition() -> ArrivalLocalDisposition { mark }
    func set(_ mark: ArrivalLocalDisposition) { self.mark = mark }
    func retire() { active = false }
    func changed(_ kind: String) { changes.append(kind) }
  }
  private struct Fixture: Sendable {
    let root: URL
    let lifetime: CloudArrivalWriteLifetime
    let keys: Keys
    let policy: Policy
    let stage: ArrivalPinnedRangeStage
    let content: BackendArrivalOriginalContent
    init(root: URL? = nil, subject: String = ArrivalG5Tests.subject,
      lifetime: CloudArrivalWriteLifetime = .init(), keys: Keys = .init(), policy: Policy = .init()) throws {
      let root = root ?? Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g5-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      self.root = root
      self.lifetime = lifetime
      self.keys = keys
      self.policy = policy
      let stage = try ArrivalPinnedRangeStage(directory: root.appendingPathComponent("stage"), subject: subject,
        unlock: keys, lifetime: lifetime)
      self.stage = stage
      self.content = try BackendArrivalOriginalContent(directory: root.appendingPathComponent("references"), subject: subject,
        stage: stage, unlock: keys, lifetime: lifetime, current: { try await policy.check() },
        disposition: { _ in await policy.disposition() }, changed: { await policy.changed($0) })
    }
    func close(remove: Bool = true) async throws {
      await content.stop()
      await stage.drain()
      if remove { try FileManager.default.removeItem(at: root) }
    }
  }
  private func entry(_ source: Synthetic, record: String = "original-settings", kind: String = "ai-settings",
    version: String = ArrivalG5Tests.version, project: String? = "project", storage: CloudStorageClass = .secrets,
    epoch: Int = 1, hash: String? = nil, parents: [String] = [], stamp: Int64 = 17,
    payload: CloudValue = .init(.object([]))) throws -> ArrivalEntry {
    .init(kind: kind, recordId: record, projectId: project, rootId: nil, versionId: version, parents: parents,
      originDeviceId: Self.device, modifiedAt: stamp, storageClass: storage, keyEpoch: epoch, platforms: [.macos],
      payloadType: "g5-original-file", payload: payload, rawBytes: try .init(source.length), rawSha256: hash ?? source.hash, slices: [])
  }
  private func pin(_ fixture: Fixture, _ entry: ArrivalEntry, _ owner: RawOwner) async throws -> ArrivalPinnedRangeStage.Original {
    try await fixture.content.retain(entry: entry, read: { try await owner.read($0, $1) })
  }
  private func collect(_ source: any ArrivalSourcePort, project: String? = "project", kind: String = "ai-settings") async throws -> [ArrivalEntry] {
    let snapshot = try await source.snapshot(projectId: project, kind: kind)
    guard snapshot.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    return entries
  }
  private actor Source: ArrivalSourcePort {
    enum Coverage: Equatable, Sendable { case complete, incomplete, failed, failsAfterRow }
    let entries: [ArrivalEntry]
    let coverage: Coverage
    var fallbackReads = 0
    var snapshotReads = 0
    init(_ entries: [ArrivalEntry] = [], coverage: Coverage = .complete) { self.entries = entries; self.coverage = coverage }
    func snapshot(projectId: String?, kind: String) throws -> ArrivalSourceSnapshot {
      snapshotReads += 1
      if coverage == .failed { throw ArrivalFailure.unavailable }
      let entries = entries.filter { $0.projectId == projectId && $0.kind == kind }
      let coverage = coverage
      return .init(scanComplete: coverage != .incomplete, entries: AsyncThrowingStream { continuation in
        for entry in entries { continuation.yield(entry) }
        if coverage == .failsAfterRow { continuation.finish(throwing: ArrivalFailure.unavailable) }
        else { continuation.finish() }
      })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data {
      fallbackReads += 1
      throw ArrivalFailure.unavailable
    }
  }

  @Test func largeSyntheticOriginalStreamsBoundedSlicesAndReopensWithExactIdentity() async throws {
    let fixture = try Fixture(), source = Synthetic(length: Int64(CloudArrivalBundle.maximumFileSliceBytes) * 2 + 31)
    let owner = RawOwner(source), value = try entry(source)
    let original = try await pin(fixture, value, owner)
    #expect(original.sourceId == value.recordId && original.originalId == value.versionId)
    #expect(original.rawBytes == source.length && original.rawSha256 == source.hash)
    #expect(await owner.reads.allSatisfy { $0.1 <= CloudArrivalBundle.readBufferBytes })
    try await fixture.close(remove: false)
    let restarted = try Fixture(root: fixture.root)
    await owner.resetReads()
    let again = try await restarted.content.retain(entry: value, read: { _, _ in throw ArrivalFailure.unavailable })
    #expect(again == original)
    let offset = Int64(CloudArrivalBundle.maximumFileSliceBytes) - 7
    let bytes = try await restarted.content.read(original, offset: offset, maximumBytes: 37)
    #expect(bytes == source.bytes(offset, 37))
    #expect(await owner.reads.isEmpty)
    try await restarted.close()
  }

  @Test(arguments: [Int64(0), 1, 65_535, 65_536, 65_537, 1_048_575, 1_048_577])
  func emptyAndContinuationLengthsHaveExactHashesAndEOF(length: Int64) async throws {
    let fixture = try Fixture(), source = Synthetic(length: length), owner = RawOwner(source)
    let original = try await pin(fixture, entry(source), owner)
    #expect(original.rawSha256 == source.hash && original.rawBytes == length)
    let end = try await fixture.content.read(original, offset: length, maximumBytes: Int.max)
    #expect(end.isEmpty)
    #expect(await owner.reads.contains { $0.0 == length && $0.1 == 1 })
    try await fixture.close()
  }

  @Test func shortPositiveSlicesAreContinuedWithoutWholeDataFallback() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 300_003), owner = RawOwner(source)
    await owner.shortChunks(997)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    let underlying = Source(), sourceRoute = fixture.content.source(over: underlying, accountRead: {})
    let bytes = try await sourceRoute.read(entry: value, offset: .zero, maximumBytes: 400)
    #expect(bytes == source.bytes(0, 400))
    #expect(await underlying.fallbackReads == 0)
    #expect(await owner.reads.count > 300)
    try await fixture.close()
  }

  @Test func suppliedHashIsNotAcceptedWithoutIndependentSourceAndReopenedStageHashing() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 700_007), owner = RawOwner(source)
    let wrong = try entry(source, hash: String(repeating: "a", count: 64))
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await self.pin(fixture, wrong, owner) }
    await #expect(throws: (any Error).self) {
      try await fixture.content.registerAuthored(entry: wrong, original: .init(sourceId: wrong.recordId,
        originalId: wrong.versionId, rawBytes: source.length, rawSha256: wrong.rawSha256, storageClass: .secrets, keyEpoch: 1))
    }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test(arguments: [0, 1, 2, 3, 4, 5, 6])
  func changingPinnedMetadataWithTheSameOriginalIDRefuses(change: Int) async throws {
    let fixture = try Fixture(), source = Synthetic(length: 4099), owner = RawOwner(source)
    let first = try entry(source), original = try await pin(fixture, first, owner)
    let changed: ArrivalEntry
    switch change {
    case 0: changed = try entry(.init(length: source.length + 1))
    case 1: changed = try entry(source, hash: String(repeating: "b", count: 64))
    case 2: changed = try entry(source, storage: .brain)
    case 3: changed = try entry(source, epoch: 2)
    case 4: changed = try entry(source, project: "other-project")
    case 5: changed = try entry(source, stamp: 18)
    default: changed = try entry(source, payload: .init(.object([.init("field", .string("changed"))])))
    }
    await owner.resetReads()
    await #expect(throws: ArrivalFailure.identityMismatch) { _ = try await self.pin(fixture, changed, owner) }
    #expect(await owner.reads.isEmpty)
    #expect(try await fixture.content.read(original, offset: 0, maximumBytes: 19) == source.bytes(0, 19))
    try await fixture.close()
  }

  @Test func truncationCannotBecomeAZeroOrCompleteOriginal() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 2_097_171), owner = RawOwner(source)
    await owner.truncating(at: 1_048_576)
    await #expect(throws: (any Error).self) { _ = try await self.pin(fixture, self.entry(source), owner) }
    #expect(await fixture.policy.changes.isEmpty)
    let route = fixture.content.source(over: Source(), accountRead: {})
    #expect(try await collect(route).isEmpty)
    try await fixture.close()
  }

  @Test(arguments: [Int64(0), 1, 1_048_576])
  func sourceGrowthAtItsDeclaredEndIsRefused(length: Int64) async throws {
    let fixture = try Fixture(), source = Synthetic(length: length), owner = RawOwner(source)
    await owner.growing()
    await #expect(throws: ArrivalFailure.invalidLayout) { _ = try await self.pin(fixture, self.entry(source), owner) }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func oversizedProviderSliceIsRefusedBeforeItCanBecomeAcceptedContent() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 301), owner = RawOwner(source)
    await owner.oversized()
    await #expect(throws: ArrivalFailure.invalidLayout) { _ = try await self.pin(fixture, self.entry(source), owner) }
    #expect(await owner.reads.count == 1)
    let value = try entry(source)
    let original = ArrivalPinnedRangeStage.Original(sourceId: value.recordId, originalId: value.versionId,
      rawBytes: source.length, rawSha256: source.hash, storageClass: .secrets, keyEpoch: 1)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await fixture.content.read(original, offset: 0, maximumBytes: 1) }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func interruptedAcceptedPrefixReplaysAfterRestartWithoutNewOriginalIDs() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 3_145_743), owner = RawOwner(source)
    let value = try entry(source)
    await owner.failing(at: 1_048_576)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.pin(fixture, value, owner) }
    try await fixture.close(remove: false)
    let restarted = try Fixture(root: fixture.root)
    await owner.failing(at: nil)
    let original = try await pin(restarted, value, owner)
    #expect(original.originalId == value.versionId && original.sourceId == value.recordId)
    #expect(try await restarted.content.read(original, offset: 1_048_567, maximumBytes: 43) == source.bytes(1_048_567, 43))
    try await restarted.close()
  }

  @Test func aChangedAcceptedPrefixCannotBeSplicedIntoAContinuation() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 2_097_171), owner = RawOwner(source)
    let value = try entry(source)
    await owner.failing(at: 1_048_576)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.pin(fixture, value, owner) }
    await owner.failing(at: nil)
    await owner.corrupting(at: 0)
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await self.pin(fixture, value, owner) }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func crashAfterRetentionBeforeRegistrationReplaysAuthoredBytesIdempotently() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 1_048_593), owner = RawOwner(source)
    let value = try entry(source, parents: ["55555555-5555-4555-8555-555555555555"], stamp: 27)
    let original = try await pin(fixture, value, owner)
    try await fixture.close(remove: false)
    let restarted = try Fixture(root: fixture.root)
    try await restarted.content.registerAuthored(entry: value, original: original)
    try await restarted.content.registerAuthored(entry: value, original: original)
    let rows = try await collect(restarted.content.source(over: Source(), accountRead: {}))
    #expect(rows == [value])
    let row = try #require(rows.first)
    #expect(row.parents == value.parents && row.modifiedAt == 27 && row.originDeviceId == Self.device)
    #expect(try await restarted.content.read(original, offset: 999_991, maximumBytes: 71) == source.bytes(999_991, 71))
    try await restarted.close()
  }

  @Test func aNewlyAuthoredRestoreReferencesTheRetainedOriginalBodyWithoutReauthoringItsProvenance() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 1139), owner = RawOwner(source)
    let old = try entry(source), original = try await pin(fixture, old, owner)
    let restored = try entry(source, version: "88888888-8888-4888-8888-888888888888",
      parents: ["99999999-9999-4999-8999-999999999999"], stamp: 79)
    try await fixture.close(remove: false)
    let restarted = try Fixture(root: fixture.root)
    try await restarted.content.registerAuthored(entry: restored, original: original)
    let rows = try await collect(restarted.content.source(over: Source(), accountRead: {}))
    #expect(rows == [restored])
    let alias = try await restarted.content.retain(entry: restored, read: { _, _ in throw ArrivalFailure.unavailable })
    #expect(alias.originalId == restored.versionId && alias.originalId != original.originalId)
    #expect(try await restarted.content.read(alias, offset: 1001, maximumBytes: 31) == source.bytes(1001, 31))
    #expect(try await restarted.content.read(original, offset: 1001, maximumBytes: 31) == source.bytes(1001, 31))
    try await restarted.close()
  }

  @Test func aRestorationCannotReuseADifferentOwnersBodyEvenWhenTheBytesMatch() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 149), owner = RawOwner(source)
    let old = try entry(source), original = try await pin(fixture, old, owner)
    let otherOwner = try entry(source, record: "different-owner", version: "88888888-8888-4888-8888-888888888888")
    await #expect(throws: ArrivalFailure.identityMismatch) {
      try await fixture.content.registerAuthored(entry: otherOwner, original: original)
    }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func registeredAuthoredSourceSurvivesASecondFreshProcessWithoutAnyOwnerByteRead() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 997), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    try await fixture.close(remove: false)
    let restarted = try Fixture(root: fixture.root), underlying = Source()
    let route = restarted.content.source(over: underlying, accountRead: {})
    #expect(try await collect(route) == [value])
    #expect(try await route.read(entry: value, offset: .zero, maximumBytes: 997) == source.bytes(0, 997))
    #expect(await underlying.fallbackReads == 0)
    try await restarted.close()
  }

  @Test(arguments: [-1, 0, 4098, 4099, 4100])
  func rangeBoundariesRefuseInvalidOffsetsAndBoundHugeRequests(offset: Int) async throws {
    let fixture = try Fixture(), source = Synthetic(length: 4099), owner = RawOwner(source)
    let original = try await pin(fixture, entry(source), owner)
    if offset < 0 || Int64(offset) > source.length {
      await #expect(throws: ArrivalFailure.invalidLayout) {
        _ = try await fixture.content.read(original, offset: Int64(offset), maximumBytes: Int.max)
      }
    } else {
      let bytes = try await fixture.content.read(original, offset: Int64(offset), maximumBytes: Int.max)
      #expect(bytes == source.bytes(Int64(offset), CloudArrivalBundle.readBufferBytes))
    }
    await #expect(throws: ArrivalFailure.invalidLayout) { _ = try await fixture.content.read(original, offset: 0, maximumBytes: 0) }
    try await fixture.close()
  }

  @Test func sparseFileIsHashedByItsActualBytesIncludingHoles() async throws {
    let fixture = try Fixture()
    let file = fixture.root.appendingPathComponent("synthetic-sparse-source")
    #expect(FileManager.default.createFile(atPath: file.path, contents: Data([7])))
    let handle = try FileHandle(forUpdating: file)
    let length: Int64 = 8_388_625
    try handle.seek(toOffset: UInt64(length - 1))
    try handle.write(contentsOf: Data([11]))
    try handle.synchronize()
    try handle.close()
    let reader = SparseReader(file: file)
    let expected = try await reader.digest(length)
    let value = try entry(.init(length: length), hash: expected)
    let original = try await fixture.content.retain(entry: value, read: { try await reader.read($0, $1) })
    #expect(original.rawSha256 == expected)
    #expect(try await fixture.content.read(original, offset: 4_194_304, maximumBytes: 101) == Data(repeating: 0, count: 101))
    #expect(try await fixture.content.read(original, offset: length - 1, maximumBytes: 2) == Data([11]))
    try await fixture.close()
  }
  private actor SparseReader {
    let file: URL
    init(file: URL) { self.file = file }
    func read(_ offset: Int64, _ maximum: Int) throws -> Data {
      let handle = try FileHandle(forReadingFrom: file)
      let bytes: Data
      do {
        try handle.seek(toOffset: UInt64(offset))
        bytes = try handle.read(upToCount: maximum) ?? Data()
      } catch {
        try handle.close()
        throw error
      }
      try handle.close()
      return bytes
    }
    func digest(_ length: Int64) throws -> String {
      var digest = SHA256(), offset: Int64 = 0
      while offset < length {
        let bytes = try read(offset, 65_536)
        guard !bytes.isEmpty else { throw ArrivalFailure.invalidLayout }
        digest.update(data: bytes)
        offset += Int64(bytes.count)
      }
      return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
  }

  @Test func wrongOriginalDescriptorAndUnretainedDescriptorNeverRegisterAuthoredBytes() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 79), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    let wrong = ArrivalPinnedRangeStage.Original(sourceId: original.sourceId, originalId: original.originalId,
      rawBytes: original.rawBytes, rawSha256: String(repeating: "b", count: 64), storageClass: original.storageClass, keyEpoch: original.keyEpoch)
    await #expect(throws: (any Error).self) { _ = try await fixture.content.read(wrong, offset: 0, maximumBytes: 1) }
    await #expect(throws: ArrivalFailure.identityMismatch) { try await fixture.content.registerAuthored(entry: value, original: wrong) }
    let unretained = try entry(source, version: "66666666-6666-4666-8666-666666666666")
    let descriptor = ArrivalPinnedRangeStage.Original(sourceId: unretained.recordId, originalId: unretained.versionId,
      rawBytes: source.length, rawSha256: source.hash, storageClass: .secrets, keyEpoch: 1)
    await #expect(throws: ArrivalFailure.unavailable) { try await fixture.content.registerAuthored(entry: unretained, original: descriptor) }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func aDifferentAccountCannotOpenCopiedProtectedReferencesEvenWithTheSameSyntheticRoots() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 83), owner = RawOwner(source)
    let original = try await pin(fixture, entry(source), owner)
    try await fixture.close(remove: false)
    let alienRoot = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g5-foreign-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: alienRoot, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("references"), to: alienRoot.appendingPathComponent("references"))
    let alien = try Fixture(root: alienRoot, subject: Self.other)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await alien.content.read(original, offset: 0, maximumBytes: 1) }
    #expect(await alien.policy.changes.isEmpty)
    try await alien.close()
    try FileManager.default.removeItem(at: fixture.root)
  }

  @Test func historicalEpochAndStorageClassRemainBoundAcrossReopen() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 131), owner = RawOwner(source)
    let value = try entry(source, storage: .brain, epoch: 1), original = try await pin(fixture, value, owner)
    try await fixture.close(remove: false)
    let keys = Keys()
    await keys.rotate()
    let restarted = try Fixture(root: fixture.root, keys: keys)
    #expect(try await restarted.content.read(original, offset: 0, maximumBytes: 11) == source.bytes(0, 11))
    #expect(await keys.calls.contains { $0.0 == .brain && $0.1 == 1 })
    try await restarted.close()
  }

  @Test func secretOriginalMetadataAndPathsAreNeverDurablePlaintextInTheReferenceIndex() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 191), owner = RawOwner(source)
    let marker = "synthetic-sensitive-provider-original-7c47"
    let value = try entry(source, record: marker, payload: .init(.object([.init("path", .string(marker))])))
    let original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    let file = fixture.root.appendingPathComponent("references/references.sqlite")
    let bytes = try Data(contentsOf: file)
    #expect(bytes.range(of: Data(marker.utf8)) == nil)
    #expect(bytes.range(of: source.bytes(0, 191)) == nil)
    try await fixture.close()
  }

  @Test func failedIncompleteAndThrowingOwnerScansStayDistinctFromATrueZero() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 37), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    for coverage in [Source.Coverage.failed, .incomplete, .failsAfterRow] {
      let route = fixture.content.source(over: Source([], coverage: coverage), accountRead: {})
      await #expect(throws: (any Error).self) { _ = try await self.collect(route) }
    }
    #expect(try await collect(fixture.content.source(over: Source(), accountRead: {})) == [value])
    #expect(try await collect(fixture.content.source(over: Source(), accountRead: {}), project: "truly-empty").isEmpty)
    try await fixture.close()
  }

  @Test func authoredInventoryUsesOnlyTheRequestedKindAndProjectPartition() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 61), owner = RawOwner(source)
    let a = try entry(source, record: "a", project: "allowed"), b = try entry(source, record: "b", project: "outside")
    for value in [a, b] {
      let original = try await pin(fixture, value, owner)
      try await fixture.content.registerAuthored(entry: value, original: original)
    }
    let route = fixture.content.source(over: Source(), accountRead: {})
    #expect(try await collect(route, project: "allowed") == [a])
    #expect(try await collect(route, project: "allowed", kind: "chats").isEmpty)
    try await fixture.close()
  }

  @Test func aDuplicateOwnerOriginalIsDeduplicatedButDisagreementFails() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 73), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    #expect(try await collect(fixture.content.source(over: Source([value]), accountRead: {})) == [value])
    let changed = try entry(source, stamp: 55)
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await self.collect(fixture.content.source(over: Source([changed]), accountRead: {}))
    }
    try await fixture.close()
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice])
  func localMarksAreCheckedBeforeRetainedReadsAndAuthoredRegistration(mark: ArrivalLocalDisposition) async throws {
    let fixture = try Fixture(), source = Synthetic(length: 47), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    await fixture.policy.set(mark)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await fixture.content.read(original, offset: 0, maximumBytes: 1) }
    await #expect(throws: ArrivalFailure.unavailable) { try await fixture.content.registerAuthored(entry: value, original: original) }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test(arguments: [0, 1, 2, 3])
  func accountAndEveryAttachmentFenceRefuseTheFinalPinCommit(fence: Int) async throws {
    let fixture = try Fixture(), source = Synthetic(length: 127), owner = RawOwner(source)
    let local = CloudArrivalWriteLifetime()
    let ai = BackendArrivalW4AI.Authority(subject: Self.subject, deviceId: Self.device, lifetime: fixture.lifetime, check: {})
    let browser = BackendArrivalW5Browser.Authority(lifetime: fixture.lifetime, current: {})
    let value = try entry(source)
    await #expect(throws: (any Error).self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: fixture.lifetime, attachment: local)) {
        try await BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
          try await BackendArrivalW5Browser.$mutationAuthority.withValue(browser) {
            _ = try await fixture.content.retain(entry: value, read: { offset, maximum in
              let bytes = try await owner.read(offset, maximum)
              if offset == source.length {
                switch fence {
                case 0: fixture.lifetime.invalidate()
                case 1: local.invalidate()
                case 2: ai.stop()
                default: browser.invalidate()
                }
              }
              return bytes
            })
          }
        }
      }
    }
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func theOriginalOwnerFinalCheckRunsInsideTheReferenceWriterRatherThanOnlyAtPreflight() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 113), owner = RawOwner(source)
    let state = Box((denied: false, refusals: 0))
    await #expect(throws: ArrivalFailure.identityMismatch) {
      try await BackendArrivalW3Keys.$ownerMutationCheck.withValue({
        try state.value.withLock { value in
          if value.denied { value.refusals += 1; throw ArrivalFailure.identityMismatch }
        }
      }) {
        _ = try await fixture.content.retain(entry: self.entry(source), read: { offset, maximum in
          let bytes = try await owner.read(offset, maximum)
          if offset == source.length { state.value.withLock { $0.denied = true } }
          return bytes
        })
      }
    }
    #expect(state.value.withLock { $0.refusals } > 0)
    #expect(await fixture.policy.changes.isEmpty)
    try await fixture.close()
  }

  @Test func stopCancelsAndDrainsOnlyItsOwnOperationAndLeavesOtherStageHandlesIntact() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 257), owner = RawOwner(source)
    let other = ArrivalPinnedRangeStage.Original(sourceId: "other-owner", originalId: "77777777-7777-4777-8777-777777777777",
      rawBytes: 3, rawSha256: CloudSecretsCrypto.hash(Data([1, 2, 3])), storageClass: .brain, keyEpoch: 1)
    let handle = try await fixture.stage.begin(other)
    try await fixture.stage.accept(stageId: handle, offset: 0, bytes: Data([1, 2, 3]))
    _ = try await fixture.stage.finish(stageId: handle)
    let started = Signal()
    let content = fixture.content, value = try entry(source)
    let work = Task {
      try await content.retain(entry: value, read: { _, _ in
        await started.send()
        try await Task.sleep(for: .seconds(3600))
        return Data()
      })
    }
    await started.wait()
    await content.stop()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(try await fixture.stage.read(stageId: handle, offset: 0, maximumBytes: 3) == Data([1, 2, 3]))
    await owner.resetReads()
    await #expect(throws: CancellationError.self) { _ = try await self.pin(fixture, value, owner) }
    #expect(await owner.reads.isEmpty)
    try await fixture.close()
  }
  private actor Signal {
    var sent = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    func send() { sent = true; let values = waiters; waiters.removeAll(); for value in values { value.resume() } }
    func wait() async { if !sent { await withCheckedContinuation { waiters.append($0) } } }
  }

  @Test func oldStopCannotCloseANewerAdapterOrChangeItsOriginals() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 53), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    await fixture.content.stop()
    let newer = try BackendArrivalOriginalContent(directory: fixture.root.appendingPathComponent("references"), subject: Self.subject,
      stage: fixture.stage, unlock: fixture.keys, lifetime: fixture.lifetime, current: { try await fixture.policy.check() },
      disposition: { _ in await fixture.policy.disposition() }, changed: { await fixture.policy.changed($0) })
    await fixture.content.stop()
    #expect(try await newer.read(original, offset: 0, maximumBytes: 53) == source.bytes(0, 53))
    await newer.stop()
    try await fixture.close()
  }

  private actor TransferIO {
    var bundles: [ArrivalSealedBundle] = []
    var staged: [String: ArrivalSealedBundle] = [:]
    var packed: [String: BackendArrivalBatcher.Packed] = [:]
    var fail = false
    var sourceComplete = false
    func stage(_ bundle: ArrivalSealedBundle) throws {
      guard sourceComplete else { throw ArrivalFailure.checksumMismatch }
      staged[bundle.descriptor.bundleId] = bundle
    }
    func send(_ bundle: ArrivalSealedBundle) throws {
      if fail { fail = false; throw ArrivalFailure.unavailable }
      bundles.append(bundle)
    }
    func resume(_ id: String) throws {
      if bundles.contains(where: { $0.descriptor.bundleId == id }) { return }
      guard let bundle = staged[id] else { throw ArrivalFailure.unavailable }
      bundles.append(bundle)
    }
    func save(_ hash: String, _ value: BackendArrivalBatcher.Packed) { packed[hash] = value }
    func completedSource() { sourceComplete = true }
    func failingNextSend() { fail = true }
    nonisolated func ports(owner: RawOwner, length: Int64) -> BackendArrivalBatcher.Ports {
      let signing = P256.Signing.PrivateKey()
      return .init(check: {}, key: { storage, epoch in
        Data(repeating: UInt8(epoch + (storage == .secrets ? 40 : 8)), count: 32)
      },
        sign: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
        read: { _, offset, maximum in
          let bytes = try await owner.read(offset.value, maximum)
          if offset.value == length, bytes.isEmpty { await self.completedSource() }
          return bytes
        }, send: { bundle, _ in try await self.send(bundle) }, stage: { bundle, _ in try await self.stage(bundle) },
        resume: { try await self.resume($0) }, cached: { await self.packed[$0] }, save: { await self.save($0, $1) })
    }
  }

  @Test func activeBatcherReadsTheSamePinnedOwnerBeforeSendingAndRetryReusesTheCiphertext() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 2_097_167), owner = RawOwner(source), transport = TransferIO()
    let value = try entry(source)
    let first = BackendArrivalBatcher(subject: Self.subject, deviceId: Self.device,
      ports: transport.ports(owner: owner, length: source.length), originalContent: fixture.content)
    await transport.failingNextSend()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await first.pack([value], known: []) }
    let sealed = await transport.staged
    #expect(sealed.count == 1)
    await owner.resetReads()
    let retry = BackendArrivalBatcher(subject: Self.subject, deviceId: Self.device,
      ports: transport.ports(owner: owner, length: source.length), originalContent: fixture.content)
    let packed = try await retry.pack([value], known: [])
    #expect(await owner.reads.isEmpty)
    #expect(packed.first?.versionId == value.versionId && packed.first?.rawSha256 == value.rawSha256)
    #expect(await transport.bundles.count == 1)
    for bundle in await transport.bundles { #expect(bundle.ciphertext == sealed[bundle.descriptor.bundleId]?.ciphertext) }
    try await fixture.close()
  }

  @Test func aLargeSourceMismatchSendsNoEarlySliceBeforeTheWholeOriginalWasVerified() async throws {
    let fixture = try Fixture(), source = Synthetic(length: Int64(CloudArrivalBundle.maximumFileSliceBytes) + 29)
    let owner = RawOwner(source), transport = TransferIO(), value = try entry(source)
    await owner.corrupting(at: source.length - 1)
    let packer = BackendArrivalBatcher(subject: Self.subject, deviceId: Self.device,
      ports: transport.ports(owner: owner, length: source.length), originalContent: fixture.content)
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await packer.pack([value], known: []) }
    let staged = await transport.staged, sent = await transport.bundles
    #expect(staged.isEmpty && sent.isEmpty)
    try await fixture.close()
  }

  @Test func theCompatibleLegacyBatcherNeedsNoPinnedProviderAndKeepsItsExistingRoute() async throws {
    let source = Synthetic(length: 277), owner = RawOwner(source), transport = TransferIO(), value = try entry(source, storage: .brain)
    await transport.completedSource()
    let packer = BackendArrivalBatcher(subject: Self.subject, deviceId: Self.device, ports: transport.ports(owner: owner, length: source.length))
    let result = try await packer.pack([value], known: [])
    #expect(result.count == 1 && result[0].versionId == value.versionId && !result[0].slices.isEmpty)
    #expect(await owner.reads.count > 0)
  }

  @Test func aBatcherCannotSealAnOriginalFromADifferentAccountAdapter() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 151), owner = RawOwner(source), transport = TransferIO()
    let packer = BackendArrivalBatcher(subject: Self.other, deviceId: Self.device,
      ports: transport.ports(owner: owner, length: source.length), originalContent: fixture.content)
    await #expect(throws: ArrivalFailure.identityMismatch) { _ = try await packer.pack([self.entry(source)], known: []) }
    #expect(await owner.reads.isEmpty)
    #expect(await transport.staged.isEmpty)
    try await fixture.close()
  }

  @Test func stoppedSourceAdaptersRefuseBeforePullingTheUnderlyingOwner() async throws {
    let fixture = try Fixture(), underlying = Source()
    let route = fixture.content.source(over: underlying, accountRead: {})
    await fixture.content.stop()
    await #expect(throws: CancellationError.self) { _ = try await self.collect(route) }
    #expect(await underlying.snapshotReads == 0)
    #expect(await underlying.fallbackReads == 0)
    try await fixture.close()
  }

  @Test func aRestrictedCallerIsRefusedBeforeAnyAuthoredPartitionOrOwnerInventoryRead() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 89), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner), underlying = Source()
    try await fixture.content.registerAuthored(entry: value, original: original)
    let route = fixture.content.source(over: underlying, accountRead: { throw ArrivalFailure.unavailable })
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await self.collect(route) }
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await route.read(entry: value, offset: .zero, maximumBytes: 1) }
    #expect(await underlying.snapshotReads == 0)
    #expect(await underlying.fallbackReads == 0)
    try await fixture.close()
  }

  @Test func wakingAProtectedAuthoredSourceDoesNotOpenItsLockedRootOrBlockOrdinarySources() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 167), owner = RawOwner(source)
    let secret = try entry(source), ordinary = try entry(source, record: "ordinary", kind: "rules", storage: .brain)
    for value in [secret, ordinary] {
      let original = try await pin(fixture, value, owner)
      try await fixture.content.registerAuthored(entry: value, original: original)
    }
    let before = await fixture.keys.calls.count
    let changes = await fixture.policy.changes.count
    await fixture.keys.lock()
    try await fixture.content.replayAuthored()
    #expect(await fixture.keys.calls.count == before)
    let replay = Array((await fixture.policy.changes).dropFirst(changes))
    #expect(Set(replay) == ["ai-settings", "rules"])
    try await fixture.close()
  }

  private final class OutsideProbe: Sendable {
    let calls = Mutex([String]())
    func hit(_ name: String) { calls.withLock { $0.append(name) } }
  }
  private struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    let probe: OutsideProbe
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      probe.hit("http")
      throw ArrivalFailure.unavailable
    }
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse {
      probe.hit("identity-http")
      throw ArrivalFailure.unavailable
    }
  }
  private struct NoLocalKeys: CloudSecretsLocalKeyPort {
    let probe: OutsideProbe
    func read() throws -> CloudSecretsLocalKey? { probe.hit("local-key-read"); throw ArrivalFailure.unavailable }
    func saveVerified(_ key: CloudSecretsLocalKey) throws { probe.hit("local-key-save"); throw ArrivalFailure.unavailable }
    func archive(_ key: CloudSecretsLocalKey) throws { probe.hit("local-key-archive"); throw ArrivalFailure.unavailable }
    func archived(epoch: Int) throws -> CloudSecretsLocalKey? { probe.hit("local-key-history"); throw ArrivalFailure.unavailable }
    func seenCloudEpoch() throws -> Int? { probe.hit("local-key-seen"); throw ArrivalFailure.unavailable }
    func saveSeenCloudEpoch(_ epoch: Int) throws { probe.hit("local-key-epoch"); throw ArrivalFailure.unavailable }
  }
  private struct AccountFixture: Sendable {
    let directory: URL
    let context: BackendArrivalComposition.AttachmentContext
    let probe: OutsideProbe
    init(enabled: Bool = true, entitled: Bool = true, formats: [String] = ["td-bundle-2", "td-index-2"]) throws {
      let directory = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g5-account-" + UUID().uuidString)
      self.directory = directory
      let probe = OutsideProbe()
      self.probe = probe
      let origin = try #require(URL(string: "https://g5.test/v1"))
      let config = try CloudAccountConfiguration(baseURL: origin, issuer: "https://g5.test/auth/v1",
        websiteStartURL: try #require(URL(string: "https://g5.test/start")), storeAuthURL: try #require(URL(string: "https://g5.test/auth/v1")),
        publishableKey: "synthetic-public", deviceLabel: "Synthetic G5", appVersion: "fixture", environment: .fixture)
      let identity = BackendCloudAccountIdentity(configuration: config,
        store: .init(read: { nil }, write: { _ in probe.hit("identity-save"); throw ArrivalFailure.unavailable },
          remove: { probe.hit("identity-remove"); throw ArrivalFailure.unavailable }), http: NoHTTP(probe: probe))
      let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
      let device = CloudDeviceRegistration(deviceId: ArrivalG5Tests.device, label: "Synthetic G5", platform: .macos,
        appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
      let subject = CloudSubject(issuer: config.issuer, sub: ArrivalG5Tests.subject)
      let capabilities = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
        enabled: enabled, storageEntitled: entitled, formats: formats, maxPartBytes: .init(1024), maxParts: 100,
        transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2, controlBodyBytes: 4096,
        storageLimitBytes: .init(10_000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      let transport = try CloudArrivalTransport(endpoint: .init(base: origin, environment: .test, objectHosts: ["g5.test"]),
        subject: subject, auth: identity, http: NoHTTP(probe: probe))
      let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
        sessionId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", capabilities: capabilities, transport: transport,
        brain: { _ in probe.hit("brain-root"); throw ArrivalFailure.unavailable }, local: NoLocalKeys(probe: probe),
        approved: { probe.hit("key-approval"); throw ArrivalFailure.unavailable })
      let records = BackendArrivalComposition.Records(resolve: { _, _ in probe.hit("record-source"); throw ArrivalFailure.unavailable },
        current: { true }, keyEpoch: { probe.hit("record-epoch"); throw ArrivalFailure.unavailable }, disposition: { _ in .required })
      let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: directory,
        transport: transport, unlock: unlock, records: records)
      context = .init(subject: subject.sub, device: device, directory: directory, capabilities: capabilities,
        transport: transport, engine: engine, lifetime: .init(), current: { true })
    }
    func close() async throws {
      context.lifetime.invalidate()
      await context.engine.stop()
      await context.transport.stop()
      if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
  }

  @Test(arguments: [0, 1, 2])
  func disabledFreeAndUnsupportedContextsRefuseBeforeAnyOwnerOrKeyIO(mode: Int) async throws {
    let fixture = try AccountFixture(enabled: mode != 0, entitled: mode != 1,
      formats: mode == 2 ? ["td-bundle-2"] : ["td-bundle-2", "td-index-2"])
    await #expect(throws: ArrivalFailure.featureDisabled) { _ = try await BackendArrivalOriginalContent.attach(fixture.context) }
    #expect(fixture.probe.calls.withLock { $0 }.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    try await fixture.close()
  }

  @Test func activeContextWithoutTheEngineReceiveStageIsUnavailableRatherThanAnEmptyOwner() async throws {
    let fixture = try AccountFixture()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await BackendArrivalOriginalContent.attach(fixture.context) }
    #expect(fixture.probe.calls.withLock { $0 }.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    try await fixture.close()
  }

  @Test func disabledLegacyDiscoveryDoesNotConstructTheContentGraphOrProbeAnotherServiceRoute() async throws {
    let fixture = try AccountFixture()
    let composition = BackendArrivalComposition(transport: fixture.context.transport, current: { true }, makeEngine: { _, _ in
      fixture.probe.hit("content-graph")
      return fixture.context.engine
    })
    #expect(try await composition.discover() == .legacy)
    #expect(fixture.probe.calls.withLock { $0 }.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    await composition.stop()
    try await fixture.close()
  }

  @Test func retainingAndRegisteringOriginalsNeverManufactureMeasuredTransportEvents() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 83), owner = RawOwner(source)
    let samples = Box([ArrivalTransferSample]()), calls = Box(0)
    let transport = ArrivalSenderTransport(start: { _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      put: { _, _, _, _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      initialTicket: { _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      status: { _, _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      tickets: { _, _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      finish: { _, _ in calls.value.withLock { $0 += 1 }; throw ArrivalFailure.unavailable })
    let sender = try CloudArrivalSender(account: Self.subject, journal: CloudArrivalJournal(directory: fixture.root.appendingPathComponent("send")),
      transport: transport, pump: ArrivalTransferPump())
    let token = await sender.arrivalObserveTransfers { sample in samples.value.withLock { $0.append(sample) } }
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    await sender.arrivalRemoveTransferObserver(token)
    #expect(samples.value.withLock { $0 }.isEmpty)
    #expect(calls.value.withLock { $0 } == 0)
    try await fixture.close()
  }

  @Test func theExistingAIToolBoundaryRefusesBeforeAnyManualOriginalOrBinOwnerRead() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 43), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    let calls = Box([String]())
    let manual = BackendArrivalComposition.ManualAccess(contents: {
      calls.value.withLock { $0.append("contents") }
      return []
    }, open: { _, _ in
      calls.value.withLock { $0.append("open") }
      return try await fixture.content.read(original, offset: 0, maximumBytes: 43)
    })
    let coordinator = BackendArrivalW8Delete(subject: Self.subject, deviceId: Self.device, lifetime: fixture.lifetime,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { calls.value.withLock { $0.append("owners") }; return [:] },
        manuals: { calls.value.withLock { $0.append("manuals") }; return [manual] },
        history: { _, _ in calls.value.withLock { $0.append("history") }; throw ArrivalFailure.unavailable },
        publish: { _, _ in throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Synthetic G5" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.open(value.recordId, version: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.putBack("synthetic-group", projectId: nil, allowBin: false) }
    #expect(calls.value.withLock { $0 }.isEmpty)
    await coordinator.stop()
    try await fixture.close()
  }

  @Test func sourceRegistrationDoesNotGiveAnyAttachmentAnAIToolOrManualBinCapability() async throws {
    let fixture = try Fixture(), source = Synthetic(length: 41), owner = RawOwner(source)
    let value = try entry(source), original = try await pin(fixture, value, owner)
    try await fixture.content.registerAuthored(entry: value, original: original)
    let contribution = BackendArrivalComposition.Attachment(id: "g5-source", sourceKinds: [value.kind],
      source: fixture.content.source(over: Source(), accountRead: {}))
    let access = BackendDeckToolsAppAccess(caller: { _ in throw ArrivalFailure.unavailable },
      knownFolder: { _, _ in throw ArrivalFailure.unavailable }, session: { _, _ in throw ArrivalFailure.unavailable },
      runnableProject: { _, _ in throw ArrivalFailure.unavailable }, rpc: { _ in throw ArrivalFailure.unavailable },
      authorize: { _, _, _, _, _, _ in throw ArrivalFailure.unavailable }, record: { _, _, _, _ in throw ArrivalFailure.unavailable })
    #expect(contribution.manual == nil)
    #expect(try await contribution.tools(access).isEmpty)
    #expect(contribution.removal == nil)
    try await fixture.close()
  }
}
