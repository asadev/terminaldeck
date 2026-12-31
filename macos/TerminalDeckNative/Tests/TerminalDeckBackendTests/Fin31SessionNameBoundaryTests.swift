import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Invented rows, the real in-memory ledger/projection and final payload encoders. No host or AI starts.
@MainActor
final class Fin31SessionNameBoundaryTests: XCTestCase {
    private let legacy = "Harbor Lead → Claude Code · Repair counts"
    private let shown = "Repair counts · Harbor Lead → Claude Code"

    private struct Rig {
        let data: URL
        let root: BackendCompositionRoot
        let state: BackendCompositionState
        let rows: [BackendSessionMeta]
        let expected: [String: String]
    }
    private func rig() async throws -> Rig {
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-send-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .memory)
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: data.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in data.appendingPathComponent("hoot").path })
        try await store.startSessionLedger()
        var rows: [BackendSessionMeta] = []
        for index in 0..<3 {
            var input = BackendCreateSessionInput(cwd: data.path, provider: "claude")
            input.chat = true; input.tabKey = UUID().uuidString
            var meta = BackendSessionMeta(id: UUID().uuidString, input: input,
                spawn: .init(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin", tabKey: input.tabKey))
            meta.title = legacy; meta.agentSessionId = UUID().uuidString
            try root.preparedSessions.manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
            var saved = NativeRPCValue.object([.init("cwd", .string(data.path)), .init("tabKey", .string(try XCTUnwrap(meta.tabKey))),
                .init("agentSessionId", .string(try XCTUnwrap(meta.agentSessionId))),
                .init(NativeOpenSessionLedger.knownConversationsKey, .array([.string("older-" + meta.id)]))])
            if index == 1 { saved = saved.setting("title", .string(legacy)) }
            try await store.ledgerNote(meta.id, saved: saved)
            if index == 2 { SessionNames.rememberGiven(meta.id, title: legacy) }
            rows.append(meta)
        }
        BackendSessionShownNames.shared.bind(manager: root.preparedSessions.manager, state: state)
        let overlay = rows[2].id
        addTeardownBlock {
            SessionNames.rememberGiven(overlay, title: nil)
            await state.stop(); try await root.shutdown()
            try FileManager.default.removeItem(at: data)
        }
        return Rig(data: data, root: root, state: state, rows: rows,
            expected: [rows[0].id: shown, rows[1].id: legacy, rows[2].id: legacy])
    }

    func testSupplierAgreesWithCloudListedAndFollowsCommittedRenameWithoutCaching() async throws {
        let rig = try await rig()
        let trust = BackendRemoteTrustStore(directory: rig.data.appendingPathComponent("remote"))
        let endpoint = BackendRemoteHost(trust: trust, manager: rig.root.preparedSessions.manager, state: rig.root.state,
            home: rig.data.path, hostName: "Fixture Mac", appVersion: "test", privateRoots: [])
        // No endpoint starts. This reads the same ledger as welcome/list without a network connection.
        for item in await endpoint.cloudListed() {
            XCTAssertEqual(BackendSessionShownNames.shared.title(try XCTUnwrap(rig.rows.first { $0.id == item.meta.id })), item.meta.title)
            XCTAssertEqual(item.meta.title, rig.expected[item.meta.id])
        }
        let typed = rig.rows[1]
        try await rig.root.state.ledgerUpdate(typed.id, patch: .object([.init("title", .string("  My exact title  "))]))
        XCTAssertEqual(BackendSessionShownNames.shared.title(typed), "  My exact title  ")
        XCTAssertEqual(rig.root.preparedSessions.manager.list().first { $0.id == typed.id }?.title, legacy)
        await trust.close()
    }

    func testP5ArtifactPanelScopesAndDetailsUseResolvedNamesOnce() async throws {
        let rig = try await rig()
        let scanned = NativeRPCValue.object([
            .init("root", .string(rig.data.path)), .init("sessionsScanned", .number(3)),
            .init("sessions", .array(rig.rows.map { .object([.init("sessionId", .string($0.id)), .init("files", .number(1)), .init("at", .number(1))]) })),
            .init("artifacts", .array(rig.rows.enumerated().map { index, meta in
                .object([.init("relPath", .string("picture-\(index).png")), .init("name", .string("picture-\(index).png")),
                    .init("sessionIds", .array([.string(meta.id)])), .init("writes", .number(1)),
                    .init("onDisk", .object([.init("bytes", .number(42))]))])
            }))])
        let stale = Dictionary(uniqueKeysWithValues: rig.rows.map { ($0.id, legacy) })
        let panel = BackendRemotePanelArtifacts.provider(.init(list: { _, _, _ in scanned }, current: { _ in nil },
            serve: { _, _ in }, link: { _, _, _ in }, stop: { _ in }, sessionNames: { stale }, now: { 1000 }))
        let payload = try await panel.read(.init(path: rig.data.path, scope: nil, query: nil), .init(caller: .pairedDevice, ownerID: "fixture"))
        let scopes = payload["scopes"].elements ?? [], files = payload["rows"].elements ?? []
        for (index, meta) in rig.rows.enumerated() {
            let name = try XCTUnwrap(rig.expected[meta.id])
            XCTAssertEqual(scopes.first { ($0["id"].string ?? "").hasPrefix("session:" + meta.id + " ") }?["label"].string, name + " · 1 file")
            XCTAssertEqual(files[index]["detail"].string, name)
            XCTAssertEqual(BackendSessionShownNames.shared.names()[try XCTUnwrap(meta.agentSessionId)], name)
            XCTAssertEqual(BackendSessionShownNames.shared.names()["older-" + meta.id], name)
        }
    }

    func testP6RemoteAccessRunningRowsUseShownNamesAndKeepTheirFields() async throws {
        let rig = try await rig()
        for meta in rig.rows {
            let wire = BackendRemoteServeAccountChannels.runningRow(meta, status: .input)
            XCTAssertEqual(wire["title"].string, rig.expected[meta.id])
            XCTAssertEqual(wire["status"].string, "input")
            XCTAssertEqual(Set(wire.fields?.map(\.key) ?? []), Set(["id", "title", "cwd", "provider", "status", "exitCode"]))
            XCTAssertEqual(meta.title, legacy)
        }
    }

    func testP7ToolAnswerSuppliersScopeAndLiveSurfaceKeepTheSameName() async throws {
        let rig = try await rig(), root = rig.root
        let configuration = try BackendAccountConfiguration(dataDirectory: rig.data, homeDirectory: rig.data,
            appName: "Name fixture", appID: "terminaldeck", helperExecutable: rig.data.appendingPathComponent("never-run"),
            inheritedEnvironment: root.preparedSessions.environment)
        let authority = try BackendCompositionAuthority(prepared: root.preparedSessions, state: rig.state, configuration: configuration,
            coreContexts: .init(), gate: .init(authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in }), hidden: .init())
        defer { authority.close() }
        let gate = BackendCompositionDeckToolsGate(authority: authority, authorize: { _, _, _, _ in }, noteResult: { _, _ in })
        let scope = BackendCompositionDeckToolsScope(gate: gate, deviceFolders: nil, workspaces: nil, browserSlots: { _, _ in [] })
        let native = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
            allowedTools: [], allowedTiers: [.read], cancellation: .init())
        let core = BackendDeckCoreSecurityCallContext(native: native, caller: .local, callID: "fixture", attended: true,
            granted: nil, sessionLimits: .object([]), now: { 1000 }, startedByCopilot: { _ in false }, noteStarted: { _ in })
        let transcriptScope = NativeTranscriptScope(configDirectory: rig.data.path)
        let live = try BackendDeckCoreLiveSurface(manager: root.preparedSessions.manager, state: rig.state,
            evidence: BackendDeckCoreNativeEvidence(scopeForProject: { _ in transcriptScope }, scopeForPath: { _ in transcriptScope }),
            projectEvidence: BackendDeckCoreTestPortS1LiveSurfaceNoProcesses(), ownership: .memory,
            startSession: { _ in .null }, writeToSession: { _, _ in }, closeSession: { _ in }, sessionStatus: { _ in .null }, windows: { _ in [] })
        for meta in rig.rows {
            let row = try await scope.view(meta, core: core)
            XCTAssertEqual(row["title"].string, rig.expected[meta.id])
            XCTAssertEqual(BackendCompositionSuppliers.sessionWire(meta)["title"].string, rig.expected[meta.id])
            XCTAssertEqual(live.session(id: meta.id)?["title"].string, rig.expected[meta.id])
            XCTAssertEqual(live.listSessions().first { $0["id"].string == meta.id }?["title"].string, rig.expected[meta.id])
            XCTAssertEqual(root.preparedSessions.manager.list().first { $0.id == meta.id }?.title, legacy)
        }
    }
}
