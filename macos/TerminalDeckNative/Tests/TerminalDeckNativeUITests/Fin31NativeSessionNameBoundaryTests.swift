import CryptoKit
import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

@MainActor
final class Fin31NativeSessionNameBoundaryTests: XCTestCase {
    private let legacy = "Harbor Lead → Claude Code · Repair counts"
    private let shown = "Repair counts · Harbor Lead → Claude Code"

    private actor CloudUpload {
        var ticks: [NativeRPCValue] = []
        func send(_ method: String, _ path: String, _ data: Data) throws -> (status: Int, data: Data) {
            if path.hasPrefix("/chats/head") { return (200, Data("{\"sessions\":[]}".utf8)) }
            if path == "/chats/tick" {
                ticks.append(try NativeRPCValue.parseJSON(data))
                return (200, Data("{\"parts\":[],\"sessions\":{\"accepted\":true}}".utf8))
            }
            throw CloudFailure.unavailable
        }
        func sentNames() -> [String: String] {
            Dictionary(ticks.flatMap { $0["sessions"].elements ?? [] }.compactMap { value in
                guard let id = value["sessionId"].string, let name = value["name"].string else { return nil }
                return (id, name)
            }, uniquingKeysWith: { _, last in last })
        }
    }

    func testCloudCollectorUploadsTheLedgerResolvedNameWithoutASidebarOverrideOrSecondProjection() async throws {
        let supplied = try await rows()
        let sidebar = SIDEBARProjectStore.shared, before = sidebar.sessionTitles
        defer { sidebar.sessionTitles = before }
        let sessions = supplied.map { raw, _ -> BackendCloudChatsListedSession in
            XCTAssertNil(NativeSessionNames.shared.names[raw.id], "the explicit name comes from the ledger, not an in-memory rename")
            sidebar.sessionTitles[raw.id] = "Stale sidebar title"
            var resolved = raw
            resolved.title = BackendSessionShownNames.shared.title(raw)
            return .init(meta: resolved, status: "idle", lastUsedAt: 50_000)
        }
        let names = NativeCloudChats.collectedNames(sessions)
        let listed = sessions.map { BackendCloudChats.Listed(row: BackendCloudChats.row($0, name: names[$0.meta.id], projects: []), source: .none) }
        let wire = CloudUpload()
        let uploader = BackendCloudChatsUploader(send: { try await wire.send($0, $1, $2) }, directory: nil, clock: { 60_000 })
        let outcome = await uploader.round(listed)
        XCTAssertEqual(outcome, .sent(parts: 0, list: true))
        let sent = await wire.sentNames()
        for (raw, expected) in supplied {
            XCTAssertEqual(names[raw.id], expected)
            XCTAssertEqual(sent[BackendCloudChats.cloudID(raw)], expected)
            XCTAssertEqual(raw.title, legacy, "a display fix does not rewrite manager metadata")
        }
    }

    /// The native sending sites see raw metadata, exactly as with the older running host.
    private func rows() async throws -> [(BackendSessionMeta, String)] {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-native-send-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .memory)
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: data.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in data.appendingPathComponent("hoot").path })
        try await store.startSessionLedger()
        var rows: [(BackendSessionMeta, String)] = []
        for typed in [false, true] {
            var input = BackendCreateSessionInput(cwd: "/work/harbor", provider: "claude")
            input.chat = true; input.tabKey = UUID().uuidString
            var meta = BackendSessionMeta(id: UUID().uuidString, input: input,
                spawn: .init(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin", tabKey: input.tabKey))
            meta.title = legacy
            try root.preparedSessions.manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
            var saved = NativeRPCValue.object([.init("cwd", .string(meta.cwd)), .init("tabKey", .string(try XCTUnwrap(meta.tabKey)))])
            if typed { saved = saved.setting("title", .string(legacy)) }
            try await store.ledgerNote(meta.id, saved: saved)
            rows.append((meta, typed ? legacy : shown))
        }
        BackendSessionShownNames.shared.bind(manager: root.preparedSessions.manager, state: state)
        addTeardownBlock {
            await state.stop(); try await root.shutdown()
            try FileManager.default.removeItem(at: data)
        }
        return rows
    }

    private func unsealed(_ text: String, key: SymmetricKey) throws -> NativeRPCValue {
        var base = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base.count % 4 != 0 { base += "=" }
        let box = try AES.GCM.SealedBox(combined: XCTUnwrap(Data(base64Encoded: base)))
        return try NativeRPCValue.parseJSON(AES.GCM.open(box, using: key))
    }

    func testP1NoticeSealedTitleAndPreviewAgreeWithoutChangingQuestionOrReply() async throws {
        let rows = try await rows(), key = SymmetricKey(size: .bits256)
        let question = "Question → Worker · keep these words", reply = "Reply → Worker · also unchanged"
        let snapshot = NativeRPCValue.object([
            .init("pending", .array([.object([.init("title", .string(question))])])),
            .init("events", .array([.object([.init("version", .number(1)), .init("kind", .string("message")),
                .init("id", .string("fixture-event")), .init("conversationId", .string("fixture-conversation")),
                .init("turnId", .string("fixture-turn")), .init("sequence", .number(1)), .init("provider", .string("claude")),
                .init("messageId", .string("fixture-message")), .init("at", .number(1)), .init("value", .object([.init("text", .string(reply))]))])]))])
        for (meta, expected) in rows {
            for (kind, preview) in [("input-needed", question), ("completed", reply)] {
                let notice = try XCTUnwrap(NativePhonePushWatcher.notice(.init(source: meta.id, conversation: "fixture", kind: kind),
                    snapshot: snapshot, meta: meta, agent: "Fixture agent"))
                XCTAssertEqual(notice.title, expected)
                XCTAssertEqual(notice.preview, preview)
                let wants = BackendPhonePush.Wants(preview: true)
                let alert = BackendPhonePush.alert(notice, wants: wants)
                XCTAssertEqual(alert.body, expected + ": " + preview)
                let sealed = try BackendPhonePush.seal(notice, wants: wants, hostID: "fixture", mac: "Fixture Mac", at: Date(timeIntervalSince1970: 1), key: key)
                let payload = try unsealed(sealed, key: key)
                XCTAssertEqual(payload["title"].string, expected)
                XCTAssertEqual(payload["preview"].string, preview)
            }
        }
    }

    func testP2NeedsYouWidgetFrameAndSealedPushSnapshotResolveBeforeTheCap() async throws {
        let rows = try await rows(), key = SymmetricKey(size: .bits256)
        for (meta, expected) in rows {
            let session = NativeWidgetInputs.waitingSession(meta, seat: "Fixture seat")
            let snapshot = DeckWidgetSnapshot(updatedAt: 1, connected: true, needsYouCount: 1, needsYou: [session])
            let frame = try BackendWidgets.frame(snapshot)
            XCTAssertEqual(frame.value["snapshot"]["needsYou"].elements?.first?["name"].string, expected)
            let wire = try BackendWidgets.wire(snapshot)
            let notice = BackendPhonePush.Notice(kind: .needsYou, session: meta.id, agent: "Fixture agent", title: expected, folder: meta.cwd)
            let sealed = try BackendPhonePush.seal(notice, wants: .init(), hostID: "fixture", mac: "Fixture Mac", at: Date(timeIntervalSince1970: 1), key: key, widgetSnapshot: wire)
            XCTAssertEqual(try unsealed(sealed, key: key)["widgetSnapshot"]["needsYou"].elements?.first?["name"].string, expected)
        }
        var long = rows[0].0
        long.title = "Harbor Lead → Claude Code · " + String(repeating: "Distinct title ", count: 10)
        XCTAssertEqual(NativeWidgetInputs.waitingSession(long, seat: nil).name,
            String((String(repeating: "Distinct title ", count: 10).trimmingCharacters(in: .whitespaces) + " · Harbor Lead → Claude Code").prefix(80)))
    }

    func testP3PhoneActivityNamesResolveBeforeAddingTheFolder() async throws {
        for (meta, expected) in try await rows() {
            let label = NativePhoneActivityNames.label(meta)
            XCTAssertEqual(label, "harbor · " + expected)
            let table: [BackendSystemActivity.Entry] = [.init(pid: 42, ppid: 1, uid: 0, birth: 0, name: "fixture")]
            let (name, kind) = BackendSystemActivity.groupName(42, table: table, parent: [42: 1], roots: [42: label])
            let wire = BackendSystemActivity.Group(name: name, kind: kind, cpu: 1, memory: 42, processes: 1).wire
            XCTAssertEqual(wire["name"].string, "harbor · " + expected)
        }
    }

    func testP4BrowserRowsOwnerAndAttachAndShotNoticesAgree() async throws {
        let rows = try await rows()
        let browser = NameBoundaryBrowser(rows: rows.map { $0.0 })
        let control = BackendRemoteServeBrowserControl(operations: browser)
        let context = NativeRPCContext(caller: .pairedDevice, ownerID: "fixture")
        func answer(_ tag: String, fields: [NativeRPCValue.Field] = []) async throws -> NativeRPCValue {
            guard case .message(let request) = BackendRemoteProtocol.parseClientMessage(.object([.init("t", .string(tag))] + fields)) else {
                throw NativeRPCError.invalidArguments("Fixture request")
            }
            return await control.answer(request, deviceID: "fixture", kind: .mine, context: context).value
        }
        for (meta, expected) in rows {
            let bound = try await answer("browser.window.bind", fields: [.init("id", .string("window")), .init("session", .string(meta.id))])
            XCTAssertEqual(bound["sessions"].elements?.first { $0["id"].string == meta.id }?["title"].string, expected)
            XCTAssertEqual(bound["windows"].elements?.first?["sessionTitle"].string, expected)
            XCTAssertTrue((bound["notice"].string ?? "").hasSuffix(" in " + expected + "."))
            let shot = try await answer("browser.window.shot", fields: [.init("id", .string("window")), .init("session", .string(meta.id))])
            XCTAssertTrue((shot["notice"].string ?? "").hasSuffix(" to " + expected + "."))
        }
    }
}

@MainActor
private final class NameBoundaryBrowser: BackendRemoteServeBrowserOperations {
    let bindings = BackendBrowserBindings()
    let rows: [BackendSessionMeta]
    init(rows: [BackendSessionMeta]) {
        self.rows = rows
        bindings.observe(.init(tabID: "window", viewID: "fixture-window", url: "https://example.invalid", title: "Preview"))
    }
    func isMine(_ deviceID: String) async -> Bool { true }
    func list(context: NativeRPCContext) async throws -> [BackendRemoteServeBrowserWindow] { [.init(id: "window", title: "Preview")] }
    func sessions(context: NativeRPCContext) async throws -> [BackendRemoteServeBrowserSession] { NativeCompositionProduction.browserSessionRows(rows) }
    func open(url: String, profile: String, isolated: Bool, context: NativeRPCContext) async throws -> String? { nil }
    func go(id: String, url: String, context: NativeRPCContext) async throws {}
    func history(id: String, move: String, context: NativeRPCContext) async throws {}
    func close(id: String, context: NativeRPCContext) async throws {}
    func attach(id: String, sessionID: String, context: NativeRPCContext) async throws -> BrowserBoundWindow { try bindings.attach(id, to: .init(sessionId: sessionID)) }
    func detach(id: String, context: NativeRPCContext) async throws { bindings.detach(id) }
    func capture(id: String, context: NativeRPCContext) async throws -> BackendRemoteServeBrowserCapture {
        .init(path: "/fixture/shot.png", width: 100, height: 100, preview: Data())
    }
    func write(sessionID: String, data: String, context: NativeRPCContext) async throws {}
    func wait(milliseconds: Int) async throws {}
}
