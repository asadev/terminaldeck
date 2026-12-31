import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec (SV1): a part answered `chat_unreadable` (the service cannot read its record of that ONE chat) was sent again,
/// the same bytes, every ~30 s for ever. Now that chat waits longer each time, up to a day, and no other chat waits.
@Suite("Cloud chats: a chat the service cannot read waits by itself, longer each time")
struct CloudChatsUnreadableTests {
    /// Takes every part and piece, except those of `damaged`, which get `code`.
    final class Service: @unchecked Sendable {
        let lock = NSLock()
        var code: String? = "chat_unreadable"
        var sent: [String: Int] = [:]
        let damaged = "tab-bad"
        func count(_ session: String) -> Int { lock.withLock { sent[session] ?? 0 } }
        func answer(_ code: String?) { lock.withLock { self.code = code } }
        var send: BackendCloudChatsUploader.Send {
            { [self] method, path, body in
                try lock.withLock { () -> (status: Int, data: Data) in
                    if method == "GET" { return (200, Data(#"{"sessions":[]}"#.utf8)) }
                    let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
                    if path == "/chats/piece" {
                        let session = object["session"] as? String ?? ""
                        sent[session, default: 0] += 1
                        if session == damaged, let code { return (500, Data(#"{"error":{"code":"\#(code)"}}"#.utf8)) }
                        return (200, Data(#"{"ok":true}"#.utf8))
                    }
                    guard path == "/chats/tick" else { return (404, Data(#"{"error":{"code":"not_found"}}"#.utf8)) }
                    var answers: [[String: Any]] = []
                    for part in object["parts"] as? [[String: Any]] ?? [] {
                        let session = part["session"] as? String ?? "", stream = part["stream"] as? String ?? ""
                        if stream == "raw" { sent[session, default: 0] += 1 }
                        if session == damaged, let code { answers.append(["session": session, "stream": stream, "ok": false, "code": code]) }
                        else { answers.append(["session": session, "stream": stream, "ok": true]) }
                    }
                    return (200, try JSONSerialization.data(withJSONObject: ["parts": answers]))
                }
            }
        }
    }

    struct Desk {
        let service = Service(), clock = CloudChatsTests.Clock(), dir = CloudChatsTests.folder()
        let bad: URL, good: URL, uploader: BackendCloudChatsUploader
        var listed: [BackendCloudChats.Listed] { [CloudChatsTests.listed(bad, id: "tab-bad"), CloudChatsTests.listed(good, id: "tab-good")] }
        init() throws {
            bad = dir.appendingPathComponent("bad.jsonl"); good = dir.appendingPathComponent("good.jsonl")
            for file in [bad, good] { try CloudChatsTests.user(1).write(to: file, atomically: true, encoding: .utf8) }
            uploader = BackendCloudChatsUploader(send: service.send, directory: dir.appendingPathComponent("state"), clock: clock.now)
        }
        func round(after ms: Int64 = 0) async { clock.advance(ms); _ = await uploader.round(listed) }
    }

    @Test func itWaitsLongerEachTimeUpToADayAndTheOtherChatGoesOn() async throws {
        let desk = try Desk()
        defer { try? FileManager.default.removeItem(at: desk.dir) }
        await desk.round()
        #expect(desk.service.count("tab-bad") == 1 && desk.service.count("tab-good") == 1)
        // The other chat grows and goes up at the very next round; the damaged one is not sent with it.
        try CloudChatsTests.append(CloudChatsTests.assistant(1), to: desk.good)
        await desk.round(after: 30_000)
        #expect(desk.service.count("tab-good") == 2 && desk.service.count("tab-bad") == 1)
        // One minute, then two, then four, never more than a day.
        await desk.round(after: 30_000)
        #expect(desk.service.count("tab-bad") == 2)
        await desk.round(after: 119_999)
        #expect(desk.service.count("tab-bad") == 2)
        await desk.round(after: 1)
        #expect(desk.service.count("tab-bad") == 3)
        for _ in 0..<12 { await desk.round(after: BackendCloudChats.unreadableWaitMaxMs) }
        let tries = desk.service.count("tab-bad")
        #expect(tries == 15, "tried once at every longest wait")
        await desk.round(after: BackendCloudChats.unreadableWaitMaxMs - 1)
        #expect(desk.service.count("tab-bad") == tries)
        await desk.round(after: 1)
        #expect(desk.service.count("tab-bad") == tries + 1)
        #expect(await desk.uploader.refusedUntil == 0, "no chat but this one ever waited")
    }

    @Test func aChangedChatAndAnotherAnswerStartFresh() async throws {
        let desk = try Desk()
        defer { try? FileManager.default.removeItem(at: desk.dir) }
        await desk.round(); await desk.round(after: 60_000); await desk.round(after: 120_000)
        #expect(desk.service.count("tab-bad") == 3) // now waiting 4 minutes
        // He writes in that chat: tried at once, and the wait is a minute again.
        try CloudChatsTests.append(CloudChatsTests.assistant(1), to: desk.bad)
        await desk.round(after: 1_000)
        #expect(desk.service.count("tab-bad") == 4)
        await desk.round(after: 59_999)
        #expect(desk.service.count("tab-bad") == 4)
        // Another answer: no wait of this kind is left.
        desk.service.answer("bad_bytes")
        await desk.round(after: 1)
        #expect(desk.service.count("tab-bad") == 5)
        await desk.round(after: 1_000)
        #expect(desk.service.count("tab-bad") == 6)
        // The service can read it again: everything goes up, nothing is left to send.
        desk.service.answer(nil)
        await desk.round(after: 1_000)
        #expect(desk.service.count("tab-bad") == 7)
        await desk.round(after: 1_000)
        #expect(desk.service.count("tab-bad") == 7)
        let whole = Int64(try Data(contentsOf: desk.bad).count), held = await desk.uploader.state.sessions["tab-bad"]?.streams["raw"]?.length
        #expect(held == whole)
    }

    @Test func aBigHistoryItCannotReadNeverHoldsTheOthersPieces() async throws {
        let desk = try Desk()
        defer { try? FileManager.default.removeItem(at: desk.dir) }
        // Both too big for a tick: they go up as pieces, the first in the list (the damaged one) first.
        let line = CloudChatsTests.toolTraffic(1)
        let big = String(repeating: line, count: BackendCloudChats.partRawBytes * 2 / line.utf8.count)
        for file in [desk.bad, desk.good] { try CloudChatsTests.append(big, to: file) }
        await desk.round()
        for _ in 0..<40 { _ = await desk.uploader.catchUpStep(desk.listed) }
        #expect(desk.service.count("tab-bad") >= 1)
        #expect(desk.service.count("tab-good") >= 1, "the other chat's pieces go up")
        #expect(await desk.uploader.refusedUntil == 0, "the answer about one chat makes no other chat wait")
        let tries = desk.service.count("tab-bad")
        for _ in 0..<5 { _ = await desk.uploader.catchUpStep(desk.listed) }
        #expect(desk.service.count("tab-bad") == tries)
    }
}
