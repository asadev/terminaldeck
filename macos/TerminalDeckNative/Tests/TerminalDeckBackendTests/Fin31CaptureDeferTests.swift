import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("Released capture: changing files wait without stopping other files", .serialized)
struct Fin31CaptureDeferTests {
  typealias F = CloudBrainFilesFixture
  typealias Held = ReleasedChatRoundTests.Held

  /// Test-only interception of the real copy, after capture has hashed the source. No timed writer or production hook.
  /// Only this exact scratch file is changed; unrelated copies are admitted unchanged. The copy goes through `fin31Copy`
  /// for as long as a race runs (macOS 27 allows no delegate on the shared file manager).
  final class CopyRace: @unchecked Sendable {
    /// The race of the moment; the suite runs one test after another.
    private static let holder = NSLock()
    nonisolated(unsafe) private static var running: CopyRace?
    static func run(_ race: CopyRace?) { holder.withLock { running = race } }
    static var current: CopyRace? { holder.withLock { running } }
    static func exchange() {
      let real = #selector(FileManager.copyItem(at:to:)), ours = #selector(FileManager.fin31Copy(at:to:))
      guard let a = class_getInstanceMethod(FileManager.self, real), let b = class_getInstanceMethod(FileManager.self, ours) else { return }
      method_exchangeImplementations(a, b)
    }
    let file: URL
    private let lock = NSLock()
    private var armed = false, count = 0
    private var problem: String?
    init(_ file: URL) { self.file = file }
    func arm() { lock.withLock { armed = true } }
    var changes: Int { lock.withLock { count } }
    var failure: String? { lock.withLock { problem } }
    var latest: Data { lock.withLock { Data("changed during copy \(count)\n".utf8) } }
    func copying(_ source: URL) {
      guard source.standardizedFileURL == file.standardizedFileURL else { return }
      lock.withLock {
        guard armed else { return }
        armed = false; count += 1
        do { try Data("changed during copy \(count)\n".utf8).write(to: file) }
        catch { problem = String(describing: error) }
      }
    }
  }

  static func withRace(_ race: CopyRace, _ body: () async throws -> Void) async throws {
    CopyRace.run(race); CopyRace.exchange()
    defer { CopyRace.exchange(); CopyRace.run(nil) }
    try await body()
    #expect(race.failure == nil)
  }

  /// Existing owner ports, clock, watchers, pass counter and outbox. All files are under the approved fixture root.
  /// The changing Hoot fixture lives under data/cloud, whose events the owner intentionally ignores. Thus only `owed`
  /// can cause its next round: no file event, changed listing, clock deadline or missing watcher can mask a lost retry.
  final class OwnerFixture: Sendable {
    let f: F, data: URL, hoot: URL, state: URL, owner: BackendCloudReleasedChats, race: CopyRace
    let outbox = ReleasedChatRoundTests.Outbox()
    let upload = Held(false), now = Held(ContinuousClock.now)
    let relations = BackendCloudReleasedChatRelations(rows: [], listed: [], state: .init())
    init() throws {
      let f = try F(); self.f = f
      data = f.url("a/data"); hoot = f.url("a/data/cloud/capture-fixture")
      state = f.url("a/data/cloud/" + ReleasedChatRoundTests.subject + "/released-chats")
      try f.write("a/data/cloud/capture-fixture/chat-a.json", "initial busy bytes\n")
      try f.write("a/data/cloud/capture-fixture/chat-z.json", "later chat\n")
      try f.write("a/data/cloud/capture-fixture/media/picture.bin", data: Data([1, 2, 3]))
      try f.write("a/data/chat-outgoing/draft.json", "unsent draft\n")
      try f.write("a/data/cloud/capture-fixture/memory/later.md", "later engine\n")
      race = CopyRace(hoot.appendingPathComponent("chat-a.json"))
      let upload = upload
      owner = try BackendCloudReleasedChats(outbox: outbox, content: ReleasedChatRoundTests.Content(), deviceId: f.deviceA,
        subjectHash: ReleasedChatRoundTests.subject, dataRoot: data, hootRoot: hoot, directory: state,
        ports: .init(homes: { [] }, projects: { [] }, resolveProject: { _, _ in nil }, mayUpload: { upload.value },
          chatCut: { .init(relationships: []) }, isListed: { _, _ in true }), rawArchive: false)
    }
    func start() async throws {
      let now = now
      await owner.setClock { now.value }
      try await owner.start(watch: true)
      await round() // Establish the unchanged listing while capture is gated.
      try await owner.refresh() // Explicitly await the initial work task before enabling capture.
      #expect(await owner.fullPasses == 0)
      upload.value = true
    }
    func round() async {
      await owner.listed([], relations: relations, send: ReleasedChatRoundTests.send)
    }
    func close() async { await owner.stop(); f.close() }
  }

  static func withOwner(_ body: (OwnerFixture, Held<[String]>) async throws -> Void) async throws {
    let fixture = try OwnerFixture(), lines = Held<[String]>([]), stamp = Held<Int64>(9_000_000_000_000)
    CloudSyncDiagnostics.shared.setSink { line in lines.value.append(line) }
    CloudSyncDiagnostics.shared.setClock { stamp.value += 60_001; return stamp.value }
    defer {
      CloudSyncDiagnostics.shared.setSink(nil)
      CloudSyncDiagnostics.shared.setClock { CloudSyncBytes.now() }
    }
    do {
      try await withRace(fixture.race) {
        try await fixture.start()
        try #require(!lines.value.contains { $0.contains("macOS gives no file events") }, "the owed checks require working fixture watchers")
        try await body(fixture, lines)
      }
      await fixture.close()
    } catch { await fixture.close(); throw error }
  }

  @Test func aChangingFileDefersWhileLaterChatsDraftsAttachmentsAndEnginesCaptureAndTheOwnerStaysOwed() async throws {
    try await Self.withOwner { fixture, lines in
      fixture.race.arm()
      await fixture.round()
      #expect(fixture.race.changes == 1)
      let paths = await fixture.outbox.paths()
      #expect(!paths.contains("file/hoot-chat/chat-a.json"))
      #expect(paths.isSuperset(of: ["file/hoot-chat/chat-z.json", "file/hoot-chat/media/picture.bin",
        "file/drafts/outgoing/draft.json", "file/hoot/memory/later.md"]))
      #expect(lines.value.filter { $0 == "cloud sync: chats: 1 busy file captures deferred until the next round" }.count == 1)
      #expect(!lines.value.contains { $0.contains("Cloud app chat capture failed") })
      let before = await fixture.owner.fullPasses
      await fixture.round() // Same lists and clock, working watchers, no relevant file events: the owed retry.
      #expect(await fixture.owner.fullPasses == before + 1)
    }
  }

  @Test func theNextOrdinaryRoundCapturesTheQuietFileOnceAndClearsTheOwedPass() async throws {
    try await Self.withOwner { fixture, _ in
      fixture.race.arm()
      await fixture.round()
      #expect(fixture.race.changes == 1)
      let before = await fixture.owner.fullPasses
      await fixture.round()
      #expect(await fixture.owner.fullPasses == before + 1)
      let operations = await fixture.outbox.sent
      let busy = operations.filter { $0.source.recordId == "file/hoot-chat/chat-a.json" }
      #expect(busy.count == 1)
      let part = try F.part(try #require(busy.first))
      #expect(Data(base64Encoded: part.data) == fixture.race.latest)
      #expect(Set(operations.map(\.opId)).count == operations.count)
      await fixture.round()
      #expect(await fixture.owner.fullPasses == before + 1, "the successful retry clears owed")
      #expect(await fixture.outbox.sent == operations, "quiet files are not queued again")
    }
  }

  @Test func aDeferredFileStaysPresentWithItsRecordedVersionAndParentsUnchanged() async throws {
    let f = try F(); defer { f.close() }
    try f.write("a/notes/a.md", "old recorded bytes\n")
    let engine = try f.notes("a", device: f.deviceA)
    #expect(try await engine.reconcile().journaled == 1)
    let before = try #require(try await engine.fin31Recorded("a.md"))
    let old = try await F.local(engine)
    try f.write("a/notes/a.md", "new bytes before capture\n")
    try f.write("a/notes/z.md", "later\n")
    let race = CopyRace(f.url("a/notes/a.md")); race.arm()
    try await Self.withRace(race) {
      let result = try await engine.reconcile(deferChangingFiles: true)
      #expect(race.changes == 1 && result.deferred == 1 && result.archived == 0 && result.journaled == 1)
      #expect(try await engine.fin31Recorded("a.md") == before)
      let changes = try await F.local(engine, after: old.cursor).operations
      #expect(changes.allSatisfy { $0.kind == .put && $0.source.recordId == "file/notes/z.md" })
      #expect(try f.read("a/notes/a.md") == race.latest)
      let quiet = try await engine.reconcile(deferChangingFiles: true)
      #expect(quiet.deferred == 0 && quiet.journaled == 1 && quiet.archived == 0)
      let new = try await F.local(engine, after: old.cursor).operations
      let busy = try #require(new.first { $0.source.recordId == "file/notes/a.md" })
      #expect(try F.part(busy).parents == [F.part(try #require(old.operations.first)).version])
    }
  }

  @Test func aStrictSnapshotStillFailsOnAChangingFile() async throws {
    let f = try F(); defer { f.close() }
    try f.write("a/notes/a.md", "busy\n"); try f.write("a/notes/z.md", "later\n")
    let engine = try f.notes("a", device: f.deviceA), race = CopyRace(f.url("a/notes/a.md"))
    race.arm()
    try await Self.withRace(race) {
      await #expect(throws: CloudFailure.versionChanged) { _ = try await F.snapshot(engine) }
      #expect(race.changes == 1)
      let after = try await F.local(engine)
      #expect(after.operations.isEmpty)
    }
  }

  @Test func anotherCaptureFailureStillEndsThePassAndIsReported() async throws {
    try await Self.withOwner { fixture, lines in
      // Existing retained-file integrity guard, not a synthetic throw: a corrupt cached copy must still stop capture.
      let hash = try BackendCloudBrainMemoryHash.file(fixture.race.file)
      let retained = fixture.state.appendingPathComponent("I20/retained/" + hash)
      try Data("corrupt retained bytes\n".utf8).write(to: retained)
      await fixture.round()
      let paths = await fixture.outbox.paths()
      #expect(!paths.contains("file/hoot-chat/chat-z.json") && !paths.contains("file/drafts/outgoing/draft.json"))
      #expect(!paths.contains("file/hoot/memory/later.md"))
      #expect(lines.value.contains { $0.contains("Cloud app chat capture failed: checksumMismatch") })
      #expect(!lines.value.contains { $0.contains("busy file captures deferred") })
    }
  }

  @Test func aDeferredFileDoesNotSetRemainingOrSpinTheSamePass() async throws {
    let f = try F(); defer { f.close() }
    try f.write("a/notes/a.md", "busy\n")
    let engine = try f.notes("a", device: f.deviceA), race = CopyRace(f.url("a/notes/a.md"))
    race.arm()
    try await Self.withRace(race) {
      let result = try await engine.reconcile(limit: 1, deferChangingFiles: true)
      #expect(result.deferred == 1 && !result.remaining && result.journaled == 0)
    }
    try await Self.withOwner { fixture, _ in
      fixture.race.arm()
      await fixture.round()
      #expect(fixture.race.changes == 1)
      #expect(await fixture.owner.fullPasses == 1, "deferral alone cannot request another pass")
      #expect(!(await fixture.outbox.paths()).contains("file/hoot-chat/chat-a.json"), "no second bounded batch captured it")
    }
  }
}

private extension BackendCloudBrainFiles {
  /// As in CloudBrainFilesTests: read the fixture's real database from the engine's actor.
  func fin31Recorded(_ path: String) throws -> [String]? {
    guard let row = try database().first("SELECT version,parents,hash,archived,pending FROM files WHERE source_id='notes' AND path=?", [.text(path)]) else { return nil }
    return [row.text(0), row.text(1), row.text(2), String(row.int(3)), String(row.int(4))]
  }
}

extension FileManager {
  /// Stands in for `copyItem(at:to:)` while a race runs: the file changes first, then the real copy is made.
  @objc dynamic fileprivate func fin31Copy(at source: URL, to target: URL) throws {
    Fin31CaptureDeferTests.CopyRace.current?.copying(source)
    try fin31Copy(at: source, to: target)
  }
}
