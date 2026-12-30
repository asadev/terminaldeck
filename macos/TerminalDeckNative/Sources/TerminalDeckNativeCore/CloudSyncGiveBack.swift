import Foundation
import SQLite3

/// 0.23.4 (Mac mini, 20-21 Nov): "project folders travel" filled `sync.sqlite` with 7+ GB of file pieces waiting to go up,
/// kept the content of pieces the Cloud already holds, and the file never gave the space back. This is the giving back.
extension CloudSyncStore {
  /// Kinds whose records are pieces of files kept on this Mac by their own engine (his project folders: the file and
  /// the engine's retained copy). Once the Cloud holds such a piece, read back and compared byte for byte before it is
  /// acknowledged, this Mac needs only its skeleton (id, parents, hashes).
  /// 15 Dec (SYNC-WRITES.md, part 15): his AI files too (I09, kept the same way by their own engine). Released in the
  /// acknowledgement itself, a record is no longer rewritten later by the settled-records pass, nor its pack's sealed
  /// copy by the settled-packs pass: 28-42% of what 0.23.6.12 wrote went to sending, most of it AI files.
  public static let releasedOnAcknowledge: Set<String> = [CloudBrainFilesFormat.domain("I26"), CloudBrainFilesFormat.domain("I09")]

  /// The same rule as `stubSettledRecords`: nothing is released while an inventory could still be built from these rows.
  func releaseAllowed() throws -> Bool {
    let imported: Bool = try value("inventoryVerified") ?? false
    let baseline: String? = try value("baseline")
    let setupRunning: String? = try value("bootstrapInProgress")
    return (imported || baseline == "feed") && setupRunning == nil
  }
  /// Leaves only the skeleton of these acknowledged records of `releasedOnAcknowledge` kinds. Queued, parked, held or
  /// retired records, records of other kinds and records already released are left as they are.
  func releaseAcknowledged(_ ids: [String]) throws {
    guard !ids.isEmpty, try releaseAllowed() else { return }
    let kinds = Self.releasedOnAcknowledge.sorted()
    let inKinds = "(" + kinds.map { _ in "?" }.joined(separator: ",") + ")"
    try transaction {
      for id in ids {
        guard let row = try rows("""
          SELECT r.bytes FROM records r JOIN outbox o ON o.opId=r.opId
          WHERE r.opId=? AND o.state='acknowledged' AND o.domain IN \(inKinds) AND length(r.bytes)>0
            AND NOT EXISTS (SELECT 1 FROM record_stubs m WHERE m.opId=r.opId)
            AND NOT EXISTS (SELECT 1 FROM parked_ops p WHERE p.opId=r.opId)
          """, [Data(id.utf8)] + kinds.map { Data($0.utf8) }).first else { continue }
        let op = try JSONDecoder().decode(CloudOperation.self, from: row[0])
        let stub = try CloudSyncCanonical.encode(Self.skeleton(op))
        if stub != row[0] { try execute("UPDATE records SET bytes=? WHERE opId=?", [stub, Data(id.utf8)]) }
        try execute("INSERT OR IGNORE INTO record_stubs(opId) VALUES (?)", [Data(id.utf8)])
      }
    }
  }
  /// A pack of released kinds only, just acknowledged: its records leave their content and the pack its sealed copy
  /// (the Cloud holds the same bytes; they were read back and compared before the acknowledgement). Without this, the
  /// sealed copy of every sent pack stayed until the feed brought it back, which a long upload never let happen.
  func releaseAcknowledgedPack(_ segment: CloudSegment, ids: [String]) throws {
    let kinds = Set(segment.descriptor.domains)
    guard !kinds.isEmpty, kinds.isSubset(of: Self.releasedOnAcknowledge), try releaseAllowed() else { return }
    // One savepoint: records and pack are released together or not at all.
    try transaction {
      try releaseAcknowledged(ids)
      if !segment.ciphertext.isEmpty {
        try execute("UPDATE segments SET bytes=? WHERE segmentId=?",
          [try CloudSyncCanonical.encode(CloudSegment(descriptor: segment.descriptor, ciphertext: "")), Data(segment.descriptor.segmentId.utf8)])
      }
    }
  }
  /// The feed brings back this Mac's own pack of released kinds whose sealed copy left at its acknowledgement: it is
  /// settled exactly as an applied pack would be (verified, receipted, position recorded) without downloading it
  /// again, because this Mac made it, the Cloud holds it byte for byte, and its records are here. false = not such a
  /// pack: the ordinary path opens and applies it.
  func settleOwnReleasedPack(seq: CloudSequence, segmentId: String, sha256: String, committedAt: Int64?, cursorKey: String) throws -> Bool {
    guard let row = try rows("SELECT bytes,receipt,operationIds FROM segments WHERE segmentId=?", [Data(segmentId.utf8)]).first, !row[1].isEmpty else { return false }
    let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
    let receipt = try JSONDecoder().decode(CloudReceipt.self, from: row[1])
    let kinds = Set(segment.descriptor.domains)
    guard segment.ciphertext.isEmpty, !kinds.isEmpty, kinds.isSubset(of: Self.releasedOnAcknowledge),
      segment.descriptor.sha256 == sha256, receipt.seq == seq else { return false }
    let ids = try JSONDecoder().decode([String].self, from: row[2])
    for id in ids {
      if try rows("SELECT 1 FROM outbox WHERE opId=? AND state='acknowledged'", [Data(id.utf8)]).isEmpty { return false }
    }
    try transaction {
      for id in ids {
        try execute("INSERT OR IGNORE INTO verified_ops(opId) VALUES (?)", [Data(id.utf8)])
        try recordReceipt(id, seq: seq, committedAt: committedAt)
      }
      try execute("INSERT OR IGNORE INTO applied(segmentId,seq,digest) VALUES (?,?,?)", [Data(segmentId.utf8), Data(seq.rawValue.utf8), Data(sha256.utf8)])
      try noteArrival(seq)
      if cursorKey != "none" {
        guard ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
        try set(cursorKey, seq)
      }
    }
    return true
  }
  /// 26 Nov (cause D): ANY pack this Mac sent itself, read back from the feed, is settled from what this Mac kept when
  /// the Cloud acknowledged it (the pack, its receipt at this very position, every record acknowledged): nothing is
  /// downloaded or handed to an adapter again, so an old version of this Mac's own can never be applied over a newer
  /// one (two skills flipped 24 times on the Mac mini). false when anything does not match: the ordinary path runs.
  func settleOwnSentPack(seq: CloudSequence, segmentId: String, sha256: String?, committedAt: Int64?, cursorKey: String) throws -> Bool {
    guard let row = try rows("SELECT bytes,receipt,operationIds FROM segments WHERE segmentId=?", [Data(segmentId.utf8)]).first, !row[1].isEmpty else { return false }
    let segment = try JSONDecoder().decode(CloudSegment.self, from: row[0])
    let receipt = try JSONDecoder().decode(CloudReceipt.self, from: row[1])
    guard receipt.seq == seq, receipt.segmentId == segmentId, sha256 == nil || segment.descriptor.sha256 == sha256 else { return false }
    let ids = try JSONDecoder().decode([String].self, from: row[2])
    guard !ids.isEmpty else { return false }
    for id in ids {
      if try rows("SELECT 1 FROM outbox WHERE opId=? AND state='acknowledged'", [Data(id.utf8)]).isEmpty { return false }
    }
    try transaction {
      for id in ids {
        try execute("INSERT OR IGNORE INTO verified_ops(opId) VALUES (?)", [Data(id.utf8)])
        try recordReceipt(id, seq: seq, committedAt: committedAt)
      }
      try execute("INSERT OR IGNORE INTO applied(segmentId,seq,digest) VALUES (?,?,?)",
        [Data(segmentId.utf8), Data(seq.rawValue.utf8), Data(segment.descriptor.sha256.utf8)])
      try noteArrival(seq)
      if cursorKey != "none" {
        guard ["brainSeq", "secretsSeq"].contains(cursorKey) else { throw CloudFailure.invalidRequest }
        try set(cursorKey, seq)
      }
    }
    return true
  }
  /// 26 Nov (cause D): listed refused packs and set-aside packs that are this Mac's own sent packs are settled locally
  /// (no download, no network) and leave their lists, a bounded number per call. Returns how many left the lists.
  /// Review S2: `unsettled` holds the positions that could not be settled earlier in this run (no kept copy, no
  /// receipt); they are left out, so they neither repeat the receipts scan nor block the settleable ones behind them.
  /// Positions that cannot be settled now are added to it.
  func settleOwnListedPacks(deviceId: String, limit: Int, unsettled: inout Set<String>) throws -> Int {
    let own = Data(deviceId.lowercased().utf8)
    let skip = unsettled
    func listed(_ table: String, _ count: Int) throws -> [Data] {
      guard count > 0 else { return [] }
      return try rows("SELECT seq FROM " + table + " WHERE lower(CAST(deviceId AS TEXT))=CAST(? AS TEXT) ORDER BY CAST(seq AS INTEGER) LIMIT \(count + skip.count)", [own])
        .map { $0[0] }.filter { !skip.contains(String(decoding: $0, as: UTF8.self)) }.prefix(count).map { $0 }
    }
    var seqs = try listed("refused_packs", max(0, limit))
    seqs += try listed("kind_waiting_packs", limit - seqs.count)
    guard !seqs.isEmpty else { return 0 }
    // Position -> the kept pack that holds a record received there. s30 (25 Dec): by the receipts' own index; one pass
    // over all 531,000 receipts per fetch was a third of the app's work while it sent. The index is made here, at the
    // first look (0.2 s, once), never while the app starts.
    if !receiptsIndexed { try execute("CREATE INDEX IF NOT EXISTS op_receipts_seq ON op_receipts(seq)"); receiptsIndexed = true }
    let marks = seqs.map { _ in "?" }.joined(separator: ",")
    var packAt: [String: String] = [:]
    for row in try rows("SELECT CAST(r.seq AS TEXT),so.segmentId FROM op_receipts r JOIN segment_ops so ON so.opId=r.opId WHERE r.seq IN (" + marks + ")", seqs) {
      packAt[String(decoding: row[0], as: UTF8.self)] = String(decoding: row[1], as: UTF8.self)
    }
    var settled = 0, reported = false
    for raw in seqs {
      let text = String(decoding: raw, as: UTF8.self)
      guard let segmentId = packAt[text], let seq = try? CloudSequence(rawValue: text) else { unsettled.insert(text); continue }
      // Review M1: one own pack whose kept copy cannot be read is said once and passed over; it never stops the fetch.
      let done: Bool
      do { done = try settleOwnSentPack(seq: seq, segmentId: segmentId, sha256: nil, committedAt: nil, cursorKey: "none") }
      catch {
        if !reported { reported = true; _ = CloudSyncDiagnostics.shared.report("fetch: settling this Mac's own listed pack", error) }
        done = false
      }
      guard done else { unsettled.insert(text); continue }
      try execute("DELETE FROM refused_packs WHERE seq=?", [raw])
      try execute("DELETE FROM kind_waiting_packs WHERE seq=?", [raw])
      settled += 1
    }
    return settled
  }
  /// Once per store: the pieces an earlier build left with their content after the Cloud acknowledged them (10,407 on
  /// the Mac mini at 23:30 on 20 Nov). From 0.23.4 on, every acknowledgement releases at once, so this runs only once.
  /// Returns how many records it looked at.
  @discardableResult
  func releaseAcknowledgedBacklog() throws -> Int {
    if (try value("releasedAcknowledged-v1") as Bool?) == true { return 0 }
    guard try releaseAllowed() else { return 0 }
    let kinds = Self.releasedOnAcknowledge.sorted()
    let inKinds = "(" + kinds.map { _ in "?" }.joined(separator: ",") + ")"
    var cursor: Int64 = 0, seen = 0
    while true {
      let page = try rows("SELECT rowid,opId FROM outbox WHERE state='acknowledged' AND domain IN \(inKinds) AND rowid>CAST(? AS INTEGER) ORDER BY rowid LIMIT 256",
        kinds.map { Data($0.utf8) } + [Data(String(cursor).utf8)])
      guard let last = page.last, let next = Int64(String(decoding: last[0], as: UTF8.self)) else { break }
      try releaseAcknowledged(page.map { String(decoding: $0[1], as: UTF8.self) })
      seen += page.count; cursor = next
    }
    // Their packs' sealed copies too (acknowledged, still holding ciphertext, of released kinds only).
    var segmentCursor: Int64 = 0
    while true {
      let page = try rows("SELECT rowid,bytes,operationIds FROM segments WHERE receipt IS NOT NULL AND length(bytes)>4096 AND rowid>CAST(? AS INTEGER) ORDER BY rowid LIMIT 64",
        [Data(String(segmentCursor).utf8)])
      guard let last = page.last, let next = Int64(String(decoding: last[0], as: UTF8.self)) else { break }
      for row in page {
        let segment = try JSONDecoder().decode(CloudSegment.self, from: row[1])
        let ids = try JSONDecoder().decode([String].self, from: row[2])
        // Only when every record of the pack is acknowledged (a receipt always acknowledges them all together).
        guard try ids.allSatisfy({ try !rows("SELECT 1 FROM outbox WHERE opId=? AND state='acknowledged'", [Data($0.utf8)]).isEmpty }) else { continue }
        try transaction { try releaseAcknowledgedPack(segment, ids: ids) }
      }
      segmentCursor = next
    }
    try set("releasedAcknowledged-v1", true)
    return seen
  }

  /// The file's size and how much of it holds nothing (pages SQLite freed and keeps for reuse), in bytes.
  func fileSpace() throws -> (file: Int64, free: Int64) {
    func number(_ pragma: String) throws -> Int64 { Int64(String(decoding: try rows("PRAGMA " + pragma)[0][0], as: UTF8.self)) ?? 0 }
    let page = try number("page_size"), pages = try number("page_count"), free = try number("freelist_count")
    return (pages * page, free * page)
  }
  /// s31 (26 Dec): how much of the file is empty INSIDE pages that are in use, counting only pages more than half empty
  /// (what a rewrite closes up). A sent piece leaves a stub of 600 bytes alone in a page of 4 KB, which SQLite never
  /// merges: on the Mac mini 1.9 of 3.8 GB, while whole empty pages (`fileSpace`) were 23 MB, so nothing was ever given
  /// back. Its own reading connection: no lock of the store is held. nil when it cannot be measured.
  public static func emptyInsidePages(root: URL) -> Int64? {
    var opened: OpaquePointer?
    defer { if let opened { sqlite3_close(opened) } }
    guard sqlite3_open_v2(root.appendingPathComponent("sync.sqlite").path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else { return nil }
    sqlite3_busy_timeout(opened, 5_000)
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    guard sqlite3_prepare_v2(opened, "SELECT coalesce(sum(unused),0) FROM dbstat WHERE unused*2>pgsize", -1, &statement, nil) == SQLITE_OK,
      sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return sqlite3_column_int64(statement, 0)
  }
  /// Rewrites `sync.sqlite` without its empty pages and gives them back to the disk (VACUUM, then a checkpoint that
  /// empties the write-ahead log). Runs on its OWN connection, so the store's lock (and every reader behind it, the
  /// service clock among them) is never held; the store's own writes wait up to 5 s and are retried as any busy write.
  /// Needs free disk of about twice the live data (a temporary copy and the log); the caller checks for that plus the
  /// 5 GB floor.
  public static func compact(root: URL) throws {
    var opened: OpaquePointer?
    guard sqlite3_open_v2(root.appendingPathComponent("sync.sqlite").path, &opened, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
      let db = opened else {
      if let opened { sqlite3_close(opened) }
      throw CloudFailure.unavailable
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 30_000)
    for sql in ["PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA checkpoint_fullfsync=ON", "VACUUM"] {
      guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw CloudSyncCompactFailure(step: sql, detail: String(cString: sqlite3_errmsg(db)))
      }
    }
    // The rewritten pages sit in the write-ahead log until a checkpoint copies them in and the file is cut to size.
    // A reader that holds an older snapshot makes this one partial: the store's own checkpoints finish it later.
    var logFrames: Int32 = 0, copied: Int32 = 0
    let checkpoint = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &copied)
    if checkpoint != SQLITE_OK {
      CloudSyncDiagnostics.shared.info("space: sync.sqlite was rewritten; its log file is emptied at a later checkpoint (\(String(cString: sqlite3_errmsg(db))))")
    }
  }
}

/// Which step of a compaction failed and what SQLite said (said in the log; the old file stays whole).
struct CloudSyncCompactFailure: Error, CustomStringConvertible {
  let step: String, detail: String
  var description: String { "compaction stopped at \(step): \(detail)" }
}
