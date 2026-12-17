import AppKit
import SwiftUI
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Asad, 16 Dec 2026: "Connect your agent" beside Hoot. The door's model against the real AI-app channels and a real
/// key store in a temporary folder (made-up keys only): Connect makes a Full-control key named after the agent, the
/// list shows when it was last used, the bin revokes it.
@MainActor
final class AgentDoorModelTests: XCTestCase {
    private func rig() async throws -> (model: AgentDoorModel, keys: BackendDeckCoreSecurityAccessKeys) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AgentDoor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let owner = "owner"
        let registry = NativeChannelRegistry()
        let page = BackendDeckCoreEventsAIApps(keys: keys, port: { 47821 },
            relay: { BackendDeckCoreEventsRelayFacts(url: "wss://relay.example", hostId: "K7QZ2M4HXN9PRT3VWB6CJD8FGA", connected: true, reason: nil) },
            folders: { [] })
        let subscription = try await page.register(in: registry, ownerID: owner,
                                                   isApprover: { $0.caller == .nativeApp && $0.ownerID == owner })
        addTeardownBlock { await subscription.cancelAndWait() }
        let context = NativeRPCContext(caller: .nativeApp, ownerID: owner)
        let model = AgentDoorModel(invoke: { channel, args in
            let arguments = try args.map { try NativeRPCValue.fromFoundation($0) }
            return try await registry.invoke(channel, context: context, arguments: arguments).foundation ?? NSNull()
        }, offersInternet: { true })
        return (model, keys)
    }

    func testConnectMakesAFullKeyNamedAfterTheAgentListShowsLastUsedAndTheBinRevokesIt() async throws {
        let (model, keys) = try await rig()
        await model.load()
        XCTAssertEqual(model.agents.count, 0)
        XCTAssertEqual(model.state?.internetOn, false)

        // Connect: the internet road goes on, one Full-control key named after the agent, its tasks on.
        await model.connect(.claude)
        XCTAssertNil(model.problem)
        let made = try XCTUnwrap(model.made)
        XCTAssertEqual(made.name, "Duet")
        XCTAssertTrue(made.key.hasPrefix("ak_"))
        XCTAssertEqual(model.state?.internetOn, true)
        let key = try XCTUnwrap(model.agents.first)
        XCTAssertEqual(model.agents.count, 1)
        XCTAssertEqual(key.id, made.id)
        XCTAssertEqual(key.name, "Duet")
        XCTAssertEqual(key.level, .full)
        XCTAssertTrue(key.tasks)
        // Both proven connector dialogs receive one link containing the key.
        XCTAssertEqual(model.address(for: made), "https://relay.example/mcp/K7QZ2M4HXN9PRT3VWB6CJD8FGA/" + made.key)
        let chatgpt = AgentDoorModel.Made(agent: .chatgpt, id: made.id, key: made.key, name: "ChatGPT")
        XCTAssertEqual(model.address(for: chatgpt), "https://relay.example/mcp/K7QZ2M4HXN9PRT3VWB6CJD8FGA/" + made.key)

        // Not called yet: no green dot.
        XCTAssertEqual(model.lastUsed(key), "Not used yet")
        XCTAssertFalse(model.isLive(key))

        // The agent calls: the list shows it was used just now, with the green dot.
        await keys.noteUsed(id: made.id, via: "internet", app: "Claude")
        await model.load()
        let used = try XCTUnwrap(model.agents.first)
        XCTAssertEqual(model.lastUsed(used), "Used just now")
        XCTAssertTrue(model.isLive(used))

        // The bin: the same revoke as Settings › AI apps; the key is gone from the store too.
        await model.revoke(made.id)
        XCTAssertNil(model.problem)
        XCTAssertTrue(model.agents.isEmpty)
        XCTAssertNil(model.made)
        let left = await keys.list()
        XCTAssertTrue(left.isEmpty)
    }

    func testDuetHasItsOwnAuditedNameAndStableIDAlongsideExistingClaudeKey() async throws {
        let (model, keys) = try await rig()
        let older = try await keys.create(.object([.init("name", .string("Claude")), .init("level", .string("full"))]))
        let olderID = try XCTUnwrap(older["view"]["id"].string)

        await model.connect(.claude)
        let made = try XCTUnwrap(model.made)
        let matched = await keys.match(made.key)
        XCTAssertEqual(matched?["name"].string, "Duet")
        XCTAssertEqual(matched?["id"].string, made.id)
        let existing = await keys.get(id: olderID)
        XCTAssertEqual(existing?["name"].string, "Claude")

        let caller = await keys.caller(id: made.id, nameAtArrival: made.name)
        let keyFile = await keys.file
        let log = BackendDeckCoreSecurityActionLog(directory: keyFile.deletingLastPathComponent())
        let control = try BackendDeckCoreSecurityControl(log: log, consent: .init(ask: { _ in false }), policies: [])
        let action = await control.call(name: "fixture-check", arguments: .object([]), options: .init(caller: caller))
        XCTAssertEqual(action.row["caller"]["keyName"].string, "Duet")
        XCTAssertEqual(action.row["caller"]["keyId"].string, made.id)
    }

    func testPendingCreationHoldsDismissalAndItsKeyBelongsToThatPresentation() async throws {
        let creating = expectation(description: "First sheet is waiting on create")
        var finish: CheckedContinuation<Void, Never>?
        let state: [String: Any] = [
            "keys": [], "internet": ["on": true, "base": "https://relay.example/mcp/example", "connected": true]
        ]
        let invoke: AgentDoorModel.Invoke = { channel, _ in
            switch channel {
            case "ai-apps:state": return state
            case "ai-apps:create":
                await withCheckedContinuation { continuation in
                    finish = continuation
                    creating.fulfill()
                }
                return ["ok": true, "state": state, "id": "fixture", "key": "example-only"]
            default: return ["ok": true, "state": state]
            }
        }
        let first = AgentDoorModel(invoke: invoke, offersInternet: { true })
        let pending = Task { await first.connect(.claude) }
        await fulfillment(of: [creating], timeout: 2)
        XCTAssertFalse(first.canDismiss)
        let next = AgentDoorModel(invoke: invoke, offersInternet: { true })
        let held = try XCTUnwrap(finish)
        held.resume()
        await pending.value
        XCTAssertTrue(first.canDismiss)
        XCTAssertNotNil(first.made)
        XCTAssertNil(next.made)
        XCTAssertTrue(next.canDismiss)
    }

    func testNamedConnectorsWithoutInternetNeverCreateAKey() async {
        var writes: [String] = []
        let model = AgentDoorModel(invoke: { channel, _ in
            writes.append(channel)
            return ["ok": true]
        }, offersInternet: { false })
        for agent in [AgentDoorModel.Agent.claude, .chatgpt] {
            await model.connect(agent)
            XCTAssertEqual(model.retryAgent, agent)
            XCTAssertNotNil(model.problem)
            XCTAssertNil(model.made)
            XCTAssertFalse(model.busy)
        }
        XCTAssertTrue(writes.isEmpty)
    }

    func testRelayTimeoutAllowsRetryBeforeIssuingAndAfterCreationReusesTheKey() async throws {
        var connected = false
        var dropAtCreate = true
        var createCalls = 0, pauses = 0
        let model = AgentDoorModel(invoke: { channel, _ in
            @MainActor func state() -> [String: Any] {
                ["keys": [], "internet": ["on": true, "base": "https://relay.example/mcp/example", "connected": connected]]
            }
            switch channel {
            case "ai-apps:state": return state()
            case "ai-apps:create":
                createCalls += 1
                if dropAtCreate { connected = false; dropAtCreate = false }
                return ["ok": true, "state": state(), "id": "fixture", "key": "example-only"]
            default: return ["ok": true, "state": state()]
            }
        }, offersInternet: { true }, waitForRelay: { pauses += 1 })
        await model.connect(.claude)
        XCTAssertEqual(pauses, 10)
        XCTAssertEqual(createCalls, 0)
        XCTAssertEqual(model.retryAgent, .claude)
        XCTAssertFalse(model.busy)

        connected = true
        await model.connect(.claude)
        let issued = try XCTUnwrap(model.made)
        XCTAssertNil(model.address(for: issued))
        XCTAssertEqual(model.retryAgent, .claude)
        XCTAssertFalse(model.busy)

        connected = true
        await model.connect(.claude)
        XCTAssertEqual(model.made, issued)
        XCTAssertNotNil(model.address(for: issued))
        XCTAssertEqual(createCalls, 1)
        XCTAssertNil(model.retryAgent)
        XCTAssertNil(model.problem)
    }

    func testClaudeKeepsOneLinkAndOnlyHeaderCapableConnectorsShowSeparateValues() throws {
        let model = AgentDoorModel(invoke: { _, _ in NSNull() }, offersInternet: { true })
        model.state = try XCTUnwrap(AiAppsState.from(CodingAIJSON([
            "keys": [], "internet": ["on": true, "connected": true, "base": "https://relay.example/mcp/example"]
        ])))
        func made(_ agent: AgentDoorModel.Agent) -> AgentDoorModel.Made {
            .init(agent: agent, id: "fixture", key: "example-only", name: agent.keyName)
        }
        let claude = made(.claude), chatgpt = made(.chatgpt), other = made(.other)
        XCTAssertEqual(model.address(for: claude), "https://relay.example/mcp/example/example-only")
        XCTAssertEqual(model.headerSetup(for: claude)?.address, "https://relay.example/mcp/example")
        XCTAssertEqual(model.headerSetup(for: claude)?.bearer, "Bearer example-only")
        XCTAssertNil(model.headerSetup(for: chatgpt))
        XCTAssertEqual(model.address(for: other), model.headerSetup(for: other)?.address)
        XCTAssertEqual(model.headerSetup(for: other)?.bearer, "Bearer example-only")
    }

    func testSecretClipboardExpiresAndLeavesLaterCopiesAlone() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let first = AgentDoorClipboard.copy("example-only", secret: true, to: board, expiresAfter: .zero)
        XCTAssertTrue(first.copied)
        XCTAssertTrue(board.types?.contains(AgentDoorClipboard.concealed) == true)
        XCTAssertTrue(board.types?.contains(AgentDoorClipboard.transient) == true)
        let firstExpiry = try XCTUnwrap(first.expiry)
        await firstExpiry.value
        XCTAssertNil(board.string(forType: .string))

        let second = AgentDoorClipboard.copy("another-fixture", secret: true, to: board, expiresAfter: .zero)
        let normal = AgentDoorClipboard.copy("a later copy", secret: false, to: board)
        XCTAssertNil(normal.expiry)
        let secondExpiry = try XCTUnwrap(second.expiry)
        await secondExpiry.value
        XCTAssertEqual(board.string(forType: .string), "a later copy")
    }

    func testClaudeInstructionsAndSingleLinkRenderInBothThemes() throws {
        XCTAssertEqual(AgentDoorModel.Agent.claude.steps, [
            "In Claude or Duet: Plugins › Add › Add custom connector",
            "Paste the link into Server URL, press Continue, then Add",
            "Open Terminal Deck in the list and choose Always allow"
        ])
        XCTAssertTrue(AgentDoorModel.Agent.claude.keyInAddress)
        XCTAssertFalse(AgentDoorModel.Agent.other.keyInAddress)
        let raw: [String: Any] = [
            "keys": [["id": "fixture", "name": "Claude", "level": "full", "createdAt": 0]],
            "internet": ["on": true, "base": "https://relay.example/mcp/example", "connected": true],
            "local": ["url": "http://127.0.0.1:47821/mcp"]
        ]
        let source = URL(fileURLWithPath: #filePath)
        let workspace = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = workspace.appendingPathComponent("macos/night/codex/agent-door-tests-evidence")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [false, true] {
        let model = AgentDoorModel(invoke: { _, _ in raw }, offersInternet: { true })
        model.state = try XCTUnwrap(AiAppsState.from(CodingAIJSON(raw)))
        model.made = .init(agent: .claude, id: "fixture", key: "example-only", name: "Claude")
            let view = AgentDoorSheet(model: model, done: {})
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.sizingOptions = []
            host.frame = NSRect(x: 0, y: 0, width: 520, height: 560)
            let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
            host.appearance = appearance
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: out.appendingPathComponent("claude-\(dark ? "dark" : "light").png"), options: .atomic)
        }
    }
}
