import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 15 Dec 2026 (SYNC-WRITES.md, part 10): a code copy takes a whole project folder and the whole history of its repositories.
/// Nothing is sent for a folder that is much larger than what he would want on a phone's hotspot, and that is said.
@Suite("Code backup: a very large folder is not copied by itself", .serialized)
struct CodeBackupLimitTests {
  typealias U = CloudUpgradeFromShip0220Tests
  typealias Box = CloudLeanFixture.Box
  private static func folder() throws -> URL {
    // Not the temporary folder: its path goes through /var, a link, and a code copy never opens a folder through a link.
    let root = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("code-limit/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private static func put(_ root: URL, _ path: String, _ bytes: Int) throws {
    let file = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 65, count: bytes).write(to: file)
  }

  @Test func aFolderIsMeasuredAsItsCopyWouldTakeIt() throws {
    let root = try Self.folder(); defer { try? FileManager.default.removeItem(at: root) }
    try Self.put(root, "app/a.swift", 1_000)
    try Self.put(root, "app/node_modules/big.js", 50_000)   // made again by a build: never copied
    try Self.put(root, "app/.build/x.o", 50_000)
    try Self.put(root, "app/build-cache/area1/x.o", 50_000)
    #expect(try CloudCodeBackupPackage.size(source: root, stopAfter: .max) == 1_000)
    // A repository's history goes with every copy; its settings file is not part of that.
    try Self.put(root, "app/.git/objects/pack/p.pack", 3_000)
    try Self.put(root, "app/.git/config", 7_000)
    #expect(try CloudCodeBackupPackage.size(source: root, stopAfter: .max) == 4_000)
    // A worktree elsewhere packs the same shared history.
    let tree = try Self.folder(); defer { try? FileManager.default.removeItem(at: tree) }
    let own = root.appendingPathComponent("app/.git/worktrees/w")
    try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    try Data("../..\n".utf8).write(to: own.appendingPathComponent("commondir"))
    try Data(("gitdir: " + own.path + "\n").utf8).write(to: tree.appendingPathComponent(".git"))
    try Self.put(tree, "b.swift", 10)
    #expect(try CloudCodeBackupPackage.size(source: tree, stopAfter: .max) == 3_010)
    // Past the limit it stops counting.
    #expect(try CloudCodeBackupPackage.size(source: root, stopAfter: 500) > 500)
  }

  @Test func aFolderOverTheLimitIsNotCopiedAndThePageSaysSo() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project")
    try Self.put(project, "notes.md", 5_000)
    let outbox = CaptureTestOutbox()
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let key = CloudProjectFoldersRules.key(projectId: "big"), lines = Box<[String]>([])
    CloudSyncDiagnostics.shared.setSink { lines.value.append($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    let owner = try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: UUID().uuidString.lowercased(),
      brain: content, secrets: content, outbox: outbox, fetch: { _, _ in throw CloudFailure.unavailable },
      projects: { [.init(id: "big", name: "Big", folders: [project.path])] }, roots: { _ in [key: project] },
      recover: { _, _, _, _, _ in }, limit: { 1_000 })
    try await owner.start()
    await owner.look()
    let sent = await outbox.enqueued.count
    #expect(sent == 0)
    let sources = try await owner.sourceInventory()
    let reasons = sources.first { $0.sourceId == "code-backup" }?.blockedReasons ?? []
    // fix11 C24: the project's name, never its id (screen-taste: names, not codes or ids).
    #expect(reasons.contains { $0.hasPrefix("Code for Big is not copied: more than") }, "\(reasons)")
    #expect(lines.value.filter { $0.contains("code backup: big is not copied") }.count == 1, "said once, not at every look")
    // None of its files was read: no fingerprints were kept.
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("code-backup/hashes").path))
    await owner.stop()
  }

  /// fix11 D15: his D08 (19 Nov, "do not leave files out to fit our caps") replaced the 15 Dec default of 150 MB that
  /// this test asserted; a limit is now only a stricter choice set on this Mac.
  @Test func thereIsNoLimitUnlessOneIsSet() throws {
    let name = "td-code-limit-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(BackendCloudCodeBackup.limit(defaults) == nil)
    defaults.set(2_000, forKey: BackendCloudCodeBackup.limitKey)
    #expect(BackendCloudCodeBackup.limit(defaults) == 2_000_000_000)
  }

  /// fix11 D15: with no cap, a big first copy (here a 2 GB file that takes no room: a sparse one) goes up unless it would
  /// leave this Mac under 15 GB free; then it waits, said once in plain words, and nothing is read. d24: it goes in parts,
  /// so what it needs is one queue's worth (256 MB), not itself whole: with 16 GB free it now goes, with 15.1 GB it waits.
  @Test func aBigFolderWaitsOnlyForRoomOnThisMac() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project")
    try Self.put(project, "notes.md", 5_000)
    let big = project.appendingPathComponent("media/film.mov")
    try FileManager.default.createDirectory(at: big.deletingLastPathComponent(), withIntermediateDirectories: true)
    #expect(FileManager.default.createFile(atPath: big.path, contents: nil))
    let handle = try FileHandle(forWritingTo: big); try handle.truncate(atOffset: 2_000_000_000); try handle.close()
    let outbox = CaptureTestOutbox()
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let key = CloudProjectFoldersRules.key(projectId: "big")
    let owner = try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: UUID().uuidString.lowercased(),
      brain: content, secrets: content, outbox: outbox, fetch: { _, _ in throw CloudFailure.unavailable },
      projects: { [.init(id: "big", name: "Big", folders: [project.path])] }, roots: { _ in [key: project] },
      recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in 15_100_000_000 })
    try await owner.start()
    await owner.look()
    let sent = await outbox.enqueued.count
    #expect(sent == 0)
    let sources = try await owner.sourceInventory()
    let reasons = sources.first { $0.sourceId == "code-backup" }?.blockedReasons ?? []
    #expect(reasons.contains { $0.hasPrefix("Code for Big waits for room on this Mac: about ") && $0.hasSuffix(" GB more free space lets it go up. It goes on by itself.") }, "\(reasons)")
    #expect(!reasons.contains { $0.contains("not copied") || $0.contains("MB would go up") }, "No cap of ours: \(reasons)")
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("code-backup/hashes").path))
    await owner.stop()
  }

  /// A send queue that holds little at once, as the real one does (256 MB), and has what it took once `sent()` ran.
  private actor SmallQueue: CloudOutboxPort {
    private let bound: Int64
    private var held: Int64 = 0
    init(bound: Int64 = 1_000_000) { self.bound = bound }
    private var receipts: Set<String> = []
    private(set) var operations: [CloudOperation] = []
    private(set) var tries = 0
    private var projectFiles: Int64 = 0
    private var refusal: CloudFailure?
    func setProjectFiles(_ bytes: Int64) { projectFiles = bytes }
    func setRefusal(_ failure: CloudFailure?) { refusal = failure }
    func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? {
      if domain == "project-folders" { return projectFiles }
      return countsCopies ? Int64(operations.count - receipts.count) * 1_000 : 0
    }
    /// From here on a copy counts as waiting until `sent()`, as in the real queue.
    private var countsCopies = false
    func countCopies() { countsCopies = true }
    func sent() { held = 0; receipts.formUnion(operations.map(\.opId)) }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
      tries += 1
      if let refusal { throw refusal }
      let incoming = files.reduce(Int64(0)) { $0 + $1.bytes }
      guard held + incoming <= bound else { throw CloudFailure.unavailable }
      held += incoming; self.operations += operations
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: incoming, savedAt: 1)
    }
    func cloudReceipt(operationId: String) async throws -> CloudOperationReceipt? {
      receipts.contains(operationId) ? .init(operationId: operationId, sequence: .init(1), committedAt: nil) : nil
    }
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

  /// d24 (24 Dec): a project (1.8 GB) was handed over whole, refused at every look, and each refused copy stayed: 85 GB.
  /// Now it goes in parts over several looks and restarts, says so in true words, and leaves nothing on the disk.
  @Test func aCopyLargerThanTheSendQueueGoesUpInPartsAndGoesOnAfterARestart() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), state = base.appendingPathComponent("code-backup")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    for index in 0..<8 { try Data(repeating: UInt8(65 + index), count: 200_000).write(to: project.appendingPathComponent("photo-\(index).bin")) }
    let queue = SmallQueue()
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let key = CloudProjectFoldersRules.key(projectId: "big"), device = UUID().uuidString.lowercased()
    func owner() throws -> BackendCloudCodeBackup {
      try BackendCloudCodeBackup(directory: state, deviceId: device, brain: content, secrets: BothKeys(), outbox: queue,
        fetch: { _, _ in throw CloudFailure.unavailable }, projects: { [.init(id: "big", name: "Big", folders: [project.path])] },
        roots: { _ in [key: project] }, recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in nil }, partBytes: 400_000)
    }
    func reasons(_ owner: BackendCloudCodeBackup) async throws -> [String] {
      try await owner.sourceInventory().first { $0.sourceId == "code-backup" }?.blockedReasons ?? []
    }
    func parts() throws -> [String] {
      try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("snapshots").path).filter { !$0.hasSuffix(".json") }
    }
    let first = try owner()
    try await first.start()
    #expect(try await reasons(first) == ["Code for Big is still going up. It goes on by itself."])
    #expect(try parts().isEmpty)
    // The Cloud does not have the last part yet: nothing more is sealed or handed over.
    let before = await queue.operations.count
    #expect(before > 0)
    await first.look()
    #expect(await queue.operations.count == before)
    await first.stop()

    var last = first, looks = 0
    while looks < 10 {
      looks += 1
      await queue.sent()
      last = try owner()
      try await last.start()
      #expect(try parts().isEmpty)
      let said = try await reasons(last)
      await last.stop()
      if said.isEmpty { break }
    }
    #expect(looks < 10)
    let operations = await queue.operations
    #expect(operations.count > before)
    #expect(Set(operations.map(\.opId)).count == operations.count)
    #expect(try FileManager.default.contentsOfDirectory(atPath: state.appendingPathComponent("captures").path).isEmpty)
    // Nothing changed since: nothing is copied again.
    await queue.sent()
    let again = try owner()
    try await again.start()
    #expect(await queue.operations.count == operations.count)
    await again.stop()
  }

  private static func owner(_ base: URL, _ project: URL, _ queue: SmallQueue, freeRoom: @escaping @Sendable () -> Int64? = { nil }, mostItems: Int = 30_000,
                            now: @escaping @Sendable () -> Int64 = { CloudSyncBytes.now() }) throws -> BackendCloudCodeBackup {
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let key = CloudProjectFoldersRules.key(projectId: "big")
    return try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: "6f0f6f0e-3c0a-4b52-9d3b-2d24d24d24d2",
      brain: content, secrets: BothKeys(), outbox: queue, fetch: { _, _ in throw CloudFailure.unavailable },
      projects: { [.init(id: "big", name: "Big", folders: [project.path])] }, roots: { _ in [key: project] },
      recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in freeRoom() }, mostItems: mostItems, now: now)
  }
  private static func lines(_ owner: BackendCloudCodeBackup) async throws -> [String] {
    try await owner.sourceInventory().first { $0.sourceId == "code-backup" }?.blockedReasons ?? []
  }

  /// d24: a copy larger than the send queue starts only when less than 8 MB of project files wait; a small one always goes.
  @Test func aLargeCopyStartsOnlyWhenTheProjectFilesAreUp() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue()
    try Self.put(project, "notes.md", 5_000)
    await queue.setProjectFiles(8_000_000)
    let small = try Self.owner(base, project, queue, freeRoom: { 15_100_000_000 })
    try await small.start()
    #expect(try await Self.lines(small).isEmpty)
    #expect(await queue.operations.count == 1)
    await small.stop()

    // The same folder with a 2 GB film (a sparse file: it takes no room).
    let film = project.appendingPathComponent("film.mov")
    #expect(FileManager.default.createFile(atPath: film.path, contents: nil))
    let handle = try FileHandle(forWritingTo: film); try handle.truncate(atOffset: 2_000_000_000); try handle.close()
    let other = base.appendingPathComponent("fresh")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    let large = try Self.owner(other, project, queue, freeRoom: { 15_100_000_000 })
    try await large.start()
    #expect(try await Self.lines(large) == ["Code for Big waits until your project files are up. It goes on by itself."])
    // A few files of a running session do not hold it: it comes to the next question, this Mac's room.
    await queue.setProjectFiles(7_999_999)
    await large.look()
    let said = try await Self.lines(large)
    #expect(said.count == 1 && said[0].hasPrefix("Code for Big waits for room on this Mac"), "\(said)")
    #expect(await queue.operations.count == 1)
    await large.stop()
  }

  /// d24: more files than one copy's record holds: not started, nothing cloned or read, said once in the log.
  @Test func aFolderWithTooManyFilesIsNotStarted() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(), log = Box<[String]>([])
    CloudSyncDiagnostics.shared.setSink { log.value.append($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    try Self.put(project, "notes.md", 10)
    try Self.put(project, "src/a.swift", 10)
    try Self.put(project, "build-cache/x.o", 10)   // never copied, so never counted
    #expect(try CloudCodeBackupPackage.measure(source: project, stopAfter: .max).items == 3)
    let owner = try Self.owner(base, project, queue, mostItems: 2)
    try await owner.start()
    await owner.look()
    #expect(try await Self.lines(owner) == ["Code for Big has too many files for a copy."])
    #expect(await queue.tries == 0)
    for made in ["hashes", "captures", "snapshots"] {
      #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("code-backup/" + made).path))
    }
    #expect(log.value.filter { $0.contains("code backup: big is not copied, more than 2 files") }.count == 1)
    await owner.stop()
    // Exactly at the bound it goes.
    let enough = try Self.owner(base, project, queue, mostItems: 3)
    try await enough.start()
    #expect(await queue.operations.count == 1)
    await enough.stop()
  }

  /// 31 Dec, row 31: with its project files saved by their own owner, such a folder is copied without them.
  @Test func aFolderWithTooManyFilesGoesWithoutItsProjectFiles() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(), log = Box<[String]>([])
    CloudSyncDiagnostics.shared.setSink { log.value.append($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    for name in ["a.md", "b.md", "c.md"] { try Self.put(project, "notes/" + name, 10) }
    try Self.put(project, "code/a.swift", 10)
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let key = CloudProjectFoldersRules.key(projectId: "big")
    let owner = try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: UUID().uuidString.lowercased(),
      brain: content, secrets: BothKeys(), outbox: queue, fetch: { _, _ in throw CloudFailure.unavailable },
      projects: { [.init(id: "big", name: "Big", folders: [project.path])] }, roots: { _ in [key: project] },
      recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in nil }, mostItems: 3,
      carried: { CloudProjectFoldersRules.carried(in: $0) })
    // They go first: they are the other half of it.
    await queue.setProjectFiles(8_000_000)
    try await owner.start()
    #expect(try await Self.lines(owner) == ["Code for Big waits until your project files are up. It goes on by itself."])
    #expect(await queue.tries == 0)
    await queue.setProjectFiles(0)
    await owner.look()
    #expect(try await Self.lines(owner).isEmpty)
    #expect(await queue.operations.count == 1)
    #expect(log.value.filter { $0.contains("code backup: big holds more than 3 files") }.count == 1)
    #expect(try await Self.whole(owner)?.exclusions == [])
    await owner.stop()
  }
  private static func whole(_ owner: BackendCloudCodeBackup) async throws -> CloudSourceInventory? {
    try await owner.sourceInventory().first { $0.sourceId == "code-backup" }
  }
  /// 31 Dec: a checkout whose history is not whole on this Mac goes as files only, and the page and the tools say so. The
  /// copy itself is up: the line is no reason to wait. An app start later it is still said.
  @Test func aFolderSavedWithoutItsHistoryIsSaid() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue()
    for name in ["a.md", "b.md", "c.md"] { try Self.put(project, "notes/" + name, 10) }
    try Self.put(project, "code/part/a.txt", 10)
    try Self.put(project, "code/part/.git/objects/pack/pack-1.promisor", 0)
    func owner() throws -> BackendCloudCodeBackup {
      let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
      let key = CloudProjectFoldersRules.key(projectId: "big")
      return try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: "6f0f6f0e-3c0a-4b52-9d3b-2d24d24d24d2",
        brain: content, secrets: BothKeys(), outbox: queue, fetch: { _, _ in throw CloudFailure.unavailable },
        projects: { [.init(id: "big", name: "Big", folders: [project.path])] }, roots: { _ in [key: project] },
        recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in nil }, mostItems: 3,
        carried: { CloudProjectFoldersRules.carried(in: $0) })
    }
    let first = try owner()
    try await first.start()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.whole(first)?.exclusions == ["1 folder saved without its history"])
    #expect(try await Self.whole(first)?.complete == true)
    await first.stop()
    let again = try owner()
    #expect(try await Self.whole(again)?.exclusions == ["1 folder saved without its history"])
  }
  /// 1 Jan 2027: an item that cannot be copied safely does not stop the project; the page counts it, the log says its kind and
  /// never its name.
  @Test func anItemThatCannotBeCopiedIsLeftOutCountedAndNotNamed() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(), log = Box<[String]>([])
    CloudSyncDiagnostics.shared.setSink { log.value.append($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    for name in ["good.txt", "RUN-21:11:35Z.log", "RUN-03:48:36Z.log"] { try Self.put(project, name, 10) }
    let owner = try Self.owner(base, project, queue)
    try await owner.start()
    #expect(try await Self.lines(owner).isEmpty)
    #expect(await queue.operations.count == 1)
    let whole = try await Self.whole(owner)
    #expect(whole?.complete == true && whole?.exclusions == ["2 files left out"])
    #expect(log.value.filter { $0.contains("big goes without 2 items that cannot be copied safely: 2 with a name the copy cannot hold") }.count == 1)
    #expect(!log.value.contains { $0.contains("RUN-") })
    await owner.stop()
    // A whole folder that is closed for a while: no new copy, so the last good one stays the newest.
    try Self.put(project, "code/a.swift", 10)
    let code = project.appendingPathComponent("code")
    #expect(chmod(code.path, 0) == 0); defer { _ = chmod(code.path, 0o700) }
    let again = try Self.owner(base, project, queue)
    try await again.start()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.lines(again) == ["Code for Big is waiting: a folder in it could not be read safely. It is tried again by itself."])
    await again.stop()
  }
  @Test func whatTheProjectFoldersCarryIsToldByTheirOwnRule() throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let all = CloudProjectFoldersRules.carried(in: base)
    for path in ["notes/a.md", "README.md", "memory/deep/er/film.mov"] { #expect(all(path), "\(path)") }
    for path in ["code/a.swift", "notes/code/a.swift", ".claude/skills/a.md", "CLAUDE.md", "installers/x.zip"] { #expect(!all(path), "\(path)") }
    // His own list of folders: only those travel, so the rest stays in the copy.
    try Self.put(base, CloudProjectFoldersRules.listFile, 0)
    try Data("notes\n".utf8).write(to: base.appendingPathComponent(CloudProjectFoldersRules.listFile))
    let some = CloudProjectFoldersRules.carried(in: base)
    #expect(some("notes/a.md") && !some("memory/a.md"))
  }
  /// 31 Dec, the review of row 31: a folder named like a half-finished download is never entered by the project folders'
  /// look, and the code copy took its files as saved there. Every file must be in at least one of the two copies.
  @Test func everyFileIsInAtLeastOneOfTheTwoCopies() throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let files = ["README.md", "notes/a.md", "notes/deep/er/film.mov", "Footage/clip.download/movie.mov", "Footage/clip.mov",
      "Book.partial/ch1.txt", "Book/part.one/b.part/c/d.txt", "Film.PART/x.mov", ".hidden/x.txt", "notes/._a", "notes/~$letter.docx",
      "notes/~$folder/a.txt", "notes/half.crdownload", "notes/.DS_Store", "installers/x.zip", "notes/build/out.o", "code/a.swift",
      ".claude/skills/a.md", "notes/.claude/a.md", "CLAUDE.md", ".terminaldeck/roots/one/a.txt", ".terminaldeck/plan.md"]
    for file in files { try Self.put(base, file, 3) }
    let key = CloudProjectFoldersRules.key(projectId: "both")
    func compare() {
      let walk = CloudFolderWalk.run(CloudFolderRoots(many: [key: base]), kind: .projectFolders)
      let carried = CloudProjectFoldersRules.carried(in: base)
      #expect(walk.reliable)
      for file in files { #expect((walk.files[key + "/" + file] != nil) == carried(file), "\(file): the two copies do not agree") }
    }
    compare()
    let carried = CloudProjectFoldersRules.carried(in: base)
    #expect(carried("Footage/clip.mov") && carried("notes/deep/er/film.mov") && carried(".hidden/x.txt"))
    for file in ["Footage/clip.download/movie.mov", "Book.partial/ch1.txt", "Book/part.one/b.part/c/d.txt"] { #expect(!carried(file), "\(file)") }
    // The same with his own list of folders.
    try Data("notes\nFootage\n".utf8).write(to: base.appendingPathComponent(CloudProjectFoldersRules.listFile))
    compare()
  }

  /// d24: a failed copy was cloned, read and sealed again every five minutes. Now after 6 hours, or when the app starts again.
  @Test func aFailedCopyIsNotMadeAgainForSixHours() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(), clock = Box<Int64>(1_000_000)
    try Self.put(project, "notes.md", 5_000)
    await queue.setRefusal(.invalidRequest)
    let owner = try Self.owner(base, project, queue, now: { clock.value })
    try await owner.start()
    #expect(await queue.tries == 1)
    let said = try await Self.lines(owner)
    #expect(said == ["Code for Big is waiting: your Cloud refused its form. It is tried again by itself."])
    // Also when the folder changed, and the page keeps saying why.
    try Self.put(project, "more.md", 100)
    #expect(BackendCloudCodeBackup.pause(after: CloudBackupError.changedDuringRead) == 30 * 60_000, "a folder that changed meanwhile rests shorter")
    clock.value += 6 * 3_600_000 - 1
    await owner.look()
    #expect(await queue.tries == 1)
    #expect(try await Self.lines(owner) == said)
    clock.value += 1
    await owner.look()
    #expect(await queue.tries == 2)
    await owner.stop()
    // The app starts again: tried at once. A full queue is no failure, so the next look goes on.
    await queue.setRefusal(.unavailable)
    let again = try Self.owner(base, project, queue, now: { clock.value })
    try await again.start()
    #expect(await queue.tries == 3)
    await queue.setRefusal(nil)
    await again.look()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.lines(again).isEmpty)
    await again.stop()
  }

  /// A film of `bytes` that takes no room (a sparse file); its equal pieces are sealed once.
  private static func film(_ project: URL, _ bytes: UInt64) throws {
    let file = project.appendingPathComponent("film.mov")
    #expect(FileManager.default.createFile(atPath: file.path, contents: nil))
    let handle = try FileHandle(forWritingTo: file); try handle.truncate(atOffset: bytes); try handle.close()
  }

  /// d24 review: a large folder that keeps changing was copied again at every look. It rests 6 hours after a whole copy.
  @Test func aLargeFolderRestsSixHoursAfterAWholeCopy() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(bound: 100_000_000), clock = Box<Int64>(1_000_000)
    try Self.put(project, "notes.md", 5_000)
    try Self.film(project, 210_000_000)
    let first = try Self.owner(base, project, queue, now: { clock.value })
    try await first.start()
    #expect(await queue.operations.count == 1)
    await first.stop()
    // Changed, and the app started again: the time is kept with the copy. Nothing to say on the page.
    try Self.put(project, "notes.md", 6_000)
    clock.value += 6 * 3_600_000 - 1
    let owner = try Self.owner(base, project, queue, now: { clock.value })
    try await owner.start()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.lines(owner).isEmpty)
    clock.value += 1
    await owner.look()
    #expect(await queue.operations.count == 2)
    // A clock that was set back does not make it rest for ever.
    try Self.put(project, "notes.md", 7_000)
    clock.value = 0
    await owner.look()
    #expect(await queue.operations.count == 3)
    await owner.stop()
  }

  /// d24 review: too many files is remembered, not counted again at every look.
  @Test func tooManyFilesIsNotCountedAgainForSixHours() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(), clock = Box<Int64>(1_000_000)
    for name in ["a.md", "b.md", "c.md"] { try Self.put(project, name, 10) }
    let owner = try Self.owner(base, project, queue, mostItems: 2, now: { clock.value })
    try await owner.start()
    try FileManager.default.removeItem(at: project.appendingPathComponent("c.md"))
    clock.value += 6 * 3_600_000 - 1
    await owner.look()
    #expect(await queue.tries == 0)
    #expect(try await Self.lines(owner) == ["Code for Big has too many files for a copy."])
    clock.value += 1
    await owner.look()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.lines(owner).isEmpty)
    await owner.stop()
  }

  /// d24 review: a copy on its way up that must wait for room lets go of its package first, and goes on when there is room.
  @Test func aCopyWaitingForRoomHoldsNoRoom() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("Project"), queue = SmallQueue(bound: 100_000_000), room = Box<Int64>(20_000_000_000)
    let captures = base.appendingPathComponent("code-backup/captures")
    try Self.put(project, "notes.md", 5_000)
    try Self.film(project, 90_000_000)
    await queue.setRefusal(.unavailable)
    let owner = try Self.owner(base, project, queue, freeRoom: { room.value })
    try await owner.start()
    #expect(try await Self.lines(owner) == ["Code for Big is still going up. It goes on by itself."])
    #expect(try !FileManager.default.contentsOfDirectory(atPath: captures.path).isEmpty)
    room.value = 15_050_000_000
    await owner.look()
    let said = try await Self.lines(owner)
    #expect(said.count == 1 && said[0].hasPrefix("Code for Big waits for room on this Mac"), "\(said)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: captures.path).isEmpty)
    room.value = 20_000_000_000
    await queue.setRefusal(nil)
    await owner.look()
    #expect(await queue.operations.count == 1)
    #expect(try await Self.lines(owner).isEmpty)
    await owner.stop()
  }

  private static func owner(_ base: URL, projects names: [String], _ queue: SmallQueue, now: @escaping @Sendable () -> Int64) throws -> BackendCloudCodeBackup {
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let folders = Dictionary(uniqueKeysWithValues: names.map { (CloudProjectFoldersRules.key(projectId: $0), base.appendingPathComponent($0)) })
    return try BackendCloudCodeBackup(directory: base.appendingPathComponent("code-backup"), deviceId: "6f0f6f0e-3c0a-4b52-9d3b-2d24d24d24d2",
      brain: content, secrets: BothKeys(), outbox: queue, fetch: { _, _ in throw CloudFailure.unavailable },
      projects: { names.map { .init(id: $0, name: $0.capitalized, folders: [base.appendingPathComponent($0).path]) } }, roots: { _ in folders },
      recover: { _, _, _, _, _ in }, limit: { nil }, freeRoom: { _ in nil }, now: now)
  }
  static let onlyOneWaits = "Code copies go up one at a time, after your project files. They go on by themselves."

  /// d24: while one code copy waits in the queue nothing is packed or sealed for another folder; the longest waiting goes next.
  @Test func oneCodeCopyWaitsAtATimeAndTheLongestWaitingGoesNext() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let queue = SmallQueue(), clock = Box<Int64>(1_000_000), names = ["alpha", "beta", "gamma"]
    for name in names { try Self.put(base, name + "/notes.md", 5_000) }
    await queue.countCopies()
    let owner = try Self.owner(base, projects: names, queue, now: { clock.value })
    try await owner.start()
    for _ in 0..<2 {
      #expect(await queue.tries == 1)
      #expect(try await Self.lines(owner) == [Self.onlyOneWaits], "one line for all of them")
      let made = try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("code-backup").path)
      #expect(!made.contains { $0.hasPrefix("package-") }, "\(made)")
      #expect(try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("code-backup/captures").path).isEmpty)
      clock.value += 1_000
      await owner.look()
    }
    // The first project changes again: it does not go before the two that waited longer.
    try Self.put(base, "alpha/notes.md", 6_000)
    clock.value += 1_000
    await owner.look()
    for _ in 0..<3 {
      await queue.sent()
      clock.value += 1_000
      await owner.look()
    }
    #expect(await queue.operations.map(\.projectId) == ["alpha", "beta", "gamma", "alpha"])
    #expect(try await Self.lines(owner).isEmpty)
    await owner.stop()
  }

  /// d24: a package that was refused before is not sealed again while another copy waits in the queue.
  @Test func aKeptPackageIsNotSealedAgainWhileAnotherCopyWaits() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let queue = SmallQueue(), names = ["alpha", "beta"]
    for name in names { try Self.put(base, name + "/notes.md", 5_000) }
    await queue.countCopies()
    await queue.setRefusal(.unavailable)
    let owner = try Self.owner(base, projects: names, queue, now: { CloudSyncBytes.now() })
    try await owner.start()
    #expect(await queue.tries == 2)
    await queue.setRefusal(nil)
    for _ in 0..<2 {
      await owner.look()
      #expect(await queue.tries == 3)
      #expect(try await Self.lines(owner) == [Self.onlyOneWaits])
    }
    await queue.sent()
    await owner.look()
    #expect(await queue.operations.map(\.projectId) == ["alpha", "beta"])
    #expect(try await Self.lines(owner).isEmpty)
    await owner.stop()
  }
}
