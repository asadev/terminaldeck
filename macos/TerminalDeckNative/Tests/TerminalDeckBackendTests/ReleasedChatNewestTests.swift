import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 1 Jan 2027: 1,717 whole copies of saved chats (6.4 GB, one chat 491 times) waited to go up. A chat of a working session is
/// recorded now and then, and of the versions that wait here only the newest goes up.
@Suite("Released chats: only the newest waiting save of a chat goes up", .serialized)
struct ReleasedChatNewestTests {
  static let hash = String(repeating: "ab", count: 32)
  /// The upload queue: the same record with other content is refused, as the real one does.
  actor Outbox: CloudOutboxPort {
    private(set) var sent: [CloudOperation] = []
    var refuse = false
    func setRefuse(_ value: Bool) { refuse = value }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
      if refuse { throw CloudFailure.unavailable }
      for op in operations { if let old = sent.first(where: { $0.opId == op.opId }), old != op { throw CloudFailure.idReused } }
      for op in operations where !sent.contains(where: { $0.opId == op.opId }) { sent.append(op) }
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1)
    }
    func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? { 0 }
    func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
    func flush() async throws -> [CloudReceipt] { [] }
    func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
    func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
    func register(adapter: any CloudDomainAdapter) async throws {}
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func pull() async throws -> [CloudImportReceipt] { [] }
    func setPaused(_ paused: Bool) async throws {}
  }
  final class Clock: @unchecked Sendable {
    private let lock = NSLock(); private var held = Int64(Date().timeIntervalSince1970 * 1000)
    var now: Int64 { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
  }
  /// Every save is recorded at once (the backlog of 31 Dec), unless a pace is given.
  static func pace(minimum: Int64 = .max) -> BackendCloudBrainFilesPace {
    var made = BackendCloudReleasedChats.chatPace; made.minimumBytes = minimum; return made
  }
  static func engine(_ f: CloudBrainFilesFixture, _ machine: String, device: String, pace: BackendCloudBrainFilesPace? = Self.pace(),
    clock: Clock = Clock()) throws -> BackendCloudBrainFiles {
    try BackendCloudBrainFiles(inventoryRow: "I20", deviceId: device, stateRoot: f.url(machine + "/state"),
      sources: [.init(sourceId: "session-chats", root: f.url(machine + "/chats"), include: ["**"], exclude: BackendCloudBrainFilesNames.locks,
        projection: .createOnly(transform: nil))], pace: pace, now: { clock.now })
  }
  static func pump(_ engine: BackendCloudBrainFiles, _ outbox: Outbox) throws -> BackendCloudBrainFilesPump {
    try .init(engine: engine, outbox: outbox, subjectHash: hash)
  }
  /// A chat of `count` messages, each about 1 KB.
  static func chat(_ count: Int) -> Data { Data((0..<count).map { "message \($0) " + String(repeating: "x", count: 1000) + "\n" }.joined().utf8) }
  static func save(_ f: CloudBrainFilesFixture, _ engine: BackendCloudBrainFiles, _ count: Int, path: String = "a/chats/t/chat-codex.json") async throws {
    try f.write(path, data: chat(count))
    #expect(try await engine.reconcile().journaled == 1)
  }
  /// The versions that went up, in order, with how many pieces of each and what they hold.
  static func versions(_ sent: [CloudOperation]) throws -> [(version: String, parents: [String], pieces: Int, whole: Bool, bytes: Data)] {
    var order: [String] = [], parts: [String: [CloudBrainMemoryPart]] = [:]
    for op in sent where op.kind == .put {
      let part = try CloudBrainFilesFixture.part(op)
      if parts[part.version] == nil { order.append(part.version) }
      parts[part.version, default: []].append(part)
    }
    return order.map { version in
      let all = parts[version]!.sorted { $0.index < $1.index }
      return (version, all[0].parents, all.count, all.count == all[0].count, Data(all.flatMap { Data(base64Encoded: $0.data) ?? Data() }))
    }
  }
  static func one(_ f: CloudBrainFilesFixture, _ query: String) throws -> Int64 {
    try BackendCloudBrainFilesDatabase(path: f.url("a/state/state.db").path).first(query)?.int(0) ?? -1
  }

  @Test func ofFortyWaitingSavesOneGoesUpAndAnotherMacTakesItWithoutAConflict() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let a = try Self.engine(f, "a", device: f.deviceA), outbox = Outbox(), pump = try Self.pump(a, outbox)
    let b = try Self.engine(f, "b", device: f.deviceB)
    try await Self.save(f, a, 40); try await pump.handOverAvailable()
    let first = await outbox.sent
    _ = try await CloudBrainFilesFixture.apply(b, first, device: f.deviceA)
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(40))
    for count in 41...80 { try await Self.save(f, a, count) }
    try await pump.handOverAvailable()
    let sent = await outbox.sent, all = try Self.versions(sent)
    #expect(all.count == 2 && all.allSatisfy(\.whole), "the first and the newest, nothing between")
    #expect(all[1].bytes == Self.chat(80))
    #expect(all[1].parents.first == all[0].version && all[1].parents.count == 3, "it follows the version that went up last")
    let receipt = try await CloudBrainFilesFixture.apply(b, Array(sent.dropFirst(first.count)), device: f.deviceA)
    #expect(receipt.results.allSatisfy { $0.status == .applied })
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(80))
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.url("b/state/conflicts").path).isEmpty)
    // Nothing of his is gone, and one can see what was left out.
    #expect(try f.read("a/chats/t/chat-codex.json") == Self.chat(80))
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.url("a/state/retained").path).count == 41)
    #expect(try Self.one(f, "SELECT count(*) FROM journal") == 41)
    #expect(try Self.one(f, "SELECT count(*) FROM replaced r JOIN journal j ON j.seq=r.seq AND j.version=r.version WHERE r.by_version='\(all[1].version)'") == 39)
    #expect(await a.takePutAside() == 39)
    // A saved copy made now builds the same records, and nothing more goes up.
    for op in try await CloudBrainFilesFixture.snapshot(a).operations { #expect(sent.contains(op)) }
    try await pump.handOverAvailable()
    #expect(await outbox.sent.count == sent.count)
    // The next save goes up as ever.
    try await Self.save(f, a, 81); try await pump.handOverAvailable()
    #expect(try Self.versions(await outbox.sent).last?.parents == [all[1].version])
  }

  @Test func aVersionThatIsGoingUpIsFinishedFirst() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let a = try Self.engine(f, "a", device: f.deviceA), outbox = Outbox(), pump = try Self.pump(a, outbox)
    try await Self.save(f, a, 200)
    #expect(try await pump.drainOnce(limit: 2) == 2)
    for count in 201...205 { try await Self.save(f, a, count) }
    try await pump.handOverAvailable()
    let all = try Self.versions(await outbox.sent)
    #expect(all.map(\.bytes) == [Self.chat(200), Self.chat(205)] && all.allSatisfy(\.whole))
    #expect(all[1].parents.contains(all[0].version))
  }

  @Test func aRemovalAClearedChatAndTheOtherFilesKeepWhatStoodBeforeThem() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let a = try Self.engine(f, "a", device: f.deviceA), outbox = Outbox(), pump = try Self.pump(a, outbox)
    // Three saves, removed, back with two saves.
    for count in [50, 51, 52] { try await Self.save(f, a, count) }
    try FileManager.default.removeItem(at: f.url("a/chats/t/chat-codex.json"))
    #expect(try await a.reconcile().archived == 1)
    for count in [53, 54] { try await Self.save(f, a, count) }
    // Another chat: cleared after two saves, and written on.
    for count in [90, 91, 3, 4] { try await Self.save(f, a, count, path: "a/chats/u/chat.json") }
    for count in [100, 60, 35, 20] { try await Self.save(f, a, count, path: "a/chats/w/chat.json") }
    // A job, a draft and a picture's list: every version is wanted.
    for name in ["job.json", "composer-draft.json", "chat.json.pre-media"] {
      for count in [1, 2, 3] { try await Self.save(f, a, count, path: "a/chats/v/" + name) }
    }
    try await pump.handOverAvailable()
    let sent = await outbox.sent
    func bytes(_ path: String) throws -> [Data] { try Self.versions(sent.filter { $0.source.recordId == "file/session-chats/" + path }).map(\.bytes) }
    #expect(try bytes("t/chat-codex.json") == [Self.chat(52), Self.chat(54)])
    let order = sent.filter { $0.source.recordId == "file/session-chats/t/chat-codex.json" }.map(\.kind)
    #expect(order.filter { $0 == .archive }.count == 1 && order.first == .put && order.last == .put, "the removal stays between them")
    #expect(try bytes("u/chat.json") == [Self.chat(91), Self.chat(4)], "the long chat before it was cleared goes up too")
    #expect(try bytes("w/chat.json") == [Self.chat(60), Self.chat(20)], "also when it went in steps, each less than half")
    for name in ["job.json", "composer-draft.json", "chat.json.pre-media"] { #expect(try bytes("v/" + name) == [1, 2, 3].map(Self.chat)) }
  }

  @Test func aNewestCopyThatCannotBeReadNeverReplacesTheLastGoodOne() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let a = try Self.engine(f, "a", device: f.deviceA), outbox = Outbox(), pump = try Self.pump(a, outbox)
    for count in [50, 51, 52, 53] { try await Self.save(f, a, count) }
    try Data("half".utf8).write(to: f.url("a/state/retained/" + BackendCloudBrainMemoryHash.bytes(Self.chat(53))))
    await #expect(throws: (any Error).self) { try await pump.handOverAvailable() }
    #expect(try Self.versions(await outbox.sent).map(\.bytes) == [Self.chat(52)])
  }

  @Test func aStopAtAnyMomentLosesNothingAndSendsNothingTwice() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = Outbox()
    do {
      let a = try Self.engine(f, "a", device: f.deviceA)
      for count in 50...70 { try await Self.save(f, a, count) }
      // The disk refuses in the middle of it: all of it is taken back.
      let db = try BackendCloudBrainFilesDatabase(path: f.url("a/state/state.db").path)
      try db.run("CREATE TRIGGER stop_here BEFORE INSERT ON replaced WHEN NEW.seq=12 BEGIN SELECT RAISE(ABORT,'stop'); END")
      await #expect(throws: (any Error).self) { try await Self.pump(a, outbox).handOverAvailable() }
      #expect(try db.first("SELECT count(*) FROM replaced")?.int(0) == 0 && db.first("SELECT count(*) FROM rejoined")?.int(0) == 0)
      try db.run("DROP TRIGGER stop_here")
      // Put aside, and the app is gone before the upload queue has it.
      await outbox.setRefuse(true)
      await #expect(throws: (any Error).self) { try await Self.pump(a, outbox).handOverAvailable() }
      #expect(try db.first("SELECT count(*) FROM replaced")?.int(0) == 20)
      #expect(await outbox.sent.isEmpty)
    }
    await outbox.setRefuse(false)
    let again = try Self.engine(f, "a", device: f.deviceA)
    try await Self.save(f, again, 71)
    try await Self.pump(again, outbox).handOverAvailable()
    let all = try Self.versions(await outbox.sent)
    #expect(all.map(\.bytes) == [Self.chat(71)] && all[0].whole)
  }

  /// What the queue holds arrives on another Mac, version by version. Nothing may end beside the chat.
  static func arrive(_ f: CloudBrainFilesFixture, _ b: BackendCloudBrainFiles, _ sent: [CloudOperation], after: Int = 0) async throws {
    var versions: [[CloudOperation]] = []
    for op in sent.dropFirst(after) {
      if let last = versions.last?.last, try CloudBrainFilesFixture.part(last).version == CloudBrainFilesFixture.part(op).version { versions[versions.count - 1].append(op) }
      else { versions.append([op]) }
    }
    for one in versions { _ = try await CloudBrainFilesFixture.apply(b, one, device: f.deviceA) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: f.url("b/state/conflicts").path).isEmpty)
  }

  @Test func aSaveTheQueueHasThoughTheCursorWasNotSavedIsNamedToo() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = Outbox(), b = try Self.engine(f, "b", device: f.deviceB)
    let first = try Self.engine(f, "a", device: f.deviceA)
    try await Self.save(f, first, 50); try await Self.pump(first, outbox).handOverAvailable()
    try await Self.save(f, first, 51)
    let db = try BackendCloudBrainFilesDatabase(path: f.url("a/state/state.db").path)
    try db.run("CREATE TRIGGER stop_here BEFORE INSERT ON cursors BEGIN SELECT RAISE(ABORT,'stop'); END")
    await #expect(throws: (any Error).self) { try await Self.pump(first, outbox).handOverAvailable() }
    try db.run("DROP TRIGGER stop_here")
    // The other Mac has the save this Mac does not know it sent.
    try await Self.arrive(f, b, await outbox.sent)
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(51))
    let had = await outbox.sent.count
    let again = try Self.engine(f, "a", device: f.deviceA)
    for count in [52, 53] { try await Self.save(f, again, count) }
    try await Self.pump(again, outbox).handOverAvailable()
    try await Self.arrive(f, b, await outbox.sent, after: had)
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(53))
    #expect(try Self.versions(await outbox.sent).map(\.bytes) == [50, 51, 53].map(Self.chat))
  }

  @Test func anOlderAppPutBackSendsThemAllAndTheOtherMacStillEndsOnTheNewest() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = Outbox(), b = try Self.engine(f, "b", device: f.deviceB)
    let new = try Self.engine(f, "a", device: f.deviceA)
    try await Self.save(f, new, 50); try await Self.pump(new, outbox).handOverAvailable()
    for count in 51...55 { try await Self.save(f, new, count) }
    await outbox.setRefuse(true)
    await #expect(throws: (any Error).self) { try await Self.pump(new, outbox).handOverAvailable() }
    await outbox.setRefuse(false)
    // 0.23.9 knows neither rule nor marks.
    let old = try Self.engine(f, "a", device: f.deviceA, pace: nil)
    try await Self.pump(old, outbox).handOverAvailable()
    try await Self.save(f, old, 56); try await Self.pump(old, outbox).handOverAvailable()
    #expect(try Self.versions(await outbox.sent).map(\.bytes) == (50...56).map(Self.chat))
    try await Self.arrive(f, b, await outbox.sent)
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(56))
  }

  @Test func theNamesOfAVersionStayFew() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = Outbox(), a = try Self.engine(f, "a", device: f.deviceA), b = try Self.engine(f, "b", device: f.deviceB)
    try await Self.save(f, a, 50)
    await outbox.setRefuse(true)
    // The queue refuses for a long time while the chat goes on.
    for count in 51...130 { try await Self.save(f, a, count); _ = try? await Self.pump(a, outbox).handOverAvailable() }
    await outbox.setRefuse(false)
    try await Self.pump(a, outbox).handOverAvailable()
    let all = try Self.versions(await outbox.sent)
    #expect(all.allSatisfy { $0.parents.count <= 64 } && all.count <= 3 && all.last?.bytes == Self.chat(130))
    try await Self.arrive(f, b, await outbox.sent)
    #expect(try f.read("b/chats/t/chat-codex.json") == Self.chat(130))
  }

  @Test func aVersionTheFirstSavedCopyTookAlreadyKeepsItsOwnParents() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let a = try Self.engine(f, "a", device: f.deviceA), outbox = Outbox()
    for count in [50, 51, 52] { try await Self.save(f, a, count) }
    let copy = try await CloudBrainFilesFixture.snapshot(a).operations
    _ = try await outbox.enqueue(copy, files: [])
    try await Self.pump(a, outbox).handOverAvailable()
    #expect(await outbox.sent == copy, "the same records, nothing stuck")
    try await Self.save(f, a, 53); try await Self.pump(a, outbox).handOverAvailable()
    #expect(try Self.versions(await outbox.sent).map(\.bytes) == [Self.chat(52), Self.chat(53)])
  }

  @Test func aBigChatIsRecordedNowAndThenWhenItIsQuietAndAtTheQuit() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let clock = Clock(), start = clock.now, minute: Int64 = 60_000
    let a = try Self.engine(f, "a", device: f.deviceA, pace: Self.pace(minimum: 10_000), clock: clock)
    func save(_ count: Int, at: Int64, path: String = "a/chats/t/chat-codex.json") async throws -> BackendCloudBrainFilesReconcile {
      try f.write(path, data: Self.chat(count))
      try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(start + at) / 1000)], ofItemAtPath: f.url(path).path)
      clock.now = start + at
      return try await a.reconcile()
    }
    #expect(try await save(50, at: 0).journaled == 1, "a new chat at once")
    var recorded = 0
    for step in 1...180 { recorded += try await save(50 + step, at: Int64(step) * 10_000).journaled }
    #expect(recorded == 2, "half an hour of saves every 10 s: every 15 minutes, not 180 times")
    let held = try await save(231, at: 30 * minute + 10_000)
    #expect(held.journaled == 0 && held.lookInMilliseconds == 2 * minute)
    #expect(await a.heldPaths().count == 1)
    clock.now = start + 32 * minute + 10_000
    #expect(try await a.reconcile().journaled == 1, "its turn is over")
    #expect(try await a.reconcile().lookInMilliseconds == nil)
    // The app quits in the middle of a turn.
    #expect(try await save(232, at: 33 * minute).journaled == 0)
    try await a.recordHeld()
    #expect(try Self.one(f, "SELECT count(*) FROM journal") == 5)
    #expect(try await a.reconcile().journaled == 0)
    // Small chats at every save, and a clock set back holds nothing.
    for count in [1, 2, 3] { #expect(try await save(count, at: 33 * minute + Int64(count) * 1000, path: "a/chats/small/chat.json").journaled == 1) }
    #expect(try await save(233, at: 10 * minute).journaled == 1)
  }

  @Test func aWorkingChatDoesNotKeepTheOwnerBusyAndItsEndGoesUpByItself() async throws {
    let base = try ReleasedChatRoundTests.folder(), data = base.appendingPathComponent("data")
    let mac = try ReleasedChatRoundTests.Mac(base, relations: ReleasedChatRoundTests.relations(data: data, sessions: 5, paths: 20, apps: 1))
    var pace = Self.pace(minimum: 10_000); pace.quietMilliseconds = 2_500; pace.everyMilliseconds = 60_000
    await mac.owner.setPace(pace)
    let file = data.appendingPathComponent("session-chats/tab-0/chat.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.chat(50).write(to: file)
    try await mac.start()
    let before = await mac.owner.fullPasses
    for count in 51...110 {
      if count % 2 == 0 { try Self.chat(count).write(to: file, options: .atomic) }
      else {
        // As the app's own chat store does it.
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".hoot-save-" + UUID().uuidString)
        try Self.chat(count).write(to: temporary); #expect(rename(temporary.path, file.path) == 0)
      }
      try await Task.sleep(for: .milliseconds(100))
    }
    let during = await mac.owner.fullPasses - before
    #expect(during <= 8, "sixty saves, \(during) looks")
    func mine() async -> [CloudOperation] { await mac.outbox.sent.filter { $0.source.recordId == "file/session-chats/tab-0/chat.json" } }
    #expect(try Self.versions(await mine()).map(\.bytes) == [Self.chat(50)])
    // No round is asked for: the owner wakes by itself, once.
    for _ in 0..<100 where try Self.versions(await mine()).count < 2 { try await Task.sleep(for: .milliseconds(100)) }
    #expect(try Self.versions(await mine()).map(\.bytes) == [Self.chat(50), Self.chat(110)])
    // Quit in the middle of the next turn: recorded, and it goes up after the next start.
    try Self.chat(111).write(to: file, options: .atomic)
    try await Task.sleep(for: .milliseconds(800))
    await mac.owner.stop()
    let db = try BackendCloudBrainFilesDatabase(path: data.appendingPathComponent("cloud/" + ReleasedChatRoundTests.subject + "/released-chats/I20/state.db").path)
    #expect(try db.first("SELECT count(*) FROM journal WHERE path='tab-0/chat.json'")?.int(0) == 3)
    try? FileManager.default.removeItem(at: base)
  }
}
