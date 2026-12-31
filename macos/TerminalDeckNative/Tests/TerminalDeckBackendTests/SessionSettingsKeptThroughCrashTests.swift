import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

// 31 Dec (open row 15): the app died between starting a session and writing down its settings and its seat. The session
// helper kept the session, and the next app knew neither. The settings are written before the program starts now, and
// the seat is written when the next app takes the kept session up.

private struct KeptProviders: BackendProviderLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func loginPath() async throws -> String { "/usr/bin:/bin" }
    func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
        .init(id: input.provider ?? "claude", command: "/usr/bin/true", args: [], resumeArgs: [])
    }
}
private struct KeptAccounts: BackendAccountLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    let home: URL
    func resolve(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, loginPath: String, context: BackendLaunchContext) async throws -> BackendAccountLaunch {
        .init(profile: nil, environment: ["HOME": home.path, "CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path], path: loginPath)
    }
    func continuingConversationID(_ input: BackendCreateSessionInput, account: BackendAccountLaunch, live: [BackendSessionMeta]) async throws -> String? { nil }
    func bind(_ account: BackendAccountLaunch, session: BackendSessionMeta) async throws {}
    func abandon(_ account: BackendAccountLaunch) async {}
    func exited(sessionID: String) async {}
}
private struct KeptConfinement: BackendConfinementLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(command: String, args: [String], input: BackendCreateSessionInput, account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch {
        .init(command: command, args: args, environment: context.environmentOverrides)
    }
}
private struct KeptLedger: BackendSessionLedger {
    let readiness: BackendLaunchReadiness = .ready
    func tabKey(_ input: BackendCreateSessionInput, context: BackendLaunchContext, live: [BackendSessionMeta]) async throws -> String? { "tab" }
    func started(_ session: BackendSessionMeta, input: BackendCreateSessionInput, context: BackendLaunchContext) async throws {}
    func removed(sessionID: String, reason: BackendRemovalReason) async {}
}
private struct KeptProject: BackendProjectMCPSource {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(cwd: String, provider: String, loginPath: String) async throws -> BackendProjectMCPDefinition? { nil }
}
private struct KeptProbe: BackendAppSessionCommandExecuting {
    func run(_ command: String, arguments: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int, maximumBytes: Int) async -> BackendAppSessionCommandResult {
        .init(stdout: "--model --effort --permission-mode --tools --allowedTools --disallowedTools --mcp-config --strict-mcp-config --settings", exitCode: 0)
    }
    func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) async throws {}
}
private struct KeptCipher: BackendAccountVaultCipher {
    func available() -> Bool { true }
    func prepareForWrites(existingVault: Bool) throws {}
    func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8.map { $0 ^ 0xa5 }) }
    func decrypt(_ blob: Data) throws -> String { String(decoding: blob.map { $0 ^ 0xa5 }, as: UTF8.self) }
}
/// What the next app would read from disk at the moment the AI starts, and whether that start works.
private actor KeptStart {
    private let persistence: BackendTaskPersistence, manager: BackendPTYManager
    private(set) var onDisk: [AGSAgentSettings?] = []
    var fails = false
    init(persistence: BackendTaskPersistence, manager: BackendPTYManager) { self.persistence = persistence; self.manager = manager }
    func fail() { fails = true }
    func launch(_ input: BackendCreateSessionInput, _ spec: BackendSpawnSpec) async throws -> BackendSessionMeta {
        let next = BackendAGSSessionChoices(persistence: persistence, cipher: KeptCipher())
        try await next.start()
        onDisk.append(try await next.choice(tabKey: "tab"))
        if fails { throw BackendSessionFailure.unsupported("The AI did not start.") }
        var meta = BackendSessionMeta(id: UUID().uuidString.lowercased(), input: input, spawn: spec)
        meta.chat = true
        try manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        return meta
    }
}

final class SessionSettingsKeptThroughCrashTests: XCTestCase, @unchecked Sendable {
    func testTheSettingsAreOnDiskBeforeTheAIStartsAndAFailedStartGivesTheEarlierOnesBack() async throws {
        try await BackendFoundationTestsAccountsWithFixture { fixture in
            let directory = fixture.configuration.dataDirectory, home = fixture.configuration.homeDirectory.path
            let persistence = try BackendTaskPersistence(directory: directory.appendingPathComponent("choices"), ownership: .exclusive)
            let choices = BackendAGSSessionChoices(persistence: persistence, cipher: KeptCipher()); try await choices.start()
            let manager = BackendPTYManager(inheritedEnvironment: ["HOME": home]) { _ in }
            let start = KeptStart(persistence: persistence, manager: manager)
            let launcher = BackendSessionLauncher(manager: manager, dependencies: try .init(providers: KeptProviders(), accounts: KeptAccounts(home: fixture.configuration.homeDirectory),
                confinement: KeptConfinement(), instructions: BackendNativeInstructions(storageRoot: directory), ledger: KeptLedger()))
            await launcher.setChatDispatch { input, spec in try await start.launch(input, spec) }
            let endpoint = BackendTestMCPEndpoint(readiness: .ready, description: { nil }, catalogue: { [] },
                register: { _, _ in throw BackendAccountFailure("No tools in this test") }, bind: { _, _, _ in }, revoke: { _ in })
            let launch = try BackendCoordinatedSessionLaunch(launcher: launcher, providers: KeptProviders(),
                sessionTools: try BackendSessionToolLeases(endpoint: endpoint, userData: directory),
                projectTools: try BackendProjectToolComposition(source: KeptProject(), userData: directory, inheritedEnvironment: [:]),
                reach: BackendBrowserToolReachAdapter(readiness: .ready, reachesDeviceWindows: { _ in false }, hostHoldsWindows: { false }))
            let facts = BackendAGSSelectedAccountFacts(providers: KeptProviders(), profiles: fixture.profiles, configuration: fixture.configuration,
                projectRoot: { $0 }, command: KeptProbe())
            let binding = BackendAGSLaunchBinding(facts: facts, reserve: {
                .init(id: UUID(), directory: directory.appendingPathComponent("lease"), write: { _ in }, bind: { _ in }, abandon: {})
            }, authorize: { _, _ in })
            try await launch.setAgentSettingsBinding(binding, choices: choices)
            func input(_ effort: String) -> BackendCreateSessionInput {
                var input = BackendCreateSessionInput(cwd: home, provider: "claude")
                input.chat = true
                input.agentSettings = AGSAgentSettings(provider: "claude", effort: effort, deniedTools: ["Bash"], mcpServers: ["deck-control": false])
                return input
            }
            let made = try await launch.create(input("high"), context: BackendLaunchContext(rememberTab: true))
            let first = await start.onDisk
            XCTAssertEqual(first.count, 1)
            XCTAssertEqual(first.first??.effort, "high", "an app that dies during the start leaves the settings behind")
            XCTAssertEqual(first.first??.deniedTools, ["Bash"])

            await start.fail()
            do { _ = try await launch.create(input("low"), context: BackendLaunchContext(rememberTab: true)); XCTFail("The start had to fail") } catch {}
            let second = await start.onDisk
            XCTAssertEqual(second.last??.effort, "low")
            let kept = try await choices.choice(tabKey: "tab")
            XCTAssertEqual(kept?.effort, "high", "the tab goes on with the settings it had")
            manager.kill(made.session.id); _ = await launch.stop()
        }
    }

    func testAKeptSessionNothingWasWrittenDownForGetsItsSeat() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-kept-seat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = BackendPTYManager(inheritedEnvironment: ["HOME": root.path, "PATH": "/usr/bin:/bin"], onEvent: { _ in })
        let session = try manager.create(.init(cwd: root.path, provider: "claude"),
            spawn: .init(provider: "claude", command: "/bin/cat", args: [], path: "/usr/bin:/bin"))
        defer { manager.kill(session.id) }
        let owners = BackendAGTMemoryOwners.shared
        BackendAGTMemoryOwners.shared = nil
        defer { BackendAGTMemoryOwners.shared = owners }
        var services = DeckMemorySessionServices.files(memoryRoot: { root })
        services.owner = { input, _ in
            input.agentProfileID == "builder" ? DeckMemorySessionOwner(kind: .agent, id: "builder", name: "Builder", project: "p", memoryOn: true) : .plain
        }
        services.startContext = { _, _, _, _ in "" }; services.promptLines = { _, _ in "" }
        var input = BackendCreateSessionInput(cwd: root.path, provider: "claude")
        input.agentProfileID = "builder"
        let center = DeckMemorySessionCenter(dataRoot: root, manager: manager, services: services)
        await center.takeUp(session, input: input)
        XCTAssertEqual(center.owner(sessionID: session.id).kind, .plain, "the seats cannot be read yet")
        await center.seatsReady()
        XCTAssertEqual(center.owner(sessionID: session.id).id, "builder")

        // The next start of the app finds it written down and leaves it as it is.
        services.owner = { _, _ in .plain }
        let later = DeckMemorySessionCenter(dataRoot: root, manager: manager, services: services)
        await later.takeUp(session, input: input); await later.seatsReady()
        XCTAssertEqual(later.owner(sessionID: session.id).id, "builder")
    }
}
