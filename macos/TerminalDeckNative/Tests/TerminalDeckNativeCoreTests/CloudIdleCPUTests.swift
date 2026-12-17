import Foundation
import XCTest
@testable import TerminalDeckNativeCore

final class CloudIdleCPUTests: XCTestCase {
  func testCoverageCountsTheSameRetiredSendsFromTheSmallerTable() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://fixture.test", sub: "coverage"))
    try store.execute("""
      INSERT INTO outbox VALUES
        ('a',CAST('passwords' AS BLOB),'one',X'',X'','retired'),
        ('b',CAST('passwords' AS BLOB),'two',X'',X'','queued'),
        ('c',CAST('notes' AS BLOB),'three',X'',X'','retired')
      """)
    let old = "SELECT count(*) FROM retired_sends JOIN outbox ON outbox.opId=retired_sends.opId WHERE outbox.domain=?"
    func check(_ domain: String, count: String) throws {
      let bind = [Data(domain.utf8)]
      let result = try store.rows(CloudSyncEngine.retiredSendsCountQuery, bind)
      XCTAssertEqual(result, try store.rows(old, bind))
      XCTAssertEqual(result, [[Data(count.utf8)]])
    }
    try check("passwords", count: "0")
    try store.execute("INSERT INTO retired_sends VALUES ('a','fixture',1), ('c','fixture',1), ('missing','fixture',1)")
    try check("passwords", count: "1")
    try check("notes", count: "1")
    try check("other", count: "0")
  }
}
