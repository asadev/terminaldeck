import Foundation
import TerminalDeckNativeCore

/// 1 Jan 2027 (his Mac: 1,717 whole copies of saved chats, 6.4 GB, one chat 491 times, waited to go up; more than a day of
/// sending with nobody working). A chat file is saved whole again and again while its session works. Two rules, only for the
/// files an owner names here:
/// 1. `everyMilliseconds`: one recording of a file every so often while it keeps changing, and one when it has been quiet.
/// 2. Of the versions that WAIT here only the newest goes up (`keepNewestWaiting`).
public struct BackendCloudBrainFilesPace: Sendable {
    /// The files both rules are for. Never a kind where every single version is wanted.
    let applies: @Sendable (_ sourceId: String, _ relative: String) -> Bool
    /// Smaller files are recorded at every save, as before: they are a few records.
    var minimumBytes: Int64 = 256 * 1024
    /// Not written for this long: its turn is over (the readable copy for the phones waits just as long).
    var quietMilliseconds: Int64 = 2 * 60_000
    var everyMilliseconds: Int64 = 15 * 60_000

    /// Milliseconds until the changed file is to be recorded; nil = now. A clock set back never holds one.
    func wait(bytes: Int64, writtenAt: Int64, recordedAt: Int64, now: Int64) -> Int64? {
        guard bytes >= minimumBytes, writtenAt <= now, recordedAt <= now else { return nil }
        let due = min(writtenAt + quietMilliseconds, recordedAt + everyMilliseconds)
        return due > now ? due - now : nil
    }
}

extension BackendCloudBrainFiles {
    /// Versions one step may put aside, so a long row of them is never one long lock.
    static let newestStep = 500
    /// Names one version may carry; past it the next one goes up as it is, and the count begins again.
    static let newestParents = 64

    static func createNewestTables(_ db: BackendCloudBrainFilesDatabase) throws {
        // `replaced`: a waiting version that was not sent, and the newer one that went instead. Its journal row and its kept
        // copy stay. `rejoined`: the parents a version was recorded with, before it took the place of the ones it replaced.
        try db.run("CREATE TABLE IF NOT EXISTS replaced(seq INTEGER PRIMARY KEY, version TEXT NOT NULL, by_version TEXT NOT NULL, at INTEGER NOT NULL)")
        try db.run("CREATE TABLE IF NOT EXISTS rejoined(version TEXT PRIMARY KEY, parents TEXT NOT NULL)")
    }

    /// `first` is the next version to go up and nothing of it has been handed over. When newer versions of the same file
    /// wait behind it, one following the other, they are put aside up to the newest that can be read. All of it is one save,
    /// or none of it. A Mac replaces the version it holds exactly when the arriving one names it as a parent, so the newest
    /// names every version another Mac can hold: the parents of `first` (what this Mac sent last), `first` itself (the queue
    /// may have it though the cursor was not saved any more) and its own (an older app put back sends them all, in order).
    /// A name that never went up does no harm.
    /// Never across a removal, another store or project, a version made apart from the one before it, or a save that lost
    /// more than half (a chat that was cleared or taken back: the longer one before it goes up as well). False: nothing changed.
    func keepNewestWaiting(_ first: BackendCloudBrainFilesResource) throws -> Bool {
        guard let pace, first.kind == .put, first.originalOperations == nil, pace.applies(first.sourceId, first.relative) else { return false }
        let db = try database()
        let rows = try db.rows("""
            SELECT seq,kind,store_id,key,version,parents,raw_hash,raw_bytes,project_id,root_id FROM journal
            WHERE source_id=? AND path=? AND seq>? AND seq NOT IN (SELECT seq FROM replaced) ORDER BY seq LIMIT ?
            """, [.text(first.sourceId), .text(first.relative), .int(first.sequence), .int(Int64(Self.newestStep))])
        var chain: [(seq: Int64, version: String, hash: String, bytes: Int64, parents: String)] = [], last = first.version
        // The largest since the version that went up last, those `first` already stands for included: many small losses are one.
        let path: [DeckMemorySQL] = [.text(first.sourceId), .text(first.relative), .int(first.sequence)]
        var largest = max(first.rawBytes, try db.first("""
            SELECT COALESCE(MAX(raw_bytes),0) FROM journal WHERE source_id=? AND path=? AND seq<? AND seq>(SELECT COALESCE(MAX(seq),0) FROM journal
            WHERE source_id=? AND path=? AND seq<? AND seq NOT IN (SELECT seq FROM replaced))
            """, path + path)?.int(0) ?? 0)
        for r in rows {
            guard r.text(1) == "put", r.text(2) == first.storeId, r.text(3) == first.key, Self.strings(r.text(5)) == [last],
                  r.string(8) == first.projectId, r.string(9) == first.rootId, r.int(7) >= largest / 2 else { break }
            last = r.text(4); largest = max(largest, r.int(7))
            chain.append((r.int(0), last, r.text(6), r.int(7), r.text(5)))
        }
        // The newest whose kept copy is whole. One that cannot be read never replaces one that can.
        while let newest = chain.last, !holds(newest.hash, bytes: newest.bytes) { chain.removeLast() }
        guard let newest = chain.last else { return false }
        var parents: [String] = []
        for one in first.parents + [first.version] + Self.strings(newest.parents) where !parents.contains(one) { parents.append(one) }
        guard parents.count <= Self.newestParents else { return false }
        let at = now(), aside = [(seq: first.sequence, version: first.version)] + chain.dropLast().map { (seq: $0.seq, version: $0.version) }
        try db.transaction {
            for one in aside {
                try db.run("INSERT OR REPLACE INTO replaced(seq,version,by_version,at) VALUES (?,?,?,?)",
                           [.int(one.seq), .text(one.version), .text(newest.version), .int(at)])
            }
            try db.run("INSERT OR IGNORE INTO rejoined(version,parents) VALUES (?,?)", [.text(newest.version), .text(newest.parents)])
            try setParents(Self.json(parents), version: newest.version, sourceId: first.sourceId, relative: first.relative, db: db)
        }
        putAside += aside.count
        return true
    }
    private func holds(_ hash: String, bytes: Int64) -> Bool {
        let url = retainedURL(hash)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.int64Value == bytes else { return false }
        return (try? BackendCloudBrainMemoryHash.file(url)) == hash
    }
    private func setParents(_ parents: String, version: String, sourceId: String, relative: String, db: BackendCloudBrainFilesDatabase) throws {
        try db.run("UPDATE journal SET parents=? WHERE source_id=? AND path=? AND version=?", [.text(parents), .text(sourceId), .text(relative), .text(version)])
        // The current row names the same version: a saved copy made later must build the same records.
        try db.run("UPDATE files SET parents=? WHERE source_id=? AND path=? AND version=?", [.text(parents), .text(sourceId), .text(relative), .text(version)])
    }

    /// The upload queue already holds one of these versions with the parents it was recorded with (a first saved copy took
    /// it before): the same record may not have two contents, so it goes with its own again. False: none of them is one.
    func giveBackParents(_ operations: [CloudOperation]) throws -> Bool {
        let db = try database()
        var given = false
        struct Named: Decodable { let version: String }
        let versions = operations.compactMap { try? JSONDecoder().decode(Named.self, from: CloudWire.canonical($0.payload)).version }
        for version in Set(versions) {
            guard let own = try db.first("SELECT parents FROM rejoined WHERE version=?", [.text(version)])?.text(0),
                  let row = try db.first("SELECT source_id,path FROM journal WHERE version=? LIMIT 1", [.text(version)]) else { continue }
            try db.transaction {
                try setParents(own, version: version, sourceId: row.text(0), relative: row.text(1), db: db)
                try db.run("DELETE FROM rejoined WHERE version=?", [.text(version)])
            }
            given = true
        }
        return given
    }

    /// Versions put aside since the last question, for the owner's one line in the log.
    func takePutAside() -> Int { defer { putAside = 0 }; return putAside }

    /// Full paths of the changed files the last look left for later.
    func heldPaths() -> [String] {
        held.compactMap { one in (try? source(one.source)).map { ArrivalNativeSystemPath.path($0.root.resolvingSymlinksInPath().path) + "/" + one.path } }
    }
    /// The app quits or the account signs out: what a file's pace still held back is recorded now, without a look at any folder.
    func recordHeld() throws {
        let files = held; held = []
        for (source, paths) in Dictionary(grouping: files, by: \.source) {
            try captureKnownFiles(sourceId: source, paths: Set(paths.map(\.path)))
        }
    }
}
