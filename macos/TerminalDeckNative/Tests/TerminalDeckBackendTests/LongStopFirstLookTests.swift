import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec 2026 (MacBook; notes/review-20261212/final2/SYNC-WRITES.md, part 11): what an owner DOES at its first start after it stood
/// still for long. The project-folder state was set aside on 14 Dec, 26,000 packs of the Mac mini (up to 25 Nov) still wait in the
/// Cloud, and the owner no longer knows which files he deleted or moved here. Fixture folders only.
private actor HoldOutbox: CloudOutboxPort {
  private(set) var order: [String] = []
  func hold(domains: Set<String>) async { order.append("hold " + domains.sorted().joined()) }
  func takeAgain(domains: Set<String>) async { order.append("take " + domains.sorted().joined()) }
  func register(adapter: any CloudDomainAdapter) async throws { order.append("register") }
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt { throw CloudFailure.unavailable }
  func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
  func flush() async throws -> [CloudReceipt] { [] }
  func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
  func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func pull() async throws -> [CloudImportReceipt] { [] }
  func setPaused(_ paused: Bool) async throws {}
}

private extension BackendCloudFolder {
  func waitingPlacesForTests() throws -> Int64 { try state().first("SELECT COUNT(*) FROM folder_arrived")?.int(0) ?? -1 }
  func seedWaitingPlacesForTests(_ paths: [String], marked: Bool) throws {
    let db = try state(), marks = try deleteState(), at = now()
    try db.transaction {
      for path in paths {
        try db.run("INSERT INTO folder_arrived(path) VALUES (?)", [.text(path)])
        if marked { try marks.putMark(.init(place: path, mark: .notOnThisMac, at: at)) }
      }
    }
  }
  /// A removal of another Mac as the earlier build saved it: to be applied everywhere, at the next look.
  func saveRemovalForTests(_ path: String, at: Int64, mac: String) async throws {
    let current = try #require(try await core().currentVersion(sourceId: CloudFileKind.projectFolders.sourceId, relative: path))
    try CloudFileDeleteRecords.saveHead(in: state(), place: path, version: UUID().uuidString.lowercased(), parents: [current.version], at: at, mac: mac, travel: .olderVersion)
  }
}

/// Takes what a code copy hands over, with the bytes the copy checks, and seals with both keys (every copy has a part that is
/// sealed with the saved-password key).
private actor CodeOutbox: CloudOutboxPort {
  private(set) var sent: [CloudOperation] = []
  func register(adapter: any CloudDomainAdapter) async throws {}
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
    sent += operations
    return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: files.reduce(0) { $0 + $1.bytes }, savedAt: 1)
  }
  func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
  func flush() async throws -> [CloudReceipt] { [] }
  func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
  func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func pull() async throws -> [CloudImportReceipt] { [] }
  func setPaused(_ paused: Bool) async throws {}
}
private struct BothKeys: CloudContentPort {
  func state(storageClass: CloudStorageClass) async -> CloudContentState { .init(available: true, epoch: 1) }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
            codec: CloudContentCodec) async throws -> CloudContentEnvelope {
    .init(v: 1, suite: "fixture", storageClass: storageClass, purpose: purpose, epoch: epoch, blobId: blobId, codec: .identity,
      plainBytes: Int64(bytes.count), nonce: "", ciphertext: bytes.base64EncodedString(), tag: "")
  }
  func open(_ envelope: CloudContentEnvelope) async throws -> Data { throw CloudFailure.unavailable }
}

/// Where a rule must hold something back, the same records are also given without the rule (sent after the fresh start, or to a Mac
/// that never started fresh), and there the opposite must happen: a test that does not reach the rule fails.
@Suite("Cloud: the first look of an owner after a long stop", .serialized)
struct LongStopFirstLookTests {
  typealias U = CloudUpgradeFromShip0220Tests
  typealias Box = CloudLeanFixture.Box
  static let aside = "20261214-010019"
  /// Milliseconds of that moment (UTC), a day before it and a day after it.
  static let asideAt: Int64 = 1_797_210_019_000
  static let before = asideAt - 86_400_000, after = asideAt + 86_400_000

  struct Macs {
    let f: CloudFolderFixture, mini: BackendCloudFolder, book: BackendCloudFolder
    let key = CloudProjectFoldersRules.key(projectId: "project-deck")
    func root(_ mac: String) -> URL { LongStopFirstLookTests.root(f, mac) }
    func write(_ mac: String, _ path: String, _ text: String, at: Int64) throws {
      let url = root(mac).appendingPathComponent(path)
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)], ofItemAtPath: url.path)
    }
    func text(_ mac: String, _ path: String) -> String? {
      (try? Data(contentsOf: root(mac).appendingPathComponent(path))).map { String(decoding: $0, as: UTF8.self) }
    }
    /// What the mini recorded since `cursor`, as a pack the service took at `committedAt`.
    func send(_ cursor: inout String?, committedAt: Int64) async throws {
      let engine = try await mini.core()
      var operations: [CloudOperation] = []
      var next = cursor
      while let change = try await engine.localChange(after: next) { operations.append(change.operation); next = change.cursor }
      try #require(!operations.isEmpty, "the mini recorded nothing: there is no pack to send")
      operations = try await mini.travelOperations(operations)
      let prepared = try await book.validateIncoming(operations, files: [])
      _ = try await book.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(UInt64(f.clock.ms)), committedAt: committedAt))
      cursor = next
    }
  }
  static func root(_ f: CloudFolderFixture, _ mac: String) -> URL { f.base.appendingPathComponent(mac + "/home/Deck", isDirectory: true) }
  static func owner(_ f: CloudFolderFixture, _ mac: String, device: String, setAside: Bool = false, gate: Box<Bool> = Box(true),
                    disk: Box<Int64> = Box(500_000_000_000)) async throws -> BackendCloudFolder {
    let state = f.base.appendingPathComponent(mac + "/data/project-folders"), clock = f.clock
    try FileManager.default.createDirectory(at: root(f, mac), withIntermediateDirectories: true)
    if setAside { try FileManager.default.createDirectory(at: f.base.appendingPathComponent(mac + "/data/project-folders.damaged-" + aside), withIntermediateDirectories: true) }
    let made = try BackendCloudFolder(deviceId: device, folder: f.base.appendingPathComponent(mac + "/data/root"), stateRoot: state, kind: .projectFolders,
      roots: CloudFolderRoots(many: [CloudProjectFoldersRules.key(projectId: "project-deck"): root(f, mac)]),
      everyMacUnderstands: { gate.value }, freeDisk: { disk.value }, now: { clock.ms })
    await made.setDeleteRuleAnnounced { _ in false }
    return made
  }
  /// The mini (never set aside) and the MacBook, whose state started fresh. `read`: the MacBook has had its first Cloud read. His
  /// has not, so nothing of its own is recorded before an arrival; with it, older rules answer first for a file that is here.
  static func macs(_ f: CloudFolderFixture, read: Bool = true) async throws -> Macs {
    let mini = try await owner(f, "a", device: f.deviceA), book = try await owner(f, "b", device: f.deviceB, setAside: true)
    try await mini.markCloudRead()
    if read { try await book.markCloudRead() }
    return .init(f: f, mini: mini, book: book)
  }
  /// A file changed again within a minute waits: without this the mini records nothing the second time.
  static func settleAgain(_ f: CloudFolderFixture, _ mini: BackendCloudFolder) async throws {
    f.clock.advance(120_000)
    try await f.settle(mini)
  }

  @Test func aLegacyRecoveryNameCoversTheWholeSecond() throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let state = f.base.appendingPathComponent("data/project-folders")
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
    #expect(BackendCloudStateAside.boundary(state) == .ordinary)
    for name in ["project-folders.damaged-20261101-000000", "project-folders.damaged-" + Self.aside + "-2", "boot-files.damaged-20270101-000000"] {
      try FileManager.default.createDirectory(at: f.base.appendingPathComponent("data/" + name), withIntermediateDirectories: true)
    }
    #expect(BackendCloudStateAside.boundary(state) == .before(Self.asideAt + 1_000))
  }

  @Test(arguments: [true, false])
  func filesCommittedInTheRecoverySecondUseTheSavedBoundary(precise: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let mini = try await Self.owner(f, "a", device: f.deviceA)
    try await mini.markCloudRead()
    if precise {
      let state = f.base.appendingPathComponent("b/data/project-folders")
      try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
      let at = Date(timeIntervalSince1970: Double(Self.asideAt + 900) / 1000)
      _ = try BackendCloudStateAside.setAside(state, keeping: [Self.root(f, "b")], now: at)
      #expect(BackendCloudStateAside.boundary(state) == .before(Self.asideAt + 901))
    }
    let book = try await Self.owner(f, "b", device: f.deviceB, setAside: !precise)
    try await book.markCloudRead()
    let m = Macs(f: f, mini: mini, book: book)
    var cursor: String?
    try m.write("a", "notes/gone.md", "old", at: f.clock.ms - 60_000)
    try await f.settle(mini)
    try await m.send(&cursor, committedAt: Self.asideAt + 100)
    #expect(m.text("b", "notes/gone.md") == nil)
    #expect(try await book.localMark(path: m.key + "/notes/gone.md") == .notOnThisMac)

    try m.write("a", "notes/new.md", "new", at: f.clock.ms - 60_000)
    try await f.settle(mini)
    try await m.send(&cursor, committedAt: Self.asideAt + (precise ? 901 : 1_000))
    #expect(m.text("b", "notes/new.md") == "new")
    #expect(try await CloudFolderFixture.journal(book).isEmpty)
  }

  @Test func anUnreadableLegacyRecoveryBoundaryKeepsThePackWaiting() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f)
    try m.write("a", "notes/gone.md", "old", at: f.clock.ms - 60_000)
    try await f.settle(m.mini)
    let parent = f.base.appendingPathComponent("b/data")
    let attributes = try FileManager.default.attributesOfItem(atPath: parent.path)
    let permissions = try #require(attributes[.posixPermissions])
    defer { try? FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: parent.path) }
    // Keep search and write access so the fixture can open the state and the engine can prepare the pack.
    try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: parent.path)
    var cursor: String?
    do {
      try await m.send(&cursor, committedAt: Self.before)
      Issue.record("The pack should wait until the recovery boundary can be read")
    } catch let refusal as CloudRecordRefusal {
      #expect(!refusal.operationIds.isEmpty)
    }
    #expect(cursor == nil)
    #expect(m.text("b", "notes/gone.md") == nil)
    #expect(try await CloudFolderFixture.journal(m.book).isEmpty)

    try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: parent.path)
    try await m.send(&cursor, committedAt: Self.before)
    #expect(cursor != nil)
    #expect(m.text("b", "notes/gone.md") == nil)
    #expect(try await m.book.localMark(path: m.key + "/notes/gone.md") == .notOnThisMac)
  }

  // MARK: Project folders: nothing comes in until his Macs agreed

  @Test func afterAFreshStartNothingComesInUntilEveryMacUnderstandsAndThePageSaysSo() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let gate = Box(false), disk = Box<Int64>(500_000_000_000), outbox = HoldOutbox()
    let book = try await Self.owner(f, "b", device: f.deviceB, setAside: true, gate: gate, disk: disk)
    await book.setWhoWaits { gate.value ? [] : ["Mac mini"] }
    try await book.start(outbox: outbox, subjectHash: U.subjectHash, watch: false)
    let domain = CloudFileKind.projectFolders.domain
    #expect(await outbox.order == ["hold " + domain, "register"], "held before it joins")
    #expect(await book.arrivalsWait())
    var page = try await book.coverage().first
    #expect(page?.complete == false && page?.blockedReasons.first?.contains("Mac mini") == true)
    // The mini updated: they come in, unless the disk is low.
    gate.value = true; disk.value = 14_000_000_000; f.clock.advance(61_000)
    #expect(await book.arrivalsWait())
    page = try await book.coverage().first
    #expect(page?.blockedReasons.contains { $0.contains("15 GB free") } == true)
    disk.value = 20_000_000_000; f.clock.advance(61_000)
    #expect(await book.arrivalsWait() == false)
    #expect(await outbox.order.last == "take " + domain)
    // The Cloud is still being read: never "complete".
    page = try await book.coverage().first
    #expect(page?.complete == false)
    await book.stop()
  }

  @Test func aMacThatNeverStartedFreshTakesEverythingAsBefore() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let outbox = HoldOutbox(), mac = try await Self.owner(f, "a", device: f.deviceA, gate: Box(false))
    try await mac.start(outbox: outbox, subjectHash: U.subjectHash, watch: false)
    #expect(await outbox.order == ["register"])
    #expect(await mac.arrivalsWait() == false)
    await mac.stop()
  }

  // MARK: Project folders: what was sent before the fresh start, once it does come in

  @Test func aFileThatIsNotHereIsOnlyListedAndBringBackWritesIt() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f), t = f.clock.ms
    try m.write("a", "notes/deleted-here.md", "old", at: t - 60_000)
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.before)
    try await f.settle(m.book)
    #expect(m.text("b", "notes/deleted-here.md") == nil, "a file he may have deleted does not come back by itself")
    let listed = try await m.book.notHere()
    #expect(listed.map(\.item.name) == ["deleted-here.md"] && listed.first?.mark == .notOnThisMac)
    // And no delete of it goes to his other Macs.
    #expect(!(try await CloudFolderFixture.journal(m.book)).contains { $0.kind == .archive })
    _ = try await m.book.bringBack(listed.map(\.item), to: .thisMac)
    #expect(m.text("b", "notes/deleted-here.md") == "old")
  }

  /// Listed places do not stand in the way: what waits to be written is looked at 2,000 places at a time.
  @Test(arguments: [true, false])
  func aListedFileLeavesNothingWaitingAndALaterVersionStaysListed(old: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f), t = f.clock.ms
    try m.write("a", "notes/large.txt", (0..<9_000).map { String($0 &* 7_919, radix: 36) }.joined(separator: " "), at: t - 60_000)   // several parts
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: old ? Self.before : Self.after)
    try m.write("a", "notes/large.txt", "shorter", at: t - 30_000)
    try await Self.settleAgain(f, m.mini)
    try await m.send(&cursor, committedAt: Self.after)
    try await f.settle(m.book)
    #expect(m.text("b", "notes/large.txt") == (old ? nil : "shorter"))
    #expect(try await m.book.notHere().count == (old ? 1 : 0))
    #expect(try await m.book.waitingPlacesForTests() == 0)
  }

  @Test func twoThousandLocalAbsencesDoNotBlockTheNextArrival() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f)
    let stale = (0..<2_000).map { m.key + "/notes/absent-\($0).md" }
    try await m.book.setControl("oldArrivalsNoted", "1")
    try await m.book.setControl("recoveryBoundaryApplied", "1")
    // An earlier build queued these again when newer versions arrived, after clearing their old-arrival flags.
    try await m.book.seedWaitingPlacesForTests(stale, marked: true)
    try m.write("a", "notes/z-new.md", "new", at: f.clock.ms - 60_000)
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.after)
    try await m.book.look()

    #expect(m.text("b", "notes/z-new.md") == "new")
    #expect(try await m.book.waitingPlacesForTests() == 0)
    let first = try #require(stale.first)
    #expect(try await m.book.localMark(path: first) == .notOnThisMac)
    #expect(try await CloudFolderFixture.journal(m.book).isEmpty)
  }

  @Test func aPlacementPassMovesPastTwoThousandPathsThatStillWait() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f)
    // These paths sort first and still have no local project root when the second pass starts.
    let waiting = (0..<2_000).map { "p0000000000000000/notes/waiting-\($0).md" }
    try await m.book.seedWaitingPlacesForTests(waiting, marked: false)
    try m.write("a", "notes/z-new.md", "new", at: f.clock.ms - 60_000)
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.after)
    #expect(m.text("b", "notes/z-new.md") == nil)
    try await m.book.look()

    #expect(m.text("b", "notes/z-new.md") == "new")
    #expect(try await m.book.waitingPlacesForTests() == 2_000)
  }

  @Test func whatIsSentAfterTheFreshStartArrivesAsBefore() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f)
    try m.write("a", "notes/new.md", "new", at: f.clock.ms - 60_000)
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.after)
    #expect(m.text("b", "notes/new.md") == "new")
    #expect(try await m.book.notHere().isEmpty)
  }

  /// A file of a git checkout: the mini had his version, then another one; he went back to the first here, later.
  /// The first old record equals his file, the second one must not go over it.
  @Test(arguments: [true, false])
  func aSecondOldVersionNeverGoesOverHisNewerFile(old: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f, read: false), t = f.clock.ms, at = old ? Self.before : Self.after
    try m.write("a", "memory/plan.md", "his version", at: t - 600_000)
    try await f.settle(m.mini)
    var cursor: String?
    try m.write("b", "memory/plan.md", "his version", at: t - 60_000)
    try await m.send(&cursor, committedAt: at)
    try m.write("a", "memory/plan.md", "an old version of the mini", at: t - 300_000)
    try await Self.settleAgain(f, m.mini)
    try await m.send(&cursor, committedAt: at)
    // Without the rule no time is compared: his newer file is replaced.
    #expect(m.text("b", "memory/plan.md") == (old ? "his version" : "an old version of the mini"))
  }

  @Test(arguments: [true, false])
  func anOldDeleteNeverTakesHisFile(old: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f, read: false), t = f.clock.ms, at = old ? Self.before : Self.after
    try m.write("a", "notes/kept.md", "same", at: t - 600_000); try m.write("a", "notes/other.md", "other", at: t - 600_000)
    try await f.settle(m.mini)
    var cursor: String?
    try m.write("b", "notes/kept.md", "same", at: t - 600_000); try m.write("b", "notes/other.md", "other", at: t - 600_000)
    try await m.send(&cursor, committedAt: at)
    try await m.mini.storeRemove(m.key + "/notes/kept.md", expecting: BackendCloudBrainMemoryHash.bytes(Data("same".utf8)))
    try await f.settle(m.mini)
    try await m.send(&cursor, committedAt: at)
    #expect(m.text("b", "notes/kept.md") == (old ? "same" : nil))
    #expect(m.text("b", "notes/other.md") == "other")
    #expect(!(try await CloudFolderFixture.journal(m.book)).contains { $0.kind == .archive })
  }

  // MARK: What an earlier build took in and did not finish (the installed one has no hold)

  /// The MacBook as the earlier build left it: the pack is in the app's own copy, not in his folder (the disk was full then).
  private static func halfPlaced(_ f: CloudFolderFixture, _ mini: BackendCloudFolder, his: () throws -> Void, then: () async throws -> Void) async throws {
    let disk = Box<Int64>(500_000_000_000), earlier = try await owner(f, "b", device: f.deviceB, disk: disk)
    let engine = try await mini.core()
    var cursor: String?
    func take(disk free: Int64) async throws {
      var operations: [CloudOperation] = []
      while let change = try await engine.localChange(after: cursor) { operations.append(change.operation); cursor = change.cursor }
      try #require(!operations.isEmpty, "the mini recorded nothing: there is no pack to send")
      let prepared = try await earlier.validateIncoming(try await mini.travelOperations(operations), files: [])
      disk.value = free
      _ = try await earlier.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(UInt64(f.clock.ms)), committedAt: before))
      disk.value = 500_000_000_000
    }
    try his()
    if try await mini.core().currentVersion(sourceId: CloudFileKind.projectFolders.sourceId, relative: CloudProjectFoldersRules.key(projectId: "project-deck") + "/notes/plan.md") != nil {
      try await take(disk: 500_000_000_000)
    }
    try await then()
    try await take(disk: 1_000)
    #expect(try await earlier.waitingPlacesForTests() == 1, "left half-way")
  }

  @Test(arguments: [true, false])
  func aDeletedFileLeftHalfWayIsNotWrittenBack(startedFresh: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let mini = try await Self.owner(f, "a", device: f.deviceA); try await mini.markCloudRead()
    let notes = Self.root(f, "a").appendingPathComponent("notes")
    try await Self.halfPlaced(f, mini, his: {}, then: {
      try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
      try Data("old".utf8).write(to: notes.appendingPathComponent("gone.md"))
      try await f.settle(mini)
    })
    let book = try await Self.owner(f, "b", device: f.deviceB, setAside: startedFresh); try await book.markCloudRead()
    // A release that already ran the first migration left a same-second arrival without its old flag.
    try await book.setControl("oldArrivalsNoted", "1")
    try await f.settle(book)
    #expect(FileManager.default.fileExists(atPath: Self.root(f, "b").appendingPathComponent("notes/gone.md").path) == !startedFresh)
    #expect(try await book.notHere().map(\.item.name) == (startedFresh ? ["gone.md"] : []))
    #expect(try await book.waitingPlacesForTests() == 0)
  }

  @Test(arguments: [true, false])
  func aFileEqualToTheAgreedOneIsNotReplacedWithoutComparingTheTimes(startedFresh: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = f.clock.ms, mini = try await Self.owner(f, "a", device: f.deviceA); try await mini.markCloudRead()
    func write(_ mac: String, _ text: String, at: Int64) throws {
      let url = Self.root(f, mac).appendingPathComponent("notes/plan.md")
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: url)
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(at) / 1000)], ofItemAtPath: url.path)
    }
    try write("a", "his version", at: t - 600_000)
    try await f.settle(mini)
    try await Self.halfPlaced(f, mini, his: { try write("b", "his version", at: t - 60_000) }, then: {
      try write("a", "an old version of the mini", at: t - 300_000)
      try await Self.settleAgain(f, mini)
    })
    let book = try await Self.owner(f, "b", device: f.deviceB, setAside: startedFresh); try await book.markCloudRead()
    try await f.settle(book)
    let here = try String(contentsOf: Self.root(f, "b").appendingPathComponent("notes/plan.md"), encoding: .utf8)
    #expect(here == (startedFresh ? "his version" : "an old version of the mini"))
  }

  @Test(arguments: [true, false])
  func anOldDeleteLeftHalfWayDoesNotTakeHisFile(old: Bool) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let m = try await Self.macs(f), t = f.clock.ms
    for mac in ["a", "b"] { try m.write(mac, "notes/kept.md", "same", at: t - 600_000); try m.write(mac, "notes/other.md", "other", at: t - 600_000) }
    try await f.settle(m.mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.before)
    try await m.book.saveRemovalForTests(m.key + "/notes/kept.md", at: old ? Self.before : Self.after, mac: f.deviceA)
    try await f.settle(m.book)
    #expect(m.text("b", "notes/kept.md") == (old ? "same" : nil))
  }

  /// A pack that was being applied when the hold began: kept, written only after the hold.
  @Test func nothingIsWrittenWhileTheKindIsOnHold() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let gate = Box(false), mini = try await Self.owner(f, "a", device: f.deviceA)
    let book = try await Self.owner(f, "b", device: f.deviceB, setAside: true, gate: gate)
    try await mini.markCloudRead(); try await book.markCloudRead()
    try await book.start(outbox: HoldOutbox(), subjectHash: U.subjectHash, watch: false)
    let m = Macs(f: f, mini: mini, book: book)
    try m.write("a", "notes/new.md", "new", at: f.clock.ms - 60_000)
    try await f.settle(mini)
    var cursor: String?
    try await m.send(&cursor, committedAt: Self.after)
    #expect(m.text("b", "notes/new.md") == nil)
    #expect(try await book.waitingPlacesForTests() == 1, "kept")
    gate.value = true
    #expect(await book.arrivalsWait(now: true) == false)
    try await f.settle(book)
    #expect(m.text("b", "notes/new.md") == "new")
    await book.stop()
  }

  // MARK: A long stop without a lost state: no file that vanished meanwhile is taken for a delete of his

  @Test func filesGoneDuringTheStopAreNotSentAsDeletes() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    var mac = try await Self.owner(f, "a", device: f.deviceA)
    try await mac.markCloudRead()
    let notes = Self.root(f, "a").appendingPathComponent("notes")
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    for name in ["a.md", "b.md"] { try Data(name.utf8).write(to: notes.appendingPathComponent(name)) }
    try await f.settle(mac)
    try FileManager.default.removeItem(at: notes.appendingPathComponent("b.md"))
    f.clock.advance(3 * 86_400_000)
    mac = try await Self.owner(f, "a", device: f.deviceA)   // the same state, three days later
    try await f.settle(mac); try await f.settle(mac)
    #expect(!(try await CloudFolderFixture.journal(mac)).contains { $0.kind == .archive })
    #expect(try await mac.notHere().map(\.item.name) == ["b.md"])
  }

  // MARK: Routines and dev processes: an empty state, files here, nothing in the Cloud

  @Test(arguments: [CloudRoutinesRules.inventoryRow, CloudDevProcessRules.inventoryRow])
  func theFirstLookOnlySendsWhatIsHere(row: String) async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let kind = row == CloudRoutinesRules.inventoryRow ? CloudFileKind.routines : .devProcesses, clock = f.clock, gate = Box(false)
    let folder = f.base.appendingPathComponent("a/files")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let name = kind.inventoryRow == CloudRoutinesRules.inventoryRow ? "nightly.md" : CloudDevProcessRules.fileName(projectId: "project-deck")
    try Data("mine".utf8).write(to: folder.appendingPathComponent(name))
    let owner = try BackendCloudFolder(deviceId: f.deviceA, folder: folder, stateRoot: f.base.appendingPathComponent("a/state"), kind: kind,
      everyMacUnderstands: { gate.value }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
    // Not read yet, then read but a Mac has not updated: never "complete" while his file was not sent.
    #expect(try await owner.coverage().first?.complete == false)
    try await owner.markCloudRead()
    try await f.settle(owner)
    #expect(try await owner.coverage().first?.complete == false)
    #expect(try await CloudFolderFixture.journal(owner).isEmpty)
    gate.value = true
    try await f.settle(owner)
    let sent = try await CloudFolderFixture.journal(owner)
    #expect(!sent.isEmpty && sent.allSatisfy { $0.kind == .put })
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [name])
    #expect(try await owner.coverage().first?.complete == true)
  }

  // MARK: Code backup

  /// Another Mac's newer copy of a project this Mac already copied: kept, never written into his folder, and a folder that
  /// lost files is never sent as a delete.
  @Test func codeBackupOnlySendsForAProjectThisMacHasCopied() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let project = f.base.appendingPathComponent("a/Project"), outbox = CodeOutbox(), placed = Box(0)
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    for name in ["kept.md", "removed.md"] { try Data(name.utf8).write(to: project.appendingPathComponent(name)) }
    let content = BothKeys(), key = CloudProjectFoldersRules.key(projectId: "deck"), device = f.deviceA
    func owner() throws -> BackendCloudCodeBackup {
      try BackendCloudCodeBackup(directory: f.base.appendingPathComponent("a/code-backup"), deviceId: device, brain: content, secrets: content,
        outbox: outbox, fetch: { _, _ in throw CloudFailure.unavailable }, projects: { [.init(id: "deck", name: "Deck", folders: [project.path])] },
        roots: { _ in [key: project] }, recover: { _, _, _, _, _ in placed.value += 1 })
    }
    let first = try owner()
    #expect(try await first.sourceInventory().first?.complete == false, "not compared yet: never complete")
    try await first.start()
    let copied = try await first.sourceInventory().first
    #expect(copied?.complete == true, "\(copied?.blockedReasons ?? [])")
    let mine = try #require(await outbox.sent.last { $0.domain == "backup" })
    await first.stop()
    // The long stop: he removes a file; another Mac saved a newer copy meanwhile.
    try FileManager.default.removeItem(at: project.appendingPathComponent("removed.md"))
    let id = UUID().uuidString.lowercased()
    let theirs = CloudOperation(v: 1, opId: id, originDevice: f.deviceB, domain: "backup", entityId: mine.entityId, revision: id, parents: [], kind: .put,
      projectId: mine.projectId, rootId: mine.rootId, source: .init(sourceId: mine.entityId, recordId: id), createdAt: mine.createdAt + 60_000,
      payload: mine.payload, payloadHash: mine.payloadHash)
    let second = try owner()
    let prepared = try await second.validateIncoming([theirs], files: [])
    _ = try await second.applyPrepared(prepared, origin: .init(deviceId: f.deviceB, sequence: .init(UInt64(9))))
    try await second.start()
    #expect(placed.value == 0, "nothing is written into his folder")
    #expect(try FileManager.default.contentsOfDirectory(atPath: project.path) == ["kept.md"])
    let sent = await outbox.sent
    #expect(sent.count == 2 && sent.allSatisfy { $0.kind == .put }, "the second look ran, and sent no delete")
    await second.stop()
  }

  // MARK: Hoot's chats, job chats, drafts and knowledge (I20, I08)

  @Test func theFirstLookOfChatsAndDraftsTakesNothingForADelete() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    try f.write("a/data/hoot/specs/plan.md", "a plan")
    for source in BackendCloudBrainFlow.sources(dataRoot: f.url("a/data"), hootRoot: f.url("a/data/hoot"), projects: [], resolveProject: { _, _ in nil })
      where source.sourceId == "hoot" {
      let engine = try BackendCloudBrainFiles(inventoryRow: "I08", deviceId: f.deviceA, stateRoot: f.url("a/state"), sources: [source])
      let look = try await engine.reconcile()
      #expect(look.journaled == 1 && look.archived == 0)
    }
    #expect(f.exists("a/data/hoot/specs/plan.md"))
  }
}
