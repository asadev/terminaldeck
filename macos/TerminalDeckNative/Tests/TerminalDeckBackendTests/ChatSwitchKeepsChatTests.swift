import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Picking another account or AI for a chat starts the tab's chat again. When the new one does not start, the chat that
/// was open goes on with its conversation; it ends only once its replacement runs.
@Suite("Chat switch: a replacement that fails keeps the chat", .serialized)
struct ChatSwitchKeepsChatTests {
    private static let fake = #"""
    #!/usr/bin/python3
    import json, sys
    def out(value): print(json.dumps(value), flush=True)
    for line in sys.stdin:
        r = json.loads(line)
        if r.get('type') == 'control_request':
            out({'type':'control_response','response':{'subtype':'success','request_id':r['request_id'],'response':{}}})
        elif r.get('type') == 'user':
            out({'type':'system','subtype':'init','session_id':'scratch-conversation'})
            out({'type':'assistant','message':{'role':'assistant','content':[{'type':'text','text':'Scratch answer'}]}})
            out({'type':'result','subtype':'success','is_error':False,'session_id':'scratch-conversation','result':'Scratch answer'})
    """#
    private func script(_ root: URL, _ name: String, _ text: String) throws -> URL {
        let file = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return file
    }
    private func said(_ chats: BackendSessionChats, _ id: String) async throws -> [String] {
        (try await chats.read(id, cursor: 0, limit: 500)["events"].elements ?? [])
            .filter { $0["kind"].string == "user" }.compactMap { $0["value"]["text"].string }
    }

    @Test(arguments: ["claude", "codex"])
    func aReplacementThatDoesNotStartKeepsTheOpenChat(other: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-switch-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let works = try script(root, "claude", Self.fake), quits = try script(root, "quits", "#!/bin/sh\nexit 3\n")
        let manager = BackendPTYManager(inheritedEnvironment: ["HOME": root.path, "PATH": "/usr/bin:/bin"], onEvent: { _ in })
        let directory = root.appendingPathComponent("chats")
        let chats = BackendSessionChats(manager: manager, directory: directory, publish: { _, _ in })
        func start(_ provider: String, _ command: URL, account: String) async throws -> BackendSessionMeta {
            var input = BackendCreateSessionInput(cwd: root.path, provider: provider); input.chat = true
            return try await chats.launch(input, spawn: .init(provider: provider, command: command.path, args: [], path: "/usr/bin:/bin",
                                                              profile: BackendAccountIdentity(id: account, name: account), tabKey: "one-tab"))
        }
        let open = try await start("claude", works, account: "first-login")
        _ = try await chats.say(open.id, text: "before the switch")
        _ = try await chats.waitForTurn(open.id, timeout: .seconds(5))

        do {
            _ = try await start(other, quits, account: "second-login")
            Issue.record("A program that quits at once must not become the tab's chat")
        } catch let error as NativeRPCError { #expect(error.message.contains("Nothing was switched"), "\(error.message)") }

        #expect(manager.list().map(\.id) == [open.id])
        #expect(manager.list().first?.exitCode == nil)
        #expect(try await said(chats, open.id) == ["before the switch"])
        let folder = BackendSessionChats.tabFolder(directory, key: "one-tab")
        #expect(!FileManager.default.fileExists(atPath: BackendSessionChats.historyFile(folder, provider: .codex).path), "nothing of the failed switch stays")
        _ = try await chats.say(open.id, text: "after the failed switch")
        #expect(try await chats.waitForTurn(open.id, timeout: .seconds(5)).state == .done(answer: "Scratch answer"))

        // A replacement that starts takes the tab over with the whole conversation.
        let next = try await start("claude", works, account: "second-login")
        #expect(manager.list().map(\.id) == [next.id])
        #expect(try await said(chats, next.id) == ["before the switch", "after the failed switch"])
        await chats.endAllForQuit(); manager.killAll()
    }
}
