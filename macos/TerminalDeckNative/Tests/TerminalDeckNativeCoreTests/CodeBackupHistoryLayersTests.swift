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
}
