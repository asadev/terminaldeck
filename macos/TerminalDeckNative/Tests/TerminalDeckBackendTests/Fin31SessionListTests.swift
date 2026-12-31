import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

#if TD_HOST_INTEGRATED
/// The exact sidebar regression input, through the raw manager list. No AI or PTY is started.
final class Fin31SessionListTests: XCTestCase {
    func testEndedLocalChatWinsOverTheLiveHostTwinInTheRawList() async throws {
        let root = URL(fileURLWithPath: "/tmp").resolvingSymlinksInPath().appendingPathComponent("fin31-list-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = try BackendHOSTPaths(dataDirectory: root)
        _ = try paths.secret(create: true)
        let helper = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let server = try BackendHOSTServer(paths: paths, hostVersion: "0.23.7.36", manager: helper,
            launch: { value in
                try helper.registerChat(value.metadata, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
                return value.metadata
            }, snapshot: { id in helper.chatHostSnapshot(id) }, onIdle: {},
            resource: { method, payload in
                guard method == "chats.launch" else { throw BackendHOSTFailure.unavailable }
                let value = try JSONDecoder().decode(BackendHOSTProtocol.Launch.self, from: payload)
                try helper.registerChat(value.metadata, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
                return try JSONEncoder().encode(value.metadata)
            }, chatUpdates: { AsyncStream { $0.finish() } })
        defer { server.stopListening() }
        let client = try BackendHOSTClient(paths: paths)
        var input = BackendCreateSessionInput(cwd: root.path, provider: "claude")
        input.chat = true
        let spawn = BackendSpawnSpec(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin")
        func create() throws -> BackendSessionMeta {
            try client.create(.init(id: UUID().uuidString.lowercased(), input: input, spawn: spawn,
                inheritedEnvironment: [:], openShim: nil))
        }
        let twin = try create(), one = try create(), two = try create()
        let bridge = BackendHOSTManagerBridge(client: client, write: { try client.write($0, bytes: $1, expectedCreatedAt: $2) },
            drain: { try await client.drain(timeoutMilliseconds: $0) }, setWatched: { try client.setWatched($0) },
            stampIndependent: { $0.ownerIndependent = true })
        let app = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        try app.registerChat(twin, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        app.finishChat(twin.id, failed: false)
        let ready = expectation(description: "fixture host attached")
        try app.installHOSTFrontend(bridge, ready: { ready.fulfill() }, disconnected: {})
        defer { app.detachHOSTFrontend() }
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(bridge.list().filter { $0.id == twin.id }.count, 1, "the stale live twin really reaches the app")
        XCTAssertNil(bridge.list().first { $0.id == twin.id }?.exitCode)
        let listed = app.list()
        XCTAssertEqual(listed.map(\.id), [twin.id, one.id, two.id], "local order wins; unrelated host rows stay")
        XCTAssertEqual(listed.filter { $0.id == twin.id }.count, 1)
        XCTAssertEqual(listed.first?.exitCode, 0, "the local ended chat wins before any sidebar filtering")
        XCTAssertEqual(helper.list().count, 3, "listing did not alter the fixture host")
        XCTAssertTrue(client.isConnected)
    }
}
#endif
