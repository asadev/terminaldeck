import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

// 27 Dec (Asad: "your session did not came back ... it should not happen again"): another project's pkill ended three
// open sessions with SIGTERM (143) and they stayed ended. What each test proves is one line of that repair.

private let minute: Double = 60_000
private let start: Double = 1_800_000_000_000

/// Starts sessions as the app does: a new one is written down for its tab, and takes the tab over once it is up.
private actor ReturningStarter: BackendRestoreSessionStarting {
    struct Refused: LocalizedError { let errorDescription: String? = "It ended again while it was starting." }
    let store: NativeStateStore
    private(set) var inputs: [BackendCreateSessionInput] = []
    private(set) var names: [String?] = []
    private(set) var tookOver: [String] = []
    private var live: [BackendSessionMeta]
    private var comesUp = true
    private var whileStarting: (@Sendable () -> Void)?
    init(store: NativeStateStore, live: [BackendSessionMeta]) { self.store = store; self.live = live }
    func neverComesUp(_ whileStarting: (@Sendable () -> Void)? = nil) { comesUp = false; self.whileStarting = whileStarting }
    func comesUpAgain() { comesUp = true; whileStarting = nil }
    func end(_ id: String, code: Int) { for index in live.indices where live[index].id == id { live[index].exitCode = code } }
    func liveSessions() -> [BackendSessionMeta] { live }
    func create(_ input: BackendCreateSessionInput, context: BackendLaunchContext, holdOnFailure: Bool) async throws -> BackendSessionMeta {
        inputs.append(input)
        let meta = EndedRun.meta("returned-\(inputs.count)-\(UUID().uuidString.prefix(4))", input: input, conversation: input.resumeConversationId)
        try await store.ledgerNote(meta.id, saved: BackendNativeLedger.savedLaunch(meta, input: input, deviceKey: nil))
        live.append(meta)
        return meta
    }
    func takeOver(_ oldID: String, saved: BackendSessionSaved, input: BackendCreateSessionInput, context: BackendLaunchContext) async throws -> BackendSessionMeta {
        names.append(saved.title)
        let born = try await create(input, context: context, holdOnFailure: false)
        whileStarting?()
        guard comesUp else {
            try await store.ledgerForget(born.id); live.removeAll { $0.id == born.id }
            throw Refused()
        }
        try await store.ledgerForget(oldID); live.removeAll { $0.id == oldID }
        tookOver.append(oldID)
        return born
    }
}

/// One run of the app: its saved state, the sessions its helper lists, and the owner under test.
private struct EndedRun {
    let store: NativeStateStore
    let starter: ReturningStarter
    let restore: BackendSessionRestoreCoordinator
    let returns: BackendSessionReturns
    let clock: BackendF4Box<Double>
    let ready = BackendF4Box(true)
    let lines = BackendF4Box<[String]>([])

    static func meta(_ id: String, input: BackendCreateSessionInput, conversation: String?, code: Int? = nil) -> BackendSessionMeta {
        var meta = BackendSessionMeta(id: id, input: input, spawn: .init(provider: input.provider ?? "claude", command: "/fixture/ai", args: [], path: "/fixture",
            agentSessionId: conversation, tabKey: input.tabKey), now: Date(timeIntervalSince1970: 1))
        meta.exitCode = code
        return meta
    }
    /// A session of `row` as the helper lists it: its original launch, and how it ended (nil: it runs).
    static func listed(_ id: String, _ row: BackendSessionSaved, code: Int? = nil) -> BackendSessionMeta {
        meta(id, input: row.input(resume: false), conversation: row.conversationID, code: code)
    }

    init(_ world: BackendFoundationTestsS5SessionsWorld, state: NativeRPCValue, at time: Double = start, sessions: [BackendSessionMeta]) async throws {
        let clock = BackendF4Box(time)
        self.clock = clock
        store = NativeStateStore(initialState: state, clock: { clock.value })
        let ledger = try await BackendNativeLedger.activate(store: store)
        starter = ReturningStarter(store: store, live: sessions)
        let context = BackendSessionRestoreContext(readiness: .ready) { device, folder in .init(deviceKey: device, folder: folder) }
        restore = BackendSessionRestoreCoordinator(starter: starter, planner: world.planner, store: store, context: context,
            excludedAppWorkingDirectories: [], emit: { _ in })
        returns = BackendSessionReturns(restore: restore, waits: [.zero, .zero, .zero], clock: { clock.value })
        // As at every app start: each session the helper lists is noted again, the ended ones too.
        let rows = state["openSessions"].elements ?? []
        for meta in sessions {
            let row = try #require(rows.first { $0["tabKey"].string == meta.tabKey })
            try await ledger.started(meta, input: try BackendSessionSaved(row).input(resume: false), context: .init(rememberTab: true))
        }
    }
    func begin() async {
        await returns.begin(.init(ready: { [ready] in ready.value }, perform: { await $0() }, report: { [lines] line in lines.update { $0.append(line) } }),
                            listed: await starter.liveSessions())
        await returns.settled()
    }
    func end(_ id: String, code: Int) async {
        await starter.end(id, code: code); await returns.ended(id, code: code); await returns.settled()
    }
    func runState(_ id: String) async throws -> NativeSessionRun.State? { try await store.ledgerRun(id)?.state }
}

/// A state.json with these tabs open at the last quit.
private func saved(_ rows: [BackendSessionSaved]) -> NativeRPCValue {
    NativeStateStore.defaults.setting("openSessions", .array(rows.map(\.raw)))
        .setting(NativeStateStore.openTabsKey, .object(rows.compactMap(\.tabKey).map { .init($0, .number(start)) }))
}

@Suite("Ended sessions come back in their tab")
struct EndedSessionReturnsTests {
    private typealias World = BackendFoundationTestsS5SessionsWorld
    /// An AI tab whose conversation is on disk.
    private func tab(_ world: World, _ name: String, provider: String = "claude", extra: [NativeRPCValue.Field] = []) async throws -> BackendSessionSaved {
        let id = UUID().uuidString.lowercased()
        let row = try world.saved(try world.folder(name), provider: provider,
            extra: [.init("tabKey", .string("tab-" + name)), .init("agentSessionId", .string(id))] + extra)
        if provider == "claude" { try await world.transcript(for: row, id: id) }
        return row
    }

    // Rule 1: at once, the same tab, conversation, name, model, effort, permission mode, agent and project.
    @Test(arguments: [143, 137, 129]) func aSessionEndedFromOutsideStartsAgainInTheSameTab(code: Int) async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck", extra: [.init("title", .string("Desk App")), .init("model", .string("opus")), .init("effort", .string("high")),
                .init("permissionMode", .string("acceptEdits")), .init("agentProfileID", .string("deputy")), .init("projectId", .string("terminal-deck"))])
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin()
            #expect(await run.starter.inputs.isEmpty)
            await run.end("s1", code: code)
            let input = try #require(await run.starter.inputs.first)
            #expect(await run.starter.inputs.count == 1)
            #expect(await run.starter.tookOver == ["s1"]); #expect(await run.starter.names == ["Desk App"])
            #expect(input.resume == true); #expect(input.resumeConversationId == row.conversationID)
            #expect(input.replaces == "s1"); #expect(input.tabKey == "tab-deck"); #expect(input.cwd == row.cwd)
            #expect(input.model == "opus"); #expect(input.effort == "high"); #expect(input.permissionMode == "acceptEdits")
            #expect(input.agentProfileID == "deputy"); #expect(input.projectId == "terminal-deck")
            #expect(run.lines.value.count == 1)
            #expect(run.lines.value[0].contains("exit code \(code)") && run.lines.value[0].contains("Desk App") && run.lines.value[0].contains("started again"))
        }
    }

    // Rule 2: it ended while the app was closed.
    @Test func anEndWhileTheAppWasClosedIsMadeGoodAtTheNextStart() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let before = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await before.begin()
            let after = try await EndedRun(world, state: await before.store.getState(), sessions: [EndedRun.listed("s1", row, code: 143)])
            _ = try await after.restore.restore()
            #expect(await after.starter.inputs.isEmpty, "the ordinary restore leaves a listed session alone")
            await after.begin()
            #expect(await after.starter.inputs.map(\.resumeConversationId) == [row.conversationID])
            #expect(await after.starter.tookOver == ["s1"])
        }
    }

    @Test func withReopeningSwitchedOffNothingStartsAtAnAppStart() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let first = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await first.begin()
            let state = await first.store.getState()
            let off = state.setting("preferences", state["preferences"].setting("restoreSessions", .bool(false)))
            let next = try await EndedRun(world, state: off, sessions: [EndedRun.listed("s1", row, code: 143)])
            await next.begin()
            #expect(await next.starter.inputs.isEmpty)
        }
    }

    // Rule 3: once in ten minutes, also over a restart of the app; later it comes back again.
    @Test func endingAgainWithinTenMinutesItStaysEnded() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin()
            await run.end("s1", code: 143)
            let second = try #require(await run.starter.liveSessions().first)
            // The app is closed and opened again in between: the ten minutes still count.
            let closed = await run.store.getState()
            run.clock.value = start + 9 * minute
            await run.end(second.id, code: 143)
            #expect(await run.starter.inputs.count == 1)
            #expect(try await run.runState(second.id) == .stays)
            #expect(run.lines.value.last?.contains("stays ended") == true)

            let row2 = try BackendSessionSaved(try #require(closed["openSessions"].elements?.first))
            let soon = try await EndedRun(world, state: closed, at: start + 9 * minute, sessions: [EndedRun.listed(second.id, row2, code: 143)])
            await soon.begin()
            #expect(await soon.starter.inputs.isEmpty)
            let later = try await EndedRun(world, state: closed, at: start + 11 * minute, sessions: [EndedRun.listed(second.id, row2, code: 143)])
            await later.begin()
            #expect(await later.starter.inputs.count == 1)
        }
    }

    @Test func aStartThatFailsStaysEndedAndTheButtonContinuesTheSameConversation() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin(); await run.starter.neverComesUp()
            await run.end("s1", code: 143)
            #expect(await run.starter.inputs.count == 1)
            #expect(try await run.runState("s1") == .stays)
            #expect(run.lines.value.last?.contains("could not be started again") == true)
            await run.returns.look(); await run.returns.settled()
            #expect(await run.starter.inputs.count == 1, "nothing tries a second time by itself")
            // By hand it goes on at once, in the same conversation, whatever the ten minutes say.
            await run.starter.comesUpAgain()
            let again = try await run.restore.continueEnded("s1")
            #expect(again.agentSessionId == row.conversationID && again.tabKey == "tab-deck")
        }
    }

    @Test func aButtonPressThatFailsLeavesTheSessionAsItWas() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row, code: 143)])
            await run.starter.neverComesUp()
            await #expect(throws: ReturningStarter.Refused.self) { _ = try await run.restore.continueEnded("s1") }
            #expect(try await run.runState("s1") == .before)
            #expect(try await run.store.ledgerGet("s1")["agentSessionId"].string == row.conversationID)
        }
    }

    // Rule 4: what is never brought back.
    @Test(arguments: [0, 1, 130, 2]) func anOrdinaryEndStaysEnded(code: Int) async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin(); await run.end("s1", code: code)
            #expect(await run.starter.inputs.isEmpty)
            #expect(run.lines.value.isEmpty)
        }
    }

    @Test func aSessionThatWasClosedOrStoppedStaysClosed() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin()
            try await run.store.ledgerForget("s1") // every stop and close forgets the tab before it ends the program
            await run.end("s1", code: 143)
            #expect(await run.starter.inputs.isEmpty)
        }
    }

    @Test func taskWorkersChatsShellsAndCommandsStayWithTheirOwners() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let worker = try await tab(world, "worker", extra: [.init("taskID", .string("t-1"))])
            let project = try await tab(world, "project", extra: [.init("taskProject", .string("/p"))])
            let chat = try await tab(world, "chat", extra: [.init("chat", .bool(true))])
            let shell = try await tab(world, "shell", provider: "shell")
            let command = try BackendSessionSaved(try await tab(world, "command").raw.setting("tabKey", .string("command~hoot~1")))
            let rows = [worker, project, chat, shell, command]
            let run = try await EndedRun(world, state: saved(rows), sessions: rows.enumerated().map { EndedRun.listed("s\($0.offset)", $0.element) })
            await run.begin()
            for index in rows.indices { await run.end("s\(index)", code: 143) }
            #expect(await run.starter.inputs.isEmpty)
        }
    }

    @Test func aConversationOpenInAnotherTabIsNeverOpenedTwice() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let twin = try BackendSessionSaved(row.raw.setting("tabKey", .string("tab-twin")))
            let run = try await EndedRun(world, state: saved([row, twin]), sessions: [EndedRun.listed("s1", row), EndedRun.listed("s2", twin)])
            await run.begin(); await run.end("s1", code: 143)
            #expect(await run.starter.inputs.isEmpty)
            #expect(try await run.runState("s1") == .stays)
        }
    }

    // The session helper goes down with its sessions (it was hit too, or is being replaced): nothing is started into it,
    // nothing is given up, and the sessions come back when it answers again.
    @Test func whileTheHelperIsAwayNothingStartsAndNothingIsGivenUp() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin(); run.ready.value = false
            await run.end("s1", code: 143)
            #expect(await run.starter.inputs.isEmpty)
            #expect(try await run.runState("s1") == .ended)
            run.ready.value = true
            await run.returns.look(); await run.returns.settled()
            #expect(await run.starter.tookOver == ["s1"])
        }
    }

    @Test func aStartCutOffByTheHelperGoingAwayIsNoFailedStart() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin()
            await run.starter.neverComesUp { [ready = run.ready] in ready.value = false }
            await run.end("s1", code: 143)
            #expect(try await run.runState("s1") == .ended)
        }
    }

    // Rule 5: built from the state Asad's Mac is in. The helper still lists three sessions that ended with 143, the saved
    // list still names them, and nothing says when they ended. They stay ended: at the first start of this version, at
    // the next one, and when the helper that listed them is gone (a Mac restart), while the tab that ran comes back.
    @Test func sessionsThatHadEndedBeforeThisVersionStayEndedForGood() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let old = [try await tab(world, "one"), try await tab(world, "two"), try await tab(world, "three")]
            let running = try await tab(world, "running")
            let state = saved(old + [running])
            #expect(!state.has(NativeStateStore.sessionRunsKey))
            let listed = zip(["ended-1", "ended-2", "ended-3"], old).map { EndedRun.listed($0.0, $0.1, code: 143) } + [EndedRun.listed("live", running)]

            let first = try await EndedRun(world, state: state, sessions: listed)
            _ = try await first.restore.restore(); await first.begin()
            #expect(await first.starter.inputs.isEmpty)
            #expect(await first.store.getOpenSessions().count == 4, "the saved list itself is left alone")

            let second = try await EndedRun(world, state: await first.store.getState(), sessions: listed)
            _ = try await second.restore.restore(); await second.begin()
            #expect(await second.starter.inputs.isEmpty)
            #expect(first.lines.value.isEmpty && second.lines.value.isEmpty)

            let afterMacRestart = try await EndedRun(world, state: await second.store.getState(), sessions: [])
            let result = try await afterMacRestart.restore.restore(); await afterMacRestart.begin()
            #expect(await afterMacRestart.starter.inputs.map(\.tabKey) == ["tab-running"])
            #expect(result.dropped.filter { $0.contains("already ended") }.count == 3)
            #expect(try await afterMacRestart.store.heldSessions().isEmpty)
        }
    }

    // A Mac that shuts down ends every session with the same signals: after it, the open tabs come back as before.
    @Test func sessionsEndedByAShutdownComeBackWithTheOrdinaryRestore() async throws {
        try await BackendFoundationTestsS5SessionsWithWorld { world in
            let row = try await tab(world, "deck")
            let run = try await EndedRun(world, state: saved([row]), sessions: [EndedRun.listed("s1", row)])
            await run.begin(); await run.starter.neverComesUp()
            await run.end("s1", code: 143)
            #expect(try await run.runState("s1") == .stays)
            let next = try await EndedRun(world, state: await run.store.getState(), sessions: [])
            _ = try await next.restore.restore()
            #expect(await next.starter.inputs.map(\.tabKey) == ["tab-deck"])
        }
    }
}

@Suite("Ended sessions: what is written down about a tab's run")
struct EndedSessionRunRecordTests {
    private func row(_ key: String) -> NativeRPCValue {
        .object([.init("cwd", .string("/w")), .init("provider", .string("claude")), .init("tabKey", .string(key))])
    }
    @Test func aReplacementThatFailsGivesTheTabBackToTheRunningSession() throws {
        var ledger = try NativeOpenSessionLedger(saved: [])
        try ledger.note("a", saved: row("k")); try ledger.note("b", saved: row("k"))
        #expect(ledger.runs["k"]?.sessionID == "b")
        ledger.forget("b")
        #expect(ledger.run("a")?.state == .running)
        ledger.noteEnd("a", code: 143)
        #expect(ledger.undecidedEnds() == ["a"])
    }
    @Test func aResizeOrRenameOfAnEndedSessionDoesNotMakeItRunning() throws {
        var ledger = try NativeOpenSessionLedger(saved: [])
        try ledger.note("a", saved: row("k")); ledger.noteEnd("a", code: 143)
        try ledger.update("a", patch: .object([.init("title", .string("Name"))]))
        #expect(ledger.run("a")?.state == .ended && ledger.run("a")?.code == 143)
    }
    @Test func theRecordStaysBesideTheSavedTabsAndLeavesWithThem() async throws {
        let store = NativeStateStore(); try await store.startSessionLedger()
        #expect(!(await store.getState()).has(NativeStateStore.sessionRunsKey))
        try await store.ledgerNote("a", saved: row("k"))
        #expect(await store.getOpenSessions() == [row("k")])
        #expect(await store.getState()[NativeStateStore.sessionRunsKey]["k"]["state"].string == "running")
        try await store.ledgerForget("a")
        #expect(await store.getState()[NativeStateStore.sessionRunsKey].fields?.isEmpty == true)
    }
}
