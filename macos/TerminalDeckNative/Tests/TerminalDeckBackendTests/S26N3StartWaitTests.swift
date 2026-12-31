import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

// 9a224e38106b: while one chat was starting (its AI's start-up exchange, up to a minute), every other start waited behind
// it. A start now waits only for an earlier one of the same tab, the same conversation, or a login about to be renewed.

/// A chat owner whose AI answers only when the test says so. The folder's name says which chat it is.
private actor S26N3ChatOwner {
    private let manager: BackendPTYManager
    private var held: Set<String>
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var asked: [String] = []
    private(set) var ids: [String: String] = [:]
    private(set) var inside = 0
    private(set) var peak = 0
    init(manager: BackendPTYManager, held: Set<String>) { self.manager = manager; self.held = held }

    func launch(_ input: BackendCreateSessionInput, _ spec: BackendSpawnSpec) async throws -> BackendSessionMeta {
        let name = URL(fileURLWithPath: input.cwd).lastPathComponent, id = UUID().uuidString.lowercased()
        asked.append(name); ids[name] = id; inside += 1; peak = max(peak, inside)
        defer { inside -= 1 }
        var meta = BackendSessionMeta(id: id, input: input, spawn: spec)
        meta.chat = true
        // Listed before its AI has answered, as the real owner does.
        try manager.registerChat(meta, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        if held.contains(name) { await withCheckedContinuation { waiting[name, default: []].append($0) } }
        return meta
    }
    func answer(_ name: String) {
        held.remove(name)
        for waiter in waiting.removeValue(forKey: name) ?? [] { waiter.resume() }
    }
    func answerAll() { for name in held { answer(name) } }
}

/// Like the session host's: what it reserved for a start is gone after 60 seconds of the test's own clock.
private actor S26N3Accounts: BackendAccountLaunchResolver {
    nonisolated let readiness: BackendLaunchReadiness = .ready
    private let environment: [String: String]
    private let clock: BackendDeckCoreTestPortSessionsManualClock
    private var reserved: [String: Double] = [:]
    private(set) var bound: [String] = []
    private(set) var abandoned = 0
    init(environment: [String: String], clock: BackendDeckCoreTestPortSessionsManualClock) { self.environment = environment; self.clock = clock }
    func resolve(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, loginPath: String,
                 context: BackendLaunchContext) async throws -> BackendAccountLaunch {
        let id = UUID().uuidString
        reserved[id] = clock.now()
        return .init(profile: nil, environment: environment, path: loginPath, reservationID: id)
    }
    func continuingConversationID(_ input: BackendCreateSessionInput, account: BackendAccountLaunch, live: [BackendSessionMeta]) async throws -> String? { nil }
    func bind(_ account: BackendAccountLaunch, session: BackendSessionMeta) async throws {
        guard let at = account.reservationID.flatMap({ reserved.removeValue(forKey: $0) }), clock.now() - at < 60_000 else {
            throw BackendAccountFailure("The host account reservation expired or was already bound.")
        }
        bound.append(session.id)
    }
    func abandon(_ account: BackendAccountLaunch) async {
        abandoned += 1
        if let id = account.reservationID { reserved[id] = nil }
    }
    var pending: Int { reserved.count }
    func exited(sessionID: String) async {}
}
private actor S26N3Ledger: BackendSessionLedger {
    nonisolated let readiness: BackendLaunchReadiness = .ready
    private(set) var noted: [String] = []
    func tabKey(_ input: BackendCreateSessionInput, context: BackendLaunchContext, live: [BackendSessionMeta]) async throws -> String? {
        input.tabKey ?? live.first { $0.id == input.replaces }?.tabKey
    }
    func started(_ session: BackendSessionMeta, input: BackendCreateSessionInput, context: BackendLaunchContext) async throws { noted.append(session.id) }
    func removed(sessionID: String, reason: BackendRemovalReason) async { noted.removeAll { $0 == sessionID } }
}
private struct S26N3Providers: BackendProviderLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func loginPath() async throws -> String { "/usr/bin:/bin" }
    func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
        let id = input.provider ?? "shell"
        return id == "shell" ? .init(id: id, command: "/bin/sh", args: ["-c", "cat >/dev/null"], resumeArgs: [])
            : .init(id: id, command: "/usr/bin/true", args: [], resumeArgs: ["resume", "--last"])
    }
}
private struct S26N3Confinement: BackendConfinementLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(command: String, args: [String], input: BackendCreateSessionInput, account: BackendAccountLaunch,
                 context: BackendLaunchContext) async throws -> BackendConfinedLaunch { .init(command: command, args: args) }
}
private struct S26N3Instructions: BackendInstructionLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec, context: BackendLaunchContext) async throws -> [String] { [] }
}
private struct S26N3ProjectTools: BackendProjectMCPSource {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(cwd: String, provider: String, loginPath: String) async throws -> BackendProjectMCPDefinition? { nil }
}

final class S26N3StartWaitTests: XCTestCase, @unchecked Sendable {
    private struct Launcher {
        let root: URL, manager: BackendPTYManager, launcher: BackendSessionLauncher
        let owner: S26N3ChatOwner, accounts: S26N3Accounts, ledger: S26N3Ledger
        let clock: BackendDeckCoreTestPortSessionsManualClock
        let context = BackendLaunchContext(rememberTab: false, isAppComposed: true)
        func input(_ folder: String, provider: String = "gemini", chat: Bool = true) throws -> BackendCreateSessionInput {
            let cwd = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            var input = BackendCreateSessionInput(cwd: cwd.path, provider: provider)
            if chat { input.chat = true }
            return input
        }
    }
    private func launcher(held: Set<String>, codexHome: String? = nil) async throws -> Launcher {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("s26n3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manager = BackendPTYManager(inheritedEnvironment: [:]) { _ in }
        let clock = BackendDeckCoreTestPortSessionsManualClock(), ledger = S26N3Ledger()
        let home = root.appendingPathComponent("home")
        var environment = ["HOME": home.path, "CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path]
        environment["CODEX_HOME"] = codexHome
        let accounts = S26N3Accounts(environment: environment, clock: clock)
        let launcher = BackendSessionLauncher(manager: manager, dependencies: try .init(providers: S26N3Providers(), accounts: accounts,
            confinement: S26N3Confinement(), instructions: S26N3Instructions(), ledger: ledger))
        let owner = S26N3ChatOwner(manager: manager, held: held)
        await launcher.setChatDispatch { input, spec in try await owner.launch(input, spec) }
        addTeardownBlock {
            await owner.answerAll()
            manager.killAll(); _ = await manager.drain()
            try? FileManager.default.removeItem(at: root)
        }
        return .init(root: root, manager: manager, launcher: launcher, owner: owner, accounts: accounts, ledger: ledger, clock: clock)
    }
    /// True once `condition` holds; false after `seconds`.
    private func eventually(_ seconds: Double = 5, _ condition: @Sendable () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }
    /// Its result when it comes within five seconds, nil when it is still waiting.
    private func soon<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T? {
        let done = BackendF4Box<Result<T, any Error>?>(nil)
        Task { do { done.value = .success(try await work()) } catch { done.value = .failure(error) } }
        _ = await eventually { done.value != nil }
        return try done.value?.get()
    }

    // MARK: The whole path (all three gates)

    private func withLifecycle(_ body: (BackendSessionLifecycleCoordinator, BackendCoordinatedSessionLaunch, S26N3ChatOwner, URL) async throws -> Void) async throws {
        let runtime = try await BackendF4Runtime.wire()
        let manager = BackendPTYManager(inheritedEnvironment: [:]) { _ in }
        let owner = S26N3ChatOwner(manager: manager, held: ["stuck"])
        var failure: (any Error)?
        do {
            let ledger = try await BackendNativeLedger.activate(store: runtime.state)
            let launcher = BackendSessionLauncher(manager: manager, dependencies: try .init(providers: S26N3Providers(),
                accounts: runtime.adapter, confinement: S26N3Confinement(), instructions: S26N3Instructions(), ledger: ledger))
            await launcher.setChatDispatch { input, spec in try await owner.launch(input, spec) }
            let endpoint = BackendTestMCPEndpoint(readiness: .ready, description: { nil }, catalogue: { [] },
                register: { _, _ in throw BackendAccountFailure("No tools in this test") }, bind: { _, _, _ in }, revoke: { _ in })
            let launch = try BackendCoordinatedSessionLaunch(launcher: launcher, providers: S26N3Providers(),
                sessionTools: try .init(endpoint: endpoint, userData: runtime.configuration.dataDirectory),
                projectTools: try .init(source: S26N3ProjectTools(), userData: runtime.configuration.dataDirectory, inheritedEnvironment: [:]),
                reach: BackendBrowserToolReachAdapter(readiness: .ready, reachesDeviceWindows: { _ in false }, hostHoldsWindows: { false }))
            let lifecycle = try BackendSessionLifecycleCoordinator(manager: manager, launch: launch, accounts: runtime.adapter,
                attribution: BackendAccountAttribution(configuration: runtime.configuration, profiles: await runtime.profiles),
                ledger: ledger, store: runtime.state, cleanup: .init(readiness: .ready, release: { _ in }), emit: { _ in })
            try await body(lifecycle, launch, owner, runtime.root)
        } catch { failure = error }
        await owner.answerAll()
        manager.killAll(); _ = await manager.drain()
        await runtime.dispose(removeRoot: true)
        if let failure { throw failure }
    }
    private func request(_ root: URL, _ folder: String, provider: String) throws -> BackendCreateSessionInput {
        let cwd = root.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        var input = BackendCreateSessionInput(cwd: cwd.path, provider: provider)
        if provider != "shell" { input.chat = true }
        return input
    }
    private static let context = BackendLaunchContext(rememberTab: false, isAppComposed: true)

    func testOtherStartsAndEndsGoOnWhileAChatNeverFinishesStarting() async throws {
        try await withLifecycle { lifecycle, _, owner, root in
            let stuck = try request(root, "stuck", provider: "gemini")
            let first = Task { try await lifecycle.create(stuck, context: Self.context, holdOnFailure: false) }
            let asked = await eventually { await owner.asked == ["stuck"] }
            XCTAssertTrue(asked)
            let shell = try request(root, "shell", provider: "shell"), other = try request(root, "other", provider: "gemini")
            let terminal = try await soon { try await lifecycle.create(shell, context: Self.context, holdOnFailure: false) }
            XCTAssertEqual(terminal?.provider, "shell", "a new terminal waited for another chat that was starting")
            let chat = try await soon { try await lifecycle.create(other, context: Self.context, holdOnFailure: false) }
            XCTAssertEqual(chat?.chat, true, "a new chat waited for another chat that was starting")
            let cleaned = try await soon { await lifecycle.noteSessionEvent(.exit(id: UUID().uuidString.lowercased(), exitCode: 0)); return true }
            XCTAssertEqual(cleaned, true, "an ended session was not cleaned up while a chat was starting")
            await owner.answer("stuck")
            let started = try await first.value
            XCTAssertTrue(lifecycle.manager.list().contains { $0.id == started.id && $0.exitCode == nil })
        }
    }
    func testAQuitLetsTheStartingChatSettleAndStartsNothingNew() async throws {
        try await withLifecycle { lifecycle, launch, owner, root in
            let stuck = try request(root, "stuck", provider: "gemini"), late = try request(root, "late", provider: "gemini")
            let first = Task { try await launch.create(stuck, context: Self.context) }
            let asked = await eventually { await owner.asked == ["stuck"] }
            XCTAssertTrue(asked)
            let stopped = BackendF4Box(false)
            let stop = Task { let drained = await lifecycle.stopProcesses(); stopped.value = true; return drained }
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertFalse(stopped.value, "the accounts would be closed under a chat that is still starting")
            do { _ = try await launch.create(late, context: Self.context); XCTFail("A chat started during the quit") } catch {}
            await owner.answer("stuck")
            _ = try await first.value
            let drained = await stop.value
            XCTAssertTrue(drained)
            XCTAssertTrue(lifecycle.manager.list().isEmpty)
            let all = await owner.asked
            XCTAssertEqual(all, ["stuck"])
        }
    }

    // MARK: What still waits

    func testTwoStartsOfOneTabStartOneAfterTheOther() async throws {
        let world = try await launcher(held: ["one"])
        var one = try world.input("one"), two = try world.input("two")
        one.tabKey = "tab"; two.tabKey = "tab"
        let input = one, again = two
        let first = Task { try await world.launcher.create(input, context: world.context) }
        let asked = await eventually { await world.owner.asked == ["one"] }
        XCTAssertTrue(asked)
        let second = Task { try await world.launcher.create(again, context: world.context) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let during = await world.owner.asked
        XCTAssertEqual(during, ["one"], "the same tab was started twice at once")
        await world.owner.answer("one")
        _ = try await first.value; _ = try await second.value
        let after = await world.owner.asked
        XCTAssertEqual(after, ["one", "two"])
    }
    func testASwitchWaitsForTheStartOfTheTabItReplaces() async throws {
        let world = try await launcher(held: ["one"])
        var one = try world.input("one"); one.tabKey = "tab"
        let input = one
        let first = Task { try await world.launcher.create(input, context: world.context) }
        let listed = await eventually { world.manager.list().count == 1 }
        XCTAssertTrue(listed)
        // Another account for the tab that is still starting: it names the session, not the tab.
        var change = try world.input("switched"); change.replaces = world.manager.list().first?.id
        let replacing = change
        let second = Task { try await world.launcher.create(replacing, context: world.context) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let during = await world.owner.asked
        XCTAssertEqual(during, ["one"])
        await world.owner.answer("one")
        _ = try await first.value
        let switched = try await second.value
        XCTAssertEqual(switched.tabKey, "tab")
    }
    func testOneConversationIsNeverOpenedTwice() async throws {
        let home = try codexHome(ends: 86_400 * 5, renewed: 0)
        let world = try await launcher(held: ["one"], codexHome: home)
        var one = try world.input("one", provider: "codex"), two = try world.input("two", provider: "codex", chat: false)
        one.resume = true; one.resumeConversationId = "c0nversation"
        two.resume = true; two.resumeConversationId = "c0nversation"
        let input = one, again = two
        let first = Task { try await world.launcher.create(input, context: world.context) }
        let asked = await eventually { await world.owner.asked == ["one"] }
        XCTAssertTrue(asked)
        let second = Task { try await world.launcher.create(again, context: world.context) }
        try await Task.sleep(nanoseconds: 100_000_000)
        await world.owner.answer("one")
        _ = try await first.value
        do { _ = try await second.value; XCTFail("One conversation runs in two sessions") }
        catch BackendSessionFailure.conversationHeld {}
    }
    func testALoginAboutToBeRenewedIsRenewedByOneStartAtATime() async throws {
        let world = try await launcher(held: ["one"], codexHome: try codexHome(ends: 60, renewed: 0))
        let one = try world.input("one", provider: "codex"), two = try world.input("two", provider: "codex")
        let first = Task { try await world.launcher.create(one, context: world.context) }
        let asked = await eventually { await world.owner.asked == ["one"] }
        XCTAssertTrue(asked)
        let second = Task { try await world.launcher.create(two, context: world.context) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let during = await world.owner.asked
        XCTAssertEqual(during, ["one"], "two starts renewed one login at once")
        await world.owner.answer("one")
        _ = try await first.value; _ = try await second.value
    }
    func testAGoodLoginIsNotWaitedFor() async throws {
        let world = try await launcher(held: ["one"], codexHome: try codexHome(ends: 86_400 * 5, renewed: 3_600))
        let one = try world.input("one", provider: "codex"), two = try world.input("two", provider: "codex")
        let first = Task { try await world.launcher.create(one, context: world.context) }
        let asked = await eventually { await world.owner.asked == ["one"] }
        XCTAssertTrue(asked)
        let second = try await soon { try await world.launcher.create(two, context: world.context) }
        XCTAssertNotNil(second, "a second Codex chat waited for the first one")
        await world.owner.answer("one"); _ = try await first.value
    }
    func testOnlyAFewChatsStartAtOnceAndATerminalIsNotCounted() async throws {
        let names = (0..<7).map { "chat\($0)" }
        let world = try await launcher(held: Set(names))
        let inputs = try names.map { try world.input($0) }
        let starts = inputs.map { input in Task { try await world.launcher.create(input, context: world.context) } }
        let full = await eventually { await world.owner.asked.count == BackendSessionStarts.chatsAtOnce }
        XCTAssertTrue(full)
        try await Task.sleep(nanoseconds: 200_000_000)
        let shell = try world.input("shell", provider: "shell", chat: false)
        let terminal = try await soon { try await world.launcher.create(shell, context: world.context) }
        XCTAssertNotNil(terminal, "a terminal waited for the chats that were starting")
        for name in names { await world.owner.answer(name) }
        for start in starts { _ = try await start.value }
        let peak = await world.owner.peak
        XCTAssertEqual(peak, BackendSessionStarts.chatsAtOnce)
        XCTAssertNil(world.launcher.starts.current)
        XCTAssertFalse(world.launcher.starts.chatSlots.isBusy)
    }

    // MARK: What is reserved for a start is good for 60 seconds; a wait can be longer

    func testTheNinthChatOfNineStillStartsAfterALongWait() async throws {
        let names = (0..<9).map { "chat\($0)" }
        let world = try await launcher(held: Set(names))
        let inputs = try names.map { try world.input($0) }
        let starts = inputs.map { input in Task { try await world.launcher.create(input, context: world.context) } }
        try await Task.sleep(nanoseconds: 200_000_000)
        // Every AI takes 40 seconds: the ninth waits 80 seconds for its place.
        for round in [4, 8, 9] {
            let asked = await eventually { await world.owner.asked.count == round }
            XCTAssertTrue(asked)
            world.clock.advance(40_000)
            for name in await world.owner.asked { await world.owner.answer(name) }
        }
        for start in starts { _ = try await start.value }
        let bound = await world.accounts.bound, pending = await world.accounts.pending
        XCTAssertEqual(bound.count, 9); XCTAssertEqual(pending, 0)
        XCTAssertNil(world.launcher.starts.current)
        XCTAssertFalse(world.launcher.starts.chatSlots.isBusy)
    }
    func testTheThirdChatOnALoginThatIsDueStillStartsAfterALongWait() async throws {
        let names = ["one", "two", "three"]
        let world = try await launcher(held: Set(names), codexHome: try codexHome(ends: 60, renewed: 0))
        let inputs = try names.map { try world.input($0, provider: "codex") }
        let starts = inputs.map { input in Task { try await world.launcher.create(input, context: world.context) } }
        try await Task.sleep(nanoseconds: 200_000_000)
        for round in 1...3 {
            let asked = await eventually { await world.owner.asked.count == round }
            XCTAssertTrue(asked)
            world.clock.advance(40_000)
            for name in await world.owner.asked { await world.owner.answer(name) }
        }
        for start in starts { _ = try await start.value }
        let bound = await world.accounts.bound, peak = await world.owner.peak
        XCTAssertEqual(bound.count, 3); XCTAssertEqual(peak, 1)
    }
    func testAChatWaitingForALoginKeepsNoPlaceFromTheOthers() async throws {
        let names = (0..<5).map { "codex\($0)" }
        let world = try await launcher(held: Set(names), codexHome: try codexHome(ends: 60, renewed: 0))
        let inputs = try names.map { try world.input($0, provider: "codex") }
        let starts = inputs.map { input in Task { try await world.launcher.create(input, context: world.context) } }
        let asked = await eventually { await world.owner.asked.count == 1 }
        XCTAssertTrue(asked)
        try await Task.sleep(nanoseconds: 200_000_000)
        let other = try world.input("other")
        let chat = try await soon { try await world.launcher.create(other, context: world.context) }
        XCTAssertNotNil(chat, "chats that wait for a login held every place")
        await world.owner.answerAll()
        for start in starts { _ = try await start.value }
        XCTAssertFalse(world.launcher.starts.chatSlots.isBusy)
    }

    /// The whole launch with the app's own tools handed to each session, on the test's clock.
    private struct Tools {
        let world: Launcher, launch: BackendCoordinatedSessionLaunch, leases: BackendSessionToolLeases
        let context = BackendLaunchContext(rememberTab: false)
    }
    private func tools(held: Set<String>) async throws -> Tools {
        let world = try await launcher(held: held)
        let endpoint = BackendTestMCPEndpoint(readiness: .ready,
            description: { try BackendMCPEndpointDescription(url: XCTUnwrap(URL(string: "http://127.0.0.1:9/mcp")), implementation: .native) },
            catalogue: { [try BackendMCPTool(id: "browser.open", wireName: "browser_open", description: "Fixture", inputSchema: .object([]), tier: .act)] },
            register: { _, _ in BackendMCPRegistration(id: UUID()) }, bind: { _, _, _ in }, revoke: { _ in })
        let data = world.root.appendingPathComponent("data")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let leases = try BackendSessionToolLeases(endpoint: endpoint, userData: data, clock: world.clock)
        let launch = try BackendCoordinatedSessionLaunch(launcher: world.launcher, providers: S26N3Providers(), sessionTools: leases,
            projectTools: try BackendProjectToolComposition(source: S26N3ProjectTools(), userData: data, inheritedEnvironment: [:]),
            reach: BackendBrowserToolReachAdapter(readiness: .ready, reachesDeviceWindows: { _ in false }, hostHoldsWindows: { false }))
        return Tools(world: world, launch: launch, leases: leases)
    }
    func testTheThirdStartOfOneTabStillHasItsToolsAfterALongWait() async throws {
        let names = ["one", "two", "three"], tools = try await tools(held: Set(names)), world = tools.world
        let inputs = try names.map { name in var input = try world.input(name); input.tabKey = "tab"; return input }
        let starts = inputs.map { input in Task { try await tools.launch.create(input, context: tools.context) } }
        try await Task.sleep(nanoseconds: 300_000_000)
        for round in 1...3 {
            let asked = await eventually { await world.owner.asked.count == round }
            XCTAssertTrue(asked)
            world.clock.advance(40_000)
            try await Task.sleep(nanoseconds: 100_000_000) // an expired lease is taken away by its owner
            for name in await world.owner.asked { await world.owner.answer(name) }
        }
        for start in starts { let made = try await start.value; XCTAssertTrue(made.browserTools) }
        let kept = await tools.leases.count, pending = await tools.leases.pendingCount, peak = await world.owner.peak
        XCTAssertEqual(kept, 3); XCTAssertEqual(pending, 0); XCTAssertEqual(peak, 1)
        _ = await tools.launch.stop()
    }
    func testAQuitStartsNoneOfTheChatsThatWaitForAPlace() async throws {
        let names = (0..<6).map { "chat\($0)" }, tools = try await tools(held: Set(names)), world = tools.world
        let inputs = try names.map { try world.input($0) }
        let starts = inputs.map { input in Task { try await tools.launch.create(input, context: tools.context) } }
        let full = await eventually { await world.owner.asked.count == BackendSessionStarts.chatsAtOnce }
        XCTAssertTrue(full)
        try await Task.sleep(nanoseconds: 300_000_000)
        let stop = Task { await tools.launch.stop() }
        try await Task.sleep(nanoseconds: 200_000_000)
        await world.owner.answerAll()
        let drained = await stop.value
        XCTAssertTrue(drained)
        var started = 0
        for start in starts { if (try? await start.value) != nil { started += 1 } }
        let asked = await world.owner.asked.count, pending = await world.accounts.pending
        XCTAssertEqual(started, BackendSessionStarts.chatsAtOnce)
        XCTAssertEqual(asked, BackendSessionStarts.chatsAtOnce, "a waiting chat started its AI during the quit")
        XCTAssertEqual(pending, 0)
    }

    // MARK: A chat that ends while it starts

    func testAChatThatEndedWhileStartingKeepsNoSeat() async throws {
        let world = try await launcher(held: ["one"])
        let one = try world.input("one")
        let first = Task { try await world.launcher.create(one, context: world.context) }
        let asked = await eventually { await world.owner.asked == ["one"] }
        XCTAssertTrue(asked)
        let known = await world.owner.ids["one"]
        let id = try XCTUnwrap(known)
        world.manager.kill(id)
        // Its clean-up does not wait for the start, so the start must not bind anything afterwards.
        let cleaned = try await soon { await world.launcher.processExited(id); return true }
        XCTAssertEqual(cleaned, true)
        await world.owner.answer("one")
        do { _ = try await first.value; XCTFail("A chat that ended was announced as started") } catch {}
        let bound = await world.accounts.bound, abandoned = await world.accounts.abandoned, noted = await world.ledger.noted
        XCTAssertEqual(bound, []); XCTAssertEqual(abandoned, 1); XCTAssertEqual(noted, [])
        XCTAssertNil(world.launcher.starts.current)
    }

    // MARK: The parts

    func testAGateWithRoomForTwoLetsTwoInAndKeepsTheOrder() async {
        let gate = BackendSessionAsyncGate(limit: 2), order = BackendF4Box<[Int]>([])
        await gate.enter(); await gate.enter()
        let third = Task { await gate.enter(); order.update { $0.append(3) } }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(order.value, [])
        gate.leave(); await third.value
        XCTAssertEqual(order.value, [3]); XCTAssertTrue(gate.isBusy)
        gate.leave(); gate.leave()
        XCTAssertFalse(gate.isBusy)
    }
    func testWhenACodexLoginIsDue() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func saved(ends: Double, renewed: Double) throws -> NativeRPCValue { try NativeRPCValue.parseJSON(Self.login(now: now, ends: ends, renewed: renewed)) }
        XCTAssertFalse(BackendSessionStarts.renewalDue(try saved(ends: 86_400, renewed: 3_600), now: now))
        XCTAssertTrue(BackendSessionStarts.renewalDue(try saved(ends: 60, renewed: 3_600), now: now))
        XCTAssertTrue(BackendSessionStarts.renewalDue(try saved(ends: 86_400, renewed: 86_400 * 9), now: now))
        XCTAssertTrue(BackendSessionStarts.renewalDue(nil, now: now))
        XCTAssertFalse(BackendSessionStarts.renewalDue(try NativeRPCValue.parseJSON(Data(#"{"OPENAI_API_KEY":"none"}"#.utf8)), now: now))
    }
    /// A made-up login file: no real token is read or written.
    private static func login(now: Date, ends: Double, renewed: Double) throws -> Data {
        let claims = Data("{\"exp\":\(Int(now.timeIntervalSince1970 + ends))}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let last = ISO8601DateFormatter().string(from: now.addingTimeInterval(-renewed)).dropLast() + ".123456789Z"
        return Data("{\"tokens\":{\"access_token\":\"e30.\(claims).x\"},\"last_refresh\":\"\(last)\"}".utf8)
    }
    private func codexHome(ends: Double, renewed: Double) throws -> String {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("s26n3-codex-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        try Self.login(now: Date(), ends: ends, renewed: renewed).write(to: home.appendingPathComponent("auth.json"))
        return home.path
    }
}
