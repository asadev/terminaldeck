import Foundation
import TerminalDeckNativeCore

// 31 Dec 2026 (sweep row 33). Every record that arrived from another Mac was also written as a file of its own into the
// account's `incoming` folder, forced to the disk three times, and nothing ever removed it: 76,385 of the 89,836 files
// there on the Mac mini (31 Dec, 03:36). The record's bytes stand in memory's own database (`cloud_memory_versions.body`),
// so a record makes no file any more, and the files of earlier builds go once. A FILE's copy (a note, a card, a topic)
// stays: its bytes are not in `cloud_memory_versions`.
//
// The way back to 0.23.8: that build reads the second copy of a record that is not decided yet (a merge that waits, an
// index entry that waits for its file) INSIDE an arrival, and without it no memory of other devices arrives there any
// more. So such a record keeps its copy, a new one still gets it, and it goes once the record is decided (31 Dec: 89).

// THE PACE (31 Dec, his "Mac load while idle"). A portion works at most `hold` inside the memory actor, so another memory
// call waits about that long and no more; then it rests, counted from the portion's END, about thirty times as long as it
// worked. So the clearing takes about 3 % of one core on any disk, and ends by itself: at 0.5 ms a record (his Mac's sample
// without the slow question) 40 files a portion, about 65 a second, 76,000 in about 20 minutes. One task, only until the
// last record; afterwards one look a day, as before.

struct DeckMemoryRecordCopies {
    /// Records read at once; the time is looked at after each one.
    static let page: Int64 = 64
    static let filePage: Int64 = 256
    static let hold: TimeInterval = 0.02
    static func rest(after work: TimeInterval) -> TimeInterval { max(0.6, work * 30) }
    static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    static let doneKey = "recordCopiesCleared"
    /// How far the one clearing came, kept in the account's own database: a new start goes on there. A new record always
    /// gets a higher row, so nothing before it is ever due again.
    static let placeKey = "recordCopiesAt"
    /// The account's folder all of this belongs to; another account starts from nothing.
    var root: URL?
    /// The next round may begin at (store's clock) / the next portion may begin at (seconds this Mac was awake).
    var nextAt = Date.distantPast
    var restUntil: TimeInterval = 0
    /// Memory's own work comes first (`cloudMaintenanceStep`).
    var otherWork = false
    var opened = false
    var cursor: Int64 = 0
    /// The place as last saved, and after how many rows it is saved again (a stop in between looks at those once more).
    var saved: Int64 = 0
    var saveEvery: Int64 = 8_192   // each save makes memory's Cloud progress answer be worked out again: about ten in all
    /// Kept files' copies ("store/fingerprint"): listed once in pages, then only what arrived after row `filesRead`.
    var ofFiles: Set<String> = []
    var filesRead: Int64?
    var filesAt: (key: String, row: Int64) = ("file/", 0)
    var filesListed = false
    var removed = 0, kept = 0, waiting = 0
    /// Files that are proven second copies but could not be removed (no permission, busy): left, and tried again next round.
    var stuck = 0
    var bytes: Int64 = 0
    /// The one clearing is over: only the copies kept for undecided records are looked at, one round a day.
    var undecidedOnly = false

    var clearedLine: String {
        "space: memory: \(removed) second copies of records removed since the app started (\(bytes / 1_000_000) MB), \(kept) kept, \(waiting) kept until their merge or file arrives; the records themselves stand in memory's own database" + stuckWords
    }
    var stuckWords: String { stuck == 0 ? "" : "; \(stuck) could not be removed and are tried again at the next start" }

    /// The round is over; what stays is whose it is and when the next one may begin.
    mutating func nextRound(at next: Date) {
        var fresh = DeckMemoryRecordCopies()
        fresh.root = root; fresh.otherWork = otherWork; fresh.restUntil = restUntil
        fresh.nextAt = next; fresh.opened = true; fresh.undecidedOnly = true
        self = fresh
    }
}

extension DeckMemoryStore {
    /// The whole bytes of a version from its stored parts, checked, without a file.
    func cloudPartsBytes(_ p: CloudBrainMemoryPart) throws -> Data {
        var data = Data()
        for i in 0..<p.count {
            guard let r = try db.first("SELECT body,total,bytes,parents,content_hash FROM cloud_memory_parts WHERE store_id=? AND resource_key=? AND revision=? AND part=?",
                                       [.text(p.storeId), .text(p.key), .text(p.version), .int(Int64(i))]),
                  r.int(1) == p.count, r.int(2) == Int64(p.bytes), r.data(3) == (try CloudWire.canonical(p.parents)), r.text(4) == p.resourceHash,
                  let part = r.data(0) else { throw CloudFailure.invalidRequest }
            data.append(part)
        }
        guard Int64(data.count) == Int64(p.bytes), BackendCloudBrainMemoryHash.bytes(data) == p.resourceHash else { throw CloudFailure.checksumMismatch }
        return data
    }
    /// A kept record's bytes: from its own row in the database, else (a row an early build kept without them) the file.
    /// Never anything but the bytes its fingerprint names.
    func cloudRecordBody(_ p: CloudBrainMemoryPart, held: Data? = nil) throws -> Data {
        let kept = try held ?? db.first("SELECT body FROM cloud_memory_versions WHERE store_id=? AND resource_key=? AND revision=?",
                                        [.text(p.storeId), .text(p.key), .text(p.version)])?.data(0)
        if let kept, BackendCloudBrainMemoryHash.bytes(kept) == p.resourceHash { return kept }
        let file = try Data(contentsOf: cloudIncomingFolder().appendingPathComponent(p.storeId + "/" + p.resourceHash))
        guard BackendCloudBrainMemoryHash.bytes(file) == p.resourceHash else { throw CloudFailure.checksumMismatch }
        return file
    }
    /// Records whose second copy is kept until they are decided.
    func cloudRecordCopiesTable() throws -> String {
        try cloudSideTable("cloud_memory_record_copies", "store_id TEXT NOT NULL,resource_key TEXT NOT NULL,revision TEXT NOT NULL,PRIMARY KEY(store_id,resource_key,revision)")
    }
    /// Places a record. One that is not decided afterwards gets (or keeps) its second copy, for the way back to 0.23.8.
    /// A record that waits for its project gets none: 0.23.8 leaves only that one waiting, everything else arrives.
    func cloudPlaceRow(_ p: CloudBrainMemoryPart, body: Data) throws -> CloudApplyStatus {
        let status = try cloudProjectRow(p, body: body)
        guard try cloudRecordUndecided(storeId: p.storeId, key: p.key, hash: p.resourceHash), try !cloudIsWaiting(p) else { return status }
        let folder = try cloudIncomingFolder().appendingPathComponent(p.storeId), file = folder.appendingPathComponent(p.resourceHash)
        if (try? cloudHashFile(file)) != p.resourceHash {
            guard BackendCloudBrainMemoryHash.bytes(body) == p.resourceHash else { throw CloudFailure.checksumMismatch }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try body.write(to: file, options: .atomic)
            try BackendCloudBrainMemoryHash.synchronize(file)
        }
        try db.run("INSERT OR IGNORE INTO \(try cloudRecordCopiesTable())(store_id,resource_key,revision) VALUES (?,?,?)", [.text(p.storeId), .text(p.key), .text(p.version)])
        return status
    }
    /// "CROSS JOIN" gives the same rows as "JOIN"; it only fixes the order: the waiting list first, then each version by its
    /// whole key. Left to itself SQLite walked every version of the store and asked the waiting list, empty or not: 0.12 s
    /// a record on his Mac (31 Dec), here and in every arrival.
    static func cloudWaitingMergeQuery(_ waiting: String) -> String {
        "SELECT 1 FROM \(waiting) w CROSS JOIN cloud_memory_versions v ON v.store_id=w.store_id AND v.resource_key=w.resource_key AND v.revision=w.revision WHERE w.store_id=? AND v.content_hash=? LIMIT 1"
    }
    /// A version with these bytes still waits: for a merge (any record of the store), or for its file or project.
    func cloudRecordUndecided(storeId: String, key: String, hash: String) throws -> Bool {
        if try db.first(Self.cloudWaitingMergeQuery(try cloudPendingMergeTable()), [.text(storeId), .text(hash)]) != nil { return true }
        return try db.first("SELECT 1 FROM cloud_memory_versions WHERE resource_key=? AND store_id=? AND content_hash=? AND (projection IS NULL OR projection='\(Self.cloudLabelAwaitingArchivedFile)') LIMIT 1",
                            [.text(key), .text(storeId), .text(hash)]) != nil
    }
    /// Every kept file version there is at this moment is known before anything is removed. False = the list needs another
    /// portion; nothing may be removed yet.
    private func cloudReadKeptFileCopies(until end: TimeInterval) throws -> Bool {
        let last = try db.first("SELECT max(rowid) FROM cloud_memory_versions")?.int(0) ?? 0
        if cloudRecordCopies.filesRead == nil { cloudRecordCopies.filesRead = last }   // later rows: below
        while !cloudRecordCopies.filesListed {
            let page = try db.rows("SELECT resource_key,rowid,store_id,content_hash FROM cloud_memory_versions WHERE (resource_key,rowid)>(?,?) AND resource_key<'file0' ORDER BY resource_key,rowid LIMIT ?",
                                   [.text(cloudRecordCopies.filesAt.key), .int(cloudRecordCopies.filesAt.row), .int(DeckMemoryRecordCopies.filePage)])
            for row in page {
                cloudRecordCopies.ofFiles.insert(row.text(2) + "/" + row.text(3))
                cloudRecordCopies.filesAt = (row.text(0), row.int(1))
            }
            if page.count < Int(DeckMemoryRecordCopies.filePage) { cloudRecordCopies.filesListed = true }
            else if DeckMemoryRecordCopies.uptime >= end { return false }
        }
        if let read = cloudRecordCopies.filesRead, last > read {
            for row in try db.rows("SELECT store_id,content_hash FROM cloud_memory_versions NOT INDEXED WHERE rowid>? AND rowid<=? AND resource_key>='file/' AND resource_key<'file0'", [.int(read), .int(last)]) {
                cloudRecordCopies.ofFiles.insert(row.text(0) + "/" + row.text(1))
            }
            cloudRecordCopies.filesRead = last
        }
        return true
    }
    /// Removes one second copy when it is proven to be one; false = it is there and stays, nil = it could not be removed.
    /// The record's bytes are read only when its file is there.
    private func cloudRemoveRecordCopy(store: String, key: String, revision: String, hash: String) throws -> Bool? {
        guard UUID(uuidString: store) != nil, hash.count == 64, hash.allSatisfy(\.isHexDigit) else { return true }
        let file = try cloudIncomingFolder().appendingPathComponent(store + "/" + hash)
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return true }
        guard !cloudRecordCopies.ofFiles.contains(store + "/" + hash),
              let body = try db.first("SELECT body FROM cloud_memory_versions WHERE store_id=? AND resource_key=? AND revision=?",
                                      [.text(store), .text(key), .text(revision)])?.data(0), !body.isEmpty,
              BackendCloudBrainMemoryHash.bytes(body) == hash else { return false }
        do { try FileManager.default.removeItem(at: file) } catch {
            // One file never holds up the ones behind it; counted, said once with the round's line.
            guard lstat(file.path, &info) == 0 else { return true }
            cloudRecordCopies.stuck += 1
            return nil
        }
        cloudRecordCopies.removed += 1
        cloudRecordCopies.bytes += Int64(info.st_blocks) * 512
        return true
    }
    /// Behind the memory's own work (`cloudMaintenanceStep`): starts the clearing when a round is due and none runs. The
    /// caller never waits for it.
    func cloudStartRecordCopies() {
        cloudRecordCopiesOfThisAccount()
        guard cloudRecordCopiesTask == nil, !closed, now() >= cloudRecordCopies.nextAt else { return }
        cloudRecordCopiesTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled, let rest = await self?.cloudRecordCopiesTurn() {
                do { try await Task.sleep(for: .seconds(rest)) } catch { return }
            }
        }
    }
    /// One portion when its rest is over. Returns how long to rest; nil = nothing more now (the round is over, or memory has
    /// other work or is switched off: the next maintenance step starts it again where it was).
    func cloudRecordCopiesTurn() -> TimeInterval? {
        let started = DeckMemoryRecordCopies.uptime
        if cloudRecordCopies.restUntil > started { return cloudRecordCopies.restUntil - started }
        var more = false
        do {
            if !closed, cloudMemoryEnabled, !cloudCaptureLost, !cloudRecordCopies.otherWork, try cloudAttached(), try !cloudReconcilePending() {
                more = try cloudClearRecordCopies(until: started + DeckMemoryRecordCopies.hold)
            }
        } catch {
            cloudRecordCopies.nextAt = .distantFuture   // said once; tried again at the next start
            _ = CloudSyncDiagnostics.shared.report("memory: clearing second copies of records", error)
        }
        let ended = DeckMemoryRecordCopies.uptime, rest = DeckMemoryRecordCopies.rest(after: ended - started)
        cloudRecordCopies.restUntil = ended + rest
        guard more else { cloudRecordCopiesTask = nil; return nil }
        return rest
    }
    private func cloudRecordCopiesOfThisAccount() {
        guard cloudRecordCopies.root != cloudStateRoot else { return }
        let otherWork = cloudRecordCopies.otherWork
        cloudRecordCopies = DeckMemoryRecordCopies()
        cloudRecordCopies.root = cloudStateRoot
        cloudRecordCopies.otherWork = otherWork
    }
    /// After the one clearing: the copies kept for undecided records go once those are decided, with the same proof.
    /// Never inside an arrival (one that is undone must find its copy again). One round a day and after each start.
    private func cloudClearDecidedCopies(until end: TimeInterval) throws -> Bool {
        let table = try cloudRecordCopiesTable()
        var settled: [Int64] = [], over = false
        portion: while true {
            let page = try db.rows("SELECT rowid,store_id,resource_key,revision FROM \(table) WHERE rowid>? ORDER BY rowid LIMIT ?",
                                   [.int(cloudRecordCopies.cursor), .int(DeckMemoryRecordCopies.page)])
            if page.isEmpty { over = true; break }
            for row in page {
                if let version = try db.first("SELECT content_hash FROM cloud_memory_versions WHERE store_id=? AND resource_key=? AND revision=?",
                                              [.text(row.text(1)), .text(row.text(2)), .text(row.text(3))]),
                   try !cloudRecordUndecided(storeId: row.text(1), key: row.text(2), hash: version.text(0)) {
                    // Not passed yet: the next portion reads on in the list and comes back to this one.
                    guard try cloudReadKeptFileCopies(until: end) else { break portion }
                    if try cloudRemoveRecordCopy(store: row.text(1), key: row.text(2), revision: row.text(3), hash: version.text(0)) != nil { settled.append(row.int(0)) }
                }
                cloudRecordCopies.cursor = row.int(0)
                if DeckMemoryRecordCopies.uptime >= end { break portion }
            }
        }
        if !settled.isEmpty { try db.transaction { for id in settled { try db.run("DELETE FROM \(table) WHERE rowid=?", [.int(id)]) } } }
        guard over else { return true }
        if cloudRecordCopies.removed > 0 || cloudRecordCopies.stuck > 0 {
            CloudSyncDiagnostics.shared.info("space: memory: \(cloudRecordCopies.removed) second copies of records removed (\(cloudRecordCopies.bytes / 1_000) KB); their merge or file has arrived since" + cloudRecordCopies.stuckWords)
        }
        cloudRecordCopies.nextRound(at: now().addingTimeInterval(86_400))
        return false
    }
    /// One small portion of the one clearing, ended by the time `end`; true = there is more. A file goes only when BOTH are
    /// proven at that moment: the database holds the very bytes its name stands for (read and hashed here), and no kept FILE
    /// version of that store has the same bytes. A record that is not decided yet keeps its copy (see the top of this file).
    /// Anything else stays. Nothing of the Cloud, of the notes or of the versions is touched.
    func cloudClearRecordCopies(until end: TimeInterval) throws -> Bool {
        cloudRecordCopiesOfThisAccount()
        guard now() >= cloudRecordCopies.nextAt else { return false }
        if !cloudRecordCopies.opened {
            cloudRecordCopies.undecidedOnly = try db.first("SELECT 1 FROM cloud_memory_control WHERE key=?", [.text(DeckMemoryRecordCopies.doneKey)]) != nil
            if !cloudRecordCopies.undecidedOnly, let place = try db.first("SELECT value FROM cloud_memory_control WHERE key=?", [.text(DeckMemoryRecordCopies.placeKey)])?.string(0).flatMap({ Int64($0) }) {
                cloudRecordCopies.cursor = place; cloudRecordCopies.saved = place
            }
            cloudRecordCopies.opened = true
        }
        if cloudRecordCopies.undecidedOnly { return try cloudClearDecidedCopies(until: end) }
        guard try cloudReadKeptFileCopies(until: end) else { return true }
        var later: [[DeckMemorySQL]] = [], over = false   // for the daily round: undecided, or not removable now
        portion: while true {
            let page = try db.rows("SELECT rowid,store_id,content_hash,resource_key,revision FROM cloud_memory_versions NOT INDEXED WHERE rowid>? ORDER BY rowid LIMIT ?",
                                   [.int(cloudRecordCopies.cursor), .int(DeckMemoryRecordCopies.page)])
            if page.isEmpty { over = true; break }
            for row in page {
                cloudRecordCopies.cursor = row.int(0)
                if !row.text(3).hasPrefix("file/") {
                    let id: [DeckMemorySQL] = [.text(row.text(1)), .text(row.text(3)), .text(row.text(4))]
                    if try cloudRecordUndecided(storeId: row.text(1), key: row.text(3), hash: row.text(2)) {
                        cloudRecordCopies.waiting += 1; later.append(id)
                    } else {
                        switch try cloudRemoveRecordCopy(store: row.text(1), key: row.text(3), revision: row.text(4), hash: row.text(2)) {
                        case .some(true): break
                        case .some(false): cloudRecordCopies.kept += 1
                        case .none: later.append(id)
                        }
                    }
                }
                if DeckMemoryRecordCopies.uptime >= end { break portion }
            }
        }
        if !later.isEmpty {
            let table = try cloudRecordCopiesTable()
            try db.transaction { for id in later { try db.run("INSERT OR IGNORE INTO \(table)(store_id,resource_key,revision) VALUES (?,?,?)", id) } }
        }
        guard over else {
            // Only after the ones for later are written down: a saved place never passes a record that is not.
            if cloudRecordCopies.cursor - cloudRecordCopies.saved >= cloudRecordCopies.saveEvery {
                try db.run("INSERT OR REPLACE INTO cloud_memory_control(key,value) VALUES (?,?)", [.text(DeckMemoryRecordCopies.placeKey), .text(String(cloudRecordCopies.cursor))])
                cloudRecordCopies.saved = cloudRecordCopies.cursor
            }
            return true
        }
        try db.transaction {
            try db.run("INSERT OR REPLACE INTO cloud_memory_control(key,value) VALUES (?,'1')", [.text(DeckMemoryRecordCopies.doneKey)])
            try db.run("DELETE FROM cloud_memory_control WHERE key=?", [.text(DeckMemoryRecordCopies.placeKey)])
        }
        CloudSyncDiagnostics.shared.info(cloudRecordCopies.clearedLine)
        cloudRecordCopies.nextRound(at: now().addingTimeInterval(86_400))
        return false
    }
}
