import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 14 Dec (SYNC-UPLOADER.md, A): 13 of Claude Code's hook side files had names of 109 characters; the service allowed
/// 100, refused the WHOLE 6.4 MB tick with 400, and the Mac sent the same bytes again every ~45 s for 8 days (4.2 GB on
/// his phone's hotspot) with no log line. Now a tool file the service would refuse is not sent, and after a refusal the
/// uploader waits 10 minutes, doubling to 1 hour, instead of sending again at the next round.
@Suite("Cloud chats: a refused tick is not sent again every round; a tool file the service would refuse is left out")
struct CloudChatsRefusedTests {
    final class Refusing: @unchecked Sendable {
        let lock = NSLock()
        var ticks = 0
        var accept = false
        var send: BackendCloudChatsUploader.Send {
            { [self] method, path, _ in
                lock.withLock { () -> (status: Int, data: Data) in
                    if method == "GET" { return (200, Data(#"{"sessions":[]}"#.utf8)) }
                    if path == "/chats/tick" {
                        ticks += 1
                        if accept { return (200, Data(#"{"parts":[],"sessions":{"accepted":true}}"#.utf8)) }
                        return (400, Data(#"{"error":{"code":"invalid_request","message":"bad stream"}}"#.utf8))
                    }
                    return (404, Data(#"{"error":{"code":"not_found"}}"#.utf8))
                }
            }
        }
        var count: Int { lock.withLock { ticks } }
    }

    @Test func aRefusedTickWaitsTenMinutesThenTwentyAndIsNeverSentEachRound() async throws {
        let service = Refusing(), clock = CloudChatsTests.Clock(), dir = CloudChatsTests.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = dir.appendingPathComponent("c1.jsonl")
        try (CloudChatsTests.user(1) + CloudChatsTests.assistant(1)).write(to: history, atomically: true, encoding: .utf8)
        let uploader = BackendCloudChatsUploader(send: service.send, directory: dir.appendingPathComponent("state"), clock: clock.now)
        let listed = [CloudChatsTests.listed(history)]

        #expect(await uploader.round(listed) == .later)
        #expect(service.count == 1)
        // The rounds go on every ~30 s: nothing is sent again for 10 minutes.
        for _ in 0..<19 { clock.advance(30_000); _ = await uploader.round(listed) }
        #expect(service.count == 1, "no re-send of the same bytes inside the wait")
        clock.advance(31_000)
        _ = await uploader.round(listed)
        #expect(service.count == 2, "tried again after 10 minutes")
        // Refused again: now 20 minutes.
        clock.advance(600_000); _ = await uploader.round(listed)
        #expect(service.count == 2)
        clock.advance(600_001); _ = await uploader.round(listed)
        #expect(service.count == 3)
        // Accepted: the wait starts again from 10 minutes at the next refusal.
        service.lock.withLock { service.accept = true }
        clock.advance(BackendCloudChats.refusedWaitMs * 4 + 1)
        #expect(await uploader.round(listed) != .later)
        #expect(await uploader.refusedWait == 0)
    }

    @Test func aToolFileTheServiceWouldRefuseIsNotListedAndTheChatStillIs() throws {
        let home = CloudChatsTests.folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let chat = home.appendingPathComponent("projects/-tmp-p/c1.jsonl")
        let side = home.appendingPathComponent("projects/-tmp-p/c1/tool-results", isDirectory: true)
        try FileManager.default.createDirectory(at: side, withIntermediateDirectories: true)
        try CloudChatsTests.user(1).write(to: chat, atomically: true, encoding: .utf8)
        // His MacBook's shape: a hook side file of 109 characters now fits (the service allows 200).
        let hook = "hook-" + UUID().uuidString.lowercased() + "-SessionStart-" + String(repeating: "a", count: 32) + "-additionalContext.txt"
        let tooLong = String(repeating: "b", count: 201), spaced = "two words.txt", plain = "toolu_01ABC.txt"
        for name in [hook, tooLong, spaced, plain] { try Data("x".utf8).write(to: side.appendingPathComponent(name)) }
        let locator = BackendCloudChatsLocator(claudeHomes: [home.path], codexHomes: [], geminiHome: home.path,
                                               chats: home.appendingPathComponent("chats"), hoot: home.appendingPathComponent("hoot"))
        var meta = CloudChatsTests.meta(id: "s1", tabKey: nil)
        meta.agentSessionId = "c1"
        let source = locator.source(meta)
        #expect(source.raw?.lastPathComponent == "c1.jsonl", "the chat itself still goes up")
        #expect(Set(source.tools.map(\.lastPathComponent)) == [hook, plain])

        #expect(BackendCloudChats.toolNameAllowed(String(repeating: "c", count: 200)))
        #expect(!BackendCloudChats.toolNameAllowed(String(repeating: "c", count: 201)))
        #expect(!BackendCloudChats.toolNameAllowed(""))
        #expect(!BackendCloudChats.toolNameAllowed("a/b.txt"))
        #expect(!BackendCloudChats.toolNameAllowed("é.txt"))
        #expect(BackendCloudChats.toolNameAllowed("A-z_0.9"))
    }
}
