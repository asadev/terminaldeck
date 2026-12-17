import Foundation
import CryptoKit
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Review R7 (12 Dec): a Gemini conversation past the 4 MiB task-answer budget and the old 8 MiB context cap keeps its
/// context reading, found by the same locator and read from the end; a tail with no reply gives no reading.
final class R12GeminiLongContextTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("R12Gemini-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: NativeTranscriptPaths.canonical(root.path))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func iso(_ ms: Double) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date(timeIntervalSince1970: ms / 1000))
    }

    func testLongGeminiConversationsKeepTheirContextReading() throws {
        let cwd = root.appendingPathComponent("project").path
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let hash = SHA256.hash(data: Data(cwd.utf8)).map { String(format: "%02x", $0) }.joined()
        let started = Date().timeIntervalSince1970 * 1000 - 60_000
        let filler = String(repeating: "a long pasted log line {with braces} and \\\"quotes\\\" ", count: 40)
        let reply = #"{"id":"g-last","timestamp":"\#(iso(started + 9000))","type":"gemini","content":"Done {really}.","tokens":{"input":123456,"output":10,"total":123466},"model":"gemini-2.5-pro"}"#
        for json in [true, false] {
            let home = root.appendingPathComponent(json ? "home-json" : "home-jsonl"), sid = UUID().uuidString.lowercased()
            let file = home.appendingPathComponent(".gemini/tmp/project-slug/chats/session-2026-12-12T01-00-\(sid.prefix(8))." + (json ? "json" : "jsonl"))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var text = ""
            if json {
                // Gemini's pretty-printed record (2-space indent): metadata first, then every message.
                text = "{\n  \"sessionId\": \"\(sid)\",\n  \"projectHash\": \"\(hash)\",\n  \"startTime\": \"\(iso(started + 500))\",\n  \"messages\": [\n"
                var index = 0
                while text.utf8.count < 9 * 1024 * 1024 {
                    text += "    {\n      \"id\": \"u\(index)\",\n      \"timestamp\": \"\(iso(started + 1000))\",\n      \"type\": \"user\",\n      \"content\": [\n        {\n          \"text\": \"\(filler)\"\n        }\n      ]\n    },\n"
                    index += 1
                }
                text += "    " + reply + "\n  ]\n}\n"
            } else {
                text = #"{"sessionId":"\#(sid)","projectHash":"\#(hash)","startTime":"\#(iso(started + 500))","kind":"main"}"# + "\n"
                var index = 0
                while text.utf8.count < 9 * 1024 * 1024 {
                    text += #"{"id":"u\#(index)","timestamp":"\#(iso(started + 1000))","type":"user","content":[{"text":"\#(filler)"}]}"# + "\n"
                    index += 1
                }
                text += reply + "\n"
            }
            try text.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertGreaterThan(text.utf8.count, 8 * 1024 * 1024, "larger than both limits")
            // Found by its known ID and by folder + start, as the header's reader asks.
            for known in [sid, nil] as [String?] {
                let target = try XCTUnwrap(try BackendTaskAgentTranscripts.target(provider: "gemini", configDirectory: home.path, cwd: cwd,
                                                                                createdAt: started, knownID: known), "json \(json), known \(known != nil)")
                XCTAssertEqual(target.path, file.path)
                let reading = try BackendUsageService.geminiContext(target: target, now: started + 10_000)
                XCTAssertEqual(reading["state"].string, "ok", "json \(json)")
                XCTAssertEqual(reading["tokens"].number, 123456)
                XCTAssertEqual(reading["window"].number, 1_048_576)
                XCTAssertEqual(reading["model"].string, "gemini-2.5-pro")
            }
            // The task answer keeps its own budget: a whole-record JSON past it gives no answer instead of a parse failure.
            if json {
                let target = try XCTUnwrap(try BackendTaskAgentTranscripts.target(provider: "gemini", configDirectory: home.path, cwd: cwd, createdAt: 0, knownID: sid))
                XCTAssertNil(try BackendTaskAgentTranscripts.geminiAnswer(target))
            }
            // A read that finds no reply in its bounded tail answers no reading (never an older figure).
            try (String(text.prefix(text.count - reply.count - 10)) + "\n").write(to: file, atomically: true, encoding: .utf8)
            let cut = try XCTUnwrap(try BackendTaskAgentTranscripts.target(provider: "gemini", configDirectory: home.path, cwd: cwd, createdAt: 0, knownID: sid))
            XCTAssertEqual(try BackendUsageService.geminiContext(target: cut, now: started + 10_000), .null, "json \(json)")
        }
    }
}
