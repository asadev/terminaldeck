import Foundation
import SQLite3
import TerminalDeckNativeCore

/// The file adapters' own small state database (one per inventory row, inside the signed-in identity's Cloud folder).
/// It never opens memory.db or any owner's database. Used only from inside its adapter actor.
final class BackendCloudBrainFilesDatabase {
    private var handle: OpaquePointer?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var depth = 0
    /// s31: this open file has the delete rule's two tables (`CloudDeleteState` asked for them before every read).
    var hasDeleteRuleTables = false
    var insideTransaction: Bool { depth > 0 }
    /// 13 Dec: kept only to name a damaged file in the log (`CloudStateDamaged`).
    private let path: String

    /// `engineTables: false` for a small database of its own that is not a file engine's (the versions table).
    init(path: String, engineTables: Bool = true) throws {
        self.path = path
        try open(create: true)
        guard engineTables else { return }
        try exec("""
        CREATE TABLE IF NOT EXISTS control(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS files(source_id TEXT NOT NULL, path TEXT NOT NULL, hash TEXT NOT NULL, bytes INTEGER NOT NULL, mtime REAL NOT NULL,
            store_id TEXT NOT NULL, key TEXT NOT NULL, version TEXT NOT NULL, parents TEXT NOT NULL, created_at INTEGER NOT NULL, raw_hash TEXT NOT NULL,
            raw_bytes INTEGER NOT NULL, origin_device TEXT NOT NULL, imported INTEGER NOT NULL DEFAULT 0, archived INTEGER NOT NULL DEFAULT 0,
            pending INTEGER NOT NULL DEFAULT 0, project_id TEXT, root_id TEXT, PRIMARY KEY(source_id, path));
        CREATE TABLE IF NOT EXISTS journal(seq INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, source_id TEXT NOT NULL, path TEXT NOT NULL,
            store_id TEXT NOT NULL, key TEXT NOT NULL, version TEXT NOT NULL, parents TEXT NOT NULL, created_at INTEGER NOT NULL,
            raw_hash TEXT NOT NULL, raw_bytes INTEGER NOT NULL, project_id TEXT, root_id TEXT);
        CREATE TABLE IF NOT EXISTS parts(op_id TEXT PRIMARY KEY, op_hash TEXT NOT NULL, operation BLOB NOT NULL, kind TEXT NOT NULL,
            store_id TEXT NOT NULL, key TEXT NOT NULL, version TEXT NOT NULL, part INTEGER NOT NULL, total INTEGER NOT NULL, bytes INTEGER NOT NULL,
            resource_hash TEXT NOT NULL, parents TEXT NOT NULL, origin_device TEXT NOT NULL, created_at INTEGER NOT NULL,
            project_id TEXT, root_id TEXT, body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS resources(store_id TEXT NOT NULL, key TEXT NOT NULL, version TEXT NOT NULL, kind TEXT NOT NULL,
            source_id TEXT NOT NULL, relative TEXT NOT NULL, raw_hash TEXT NOT NULL, raw_bytes INTEGER NOT NULL, parents TEXT NOT NULL,
            origin_device TEXT NOT NULL, created_at INTEGER NOT NULL, project_id TEXT, root_id TEXT, status TEXT NOT NULL,
            destination TEXT, local_hash TEXT, reason TEXT, PRIMARY KEY(store_id, key, version));
        CREATE TABLE IF NOT EXISTS receipts(id TEXT PRIMARY KEY, body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS receipt_resources(preparation TEXT NOT NULL, store_id TEXT NOT NULL, key TEXT NOT NULL, version TEXT NOT NULL,
            PRIMARY KEY(preparation, store_id, key, version));
        CREATE TABLE IF NOT EXISTS cursors(scope TEXT PRIMARY KEY, value TEXT NOT NULL);
        -- Arrival reads and releases one resource's parts. Without this index every pack walks all
        -- earlier part bodies (43,205 on the migration Mac), mostly waiting for disk reads.
        CREATE INDEX IF NOT EXISTS parts_resource_version ON parts(store_id,key,version,part);
        CREATE INDEX IF NOT EXISTS resources_path_version ON resources(source_id,relative,version,created_at);
        CREATE INDEX IF NOT EXISTS journal_path_version ON journal(source_id,path,version,created_at);
        CREATE INDEX IF NOT EXISTS resources_waiting ON resources(status) WHERE status='waiting';
        """)
    }
    private func open(create: Bool) throws {
        var live: OpaquePointer?
        let status = sqlite3_open_v2(path, &live, SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0) | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let live else {
            if let live { sqlite3_close(live) }
            throw Self.failure(status, path: path)
        }
        // The former one goes first: it may still hold the file's lock from what it could not finish.
        if let handle { sqlite3_close_v2(handle) }
        handle = live
        sqlite3_busy_timeout(live, 5_000)
        let settings = sqlite3_exec(live, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;", nil, nil, nil)
        guard settings == SQLITE_OK else { throw Self.failure(settings, path: path) }
    }
    deinit { close() }
    func close() { if let handle { sqlite3_close(handle) }; handle = nil; lost = nil }

    /// 31 Dec: macOS's SQLite gives up an open file for good when a backup program puts a second name on it ("vnode linked
    /// while in use"); everything after that failed until the app was started again, with the data whole on the disk. After
    /// a failure of the file itself the next use, outside a transaction, opens it anew (then at most every 5 s).
    private var lost: Int32?
    private var openedAgain: UInt64 = 0
    private func checked(_ status: Int32) -> any Error {
        if [SQLITE_IOERR, SQLITE_CANTOPEN].contains(status & 0xff), handle != nil { lost = status }
        return Self.failure(status, path: path)
    }
    private func openAgainIfLost() {
        guard depth == 0, let lost, handle != nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        guard openedAgain == 0 || now &- openedAgain > 5_000_000_000 else { return }
        openedAgain = now
        do {
            try open(create: false)
            self.lost = nil
            CloudSyncDiagnostics.shared.info("cloud files: the record file \(((path as NSString).deletingLastPathComponent as NSString).lastPathComponent)/\((path as NSString).lastPathComponent) was closed by the system (code \(lost)) and is open again")
        } catch { return }   // tried again after 5 s; until then each failure is told as before
    }

    func exec(_ sql: String) throws {
        openAgainIfLost()
        guard let handle else { throw CloudFailure.unavailable }
        let status = sqlite3_exec(handle, sql, nil, nil, nil)
        guard status == SQLITE_OK else { throw checked(status) }
    }
    /// 13 Dec (MacBook): a damaged file ("malformed", "not a database") is named, so its owner can set it aside and the
    /// log says what happened; every other failure stays `unavailable` as before.
    static func failure(_ status: Int32, path: String) -> any Error {
        let primary = status & 0xff
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB ? CloudStateDamaged(path: path, code: primary) : CloudFailure.unavailable
    }
    private func prepare(_ sql: String, _ args: [DeckMemorySQL]) throws -> OpaquePointer {
        openAgainIfLost()
        guard let handle else { throw CloudFailure.unavailable }
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard prepared == SQLITE_OK, let statement else {
            if let statement { sqlite3_finalize(statement) }
            throw checked(prepared)
        }
        for (offset, value) in args.enumerated() {
            let index = Int32(offset + 1), status: Int32
            switch value {
            case .null: status = sqlite3_bind_null(statement, index)
            case .int(let number): status = sqlite3_bind_int64(statement, index, number)
            case .real(let number): status = sqlite3_bind_double(statement, index, number)
            case .text(let text):
                guard text.utf8.count <= Int32.max else { sqlite3_finalize(statement); throw CloudFailure.invalidRequest }
                status = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.transient)
            case .blob(let data):
                guard data.count <= Int32.max else { sqlite3_finalize(statement); throw CloudFailure.invalidRequest }
                // A nil base address would bind SQL NULL; an empty file part is an empty BLOB.
                if data.isEmpty { status = sqlite3_bind_zeroblob(statement, index, 0) }
                else { status = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), Self.transient) } }
            }
            guard status == SQLITE_OK else { sqlite3_finalize(statement); throw CloudFailure.unavailable }
        }
        return statement
    }
    /// Tests: each statement that runs outside a transaction (its own disk-synced commit).
    var onOwnCommitForTests: ((String) -> Void)?
    @discardableResult func run(_ sql: String, _ args: [DeckMemorySQL] = []) throws -> Int64 {
        if depth == 0 { onOwnCommitForTests?(sql) }
        return try counted { try ownRun(sql, args) }
    }
    private func ownRun(_ sql: String, _ args: [DeckMemorySQL]) throws -> Int64 {
        let statement = try prepare(sql, args); defer { sqlite3_finalize(statement) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW { status = sqlite3_step(statement) }
        guard status == SQLITE_DONE else { throw checked(status) }
        return sqlite3_last_insert_rowid(handle)
    }
    func rows(_ sql: String, _ args: [DeckMemorySQL] = []) throws -> [DeckMemoryRow] {
        let statement = try prepare(sql, args); defer { sqlite3_finalize(statement) }
        var out: [DeckMemoryRow] = []
        let columns = sqlite3_column_count(statement)
        while true {
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { break }
            guard status == SQLITE_ROW else { throw checked(status) }
            var values: [DeckMemorySQL] = []
            values.reserveCapacity(Int(columns))
            for column in 0..<columns {
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: values.append(.int(sqlite3_column_int64(statement, column)))
                case SQLITE_FLOAT: values.append(.real(sqlite3_column_double(statement, column)))
                case SQLITE_TEXT:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if count == 0 { values.append(.text("")) }
                    else {
                        guard let pointer = sqlite3_column_text(statement, column) else { throw CloudFailure.unavailable }
                        values.append(.text(String(decoding: UnsafeBufferPointer(start: pointer, count: count), as: UTF8.self)))
                    }
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    values.append(.blob(sqlite3_column_blob(statement, column).map { Data(bytes: $0, count: count) } ?? Data()))
                default: values.append(.null)
                }
            }
            out.append(DeckMemoryRow(values: values))
        }
        return out
    }
    func first(_ sql: String, _ args: [DeckMemorySQL] = []) throws -> DeckMemoryRow? { try rows(sql, args).first }
    /// All or nothing. Nested calls join the outer one.
    /// Tests: how many disk-confirmed saves changed something. nil = not counted.
    var savesForTests: Int?
    private func counted<T>(_ body: () throws -> T) throws -> T {
        guard savesForTests != nil, depth == 0, let handle else { return try body() }
        let before = sqlite3_total_changes(handle), value = try body()
        if let now = self.handle, sqlite3_total_changes(now) != before { savesForTests! += 1 }
        return value
    }
    func transaction<T>(_ body: () throws -> T) throws -> T {
        if depth > 0 { return try body() }
        return try counted { try ownTransaction(body) }
    }
    private func ownTransaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE"); depth += 1
        // 31 Dec: a COMMIT that failed counted the depth down twice; from then on every nested write was refused until the
        // next start of the app.
        defer { depth -= 1 }
        do { let value = try body(); try exec("COMMIT"); return value }
        catch { try? exec("ROLLBACK"); throw error }
    }
}
