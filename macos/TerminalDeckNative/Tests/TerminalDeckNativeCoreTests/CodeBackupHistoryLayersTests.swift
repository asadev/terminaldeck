import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// fix11 D15: every code copy packed a repository's whole history anew, so each copy sent all of it again; that is
/// why a 150 MB cap kept the code of three of his projects out of the Cloud. A copy now carries the packs of the copies
/// before it byte for byte (the Cloud already holds their parts) and packs only what is new, and still restores whole.
final class CodeBackupHistoryLayersTests: XCTestCase, @unchecked Sendable {
  @discardableResult
  private func git(_ cwd: URL, _ home: URL, _ args: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "init.defaultBranch=main",
                         "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args
    process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "LC_ALL": "C"]
    process.currentDirectoryURL = cwd
    let out = Pipe(); process.standardOutput = out; process.standardError = Pipe()
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw NSError(domain: "git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: args.joined(separator: " ")]) }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private func commit(_ repo: URL, _ home: URL, _ name: String, _ text: String) throws {
    try Data(text.utf8).write(to: repo.appendingPathComponent(name))
    try git(repo, home, ["add", "-A"]); try git(repo, home, ["commit", "-q", "-m", name])
  }

  func testALaterCopyCarriesTheEarlierHistoryPackUnchangedAddsOnlyWhatIsNewAndRestoresWhole() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let home = f.base.appendingPathComponent("home"), scratch = f.base.appendingPathComponent("scratch")
    let history = f.base.appendingPathComponent("history"), packages = f.base.appendingPathComponent("packages")
    for folder in [home, scratch, packages] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try git(f.source, home, ["init", "-q"])
    // Text that does not shrink much when packed, so the first pack is clearly larger than what comes after it.
    try commit(f.source, home, "a.txt", (0..<600).map { _ in UUID().uuidString }.joined(separator: "\n"))

    let first = try await CloudCodeBackupGit.capture(source: f.source, package: packages.appendingPathComponent("one"), scratch: scratch, history: history)
    XCTAssertNil(first.layers, "A first copy is one whole pack, as before.")
    let base = try Data(contentsOf: packages.appendingPathComponent("one/history.pack"))

    try commit(f.source, home, "b.txt", "the second piece of work\n")
    let second = try await CloudCodeBackupGit.capture(source: f.source, package: packages.appendingPathComponent("two"), scratch: scratch, history: history)
    XCTAssertEqual(try Data(contentsOf: packages.appendingPathComponent("two/history.pack")), base,
                   "The earlier history goes again byte for byte, so the Cloud already holds every part of it.")
    XCTAssertEqual(second.packHash, first.packHash)
    XCTAssertEqual(second.layers?.count, 1, "Only what is new is packed.")
    let later = try Data(contentsOf: packages.appendingPathComponent("two/history-1.pack"))
    XCTAssertLessThan(later.count, base.count)
    XCTAssertEqual(second.layers?.first, try CloudCodeBackupGit.hash(packages.appendingPathComponent("two/history-1.pack")))

    // Nothing new in the history (only a file edited): no new pack.
    try Data("edited, not committed\n".utf8).write(to: f.source.appendingPathComponent("b.txt"))
    let third = try await CloudCodeBackupGit.capture(source: f.source, package: packages.appendingPathComponent("three"), scratch: scratch, history: history)
    XCTAssertEqual(third.layers, second.layers)
    XCTAssertFalse(FileManager.default.fileExists(atPath: packages.appendingPathComponent("three/history-2.pack").path))

    // The copy restores whole on a Mac that never had the repository: both commits, the same head.
    let restored = f.base.appendingPathComponent("restored")
    try FileManager.default.createDirectory(at: restored, withIntermediateDirectories: true)
    try await CloudCodeBackupGit.restore(package: packages.appendingPathComponent("two"), destination: restored, scratch: scratch)
    XCTAssertEqual(try git(restored, home, ["rev-parse", "HEAD"]), try git(f.source, home, ["rev-parse", "HEAD"]))
    XCTAssertEqual(try git(restored, home, ["rev-list", "--count", "HEAD"]), "2")
    XCTAssertEqual(try git(restored, home, ["show", "HEAD:b.txt"]), "the second piece of work")

    // A kept pack that changed on this Mac is never trusted: the next copy starts over with one whole pack.
    let kept = try FileManager.default.contentsOfDirectory(atPath: history.path).filter { $0.hasSuffix(".pack") }
    XCTAssertEqual(kept.count, 2)
    for name in kept { try Data("damaged".utf8).write(to: history.appendingPathComponent(name)) }
    try commit(f.source, home, "c.txt", "third\n")
    let fourth = try await CloudCodeBackupGit.capture(source: f.source, package: packages.appendingPathComponent("four"), scratch: scratch, history: history)
    XCTAssertNil(fourth.layers)
    let whole = f.base.appendingPathComponent("restored-whole")
    try FileManager.default.createDirectory(at: whole, withIntermediateDirectories: true)
    try await CloudCodeBackupGit.restore(package: packages.appendingPathComponent("four"), destination: whole, scratch: scratch)
    XCTAssertEqual(try git(whole, home, ["rev-list", "--count", "HEAD"]), "3")
  }

  /// fix11 D15 review: a clone keeps a file's lock (Finder "Locked", chflags uchg), so a locked file stopped the whole
  /// project's copy at every look ("its files changed while they were being read") and left a folder nothing could remove.
  func testALockedFileIsCopiedAndItsCopyCanBeRemoved() async throws {
    let f = try CloudBackupFixture()
    let locked = f.source.appendingPathComponent("locked.txt")
    defer { _ = chflags(locked.path, 0); f.clean() }
    let scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages")
    for folder in [scratch, packages] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("kept as it is\n".utf8).write(to: locked)
    try Data("beside it\n".utf8).write(to: f.source.appendingPathComponent("open.txt"))
    try f.write("build-cache/area1/x.o", "made again by a build")
    XCTAssertEqual(chflags(locked.path, UInt32(UF_IMMUTABLE)), 0)

    let package = packages.appendingPathComponent("one")
    _ = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch)
    let copied = package.appendingPathComponent("work/locked.txt")
    XCTAssertEqual(try Data(contentsOf: copied), Data("kept as it is\n".utf8))
    var info = stat()
    XCTAssertEqual(lstat(copied.path, &info), 0)
    XCTAssertEqual(info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND), 0, "The copy carries no lock.")
    XCTAssertEqual(try Data(contentsOf: package.appendingPathComponent("work/open.txt")), Data("beside it\n".utf8))
    XCTAssertFalse(FileManager.default.fileExists(atPath: package.appendingPathComponent("work/build-cache").path), "d24: build output is never copied.")
    try FileManager.default.removeItem(at: package)
    XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
  }

  /// 31 Dec, row 31: two real projects hold more files than one copy can record, so nothing of them was copied. Such
  /// a folder goes without what is saved another way, and everything unfinished is in the copy.
  func testAVeryLargeFolderLeavesOutOnlyWhatIsSavedAnotherWay() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let home = f.base.appendingPathComponent("home"), scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages")
    let app = f.source.appendingPathComponent("code/app"), lane = f.source.appendingPathComponent("code/lane"), part = f.source.appendingPathComponent("code/part")
    let notes = f.source.appendingPathComponent("notes")
    for folder in [home, scratch, packages, app, notes] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    func write(_ text: String, _ url: URL) throws { try Data(text.utf8).write(to: url) }
    try write("saved by the project folders\n", notes.appendingPathComponent("a.md"))
    try git(app, home, ["init", "-q"])
    try commit(app, home, "a.txt", "one\n"); try commit(app, home, "b.txt", "two\n")
    try git(app, home, ["clone", "-q", "--depth", "1", "file://" + app.path, part.path])
    try git(app, home, ["worktree", "add", "-q", "-b", "lane", lane.path])
    try commit(lane, home, "c.txt", "only on the lane\n")
    try write("changed\n", lane.appendingPathComponent("a.txt"))
    try write("untracked\n", lane.appendingPathComponent("new.txt"))
    try write("staged\n", lane.appendingPathComponent("staged.txt"))
    try git(lane, home, ["add", "staged.txt"])
    let kept: @Sendable (String) -> Bool = { $0.hasPrefix("notes/") }

    let leaving = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: kept)
    XCTAssertEqual(leaving.worktrees, 1)
    XCTAssertEqual(leaving.plain, ["code/part"], "A shallow clone does not stop the folder: its files go, its history does not.")
    // code, app + 2, lane + 3, part + 2.
    XCTAssertEqual(try CloudCodeBackupPackage.measure(source: f.source, stopAfter: .max, leaving: leaving).items, 11)
    let look = try await CloudCodeBackupPackage.fingerprint(source: f.source, scratch: scratch, known: [:], leaving: leaving)
    let package = packages.appendingPathComponent("one"), work = package.appendingPathComponent("work")
    let made = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch, leaving: leaving)
    XCTAssertEqual(made.sourceDigest, look.digest)
    XCTAssertEqual(made.repositories, ["code/app"])
    let files = try FileManager.default.subpathsOfDirectory(atPath: work.path).filter { $0.contains(".") }.sorted()
    XCTAssertEqual(files, ["code/app/a.txt", "code/app/b.txt", "code/lane/a.txt", "code/lane/new.txt", "code/lane/staged.txt", "code/part/a.txt", "code/part/b.txt"])
    XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("notes").path))

    // A note is the project folders' business; a file of the lane is this copy's.
    try write("another note\n", notes.appendingPathComponent("b.md"))
    var again = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: kept)
    var digest = try await CloudCodeBackupPackage.fingerprint(source: f.source, scratch: scratch, known: look.hashes, leaving: again).digest
    XCTAssertEqual(digest, look.digest)
    try write("changed once more\n", lane.appendingPathComponent("a.txt"))
    again = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: kept)
    digest = try await CloudCodeBackupPackage.fingerprint(source: f.source, scratch: scratch, known: look.hashes, leaving: again).digest
    XCTAssertNotEqual(digest, look.digest)

    // On a new Mac: the repository with the lane's branch and commit, and the lane's unfinished files beside it.
    let placed = try await CloudCodeBackupPackage.restore(package: package, scratch: scratch)
    let restored = placed.appendingPathComponent("code/app")
    XCTAssertEqual(try git(restored, home, ["rev-parse", "lane"]), try git(lane, home, ["rev-parse", "HEAD"]))
    XCTAssertEqual(try git(restored, home, ["show", "lane:c.txt"]), "only on the lane")
    XCTAssertEqual(try String(contentsOf: placed.appendingPathComponent("code/lane/a.txt"), encoding: .utf8), "changed\n")
    XCTAssertEqual(try git(restored, home, ["status", "--porcelain"]), "")
  }

  /// 31 Dec: a clone made with `--filter` holds neither a "shallow" nor an "alternates" file, but old file contents are
  /// missing in it. Packing its history failed every time and stopped the copy of the whole project.
  func testAPartialCloneDoesNotStopTheFolder() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let home = f.base.appendingPathComponent("home"), scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages")
    let app = f.source.appendingPathComponent("code/app"), part = f.source.appendingPathComponent("code/part"), lane = f.source.appendingPathComponent("code/lane")
    for folder in [home, scratch, packages, app] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try git(app, home, ["init", "-q"])
    try commit(app, home, "a.txt", "one\n"); try commit(app, home, "a.txt", "two\n")
    try git(app, home, ["config", "uploadpack.allowFilter", "true"])
    try git(app, home, ["clone", "-q", "--filter=blob:none", "file://" + app.path, part.path])
    try git(part, home, ["worktree", "add", "-q", "-b", "lane", lane.path])
    XCTAssertTrue(try git(part, home, ["rev-list", "--objects", "--all", "--missing=print"]).contains("\n?"), "The clone lacks the old content.")

    let leaving = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: { _ in false })
    XCTAssertEqual(leaving.plain, ["code/part", "code/lane"])
    let package = packages.appendingPathComponent("one")
    let made = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch, leaving: leaving)
    XCTAssertEqual(made.repositories, ["code/app"])
    XCTAssertEqual(made.withoutHistory, 2)
    XCTAssertEqual(CloudCodeBackupPackage.historyLine(2), "2 folders saved without their history")
    XCTAssertNil(CloudCodeBackupPackage.historyLine(0))
    for file in ["code/app/a.txt", "code/part/a.txt", "code/lane/a.txt"] {
      XCTAssertEqual(try String(contentsOf: package.appendingPathComponent("work/" + file), encoding: .utf8), "two\n", file)
    }
  }

  /// 1 Jan 2027: two log files with the time in their name stopped the copy of a whole project. What cannot be copied safely
  /// is left out and counted; everything else goes, and no link is followed.
  func testWhatCannotBeCopiedSafelyIsLeftOutAndTheRestGoes() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages"), outside = f.base.appendingPathComponent("outside")
    let locked = f.source.appendingPathComponent("code"), closed = f.source.appendingPathComponent("closed.txt")
    defer { _ = chmod(locked.path, 0o700); _ = chmod(closed.path, 0o600) }
    func put(_ path: String, _ text: String = "x\n") throws {
      let file = f.source.appendingPathComponent(path)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: Data(text.utf8)), path)
    }
    for folder in [scratch, packages, outside] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try Data("not his project\n".utf8).write(to: outside.appendingPathComponent("private.txt"))
    for path in ["good.txt", "logs/good.log", "closed.txt"] { try put(path) }
    for path in ["logs/RUN-2026-11-07T21:11:35Z.log", "only/back\\slash.txt", "new\nline.txt", "a:folder/one.txt", "a:folder/two.txt"] { try put(path) }
    XCTAssertEqual(symlink("../outside/private.txt", f.source.appendingPathComponent("away").path), 0)
    XCTAssertEqual(symlink([CChar(bitPattern: 0xff), 0], f.source.appendingPathComponent("odd").path), 0)
    XCTAssertEqual(chmod(closed.path, 0), 0)

    for (number, large) in [false, true].enumerated() {
      let leaving = large ? try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: { _ in false }) : nil
      let measured = try CloudCodeBackupPackage.measure(source: f.source, stopAfter: .max, leaving: leaving)
      XCTAssertGreaterThan(measured.items, 3)
      let look = try await CloudCodeBackupPackage.fingerprint(source: f.source, scratch: scratch, known: [:], leaving: leaving)
      let package = packages.appendingPathComponent("\(number)"), work = package.appendingPathComponent("work")
      let made = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch, leaving: leaving)
      XCTAssertEqual(made.sourceDigest, look.digest)
      XCTAssertEqual(made.leftOut, ["name": 3, "folder": 1, "closed": 1, "link": 1])
      XCTAssertEqual(made.withoutHistory, 0)
      let files = try FileManager.default.subpathsOfDirectory(atPath: work.path).filter { path in
        var info = stat(); return lstat(work.appendingPathComponent(path).path, &info) == 0 && info.st_mode & S_IFMT != S_IFDIR
      }.sorted()
      XCTAssertEqual(files, ["away", "good.txt", "logs/good.log"])
      XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: work.appendingPathComponent("away").path), "../outside/private.txt", "kept as a link, never followed")
    }
    // What the project folders save themselves was never this copy's business: not copied, not counted (the two log files).
    let saved = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: { $0.hasPrefix("logs/") })
    let without = try await CloudCodeBackupPackage.capture(source: f.source, package: packages.appendingPathComponent("saved"), scratch: scratch, leaving: saved)
    XCTAssertEqual(without.leftOut["name"], 2)
    XCTAssertEqual(CloudCodeBackupPackage.leftOutLine(["name": 1]), "1 file left out")
    XCTAssertEqual(CloudCodeBackupPackage.leftOutLine(["name": 1, "closed": 1, "folder": 1]), "2 files and 1 whole folder left out")
    XCTAssertEqual(CloudCodeBackupPackage.leftOutLine(["folder": 2]), "2 whole folders left out")
    XCTAssertNil(CloudCodeBackupPackage.leftOutLine([:]))

    // A whole folder this Mac may not open ends the copy: it would be missing in one that counts as whole.
    try put("code/a.swift")
    XCTAssertEqual(chmod(locked.path, 0), 0)
    for carried in [false, true] {
      do {
        let leaving = carried ? try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: { _ in false }) : nil
        _ = try await CloudCodeBackupPackage.capture(source: f.source, package: packages.appendingPathComponent("closed\(carried)"), scratch: scratch, leaving: leaving)
        XCTFail("copied without the closed folder")
      } catch { XCTAssertEqual(error as? CloudBackupError, .unsafePath) }
    }
    // More than a new Mac reads back of the description is no copy.
    XCTAssertNoThrow(try CloudCodeBackupPackage.readable(.init(repositories: [], sourceDigest: "", excluded: ["a:left-out-name"])))
    XCTAssertThrowsError(try CloudCodeBackupPackage.readable(.init(repositories: [], sourceDigest: "", excluded: [String(repeating: "a", count: CloudWire.maximumPlainChunkBytes)]))) {
      XCTAssertEqual($0 as? CloudBackupError, .limitExceeded)
    }
  }

  /// 31 Dec, the review of row 31: git names no change of a file it was told not to look at (often his own settings), so
  /// such a worktree is copied whole.
  func testAWorktreeWithAFileGitMustNotLookAtIsCopiedWhole() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let home = f.base.appendingPathComponent("home"), scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages")
    let app = f.source.appendingPathComponent("code/app"), lane = f.source.appendingPathComponent("code/lane")
    for folder in [home, scratch, packages, app] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try git(app, home, ["init", "-q"])
    try commit(app, home, "config.json", "the same for everyone\n")
    try git(app, home, ["worktree", "add", "-q", "-b", "lane", lane.path])
    let kept: @Sendable (String) -> Bool = { _ in false }
    for (number, mark) in ["skip-worktree", "assume-unchanged"].enumerated() {
      try git(lane, home, ["update-index", "--" + mark, "config.json"])
      try Data("his own values \(number)\n".utf8).write(to: lane.appendingPathComponent("config.json"))
      let leaving = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: kept)
      XCTAssertEqual(leaving.worktrees, 0, mark)
      let package = packages.appendingPathComponent(mark)
      _ = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch, leaving: leaving)
      XCTAssertEqual(try String(contentsOf: package.appendingPathComponent("work/code/lane/config.json"), encoding: .utf8), "his own values \(number)\n", mark)
      try git(lane, home, ["update-index", "--no-" + mark, "config.json"])
    }
    // Without a mark git names the change itself.
    let leaving = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: kept)
    XCTAssertEqual(leaving.linked["code/lane"]?.work.files, ["config.json"])
  }

  /// 31 Dec, the review of row 31: the copy says which commit and branch a worktree's files belong to, and the commits of
  /// a worktree without a branch have a name after a restore.
  func testACopySaysWhichCommitAWorktreeBelongsToAndNamesOneWithoutABranch() async throws {
    let f = try CloudBackupFixture(); defer { f.clean() }
    let home = f.base.appendingPathComponent("home"), scratch = f.base.appendingPathComponent("scratch"), packages = f.base.appendingPathComponent("packages")
    let app = f.source.appendingPathComponent("code/app"), lane = f.source.appendingPathComponent("code/lane")
    let loose = f.source.appendingPathComponent("code/loose one"), still = f.source.appendingPathComponent("code/still")
    for folder in [home, scratch, packages, app] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    try git(app, home, ["init", "-q"])
    try commit(app, home, "a.txt", "one\n")
    try git(app, home, ["worktree", "add", "-q", "-b", "lane", lane.path])
    try git(app, home, ["worktree", "add", "-q", "--detach", loose.path])
    try git(app, home, ["worktree", "add", "-q", "--detach", still.path])
    try commit(loose, home, "b.txt", "only here\n")
    let head = try git(loose, home, ["rev-parse", "HEAD"]), first = try git(app, home, ["rev-parse", "HEAD"])
    let leaving = try await CloudCodeBackupPackage.leaving(source: f.source, scratch: scratch, carried: { _ in false })
    XCTAssertEqual(leaving.worktrees, 3)
    let package = packages.appendingPathComponent("one")
    let made = try await CloudCodeBackupPackage.capture(source: f.source, package: package, scratch: scratch, leaving: leaving)
    XCTAssertEqual(made.excluded.filter { $0.contains("worktree") }.sorted(), [
      "code/lane:unchanged-worktree-files:" + first + ":refs/heads/lane:code/app",
      "code/loose one:unchanged-worktree-files:" + head + "::code/app",
      "code/still:unchanged-worktree-files:" + first + "::code/app"])

    let restored = try await CloudCodeBackupPackage.restore(package: package, scratch: scratch).appendingPathComponent("code/app")
    let name = "worktree-code-loose-one-" + head.prefix(8)
    // A commit another branch holds already needs no name of its own.
    XCTAssertEqual(try git(restored, home, ["for-each-ref", "--format=%(refname:short)", "refs/heads"]).split(separator: "\n").map(String.init),
                   ["lane", "main", name])
    XCTAssertEqual(try git(restored, home, ["rev-parse", name]), head)
    XCTAssertEqual(try git(restored, home, ["show", name + ":b.txt"]), "only here")
  }
}
