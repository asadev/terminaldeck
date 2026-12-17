import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (CPU snapshot of 0.23.6.15): the session bar's controls read parsed the account's whole `.claude.json` on
/// every ask. Its model list is now parsed once per version of the file.
final class R12ControlsModelOptionsCacheTests: XCTestCase {
    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("r12-controls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func write(_ text: String, to file: URL) throws {
        try Data(text.utf8).write(to: file)
    }

    func testTheSameFileReadTwiceParsesOnceAndAChangeParsesAgain() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(".claude.json")
        try write(#"{"numStartups":3,"additionalModelOptionsCache":[{"value":"claude-fable-5-2","label":"Fable 5.2"}]}"#, to: file)
        let cache = BackendClaudeModelOptionsCache()
        XCTAssertEqual(cache.rows(at: file).first?["value"].string, "claude-fable-5-2")
        XCTAssertEqual(cache.rows(at: file).count, 1)
        XCTAssertEqual(cache.parses, 1)

        try write(#"{"additionalModelOptionsCache":[{"value":"claude-a"},{"value":"claude-b"}],"numStartups":4}"#, to: file)
        XCTAssertEqual(cache.rows(at: file).map { $0["value"].string }, ["claude-a", "claude-b"])
        XCTAssertEqual(cache.rows(at: file).count, 2)
        XCTAssertEqual(cache.parses, 2)

        // Same size, later modification date: read again.
        try write(#"{"additionalModelOptionsCache":[{"value":"claude-c"},{"value":"claude-d"}],"numStartups":5}"#, to: file)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file.path)
        XCTAssertEqual(cache.rows(at: file).map { $0["value"].string }, ["claude-c", "claude-d"])
        XCTAssertEqual(cache.parses, 3)

        // Gone, empty or broken: no rows, as before.
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(cache.rows(at: file), [])
        try write("", to: file)
        XCTAssertEqual(cache.rows(at: file), [])
        try write("{broken", to: file)
        XCTAssertEqual(cache.rows(at: file), [])
        XCTAssertEqual(cache.rows(at: file), [])
        XCTAssertEqual(cache.parses, 4)
    }

    func testTwoAccountFilesAreKeptApart() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = folder.appendingPathComponent("one.json"), two = folder.appendingPathComponent("two.json")
        try write(#"{"additionalModelOptionsCache":[{"value":"claude-one"}]}"#, to: one)
        try write(#"{"additionalModelOptionsCache":[{"value":"claude-two"}]}"#, to: two)
        let cache = BackendClaudeModelOptionsCache()
        for _ in 0..<3 {
            XCTAssertEqual(cache.rows(at: one).first?["value"].string, "claude-one")
            XCTAssertEqual(cache.rows(at: two).first?["value"].string, "claude-two")
        }
        XCTAssertEqual(cache.parses, 2)
    }

    func testControlsReadStillOffersTheAccountsExtraModels() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = folder.appendingPathComponent("account")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try write(#"{"additionalModelOptionsCache":[{"value":"claude-fable-5-2","label":"Fable","description":"Fable 5.2 · Newest"},{"value":"not typeable!"}]}"#,
                  to: store.appendingPathComponent(".claude.json"))
        let owner = BackendCompositionDeckToolsAgentControls(
            access: .init(write: { _, _ in }, screen: { _ in nil }, session: { _ in nil },
                          configDir: { _ in store.path }, rememberModel: nil),
            transcripts: .init(configDirectory: store.path), environment: [:])
        let expected = NativeRPCValue.array([.object([.init("id", .string("claude-fable-5-2")), .init("name", .string("Fable 5.2"))])])
        let first = await owner.read(sessionID: "s", cwd: nil, provider: "claude", onThisMachine: true)
        XCTAssertEqual(first["modelOptions"], expected)
        let second = await owner.read(sessionID: "s", cwd: nil, provider: "claude", onThisMachine: true)
        XCTAssertEqual(second["modelOptions"], expected)
        let elsewhere = await owner.read(sessionID: "s", cwd: nil, provider: "claude", onThisMachine: false)
        XCTAssertEqual(elsewhere["modelOptions"], .array([]))
    }
}
