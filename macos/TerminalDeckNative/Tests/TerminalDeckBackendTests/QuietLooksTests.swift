import Darwin
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 1 Jan 2027: with nobody working and nothing changed, three looks came back for ever: every project folder walked for AI
/// settings and key files (ten minutes), the project folders (five minutes) and the phones' list (ten minutes).
@Suite("Looks with nothing changed cost next to nothing", .serialized)
struct QuietLooksTests {
  typealias Walk = BackendCloudBrainFilesWalk
  static func folder() throws -> URL {
    let base = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("quiet-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
  }
  static func sources(_ root: URL) -> [BackendCloudBrainFilesSource] {
    let rebuilt = ["**/node_modules/**", "**/.git/**"]
    return [
      .init(sourceId: "a", root: root, include: ["**/CLAUDE.md", ".claude/**", ".mcp.json"], exclude: BackendCloudBrainFilesNames.locks + rebuilt, projection: .archiveOnly("t")),
      .init(sourceId: "b", root: root, include: ["**"], exclude: rebuilt, excludeExecutables: true, projection: .archiveOnly("t")),
      .init(sourceId: "c", root: root, include: ["*/**"], exclude: ["**/*.lock"], binaryBlockedReason: "not text", projection: .archiveOnly("t"))]
  }
  /// What counts: the same files, the same words on the page, the same "may a removal be inferred".
  static func same(_ memory: BackendCloudBrainFilesMemory, _ root: URL, _ note: Comment) {
    for source in sources(root) {
      let plain = Walk.run(source), kept = memory.run(source)
      #expect(kept.files == plain.files && kept.bytes == plain.bytes && kept.blocked == plain.blocked && kept.reliable == plain.reliable, note)
      #expect(kept.files.map { Array($0.utf8) } == plain.files.map { Array($0.utf8) }, note)
      if !source.excludeExecutables, source.binaryBlockedReason == nil {
        let names = memory.run(source, namesOnly: true)
        #expect(names.files == plain.files && names.reliable == plain.reliable && names.blocked == plain.blocked, note)
      }
    }
  }

  @Test func theMemoryAlwaysAnswersAsTheWholeWalk() async throws {
    let root = try Self.folder(); defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default, memory = BackendCloudBrainFilesMemory()
    var random = SystemRandomNumberGenerator()
    let names = ["CLAUDE.md", ".claude", "notes", "a b", "caf\u{e9}", "cafe\u{301}x", "node_modules", "x.lock", ".mcp.json", "deep", "run.sh", "bin.dat"]
    func some() -> String { names.randomElement(using: &random)! }
    func anyFolder() -> String {
      let all = [""] + (fm.enumerator(atPath: root.path)?.compactMap { $0 as? String }.filter { var d: ObjCBool = false; return fm.fileExists(atPath: root.path + "/" + $0, isDirectory: &d) && d.boolValue
        && (try? fm.destinationOfSymbolicLink(atPath: root.path + "/" + $0)) == nil } ?? [])
      return all.randomElement(using: &random)!
    }
    func change() {
      let at = anyFolder(), path = root.path + (at.isEmpty ? "" : "/" + at) + "/" + some()
      switch Int.random(in: 0..<9, using: &random) {
      case 0, 1: try? fm.createDirectory(atPath: path, withIntermediateDirectories: false)
      case 2, 3, 4: try? Data("text \(Int.random(in: 0..<999))".utf8).write(to: URL(fileURLWithPath: path))
      case 5: try? Data([0, 1, 2]).write(to: URL(fileURLWithPath: path))
      case 6: try? fm.removeItem(atPath: path)
      case 7: try? fm.createSymbolicLink(atPath: path, withDestinationPath: Bool.random(using: &random) ? "/usr/share" : root.path + "/notes")
      default:
        if let other = Optional(root.path + "/" + some()), other != path, !path.hasPrefix(other + "/"), !other.hasPrefix(path + "/") { try? fm.moveItem(atPath: other, toPath: path) }
        else { chmod(path, 0o755) }
      }
    }
    for _ in 0..<160 { change() }
    Self.same(memory, root, "first")
    for round in 0..<40 { for _ in 0..<Int.random(in: 1...4, using: &random) { change() }; Self.same(memory, root, "round \(round)") }
    for round in 0..<4 {
      try await Task.sleep(for: .milliseconds(3_200))
      Self.same(memory, root, "still \(round)"); Self.same(memory, root, "still again \(round)")
      #expect(memory.readLast == 0, "nothing changed: no folder is read")
      for _ in 0..<6 { change() }
      Self.same(memory, root, "after still \(round)")
    }
  }

  @Test func oneNewNameReadsOneFolderAndAnUnreadableOneIsSaid() async throws {
    let root = try Self.folder(); defer { chmod(root.path + "/p3/q3", 0o755); try? FileManager.default.removeItem(at: root) }
    for a in 0..<20 { for b in 0..<10 {
      let at = root.appendingPathComponent("p\(a)/q\(b)")
      try FileManager.default.createDirectory(at: at, withIntermediateDirectories: true)
      try Data("rules".utf8).write(to: at.appendingPathComponent("CLAUDE.md"))
    } }
    try await Task.sleep(for: .milliseconds(3_200))
    let memory = BackendCloudBrainFilesMemory(), source = Self.sources(root)[0], now = Date()
    #expect(memory.run(source, now: now).files.count == 200 && memory.readLast == 221)
    #expect(memory.run(source, now: now).files.count == 200 && memory.readLast == 0)
    // Changed bytes in a file: the callers ask the file itself; no folder is read for it.
    let handle = try FileHandle(forWritingTo: root.appendingPathComponent("p1/q1/CLAUDE.md")); try handle.seekToEnd(); try handle.write(contentsOf: Data("more".utf8)); try handle.close()
    #expect(memory.run(source, now: now).bytes == 200 * 5 + 4 && memory.readLast == 0)
    try Data("new".utf8).write(to: root.appendingPathComponent("p7/CLAUDE.md"))
    let found = memory.run(source, now: now)
    #expect(found.files.contains("p7/CLAUDE.md") && found.files.count == 201 && memory.readLast == 1)
    // It changed a moment ago: its times could not tell a second change, so it is read again until it is two seconds old.
    _ = memory.run(source, now: now); #expect(memory.readLast == 1)
    try FileManager.default.removeItem(at: root.appendingPathComponent("p7/CLAUDE.md"))
    #expect(memory.run(source, now: now).files.count == 200)
    chmod(root.path + "/p3/q3", 0)
    let blocked = memory.run(source, now: now)
    #expect(blocked.reliable == false && blocked.files.count == 199 && blocked.blocked == Walk.run(source).blocked)
    chmod(root.path + "/p3/q3", 0o755)
    #expect(memory.run(source, now: now).reliable)
    // After an hour everything is read once more, and a clock that was set back trusts nothing either.
    _ = memory.run(source, now: now.addingTimeInterval(3_601)); #expect(memory.readLast == 221)
    _ = memory.run(source, now: now); #expect(memory.readLast == 221)
  }

  @Test func aFolderThatIsALinkOrGoneIsAnsweredByTheWholeWalk() throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let real = base.appendingPathComponent("real"), link = base.appendingPathComponent("link")
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try Data("x".utf8).write(to: real.appendingPathComponent("CLAUDE.md"))
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    for root in [real, link, base.appendingPathComponent("gone/deep"), real.appendingPathComponent("CLAUDE.md")] { Self.same(.init(), root, "\(root.lastPathComponent)") }
  }

  @Test func onePlainQuestionGivesFoundationsAnswer() throws {
    let base = try Self.folder(); defer { chmod(base.path + "/shut", 0o755); try? FileManager.default.removeItem(at: base) }
    let fm = FileManager.default
    try Data("x".utf8).write(to: base.appendingPathComponent("file"))
    try fm.createDirectory(at: base.appendingPathComponent("shut"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: base.appendingPathComponent("shut/in"))
    try fm.createSymbolicLink(atPath: base.path + "/nowhere", withDestinationPath: "/no/such/place")
    chmod(base.path + "/shut", 0)
    func before(_ path: String) -> String {
      do { return try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeSymbolicLink ? "symbolicLink" : "ordinary" }
      catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return "missing" }
      catch { return "refused" }
    }
    for path in ["", "/file", "/file/below", "/gone", "/gone/below", "/shut", "/shut/in", "/nowhere"].map({ base.path + $0 }) {
      let now = (try? BackendArrivalPaths.diskNode(path)).map { "\($0)" } ?? "refused"
      #expect(now == before(path), "\(path.split(separator: "/").last ?? "")")
    }
  }

  @Test func watchedProjectsAreWalkedWithoutASignEveryHalfHourAndAnEventStillCountsAtOnce() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = UploadQueueCalm1225Tests.Two(f: f)
    try t.write("a", "notes/first.md", Data("first".utf8))
    let a = try await t.owner("a", device: f.deviceA)
    #expect(await a.quietGap == 300_000, "nobody watches yet")
    try await a.start(outbox: UploadQueueCalm1225Tests.Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), watch: true)
    #expect(await a.quietGap == 300_000, "no look has got to its end yet")
    // A file is judged whole only when its own change is three seconds old by the real clock.
    try await Task.sleep(for: .milliseconds(3_300))
    for _ in 0..<4 { await a.lookIfDue(); f.clock.advance(61_000) }
    #expect(await a.quietGap == 1_800_000)
    try t.write("a", "notes/second.md", Data("second".utf8))
    for _ in 0..<100 where try await a.rowsForFixture("folder_seen") < 2 { try await Task.sleep(for: .milliseconds(100)); f.clock.advance(1_000); await a.lookIfDue() }
    #expect(try await a.rowsForFixture("folder_seen") == 2, "the event brings the look, not the half hour")
    await a.stop()
  }

  /// A look that left something for the next one does not wait half an hour for it.
  @Test func aFreshEditOfTheSameSizeAndTimeAndAWaitingArrivalKeepTheFiveMinutes() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = UploadQueueCalm1225Tests.Two(f: f)
    try t.write("a", "notes/first.md", Data("one".utf8))
    let a = try await t.owner("a", device: f.deviceA)
    try await a.start(outbox: UploadQueueCalm1225Tests.Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), watch: true)
    try await Task.sleep(for: .milliseconds(3_300))
    for _ in 0..<4 { try await a.look(); f.clock.advance(61_000) }
    #expect(await a.quietGap == 1_800_000)
    let file = t.project("a").appendingPathComponent("notes/first.md")
    let made = try #require(try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    try Data("two".utf8).write(to: file); try FileManager.default.setAttributes([.modificationDate: made], ofItemAtPath: file.path)
    try await a.look()
    #expect(await a.quietGap == 300_000, "too fresh to judge: the next look has to come")
    let before = try await CloudFolderFixture.journal(a).count
    try await Task.sleep(for: .milliseconds(3_300))
    f.clock.advance(300_000); try await a.look(); f.clock.advance(61_000); try await a.look()
    #expect(try await CloudFolderFixture.journal(a).count == before + 1, "and it travels then")
    #expect(await a.quietGap == 1_800_000)
    // A file from another computer that waits to be placed.
    let db = try BackendCloudBrainFilesDatabase(path: f.base.appendingPathComponent("a/data/project-folders/folder.db").path, engineTables: false)
    try db.run("INSERT INTO folder_arrived(path) VALUES ('p/notes/later.md')")
    #expect(await a.quietGap == 300_000)
    try db.run("DELETE FROM folder_arrived")
    #expect(await a.quietGap == 1_800_000)
    await a.stop()
  }

  /// 1 Jan 2027, his Mac: 21 files "waited", 20 of them exactly as agreed. Every kind of waiting row, and what still waits.
  @Test func aNoteThatNothingWaitsForKeepsNoLookDue() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = UploadQueueCalm1225Tests.Two(f: f), key = t.key + "/"
    for name in ["as agreed", "mine only", "six a day", "busy", "changed"] { try t.write("a", "notes/\(name).md", Data(name.utf8)) }
    let a = try await t.owner("a", device: f.deviceA)
    try await a.start(outbox: UploadQueueCalm1225Tests.Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), watch: false)
    for _ in 0..<3 { try await a.look(); f.clock.advance(61_000) }
    #expect(await a.somethingWaits(at: f.clock.ms) == false)
    let db = try BackendCloudBrainFilesDatabase(path: f.base.appendingPathComponent("a/data/project-folders/folder.db").path, engineTables: false)
    func note(_ name: String) throws {
      try db.run("INSERT OR REPLACE INTO folder_seen(path,bytes,modified,changed_at,sent_at,streak) VALUES (?,999,5,?,0,0)", [.text(key + "notes/" + name), .int(f.clock.ms)])
    }
    func noted(_ name: String) throws -> Bool { try db.first("SELECT 1 FROM folder_seen WHERE path=? AND bytes=999", [.text(key + "notes/" + name)]) != nil }
    // A file that is as agreed, one whose temporary name is gone, one that does not travel, one he keeps on this Mac only.
    try FileManager.default.createSymbolicLink(at: t.project("a").appendingPathComponent("notes/link"), withDestinationURL: URL(fileURLWithPath: "/usr/share"))
    try db.run("INSERT INTO cloud_delete_marks(place,mark,at) VALUES (?,'only-on-this-mac',?)", [.text(key + "notes/mine only.md"), .int(f.clock.ms)])
    for name in ["as agreed.md", "save.tmp", "link", "mine only.md"] {
      try note(name); #expect(await a.somethingWaits(at: f.clock.ms), "\(name)")
      try await a.look()
      let waits = await a.somethingWaits(at: f.clock.ms)
      #expect(try !noted(name), "\(name)"); #expect(!waits, "\(name)")
    }
    // A "gone since" of a place with nothing agreed, and of one that is decided.
    try db.run("INSERT INTO folder_gone(path,since) VALUES (?,1)", [.text(key + "notes/never.md")])
    #expect(await a.somethingWaits(at: f.clock.ms)); try await a.look(); #expect(await a.somethingWaits(at: f.clock.ms) == false)
    // Six versions today: it goes when it was still for an hour, and no look is due for it before.
    try db.run("INSERT OR REPLACE INTO folder_day(path,day,count) VALUES (?,?,6)", [.text(key + "notes/six a day.md"), .int(f.clock.ms / CloudFolderFormat.day)])
    try t.write("a", "notes/six a day.md", Data("the seventh".utf8))
    try await a.look(); #expect(await a.somethingWaits(at: f.clock.ms), "just seen: once more when it is still")
    f.clock.advance(4_000); try await a.look()
    #expect(await a.somethingWaits(at: f.clock.ms + 1_800_000) == false)
    #expect(await a.somethingWaits(at: f.clock.ms + 3_700_000))
    // A file that keeps changing waits for its gap, then it is due.
    for text in ["busy 1", "busy 2"] { try t.write("a", "notes/busy.md", Data(text.utf8)); try await a.look(); f.clock.advance(4_000); try await a.look() }
    #expect(await a.somethingWaits(at: f.clock.ms) == false)
    #expect(await a.somethingWaits(at: f.clock.ms + 61_000))
    // A real change is never taken for an old note.
    let before = try await CloudFolderFixture.journal(a).count
    try t.write("a", "notes/changed.md", Data("new words".utf8))
    try await a.look(); #expect(await a.somethingWaits(at: f.clock.ms))
    f.clock.advance(4_000); try await a.look()
    #expect(try await CloudFolderFixture.journal(a).count == before + 1)
    await a.stop()
  }

  static func setTime(_ file: URL, _ time: timespec) throws {
    var times = [time, time]
    #expect(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
  }
  /// 1 Jan 2027, his Mac: 21 files exactly as agreed waited for ever, one millisecond beside: the walk rounded their time.
  @Test func aTimeAtTheEdgeOfAMillisecondIsTheSameFileAndAnEditInsideItIsSeen() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = UploadQueueCalm1225Tests.Two(f: f), second = Int(f.clock.ms / 1000) - 400_000
    var n = 0
    for ms in [0, 1, 119, 330, 331, 557, 672, 731, 998, 999] { for beside in [-250, -82, -25, -1, 0, 1, 2, 25, 250] {
      let at = ms * 1_000_000 + beside; guard at >= 0 else { continue }
      try t.write("a", "notes/\(n).md", Data("text \(n)".utf8))
      try Self.setTime(t.project("a").appendingPathComponent("notes/\(n).md"), timespec(tv_sec: second + n, tv_nsec: at)); n += 1
    } }
    let a = try await t.owner("a", device: f.deviceA)
    try await a.start(outbox: UploadQueueCalm1225Tests.Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), watch: true)
    try await Task.sleep(for: .milliseconds(3_300))
    for _ in 0..<4 { try await a.look(); f.clock.advance(61_000) }
    let sent = try await CloudFolderFixture.journal(a).count
    #expect(sent == n)
    #expect(await a.somethingWaits(at: f.clock.ms) == false)
    #expect(await a.quietGap == 1_800_000)
    // Entries as the version before saved them: one millisecond beside, either way. Nothing is sent or written anew.
    let db = try BackendCloudBrainFilesDatabase(path: f.base.appendingPathComponent("a/data/project-folders/folder.db").path, engineTables: false)
    for shift in [1, -2] {
      try db.run("UPDATE folder_base SET modified=modified+(?)", [.int(Int64(shift))])
      let before = try db.first("SELECT sum(modified),sum(changed) FROM folder_base")
      for _ in 0..<2 { try await a.look(); f.clock.advance(61_000) }
      let after = try db.first("SELECT sum(modified),sum(changed) FROM folder_base")
      #expect(before?.int(0) == after?.int(0) && before?.int(1) == after?.int(1))
      #expect(try await CloudFolderFixture.journal(a).count == sent)
      #expect(await a.somethingWaits(at: f.clock.ms) == false)
      #expect(await a.quietGap == 1_800_000)
    }
    // Other words of the same length, half a millisecond later: the disk's own change time tells it.
    let file = t.project("a").appendingPathComponent("notes/20.md"); var info = stat(); #expect(lstat(file.path, &info) == 0)
    try Data("TEXT 20".utf8).write(to: file)
    try Self.setTime(file, timespec(tv_sec: info.st_mtimespec.tv_sec, tv_nsec: info.st_mtimespec.tv_nsec + 400_000))
    try await Task.sleep(for: .milliseconds(3_300))
    for _ in 0..<2 { try await a.look(); f.clock.advance(61_000) }
    #expect(try await CloudFolderFixture.journal(a).count == sent + 1)
    await a.stop()
  }

  /// The Reviewer: such an edit that also meets a waiting rule has no note that differs, so the five minutes stay for it.
  @Test func anEditOfTheSameSizeAndTimeThatWaitsByARuleKeepsTheFiveMinutes() async throws {
    let f = try CloudFolderFixture(); defer { f.close() }
    let t = UploadQueueCalm1225Tests.Two(f: f), key = t.key + "/notes/"
    for name in ["one", "two"] { try t.write("a", "notes/\(name).md", Data(name.utf8)) }
    let a = try await t.owner("a", device: f.deviceA)
    try await a.start(outbox: UploadQueueCalm1225Tests.Queue(waiting: 0), subjectHash: String(repeating: "ab", count: 32), watch: true)
    try await Task.sleep(for: .milliseconds(3_300))
    for _ in 0..<4 { try await a.look(); f.clock.advance(61_000) }
    #expect(await a.quietGap == 1_800_000)
    let db = try BackendCloudBrainFilesDatabase(path: f.base.appendingPathComponent("a/data/project-folders/folder.db").path, engineTables: false)
    try db.run("INSERT OR REPLACE INTO folder_day(path,day,count) VALUES (?,?,6)", [.text(key + "one.md"), .int(f.clock.ms / CloudFolderFormat.day)])
    let file = t.project("a").appendingPathComponent("notes/one.md"); var info = stat(); #expect(lstat(file.path, &info) == 0)
    try Data("eno".utf8).write(to: file); try Self.setTime(file, info.st_mtimespec)
    try await Task.sleep(for: .milliseconds(3_300))
    let before = try await CloudFolderFixture.journal(a).count
    try await a.look()
    #expect(try await CloudFolderFixture.journal(a).count == before, "six versions today: it waits")
    #expect(await a.quietGap == 300_000)
    await a.stop()
  }

  @Test func onlyTheAppsOwnDiskIsTrusted() throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    #expect(CloudOwnDisk.holds(base) && !CloudOwnDisk.holds(URL(fileURLWithPath: "/dev")) && !CloudOwnDisk.holds(base.appendingPathComponent("gone")))
  }

  @Test func thePhonesListIsMadeAgainOnlyWhenSomethingMoved() throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    typealias Shelf = BackendCloudShelf
    let marks = base.appendingPathComponent("project-folders/folder.db")
    try FileManager.default.createDirectory(at: marks.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("a".utf8).write(to: marks)
    let before = Shelf.localStamp(base), minute: Int64 = 60_000, now: Int64 = 1_900_000_000_000
    #expect(before == Shelf.localStamp(base) && !before.isEmpty)
    for name in ["sync.sqlite", "sync.sqlite-wal", "shelf.json", "project-folders/picture.png"] { try Data("x".utf8).write(to: base.appendingPathComponent(name)) }
    #expect(before == Shelf.localStamp(base), "the queue and the list's own file are no reason")
    #expect(!Shelf.quietDue(local: before, last: before, lastBuild: now - 10 * minute, now: now))
    #expect(Shelf.quietDue(local: before, last: before, lastBuild: now - 60 * minute, now: now), "once an hour all the same")
    #expect(Shelf.quietDue(local: before, last: before, lastBuild: now + minute, now: now), "a clock set back")
    #expect(Shelf.quietDue(local: before, last: nil, lastBuild: now - 10 * minute, now: now))
    try Data("ab".utf8).write(to: marks)   // a mark of this Mac's own
    #expect(Shelf.localStamp(base) != before && Shelf.quietDue(local: Shelf.localStamp(base), last: before, lastBuild: now - 10 * minute, now: now))
    #expect(Shelf.localStamp(base.appendingPathComponent("gone")) != Shelf.localStamp(base.appendingPathComponent("gone")))
  }
}
