import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// In-memory transport and invented chats only. No AI program, installed host or external service.
final class Fin31SessionNamesTests: XCTestCase {
    private actor Wire {
        var frames: [NativeRPCValue] = []
        func receive(_ text: String) throws { frames.append(try NativeRPCValue.parseJSON(Data(text.utf8))) }
        func all() -> [NativeRPCValue] { frames }
    }
    private func meta(_ id: String, root: URL, title: String) -> BackendSessionMeta {
        var input = BackendCreateSessionInput(cwd: root.path)
        input.chat = true
        var meta = BackendSessionMeta(id: id, input: input,
            spawn: .init(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin"))
        meta.title = title; meta.agentSessionId = "conversation-" + id
        return meta
    }

    func testWelcomeListCreatedAndCloudKeepTheSidebarNameAndExplicitLookalikes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-names-" + UUID().uuidString)
        let legacy = "Harbor Lead → Claude Code · Repair counts", shown = "Repair counts · Harbor Lead → Claude Code"
        let generated = meta(UUID().uuidString, root: root, title: legacy)
        let typed = meta(UUID().uuidString, root: root, title: legacy)
        let overlay = meta(UUID().uuidString, root: root, title: legacy)
        let modern = meta(UUID().uuidString, root: root, title: shown)
        let born = meta(UUID().uuidString, root: root, title: legacy)
        let rows = [generated, typed, overlay, modern]
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        for row in rows { try manager.registerChat(row, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil })) }
        let state = NativeStateStore()
        try await state.startSessionLedger()
        try await state.ledgerNote(generated.id, saved: .object([.init("cwd", .string(root.path)),
            .init("agentSessionId", .string(generated.agentSessionId!)),
            .init(NativeOpenSessionLedger.knownConversationsKey, .array([.string("older-fixture-conversation")]))]))
        // The saved-launch title is an explicit rename, not a generated metadata title.
        try await state.ledgerNote(typed.id, saved: .object([.init("cwd", .string(root.path)), .init("title", .string(legacy)),
            .init("agentSessionId", .string(typed.agentSessionId!))]))
        // AI-started jobs need not have a remembered launch. The native rename overlay is shared with the sender.
        SessionNames.rememberGiven(overlay.id, title: legacy)
        let trust = BackendRemoteTrustStore(directory: root.appendingPathComponent("remote"))
        let wire = Wire()
        let host = BackendRemoteHost(trust: trust, manager: manager, state: state, home: root.path,
            hostName: "Fixture Mac", appVersion: "test", privateRoots: [], operations: .init(create: { _, _ in
                try manager.registerChat(born, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
                return born
            }))
        addTeardownBlock {
            SessionNames.rememberGiven(overlay.id, title: nil)
            await host.stop(); await trust.close()
            manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2000)
            try FileManager.default.removeItem(at: root)
        }
        try await host.start()
        let offer = try await trust.createPairingOffer()
        let phone = try await trust.redeem(offer.token, name: "Fixture phone", address: "fixture", publicKey: nil)
        _ = try await trust.approve(phone.device.id, kind: .mine)
        try await trust.setPhoneAccess(phone.device.id, level: .full)
        let accepted = await host.accept(.init(address: "fixture", send: { try await wire.receive($0) }, close: { _, _ in }))
        let connection = try XCTUnwrap(accepted)
        await host.receive(connection, text: #"{"t":"hello","protocol":1,"token":"\#(phone.credential)","device":{"name":"Fixture phone","platform":"ios"}}"#)
        await host.receive(connection, text: #"{"t":"list"}"#)
        await host.receive(connection, text: #"{"t":"create","cwd":"\#(root.path)","provider":"claude"}"#)
        let frames = await wire.all()
        for tag in ["welcome", "sessions"] {
            let frame = try XCTUnwrap(frames.first { $0["t"].string == tag })
            let first = try XCTUnwrap(frame["sessions"].elements?.first)
            XCTAssertEqual(Set(first.fields?.map(\.key) ?? []), Set(["id", "title", "cwd", "provider", "status", "exitCode", "lastActivityAt", "chat"]),
                           "older consumers receive exactly the existing row fields")
            let names = Dictionary((frame["sessions"].elements ?? []).compactMap { row -> (String, String)? in
                guard let id = row["id"].string, let title = row["title"].string else { return nil }; return (id, title)
            }, uniquingKeysWith: { first, _ in first })
            XCTAssertEqual(names[generated.id], shown)
            XCTAssertEqual(names[typed.id], legacy)
            XCTAssertEqual(names[overlay.id], legacy)
            XCTAssertEqual(names[modern.id], shown)
        }
        XCTAssertEqual(frames.first { $0["t"].string == "created" }?["session"]["title"].string, shown)
        let cloud = await host.cloudListed()
        for item in cloud {
            let expected = [typed.id, overlay.id].contains(item.meta.id) ? legacy : shown
            // Real Cloud row encoder; projection happens in the supplying path, without editing the Cloud-page lane.
            let row = BackendCloudChats.row(item, name: nil, projects: [])
            XCTAssertEqual(row.name, expected)
            let encoded = try NativeRPCValue.parseJSON(JSONEncoder().encode(row))
            XCTAssertEqual(encoded["name"].string, expected)
        }
        let known = await host.cloudKnownNames()
        XCTAssertEqual(known[generated.agentSessionId!], shown)
        XCTAssertEqual(known["older-fixture-conversation"], shown)
        XCTAssertEqual(known[typed.agentSessionId!], legacy)
        XCTAssertEqual(known[overlay.agentSessionId!], legacy)
        XCTAssertEqual(manager.list().first { $0.id == generated.id }?.title, legacy, "no stored metadata rewrite")
        let saved = try await state.ledgerGet(typed.id)
        XCTAssertEqual(saved["title"].string, legacy)
    }

    func testSavedConversationUsesTheResolvedNameAndKeepsAnExplicitLookalike() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-archive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("chat.json")
        let legacy = "Harbor Lead → Claude Code · Repair counts"
        let snapshot: NativeRPCValue = .object([.init("conversationId", .string("fixture-conversation")), .init("title", .string(legacy)),
            .init("events", .array([.object([.init("version", .number(1)), .init("kind", .string("user")), .init("id", .string("u1")),
                .init("conversationId", .string("fixture-conversation")), .init("turnId", .string("t1")), .init("sequence", .number(1)),
                .init("provider", .string("claude")), .init("messageId", .string("m1")), .init("at", .number(1)),
                .init("value", .object([.init("text", .string("Please repair the counts"))]))])]))])
        let original = try snapshot.encodedJSON()
        try original.write(to: file)
        let generated = try XCTUnwrap(BackendCloudChatsArchive.appChat(file,
            knownNames: ["fixture-conversation": "Repair counts · Harbor Lead → Claude Code"]))
        XCTAssertEqual(generated.name, "Repair counts · Harbor Lead → Claude Code")
        XCTAssertEqual(BackendCloudChatsArchive.row(generated, id: "saved", projects: []).name, generated.name)
        let typed = try XCTUnwrap(BackendCloudChatsArchive.appChat(file, knownNames: ["fixture-conversation": legacy]))
        XCTAssertEqual(BackendCloudChatsArchive.row(typed, id: "saved", projects: []).name, legacy)
        XCTAssertEqual(BackendCloudChatsArchive.appChat(file, knownNames: [:])?.name, legacy, "unknown provenance is never guessed from a saved title")
        XCTAssertEqual(try Data(contentsOf: file), original, "the saved conversation is untouched")
    }
}
