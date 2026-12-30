import Foundation
import XCTest
@testable import TerminalDeckNativeCore

final class CloudRestoreParallelTests: XCTestCase, @unchecked Sendable {
  func testParallelPrefetchStillRefusesTamperedObjectsAndRemovesItsPrivatePlaintextCache() async throws {
    // The strict restore walker refuses every symlink component. Pin a private
    // fixture directory below the canonical working directory, including the
    // source and state directories, instead of relying on the system temp alias.
    let parent = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
    let parentDirectory = try CloudBackupDirectory(path: parent.path)
    let name = ".parallel-restore-" + UUID().uuidString
    let fixtureDirectory = try parentDirectory.createDirectory(name)
    let base = parent.appendingPathComponent(name, isDirectory: true)
    let source = base.appendingPathComponent("source")
    defer { try? FileManager.default.removeItem(at: base) }
    _ = try fixtureDirectory.createDirectory("source")
    _ = try fixtureDirectory.createDirectory("state")
    let brain = CloudBackupFixtureContent(.brain), secrets = CloudBackupFixtureContent(.secrets), outbox = CloudBackupFixtureOutbox()
    try Data(repeating: 65, count: 100_000).write(to: source.appendingPathComponent("a.bin"))
    try Data(repeating: 66, count: 100_000).write(to: source.appendingPathComponent("b.bin"))
    try Data("FIXTURE_ONLY=synthetic".utf8).write(to: source.appendingPathComponent(".env"))
    let engine = CloudBackupEngine(stateDirectory: base.appendingPathComponent("state"), brain: brain, secrets: secrets,
      classify: CloudBackupFixture.classify, outbox: outbox)
    let snapshot = try await engine.snapshot(.init(projectId: "fixture", rootId: "root", deviceId: "fixture-machine-a", directory: source), eventCursor: "1", at: 1)
    let first = try XCTUnwrap(snapshot.manifest.entries.first { $0.type == .file }?.chunks.first?.blob)
    await outbox.corrupt(first)
    let reader = CloudRestoreReader(fetch: { try await outbox.read($0) }, brain: brain, secrets: secrets)
    let planner = CloudRestorePlanner(reader: reader, fetchConcurrency: 6)
    let destination = base.appendingPathComponent("parallel")
    let plan = try await planner.plan(manifest: snapshot.manifest, sourceManifestHash: snapshot.root.sha256, destination: destination)
    do {
      _ = try await planner.restore(restoreId: plan.restoreId, planDigest: plan.digest)
      XCTFail("a tampered sealed object was published")
    } catch { XCTAssertEqual(error as? CloudBackupError, .readbackFailed) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    let names = try FileManager.default.contentsOfDirectory(atPath: base.path)
    XCTAssertFalse(names.contains { $0.hasPrefix(".cloud-restore-chunks-") })
    XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("a.bin")), Data(repeating: 65, count: 100_000))
  }
}
