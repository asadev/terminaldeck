import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// The six-digit pairing code alone named its meeting place on the relay, so a stranger could work out which code was
/// on screen and turn up first [c7de77722e90, a19bb0acbd4a]. No door of this Mac makes a code any more: devices join by
/// signing in. Devices paired earlier keep their own key, and this Mac still links itself to a server's host.
@MainActor
final class S26N1PairingCodeRetiredTests: XCTestCase {
    private typealias V = NativeRPCValue
    private typealias S = BackendDeckCoreTestPortSessionsDeviceFixtureSupport
    private typealias M = BackendDeckCoreTestPortSessionsMachineFixtureSupport

    func testRemotePairMakesNoCodeAndEarlierDevicesStay() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("S26N1-" + UUID().uuidString + ".noindex")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let data = scratch.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .memory)
        let root = try BackendCompositionRoot(dataRoot: data, state: store, environment: [:], home: scratch.path)
        let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
            registry: root.registry, copilotRoot: { _ in scratch.appendingPathComponent("hoot").path })
        let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: scratch,
            appName: "S26N1 Fixture", appID: "terminaldeck", helperExecutable: scratch.appendingPathComponent("never-run"),
            inheritedEnvironment: root.preparedSessions.environment)
        let authority = try BackendCompositionAuthority(prepared: root.preparedSessions, state: state, configuration: configuration,
            coreContexts: BackendDeckCoreToolContextAuthority(),
            gate: .init(authorize: { _, _, _, _, _, _ in throw NativeRPCError(code: "approval-required", message: "Fixture approval refused") },
                        record: { _, _, _, _ in }), hidden: .init())
        let trust = BackendRemoteTrustStore(directory: data.appendingPathComponent("remote"))
        try await trust.open()
        // A device paired before today, let in by its owner.
        let offer = try await trust.createPairingOffer()
        let earlier = try await trust.redeem(offer.token, name: "iPhone", address: "relay", publicKey: Data(repeating: 7, count: 32)).device.id
        try await trust.approveWithPhoneAccess(earlier, level: .full)
        await trust.cancelPairing()
        let host = BackendRemoteHost(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }),
                                     state: NativeStateStore(), home: scratch.path, hostName: "S26N1 Mac",
                                     appVersion: "test", privateRoots: [scratch.path])
        let service = BackendRemoteHostService(endpoint: host, ownPorts: BackendDevOwnPorts(), relayURL: nil,
                                               webRoot: nil, tailnet: nil, hostName: "S26N1 Mac")
        _ = try await BackendCompositionRemoteChannels.register(registry: root.registry, ownerID: "s26n1-remote", authority: authority,
            service: service, settings: state, dropConnection: { _ in false }, rosterChanged: {})
        do {
            let answer = try await root.registry.invoke("remote:pair", context: try authority.localContext(), arguments: [])
            XCTFail("a pairing code was made: \(answer.fields?.map(\.key) ?? [])")
        } catch { XCTAssertEqual(NativeRPCError.wrapping(error).message, DevicesPage.joinBySigningIn) }
        let open = await trust.pairingOpen(); XCTAssertFalse(open)
        let approved = await trust.isApproved(earlier); XCTAssertTrue(approved)
        await trust.close()
    }

    /// What makes and publishes a code stays for the tests' own machines; nothing the app ships calls it.
    func testNothingInTheAppPublishesACode() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let paths = try XCTUnwrap(FileManager.default.enumerator(at: package.appendingPathComponent("Sources", isDirectory: true),
                                                                 includingPropertiesForKeys: [.isRegularFileKey]))
        var callers: [String] = [], read = 0
        for case let file as URL in paths where file.pathExtension == "swift" {
            read += 1
            if try String(contentsOf: file, encoding: .utf8).contains(".showPairingCode(") { callers.append(file.lastPathComponent) }
        }
        XCTAssertGreaterThan(read, 100); XCTAssertEqual(callers, [])
    }

    func testAIToolNoLongerShowsAServersCode() async throws {
        let channels = BackendDeckCoreTestPortSessionsChannels(M.serverAnswers), servers = M.servers(channels), tool = try S.spec("servers.manage")
        let verbs = tool.inputSchema["properties"]["do"]["enum"].elements?.compactMap(\.string) ?? []
        XCTAssertFalse(verbs.contains("pair-host")); XCTAssertFalse(tool.description.contains("pair-host"))
        XCTAssertTrue(verbs.contains("link-host")); XCTAssertTrue(tool.description.contains("\"install-host\", \"link-host\" (link this computer"))
        let args = S.o([("do", .string("pair-host")), ("serverId", .string("s1"))])
        do { _ = try await servers.policy(tool, args, S.context()); XCTFail("pair-host was admitted") }
        catch { XCTAssertEqual((error as? BackendDeckCoreSecurityRefusal)?.message, DevicesPage.joinBySigningIn) }
        do { _ = try await servers.run("servers.manage", args, S.context()); XCTFail("pair-host ran") }
        catch { XCTAssertEqual((error as? BackendDeckCoreSecurityRefusal)?.message, DevicesPage.joinBySigningIn) }
        let opened = await channels.calls.contains { $0.channel.hasPrefix("servers:host:") || $0.channel == "servers:shell:open" }
        XCTAssertFalse(opened)
        // Linking this Mac to the server is untouched.
        await channels.set("servers:host:link", S.o([("ok", .bool(true)), ("state", .object([.init("step", .string("done"))]))]))
        _ = try await servers.run("servers.manage", S.o([("do", .string("link-host")), ("serverId", .string("s1"))]), S.context())
        let linked = await channels.calls.contains { $0.channel == "servers:host:link" }
        XCTAssertTrue(linked)
    }

    func testAServerIsNotAskedForACodeForAPhone() async throws {
        let app = try BackendServersIPCPortFixture(); defer { app.cleanup() }
        let shell = try await app.call("servers:shell:open", .string("s1"), .number(120), .number(30), .string(""))
        let shellID = try XCTUnwrap(shell["shellId"].string)
        let answer = try await app.call("servers:host:pair", .string("s1"), .string(shellID))
        XCTAssertEqual(answer["ok"].bool, false); XCTAssertEqual(answer["sentence"].string, DevicesPage.joinBySigningIn)
        XCTAssertFalse(app.client.shellHandle.writes.contains { $0.contains(" pair ") })
        await app.stop()
    }
}
