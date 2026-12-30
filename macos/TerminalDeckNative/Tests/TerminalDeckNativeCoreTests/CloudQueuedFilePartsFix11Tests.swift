import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// fix11 C05 (owner, 23 Dec: "sending six thousand eight eighty three changes"): each 32 KB piece of a file is one
/// queued row. The store counts the pieces of the file engine's kinds apart, so the line says the real changes.
final class CloudQueuedFilePartsFix11Tests: XCTestCase, @unchecked Sendable {
  let device = "33333333-3333-4333-8333-333333333333"
  let subject = "11111111-1111-4111-8111-111111111111"
  var roots: [URL] = []
  override func tearDown() {
    for root in roots { try? FileManager.default.removeItem(at: root) }
    roots = []
    super.tearDown()
  }
  private func store() throws -> CloudSyncStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudSync-fix11-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root)
    return try .init(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
  }
  private func op(domain: String) throws -> CloudOperation {
    let id = UUID().uuidString.lowercased()
    let payload = CloudValue(.object([.init("data", .string("fixture"))]))
    return .init(v: 1, opId: id, originDevice: device, domain: domain, entityId: id, revision: id, parents: [], kind: .put, projectId: nil,
      source: .init(sourceId: "files/I26/projects", recordId: id), createdAt: 1000, payload: payload,
      payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
  }

  func testFilePiecesAreCountedApartFromChanges() throws {
    let store = try store()
    for _ in 0..<3 { _ = try store.enqueue([try op(domain: "memory")]) }
    for _ in 0..<40 { _ = try store.enqueue([try op(domain: CloudBrainFilesFormat.domain("I26"))]) }
    for _ in 0..<2 { _ = try store.enqueue([try op(domain: CloudBrainFilesFormat.domain("I09"))]) }
    XCTAssertEqual(try store.queuedCount(), 45)
    XCTAssertEqual(try store.queuedCount(domains: CloudBrainFilesFormat.queuedFileDomains), 42)
    XCTAssertEqual(try store.queuedCount(domains: []), 0)
    XCTAssertTrue(CloudBrainFilesFormat.queuedFileDomains.isSuperset(of: ["project-folders", "brain/files/i09", "artifacts", "cloud-folder"]))
    XCTAssertFalse(CloudBrainFilesFormat.queuedFileDomains.contains("memory"))
  }
}
