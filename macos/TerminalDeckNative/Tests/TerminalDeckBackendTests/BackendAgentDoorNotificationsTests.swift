import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BackendAgentDoorNotificationsTests: XCTestCase, @unchecked Sendable {
    private typealias S = AgentDoorTestSupport
    func testStuckNewsUsesExistingQueueAndIsScopedAndDeduplicated() async throws {
        let tickets = BackendAgentDoorTickets(directory: nil), calls = AgentDoorTestCalls()
        _ = try await tickets.ask(owner: "key:test-agent", requestID: "request-one", prepare: { S.ticket() }, send: { $0.sentAt })
        // The queue and the call must share a clock, or retention discards the fixture event.
        let clock = BackendDeckCoreEventsTestClock()
        clock.advance(10_000 - clock.now())
        let hub = BackendDeckCoreEventsHub(settings: { _ in S.object([("mode", .string("wait"))]) }, permitsLead: { $0 == "test-agent" }, clock: clock)
        let watcher = BackendAgentDoorNotifications(tickets: tickets, sessions: { ["lead-session"] }, inspect: { ask, _, context in
            await calls.append(ask.sessionID, .null, context.caller.keyID)
            return .init(.working, stuckNote: "The lead is repeating the same tool.")
        }, publish: { key, event, turn in await hub.enqueue(keyId: key, event: event, turn: turn) })
        let ordinary = S.context(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "test-agent", askFirst: false))
        try await watcher.refresh(ordinary)
        let hidden = await hub.list(keyId: "test-agent")
        XCTAssertTrue(hidden.isEmpty)
        try await watcher.refresh(S.context())
        try await watcher.refresh(S.context())
        try await watcher.refresh(S.context(.init(kind: .key, tiers: [.read], keyID: "other-agent")))
        let events = await hub.list(keyId: "test-agent"), other = await hub.list(keyId: "other-agent")
        XCTAssertEqual(events.count, 1); XCTAssertTrue(other.isEmpty)
        XCTAssertEqual(events.first?["type"], .string("stuck"))
        XCTAssertEqual(events.first?["project"], .string("Moss Lab")); XCTAssertEqual(events.first?["ticket"], .string("t-test"))
        XCTAssertEqual(BackendDeckCoreEvents.eventNames["stuck"], "session.stuck")
        await hub.stop()
    }
    func testHealthyOrUnreadableLeadDoesNotInventStuckNews() async throws {
        let tickets = BackendAgentDoorTickets(directory: nil), calls = AgentDoorTestCalls()
        _ = try await tickets.ask(owner: "key:test-agent", requestID: "request-one", prepare: { S.ticket() }, send: { $0.sentAt })
        let healthy = BackendAgentDoorNotifications(tickets: tickets, sessions: { ["lead-session"] }, inspect: { _, _, _ in .init(.working) },
            publish: { key, event, _ in await calls.append(key, event); return true })
        try await healthy.refresh(S.context())
        let denied = BackendAgentDoorNotifications(tickets: tickets, sessions: { ["lead-session"] }, inspect: { _, _, _ in throw NativeRPCError(code: "access-denied", message: "Grant changed") },
            publish: { key, event, _ in await calls.append(key, event); return true })
        try await denied.refresh(S.context())
        let count = await calls.values.count; XCTAssertEqual(count, 0)
    }
    func testFinishedAndUnconfirmedTicketsNeverBorrowAnUnrelatedLoopOrAnswer() async throws {
        let tickets = BackendAgentDoorTickets(directory: nil), calls = AgentDoorTestCalls()
        let finished = S.ticket()
        let unknown = BackendAgentDoorTickets.Ticket(id: "unknown", owner: finished.owner, requestID: "unknown",
            projectName: "Moss Lab", leadName: "Lead", sessionID: "other", sentAt: 10_100, hasTurnMarker: true)
        _ = try await tickets.ask(owner: finished.owner, requestID: finished.requestID, prepare: { finished }, send: { $0.sentAt })
        _ = try await tickets.ask(owner: unknown.owner, requestID: unknown.requestID, prepare: { unknown }, send: { _ in
            throw NativeRPCError(code: "disconnected", message: "No receipt")
        })
        let record: [NativeRPCValue] = [
            S.object([("role", .string("you")), ("text", .string("[Lead request t-test] First?")), ("at", .number(10_000))]),
            S.object([("role", .string("agent")), ("text", .string("First answer")), ("at", .number(10_001))]),
            S.object([("role", .string("you")), ("text", .string("Unrelated job")), ("at", .number(10_002))]),
            S.object([("role", .string("agent")), ("text", .string("Unrelated answer")), ("at", .number(10_004))]),
        ]
        let watcher = BackendAgentDoorNotifications(tickets: tickets, sessions: { ["lead-session", "other"] },
            inspect: { ask, saved, _ in
                XCTAssertEqual(ask.id, finished.id)
                return saved ?? BackendAgentDoorTurn.transcript(record, ticket: ask, status: .null, completedAt: nil, exited: false)
            }, observe: { _ in XCTFail("An unknown delivery must never be observed"); return .init(.unconfirmed) },
            publish: { key, event, _ in await calls.append(key, event); return true })
        let unknownFinished = try await watcher.finish(key: "test-agent", id: unknown.id, sessionID: unknown.sessionID, at: 10_100)
        XCTAssertFalse(unknownFinished)
        try await watcher.refresh(S.context())
        try await watcher.refresh(S.context())
        let events = await calls.values.map(\.1)
        XCTAssertEqual(events.map { $0["type"].string }, ["finished"])
        XCTAssertEqual(events.first?["ticket"].string, finished.id)
        XCTAssertEqual(events.first?["answer"]["text"].string, "First answer")
    }

    func testChatStuckProgressUsesOnlyDistinctCallsFromTheMatchedActiveTurn() {
        func user(_ id: String, _ text: String) -> NativeRPCValue {
            S.object([("kind", .string("user")), ("turnId", .string(id)), ("value", S.object([("text", .string(text))]))])
        }
        func tool(_ id: String, _ sequence: Int) -> NativeRPCValue {
            S.object([("kind", .string("toolCall")), ("turnId", .string(id)), ("messageId", .string("call-\(sequence)")),
                ("value", S.object([("name", .string("Read"))]))])
        }
        let old = [user("old", "Unrelated ask")] + (0..<20).map { tool("old", $0) }
        let current = user("ours", "[Lead request t-test] The actual ask")
        let repeatedUpdate = Array(repeating: tool("ours", 0), count: 20)
        let snapshot = S.object([("busy", .bool(true)), ("events", .array(old + [current] + repeatedUpdate))])
        XCTAssertNil(BackendAgentDoorTurn.chat(snapshot, ticket: S.ticket(), includeProgress: true).stuckNote)

        let ownLoop = snapshot.setting("events", .array(old + [current] + (0..<20).map { tool("ours", $0) }))
        XCTAssertNotNil(BackendAgentDoorTurn.chat(ownLoop, ticket: S.ticket(), includeProgress: true).stuckNote)
    }

    func testCancelledScanResumesAfterTheSlowSessionOnTheNextPoll() async throws {
        let tickets = BackendAgentDoorTickets(directory: nil), calls = AgentDoorTestCalls()
        let barrier = AgentDoorTestBarrier()
        for id in ["a-slow", "z-older"] {
            let ask = BackendAgentDoorTickets.Ticket(id: id, owner: "key:test-agent", requestID: id,
                projectName: "Moss Lab", leadName: "Lead", sessionID: id, sentAt: 10_000, hasTurnMarker: true)
            _ = try await tickets.ask(owner: ask.owner, requestID: ask.requestID, prepare: { ask }, send: { $0.sentAt })
        }
        let watcher = BackendAgentDoorNotifications(tickets: tickets, sessions: { ["a-slow", "z-older"] }, inspect: { ask, _, _ in
            await calls.append(ask.sessionID, .null)
            if ask.sessionID == "a-slow", await calls.values.count == 1 { await barrier.hold() }
            return .init(.working, stuckNote: "Still repeating the same tool.")
        }, inspectionSeconds: 30, publish: { _, event, _ in
            await calls.append(event["ticket"].string ?? "", event); return true
        })
        let first = Task { try await watcher.refresh(S.context()) }
        await barrier.waitForEntry()
        first.cancel()
        _ = await first.result
        await barrier.release()

        try await watcher.refresh(S.context())
        let seen = await calls.values
        XCTAssertEqual(seen.map(\.0), ["a-slow", "z-older", "z-older", "a-slow", "a-slow"])
        XCTAssertEqual(seen[2].1["type"], .string("stuck"))
    }

    func testDeadlineReturnsEvenWhenReaderIgnoresCancellation() async throws {
        let barrier = AgentDoorTestBarrier()
        let result = Task {
            try await BackendAgentDoorDeadline.run(seconds: 0.01, parent: .init()) { _ in
                await barrier.hold(); return "late"
            }
        }
        await barrier.waitForEntry()
        do { _ = try await result.value; XCTFail("Deadline must win") }
        catch let error as BackendDeckCoreSecurityRefusal { XCTAssertEqual(error.reason, .timeout) }
        await barrier.release()
    }
    func testStuckCatalogueAndDurableQueueSupport() async throws {
        let catalogue = BackendDeckCoreEvents.catalogue()
        XCTAssertTrue(catalogue.contains { $0["name"].string == "session.stuck" })
        let directory = try S.directory(self)
        let settings: BackendDeckCoreEventsHub.Settings = { _ in S.object([("mode", .string("wait"))]) }
        let hub = BackendDeckCoreEventsHub(directory: directory, settings: settings, permitsLead: { $0 == "test-agent" })
        _ = await hub.enqueue(keyId: "test-agent", event: S.object([("id", .string("stuck-one")), ("type", .string("stuck")),
            ("sessionId", .string("lead-session")), ("sessionName", .string("Marble")), ("at", .number(Date().timeIntervalSince1970 * 1_000))]))
        await hub.stop()
        let restarted = BackendDeckCoreEventsHub(directory: directory, settings: settings, permitsLead: { $0 == "test-agent" })
        await restarted.load()
        let events = await restarted.list(keyId: "test-agent")
        XCTAssertEqual(events.first?["type"], .string("stuck"))
        await restarted.stop()
    }
}
