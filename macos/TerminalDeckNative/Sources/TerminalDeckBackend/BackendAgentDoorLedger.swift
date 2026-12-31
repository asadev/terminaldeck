import Darwin
import Foundation
import SQLite3
import TerminalDeckNativeCore

/// One connection owned by the ticket actor. A ticket and its retry identity share a durable row.
final class BackendAgentDoorLedger {
    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static var unavailable: NativeRPCError {
        .init(code: "unavailable", message: "The lead ticket ledger is unavailable.")
    }

    init(directory: URL?) throws {
        let path: String
        if let directory {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            // SQLite checks every directory component. Foundation preserves the system's /var alias.
            // Resolve the parent with Darwin, leaving the database leaf subject to NOFOLLOW.
            guard let canonicalDirectory = realpath(directory.path, nil) else { throw Self.unavailable }
            defer { free(canonicalDirectory) }
            path = String(cString: canonicalDirectory) + "/lead-asks.sqlite"
            // Opening and closing an existing database through a separate descriptor can drop
            // SQLite's process-wide file locks, so only open a descriptor when creating it.
            let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            if descriptor >= 0 {
                Darwin.close(descriptor)
            } else {
                guard errno == EEXIST else { throw Self.unavailable }
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_mode & 0o077 == 0 || fchmodat(AT_FDCWD, path, mode_t(0o600), AT_SYMLINK_NOFOLLOW) == 0
                else { throw Self.unavailable }
            }
        } else {
            path = ":memory:"
        }
        var opened: OpaquePointer?
        guard sqlite3_open_v2(ArrivalNativeSystemPath.database(path), &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let opened else {
            if let opened { sqlite3_close(opened) }
            throw Self.unavailable
        }
        db = opened
        sqlite3_busy_timeout(db, 1_000)
        // Default rollback journaling and FULL sync keep a reservation durable before typing.
        try execute("""
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS tickets (
                id BLOB PRIMARY KEY, owner BLOB NOT NULL, request BLOB NOT NULL, session BLOB NOT NULL,
                at REAL NOT NULL, confirmed INTEGER NOT NULL, wire BLOB NOT NULL, UNIQUE (owner, request)
            );
            CREATE INDEX IF NOT EXISTS tickets_active ON tickets (owner, session, at DESC) WHERE confirmed = 1;
            CREATE TABLE IF NOT EXISTS lead_answers (id BLOB PRIMARY KEY, answer BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS lead_notices (id BLOB NOT NULL, kind BLOB NOT NULL, PRIMARY KEY (id, kind));
            CREATE TABLE IF NOT EXISTS migrations (name TEXT PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS ticket_request_keys (
                owner BLOB NOT NULL, request BLOB NOT NULL, id BLOB NOT NULL, PRIMARY KEY (owner, request)
            );
            """)
        try migrate(directory?.appendingPathComponent(BackendAgentDoorTickets.fileName))
    }

    deinit { sqlite3_close(db) }

    private func migrate(_ file: URL?) throws {
        try execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK") } }
        if let file, try row("SELECT CAST(name AS BLOB) FROM migrations WHERE name = 'legacy-json'") == nil {
            let legacy: Data?
            do { legacy = try Data(contentsOf: file, options: .mappedIfSafe) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { legacy = nil }
            if let legacy {
                // Migration reads this file once, including ledgers already past the RPC JSON size limit.
                let raw = try NativeRPCValue.parseJSON(legacy, maximumBytes: legacy.count)
                guard raw["v"].number == 1, let rows = raw["tickets"].elements else { throw Self.unavailable }
                for row in rows {
                    guard let ticket = BackendAgentDoorTickets.Ticket(row) else { throw Self.unavailable }
                    try insert(ticket, request: bytes(ticket.requestID))
                }
            }
            try execute("INSERT INTO migrations VALUES ('legacy-json')")
        }
        if try row("SELECT CAST(name AS BLOB) FROM migrations WHERE name = 'canonical-request-keys'") == nil {
            // The oldest reservation wins retry lookup. Tickets issued by older builds keep their own ids and wire values.
            var rowID: Double = 0
            while let data = try row("SELECT CAST(rowid AS BLOB) FROM tickets WHERE rowid > ? ORDER BY rowid LIMIT 1", [], [rowID]),
                  let next = Double(String(decoding: data, as: UTF8.self)) {
                guard let ticket = try lookup("SELECT wire FROM tickets WHERE rowid = ?", [], [next]) else { throw Self.unavailable }
                try index(ticket)
                rowID = next
            }
            try execute("INSERT INTO migrations VALUES ('canonical-request-keys')")
        }
        try execute("COMMIT")
        committed = true
    }

    func ticket(owner: String, id: String) throws -> BackendAgentDoorTickets.Ticket? {
        try lookup("SELECT wire FROM tickets WHERE id = ? AND owner = ?", [bytes(id), bytes(owner)])
    }

    func request(owner: String, id: String) throws -> BackendAgentDoorTickets.Ticket? {
        try lookup("SELECT t.wire FROM ticket_request_keys k JOIN tickets t ON t.id=k.id WHERE k.owner = ? AND k.request = ?",
                   [bytes(owner), requestKey(id)])
    }

    func newestConfirmed(owner: String, session: String) throws -> BackendAgentDoorTickets.Ticket? {
        try lookup("SELECT wire FROM tickets WHERE owner = ? AND session = ? AND confirmed = 1 ORDER BY at DESC, rowid DESC LIMIT 1",
                   [bytes(owner), bytes(session)])
    }

    private func lookup(_ sql: String, _ args: [Data], _ numbers: [Double] = []) throws -> BackendAgentDoorTickets.Ticket? {
        guard let data = try row(sql, args, numbers) else { return nil }
        guard let ticket = try BackendAgentDoorTickets.Ticket(NativeRPCValue.parseJSON(data)) else { throw Self.unavailable }
        return ticket
    }

    func reserve(_ ticket: BackendAgentDoorTickets.Ticket) throws -> BackendAgentDoorTickets.Ticket {
        try execute("BEGIN IMMEDIATE")
        var committed = false
        defer { if !committed { try? execute("ROLLBACK") } }
        let saved: BackendAgentDoorTickets.Ticket
        if let existing = try request(owner: ticket.owner, id: ticket.requestID) { saved = existing }
        else {
            try insert(ticket, request: requestKey(ticket.requestID))
            try index(ticket)
            guard let indexed = try request(owner: ticket.owner, id: ticket.requestID) else { throw Self.unavailable }
            saved = indexed
        }
        try execute("COMMIT")
        committed = true
        return saved
    }

    private func index(_ ticket: BackendAgentDoorTickets.Ticket) throws {
        _ = try row("INSERT OR IGNORE INTO ticket_request_keys(owner, request, id) VALUES (?, ?, ?)",
                    [bytes(ticket.owner), requestKey(ticket.requestID), bytes(ticket.id)])
    }

    private func insert(_ ticket: BackendAgentDoorTickets.Ticket, request: Data) throws {
        let sql = """
            INSERT INTO tickets (id, owner, request, session, at, confirmed, wire)
            VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (owner, request) DO NOTHING
            """
        let args = [bytes(ticket.id), bytes(ticket.owner), request, bytes(ticket.sessionID)]
        _ = try row(sql, args, [ticket.sentAt, ticket.delivery == "sent" ? 1 : 0], trailer: ticket.wire.encodedJSON())
    }

    private func requestKey(_ id: String) -> Data { bytes(id.precomposedStringWithCanonicalMapping) }

    func receipt(_ ticket: BackendAgentDoorTickets.Ticket) throws {
        _ = try row("UPDATE tickets SET confirmed = 1, at = ?2, wire = ?3 WHERE id = ?1",
            [bytes(ticket.id)], [ticket.sentAt], trailer: ticket.wire.encodedJSON())
    }

    func settled(_ id: String) throws -> BackendAgentDoorTurn? {
        try row("SELECT answer FROM lead_answers WHERE id = ?", [bytes(id)]).map {
            try JSONDecoder().decode(BackendAgentDoorTurn.self, from: $0)
        }
    }

    func settle(_ turn: BackendAgentDoorTurn, id: String) throws -> BackendAgentDoorTurn {
        // The first completed snapshot supplies every page, even across restarts and concurrent reads.
        _ = try row("INSERT INTO lead_answers VALUES (?, ?) ON CONFLICT (id) DO NOTHING",
                    [bytes(id), try JSONEncoder().encode(turn)])
        guard let saved = try settled(id) else { throw Self.unavailable }
        return saved
    }

    func didNotify(_ id: String, kind: String) throws -> Bool {
        try row("SELECT id FROM lead_notices WHERE id = ? AND kind = ?", [bytes(id), bytes(kind)]) != nil
    }

    func noteNotification(_ id: String, kind: String) throws {
        _ = try row("INSERT OR IGNORE INTO lead_notices VALUES (?, ?)", [bytes(id), bytes(kind)])
    }

    private func bytes(_ string: String) -> Data { Data(string.utf8) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.unavailable }
    }

    /// Bind ids as counted bytes so opaque request ids also round-trip embedded NULs.
    private func row(_ sql: String, _ blobs: [Data] = [], _ numbers: [Double] = [], trailer: Data? = nil) throws -> Data? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Self.unavailable }
        defer { sqlite3_finalize(statement) }
        func bind(_ data: Data, _ index: Int) throws {
            let slot = Int32(index)
            let status = data.isEmpty ? sqlite3_bind_zeroblob(statement, slot, 0) : data.withUnsafeBytes {
                sqlite3_bind_blob(statement, slot, $0.baseAddress, Int32($0.count), Self.transient)
            }
            guard status == SQLITE_OK else { throw Self.unavailable }
        }
        for (index, data) in blobs.enumerated() { try bind(data, index + 1) }
        for (index, value) in numbers.enumerated() {
            guard sqlite3_bind_double(statement, Int32(blobs.count + index + 1), value) == SQLITE_OK else { throw Self.unavailable }
        }
        if let trailer { try bind(trailer, blobs.count + numbers.count + 1) }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            guard let data = sqlite3_column_blob(statement, 0) else { throw Self.unavailable }
            return Data(bytes: data, count: Int(sqlite3_column_bytes(statement, 0)))
        default: throw Self.unavailable
        }
    }
}
