import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// commands.run on a real terminal of its own (/bin/sh), never the app's sessions.
final class CommandRunTests: XCTestCase {
    private struct Rig {
        let manager: BackendPTYManager, runs: BackendCommandRuns, tool: BackendDeckToolsDefinition
        let folder: URL, storage: URL
        let started: BackendDeckCoreSecurityTestBox<[String]>, noted: BackendDeckCoreSecurityTestBox<[String]>
        let inputs: BackendDeckCoreSecurityTestBox<[BackendCreateSessionInput]>, logged: BackendDeckCoreSecurityTestBox<[NativeRPCValue]>
        let caller: BackendDeckCoreSecurityTestBox<BackendDeckCoreSecurityCaller>, clock: BackendDeckCoreSecurityTestBox<Double>
        func call(_ fields: [(String, NativeRPCValue)]) async throws -> BackendMCPToolReply {
            try await tool.handler(.init(sessionID: "", machineID: "", projectRoot: nil, attended: true, allowedTools: [], allowedTiers: [.read, .act, .alter], cancellation: .init()),
                BackendDeckToolsSupport.object(fields))
        }
        func run(_ command: String, _ more: [(String, NativeRPCValue)] = []) async throws -> NativeRPCValue {
            let reply = try await call([("folder", .string(folder.path)), ("command", .string(command))] + more)
            XCTAssertFalse(reply.isError, reply.structuredContent?.compact ?? "")
            return reply.structuredContent ?? .null
        }
        func id(_ command: String, _ more: [(String, NativeRPCValue)] = []) async throws -> String {
            let answer = try await run(command, more)
            return try XCTUnwrap(answer["id"].string)
        }
    }
    private static let full = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read, .act, .alter], keyID: "lark", askFirst: false)

    private static func host(_ manager: BackendPTYManager, inputs: BackendDeckCoreSecurityTestBox<[BackendCreateSessionInput]>,
                             started: BackendDeckCoreSecurityTestBox<[String]>) -> BackendCommandRuns.Host {
        .init(start: { input, title, exposed in
            inputs.edit { $0.append(input) }
            let launch = BackendCommandLine.launch(shell: "/bin/sh", line: try XCTUnwrap(input.commandLine?.line), path: "/usr/bin:/bin")
            var spawn = BackendSpawnSpec(provider: "shell", command: launch.command, args: launch.arguments, path: "/usr/bin:/bin", tabKey: input.tabKey)
            spawn.beforeExposure = exposed
            let meta = try manager.create(input, spawn: spawn)
            XCTAssertEqual(meta.title, title, "the name comes with the launch, no rename follows")
            return meta
        }, close: { manager.kill($0) }, sessions: { manager.list() }, kept: { manager.keptOutput($0) },
           observe: { event in manager.remoteServeObserve { event($0.event, $0.sequence) } }, noteStarter: { id, starter in started.edit { $0.append(id + " " + starter) } })
    }
    private func rig(_ caller: BackendDeckCoreSecurityCaller = full, closeAfter: Double = 0) throws -> Rig {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CommandRunTests-" + UUID().uuidString).resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("project"), storage = root.appendingPathComponent("storage")
        for item in [folder, storage] { try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true) }
        let manager = BackendPTYManager(inheritedEnvironment: ["HOME": root.path], onEvent: { _ in })
        addTeardownBlock {
            manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2_000)
            try? FileManager.default.removeItem(at: root)
        }
        let started = BackendDeckCoreSecurityTestBox<[String]>([]), noted = BackendDeckCoreSecurityTestBox<[String]>([])
        let inputs = BackendDeckCoreSecurityTestBox<[BackendCreateSessionInput]>([]), logged = BackendDeckCoreSecurityTestBox<[NativeRPCValue]>([])
        let who = BackendDeckCoreSecurityTestBox(caller), clock = BackendDeckCoreSecurityTestBox<Double>(0)
        let runs = BackendCommandRuns(host: Self.host(manager, inputs: inputs, started: started), now: { Date().addingTimeInterval(clock.get()) }, closeAfterSeconds: closeAfter)
        let gate = BackendCommandTools.Gate(resolve: { native in
            .init(native: native, caller: who.get(), callID: "fixture", attended: true, granted: nil, sessionLimits: .missing, now: { 0 },
                  startedByCopilot: { _ in false }, noteStarted: { id in noted.edit { $0.append(id) } })
        }, knownFolder: { path, _ in
            // The real rule for a key's folders (`BackendCompositionAuthority.knownFolder`).
            guard BackendTAGProjectGrant.permits(path, caller: who.get(), openProjects: [folder.path], allowedFolders: [folder.path]) || who.get().kind == .local else {
                throw NativeRPCError(code: "access-denied", message: "That project is outside this caller's current project grant.")
            }
            return path
        }, authorize: { _, _ in }, noteResult: { _, value in logged.edit { $0.append(value) } })
        let tool = try BackendCommandTools.definition(runs: runs, gate: gate, storageRoot: storage.path)
        return .init(manager: manager, runs: runs, tool: tool, folder: folder, storage: storage, started: started, noted: noted,
                     inputs: inputs, logged: logged, caller: who, clock: clock)
    }
    private func until(_ what: String, _ check: () -> Bool) async throws {
        for _ in 0..<200 { if check() { return }; try await Task.sleep(for: .milliseconds(25)) }
        XCTFail("never: " + what)
    }

    func testAFinishedCommandAnswersItsOutputAndItsOwnExitCode() async throws {
        let rig = try rig()
        let good = try await rig.run("basename \"$(pwd)\"; echo wrong >&2; echo done # a comment", [("title", .string("three lines"))])
        XCTAssertEqual(good["output"].string, "project\nwrong\ndone\n")
        XCTAssertEqual(good["exitCode"].number, 0); XCTAssertEqual(good["running"].bool, false)
        XCTAssertNotNil(good["seconds"].number)
        let bad = try await rig.run("echo first\nexit 7")
        XCTAssertEqual(bad["exitCode"].number, 7); XCTAssertEqual(bad["output"].string, "first\n")
        XCTAssertTrue(rig.noted.get().isEmpty, "a command that ended in time sends no news")
        try await until("the rows leave the side panel") { rig.manager.list().isEmpty }
        // The output never goes to the activity log.
        XCTAssertFalse(rig.logged.get().contains { $0.compact.contains("wrong") })
        XCTAssertEqual(rig.logged.get().last?["exitCode"].number, 7)
    }
    func testColoursAndProgressLinesAreCleaned() async throws {
        let rig = try rig()
        let answer = try await rig.run(#"printf '\033[1;31mred\033[0m\n\033]0;title\007one\r\ntwo\n10%%\r60%%\r100%%\n'"#)
        XCTAssertEqual(answer["output"].string, "red\none\ntwo\n100%\n")
    }
    func testACommandThatNeverEndsGoesOnAndIsReadAndStoppedByItsId() async throws {
        let rig = try rig()
        let first = try await rig.run("echo started; while true; do sleep 1; done", [("timeoutSeconds", .number(3))])
        XCTAssertEqual(first["running"].bool, true); XCTAssertEqual(first["exitCode"], .null); XCTAssertEqual(first["output"].string, "started\n")
        XCTAssertTrue(first["note"].string?.contains("Still running") == true && first["note"].string?.contains("notifications_wait") == true)
        let id = try XCTUnwrap(first["id"].string)
        XCTAssertEqual(rig.noted.get(), [id], "its end is news for the key that started it")
        let row = try XCTUnwrap(rig.manager.list().first { $0.id == id })
        XCTAssertEqual(row.title, "echo started; while true; do sleep 1;"); XCTAssertEqual(row.provider, "shell"); XCTAssertEqual(row.cwd, rig.folder.path)
        let next = try await rig.call([("id", .string(id)), ("offset", first["nextOffset"])])
        XCTAssertEqual(next.structuredContent?["output"].string, ""); XCTAssertEqual(next.structuredContent?["running"].bool, true)
        rig.manager.kill(id) // what sessions.stop does
        try await until("stopped") { rig.runs.running("key:lark").isEmpty }
        let last = try await rig.call([("id", .string(id))]).structuredContent
        XCTAssertEqual(last?["running"].bool, false); XCTAssertEqual(last?["output"].string, "started\n")
        XCTAssertTrue(last?["note"].string?.contains("stopped") == true)
    }
    func testAVeryLongOutputKeepsItsBeginningAndEndAndReadsTheMiddle() async throws {
        let rig = try rig()
        let answer = try await rig.run("i=0; while [ $i -lt 60000 ]; do echo line-$i; i=$((i+1)); done")
        let output = try XCTUnwrap(answer["output"].string)
        XCTAssertTrue(output.hasPrefix("line-0\nline-1\n")); XCTAssertTrue(output.hasSuffix("line-59998\nline-59999\n"))
        XCTAssertLessThan(output.utf8.count, 201_000)
        let from = try XCTUnwrap(answer["omitted"]["from"].number), to = try XCTUnwrap(answer["omitted"]["to"].number)
        XCTAssertTrue(output.contains("offsets \(Int(from)) to \(Int(to))"))
        let id = try XCTUnwrap(answer["id"].string)
        var offset = from, middle = ""
        while offset < to {
            let part = try await rig.call([("id", .string(id)), ("offset", .number(offset))]).structuredContent
            middle += part?["output"].string ?? ""
            let next = part?["nextOffset"].number ?? to
            XCTAssertGreaterThan(next, offset); offset = next
        }
        let whole = output.components(separatedBy: "\n[")[0] + middle
        XCTAssertTrue(whole.hasSuffix("line-59999\n"))
        XCTAssertEqual(whole.split(separator: "\n").count, 60_000, "nothing twice, nothing missing")
    }
    func testTheMaskerHidesKeysInOutputTitleAndLog() async throws {
        let rig = try rig(), key = "ghp_" + String(repeating: "aB3dE6gH9", count: 4)
        let answer = try await rig.run("echo token \(key)", [("title", .string("Push with \(key)"))])
        XCTAssertFalse(answer.compact.contains(key)); XCTAssertTrue(answer["output"].string?.contains("token") == true)
        XCTAssertFalse(rig.logged.get().contains { $0.compact.contains(key) })
        let row = BackendDeckCoreSecurityActionLog.scrubArguments(BackendCompositionProductionBindings.redacted(BackendCommandTools.id,
            BackendDeckToolsSupport.object([("folder", .string("/work/api")), ("command", .string("echo " + key))])))
        XCTAssertFalse(row.compact.contains(key)); XCTAssertEqual(row["folder"].string, "/work/api"); XCTAssertTrue(row["command"].string?.hasPrefix("echo ") == true)
    }
    func testAFolderOutsideTheKeyIsRefusedBeforeAnythingRuns() async throws {
        let rig = try rig(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "lark", askFirst: false, folders: ["/somewhere/else"]))
        let outside = try await rig.call([("folder", .string(rig.folder.path)), ("command", .string("echo no"))])
        XCTAssertTrue(outside.isError)
        rig.caller.set(Self.full)
        for (folder, command) in [(rig.storage.path, "echo no"), (rig.folder.path + "/missing", "echo no"), (rig.folder.path, "  ")] {
            let reply = try await rig.call([("folder", .string(folder)), ("command", .string(command))]); XCTAssertTrue(reply.isError)
        }
        let both = try await rig.call([("id", .string("x")), ("command", .string("echo no"))]); XCTAssertTrue(both.isError)
        XCTAssertTrue(rig.inputs.get().isEmpty)
    }
    func testWhoMayRunCommands() async throws {
        let rig = try rig()
        let may: [BackendDeckCoreSecurityCaller] = [.local, Self.full, .init(kind: .session, tiers: [.read, .act], sessionID: "s1", machineID: "")]
        let mayNot: [BackendDeckCoreSecurityCaller] = [.init(kind: .key, tiers: [.read], keyID: "look"), .init(kind: .key, tiers: [.read, .act], keyID: "work"),
            .init(kind: .remote, tiers: [.read, .act, .alter], deviceID: "phone")]
        for caller in may { rig.caller.set(caller); _ = try await rig.run("true") }
        for caller in mayNot {
            rig.caller.set(caller)
            let reply = try await rig.call([("folder", .string(rig.folder.path)), ("command", .string("true"))]); XCTAssertTrue(reply.isError)
        }
        XCTAssertEqual(rig.inputs.get().count, 3)
        // Lower keys do not even see it, nor the restart of the session host.
        for id in [BackendCommandTools.id, "developer.session_host_restart"] {
            let tool = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture.", inputSchema: .object([.init("type", .string("object"))]), tier: .act)
            let policy = BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "" }, run: { _, _ in .init(value: .null) })
            XCTAssertTrue(tool.visible(to: nil, caller: Self.full) && policy.visible(to: nil, caller: Self.full))
            XCTAssertTrue(policy.visible(to: nil, caller: .local))
            for caller in mayNot.prefix(2) { XCTAssertFalse(tool.visible(to: nil, caller: caller) || policy.visible(to: nil, caller: caller), id) }
        }
    }
    func testWithNeitherIdNorCommandItListsTheCallersOwnCommands() async throws {
        let rig = try rig()
        let none = try await rig.call([]).structuredContent ?? .null
        XCTAssertEqual(none["commands"].elements?.count, 0); XCTAssertTrue(none["note"].string?.contains("give folder and command") == true)
        let ended = try await rig.id("exit 3", [("title", .string("Fails"))])
        let going = try await rig.id("sleep 30", [("title", .string("Goes on")), ("timeoutSeconds", .number(0))])
        let list = try await rig.call([]).structuredContent ?? .null, rows = list["commands"].elements ?? []
        XCTAssertEqual(Set(rows.compactMap { $0["id"].string }), [ended, going])
        let first = try XCTUnwrap(rows.first { $0["id"].string == ended }), second = try XCTUnwrap(rows.first { $0["id"].string == going })
        XCTAssertEqual(first["exitCode"].number, 3); XCTAssertEqual(first["running"].bool, false); XCTAssertEqual(first["title"].string, "Fails")
        XCTAssertEqual(second["exitCode"], .null); XCTAssertEqual(second["running"].bool, true); XCTAssertEqual(second["folder"].string, rig.folder.path)
        XCTAssertNotNil(second["startedAt"].string); XCTAssertFalse(second.has("output"))
        rig.caller.set(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "wren", askFirst: false))
        let other = try await rig.call([]).structuredContent ?? .null
        XCTAssertEqual(other["commands"].elements?.count, 0, "another key's commands are not its own")
        rig.manager.kill(going)
    }

    func testEachCallerReadsOnlyItsOwnCommandsAndHootEvery() async throws {
        let rig = try rig(), id = try await rig.id("echo mine")
        rig.caller.set(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "finch", askFirst: false))
        let other = try await rig.call([("id", .string(id))]); XCTAssertTrue(other.isError)
        rig.caller.set(.local)
        let hoot = try await rig.call([("id", .string(id))]); XCTAssertEqual(hoot.structuredContent?["output"].string, "mine\n")
    }
    func testNoMoreThanSixRunAtOnceForOneCaller() async throws {
        let rig = try rig()
        for number in 1...6 { _ = try await rig.run("sleep 60", [("timeoutSeconds", .number(0)), ("title", .string("job \(number)"))]) }
        let seventh = try await rig.call([("folder", .string(rig.folder.path)), ("command", .string("sleep 60"))])
        XCTAssertTrue(seventh.isError)
        let text = seventh.structuredContent?["error"].string ?? ""
        for number in 1...6 { XCTAssertTrue(text.contains("job \(number)")) }
        rig.caller.set(.local)
        let hoot = try await rig.run("echo free"); XCTAssertEqual(hoot["output"].string, "free\n")
    }
    func testAnEndedCommandIsKeptForAnHourOrTwentyNewerOnes() async throws {
        let rig = try rig(), first = try await rig.id("echo old")
        rig.clock.set(3_500); let still = try await rig.call([("id", .string(first))]); XCTAssertFalse(still.isError)
        rig.clock.set(3_700); let gone = try await rig.call([("id", .string(first))]); XCTAssertTrue(gone.isError)
        rig.clock.set(0)
        let second = try await rig.id("echo again")
        for _ in 0..<20 { _ = try await rig.run("true") }
        let kept = try await rig.call([("id", .string(second))]); XCTAssertTrue(kept.isError)
    }
    func testALostSessionHostIsSaidAndNoExitCodeIsInvented() async throws {
        let sink = BackendDeckCoreSecurityTestBox<(@Sendable (BackendSessionEvent, UInt64) -> Void)?>(nil), closed = BackendDeckCoreSecurityTestBox<[String]>([])
        let runs = BackendCommandRuns(host: .init(start: { input, _, exposed in
            exposed("lost-1")
            return .init(id: "lost-1", input: input, spawn: .init(provider: "shell", command: "/bin/sh", args: [], path: "", tabKey: input.tabKey))
        }, close: { id in closed.edit { $0.append(id) } }, sessions: { [] }, kept: { _ in nil },
           observe: { event in sink.set(event); return NativeRPCSubscription(id: UUID()) { } }, noteStarter: { _, _ in }), closeAfterSeconds: 0)
        let run = try await runs.start(folder: "/work/api", command: "make", title: "make", caller: Self.full)
        sink.get()?(.data(id: "lost-1", text: "half\n"), 1); sink.get()?(.exit(id: "lost-1", exitCode: -1), 2)
        await run.wait(seconds: 5)
        let answer = BackendCommandTools.answer(run, run.state(at: Date()), offset: nil, caller: Self.full)
        XCTAssertEqual(answer["running"].bool, false); XCTAssertEqual(answer["exitCode"], .null); XCTAssertEqual(answer["output"].string, "half\n")
        XCTAssertTrue(answer["note"].string?.contains("session host ended") == true)
        try await until("its row is closed") { closed.get() == ["lost-1"] }
        XCTAssertTrue(runs.running("key:lark").isEmpty)
    }
    /// Stands for the session host: what it holds, and only the pieces its stream let through.
    private final class HostStandIn: Sendable {
        let sink = BackendDeckCoreSecurityTestBox<(@Sendable (BackendSessionEvent, UInt64) -> Void)?>(nil)
        let kept = BackendDeckCoreSecurityTestBox<BackendKeptOutput?>(nil), slow = BackendDeckCoreSecurityTestBox<Double>(0)
        let meta = BackendDeckCoreSecurityTestBox<BackendSessionMeta?>(nil), closed = BackendDeckCoreSecurityTestBox<[String]>([])
        private let alive = BackendDeckCoreSecurityTestBox<BackendCommandRuns?>(nil) // the store lives as long as the test
        func store() -> BackendCommandRuns {
            let runs = BackendCommandRuns(host: .init(start: { input, _, exposed in
                exposed("job")
                let meta = BackendSessionMeta(id: "job", input: input, spawn: .init(provider: "shell", command: "/bin/sh", args: [], path: "", tabKey: input.tabKey))
                self.meta.set(meta); return meta
            }, close: { id in self.closed.edit { $0.append(id) } }, sessions: { [] }, kept: { _ in
                Thread.sleep(forTimeInterval: self.slow.get()); return self.kept.get()
            }, observe: { event in self.sink.set(event); return NativeRPCSubscription(id: UUID()) { } }, noteStarter: { _, _ in }), closeAfterSeconds: 0)
            alive.set(runs); return runs
        }
        func send(_ number: UInt64, _ text: String) { sink.get()?(.data(id: "job", text: text), number) }
        func exit(_ number: UInt64, _ code: Int = 0) { sink.get()?(.exit(id: "job", exitCode: code), number) }
    }
    private func text(_ run: BackendCommandRun) -> String { run.state(at: Date()).output.answer().parts.map(\.text).joined() }

    func testOutputTheStreamSkippedIsFetchedFromTheSessionHost() async throws {
        // All of a short output, and the middle of a longer one: the answer is whole and has nothing to say about it.
        let short = HostStandIn(), first = try await short.store().start(folder: "/work/api", command: "pwd", title: "pwd", caller: Self.full)
        XCTAssertEqual(short.meta.get()?.title, "pwd")
        short.kept.set(.init(text: "/work/api\r\n", through: 1, cuts: 2)); short.exit(2)
        await first.wait(seconds: 5)
        XCTAssertEqual(first.end, .exited(0)); XCTAssertEqual(text(first), "/work/api\n")

        let long = HostStandIn(), store = long.store(), run = try await store.start(folder: "/work/api", command: "git log -p", title: "log", caller: Self.full)
        let pieces = (0..<2_000).map { "line-\($0)\r\n" }
        for (index, piece) in pieces.enumerated() where !(3..<700).contains(index) { long.send(UInt64(index + 11), piece) }
        long.kept.set(.init(text: pieces.joined(), through: 2_010, since: 10, cuts: 2)); long.exit(2_011, 3)
        await run.wait(seconds: 5)
        let answer = BackendCommandTools.answer(run, run.state(at: Date()), offset: nil, caller: Self.full)
        XCTAssertEqual(answer["output"].string, (0..<2_000).map { "line-\($0)\n" }.joined()); XCTAssertEqual(answer["exitCode"].number, 3)
        XCTAssertTrue(answer["note"].isNullish, answer.compact)
        try await until("the row leaves after the fetch") { long.closed.get() == ["job"] }
    }
    func testAPieceOnItsWayIsNeitherDoubledNorLost() async throws {
        let host = HostStandIn(), store = host.store(), run = try await store.start(folder: "/work/api", command: "make", title: "make", caller: Self.full)
        host.send(1, "one\r\n")
        host.kept.set(.init(text: "one\r\ntwo\r\nthree\r\n", through: 3, since: 0, cuts: 1))
        store.refresh(run)
        XCTAssertEqual(text(run), "one\ntwo\nthree\n")
        host.send(3, "three\r\n") // was on its way
        host.send(4, "four\r\n")
        XCTAssertEqual(text(run), "one\ntwo\nthree\nfour\n")
        // Arrives while the host is asked, newer than its answer.
        run.compare { host.send(5, "five\r\n"); host.send(7, "seven\r\n"); return .init(text: "one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix\r\n", through: 6, since: 0, cuts: 2) }
        XCTAssertEqual(text(run), "one\ntwo\nthree\nfour\nfive\nsix\nseven\n")
    }
    func testWhenTheHostLetGoOfTheBeginningBothPartsStayAndItIsSaid() async throws {
        let host = HostStandIn(), store = host.store(), run = try await store.start(folder: "/work/api", command: "make", title: "make", caller: Self.full)
        let pieces = (0..<9_000).map { "line-\($0)\r\n" }
        for index in 0..<3_000 { host.send(UInt64(index + 1), pieces[index]) }
        host.kept.set(.init(text: pieces[5_000...].joined(), through: 9_000, since: 0, cuts: 1)); host.exit(9_001)
        await run.wait(seconds: 5)
        let answer = BackendCommandTools.answer(run, run.state(at: Date()), offset: nil, caller: Self.full), output = answer["output"].string ?? ""
        XCTAssertTrue(output.hasPrefix("line-0\nline-1\n")); XCTAssertTrue(output.hasSuffix("line-8999\n"))
        XCTAssertTrue(output.contains("line-2999\n\n" + BackendCommandRun.holeLine + "\nline-5000\n"))
        XCTAssertTrue(answer["note"].string?.contains("interrupted") == true)

        // The stream was never cut: what it brought is whole, and more than the host still holds.
        let calm = HostStandIn(), other = try await calm.store().start(folder: "/work/api", command: "make", title: "make", caller: Self.full)
        for (index, piece) in pieces.enumerated() { calm.send(UInt64(index + 1), piece) }
        calm.kept.set(.init(text: pieces[5_000...].joined(), through: 9_000, since: 0, cuts: 0)); calm.exit(9_001)
        await other.wait(seconds: 5)
        XCTAssertEqual(text(other), (0..<9_000).map { "line-\($0)\n" }.joined()); XCTAssertTrue(other.state(at: Date()).doubts.isEmpty)
    }
    /// The news of an end goes out with the exit; a caller not noted by then must get the end in its answer.
    func testAnEndWhoseOutputIsStillFetchedIsNotAnsweredAsRunning() async throws {
        let host = HostStandIn(), store = host.store(), noted = BackendDeckCoreSecurityTestBox<[String]>([])
        let gate = BackendCommandTools.Gate(resolve: { native in
            .init(native: native, caller: Self.full, callID: "fixture", attended: true, granted: nil, sessionLimits: .missing, now: { 0 },
                  startedByCopilot: { _ in false }, noteStarted: { id in noted.edit { $0.append(id) } })
        }, knownFolder: { path, _ in path }, authorize: { _, _ in }, noteResult: { _, _ in })
        let tool = try BackendCommandTools.definition(runs: store, gate: gate, storageRoot: "/nowhere")
        _ = try await store.start(folder: "/work/api", command: "make", title: "make", caller: Self.full)
        host.kept.set(.init(text: "done\r\n", through: 1)); host.slow.set(0.5); host.exit(2)
        let reply = try await tool.handler(.init(sessionID: "", machineID: "", projectRoot: nil, attended: true, allowedTools: [], allowedTiers: [.read, .act, .alter], cancellation: .init()),
            BackendDeckToolsSupport.object([("id", .string("job"))]))
        XCTAssertEqual(reply.structuredContent?["running"].bool, false); XCTAssertEqual(reply.structuredContent?["exitCode"].number, 0)
        XCTAssertEqual(reply.structuredContent?["output"].string, "done\n"); XCTAssertTrue(noted.get().isEmpty)
    }
    /// An update of the app: a new store finds the running command again by the key the session host kept with it.
    func testACommandOutlivesTheAppThatStartedIt() async throws {
        // The first store stands for the app that is gone: it leaves the row alone here.
        let rig = try rig(closeAfter: 30)
        let id = try await rig.id("echo before; while [ ! -f go ]; do sleep 0.1; done; echo after; exit 3", [("timeoutSeconds", .number(0))])
        try await until("its first line") { rig.manager.scrollback(id).contains("before") }
        let again = BackendCommandRuns(host: Self.host(rig.manager, inputs: rig.inputs, started: rig.started), closeAfterSeconds: 0)
        await again.findAgain()
        XCTAssertEqual(rig.started.get(), [id + " key:lark"])
        let found = await again.find(id, caller: Self.full), run = try XCTUnwrap(found)
        XCTAssertNil(run.end); XCTAssertEqual(run.state(at: Date()).output.answer().parts.first?.text, "before\n")
        XCTAssertTrue(FileManager.default.createFile(atPath: rig.folder.appendingPathComponent("go").path, contents: nil))
        await run.wait(seconds: 10)
        XCTAssertEqual(run.end, .exited(3)); XCTAssertEqual(run.state(at: Date()).output.answer().parts.first?.text, "before\nafter\n")
    }
    func testTheStartIsAPlainTerminalForTheSessionHostAndNobodyCanSendACommandIn() async throws {
        let rig = try rig(); _ = try await rig.run("true")
        let input = try XCTUnwrap(rig.inputs.get().first)
        XCTAssertEqual(input.provider, "shell"); XCTAssertEqual(input.chat, false); XCTAssertNil(input.origin)
        #if TD_HOST_ACCOUNT_BRIDGE
        XCTAssertTrue(BackendHOSTMixedLeaseRoute.eligible(input, .init(rememberTab: false)), "it lives in the session host")
        #endif
        XCTAssertEqual(BackendCommandKey(input.tabKey)?.owner, "key:lark"); XCTAssertNil(BackendCommandKey(UUID().uuidString))
        // What a window, a phone or a saved tab sends is never a command.
        let wire = try JSONEncoder().encode(input)
        XCTAssertFalse(String(decoding: wire, as: UTF8.self).contains("\"true\""))
        let sent = try JSONDecoder().decode(BackendCreateSessionInput.self, from: Data(#"{"cwd":"/tmp","cols":80,"rows":24,"commandLine":"rm -rf x"}"#.utf8))
        XCTAssertNil(sent.commandLine?.line)
        let launch = BackendCommandLine.launch(shell: "/bin/zsh", line: "make", path: "/a:/b's")
        XCTAssertEqual(launch.command, "/bin/zsh"); XCTAssertEqual(Array(launch.arguments.prefix(2)), ["-l", "-c"])
        XCTAssertEqual(launch.arguments.last, "export PATH='/a:/b'\\''s' PAGER=cat GIT_PAGER=cat\nmake")
    }
    func testTitles() {
        XCTAssertEqual(BackendCommandTools.title(nil, command: "\n# build it\n  swift   build -c release --product TerminalDeck\necho x"), "swift build -c release --product")
        XCTAssertEqual(BackendCommandTools.title("  My\nbuild ", command: "make"), "My build")
        let long = BackendCommandTools.title(nil, command: String(repeating: "word", count: 20))
        XCTAssertTrue(!long.isEmpty && long.count <= 40)
    }
}

final class CommandOutputTests: XCTestCase {
    private func filled(_ text: String) -> BackendCommandOutput { var output = BackendCommandOutput(); output.append(text); return output }
    func testSequencesCutBetweenTwoPiecesLeaveNothingBehind() {
        var output = BackendCommandOutput()
        for piece in ["a\u{1b}", "[3", "2mb\u{1b}]8;;http://x\u{1b}", "\\c\r", "\nd\u{8}e\n", "Contin", "ue? "] { output.append(piece) }
        let answer = output.answer()
        XCTAssertEqual(answer.parts.first?.text, "abc\ne\n"); XCTAssertEqual(answer.unfinished, "Continue? ")
        output.finish(); XCTAssertEqual(output.answer().parts.first?.text, "abc\ne\nContinue? ")
    }
    func testMoreThanIsKeptIsSaidWithItsOffsets() throws {
        var output = BackendCommandOutput()
        let line = String(repeating: "x", count: 99) + "\n"
        for _ in 0..<80 { output.append(String(repeating: line, count: 1_000)) }
        XCTAssertEqual(output.total, 8_000_000)
        let answer = output.answer(), gone = try XCTUnwrap(answer.gone)
        XCTAssertGreaterThan(gone.count, 2_000_000); XCTAssertEqual(answer.parts.count, 2)
        // Reading on from inside the lost part goes on at its end.
        let on = output.answer(from: gone.lowerBound + 10)
        XCTAssertEqual(on.parts.first?.from, gone.upperBound); XCTAssertTrue(on.parts.first?.text.hasPrefix("xxx") == true)
        XCTAssertEqual(output.answer(from: gone.lowerBound - 100).next, gone.upperBound)
    }
    func testAPrivateKeyIsHiddenAlsoWhereAnAnswerCutsIt() {
        let body = (0..<40).map { _ in String(repeating: "Qk1", count: 21) }.joined(separator: "\n")
        let text = "before\n-----BEGIN RSA PRIVATE KEY-----\n" + body + "\n-----END RSA PRIVATE KEY-----\nafter\n"
        XCTAssertFalse(filled(text).answer().parts[0].text.contains("Qk1"))
        // Read on from the middle of the block, and a block that is not finished yet.
        let middle = filled(text).answer(from: 200).parts[0].text
        XCTAssertFalse(middle.contains("Qk1")); XCTAssertTrue(middle.contains("after"))
        let open = filled("before\n-----BEGIN RSA PRIVATE KEY-----\n" + body + "\n").answer().parts[0].text
        XCTAssertFalse(open.contains("Qk1")); XCTAssertTrue(open.contains("before"))
    }
}
