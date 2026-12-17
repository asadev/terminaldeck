import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (MEMORY-CPU.md): Deck Memory's transcript reader held a core after a cold boot. Every reopened session has a
/// new id on the same conversation file, so the file's last 64 MB were read, parsed and scrubbed again only to be dropped
/// as older than the session; and every tool line had its WHOLE input scrubbed (a Write's file, an Edit's two sides).
/// Here: an unchanged record is not read at all, only added lines are read, a session new to a file continues where the
/// file was last read, and the tool line says exactly what it said before while scrubbing only the text it keeps.
final class DeckMemoryRereadTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("m2reread-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func user(_ id: String, _ at: String, _ text: String) -> String {
        #"{"type":"user","uuid":"\#(id)","timestamp":"2026-12-15T\#(at).000Z","sessionId":"c1","cwd":"/x","message":{"role":"user","content":"\#(text)"}}"#
    }
    private func tool(_ id: String, _ at: String, _ name: String, _ input: String) -> String {
        #"{"type":"assistant","uuid":"a-\#(id)","timestamp":"2026-12-15T\#(at).000Z","sessionId":"c1","message":{"id":"msg_\#(id)","role":"assistant","model":"claude-sonnet-5-5","content":[{"type":"tool_use","id":"toolu_\#(id)","name":"\#(name)","input":\#(input)}]}}"#
    }
    private func append(_ lines: [String], to file: URL) throws -> Int64 {
        let data = Data(lines.map { $0 + "\n" }.joined().utf8)
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: data); try handle.close()
        return Int64(data.count)
    }

    func testAnUnchangedRecordIsNotReadAgainAndOnlyAddedLinesAreReadOnce() throws {
        let file = folder.appendingPathComponent("c1.jsonl")
        let big = String(repeating: "let x = 1\\n", count: 2_000)
        let first = [user("u1", "08:00:00", "Fix the idle CPU."),
                     tool("1", "08:00:05", "Write", #"{"file_path":"/x/a.swift","content":"\#(big)"}"#)]
        try Data(first.map { $0 + "\n" }.joined().utf8).write(to: file)
        let size = Int64(try Data(contentsOf: file).count)
        let target = DeckMemoryFlowRecordTarget(path: file.path, roots: [folder.path], provider: "claude", conversation: "c1")

        let one = try DeckMemoryFlowTranscripts.readNew(target, record: nil)
        XCTAssertEqual(one.pieces.map(\.text), ["Fix the idle CPU.", "Write: /x/a.swift"])
        XCTAssertEqual(one.bytesRead, size)
        XCTAssertEqual(one.record.offset, size); XCTAssertEqual(one.record.size, size); XCTAssertNotNil(one.record.modified)

        // Read twice with no change: not one byte, so no line is parsed and nothing is scrubbed.
        let two = try DeckMemoryFlowTranscripts.readNew(target, record: one.record)
        XCTAssertTrue(two.pieces.isEmpty); XCTAssertEqual(two.bytesRead, 0); XCTAssertEqual(two.record, one.record)

        // Appended lines are read once, and only they.
        let added = try append([user("u2", "08:01:00", "And the phone next."),
                                tool("2", "08:01:05", "Bash", #"{"command":"npm test","description":"Run the tests"}"#)], to: file)
        let three = try DeckMemoryFlowTranscripts.readNew(target, record: two.record)
        XCTAssertEqual(three.bytesRead, added, "Only the bytes after the last read.")
        XCTAssertEqual(three.pieces.map(\.text), ["And the phone next.", "Bash: Run the tests"])
        XCTAssertEqual(three.record.offset, size + added)
        let four = try DeckMemoryFlowTranscripts.readNew(target, record: three.record)
        XCTAssertTrue(four.pieces.isEmpty); XCTAssertEqual(four.bytesRead, 0)

        // A half line still being written is held, and not read again until the file changes.
        let next = user("u3", "08:02:00", "Then the web app.")
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd(); try handle.write(contentsOf: Data(next.prefix(40).utf8))
        let half = try DeckMemoryFlowTranscripts.readNew(target, record: four.record)
        XCTAssertTrue(half.pieces.isEmpty); XCTAssertEqual(half.bytesRead, 40); XCTAssertEqual(half.record.offset, four.record.offset)
        let still = try DeckMemoryFlowTranscripts.readNew(target, record: half.record)
        XCTAssertEqual(still.bytesRead, 0)
        try handle.write(contentsOf: Data((String(next.dropFirst(40)) + "\n").utf8)); try handle.close()
        let whole = try DeckMemoryFlowTranscripts.readNew(target, record: still.record)
        XCTAssertEqual(whole.pieces.map(\.text), ["Then the web app."])
    }

    func testASessionNewToAFileContinuesWhereTheFileWasLastRead() throws {
        let file = folder.appendingPathComponent("c1.jsonl")
        try Data([user("u1", "08:00:00", "Ship it."), tool("1", "08:00:05", "Bash", #"{"command":"make"}"#)].map { $0 + "\n" }.joined().utf8).write(to: file)
        let target = DeckMemoryFlowRecordTarget(path: file.path, roots: [folder.path], provider: "claude", conversation: "c1")
        let path = NativeTranscriptPaths.canonical(file.path)

        // Session "old" read it, then closed (a restart, a cold boot or a swap reopens the conversation under a new id).
        var state = DeckMemoryFlowState()
        state.records["old"] = try DeckMemoryFlowTranscripts.readNew(target, record: nil).record
        XCTAssertTrue(state.forget(session: "old"))
        XCTAssertNil(state.records["old"]); XCTAssertEqual(state.files?[path]?.offset, state.shared(path)?.offset)

        // The new session reads nothing of what is already in the diary ...
        var fresh = target; fresh.notBefore = 1_797_323_400_000   // 15 Dec 08:30 UTC: the reopened session started then
        let none = try DeckMemoryFlowTranscripts.readNew(fresh, record: state.records["new"], shared: state.shared(path))
        XCTAssertEqual(none.bytesRead, 0); XCTAssertTrue(none.pieces.isEmpty)
        // ... and only what was said after.
        let added = try append([user("u2", "08:31:00", "Now the phone.")], to: file)
        let after = try DeckMemoryFlowTranscripts.readNew(fresh, record: none.record, shared: state.shared(path))
        XCTAssertEqual(after.bytesRead, added); XCTAssertEqual(after.pieces.map(\.text), ["Now the phone."])

        // Without a shared position (before this fix) the whole file was read again, to the same result.
        let before = try DeckMemoryFlowTranscripts.readNew(fresh, record: nil)
        XCTAssertGreaterThan(before.bytesRead, added); XCTAssertEqual(before.pieces.map(\.text), ["Now the phone."])

        // A session's own position in this file wins over the shared one.
        let own = try DeckMemoryFlowTranscripts.readNew(fresh, record: after.record, shared: .init(path: path))
        XCTAssertEqual(own.bytesRead, 0)
    }

    func testAStateFileFromBeforeStillReadsAndItsSessionsShareTheirPositions() throws {
        let old = #"{"version":1,"records":{"s1":{"path":"/r/a.jsonl","offset":10,"inode":5},"s2":{"path":"/r/a.jsonl","offset":30,"inode":5}},"hoot":{},"jobs":[],"runs":[]}"#
        let state = try JSONDecoder().decode(DeckMemoryFlowState.self, from: Data(old.utf8))
        XCTAssertNil(state.files); XCTAssertNil(state.records["s1"]?.size)
        XCTAssertEqual(state.shared("/r/a.jsonl")?.offset, 30, "The furthest any earlier session got.")
        XCTAssertNil(state.shared("/r/b.jsonl"))
        var many = DeckMemoryFlowState()
        for index in 0..<(DeckMemoryFlowState.maximumFiles + 5) {
            many.records["s\(index)"] = .init(path: "/r/\(index).jsonl", offset: 1, inode: 1, size: 1, modified: Int64(index))
            _ = many.forget(session: "s\(index)")
        }
        XCTAssertEqual(many.files?.count, DeckMemoryFlowState.maximumFiles)
        XCTAssertNil(many.files?["/r/0.jsonl"], "The longest unchanged file goes first.")
    }

    /// The tool line as it was built before 15 Dec: the whole input scrubbed, then one text picked.
    private func before(_ name: String, _ input: NativeRPCValue) -> String {
        let scrubbed = BackendDeckCoreSecurityActionLog.scrubArguments(input)
        var detail = ""
        for key in DeckMemoryFlowTranscripts.tellingKeys {
            if let value = scrubbed[key].string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { detail = value; break }
        }
        detail = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        if detail.count > 200 { detail = String(detail.prefix(200)) + "…" }
        return detail.isEmpty ? name : name + ": " + detail
    }

    func testAToolLineScrubsOnlyTheTextItKeepsAndSaysTheSame() throws {
        let key = "sk-ant-api03-" + String(repeating: "Q", count: 40)
        let inputs: [(String, NativeRPCValue)] = [
            ("Bash", .object([.init("description", .string("  ")), .init("command", .string("curl -H 'Authorization: Bearer \(key)' https://x.dev"))])),
            ("Write", .object([.init("file_path", .string("/x/a.swift")), .init("content", .string("let key = \"\(key)\"\n" + String(repeating: "x", count: 50_000)))])),
            ("Agent", .object([.init("prompt", .string("Ask Riley about \(key)\nsecond line")), .init("subagent_type", .string("memory"))])),
            ("Read", .object([.init("path", .number(3)), .init("file_path", .string("/x/b.swift"))])),
            ("Grep", .object([.init("pattern", .string("one")), .init("pattern", .string("two"))])),
            ("Bash", .object([.init("command", .string(String(repeating: "echo hi; ", count: 60)))])),
            ("Task", .object([.init("token", .string(key)), .init("subject", .string("Fix it"))])),
            ("Odd", .array([.string("x")])), ("Empty", .object([])), ("Missing", .missing),
        ]
        for (name, input) in inputs {
            let now = DeckMemoryFlowTranscripts.toolLine(name: name, input: input)
            XCTAssertEqual(now, before(name, input), "\(name) says the same as before.")
            XCTAssertFalse(now.contains(key), "\(name) never shows the key.")
        }
    }
}
