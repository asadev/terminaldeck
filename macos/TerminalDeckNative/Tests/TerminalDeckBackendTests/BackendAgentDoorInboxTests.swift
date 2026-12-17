import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BackendAgentDoorInboxTests: XCTestCase, @unchecked Sendable {
    private typealias S = AgentDoorTestSupport
    func testPostReadCursorOldestFirstAndSurviveRestart() async throws {
        let directory = try S.directory(self), inbox = BackendAgentDoorInbox(directory: directory)
        for number in 1...3 { _ = try await inbox.post(project: "Moss Lab", from: "Marble", text: "Message \(number)", at: Double(number)) }
        let first = try await inbox.read(after: 0, limit: 2)
        XCTAssertEqual(first["messages"].elements?.map { $0["text"].string }, ["Message 1", "Message 2"])
        XCTAssertEqual(first["nextCursor"], .number(2)); XCTAssertEqual(first["more"], .bool(true))
        let restarted = BackendAgentDoorInbox(directory: directory)
        let second = try await restarted.read(after: 2, limit: 20)
        XCTAssertEqual(second["messages"].elements?.first?["text"], .string("Message 3"))
        XCTAssertEqual(second["nextCursor"], .number(3)); XCTAssertEqual(second["more"], .bool(false))
        let empty = try await restarted.read(after: 3, limit: 20)
        XCTAssertEqual(empty["messages"], .array([])); XCTAssertEqual(empty["nextCursor"], .number(3))
    }
    func testNewestFiveHundredAndCompactionKeepMonotonicCursors() async throws {
        let directory = try S.directory(self), inbox = BackendAgentDoorInbox(directory: directory)
        for number in 1...1_002 { _ = try await inbox.post(project: nil, from: "Hoot", text: "Message \(number)", at: Double(number)) }
        let restarted = BackendAgentDoorInbox(directory: directory)
        var cursor = 1, cursors: [Int] = []
        repeat {
            let page = try await restarted.read(after: cursor, limit: 50)
            if cursors.isEmpty { XCTAssertEqual(page["missedOlder"], .bool(true)) }
            cursors += (page["messages"].elements ?? []).compactMap { $0["cursor"].number.map(Int.init) }
            cursor = Int(page["nextCursor"].number ?? 0)
            if page["more"].bool != true { break }
        } while true
        XCTAssertEqual(cursors, Array(503...1_002))
        let next = try await restarted.post(project: nil, from: "Hoot", text: "Next", at: 2_000)
        XCTAssertEqual(next["cursor"], .number(1_003))
    }
    func testInboxPagesAreBoundedAndDoNotSkipLongMessages() async throws {
        let inbox = BackendAgentDoorInbox(directory: nil), text = String(repeating: "x", count: 4_000)
        for _ in 0..<3 { _ = try await inbox.post(project: "Moss Lab", from: "Marble", text: text, at: 1) }
        let first = try await inbox.read(after: 0, limit: 50)
        XCTAssertEqual(first["messages"].elements?.count, 1)
        XCTAssertLessThan(first.compact.utf8.count, 5_500)
        let second = try await inbox.read(after: 1, limit: 50)
        XCTAssertEqual(second["messages"].elements?.first?["cursor"], .number(2))
    }
    func testTornLastAppendIsRepairedWithoutLosingCommittedMessages() async throws {
        let directory = try S.directory(self), inbox = BackendAgentDoorInbox(directory: directory)
        _ = try await inbox.post(project: nil, from: "Hoot", text: "Committed", at: 1)
        let file = directory.appendingPathComponent(BackendAgentDoorInbox.fileName)
        let handle = try FileHandle(forWritingTo: file)
        _ = try handle.seekToEnd(); try handle.write(contentsOf: Data("{\"cursor\":".utf8)); try handle.close()
        let restarted = BackendAgentDoorInbox(directory: directory)
        let posted = try await restarted.post(project: nil, from: "Hoot", text: "After restart", at: 2)
        XCTAssertEqual(posted["cursor"], .number(2))
        let again = try await BackendAgentDoorInbox(directory: directory).read(after: 0, limit: 20)
        XCTAssertEqual(again["messages"].elements?.count, 2)
    }
    func testFailedWriteDoesNotAdvanceCursorOrInventAMessage() async throws {
        let directory = try S.directory(self), blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let inbox = BackendAgentDoorInbox(directory: blocker)
        do { _ = try await inbox.post(project: nil, from: "Hoot", text: "Cannot save", at: 1); XCTFail("Save should fail") } catch {}
        try FileManager.default.removeItem(at: blocker)
        let posted = try await inbox.post(project: nil, from: "Hoot", text: "Saved", at: 2)
        XCTAssertEqual(posted["cursor"], .number(1))
        let page = try await inbox.read(after: 0, limit: 20)
        XCTAssertEqual(page["messages"].elements?.map { $0["text"].string }, ["Saved"])
    }
}
