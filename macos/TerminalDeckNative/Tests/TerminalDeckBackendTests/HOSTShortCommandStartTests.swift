import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 1 Jan: on a busy Mac a command that ended within milliseconds was reported as "The host account reservation expired or was
/// already bound." although it ran: it was over, and its account given back, before the app confirmed the start. The order is
/// made here on purpose, with a real host socket and a real process.
final class HOSTShortCommandStartTests: XCTestCase, @unchecked Sendable {
    private enum Over { case never, beforeTheConfirmation, betweenTheTwo, reservationGone }

    /// The start as the app and the host make it: reserved, bound by the host before it runs, confirmed twice by the app.
    private func start(_ command: String, over: Over, chat: Bool = false) async throws {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().appendingPathComponent("tdh-short-" + UUID().uuidString)
        for name in ["data", "home"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendAccountConfiguration(dataDirectory: root.appendingPathComponent("data"), homeDirectory: root.appendingPathComponent("home"),
            appName: "HOST Short Commands", appID: "terminaldeck", helperExecutable: root.appendingPathComponent("unused-helper"),
            inheritedEnvironment: ["HOME": root.appendingPathComponent("home").path, "USER": "host-fixture"])
        let service = try await BackendHOSTAccountService.start(configuration: configuration, nativeAccountOwnerDisabled: true,
            vaultCipher: HOSTShortCommandCipher(), brokerFactory: { configuration, profiles, vault in
                try await BackendAccountBroker.offline(configuration: configuration, profiles: profiles, vault: vault,
                    runner: { _, _ in .init(code: 44, stdout: "", stderr: "") })
            })
        let paths = try BackendHOSTPaths(dataDirectory: configuration.dataDirectory); _ = try paths.secret(create: true)
        let manager = BackendPTYManager(inheritedEnvironment: configuration.inheritedEnvironment, onEvent: { _ in })
        let server = try BackendHOSTServer(paths: paths, hostVersion: "short-fixture", manager: manager,
            launch: { $0.metadata }, snapshot: { id in
                guard var value = manager.hostSnapshot(id) else { return nil }
                if chat { value.session.chat = true }
                return value
            }, onIdle: {}, resource: { method, payload in try await service.invoke(method, payload: payload, manager: manager) })
        defer { server.stopListening(); manager.beginShutdown() }
        let client = try BackendHOSTClient(paths: paths)
        let resolver = try await BackendHOSTAccountResolver(client: client), access = try await BackendHOSTSessionAccountAccess(client: client)
        let input = BackendCreateSessionInput(cwd: root.path, provider: "shell")
        let account = try await resolver.resolve(input, provider: .init(id: "shell", command: command, args: [], resumeArgs: []), loginPath: "/usr/bin:/bin", context: .init())
        let handle = try XCTUnwrap(account.reservationID)
        let meta = try manager.create(input, spawn: .init(provider: "shell", command: command, args: [], path: account.path,
            env: account.environment, removeEnv: account.removeEnvironment, profile: account.profile, homeProfileId: account.homeProfileID))
        let pid = manager.pidOf(meta.id)
        try await service.bind(handle: handle, session: meta, pid: nil)
        func ends() async throws {
            for _ in 0..<500 where manager.list().first(where: { $0.id == meta.id })?.exitCode == nil { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNotNil(manager.list().first { $0.id == meta.id }?.exitCode, "the command ended")
            await service.exited(sessionID: meta.id)
        }
        var failure: (any Error)?
        do {
            if over == .beforeTheConfirmation { try await ends() }
            if over == .reservationGone { await service.exited(sessionID: meta.id) }
            try await resolver.bind(account, session: meta)
            if over == .betweenTheTwo { try await ends() }
            try await access.bindProcessIfNeeded(sessionID: meta.id, pid: pid ?? 1, createdAt: meta.createdAt)
        } catch { failure = error }
        manager.beginShutdown(); let drained = await manager.drain()
        await service.exited(sessionID: meta.id); try await service.stop(afterProcessDrain: drained)
        if let failure { throw failure }
    }

    func testACommandThatIsOverBeforeItsStartIsConfirmedDidStart() async throws {
        try await start("/usr/bin/true", over: .beforeTheConfirmation)
        try await start("/usr/bin/true", over: .betweenTheTwo)
    }
    func testARunningCommandIsConfirmedAsEver() async throws {
        try await start("/bin/cat", over: .never)
    }
    /// The real refusals stay: a session that runs without its reservation, and a chat that ended while it was starting.
    func testARealRefusalStaysOne() async throws {
        do { try await start("/bin/cat", over: .reservationGone); XCTFail("It runs, and nothing holds its account.") } catch {
            XCTAssertTrue(error.localizedDescription.contains("already bound"), error.localizedDescription)
        }
        do { try await start("/usr/bin/true", over: .beforeTheConfirmation, chat: true); XCTFail("A chat that ended at once did not start.") } catch {
            XCTAssertTrue(error.localizedDescription.contains("already bound"), error.localizedDescription)
        }
    }
}

/// Scratch-only reversible fixture cipher; never selected by production.
private struct HOSTShortCommandCipher: BackendAccountVaultCipher {
    private static let prefix = Data("HOST-fixture:".utf8)
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data { Self.prefix + Data(Data(text.utf8).reversed()) }
    func decrypt(_ data: Data) throws -> String {
        guard data.starts(with: Self.prefix) else { throw BackendAccountFailure("Invalid scratch ciphertext.") }
        return String(decoding: Data(data.dropFirst(Self.prefix.count).reversed()), as: UTF8.self)
    }
}
