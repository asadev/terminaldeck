import Foundation
import TerminalDeckNativeCore

/// Reuses the queue for ticket-bound completions and checks active turns for loops on demand.
public actor BackendAgentDoorNotifications {
    public typealias Inspect = @Sendable (BackendAgentDoorTickets.Ticket, BackendAgentDoorTurn?, BackendDeckCoreSecurityCallContext) async throws -> BackendAgentDoorTurn
    public typealias Observe = @Sendable (BackendAgentDoorTickets.Ticket) async throws -> BackendAgentDoorTurn
    public typealias Publish = @Sendable (String, NativeRPCValue, String) async -> Bool
    private let tickets: BackendAgentDoorTickets
    private let sessions: @Sendable () async -> [String]
    private let inspect: Inspect
    private let observe: Observe
    private let publish: Publish
    private let inspectionSeconds: Double
    private var cursors: [String: String] = [:]
    private var refreshing: Set<String> = []
    private var publishing: Set<String> = []
    public init(tickets: BackendAgentDoorTickets, sessions: @escaping @Sendable () async -> [String],
                inspect: @escaping Inspect, observe: @escaping Observe = { _ in .init(.unconfirmed) },
                inspectionSeconds: Double = 0.75, publish: @escaping Publish) {
        self.tickets = tickets
        self.sessions = sessions
        self.inspect = inspect
        self.observe = observe
        self.inspectionSeconds = inspectionSeconds
        self.publish = publish
    }

    public func refresh(_ context: BackendDeckCoreSecurityCallContext) async throws {
        guard BackendMCPTool.permitsAgentDoorBranch(context.caller), let key = context.caller.keyID, refreshing.insert(key).inserted else { return }
        defer { refreshing.remove(key) }
        let asks = try await tickets.newestConfirmed(owner: "key:" + key, sessions: await sessions())
            .filter(\.hasTurnMarker).sorted { $0.sessionID < $1.sessionID }
        guard !asks.isEmpty else { cursors[key] = nil; return }
        let index = cursors[key].flatMap { last in asks.firstIndex { $0.sessionID > last } } ?? 0
        for ask in asks[index...] + asks[..<index] {
            try Task.checkCancellation()
            guard !context.cancellation.isCancelled else { throw CancellationError() }
            // Advance before suspending so an inspection that uses the remaining budget cannot pin the next poll.
            cursors[key] = ask.sessionID
            do {
                if try await tickets.didNotify(ask.id, kind: "finished") { continue }
                let saved = try await tickets.settled(ask.id)
                let reading = try await BackendAgentDoorDeadline.run(seconds: inspectionSeconds, parent: context.cancellation) { _ in
                    try await self.inspect(ask, saved, context)
                }
                try Task.checkCancellation()
                _ = try await notify(key, ask: ask, reading: reading, at: context.now())
            } catch is CancellationError { throw CancellationError() }
            catch { continue }
        }
    }

    func matchesInput(key: String, id: String, sessionID: String) async throws -> Bool {
        guard let ask = try await tickets.ticket(owner: "key:" + key, id: id),
              ask.sessionID == sessionID, ask.hasTurnMarker else { return false }
        return try await observe(ask).state == .blocked
    }

    func sendInput(key: String, id: String, sessionID: String, event: NativeRPCValue) async -> Bool {
        guard event["sessionId"].string == sessionID, let identity = event["id"].string else { return false }
        return await publish(key, event.setting("ticket", .string(id)), identity)
    }

    func finish(key: String, id: String, sessionID: String, at: Double) async throws -> Bool {
        guard let ask = try await tickets.ticket(owner: "key:" + key, id: id),
              ask.sessionID == sessionID, ask.delivery == "sent", ask.hasTurnMarker else { return false }
        if try await tickets.didNotify(id, kind: "finished") { return true }
        let reading: BackendAgentDoorTurn
        if let saved = try await tickets.settled(id) { reading = saved }
        else { reading = try await observe(ask) }
        guard reading.state == .finished else { return false }
        return try await notify(key, ask: ask, reading: reading, at: at)
    }

    private func notify(_ key: String, ask: BackendAgentDoorTickets.Ticket, reading: BackendAgentDoorTurn, at: Double) async throws -> Bool {
        let kind: String, note: String
        let answer: NativeRPCValue
        if reading.state == .finished {
            let frozen = try await tickets.settle(reading, ticket: ask)
            guard frozen.state == .finished else { return false }
            kind = "finished"
            note = "The lead finished this request."
            answer = frozen.reply.map { BackendDeckCoreEventsSupport.cap($0, max: BackendDeckCoreEventsDetector.maximumAnswer) } ?? .null
        } else if reading.state == .working, let stuck = reading.stuckNote {
            // A concurrent answer read may have closed this ticket while the report was in progress.
            guard try await tickets.settled(ask.id) == nil else { return false }
            kind = "stuck"
            note = stuck
            answer = .null
        } else { return false }
        let identity = "lead-" + kind + ":" + key + ":" + ask.id
        guard publishing.insert(identity).inserted else { return false }
        defer { publishing.remove(identity) }
        if try await tickets.didNotify(ask.id, kind: kind) { return true }
        let event = BackendDeckCoreEventsSupport.object([("id", .string(identity)), ("type", .string(kind)),
            ("sessionId", .string(ask.sessionID)), ("sessionName", .string(ask.leadName)), ("project", .string(ask.projectName)),
            ("ticket", .string(ask.id)), ("at", .number(at)), ("answer", answer),
            ("suggestedTool", .string("lead_answer")), ("note", .string(BackendAgentDoorTools.flat(note, 240)))])
        guard await publish(key, event, identity) else { return false }
        try await tickets.noteNotification(ask.id, kind: kind)
        return true
    }
}

/// The existing notifications family calls this optional hook before a wait/list. Installed by the
/// same retained owner as the four tools, so a missing owner is inert and teardown drops its closure.
public enum BackendAgentDoorNotificationsHook {
    public typealias MarkSend = @Sendable (String, String?, String) async -> Void
    public typealias SettleSend = @Sendable (String, String, Bool) async -> Void
    private final class Slot: @unchecked Sendable {
        let lock = NSLock()
        var entry: (UUID, BackendAgentDoorNotifications, MarkSend, SettleSend)?
    }
    private static let slot = Slot()
    @discardableResult public static func install(_ owner: BackendAgentDoorNotifications, markSend: @escaping MarkSend,
                                                  settleSend: @escaping SettleSend = { _, _, _ in }) -> UUID {
        let id = UUID(); slot.lock.withLock { slot.entry = (id, owner, markSend, settleSend) }; return id
    }
    public static func remove(_ id: UUID) {
        slot.lock.withLock { if slot.entry?.0 == id { slot.entry = nil } }
    }
    static func willSend(session: String, key: String?, ticket: String) async {
        let mark = slot.lock.withLock { slot.entry?.2 }
        await mark?(session, key, ticket)
    }
    static func didSend(session: String, ticket: String, delivered: Bool) async {
        let settle = slot.lock.withLock { slot.entry?.3 }
        await settle?(session, ticket, delivered)
    }
    static func matchesInput(key: String, id: String, sessionID: String) async -> Bool {
        guard let owner = slot.lock.withLock({ slot.entry?.1 }) else { return false }
        return (try? await BackendAgentDoorDeadline.run(seconds: 1, parent: .init()) { _ in
            try await owner.matchesInput(key: key, id: id, sessionID: sessionID)
        }) == true
    }
    static func sendInput(key: String, id: String, sessionID: String, event: NativeRPCValue) async {
        guard let owner = slot.lock.withLock({ slot.entry?.1 }) else { return }
        _ = await owner.sendInput(key: key, id: id, sessionID: sessionID, event: event)
    }
    static func finish(key: String, id: String, sessionID: String, at: Double) async -> Bool {
        guard let owner = slot.lock.withLock({ slot.entry?.1 }) else { return true }
        return (try? await BackendAgentDoorDeadline.run(seconds: 1, parent: .init()) { _ in
            try await owner.finish(key: key, id: id, sessionID: sessionID, at: at)
        }) == true
    }
    public static func refresh(_ context: BackendDeckCoreSecurityCallContext) async throws {
        guard let owner = slot.lock.withLock({ slot.entry?.1 }) else { return }
        do {
            try await BackendAgentDoorDeadline.run(seconds: 3, parent: context.cancellation) { _ in
                try await owner.refresh(context)
            }
        } catch is CancellationError { throw CancellationError() }
        catch { /* An unavailable report must not suppress the queued completion/question events. */ }
    }
}
