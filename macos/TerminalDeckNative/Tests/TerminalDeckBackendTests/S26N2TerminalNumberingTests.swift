import Foundation
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckBackend

/// d9f23658ff28: a tab opened on a session that is printing shows each line once: what is in the history it reads is
/// known by its keeper's numbers, whenever the history and the output arrive.
final class S26N2TerminalNumberingTests: XCTestCase, @unchecked Sendable {
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var texts: [(id: String, text: String)] = []
        func add(_ event: BackendSessionEvent) { if case .data(let id, let text) = event { lock.withLock { texts.append((id, text)) } } }
        var count: Int { lock.withLock { texts.count } }
        var all: [(id: String, text: String)] { lock.withLock { texts } }
    }
    private static let lines = 300
    /// Prints its lines in two pieces each, for about a second and a half.
    private static let program = "$| = 1; for my $n (1..\(lines)) { print \"line $n\"; select(undef, undef, undef, 0.002); print \" end\\r\\n\"; select(undef, undef, undef, 0.002); } sleep 1 while 1;"
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().appendingPathComponent("tdh-n2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// Opens the session a few times while it prints, and plays each opening with the answer arriving at many moments.
    private func open(_ id: String, _ manager: BackendPTYManager, _ sent: Sent, file: StaticString = #filePath, line: UInt = #line) async throws {
        var openings: [(from: Int, text: String, through: UInt64?)] = []
        for start in [20, 100, 180] {
            for _ in 0..<500 where sent.count < start { try await Task.sleep(for: .milliseconds(5)) }
            let from = max(sent.count - 5, 0) // some output is still on its way to the terminal that begins to listen
            let read = manager.remountNumbered(id)
            openings.append((from, read.text, read.through))
        }
        for _ in 0..<1_000 where !sent.all.suffix(3).map({ BackendTerminalNumbering.read($0.text)?.text ?? $0.text }).joined().contains("line \(Self.lines) end") {
            try await Task.sleep(for: .milliseconds(10))
        }
        let all = sent.all.filter { $0.id == id }, wanted = (1...Self.lines).map { "line \($0) end" }
        XCTAssertNil(BackendTerminalNumbering.read(try XCTUnwrap(all.last).text), "no number once every reading is over", file: file, line: line)
        for opening in openings {
            XCTAssertNotNil(opening.through, file: file, line: line)
            for answered in [0, 1, 4, 6, 9, 15, 40, 400].map({ min(opening.from + $0, all.count) }) {
                let terminal = BackendTerminalProbe(cols: 100, rows: 30)
                var fill = TerminalBackfill()
                func take(_ range: Range<Int>) {
                    for item in all[range] {
                        let found = BackendTerminalNumbering.read(item.text)
                        if let now = fill.push(found?.text ?? item.text, sequence: found?.sequence) { terminal.feed(now) }
                    }
                }
                take(opening.from..<answered)
                terminal.feed(try XCTUnwrap(fill.release(backlog: opening.text, through: opening.through)).text)
                take(answered..<all.count)
                XCTAssertEqual(terminal.history.filter { !$0.isEmpty }, wanted, "from \(opening.from), answered at \(answered)", file: file, line: line)
            }
        }
    }

    func testAShellOfThisAppIsShownOnceHoweverItsOutputArrives() async throws {
        let root = try scratch(), sent = Sent()
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { sent.add($0) })
        manager.enableCleanRedraws()
        defer { manager.beginShutdown() }
        let id = try manager.create(.init(cwd: root.path, cols: 100, rows: 30, provider: "shell"),
                                    spawn: .init(provider: "shell", command: "/usr/bin/perl", args: ["-e", Self.program], path: "/usr/bin:/bin")).id
        try await open(id, manager, sent)
    }

    #if TD_HOST_INTEGRATED
    /// The numbers are the ones every keeper sends since the first: its events and its snapshots.
    func testAShellInTheKeeperIsShownOnceHoweverItsOutputArrives() async throws {
        let root = try scratch(), sent = Sent()
        let paths = try BackendHOSTPaths(dataDirectory: root); _ = try paths.secret(create: true)
        let helper = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let server = try BackendHOSTServer(paths: paths, hostVersion: "numbering-fixture", manager: helper,
            launch: { try helper.hostCreate($0) }, snapshot: { helper.hostSnapshot($0) }, onIdle: {})
        let client = try BackendHOSTClient(paths: paths)
        let app = BackendPTYManager(inheritedEnvironment: ["HOME": root.path, "LANG": "en_US.UTF-8"], onEvent: { sent.add($0) })
        app.enableCleanRedraws()
        let bridge = BackendHOSTManagerBridge(client: client, write: { try client.write($0, bytes: $1, expectedCreatedAt: $2) },
            drain: { try await client.drain(timeoutMilliseconds: $0) }, setWatched: { try client.setWatched($0) },
            stampIndependent: { $0.ownerIndependent = true })
        let ready = XCTestExpectation(description: "attached")
        try app.installHOSTFrontend(bridge, ready: { ready.fulfill() }, disconnected: {})
        await fulfillment(of: [ready], timeout: 5)
        defer { client.detach(); server.stopListening(); helper.beginShutdown(); app.beginShutdown() }
        let hosted = try app.createHOST(.init(cwd: root.path, cols: 100, rows: 30, provider: "shell"),
            spawn: .init(provider: "shell", command: "/usr/bin/perl", args: ["-e", Self.program], path: "/usr/bin:/bin"),
            context: BackendLaunchContext(), machineID: "", independent: true)
        try await open(hosted.id, app, sent)
        try client.stopAll(); _ = await helper.drain()
    }
    /// 31 Dec: a size its keeper is slow to take held up every other session, and whoever gave it, for up to 0.3 s.
    func testASizeThatHangsHoldsNothingUp() async throws {
        let root = try scratch(), sent = Sent()
        let paths = try BackendHOSTPaths(dataDirectory: root); _ = try paths.secret(create: true)
        let helper = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let server = try BackendHOSTServer(paths: paths, hostVersion: "size-fixture", manager: helper,
            launch: { try helper.hostCreate($0) }, snapshot: { helper.hostSnapshot($0) }, onIdle: {})
        let client = try BackendHOSTClient(paths: paths)
        let app = BackendPTYManager(inheritedEnvironment: ["HOME": root.path, "LANG": "en_US.UTF-8"], onEvent: { sent.add($0) })
        app.enableCleanRedraws()
        let bridge = BackendHOSTManagerBridge(client: client, write: { try client.write($0, bytes: $1, expectedCreatedAt: $2) },
            drain: { try await client.drain(timeoutMilliseconds: $0) }, setWatched: { try client.setWatched($0) },
            stampIndependent: { $0.ownerIndependent = true })
        let ready = XCTestExpectation(description: "attached")
        try app.installHOSTFrontend(bridge, ready: { ready.fulfill() }, disconnected: {})
        await fulfillment(of: [ready], timeout: 5)
        defer { client.detach(); server.stopListening(); helper.beginShutdown(); app.beginShutdown() }
        let hosted = try app.createHOST(.init(cwd: root.path, cols: 100, rows: 30, provider: "shell"),
            spawn: .init(provider: "shell", command: "/bin/sh", args: ["-c", "read go; echo stuck; cat"], path: "/usr/bin:/bin"),
            context: BackendLaunchContext(), machineID: "", independent: true)
        let pid = try XCTUnwrap(helper.pidOf(hosted.id))
        // The first size of a plain terminal looks what runs in it; from then on it gets its sizes alone.
        try app.resize(hosted.id, cols: 90, rows: 25)
        _ = await app.cleanScreen(hosted.id)
        for _ in 0..<300 where BackendPTYManager.terminalSize(ofProgram: pid) != .init(cols: 90, rows: 25) { try await Task.sleep(for: .milliseconds(10)) }
        // The keeper stands still for a second once its session prints.
        let held = helper.remoteServeObserve { if case .data(_, let text) = $0.event, text.contains("stuck") { usleep(1_000_000) } }
        try app.write(hosted.id, data: "go\n")
        try await Task.sleep(for: .milliseconds(150))
        let clock = ContinuousClock(), begun = clock.now
        try app.resize(hosted.id, cols: 80, rows: 24)
        XCTAssertLessThan(clock.now - begun, .milliseconds(150), "the size goes on by itself")
        _ = await app.cleanScreen(hosted.id)
        XCTAssertLessThan(clock.now - begun, .milliseconds(700), "who needs it waits a moment, not for ever")
        for _ in 0..<300 where BackendPTYManager.terminalSize(ofProgram: pid) != .init(cols: 80, rows: 24) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(BackendPTYManager.terminalSize(ofProgram: pid), .init(cols: 80, rows: 24), "and it arrives")
        held.cancel()
        try client.stopAll(); _ = await helper.drain()
    }
    #endif

    func testOutputHasANumberFromTheAskingUntilOneNewerThanTheHistoryWentOut() {
        var numbering = BackendTerminalNumbering()
        func out(_ text: String, _ sequence: UInt64, id: String = "s") -> UInt64? {
            guard case .data(_, let sent) = numbering.out(.data(id: id, text: text), sequence: sequence) else { return nil }
            let found = BackendTerminalNumbering.read(sent)
            XCTAssertEqual(found?.text ?? sent, text)
            return found?.sequence
        }
        XCTAssertNil(out("a", 1))
        numbering.begin("s")
        XCTAssertEqual(out("b", 2), 2)
        XCTAssertNil(out("other", 3, id: "t"))
        numbering.begin("s") // a second reading, over after the first
        numbering.end("s", through: 5)
        XCTAssertEqual(out("c", 6), 6, "the second one is still reading")
        numbering.end("s", through: 8)
        XCTAssertEqual(out("d", 8), 8, "in the history, and still on its way when it was read")
        XCTAssertEqual(out("\u{1b}[31me", 9), 9)
        XCTAssertNil(out("f", 10))
        numbering.begin("s"); numbering.end("s", through: nil)
        XCTAssertNil(out("g", 11), "a reading that failed leaves nothing behind")
        numbering.begin("s"); _ = numbering.out(.removed(id: "s", reason: .stopped), sequence: 12)
        XCTAssertNil(out("h", 13))
    }

    /// The number is an argument of the app's own event, never a part of the text.
    func testTheAppGetsTheTextAndItsNumberApart() async throws {
        var numbering = BackendTerminalNumbering(); numbering.begin("s")
        let numbered = numbering.out(.data(id: "s", text: "hello"), sequence: 41)
        guard case .data(_, let text) = BackendTerminalNumbering.plain(numbered) else { return XCTFail("no output") }
        XCTAssertEqual(text, "hello", "what everyone else reads")
        let registry = NativeChannelRegistry(), events = BackendCompositionEvents(registry: registry)
        let heard = Heard()
        let listening = try await registry.subscribe("session:data", ownerID: BackendCompositionRoot.appOwnerID) { await heard.add($0.arguments) }
        events.submit(.process(numbered)); events.submit(.process(.data(id: "s", text: "plain")))
        await events.stop()
        var values = await heard.values
        for _ in 0..<200 {
            if values.count >= 2 { break }
            try await Task.sleep(for: .milliseconds(5)); values = await heard.values
        }
        XCTAssertEqual(values, [[.string("s"), .string("hello"), .number(41)], [.string("s"), .string("plain")]])
        listening.cancel()
    }
    private actor Heard {
        private(set) var values: [[NativeRPCValue]] = []
        func add(_ value: [NativeRPCValue]) { values.append(value) }
    }
}
