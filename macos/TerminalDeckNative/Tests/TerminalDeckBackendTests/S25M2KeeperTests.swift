import Darwin
import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec, lane m2: the session keeper and the app's bridge to it.
final class S25M2KeeperTests: XCTestCase, @unchecked Sendable {
    private func scratch() throws -> URL {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true).resolvingSymlinksInPath().appendingPathComponent("tdh-m2-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    // b2b25ac4e440: Stop Everything waits for many chats that end one after another.
    func testStopEverythingWaitsForManyChats() {
        XCTAssertEqual(BackendHOSTClient.replyDeadlineMilliseconds(.init(secret: "s", operation: .stopAll)), 90_000)
        XCTAssertEqual(BackendHOSTClient.replyDeadlineMilliseconds(.init(secret: "s", operation: .list)), 10_000)
    }

    // 67cb4d681479: an account answer that the keeper may take 15 to 20 seconds for is waited for.
    func testAccountAnswersAreWaitedForAsLongAsTheKeeperMayTake() throws {
        func deadline(_ channel: String) throws -> Int {
            var request = BackendHOSTProtocol.Request(secret: "s", operation: .resource)
            request.resourceMethod = "account.facade"
            request.resourcePayload = try NativeRPCValue.object([.init("channel", .string(channel))]).encodedJSON()
            return BackendHOSTClient.replyDeadlineMilliseconds(request)
        }
        for channel in ["host.usage.probe", "profiles:signout", "profiles:status", "profiles:signin", "profiles:signin-state"] {
            XCTAssertGreaterThanOrEqual(try deadline(channel), 30_000, channel)
        }
        XCTAssertEqual(try deadline("host.profiles.list"), 10_000)
    }

    private func launch(_ directory: URL, chat: Bool = false) throws -> BackendHOSTProtocol.Launch {
        var input = BackendCreateSessionInput(cwd: directory.path, provider: chat ? "claude" : "shell"); if chat { input.chat = true }
        let spec = BackendSpawnSpec(provider: chat ? "claude" : "shell", command: "/bin/sh", args: ["-i"], path: "/usr/bin:/bin", env: [:])
        return try .init(id: UUID().uuidString.lowercased(), input: input, spawn: spec, inheritedEnvironment: ["HOME": directory.path])
    }

    // e72a687caaf7: a chat that fails to start does not switch the keeper's leave-when-idle timer off for good.
    func testAFailedChatStartLeavesTheIdleTimerSet() throws {
        let root = try scratch(), paths = try BackendHOSTPaths(dataDirectory: root)
        _ = try paths.secret(create: true)
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
        let server = try BackendHOSTServer(paths: paths, hostVersion: "fixture", manager: manager, launch: { $0.metadata }, snapshot: { _ in nil }, onIdle: {},
            resource: { _, _ in throw BackendHOSTFailure.unavailable }, chatUpdates: { AsyncStream { $0.finish() } })
        defer { server.stopListening() }
        XCTAssertTrue(server.leavesWhenIdle)
        XCTAssertThrowsError(try BackendHOSTClient(paths: paths).create(launch(root, chat: true)))
        XCTAssertTrue(server.leavesWhenIdle)
    }

    // 40cda86495e4: the app asks for the sessions' facts alone; their saved output is not sent to be thrown away. A
    // client that does not ask (an older app) still gets everything.
    func testTheAppIsSentSessionFactsWithoutTheSavedOutput() throws {
        let root = try scratch(), paths = try BackendHOSTPaths(dataDirectory: root)
        _ = try paths.secret(create: true)
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }), value = try launch(root)
        try manager.registerChat(value.metadata, controls: .init(send: { _ in }, stop: {}, text: { "" }, pid: { nil }))
        let server = try BackendHOSTServer(paths: paths, hostVersion: "fixture", manager: manager, launch: { $0.metadata }, snapshot: { id in
            id == value.id ? BackendHOSTProtocol.Snapshot(sequence: 3, session: value.metadata, pid: 7, replay: "long output", screen: "screen", scrollbackText: "long output", status: .working) : nil
        }, onIdle: {})
        defer { server.stopListening() }
        for factsOnly in [true, false] {
            let client = try BackendHOSTClient(paths: paths), seen = S25M2Box<[BackendHOSTProtocol.Snapshot]>([]), ready = expectation(description: "ready")
            try client.attach(factsOnly: factsOnly, onSnapshot: { row in seen.update { $0.append(row) } }, onEvent: { _ in }, onReady: { ready.fulfill() }, onDisconnect: {})
            wait(for: [ready], timeout: 5)
            _ = try client.rename(value.id, title: "Renamed")
            client.detach()
            XCTAssertGreaterThanOrEqual(seen.value.count, 2)
            for row in seen.value {
                XCTAssertEqual(row.session.id, value.id); XCTAssertEqual(row.sequence, 3); XCTAssertEqual(row.pid, 7); XCTAssertEqual(row.status, .working)
                XCTAssertEqual(row.replay, factsOnly ? "" : "long output"); XCTAssertEqual(row.scrollbackText, factsOnly ? nil : "long output")
            }
        }
    }

    /// A host (9000) with one session root (4001) in a pretended kernel.
    private func recorded(_ kernel: S25M2Kernel) throws -> (BackendHOSTOrphanInventory, String) {
        kernel.put(9_000, parent: 1, group: 9_000, started: 100); kernel.put(4_001, parent: 9_000, group: 4_001, started: 101)
        let inventory = try BackendHOSTOrphanInventory(directory: scratch().appendingPathComponent("journal"), hostPID: 9_000, kernel: kernel.kernel)
        let session = UUID().uuidString.lowercased()
        try inventory.record(sessionID: session, hostPID: 9_000, pid: 4_001)
        return (inventory, session)
    }

    // 16accea0d38b: a storm of process events looks at the session's tree a few times, not once per event; what
    // started during the storm is still recorded.
    func testAStormOfProcessEventsIsLookedAtAFewTimes() async throws {
        let kernel = S25M2Kernel()
        let (inventory, session) = try recorded(kernel)
        let before = kernel.looks
        for _ in 0..<2_000 { kernel.fire(4_001) }
        kernel.put(5_001, parent: 4_001, group: 5_001, started: 102); kernel.fire(4_001)
        for _ in 0..<300 {
            if try inventory.list().first?.record.processes.count == 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(try inventory.list().first?.record.processes.map(\.pid), [4_001, 5_001])
        // Two seconds' budget at most, plus the held looks; each look asks for the children of one or two processes.
        XCTAssertLessThan(kernel.looks - before, 200)
        XCTAssertNil(inventory.observationProblem(sessionID: session))
    }

    // a3620d6a3f3b: "Switch now" picked just as the AI goes idle, while an earlier pick waits for the next message.
    func testSwitchNowWhileAWaitingSwitchIsDueIsAppliedAndNeverStuck() async throws {
        let root = try scratch(), store = root.appendingPathComponent("owned-store")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let meta = BackendSessionMeta(id: UUID().uuidString, input: .init(cwd: root.path, provider: "claude"),
            spawn: .init(provider: "claude", command: "/bin/false", args: [], path: "/usr/bin:/bin", profile: .init(id: "previous", name: "Previous")))
        let id = meta.id, serving = S25M2Box("previous"), changes = S25M2Box<[String]>([]), hold = S25M2Box(false)
        let asked = BackendDeckCoreTestPortSecuritySignal()
        let retarget: @Sendable (String) -> Bool = { account in serving.update { $0 = account }; changes.update { $0.append(account) }; return true }
        let owner = BackendHOSTDeferredSwitch(operations: .init(dataRoot: root, sessions: { [meta] }, pid: { _ in 4_321 },
            profile: { account in
                asked.signal()
                while hold.value { try await Task.sleep(nanoseconds: 1_000_000) }
                return .init(id: account, name: account, provider: "claude", configDir: store.path, system: false, color: "", createdAt: 0, lastUsedAt: nil)
            },
            seat: { _ in .init(sessionID: id, launchAccountID: "previous", servingAccountID: serving.value, storeDirectory: store.path, processPID: 4_321) },
            sequence: { 10 },
            dependencies: {
                .init(seat: { _ in .init(launchAccountID: "previous", launchDirectory: store.path, storeDirectory: store.path) }, source: { _ in .vault },
                    adopting: { _, _ in false }, held: { _ in true }, keep: { _, _, _ in true }, keychain: nil, user: "scratch",
                    retarget: { _, account in retarget(account) }, launchDir: { $0.storeDirectory })
            }, retarget: { _, account in retarget(account) }, setAccount: { _, _, _ in meta }, markUsed: { _, _ in },
            observeLookup: { _ in nil }, removeLookup: { _ in }, observeProcess: { _ in nil }), changed: { _ in })
        let first = try await owner.request(sessionID: id, targetID: "waiting", status: .working, deferUntilIdle: true)
        XCTAssertEqual(first.phase, .queued)
        hold.update { $0 = true }
        let now = Task { try await owner.request(sessionID: id, targetID: "now", status: .working, deferUntilIdle: false) }
        await asked.wait(2)
        await owner.noteStatus(sessionID: id, status: .idle)
        hold.update { $0 = false }
        let answer = try await now.value
        XCTAssertEqual(answer.targetID, "now"); XCTAssertEqual(answer.phase, .awaitingReread)
        XCTAssertEqual(changes.value, ["now"])
        // Not stuck: the next pick is taken.
        let next = try await owner.request(sessionID: id, targetID: "next", status: .idle, deferUntilIdle: false)
        XCTAssertEqual(next.phase, .awaitingReread)

        // A pick that is refused does not lose the idle moment of the one that still waits.
        try await owner.cancel(sessionID: id)
        _ = try await owner.request(sessionID: id, targetID: "waiting", status: .working, deferUntilIdle: true)
        let seen = asked.value()
        hold.update { $0 = true }
        let refused = Task { try await owner.request(sessionID: id, targetID: "previous", status: .working, deferUntilIdle: false) }
        await asked.wait(seen + 1)
        await owner.noteStatus(sessionID: id, status: .idle)
        hold.update { $0 = false }
        do { _ = try await refused.value; XCTFail("already that account") } catch {}
        for _ in 0..<500 where changes.value.last != "waiting" { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(changes.value.last, "waiting")
    }

    // 580bb075c65d: an app that attaches is told the state of every chat, however many there are; when it reads slowly
    // only an update with a newer one of the same chat behind it is left out.
    func testAnAttachingAppIsToldAboutEveryChat() async throws {
        let feed = BackendHOSTChatFeed(), ended = S25M2Box(0)
        for index in 0..<300 { feed.offer("chat-\(index)", .number(Double(index))) }
        for index in 0..<100 { feed.offer("chat-0", .number(Double(1_000 + index))) }
        let reading = Task { () -> [Double] in
            var seen: [Double] = []
            for await value in feed.stream(onEnd: { ended.update { $0 += 1 } }) { seen.append(value.number ?? -1); if value.number == 2_000 { break } }
            return seen
        }
        for _ in 0..<200 where ended.value == 0 {
            feed.offer("last", .number(2_000)); try await Task.sleep(nanoseconds: 5_000_000)
        }
        let seen = await reading.value
        XCTAssertEqual(seen.filter { (1..<300).contains($0) }, (1..<300).map(Double.init), "every chat, in order")
        XCTAssertTrue(seen.contains(1_099), "the newest state of the busy chat"); XCTAssertFalse(seen.contains(0))
        XCTAssertEqual(ended.value, 1, "letting the stream go ends it once")
        // A cancelled reader that is waiting for the next update ends too.
        let other = BackendHOSTChatFeed(), waiting = Task { () -> Int in
            var count = 0
            for await _ in other.stream(onEnd: { ended.update { $0 += 1 } }) { count += 1 }
            return count
        }
        other.offer("one", .number(1)); try await Task.sleep(nanoseconds: 50_000_000)
        waiting.cancel()
        let count = await waiting.value; XCTAssertLessThanOrEqual(count, 1)
    }

    // a1ff4ec35b63: a send reads its own saved message, not every message of the day again and again.
    func testASendDoesNotReadEveryMessageOfTheDayAgain() throws {
        let directory = try scratch().appendingPathComponent("requests"), queue = BackendChatDeliveryQueue(directory: directory)
        func message(_ index: Int, text: String = "hello") -> NativeRPCValue {
            .object([.init("id", .string("chat-\(index % 4)")), .init("clientMessageId", .string("message-\(index)")), .init("text", .string(text))])
        }
        for index in 0..<100 { XCTAssertFalse(try queue.begin(message(index))); try queue.finish(message(index)) }
        let before = BackendChatDeliveryQueue.filesParsed
        XCTAssertFalse(try queue.begin(message(100))); try queue.finish(message(100))
        XCTAssertLessThan(BackendChatDeliveryQueue.filesParsed - before, 10)
        // The rules are as before: a finished send is not sent twice, one id is one message, a changed file is read again.
        let reopened = BackendChatDeliveryQueue(directory: directory)
        XCTAssertTrue(try reopened.begin(message(7)))
        XCTAssertThrowsError(try reopened.begin(message(7, text: "other")))
        XCTAssertFalse(try reopened.begin(message(101)))
        XCTAssertThrowsError(try queue.begin(message(101)), "not confirmed yet")
        try queue.forgetConversation("chat-1")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.count, 76)
        XCTAssertThrowsError(try queue.begin(message(1)), "its text is gone, its id is not free again")
        let damaged = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "json" })
        try Data("{".utf8).write(to: damaged, options: .atomic)
        XCTAssertThrowsError(try queue.begin(message(200)))
    }

    // 78496e72e3cc: what a person left running on purpose in his own terminal (nohup) is not killed when the keeper goes
    // idle; an AI's and a task's leftovers still are.
    func testOnlyAPersonsOwnTerminalLeavesItsJobsRunning() throws {
        var own = try launch(scratch()); own.ownerIndependent = true
        XCTAssertTrue(BackendHOSTRuntime.leavesJobsRunning(own))
        var user = own; user.input.origin = .user; XCTAssertTrue(BackendHOSTRuntime.leavesJobsRunning(user))
        var app = own; app.input.origin = .app; XCTAssertFalse(BackendHOSTRuntime.leavesJobsRunning(app))
        var task = own; task.input.taskID = "task"; XCTAssertFalse(BackendHOSTRuntime.leavesJobsRunning(task))
        var managed = own; managed.ownerIndependent = false; XCTAssertFalse(BackendHOSTRuntime.leavesJobsRunning(managed))
        var agent = try launch(scratch(), chat: true); agent.ownerIndependent = true; XCTAssertFalse(BackendHOSTRuntime.leavesJobsRunning(agent))
        // Letting go signals nothing and leaves no record for the next keeper to clean up.
        let kernel = S25M2Kernel()
        let (inventory, session) = try recorded(kernel)
        kernel.put(5_001, parent: 4_001, group: 5_001, started: 102); try inventory.observeDescendants(sessionID: session)
        kernel.remove(4_001); kernel.put(5_001, parent: 1, group: 5_001, started: 102)
        XCTAssertEqual(try inventory.abandon(sessionID: session), [5_001])
        XCTAssertTrue(kernel.signalled.isEmpty); XCTAssertTrue(try inventory.list().isEmpty)
    }
}

private final class S25M2Kernel: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int32: BackendHOSTOrphanIdentity] = [:], watches: [Int32: @Sendable () -> Void] = [:]
    private var asked = 0, sent: [Int32] = []
    var looks: Int { lock.withLock { asked } }
    var signalled: [Int32] { lock.withLock { sent } }
    func fire(_ pid: Int32) { lock.withLock { watches[pid] }?() }
    func put(_ pid: Int32, parent: Int32, group: Int32, started: UInt64) {
        var words = [UInt32](repeating: 0, count: 8); words[1] = geteuid(); words[5] = UInt32(pid); words[7] = UInt32(started)
        lock.withLock { values[pid] = .init(pid: pid, parentPID: parent, groupID: group, uid: geteuid(), startedSeconds: started, startedMicroseconds: 42, auditWords: words) }
    }
    func remove(_ pid: Int32) { lock.withLock { values[pid] = nil } }
    var kernel: BackendHOSTOrphanKernel {
        .init(inspect: { [self] pid in lock.withLock { values[pid] } },
              children: { [self] parent in lock.withLock { asked += 1; return values.values.filter { $0.parentPID == parent }.map(\.pid) } },
              signal: { [self] identity, signal in
                  lock.withLock {
                      guard var actual = values[identity.pid] else { return false }
                      sent.append(actual.pid); actual.stopped = signal == SIGSTOP
                      values[actual.pid] = signal == SIGKILL ? nil : actual
                      return true
                  }
              }, sleep: {}, watch: { [self] pid, changed in
                  lock.withLock { watches[pid] = changed }
                  return BackendHOSTOrphanWatch { [self] in lock.withLock { watches[pid] = nil } }
              }, ownPID: 9_000)
    }
}

private final class S25M2Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var held: T
    init(_ value: T) { held = value }
    var value: T { lock.withLock { held } }
    func update(_ change: (inout T) -> Void) { lock.withLock { change(&held) } }
}
