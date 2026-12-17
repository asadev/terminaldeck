import Foundation
import TerminalDeckNativeCore

/// Reserve before typing. A crash between the PTY write and its receipt is ambiguous, so the same
/// request returns its reserved ticket, never types again. The reservation ledger is not evicted.
public actor BackendAgentDoorTickets {
    public struct Ticket: Sendable, Equatable {
        public var id: String, owner: String, requestID: String, projectName: String, leadName: String, sessionID: String
        public var sentAt: Double
        public var delivery: String
        public let hasTurnMarker: Bool
        public init(id: String, owner: String, requestID: String, projectName: String, leadName: String, sessionID: String,
                    sentAt: Double, delivery: String = "unknown", hasTurnMarker: Bool = false) {
            self.id = id; self.owner = owner; self.requestID = requestID; self.projectName = projectName
            self.leadName = leadName; self.sessionID = sessionID; self.sentAt = sentAt; self.delivery = delivery; self.hasTurnMarker = hasTurnMarker
        }
        var wire: NativeRPCValue {
            BackendDeckCoreEventsSupport.object([("id", .string(id)), ("owner", .string(owner)), ("requestId", .string(requestID)),
                ("project", .string(projectName)), ("lead", .string(leadName)), ("sessionId", .string(sessionID)),
                ("sentAt", .number(sentAt)), ("delivery", .string(delivery)), ("hasTurnMarker", .bool(hasTurnMarker))])
        }
        init?(_ raw: NativeRPCValue) {
            guard let id = raw["id"].string, let owner = raw["owner"].string, let request = raw["requestId"].string,
                  let session = raw["sessionId"].string, let at = raw["sentAt"].number, at.isFinite else { return nil }
            self.init(id: id, owner: owner, requestID: request, projectName: raw["project"].string ?? "",
                leadName: raw["lead"].string ?? "", sessionID: session, sentAt: at, delivery: raw["delivery"].string ?? "unknown",
                hasTurnMarker: raw["hasTurnMarker"].bool == true)
        }
    }
    public static let fileName = "lead-asks.json"
    private let directory: URL?
    private let report: @Sendable (String) -> Void
    private var database: BackendAgentDoorLedger?
    private struct Request: Hashable { let owner: String; let id: String }
    private var sending: [Request: Task<(Ticket, Bool), Error>] = [:]

    public init(directory: URL?, report: @escaping @Sendable (String) -> Void = { _ in }) {
        self.directory = directory
        self.report = report
    }

    private func ledger() throws -> BackendAgentDoorLedger {
        if let database { return database }
        do {
            let opened = try BackendAgentDoorLedger(directory: directory)
            database = opened
            return opened
        } catch { throw unavailable() }
    }

    public func ticket(owner: String, id: String) throws -> Ticket? {
        try ledger().ticket(owner: owner, id: id)
    }

    func newestConfirmed(owner: String, sessions: [String]) throws -> [Ticket] {
        let db = try ledger()
        return try sessions.compactMap { try db.newestConfirmed(owner: owner, session: $0) }
    }

    func settled(_ id: String) throws -> BackendAgentDoorTurn? {
        try ledger().settled(id)
    }

    func settle(_ turn: BackendAgentDoorTurn, ticket: Ticket) throws -> BackendAgentDoorTurn {
        try ledger().settle(turn, id: ticket.id)
    }

    func didNotify(_ id: String, kind: String) throws -> Bool { try ledger().didNotify(id, kind: kind) }
    func noteNotification(_ id: String, kind: String) throws { try ledger().noteNotification(id, kind: kind) }

    public func ask(owner: String, requestID: String, prepare: @escaping @Sendable () async throws -> Ticket,
                    send: @escaping @Sendable (Ticket) async throws -> Double) async throws -> (Ticket, reused: Bool) {
        let slot = Request(owner: owner, id: requestID)
        // Joining before checking the ledger also shares the receipt of an in-flight send.
        if let task = sending[slot] { return (try await task.value.0, true) }
        if let found = try ledger().request(owner: owner, id: requestID) { return (found, true) }
        let task = Task { try await self.deliver(prepare: prepare, send: send) }
        sending[slot] = task
        defer { sending[slot] = nil }
        return try await task.value
    }

    private func deliver(prepare: @Sendable () async throws -> Ticket,
                         send: @Sendable (Ticket) async throws -> Double) async throws -> (Ticket, Bool) {
        var ticket = try await prepare()
        try Task.checkCancellation()
        // The unique insert must commit before a single byte can reach the session.
        let reservation = try ledger().reserve(ticket)
        guard reservation.id == ticket.id else { return (reservation, true) }
        do {
            ticket.sentAt = try await send(ticket)
            ticket.delivery = "sent"
            try ledger().receipt(ticket)
        } catch {
            // A partial write, timeout, or lost receipt still consumes this request ID.
            report("[agent-door] delivery unconfirmed; the request remains reserved")
            return (reservation, false)
        }
        return (ticket, false)
    }
    private func unavailable() -> NativeRPCError {
        .init(code: "unavailable", message: "The lead ticket ledger could not be read. Nothing was sent.")
    }
}

/// Only app-stamped messages are appended; readers never acknowledge or mutate them. Retention
/// compacts the journal at 1,000 rows to its newest 500, bounding both disk use and read memory.
public actor BackendAgentDoorInbox {
    public static let fileName = "inbox.jsonl"
    public static let keep = 500
    private let file: URL?
    private var messages: [NativeRPCValue] = []
    private var last = 0
    private var lines = 0
    private var loaded = false
    public init(directory: URL?) { file = directory?.appendingPathComponent(Self.fileName) }
    private func load() throws {
        guard !loaded else { return }
        if let file, FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            // A torn last append is not a committed message. Preserve all complete lines and repair
            // that tail before another append; a malformed complete line is an error, never data loss.
            let complete = data.lastIndex(of: 10).map { Data(data.prefix(through: $0)) } ?? Data()
            var decoded: [NativeRPCValue] = []
            var previous = 0
            for line in complete.split(separator: 10) {
                let row = try NativeRPCValue.parseJSON(Data(line))
                guard let number = row["cursor"].number, number.isFinite, number.rounded() == number,
                      number > Double(previous), number < 1e12, row["text"].string != nil else {
                    throw NativeRPCError(code: "unavailable", message: "The agent inbox could not be read.")
                }
                previous = Int(number); decoded.append(row)
            }
            if complete.count != data.count { try replace(complete, at: file) }
            lines = decoded.count; last = previous; messages = Array(decoded.suffix(Self.keep))
        }
        loaded = true
    }
    public func post(project: String?, from: String, text: String, at: Double, projectID: String? = nil, recipientKeyID: String? = nil) throws -> NativeRPCValue {
        try load()
        let message = BackendDeckCoreEventsSupport.object([("cursor", .number(Double(last + 1))),
            ("at", .string(BackendDeckCoreEventsSupport.iso(at))), ("project", BackendDeckCoreEventsSupport.nullable(project)),
            ("from", .string(from)), ("text", .string(text)), ("projectID", BackendDeckCoreEventsSupport.nullable(projectID)),
            ("recipientKeyID", BackendDeckCoreEventsSupport.nullable(recipientKeyID))])
        let next = Array((messages + [message]).suffix(Self.keep))
        if let file {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let row = try message.encodedJSON() + Data([10])
            if !FileManager.default.fileExists(atPath: file.path) || lines >= Self.keep * 2 {
                var bytes = Data()
                for item in next { bytes.append(try item.encodedJSON()); bytes.append(10) }
                try replace(bytes, at: file)
                lines = next.count - 1
            } else {
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                let end = try handle.seekToEnd()
                do { try handle.write(contentsOf: row); try handle.synchronize() }
                catch { try? handle.truncate(atOffset: end); throw error }
            }
        }
        last += 1; lines += 1; messages = next
        return message
    }
    public func read(after cursor: Int, limit: Int, visible: @Sendable (NativeRPCValue) -> Bool = { _ in true },
                     sanitize: @Sendable (NativeRPCValue) -> NativeRPCValue = { $0 }) throws -> NativeRPCValue {
        try load()
        let cursor = max(0, cursor), limit = min(50, max(1, limit))
        let newer = messages.filter { Int($0["cursor"].number ?? 0) > cursor && visible($0) }.map(sanitize)
        var page: [NativeRPCValue] = [], bytes = 0
        for message in newer {
            let size = message.compact.utf8.count
            if page.count >= limit || (!page.isEmpty && bytes + size > BackendAgentDoorTools.inboxPageCharacters) { break }
            page.append(message); bytes += size
        }
        let next = Int(page.last?["cursor"].number ?? Double(cursor))
        let oldest = Int(messages.first?["cursor"].number ?? 0)
        return BackendDeckCoreEventsSupport.object([("messages", .array(page)), ("nextCursor", .number(Double(next))),
            ("more", .bool(page.count < newer.count)), ("missedOlder", .bool(cursor > 0 && oldest > cursor + 1))])
    }
    private func replace(_ bytes: Data, at file: URL) throws {
        // A same-directory private temporary keeps message text private even before the rename.
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".inbox-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw NativeRPCError(code: "unavailable", message: "The agent inbox could not be saved.")
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        do { try handle.write(contentsOf: bytes); try handle.synchronize(); try handle.close() }
        catch { try? handle.close(); throw error }
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
        } else { try FileManager.default.moveItem(at: temporary, to: file) }
    }
}
