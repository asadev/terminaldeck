import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec: handing a session to another AI read the last 64 MB of its record every time. It now reads the record from
/// its end, only as far as the hand-over needs. A normal chat is handed over exactly as before (lines and characters cut
/// by chunk edges, a half-written last line, a record that grows meanwhile); a big one hands the new AI the same
/// conversation from a bounded read.
final class SessionHandoverReadTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("handover-read-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func person(_ n: Int, _ text: String) -> String {
        #"{"type":"user","uuid":"u\#(n)","timestamp":"2026-12-15T08:00:00.000Z","sessionId":"c1","cwd":"/x","message":{"role":"user","content":"\#(text)"}}"#
    }
    private func answer(_ n: Int, _ text: String) -> String {
        #"{"type":"assistant","uuid":"a\#(n)","timestamp":"2026-12-15T08:00:01.000Z","sessionId":"c1","message":{"id":"msg_\#(n)","role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"\#(text)"}]}}"#
    }
    /// The bulk of a real record: tool output, which is nobody's words.
    private func toolResult(_ n: Int, _ bytes: Int) -> String {
        #"{"type":"user","uuid":"t\#(n)","timestamp":"2026-12-15T08:00:02.000Z","sessionId":"c1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_\#(n)","content":"\#(String(repeating: "o", count: bytes))"}]}}"#
    }
    private func codex(_ kind: String, _ text: String) -> String {
        #"{"timestamp":"2026-12-15T08:00:00.000Z","type":"event_msg","payload":{"type":"\#(kind)","message":"\#(text)"}}"#
    }
    private func record(_ name: String, _ lines: [String], half: String = "", provider: String = "claude") throws -> (target: DeckMemoryFlowRecordTarget, size: Int64) {
        let data = Data((lines.map { $0 + "\n" }.joined() + half).utf8)
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        return (DeckMemoryFlowRecordTarget(path: file.path, roots: [folder.path], provider: provider, conversation: "c1"), Int64(data.count))
    }
    private func turns(_ pieces: [DeckMemoryFlowPiece]) -> [BackendSessionAIHandover.Turn] {
        BackendSessionAIHandover.turns(pieces, ai: "Claude Code", account: "me@x")
    }
    private func handoverEnough(_ pieces: [DeckMemoryFlowPiece]) -> Bool {
        BackendSessionAIHandover.enough(BackendSessionAIHandover.turns(pieces, ai: "", account: ""))
    }

    /// A set-up screen answered after more than 120 tries (it was ten minutes) still gets the conversation; a session
    /// that ended is left alone.
    func testTheConversationIsOfferedForAsLongAsTheSessionLives() async {
        let tries = BackendF4Box(0)
        await BackendSessionAIHandover.untilTaken(alive: { true }, pause: .milliseconds(1)) {
            tries.update { $0 += 1 }
            if tries.value < 200 { throw NativeRPCError(code: "setup-needed", message: "A trust screen is showing.") }
        }
        XCTAssertEqual(tries.value, 200)
        tries.value = 0
        await BackendSessionAIHandover.untilTaken(alive: { tries.value < 3 }, pause: .milliseconds(1)) {
            tries.update { $0 += 1 }
            throw NativeRPCError(code: "brief-not-delivered", message: "The session ended.")
        }
        XCTAssertEqual(tries.value, 3)
    }

    func testMalformedInBudgetGeminiRecordRefusesHandover() throws {
        let malformed = try record("session.json", [], half: "{" + String(repeating: " ", count: 1_048_575), provider: "gemini")
        let read = try DeckMemoryFlowTranscripts.readNew(malformed.target, record: nil)
        XCTAssertEqual(read.bytesRead, malformed.size)
        XCTAssertTrue(read.useTurnSignal)
        XCTAssertThrowsError(try BackendSessionAIHandover.readTail(malformed.target, enough: handoverEnough))
    }

    func testANormalChatHandsOverExactlyAsBeforeWhateverTheChunk() throws {
        var lines: [String] = []
        for n in 0..<12 {
            lines.append(person(n, "سلام \(n): fix the café login 🦉"))
            lines.append(toolResult(n, 300))
            lines.append(answer(n, "Done \(n): the token was stale, ٹھیک ہے ✅"))
            if n == 5 { lines.append("") }
        }
        let claude = try record("c1.jsonl", lines, half: person(99, "still being written"))
        let rollout = (0..<6).flatMap { n in [codex("user_message", "Codex question \(n) é"), codex("agent_message", "Codex answer \(n) 🦉")] }
            + [#"{"timestamp":"2026-12-15T08:00:09.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"text","text":"another shape"}]}}}"#]
        let codexRecord = try record("rollout.jsonl", rollout, half: codex("user_message", "half"), provider: "codex")
        for (target, size) in [claude, codexRecord] {
            let before = try DeckMemoryFlowTranscripts.readNew(target, record: nil)
            XCTAssertFalse(before.pieces.isEmpty); XCTAssertEqual(before.bytesRead, size)
            XCTAssertFalse(before.pieces.contains { $0.text == "another shape" || $0.text.contains("still being written") || $0.text == "half" })
            // One byte cuts every line and every Urdu letter and emoji; 1 MB is bigger than the whole record.
            for chunk in [1, 7, 64, 1024 * 1024] {
                let after = try BackendSessionAIHandover.readTail(target, chunk: chunk, enough: handoverEnough)
                XCTAssertEqual(after.pieces, before.pieces, "\(target.provider), chunk \(chunk)")
                XCTAssertEqual(after.bytesRead, size, "a normal chat is read whole, as before")
            }
        }
        let before = turns(try DeckMemoryFlowTranscripts.readNew(claude.target, record: nil).pieces)
        let after = turns(try BackendSessionAIHandover.readTail(claude.target, chunk: 7, enough: handoverEnough).pieces)
        XCTAssertEqual(BackendSessionAIHandover.render(after), BackendSessionAIHandover.render(before))
        XCTAssertEqual(BackendSessionAIHandover.message(turns: after, from: "Claude Code", to: "Codex", recordPath: "/d/r.md"),
                       BackendSessionAIHandover.message(turns: before, from: "Claude Code", to: "Codex", recordPath: "/d/r.md"))

        // A record that grows while it is read: what is added (the half line finished, a new message) waits.
        let expected = try DeckMemoryFlowTranscripts.readNew(claude.target, record: nil).pieces
        var grew = false
        let growing = try BackendSessionAIHandover.readTail(claude.target, chunk: 64) { pieces in
            if !grew, let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: claude.target.path)) {
                _ = try? handle.seekToEnd(); try? handle.write(contentsOf: Data(("\n" + person(100, "added meanwhile") + "\n").utf8)); try? handle.close()
                grew = true
            }
            return handoverEnough(pieces)
        }
        XCTAssertTrue(grew); XCTAssertEqual(growing.pieces, expected); XCTAssertEqual(growing.bytesRead, claude.size)
    }

    /// In the app: up to 64 MB read before, at most `readCap` (16 MB) now, and usually far less. Here at a small scale:
    /// a 6 MB record, a 2 MB cap, 128 KB chunks, 200,000 bytes of conversation to reach.
    func testABigRecordHandsOverTheSameConversationReadingOnlyItsEnd() throws {
        XCTAssertLessThan(BackendSessionAIHandover.readCap, DeckMemoryFlowTranscripts.maximumFirstReadBytes)
        let cap: Int64 = 2 * 1024 * 1024, chunk = 128 * 1024, reach = 200_000
        var lines: [String] = []
        for n in 0..<1_500 {
            lines.append(person(n, "question \(n) " + String(repeating: "q", count: 300)))
            lines.append(toolResult(n, 1_500))
            lines.append(answer(n, "answer \(n) " + String(repeating: "a", count: 1_500)))
        }
        let big = try record("big.jsonl", lines)
        let before = try DeckMemoryFlowTranscripts.readNew(big.target, record: nil)
        XCTAssertEqual(before.bytesRead, big.size, "the old hand-over read all of it")
        let after = try BackendSessionAIHandover.readTail(big.target, cap: cap, chunk: chunk) {
            BackendSessionAIHandover.enough(BackendSessionAIHandover.turns($0, ai: "", account: ""), reach: reach)
        }
        XCTAssertLessThanOrEqual(after.bytesRead, cap / 2); XCTAssertLessThan(after.bytesRead * 5, before.bytesRead)
        let old = turns(before.pieces), new = turns(after.pieces)
        XCTAssertLessThan(new.count, old.count)
        XCTAssertEqual(Array(old.suffix(new.count)), new, "its record is the newest part, word for word")
        XCTAssertGreaterThanOrEqual(new.reduce(0) { $0 + $1.text.utf8.count }, reach)
        let kept = BackendSessionAIHandover.carried(old)
        XCTAssertEqual(BackendSessionAIHandover.carried(new), kept, "the new AI is handed the same conversation")
        let oldMessage = BackendSessionAIHandover.message(turns: old, from: "Claude Code", to: "Codex", recordPath: "/d/r.md")
        let newMessage = BackendSessionAIHandover.message(turns: new, from: "Claude Code", to: "Codex", recordPath: "/d/r.md")
        XCTAssertEqual(newMessage, oldMessage.replacingOccurrences(of: "the \(old.count - kept.count) earlier messages are",
                                                                   with: "the \(new.count - kept.count) earlier messages are"),
                       "only the count of earlier messages (all of them in its record) differs")

        // Mostly tool output, little talk: the read stops at the cap.
        var sparse: [String] = []
        for n in 0..<30 { sparse += [person(n, "check \(n)"), toolResult(n, 100_000), answer(n, "checked \(n)")] }
        let heavy = try record("heavy.jsonl", sparse)
        let whole = turns(try DeckMemoryFlowTranscripts.readNew(heavy.target, record: nil).pieces)
        let capped = try BackendSessionAIHandover.readTail(heavy.target, cap: cap, chunk: chunk) {
            BackendSessionAIHandover.enough(BackendSessionAIHandover.turns($0, ai: "", account: ""), reach: reach)
        }
        XCTAssertGreaterThan(heavy.size, cap); XCTAssertEqual(capped.bytesRead, cap)
        let newest = turns(capped.pieces)
        XCTAssertFalse(newest.isEmpty); XCTAssertLessThan(newest.count, whole.count)
        XCTAssertEqual(Array(whole.suffix(newest.count)), newest)
    }
    func testAToolOnlyTailPointsToTheEarlierTranscript() throws {
        let file = try record("tools.jsonl", [person(0, "keep this context"), toolResult(1, 4_096), toolResult(2, 4_096)])
        let tail = try BackendSessionAIHandover.readTail(file.target, cap: 5_000, chunk: 512) { _ in false }
        let sources = [try XCTUnwrap(tail.earlierTranscript)]
        XCTAssertTrue(turns(tail.pieces).isEmpty)
        let record = BackendSessionAIHandover.render([], earlierTranscripts: sources)
        XCTAssertTrue(record.contains(file.target.path))
        XCTAssertFalse(record.contains("Nothing has been said"))
        let message = BackendSessionAIHandover.message(turns: [], from: "Claude Code", to: "Codex",
                                                       recordPath: "/d/r.md", earlierTranscripts: sources)
        XCTAssertTrue(message.contains("source transcripts"))
        XCTAssertFalse(message.contains("Nothing has been said"))
        XCTAssertFalse(message.contains("every word under every AI"))
    }

    func testARecordTruncatedBetweenChunksFailsTheHandoverRead() throws {
        let file = try record("truncated.jsonl", [person(0, "hello"), toolResult(1, 8_192)])
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file.target.path))
        defer { try? handle.close() }
        var truncated = false
        XCTAssertThrowsError(try BackendSessionAIHandover.readTail(file.target, chunk: 512) { _ in
            if !truncated {
                do { try handle.truncate(atOffset: 0); truncated = true }
                catch { XCTFail("Could not truncate the fixture: \(error)") }
            }
            return false
        })
        XCTAssertTrue(truncated)
    }

}
