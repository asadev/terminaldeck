import Foundation
import SQLite3
import Darwin

/// One connection, serialized transactions, FULL WAL durability. Never opens a domain's legacy store.
public final class CloudSyncStore: @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private var transactionDepth = 0
  private var db: OpaquePointer
  /// 31 Dec: the open file was given up by the system ("vnode linked while in use": a backup program put a second name on
  /// it), and every step of sync failed until the app was started again. The next use outside a transaction opens it anew,
  /// at most every 5 s. Under `lock`.
  private var lost: Int32?
  private var openedAgain: UInt64 = 0
  public let root: URL
  public let subject: CloudSubject
  private let journalFault: CloudSyncFault
  /// What the last read for the Cloud page and the phones' copy found out (`contents`, memory only).
  let contentsMemo = CloudSyncContentsMemo()
  private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  /// Device trust: how many refused packs and how many waiting devices are listed row by row; beyond that only a
  /// count and the lowest unlisted position are kept (CloudSyncTrustStore.swift). Changed only by tests.
  var refusedRowLimit = 1_000
  var heldRowLimit = 500
  /// How many pieces of its slow round one `stubSettledRecords` may take (10,000 rows, or 20 ms). Changed only by tests.
  var settledSlicesPerStep = 20
  /// The service clock's offset beside the lock: asking the time never waits for this store's work.
  let clockMemory: CloudSyncServiceClockMemory

  public init(root: URL, subject: CloudSubject, journalFault: @escaping CloudSyncFault = { _ in }) throws {
    guard root.isFileURL else { throw CloudFailure.unsafeConfiguration }
    self.root = root
    self.subject = subject
    self.journalFault = journalFault
    clockMemory = .at(root)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var opened: OpaquePointer?
    guard sqlite3_open_v2(root.appendingPathComponent("sync.sqlite").path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let opened else {
      if let opened { sqlite3_close(opened) }
      throw CloudFailure.unavailable
    }
    db = opened
    do {
      sqlite3_busy_timeout(db, 5000)
      try execute("PRAGMA journal_mode=WAL")
      try execute("PRAGMA synchronous=FULL")
      try execute("PRAGMA fullfsync=ON")
      try execute("PRAGMA checkpoint_fullfsync=ON")
      try execute("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value BLOB NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS outbox (opId TEXT PRIMARY KEY, domain TEXT NOT NULL, entityId TEXT NOT NULL, parents BLOB NOT NULL, payloadRef BLOB NOT NULL, state TEXT NOT NULL)")
      // 0.23.4 (additive): only the records still waiting to go up, by kind. Counting or measuring the queue then
      // reads the waiting rows only, never every record this Mac ever sent (the outbox keeps those as history).
      try execute("CREATE INDEX IF NOT EXISTS outbox_queued_domain ON outbox(domain) WHERE state='queued'")
      // 0.23.4 CPU (23 Nov, additive): the send loop asks, for each record it may send, whether an earlier edit of the
      // same record is parked; without this the question walked every earlier row of the outbox, once per record.
      try execute("CREATE INDEX IF NOT EXISTS outbox_parked_entity ON outbox(domain,entityId) WHERE state='parked'")
      try execute("CREATE INDEX IF NOT EXISTS outbox_left_out ON outbox(opId) WHERE state='left-out'")
      try execute("CREATE TABLE IF NOT EXISTS applied (segmentId TEXT PRIMARY KEY, seq TEXT NOT NULL UNIQUE, digest TEXT NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS checkpoint_applied (checkpointId TEXT PRIMARY KEY,seq TEXT NOT NULL,digest TEXT NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS entity_heads (domain TEXT NOT NULL, entityId TEXT NOT NULL, revision TEXT NOT NULL, PRIMARY KEY(domain,entityId,revision))")
      try execute("CREATE TABLE IF NOT EXISTS source_cursors (sourceId TEXT PRIMARY KEY, identity TEXT NOT NULL, offset TEXT, digest TEXT)")
      try execute("CREATE TABLE IF NOT EXISTS migrations (sourceId TEXT PRIMARY KEY, snapshotId TEXT NOT NULL, status TEXT NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS records (opId TEXT PRIMARY KEY, bytes BLOB NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS record_entities (opId TEXT PRIMARY KEY, domain TEXT NOT NULL, entityId TEXT NOT NULL)")
      try execute("CREATE INDEX IF NOT EXISTS record_entity_lookup ON record_entities(domain,entityId)")
      try execute("CREATE TABLE IF NOT EXISTS record_links (child TEXT NOT NULL, parent TEXT NOT NULL, PRIMARY KEY(child,parent))")
      try execute("CREATE INDEX IF NOT EXISTS record_parent_lookup ON record_links(parent)")
      try execute("CREATE TABLE IF NOT EXISTS operation_projects (opId TEXT PRIMARY KEY,projectId TEXT)")
      try execute("CREATE TABLE IF NOT EXISTS segment_bindings (segmentId TEXT PRIMARY KEY, deviceId TEXT NOT NULL, retired INTEGER NOT NULL DEFAULT 0)")
      try execute("CREATE TABLE IF NOT EXISTS segment_ops (segmentId TEXT NOT NULL, opId TEXT NOT NULL, PRIMARY KEY(segmentId,opId))")
      // 0.23.4 CPU (23 Nov, additive): "is this record already in a pack of another device?" by record, not a scan of
      // every pack's list for every record the send loop looks at.
      try execute("CREATE INDEX IF NOT EXISTS segment_ops_op ON segment_ops(opId)")
      try execute("CREATE TABLE IF NOT EXISTS verified_ops (opId TEXT PRIMARY KEY)")
      try execute("CREATE TABLE IF NOT EXISTS segments (segmentId TEXT PRIMARY KEY, bytes BLOB NOT NULL, operationIds BLOB NOT NULL, receipt BLOB)")
      // s30 (25 Dec): the packs still waiting for their receipt, in row order (0 to 3 rows of 30,000). Every step of a
      // send read the whole table for them. Made once, 0.02 s on a store of the Mac mini's size.
      try execute("CREATE INDEX IF NOT EXISTS segments_unsent ON segments(receipt) WHERE receipt IS NULL")
      // s54 (26 Dec, measured on the Mac mini): the packs that arrived in the Cloud and still hold their content (3 rows of
      // 74,286). `stripSettledSegments` asks for them after every step of a send or a fetch. Made once, 0.03 s there.
      try execute("CREATE INDEX IF NOT EXISTS segments_unstripped ON segments(segmentId) WHERE receipt IS NOT NULL AND length(bytes)>4096")
      try execute("CREATE TABLE IF NOT EXISTS prepare_journal (segmentId TEXT PRIMARY KEY, bytes BLOB NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS snapshot_records (snapshotId TEXT NOT NULL, opId TEXT NOT NULL, domain TEXT NOT NULL, bytes BLOB NOT NULL, UNIQUE(snapshotId,opId))")
      try execute("CREATE INDEX IF NOT EXISTS snapshot_domain_lookup ON snapshot_records(snapshotId,domain)")
      try execute("CREATE TABLE IF NOT EXISTS snapshot_entities (snapshotId TEXT NOT NULL, opId TEXT NOT NULL, domain TEXT NOT NULL, entityId TEXT NOT NULL, PRIMARY KEY(snapshotId,opId))")
      try execute("CREATE TABLE IF NOT EXISTS snapshot_links (snapshotId TEXT NOT NULL, child TEXT NOT NULL, parent TEXT NOT NULL, PRIMARY KEY(snapshotId,child,parent))")
      try execute("CREATE TABLE IF NOT EXISTS snapshot_sources (snapshotId TEXT NOT NULL,opId TEXT NOT NULL,sourceId TEXT NOT NULL,PRIMARY KEY(snapshotId,opId))")
      try execute("CREATE INDEX IF NOT EXISTS snapshot_source_lookup ON snapshot_sources(snapshotId,sourceId)")
      try execute("CREATE TABLE IF NOT EXISTS retained_files (blobId TEXT NOT NULL,sourceId TEXT NOT NULL,PRIMARY KEY(blobId,sourceId))")
      try execute("CREATE INDEX IF NOT EXISTS retained_file_source ON retained_files(sourceId)")
      try execute("CREATE TABLE IF NOT EXISTS snapshot_files (snapshotId TEXT NOT NULL, blobId TEXT NOT NULL, PRIMARY KEY(snapshotId,blobId))")
      try execute("CREATE TABLE IF NOT EXISTS outbox_files (opId TEXT NOT NULL, blobId TEXT NOT NULL, PRIMARY KEY(opId,blobId))")
      try execute("CREATE TABLE IF NOT EXISTS objects (blobId TEXT PRIMARY KEY, bytes BLOB NOT NULL, descriptor BLOB NOT NULL, receipt BLOB)")
      // Queued records that cannot be sent (too large, or refused for good by the service): kept, reported,
      // retried on request; they never block the records queued behind them.
      // Per-record cloud receipts (sequence and the service's commit time) for adapters' "uploaded" marks.
      // Round 6 S2: records whose content was released (skeleton only); the release pass skips them cheaply.
      try execute("CREATE TABLE IF NOT EXISTS record_stubs (opId TEXT PRIMARY KEY)")
      try execute("CREATE TABLE IF NOT EXISTS op_receipts (opId TEXT PRIMARY KEY, seq TEXT NOT NULL, committedAt INTEGER)")
      // Saved-password items of an older secrets key: never sent (no device could open them), kept and reported.
      try execute("CREATE TABLE IF NOT EXISTS retired_sends (opId TEXT PRIMARY KEY, reason TEXT NOT NULL, retiredAt INTEGER NOT NULL)")
      // Saved-password packs this Mac cannot open (an older or unknown key): the protected cursor moves on.
      // Saved-password packs sealed with a key the newer key replaced: no device can open them (round 6 S6).
      try execute("CREATE TABLE IF NOT EXISTS superseded_packs (seq TEXT PRIMARY KEY, keyEpoch INTEGER NOT NULL, recordedAt INTEGER NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS parked_packs (seq TEXT PRIMARY KEY, reason TEXT NOT NULL, attempts INTEGER NOT NULL, nextAt INTEGER NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS parked_sends (opId TEXT PRIMARY KEY, reason TEXT NOT NULL, parkedAt INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, nextAt INTEGER NOT NULL DEFAULT 0, permanent INTEGER NOT NULL DEFAULT 0)")
      // Records a domain adapter could not apply (poison records): kept, reported, retried, never skipped.
      try execute("CREATE TABLE IF NOT EXISTS parked_ops (opId TEXT PRIMARY KEY, domain TEXT NOT NULL, entityId TEXT NOT NULL, sourceId TEXT NOT NULL, projectId TEXT NOT NULL, bytes BLOB NOT NULL, origin BLOB NOT NULL, reason TEXT NOT NULL, conflict INTEGER NOT NULL, attempts INTEGER NOT NULL, nextAt INTEGER NOT NULL, parkedAt INTEGER NOT NULL)")
      // Device trust. Packs this Mac refused (their signature does not check under the stored key of the trusted
      // device they are attributed to): recorded and reported, never applied, never a stall.
      // Device trust. HELD: one row per device that has sent something and is not trusted on this Mac, with its
      // first waiting feed position per class and the counts the service reported. Apart from parked_* (opened
      // content an adapter could not apply) and from the queue: nothing of a waiting pack is stored at all.
      // Named as in the design note, because "held" already means queued sends waiting for a file here.
      try execute("CREATE TABLE IF NOT EXISTS untrusted_devices (deviceId TEXT PRIMARY KEY, firstHeldSeq BLOB NOT NULL, firstHeldSecretsSeq BLOB NOT NULL, packs INTEGER NOT NULL, operations INTEGER NOT NULL, byDomain BLOB NOT NULL, firstSeenAt INTEGER NOT NULL, releasing INTEGER NOT NULL DEFAULT 0)")
      // T3: a store made before the release mark existed gains the column (CREATE TABLE IF NOT EXISTS leaves an
      // existing table as it was, and the index below would then fail and the store would not open).
      if try !rows("PRAGMA table_info(untrusted_devices)").contains(where: { String(decoding: $0[1], as: UTF8.self) == "releasing" }) {
        try execute("ALTER TABLE untrusted_devices ADD COLUMN releasing INTEGER NOT NULL DEFAULT 0")
      }
      // Rows whose release has begun are found without reading the others (a pull's cost does not grow with them).
      try execute("CREATE INDEX IF NOT EXISTS untrusted_releasing ON untrusted_devices(releasing) WHERE releasing=1")
      // N2: trusted packs of a kind this Mac does not take now, by position (applied once that kind is taken).
      try execute("CREATE TABLE IF NOT EXISTS kind_waiting_packs (seq TEXT PRIMARY KEY, class TEXT NOT NULL, deviceId TEXT NOT NULL, domains BLOB NOT NULL, waitingSince INTEGER NOT NULL)")
      try execute("CREATE TABLE IF NOT EXISTS refused_packs (seq TEXT PRIMARY KEY, class TEXT NOT NULL, deviceId TEXT NOT NULL, reason TEXT NOT NULL, firstAt INTEGER NOT NULL, checks INTEGER NOT NULL)")
      try transaction {
        if let old: CloudSubject = try value("subject"), old != subject { throw CloudFailure.unsafeConfiguration }
        try set("subject", subject)
      }
      try? clockMemory.learn { try value("serviceClockOffset") }
      try splitCheckpointReceipts()
      try migrateGraphIndex()
      try collapseLocalOnlyHeads()
      let directory = Darwin.open(root.path, O_RDONLY)
      guard directory >= 0 else { throw CloudFailure.unavailable }
      defer { Darwin.close(directory) }
      guard Darwin.fsync(directory) == 0 else { throw CloudFailure.unavailable }
    } catch { sqlite3_close(db); throw error }
  }
  deinit { sqlite3_close(db) }

  private func openAgainIfLost() {
    guard transactionDepth == 0, let code = lost else { return }
    let now = DispatchTime.now().uptimeNanoseconds
    guard openedAgain == 0 || now &- openedAgain > 5_000_000_000 else { return }
    openedAgain = now
    var opened: OpaquePointer?
    guard sqlite3_open_v2(root.appendingPathComponent("sync.sqlite").path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let opened else {
      if let opened { sqlite3_close(opened) }
      return   // tried again after 5 s; until then each failure is told as before
    }
    // The former one goes first: it may still hold the file's lock from what it could not finish.
    sqlite3_close_v2(db)
    db = opened
    sqlite3_busy_timeout(db, 5000)
    guard ["journal_mode=WAL", "synchronous=FULL", "fullfsync=ON", "checkpoint_fullfsync=ON"].allSatisfy({
      sqlite3_exec(db, "PRAGMA " + $0, nil, nil, nil) == SQLITE_OK }) else { return }
    lost = nil
    CloudSyncDiagnostics.shared.info("cloud: the sync record file was closed by the system (code \(code)) and is open again")
  }
  private func note(_ status: Int32) {
    if [SQLITE_IOERR, SQLITE_CANTOPEN].contains(status & 0xff) { lost = status }
  }
  func transaction<T>(_ body: () throws -> T) throws -> T {
    lock.lock()
    defer { lock.unlock() }
    let depth = transactionDepth
    let savepoint = "cloud_sync_\(depth)"
    try execute(depth == 0 ? "BEGIN IMMEDIATE" : "SAVEPOINT " + savepoint)
    transactionDepth += 1
    defer { transactionDepth -= 1 }
    do {
      let result = try body()
      try execute(depth == 0 ? "COMMIT" : "RELEASE SAVEPOINT " + savepoint)
      return result
    } catch {
      measured = [:]
      if depth == 0 { try? execute("ROLLBACK") }
      else { try? execute("ROLLBACK TO SAVEPOINT " + savepoint); try? execute("RELEASE SAVEPOINT " + savepoint) }
      throw error
    }
  }

  func execute(_ sql: String, _ args: [Data] = []) throws {
    _ = try rows(sql, args)
  }
  func rows(_ sql: String, _ args: [Data] = []) throws -> [[Data]] {
    lock.lock()
    defer { lock.unlock() }
    openAgainIfLost()
    var statement: OpaquePointer?
    let prepared = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
    guard prepared == SQLITE_OK, let statement else { note(prepared); throw CloudFailure.unavailable }
    defer { sqlite3_finalize(statement) }
    for (index, data) in args.enumerated() {
      // An empty value is bound explicitly as an empty BLOB, never as NULL (a NULL pointer to sqlite3_bind_blob
      // binds NULL, and NOT NULL columns with INSERT OR IGNORE would silently drop the row).
      let result = data.isEmpty ? sqlite3_bind_zeroblob(statement, Int32(index + 1), 0)
        : data.withUnsafeBytes { sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32($0.count), transient) }
      guard result == SQLITE_OK else { throw CloudFailure.unavailable }
    }
    var result: [[Data]] = []
    while true {
      let step = sqlite3_step(statement)
      if step == SQLITE_DONE { return result }
      guard step == SQLITE_ROW else { note(step); throw CloudFailure.unavailable }
      result.append((0..<sqlite3_column_count(statement)).map { index in
        let length = Int(sqlite3_column_bytes(statement, index))
        guard length > 0, let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: length)
      })
    }
  }
  /// Metadata rows whose key starts with `prefix`, by range on the primary key (keys are stored as UTF-8 bytes).
  func prefixed(_ prefix: String) throws -> [(String, Data)] {
    var upper = Array(prefix.utf8); upper[upper.count - 1] += 1
    return try rows("SELECT key,value FROM metadata WHERE key>=? AND key<? ORDER BY key", [Data(prefix.utf8), Data(upper)]).map {
      (String(decoding: $0[0], as: UTF8.self), $0[1])
    }
  }
  func value<T: Decodable>(_ key: String) throws -> T? {
    guard let row = try rows("SELECT value FROM metadata WHERE key=?", [Data(key.utf8)]).first else { return nil }
    return try JSONDecoder().decode(T.self, from: row[0])
  }
  func set<T: Encodable>(_ key: String, _ value: T) throws {
    try execute("INSERT INTO metadata(key,value) VALUES (?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [Data(key.utf8), try CloudSyncCanonical.encode(value)])
  }
  public func saveCursor(sourceId: String, identity: String, offset: String?, digest: String?) throws {
    guard !sourceId.isEmpty, !identity.isEmpty else { throw CloudFailure.invalidRequest }
    try transaction {
      if let previous = try rows("SELECT identity FROM source_cursors WHERE sourceId=?", [Data(sourceId.utf8)]).first,
        previous[0] != Data(identity.utf8) { throw CloudFailure.versionChanged }
      try execute("INSERT INTO source_cursors(sourceId,identity,offset,digest) VALUES (?,?,?,?) ON CONFLICT(sourceId) DO UPDATE SET offset=excluded.offset,digest=excluded.digest",
        [Data(sourceId.utf8), Data(identity.utf8), Data((offset ?? "").utf8), Data((digest ?? "").utf8)])
    }
  }
  public func cursor(sourceId: String) throws -> (identity: String, offset: String, digest: String)? {
    guard let row = try rows("SELECT identity,offset,digest FROM source_cursors WHERE sourceId=?", [Data(sourceId.utf8)]).first else { return nil }
    return (String(decoding: row[0], as: UTF8.self), String(decoding: row[1], as: UTF8.self), String(decoding: row[2], as: UTF8.self))
  }
  public func operations() throws -> [CloudOperation] {
    try rows("SELECT bytes FROM records ORDER BY opId").map { try JSONDecoder().decode(CloudOperation.self, from: $0[0]) }
  }
  func checkIdentity(_ operations: [CloudOperation], snapshot: String? = nil) throws {
    try transaction {
      try CloudSyncPack.validate(operations)
      let incoming = Dictionary(operations.map { ($0.opId, $0) }, uniquingKeysWith: { first, _ in first })
      try execute("CREATE TEMP TABLE IF NOT EXISTS graph_probe (child BLOB NOT NULL,parent BLOB NOT NULL)")
      try execute("DELETE FROM graph_probe")
      if let snapshot { try execute("INSERT INTO graph_probe(child,parent) SELECT child,parent FROM snapshot_links WHERE snapshotId=?", [Data(snapshot.utf8)]) }
      for op in operations {
        // A settled record keeps only its skeleton (item B): the same record arrives with the same skeleton.
        if let old = try rows("SELECT bytes FROM records WHERE opId=?", [Data(op.opId.utf8)]).first,
          old[0] != (try CloudSyncCanonical.encode(op)), old[0] != (try CloudSyncCanonical.encode(Self.skeleton(op))) { throw CloudFailure.idReused }
        for parent in op.parents {
          if let other = incoming[parent] {
            guard other.domain == op.domain, other.entityId == op.entityId else { throw CloudFailure.invalidRequest }
          } else if let other = try rows("SELECT domain,entityId FROM record_entities WHERE opId=?", [Data(parent.utf8)]).first {
            guard other[0] == Data(op.domain.utf8), other[1] == Data(op.entityId.utf8) else { throw CloudFailure.invalidRequest }
          }
          if let snapshot, let other = try rows("SELECT domain,entityId FROM snapshot_entities WHERE snapshotId=? AND opId=?", [Data(snapshot.utf8), Data(parent.utf8)]).first {
            guard other[0] == Data(op.domain.utf8), other[1] == Data(op.entityId.utf8) else { throw CloudFailure.invalidRequest }
          }
          try execute("INSERT INTO graph_probe(child,parent) VALUES (?,?)", [Data(op.opId.utf8), Data(parent.utf8)])
        }
        for child in try rows("SELECT e.domain,e.entityId FROM record_links l JOIN record_entities e ON l.child=e.opId WHERE l.parent=?", [Data(op.opId.utf8)]) {
          guard child[0] == Data(op.domain.utf8), child[1] == Data(op.entityId.utf8) else { throw CloudFailure.invalidRequest }
        }
      }
      // Follow only this record's ancestors. Materializing the union of every saved link for
      // every operation made a catch-up pack rebuild the whole graph hundreds of times.
      try execute("CREATE INDEX IF NOT EXISTS graph_probe_child ON graph_probe(child,parent)")
      for op in operations {
        let id = Data(op.opId.utf8)
        let cycles = try rows("""
          WITH RECURSIVE ancestry(id) AS (
            SELECT parent FROM record_links WHERE child=?
            UNION SELECT parent FROM graph_probe WHERE child=?
            UNION SELECT l.parent FROM record_links l JOIN ancestry a ON l.child=a.id
            UNION SELECT p.parent FROM graph_probe p JOIN ancestry a ON p.child=a.id
          ) SELECT id FROM ancestry WHERE id=? LIMIT 1
          """, [id, id, id])
        guard cycles.isEmpty else { throw CloudFailure.invalidRequest }
      }
      try execute("DELETE FROM graph_probe")
    }
  }
  func indexOperation(_ op: CloudOperation) throws {
    try execute("INSERT OR IGNORE INTO record_entities(opId,domain,entityId) VALUES (?,?,?)", [Data(op.opId.utf8), Data(op.domain.utf8), Data(op.entityId.utf8)])
    try execute("INSERT OR IGNORE INTO operation_projects(opId,projectId) VALUES (?,?)", [Data(op.opId.utf8), Data((op.projectId ?? "").utf8)])
    for parent in op.parents { try execute("INSERT OR IGNORE INTO record_links(child,parent) VALUES (?,?)", [Data(op.opId.utf8), Data(parent.utf8)]) }
  }
  func migrateGraphIndex() throws {
    if let ready: Bool = try value("graph-index-v2"), ready { return }
    try transaction {
      var cursor: Int64 = 0
      while true {
        let page = try rows("SELECT rowid,bytes FROM records WHERE rowid>CAST(? AS INTEGER) ORDER BY rowid LIMIT 64", [Data(String(cursor).utf8)])
        if page.isEmpty { break }
        for row in page {
          try indexOperation(JSONDecoder().decode(CloudOperation.self, from: row[1]))
          guard let next = Int64(String(decoding: row[0], as: UTF8.self)) else { throw CloudFailure.invalidRequest }; cursor = next
        }
      }
      try execute("DELETE FROM entity_heads")
      try execute("INSERT INTO entity_heads(domain,entityId,revision) SELECT domain,entityId,opId FROM record_entities WHERE NOT EXISTS (SELECT 1 FROM record_links WHERE parent=record_entities.opId)")
      cursor = 0
      while true {
        let page = try rows("SELECT rowid,segmentId,operationIds FROM segments WHERE rowid>CAST(? AS INTEGER) ORDER BY rowid LIMIT 64", [Data(String(cursor).utf8)])
        if page.isEmpty { break }
        for row in page {
          for id in try JSONDecoder().decode([String].self, from: row[2]) { try execute("INSERT OR IGNORE INTO segment_ops(segmentId,opId) VALUES (?,?)", [row[1], Data(id.utf8)]) }
          guard let next = Int64(String(decoding: row[0], as: UTF8.self)) else { throw CloudFailure.invalidRequest }; cursor = next
        }
      }
      try set("graph-index-v2", true)
    }
  }
  /// MAC-NEXT-8 (real check 4): an older build re-sent 115 received revisions of each of 3 board rows under its own
  /// device id, each a separate branch: 116 open heads per row on both Macs. The board no longer travels, so its
  /// records are history only: each entity keeps ONE head, its newest record (highest rowid). Sends nothing.
  func collapseLocalOnlyHeads(entity: (domain: String, entityId: String)? = nil) throws {
    for domain in CloudBrainMemoryFormat.localOnlyDomains {
      if let entity, entity.domain != domain { continue }
      let scope = entity == nil ? "" : " AND h.entityId=?2"
      let args = [Data(domain.utf8)] + (entity.map { [Data($0.entityId.utf8)] } ?? [])
      // A head goes when another head of the same entity is newer (later rowid; equal rowids: larger id wins).
      try execute("""
        DELETE FROM entity_heads WHERE rowid IN (SELECT h.rowid FROM entity_heads h JOIN records rh ON rh.opId=h.revision WHERE h.domain=?1\(scope)
        AND EXISTS (SELECT 1 FROM entity_heads o JOIN records ro ON ro.opId=o.revision
                    WHERE o.domain=h.domain AND o.entityId=h.entityId AND o.revision<>h.revision AND (ro.rowid>rh.rowid OR (ro.rowid=rh.rowid AND o.revision>h.revision))))
        """, args)
    }
  }
  /// Heads per entity of one domain (tests and diagnostics).
  public func headCounts(domain: String) throws -> [String: Int] {
    var counts: [String: Int] = [:]
    for row in try rows("SELECT entityId,COUNT(*) FROM entity_heads WHERE domain=? GROUP BY entityId", [Data(domain.utf8)]) {
      counts[String(decoding: row[0], as: UTF8.self), default: 0] = Int(String(decoding: row[1], as: UTF8.self)) ?? 0
    }
    return counts
  }
  func remember(_ operations: [CloudOperation]) throws {
    try checkIdentity(operations)
    for op in operations {
      let bytes = try CloudSyncCanonical.encode(op)
      try execute("INSERT OR IGNORE INTO records(opId,bytes) VALUES (?,?)", [Data(op.opId.utf8), bytes])
      // Round 6 S7e: the full record arriving over its released skeleton (an adapter's setup page after an
      // account reset) puts the content back, so this Mac can build an inventory from it again.
      let stub = try CloudSyncCanonical.encode(Self.skeleton(op))
      // 0.23.4: a piece released when the Cloud acknowledged it is not filled again when the feed brings it back
      // (that would write each piece twice); nothing builds an inventory from these rows in this version.
      if stub != bytes, !Self.releasedOnAcknowledge.contains(op.domain), try !rows("SELECT opId FROM records WHERE opId=? AND bytes=?", [Data(op.opId.utf8), stub]).isEmpty {
        try execute("UPDATE records SET bytes=? WHERE opId=?", [bytes, Data(op.opId.utf8)])
        measured = [:]
        try execute("DELETE FROM record_stubs WHERE opId=?", [Data(op.opId.utf8)])
      }
      try indexOperation(op)
    }
    for op in operations {
      let args = [Data(op.domain.utf8), Data(op.entityId.utf8)]
      try execute("DELETE FROM entity_heads WHERE domain=? AND entityId=?", args)
      try execute("INSERT INTO entity_heads(domain,entityId,revision) SELECT domain,entityId,opId FROM record_entities WHERE domain=? AND entityId=? AND NOT EXISTS (SELECT 1 FROM record_links WHERE parent=record_entities.opId)", args)
      if CloudBrainMemoryFormat.localOnlyDomains.contains(op.domain) { try collapseLocalOnlyHeads(entity: (op.domain, op.entityId)) }
    }
  }
  func hasPending(projectId: String, domains: Set<String>? = nil) throws -> Bool {
    let names = domains?.sorted()
    let predicate = names.map { " AND outbox.domain IN (" + $0.map { _ in "?" }.joined(separator: ",") + ")" } ?? ""
    return try !rows("SELECT outbox.opId FROM outbox JOIN operation_projects ON outbox.opId=operation_projects.opId WHERE outbox.state='queued' AND (operation_projects.projectId IS NULL OR length(operation_projects.projectId)=0 OR operation_projects.projectId=?)" + predicate + " LIMIT 1", [Data(projectId.utf8)] + (names ?? []).map { Data($0.utf8) }).isEmpty
  }
  func queuedCount() throws -> Int { Int(String(decoding: try rows("SELECT count(*) FROM outbox WHERE state='queued'")[0][0], as: UTF8.self)) ?? 0 }
  /// How many records the Cloud confirmed. Idle load (31 Dec): the status line asks this every minute, and counting read
  /// the whole table from the disk each time (0.55 s). Rows are only ever added, so after the first count of a run only the
  /// rows behind it are counted.
  func verifiedCount() throws -> Int {
    lock.lock(); defer { lock.unlock() }
    func number(_ sql: String) throws -> Int64 { Int64(String(decoding: try rows(sql)[0][0], as: UTF8.self)) ?? 0 }
    let last = try number("SELECT coalesce(max(rowid),0) FROM verified_ops")
    let from = verifiedCounted.flatMap { $0.last <= last ? $0 : nil } ?? (last: 0, count: 0)
    let count = from.last == last ? from.count : from.count + Int(try number("SELECT count(*) FROM verified_ops WHERE rowid>" + String(from.last)))
    // Inside an unfinished change the rows may still be taken back: answered, not kept.
    if transactionDepth == 0 { verifiedCounted = (last, count) }
    return count
  }
  private var verifiedCounted: (last: Int64, count: Int)?
  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): whether any record waits to go up (one row of the waiting-rows index).
  func hasQueued() throws -> Bool { try !rows("SELECT 1 FROM outbox WHERE state='queued' LIMIT 1").isEmpty }
  /// fix12: how many records of each kind wait to go up (the waiting-rows index only; ~10 ms for 32,000 rows).
  /// `upTo` (s30): counting stops there, so the question before every pack costs the same however long the queue is.
  func queuedCounts(upTo: Int? = nil) throws -> [String: Int] {
    var counts: [String: Int] = [:]
    if let upTo {
      for domain in try queuedDomains() {
        counts[domain] = Int(String(decoding: try rows("SELECT count(*) FROM (SELECT 1 FROM outbox INDEXED BY outbox_queued_domain WHERE state='queued' AND domain=? LIMIT \(upTo))", [Data(domain.utf8)])[0][0], as: UTF8.self)) ?? 0
      }
      return counts
    }
    for row in try rows("SELECT domain,count(*) FROM outbox INDEXED BY outbox_queued_domain WHERE state='queued' GROUP BY domain") {
      counts[String(decoding: row[0], as: UTF8.self)] = Int(String(decoding: row[1], as: UTF8.self)) ?? 0
    }
    return counts
  }
  /// fix9 C79: whether any record of these kinds waits to go up, by the waiting-rows index (one index probe per kind),
  /// so the send loop skips the in-order walk of a tier that has nothing queued.
  func hasQueued(domains: Set<String>) throws -> Bool {
    guard !domains.isEmpty else { return false }
    let names = domains.sorted()
    return try !rows("SELECT 1 FROM outbox INDEXED BY outbox_queued_domain WHERE state='queued' AND domain IN (" +
      names.map { _ in "?" }.joined(separator: ",") + ") LIMIT 1", names.map { Data($0.utf8) }).isEmpty
  }
  /// fix11 C05: how many rows of these kinds wait to go up, read through the waiting-rows index. `outbox.domain` is
  /// stored as a BLOB, so the kinds are bound as Data (as `hasQueued(domains:)` does); a text compare finds nothing.
  func queuedCount(domains: Set<String>) throws -> Int {
    guard !domains.isEmpty else { return 0 }
    let names = domains.sorted()
    return Int(String(decoding: try rows("SELECT count(*) FROM outbox INDEXED BY outbox_queued_domain WHERE state='queued' AND domain IN (" +
      names.map { _ in "?" }.joined(separator: ",") + ")", names.map { Data($0.utf8) })[0][0], as: UTF8.self)) ?? 0
  }
  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): counts every row ADDED to the waiting lists (`kind_waiting_packs`,
  /// `refused_packs`) by this store since it opened. A read of those lists that found nothing to do stays true until a
  /// row is added (a row going away never gives work), so the engine reads them again only when this moved.
  var waitingListsAdded: Int { lock.lock(); defer { lock.unlock() }; return addedToWaitingLists }
  func noteAddedToWaitingLists() { lock.lock(); addedToWaitingLists &+= 1; lock.unlock() }
  private var addedToWaitingLists = 0
  /// s54 (26 Dec, measured on the Mac mini: 36 % of a core): the saved-password records that entered the send queue since
  /// it was last looked through for an older key. Which key a record is sealed with never changes, so one look per record
  /// and key is enough; every step of a send read and opened all of them (4,978 records, 57 MB). In memory only: a new
  /// launch, a new key and other kinds look through the whole queue again.
  struct EpochCheck: Sendable { let epoch: Int, domains: Set<String>; var whole = true, added: Set<String> = [] }
  private var epochCheck: EpochCheck?
  /// What is still to be looked at for `epoch`: everything (`whole`), or the records added since the last look.
  func toCheckEpoch(_ epoch: Int, domains: Set<String>) -> EpochCheck {
    lock.lock()
    defer { lock.unlock() }
    if let known = epochCheck, known.epoch == epoch, known.domains == domains { return known }
    let fresh = EpochCheck(epoch: epoch, domains: domains)
    epochCheck = fresh
    return fresh
  }
  /// `done` was looked at and what is older has left the queue. What was added meanwhile stays for the next look.
  func checkedEpoch(_ done: EpochCheck) {
    lock.lock()
    defer { lock.unlock() }
    guard epochCheck?.epoch == done.epoch, epochCheck?.domains == done.domains else { return }
    epochCheck?.whole = false
    epochCheck?.added.subtract(done.added)
  }
  /// A record enters the send queue: a new one, or one that was parked. Inside a save that is taken back it is only looked
  /// for once more and not found.
  func noteToCheckEpoch(_ opId: String, domain: String) {
    lock.lock()
    defer { lock.unlock() }
    guard epochCheck?.domains.contains(domain) == true else { return }
    epochCheck?.added.insert(opId)
  }
  /// The content of the queued records a look must open.
  func queuedToCheckEpoch(_ check: EpochCheck) throws -> [Data] {
    let names = check.domains.sorted()
    guard !names.isEmpty else { return [] }
    if check.whole {
      return try rows("SELECT r.bytes FROM outbox JOIN records r ON r.opId=outbox.opId WHERE outbox.state='queued' AND outbox.domain IN (" + names.map { _ in "?" }.joined(separator: ",") + ")",
        names.map { Data($0.utf8) }).map { $0[0] }
    }
    return try check.added.sorted().compactMap {
      try rows("SELECT r.bytes FROM outbox JOIN records r ON r.opId=outbox.opId WHERE outbox.opId=? AND outbox.state='queued'", [Data($0.utf8)]).first?[0]
    }
  }
  /// How far `emptyLeftOutRecords` looked since this store opened; nil: all of them.
  var leftOutLooked: Data? = Data()
  /// The receipts' index by position is there (`settleOwnListedPacks`).
  var receiptsIndexed = false
  /// 14 Dec (SYNC-DRAIN.md): queued records of `domain` whose record id `leftOut` names leave the send queue: state
  /// 'left-out', which nothing sends, counts as waiting or lists as a gap. Nothing is deleted (the rows stay) and no
  /// removal is made, here or in the Cloud. A record sealed into a pack that still waits for its receipt is not touched:
  /// that pack goes as sealed. Read 512 at a time by row, the record id only (not the content).
  func leaveOut(domain: String, _ leftOut: (String) -> Bool) throws -> Int {
    var after: Int64 = 0, total = 0
    while true {
      let page = try rows("""
        SELECT outbox.rowid, outbox.opId, json_extract(CAST(r.bytes AS TEXT), '$.source.recordId') FROM outbox JOIN records r ON r.opId=outbox.opId
          WHERE outbox.state='queued' AND outbox.domain=? AND outbox.rowid>CAST(? AS INTEGER)
          AND NOT EXISTS (SELECT 1 FROM segment_ops so JOIN segments s ON s.segmentId=so.segmentId WHERE so.opId=outbox.opId AND s.receipt IS NULL
            AND NOT EXISTS (SELECT 1 FROM segment_bindings b WHERE b.segmentId=s.segmentId AND b.retired=1))
          ORDER BY outbox.rowid LIMIT 512
        """, [Data(domain.utf8), Data(String(after).utf8)])
      guard let last = page.last, let next = Int64(String(decoding: last[0], as: UTF8.self)), next > after else { return total }
      after = next
      let named = page.filter { leftOut(String(decoding: $0[2], as: UTF8.self)) }.map { $0[1] }
      guard !named.isEmpty else { continue }
      try transaction {
        for id in named { try execute("UPDATE outbox SET state='left-out' WHERE opId=? AND state='queued'", [id]) }
        measured = [:]
      }
      leftOutLooked = Data()
      total += named.count
    }
  }
  /// `snapshotPage` pages never fail on unattributed protected files: they are counted and reported
  /// under `unattributedProtectedFiles`, and bootstrap uploads them before any segment can need them.
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob] = [], associations: [CloudFileAssociation] = [], snapshotPage: String? = nil) throws -> CloudLocalReceipt {
    try CloudSyncPack.validate(operations)
    return try transaction {
      try remember(operations)
      for file in files { try retainFile(CloudSyncSealedFile(file)) }
      let unattributed = try linkDependencies(operations, files: files, associations: associations, strict: snapshotPage == nil)
      if let snapshotPage, !unattributed.isEmpty {
        try set("unattributedProtectedFiles:" + snapshotPage, unattributed)
      }
      var added: [String] = []
      for op in operations {
        let verified = try !rows("SELECT opId FROM verified_ops WHERE opId=?", [Data(op.opId.utf8)]).isEmpty
        let state = verified ? "acknowledged" : "queued"
        try execute("INSERT OR IGNORE INTO outbox(opId,domain,entityId,parents,payloadRef,state) VALUES (?,?,?,?,?,CAST(? AS TEXT))",
          [Data(op.opId.utf8), Data(op.domain.utf8), Data(op.entityId.utf8), try CloudSyncCanonical.encode(op.parents), Data(), Data(state.utf8)])
        if sqlite3_changes(db) > 0, state == "queued" { added.append(op.opId); noteToCheckEpoch(op.opId, domain: op.domain) }
      }
      // Mac-next 2: setup pages discard this receipt; counting and summing the whole queue for each of thousands
      // of pages made the first saved copy quadratic.
      if snapshotPage != nil { measured = [:]; return .init(operationIds: operations.map(\.opId), queued: 0, bytes: 0, savedAt: CloudSyncBytes.now()) }
      // 0.23.4 (fault 2): the same shortcut for every handover. Summing the bytes of the WHOLE queue at each call
      // read every waiting record (7 GB on the Mac mini) for each 16 project-folder pieces: 111 % CPU and a crawl.
      // `bytes` is now what THIS call queued (nobody reads the old total); `queued` is a count over the waiting
      // rows' own index.
      var mine = files.reduce(Int64(0)) { $0 + $1.bytes }
      let new = Set(added)
      for op in operations {
        let length = Int64(String(decoding: try rows("SELECT length(bytes) FROM records WHERE opId=?", [Data(op.opId.utf8)]).first?[0] ?? Data(), as: UTF8.self)) ?? 0
        mine += length
        if new.contains(op.opId) { noteQueued(op.domain, bytes: length) }
      }
      return .init(operationIds: operations.map(\.opId), queued: try queuedCount(), bytes: mine, savedAt: CloudSyncBytes.now())
    }
  }
  /// 0.23.4 (fault 1): bytes of `domain`'s records waiting to go up (every kind when nil), counted in pages only until
  /// they pass `stopAfter`: asking costs a bounded walk of the waiting rows, however long the queue is.
  /// s31 (26 Dec, measured): the owner of a full queue asked every 10 s, for days, and each time up to 6,000 waiting
  /// records were looked up. The walk now ends with the whole number when the queue ends within `measureOn` more bytes,
  /// and that number is carried on: what is queued adds to it, what is acknowledged leaves it. Every other change of the
  /// queue, a rolled back save, `measuredRows` changes or half an hour drop it, and the next question walks again.
  static let measureOn: Int64 = 16 * 1024 * 1024
  static let measuredRows = 4_096
  static let measuredFor: TimeInterval = 1_800
  private struct Measured { var bytes: Int64; var changes = 0; let since: TimeInterval }
  private var measured: [String: Measured] = [:]
  /// The queue of every kind is walked again at the next question.
  func forgetMeasured() { lock.lock(); measured = [:]; lock.unlock() }
  func noteQueued(_ domain: String, bytes: Int64) {
    lock.lock()
    defer { lock.unlock() }
    guard var known = measured[domain] else { return }
    known.bytes += bytes; known.changes += 1
    measured[domain] = known.bytes >= 0 && known.changes < Self.measuredRows ? known : nil
  }
  func queuedBytes(domain: String?, stopAfter: Int64) throws -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    guard let domain else {
      // Kind by kind (s30): the walk of all kinds in row order passes every record already sent.
      var all: Int64 = 0
      for kind in try queuedDomains() where all <= stopAfter { all += try queuedBytes(domain: kind, stopAfter: stopAfter - all) }
      return all
    }
    let now = ProcessInfo.processInfo.systemUptime
    if let known = measured[domain], now - known.since < Self.measuredFor { return known.bytes }
    measured[domain] = nil
    let end = stopAfter > .max - Self.measureOn || stopAfter <= 0 ? stopAfter : stopAfter + Self.measureOn
    var total: Int64 = 0, after: Int64 = 0
    while total <= end {
      let page = try rows("SELECT o.rowid,length(r.bytes) FROM outbox o INDEXED BY outbox_queued_domain JOIN records r ON r.opId=o.opId WHERE o.state='queued' AND o.domain=?" +
        " AND o.rowid>CAST(? AS INTEGER) ORDER BY o.rowid LIMIT 512", [Data(domain.utf8), Data(String(after).utf8)])
      for row in page { total += Int64(String(decoding: row[1], as: UTF8.self)) ?? 0 }
      guard page.count == 512, let last = page.last, let next = Int64(String(decoding: last[0], as: UTF8.self)) else {
        // Inside a save the rows may still be taken back: only what is saved is carried on.
        if transactionDepth == 0 { measured[domain] = .init(bytes: total, since: now) }
        break
      }
      after = next
    }
    return total
  }
  /// `sendable` leaves out records handed over with a file that is not on this Mac: they stay queued (and are
  /// reported) until the file arrives, instead of failing every send of the queue behind them.
  /// `skippingSegments` (d24 U2): records sealed in these own packs, whose read-back still runs, are not read again.
  func pending(limit: Int? = nil, domains: Set<String>? = nil, deviceId: String? = nil, sendable: Bool = false, skippingSegments: [String] = []) throws -> [CloudOperation] {
    lock.lock()
    let contents: [Data]
    do {
      defer { lock.unlock() }
      contents = try pendingRows(limit: limit, domains: domains, deviceId: deviceId, sendable: sendable, skippingSegments: skippingSegments).map { try pendingContent($0.row) }
    }
    return try contents.map { try JSONDecoder().decode(CloudOperation.self, from: $0) }
  }
  /// s30 (25 Dec): the records of one pack. `first` are read; when they hold `enough` bytes they are enough, otherwise
  /// the read goes on where it stopped, up to 256 records or `most` bytes (what a pack may hold), so nothing is read or
  /// decoded twice. `oneKind` counts only the leading records of the first record's kind (a pack holds one kind).
  func pendingForPack(first: Int, enough: Int, most: Int, oneKind: Bool, domains: Set<String>, deviceId: String?, skippingSegments: [String]) throws -> [CloudOperation] {
    lock.lock()
    var contents: [Data] = []
    do {
      defer { lock.unlock() }
      let few = try pendingRows(limit: first, domains: domains, deviceId: deviceId, sendable: true, skippingSegments: skippingSegments)
      contents = try few.map { try pendingContent($0.row) }
      if few.count == first, let kind = few.first?.domain {
        let leading = oneKind ? few.prefix { $0.domain == kind }.count : few.count
        if contents.prefix(leading).reduce(0, { $0 + $1.count }) < enough {
          var held = zip(few, contents).reduce(0) { $0 + ($1.0.domain == kind ? $1.1.count : 0) }
          for next in try pendingRows(limit: 256, domains: domains, deviceId: deviceId, sendable: true, skippingSegments: skippingSegments).dropFirst(first) {
            guard held <= most else { break }
            let bytes = try pendingContent(next.row)
            contents.append(bytes)
            if next.domain == kind { held += bytes.count }
          }
        }
      }
    }
    return try contents.map { try JSONDecoder().decode(CloudOperation.self, from: $0) }
  }
  private func pendingContent(_ row: Int64) throws -> Data {
    guard let bytes = try rows("SELECT r.bytes FROM outbox JOIN records r ON r.opId=outbox.opId WHERE outbox.rowid=CAST(? AS INTEGER)", [Data(String(row).utf8)]).first else { throw CloudFailure.unavailable }
    return bytes[0]
  }
  /// The kinds that have records waiting to go up: one probe of the waiting-rows index per kind.
  func queuedDomains() throws -> [String] {
    var names: [String] = [], last: Data?
    while let row = try rows("SELECT domain FROM outbox INDEXED BY outbox_queued_domain WHERE state='queued'" + (last == nil ? "" : " AND domain>?") + " ORDER BY domain LIMIT 1", last.map { [$0] } ?? []).first {
      names.append(String(decoding: row[0], as: UTF8.self)); last = row[0]
    }
    return names
  }
  /// The waiting rows to send next, in queue order across the kinds, without their content.
  /// s30 (25 Dec, profile of 0.23.7.26): the walk of the whole outbox in row order passed every record already sent
  /// (175,000 on the Mac mini) for each pack. The waiting-rows index holds (kind, row), so ONE kind's waiting rows come
  /// from it in queue order, unsorted, and end at the limit; the few kinds are then merged by row. Each kind is asked on
  /// its own: asked for several at once, SQLite takes every waiting row and sorts them all (0.23.4, 23 Nov).
  func pendingRows(limit: Int? = nil, domains: Set<String>? = nil, deviceId: String? = nil, sendable: Bool = false, skippingSegments: [String] = []) throws -> [(row: Int64, domain: String)] {
    if let limit, !(1...256).contains(limit) { throw CloudFailure.invalidRequest }
    lock.lock()
    defer { lock.unlock() }
    var found: [(row: Int64, domain: String)] = []
    for domain in try queuedDomains() where domains?.contains(domain) ?? true {
      // With enough rows in hand, a later kind only counts with rows before the last of them.
      let before = limit.flatMap { found.count == $0 ? found.last?.row : nil } ?? Int64.max
      let query = pendingQuery(limit: limit, domain: domain, before: before, deviceId: deviceId, sendable: sendable, skippingSegments: skippingSegments)
      let more = try rows(query.sql, query.args)
      guard !more.isEmpty else { continue }
      for row in more {
        guard let id = Int64(String(decoding: row[0], as: UTF8.self)) else { throw CloudFailure.unavailable }
        found.append((id, domain))
      }
      found.sort { $0.row < $1.row }
      if let limit { found = Array(found.prefix(limit)) }
    }
    return found
  }
  func pendingQuery(limit: Int?, domain: String, before: Int64 = .max, deviceId: String? = nil, sendable: Bool = false, skippingSegments: [String] = []) -> (sql: String, args: [Data]) {
    let files = sendable ? " AND NOT EXISTS (SELECT 1 FROM outbox_files f WHERE f.opId=outbox.opId AND NOT EXISTS (SELECT 1 FROM objects o WHERE o.blobId=f.blobId))" +
        // Round 5 S1: later edits of the same record wait behind one parked on the send side.
        // A permanent (id-conflict) park makes nothing wait (round 6 M3).
        " AND NOT EXISTS (SELECT 1 FROM outbox p WHERE p.state='parked' AND p.domain=outbox.domain AND p.entityId=outbox.entityId AND p.rowid<outbox.rowid AND NOT EXISTS (SELECT 1 FROM parked_sends ps WHERE ps.opId=p.opId AND ps.permanent=1))" : ""
    let ownership = deviceId == nil ? "" : " AND NOT EXISTS (SELECT 1 FROM segment_ops so LEFT JOIN segment_bindings sb ON so.segmentId=sb.segmentId WHERE so.opId=outbox.opId AND coalesce(sb.retired,0)=0 AND (sb.deviceId IS NULL OR sb.deviceId!=?))"
    let sealed = skippingSegments.isEmpty ? "" : " AND NOT EXISTS (SELECT 1 FROM segment_ops sent WHERE sent.opId=outbox.opId AND sent.segmentId IN (" +
      skippingSegments.map { _ in "?" }.joined(separator: ",") + "))"
    var args = [Data(domain.utf8), Data(String(before).utf8)]
    if let deviceId { args.append(Data(deviceId.utf8)) }
    args += skippingSegments.map { Data($0.utf8) }
    // The queue names records; their content is the single copy in `records` (round 5 item B).
    return ("SELECT outbox.rowid FROM outbox INDEXED BY outbox_queued_domain WHERE outbox.state='queued' AND outbox.domain=? AND outbox.rowid<CAST(? AS INTEGER)" +
      " AND EXISTS (SELECT 1 FROM records r WHERE r.opId=outbox.opId)" + files + ownership + sealed + " ORDER BY outbox.rowid" + (limit.map { " LIMIT \($0)" } ?? ""), args)
  }
  func saveSegment(_ segment: CloudSegment, operationIds: [String], deviceId: String? = nil) throws {
    try transaction {
      let bytes = try CloudSyncCanonical.encode(segment)
      if let old = try rows("SELECT bytes FROM segments WHERE segmentId=?", [Data(segment.descriptor.segmentId.utf8)]).first {
        guard old[0] == bytes else { throw CloudFailure.idReused }
        return
      }
      try execute("INSERT INTO segments(segmentId,bytes,operationIds) VALUES (?,?,?)", [Data(segment.descriptor.segmentId.utf8), bytes, try CloudSyncCanonical.encode(operationIds)])
      if let deviceId { try execute("INSERT INTO segment_bindings(segmentId,deviceId) VALUES (?,?)", [Data(segment.descriptor.segmentId.utf8), Data(deviceId.utf8)]) }
      for id in operationIds { try execute("INSERT INTO segment_ops(segmentId,opId) VALUES (?,?)", [Data(segment.descriptor.segmentId.utf8), Data(id.utf8)]) }
    }
  }
  func bindDevice(_ device: String) throws {
    try transaction {
      let previous: String? = try value("activeOutboxDevice")
      if previous != device {
        if previous != nil { try set("changedOutboxRegistration", device) }
        if try hasQueued() { try set("deviceReconciliation", device) }
        try set("activeOutboxDevice", device)
      }
    }
  }
  func foreignSegments(device: String, offset: Int = 0) throws -> [(CloudSegment, [String])] {
    try rows("SELECT segments.bytes,operationIds FROM segments LEFT JOIN segment_bindings ON segments.segmentId=segment_bindings.segmentId WHERE receipt IS NULL AND (segment_bindings.deviceId IS NULL OR segment_bindings.deviceId!=?) AND coalesce(retired,0)=0 AND EXISTS (SELECT 1 FROM segment_ops JOIN outbox ON segment_ops.opId=outbox.opId WHERE segment_ops.segmentId=segments.segmentId AND outbox.state='queued') ORDER BY segments.rowid LIMIT 64 OFFSET \(offset)", [Data(device.utf8)]).map {
      (try JSONDecoder().decode(CloudSegment.self, from: $0[0]), try JSONDecoder().decode([String].self, from: $0[1]))
    }
  }
  func retireSegment(_ id: String) throws {
    try execute("INSERT INTO segment_bindings(segmentId,deviceId,retired) VALUES (?,CAST('legacy' AS BLOB),1) ON CONFLICT(segmentId) DO UPDATE SET retired=1", [Data(id.utf8)])
  }
  /// d24 U9: whether the send loop still sends this own pack (the rule of `unacknowledged` below). A pack that was retired,
  /// sealed for another device id, or whose records all left the queue never gets an acknowledgement.
  func goesUpAgain(_ id: String, deviceId: String) throws -> Bool {
    try !rows("SELECT 1 FROM segments s JOIN segment_bindings b ON b.segmentId=s.segmentId WHERE s.segmentId=? AND s.receipt IS NULL AND b.deviceId=? AND b.retired=0 AND EXISTS (SELECT 1 FROM segment_ops so JOIN outbox o ON o.opId=so.opId WHERE so.segmentId=s.segmentId AND o.state='queued')",
      [Data(id.utf8), Data(deviceId.utf8)]).isEmpty
  }
  /// `skippingDomains` (13 Dec, SYNC-PARK.md): packs of these kinds are passed over (a held Code backup pack and any
  /// later pack of its kind, so the order inside the kind stays).
  /// `skippingSegments` (d24 U2): packs the Cloud already took whose read-back still runs; the next pack after them.
  func unacknowledged(allowSecrets: Bool = true, deviceId: String? = nil, skippingDomains: Set<String> = [], skippingSegments: [String] = []) throws -> [(CloudSegment, [String])] {
    var offset = 0
    while true {
      let ownership = deviceId == nil ? "" : " AND EXISTS (SELECT 1 FROM segment_bindings own WHERE own.segmentId=segments.segmentId AND own.deviceId=?)"
      // Which packs first, then the content (up to 350 KB each) of the one that goes.
      let page = try rows("SELECT segmentId FROM segments WHERE receipt IS NULL" + ownership + " AND NOT EXISTS (SELECT 1 FROM segment_bindings WHERE segment_bindings.segmentId=segments.segmentId AND retired=1) AND EXISTS (SELECT 1 FROM segment_ops JOIN outbox ON segment_ops.opId=outbox.opId WHERE segment_ops.segmentId=segments.segmentId AND outbox.state='queued') ORDER BY rowid LIMIT 64 OFFSET \(offset)", deviceId.map { [Data($0.utf8)] } ?? [])
      if page.isEmpty { return [] }
      for row in page {
        if skippingSegments.contains(String(decoding: row[0], as: UTF8.self)) { continue }
        guard let row = try rows("SELECT bytes,operationIds FROM segments WHERE segmentId=?", [row[0]]).first else { continue }
        let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
        if !skippingDomains.isDisjoint(with: segment.descriptor.domains) { continue }
        if allowSecrets || segment.descriptor.storageClass == .brain {
          return [(segment, try JSONDecoder().decode([String].self, from: row[1]))]
        }
      }
      offset += page.count
    }
  }

  func acknowledge(_ segment: CloudSegment, ids: [String], receipt: CloudReceipt) throws {
    guard receipt.segmentId == segment.descriptor.segmentId, receipt.receipt.requestId == segment.descriptor.requestId,
      receipt.receipt.sha256 == segment.descriptor.sha256, receipt.seq > .zero, receipt.seq <= receipt.headSeq else { throw CloudFailure.checksumMismatch }
    try transaction {
      try execute("UPDATE segments SET receipt=? WHERE segmentId=?", [try CloudSyncCanonical.encode(receipt), Data(receipt.segmentId.utf8)])
      for id in ids {
        if !measured.isEmpty, let row = try rows("SELECT o.domain,length(r.bytes) FROM outbox o JOIN records r ON r.opId=o.opId WHERE o.opId=? AND o.state='queued'", [Data(id.utf8)]).first {
          noteQueued(String(decoding: row[0], as: UTF8.self), bytes: -(Int64(String(decoding: row[1], as: UTF8.self)) ?? 0))
        }
        try execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(id.utf8)])
        try recordReceipt(id, seq: receipt.seq, committedAt: receipt.receipt.committedAt)
      }
      // 0.23.4 (fault 4a): the engine acknowledges only after reading the committed pack back from the Cloud and
      // comparing it byte for byte (CloudSyncEngine flushQueue). Pieces of files that are kept on this Mac by their
      // own engine leave their content here at once instead of waiting for the feed to bring them back.
      // Never stops the acknowledgement: a release that fails is rolled back alone, said once in the log, and the
      // content stays until the feed's read-back releases it as before.
      do { try releaseAcknowledgedPack(segment, ids: ids) }
      catch { _ = CloudSyncDiagnostics.shared.report("space: releasing a sent pack's content", error) }
    }
  }
  func stage<T: Encodable>(_ id: String, _ journal: T) throws {
    let bytes = try CloudSyncCanonical.encode(journal)
    guard !bytes.isEmpty, bytes.count <= Int32.max else { throw CloudFailure.invalidRequest }
    try transaction {
      if let existing = try rows("SELECT bytes FROM prepare_journal WHERE segmentId=?", [Data(id.utf8)]).first {
        guard existing[0] == bytes else { throw CloudFailure.idReused }
        return
      }
      try execute("INSERT INTO prepare_journal(segmentId,bytes) VALUES (?,zeroblob(CAST(? AS INTEGER)))", [Data(id.utf8), Data(String(bytes.count).utf8)])
      guard let row = try rows("SELECT rowid FROM prepare_journal WHERE segmentId=?", [Data(id.utf8)]).first,
        let rowId = Int64(String(decoding: row[0], as: UTF8.self)) else { throw CloudFailure.unavailable }
      var opened: OpaquePointer?
      let result = sqlite3_blob_open(db, "main", "prepare_journal", "bytes", rowId, 1, &opened)
      guard result == SQLITE_OK, let blob = opened else {
        if let opened { sqlite3_blob_close(opened) }
        throw CloudFailure.unavailable
      }
      defer { sqlite3_blob_close(blob) }
      let first = max(1, bytes.count / 2)
      let firstResult = bytes.withUnsafeBytes { sqlite3_blob_write(blob, $0.baseAddress, Int32(first), 0) }
      guard firstResult == SQLITE_OK else { throw CloudFailure.unavailable }
      // This interruption is inside an unfinished BLOB write, before SQLite commits any journal receipt.
      try journalFault(.duringJournalWrite)
      if first < bytes.count {
        let rest = bytes.withUnsafeBytes { sqlite3_blob_write(blob, $0.baseAddress!.advanced(by: first), Int32(bytes.count - first), Int32(first)) }
        guard rest == SQLITE_OK else { throw CloudFailure.unavailable }
      }
    }
  }
  private func splitCheckpointReceipts() throws {
    if let ready: Bool = try value("split-checkpoint-receipts-v1"), ready { return }
    try transaction {
      let rows = try self.rows("SELECT applied.segmentId,applied.seq,applied.digest FROM applied JOIN metadata ON CAST(metadata.key AS TEXT)='checkpoint-identity:'||CAST(applied.segmentId AS TEXT)")
      for row in rows {
        try execute("INSERT OR IGNORE INTO checkpoint_applied(checkpointId,seq,digest) VALUES (?,?,?)", row)
        try execute("DELETE FROM applied WHERE segmentId=?", [row[0]])
      }
      if let id: String = try value("checkpointId"), let row = try self.rows("SELECT segmentId,seq,digest FROM applied WHERE segmentId=?", [Data(id.utf8)]).first {
        try execute("INSERT OR IGNORE INTO checkpoint_applied(checkpointId,seq,digest) VALUES (?,?,?)", row)
        try execute("DELETE FROM applied WHERE segmentId=?", [row[0]])
      }
      try set("split-checkpoint-receipts-v1", true)
    }
  }
  func checkpointApplied(id: String, seq: CloudSequence, digest: String) throws -> Bool {
    guard let row = try rows("SELECT seq,digest FROM checkpoint_applied WHERE checkpointId=?", [Data(id.utf8)]).first else { return false }
    guard row[0] == Data(seq.rawValue.utf8), row[1] == Data(digest.utf8) else { throw CloudFailure.idReused }
    return true
  }
  func applied(id: String, seq: CloudSequence, digest: String) throws -> Bool {
    if let previous = try rows("SELECT seq,digest FROM applied WHERE segmentId=?", [Data(id.utf8)]).first {
      guard previous[0] == Data(seq.rawValue.utf8), previous[1] == Data(digest.utf8) else { throw CloudFailure.idReused }
      return true
    }
    guard try rows("SELECT segmentId FROM applied WHERE seq=?", [Data(seq.rawValue.utf8)]).isEmpty else { throw CloudFailure.idReused }
    return false
  }
  /// `remembering` excludes records parked for an identity conflict (same id, different bytes), which cannot
  /// enter `records`; every other record of the pack, parked or applied, is kept as cloud-verified.
  /// The first receipt of a record wins (its own commit or the first feed/inventory that carried it).
  func recordReceipt(_ opId: String, seq: CloudSequence, committedAt: Int64?) throws {
    try execute("INSERT OR IGNORE INTO op_receipts(opId,seq,committedAt) VALUES (?,?," + (committedAt == nil ? "NULL" : "CAST(? AS INTEGER)") + ")",
      [Data(opId.utf8), Data(seq.rawValue.utf8)] + (committedAt.map { [Data(String($0).utf8)] } ?? []))
  }
  func finishApply(id: String, seq: CloudSequence, digest: String, operations: [CloudOperation], remembering: [CloudOperation]? = nil, committedAt: Int64? = nil, cursorKey: String = "brainSeq") throws {
    try transaction {
      try remember(remembering ?? operations)
      // Round 5 M1: records left out of `remembering` (identity conflicts) are NOT acknowledged, verified or
      // receipted: this Mac's own record with that id was never sent.
      for op in remembering ?? operations {
        try execute("UPDATE outbox SET state='acknowledged' WHERE opId=?", [Data(op.opId.utf8)])
        if sqlite3_changes(db) > 0 { measured = [:] }
        try execute("INSERT OR IGNORE INTO verified_ops(opId) VALUES (?)", [Data(op.opId.utf8)])
        try recordReceipt(op.opId, seq: seq, committedAt: committedAt)
      }
      try execute("INSERT OR IGNORE INTO applied(segmentId,seq,digest) VALUES (?,?,?)", [Data(id.utf8), Data(seq.rawValue.utf8), Data(digest.utf8)])
      // The contents page's "Received" time (CloudSyncContents.swift).
      try noteArrival(seq)
      // "none": a parked pack applied later must not move the cursor back.
      if cursorKey != "none" {
        guard ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
        try set(cursorKey, seq)
      }
      try execute("DELETE FROM prepare_journal WHERE segmentId=?", [Data(id.utf8)])
    }
  }
}
