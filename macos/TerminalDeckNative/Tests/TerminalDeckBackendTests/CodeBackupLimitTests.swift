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
    #expect(reasons.contains { $0.hasPrefix("Code for big is not copied: more than") }, "\(reasons)")
    #expect(lines.value.filter { $0.contains("code backup: big is not copied") }.count == 1, "said once, not at every look")
    // None of its files was read: no fingerprints were kept.
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("code-backup/hashes").path))
    await owner.stop()
  }

  @Test func theLimitIs150MegabytesUnlessSet() throws {
    let name = "td-code-limit-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(BackendCloudCodeBackup.limit(defaults) == 150_000_000)
    defaults.set(2_000, forKey: BackendCloudCodeBackup.limitKey)
    #expect(BackendCloudCodeBackup.limit(defaults) == 2_000_000_000)
  }
}
