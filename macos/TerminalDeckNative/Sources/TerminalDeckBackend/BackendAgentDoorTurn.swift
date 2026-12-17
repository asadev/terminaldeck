import Foundation
import TerminalDeckNativeCore

/// The ticket marker is added by the actual send path, outside the caller's text and its length limit.
public struct BackendAgentDoorTurn: Codable, Equatable, Sendable {
    @TaskLocal static var sendingTicket: String?

    public enum State: String, Codable, Sendable { case unconfirmed, working, blocked, finished, ended }
    public let state: State
    public let reply: String?
    public let startedAt: Double?
    public let stuckNote: String?
    public var isSettled: Bool { state == .finished || state == .ended }

    public init(_ state: State, reply: String? = nil, startedAt: Double? = nil, stuckNote: String? = nil) {
        self.state = state
        self.reply = reply
        self.startedAt = startedAt
        self.stuckNote = stuckNote
    }

    private static func marker(_ id: String) -> String { "[Lead request \(id)] " }
    static func mark(_ text: String) -> String { sendingTicket.map { marker($0) + text } ?? text }

    private static func matches(_ text: String, ticket: String) -> Bool {
        let prompt: Substring
        if text.hasPrefix("From "), let attribution = text.range(of: " (your connected agent): ") {
            prompt = text[attribution.upperBound...]
        } else {
            prompt = text[...]
        }
        let expected = marker(ticket)
        return prompt.hasPrefix(expected) && !prompt.dropFirst(expected.count).contains("[Lead request t-")
    }

    /// The user message is the anchor. The following user message closes the window even if
    /// the lead has already started or finished another turn before this reader runs.
    static func transcript(_ messages: [NativeRPCValue], ticket: BackendAgentDoorTickets.Ticket,
                           status: NativeRPCValue, completedAt: Double?, exited: Bool, now: Double = 0) -> Self {
        func user(_ row: NativeRPCValue) -> Bool { ["user", "you"].contains(row["role"].string ?? "") }
        guard let index = messages.firstIndex(where: { user($0) && matches($0["text"].string ?? "", ticket: ticket.id) }) else {
            return .init(.unconfirmed)
        }
        let since = messages[index]["at"].number ?? 0
        let after = messages.suffix(from: index + 1)
        let window = after.prefix(while: { !user($0) })
        let reply = lastReply(window.filter { $0["role"].string == "agent" }.map { $0["text"].string })
        if window.count < after.count { return .init(.finished, reply: reply, startedAt: since) }
        let statusAt = status["at"].number ?? 0
        let statusName = status["status"].string
        // Provider completion and the next recorded prompt are transcript boundaries. A PTY status
        // can lead the final flush, so give status-only completions a window and leave empty reads open.
        if since > 0, let completedAt, completedAt >= since {
            return .init(.finished, reply: reply, startedAt: since)
        }
        let quiet = ["completed", "waiting", "idle"].contains(statusName ?? "")
        let grace = BackendDeckCoreEventsDetector.answerLagMilliseconds * Double(BackendDeckCoreEventsDetector.answerLagRetries)
        if since > 0, statusAt >= since, quiet, reply != nil, now - statusAt >= grace {
            return .init(.finished, reply: reply, startedAt: since)
        }
        if exited { return .init(reply == nil ? .ended : .finished, reply: reply, startedAt: since) }
        if since > 0, statusAt >= since, statusName == "input" { return .init(.blocked, startedAt: since) }
        return .init(.working, startedAt: since)
    }

    public static func chat(_ snapshot: NativeRPCValue, ticket: BackendAgentDoorTickets.Ticket, includeProgress: Bool = false) -> Self {
        let events = snapshot["events"].elements ?? []
        guard let opener = events.first(where: { $0["kind"].string == "user" && matches($0["value"]["text"].string ?? "", ticket: ticket.id) }),
              let id = opener["turnId"].string, !id.isEmpty else { return .init(.unconfirmed) }
        let own = events.filter { $0["turnId"].string == id }
        let reply = lastReply(own.filter { $0["kind"].string == "message" }.map { $0["value"]["text"].string })
        if own.contains(where: { $0["kind"].string == "completed" }) { return .init(.finished, reply: reply) }
        if own.contains(where: { ["interrupted", "error"].contains($0["kind"].string ?? "") }) { return .init(.ended) }
        guard events.last(where: { $0["kind"].string == "user" })?["turnId"].string == id else { return .init(.unconfirmed) }
        if snapshot["pending"].elements?.isEmpty == false { return .init(.blocked) }
        guard includeProgress, BackendHootChatStore.foreground(in: snapshot) else { return .init(.working) }
        var calls: [BackendCostToolCall] = []
        var seen: Set<String> = []
        var failures: [String: Bool] = [:]
        let writes = ["apply_patch": "Edit", "write_file": "Write", "replace": "Edit", "file_change": "Edit"]
        for event in own {
            guard let id = event["messageId"].string, !id.isEmpty else { continue }
            let kind = event["kind"].string, value = event["value"]
            if kind == HootChatKind.toolCall.rawValue, let name = value["name"].string, seen.insert(id).inserted {
                calls.append(.init(id: id, name: writes[name] ?? name, at: event["at"].number ?? 0, failed: nil))
            } else if kind == HootChatKind.toolResult.rawValue {
                failures[id] = value["isError"].bool
            }
        }
        for index in calls.indices { calls[index].failed = failures[calls[index].id] }
        var trail = BackendCostTranscript(path: "", sessionID: ticket.sessionID, cwd: "")
        trail.toolTrail = calls
        return .init(.working, stuckNote: stuckNote(trail))
    }

    private static func stuckNote(_ trail: BackendCostTranscript) -> String? {
        let progress = BackendDeckCoreProgress.assess(trail)
        return progress["verdict"].string == "looping" ? BackendDeckCoreProgress.sentence(progress) : nil
    }

    private static func lastReply(_ texts: [String?]) -> String? {
        texts.reversed().compactMap { $0.map(BackendDeckCoreCatalogueRules.trim) }.first { !$0.isEmpty }
    }

    public static func read(ticket: BackendAgentDoorTickets.Ticket, session: NativeRPCValue,
                            surface: BackendDeckCoreLiveSurface, includeProgress: Bool = false) async throws -> Self {
        let status = surface.sessionStatus(ticket.sessionID)
        let readAt = Date().timeIntervalSince1970 * 1_000
        let window = 2 * 1024 * 1024
        let record = await surface.agentRecord(session: session, windowBytes: window)
        let messages: [NativeRPCValue]
        var claudePath: String?
        if let record {
            messages = record.messages
        } else {
            let match = try await surface.transcriptFor(session: session)
            guard let path = match["path"].string else { return .init(.unconfirmed) }
            claudePath = path
            let size = try await surface.transcriptBytes(path: path)
            messages = try await surface.readTranscriptFrom(path: path, fromByte: max(0, size - Double(window)))
        }
        // A status that moved during the read may belong to a prompt after this transcript snapshot.
        let stableStatus = status == surface.sessionStatus(ticket.sessionID) ? status : .null
        let turn = transcript(messages, ticket: ticket, status: stableStatus,
                              completedAt: record?.completedAt, exited: !session["exitCode"].isNullish, now: readAt)
        guard includeProgress, turn.state == .working, stableStatus["status"].string == "working",
              let since = turn.startedAt, since > 0 else { return turn }
        var trail = record?.toolTrail(windowBytes: window)
        if let claudePath { trail = try await surface.readToolTrail(path: claudePath, windowBytes: window).transcript }
        guard stableStatus == surface.sessionStatus(ticket.sessionID), var trail else { return turn }
        trail.toolTrail = trail.toolTrail.filter { $0.at >= since && $0.at <= readAt }
        trail.compactions = trail.compactions.filter { ($0["at"].number ?? 0) >= since && ($0["at"].number ?? 0) <= readAt }
        return .init(.working, startedAt: since, stuckNote: stuckNote(trail))
    }
}
