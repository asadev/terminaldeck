import Darwin
import Foundation
import TerminalDeckNativeCore

// s31 (26 Dec, Mac mini: the app's Cloud folder showed 60 GB, about 21 GB of it real, with 20 GB free on the disk).
// The disk comes back without giving up one version: nothing here removes the last set of any bytes.
//  1. One set of bytes. A kept version, the engine's retained copy and the copy of the folder held the SAME bytes two
//     and three times (5.2 GB). The hash-named one becomes a file-system clone of the other: still a whole file of its
//     own, for exactly as long as promised, and it takes no room of its own.
//  2. Pieces of files already put together (instruction files: 1.8 GB inside `state.db`, their files stand beside it).
//  3. Databases that are mostly empty pages are rewritten (`state.db` of project folders: 1.4 of 1.9 GB held nothing).
// Always in small steps on the owners' own background tasks, never on the main thread; a stop at any point leaves whole
// files, and the next pass goes on where the last one ended.

/// Makes a hash-named file share its bytes on disk with another file that holds the same bytes.
enum BackendCloudOneCopy {
    /// Smaller files are not worth a clone's own bookkeeping (on the Mac mini: 0.4% of the bytes, half of the files).
    static let smallest: Int64 = 16 * 1024
    static let prefix = ".td-one-"
    enum Step: Sendable, Equatable { case cloned, proven, swapped }
    struct Result: Sendable, Equatable { var shared = false; var read: Int64 = 0 }

    private static func regular(_ url: URL) -> stat? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return info
    }
    /// Where the file's first byte lies on the disk (nothing is read); nil when the file system does not say.
    private static func place(_ url: URL) -> Int64? {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        // struct log2phys is packed (4 bytes, then two 8-byte numbers): in = how many bytes, from where; out = where.
        return withUnsafeTemporaryAllocation(byteCount: 24, alignment: 8) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.storeBytes(of: Int64(4096), toByteOffset: 4, as: Int64.self)
            guard fcntl(fd, F_LOG2PHYS_EXT, raw.baseAddress!) != -1 else { return nil }
            let at = raw.loadUnaligned(fromByteOffset: 12, as: Int64.self)
            return at > 0 ? at : nil
        }
    }
    /// The two files lie on the same blocks already. nil = not known.
    static func sameBlocks(_ a: URL, _ b: URL) -> Bool? {
        guard let one = place(a), let two = place(b) else { return nil }
        return one == two
    }

    /// `target` (named by the fingerprint of its bytes) becomes a clone of `source`. The clone is made beside it and its
    /// bytes are PROVEN against the fingerprint first; then the two change places in one step of the file system, so
    /// `target` always is a whole file with the right bytes. Anything unexpected leaves `target` as it is.
    /// `stop`: tests end the work here as a closed app would (nothing is tidied).
    static func share(_ target: URL, from source: URL, sha256: String, stop: ((Step) throws -> Void)? = nil) throws -> Result {
        guard let old = regular(target), let other = regular(source), old.st_size == other.st_size, old.st_dev == other.st_dev,
              old.st_nlink == 1, sameBlocks(target, source) == false else { return Result() }
        let temporary = target.deletingLastPathComponent().appendingPathComponent(prefix + UUID().uuidString)
        guard clonefile(source.path, temporary.path, UInt32(CLONE_NOFOLLOW)) == 0 else { return Result() }
        try stop?(.cloned)
        // The source may have changed since, or be damaged: only the fingerprint decides, read after the last change to the
        // clone (without its flags a file the system had compressed reads as empty).
        var times = [old.st_atimespec, old.st_mtimespec]
        _ = lchflags(temporary.path, 0)
        var ready = chmod(temporary.path, 0o600 | (old.st_mode & 0o777)) == 0
            && utimensat(AT_FDCWD, temporary.path, &times, AT_SYMLINK_NOFOLLOW) == 0
            && (try? BackendCloudBrainMemoryHash.file(temporary)) == sha256
        try stop?(.proven)
        if ready {
            ready = (try? BackendCloudBrainMemoryHash.synchronize(temporary)) != nil
                // Both must exist: a version whose 30 days ended meanwhile never comes back this way.
                && renamex_np(temporary.path, target.path, UInt32(RENAME_SWAP)) == 0
            if ready { try stop?(.swapped) }
        }
        unlink(temporary.path)
        return Result(shared: ready, read: Int64(old.st_size))
    }
    /// What a stopped step left beside the files (a clone, or the bytes a finished swap replaced).
    static func tidy(_ folder: URL, olderThan seconds: Double = 600) {
        let now = Date().timeIntervalSince1970
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
            let url = folder.appendingPathComponent(name)
            guard let info = regular(url), now - Double(info.st_ctimespec.tv_sec) >= seconds else { continue }
            unlink(url.path)
        }
    }
}

/// How far one small step went.
struct BackendCloudGiveBackStep: Sendable, Equatable {
    /// Copies that now share, or versions whose pieces left the database.
    var changed = 0
    /// Bytes given back (for a database: free for reuse until it is rewritten).
    var bytes: Int64 = 0
    /// Nothing is left of this part.
    var done = false
}
/// When a pass runs, and when new copies wait for it (times in milliseconds).
enum BackendCloudGiveBackRule {
    /// Rollback-journal rewrites keep today's temporary allowance, without its separate reserve.
    static func rewriteFits(file: Int64, free: Int64, reallyFreeDisk: Int64?) -> Bool {
        let live = file - free
        let needed = max(file + 2 * live, file + live)
        guard let reallyFreeDisk else { return false } // Unknown capacity refuses maintenance.
        return reallyFreeDisk >= needed
    }
    /// Below this the Mac cleans first and copies later.
    static let lowDisk: Int64 = 20_000_000_000
    /// How long a look at his folders may wait for the cleaning, at most (sending what is already copied never waits).
    static let looksWaitAtMost: Int64 = 30 * 60_000
    static func isLow(_ freeDisk: Int64?) -> Bool { freeDisk.map { $0 < lowDisk } ?? false }
    /// Once a day; once an hour while the disk is low. A clock that went back never holds it.
    static func isDue(last: Int64?, at: Int64, low: Bool) -> Bool {
        guard let last, at >= last else { return true }
        return at - last >= (low ? 3_600_000 : 86_400_000)
    }
    static func looksWait(low: Bool, finished: Bool, hurried: Bool, since: Int64, at: Int64) -> Bool {
        low && !finished && !hurried && at >= since && at - since < looksWaitAtMost
    }
}
/// The size of one step: bytes read to prove copies, and time.
struct BackendCloudGiveBackPace: Sendable {
    var read: Int64 = 64 << 20
    var seconds: Double = 1
    static let quiet = BackendCloudGiveBackPace()
    /// The disk is low: larger steps, so it is over soon.
    static let hurry = BackendCloudGiveBackPace(read: 256 << 20, seconds: 4)
}

extension BackendCloudBrainFilesDatabase {
    /// The file's size and how much of it are empty pages, in bytes.
    func space() throws -> (file: Int64, free: Int64) {
        func number(_ name: String) throws -> Int64 { try first("PRAGMA " + name)?.int(0) ?? 0 }
        let page = try number("page_size")
        return (try number("page_count") * page, try number("freelist_count") * page)
    }
    /// Rewrites the file without its empty pages when they are worth it (64 MB and a quarter of the file) and the disk
    /// has room for the rewrite above the 5 GB floor. SQLite keeps the old file whole until the new one is complete: a
    /// stop in the middle is undone at the next opening, by this build or an older one. Returns the bytes given back.
    func giveBackEmptyPages(freeDisk: Int64?, reallyFreeDisk: Int64?, smallest: Int64 = 64 << 20) throws -> Int64 {
        let before = try space()
        guard before.free >= smallest, before.free * 4 >= before.file,
              let freeDisk, freeDisk >= before.file + 2 * (before.file - before.free) + CloudSyncStaging().minimumFreeBytes,
              BackendCloudGiveBackRule.rewriteFits(file: before.file, free: before.free, reallyFreeDisk: reallyFreeDisk) else { return 0 }
        try exec("VACUUM")
        return max(0, before.file - (try space()).file)
    }
}

extension BackendCloudBrainFiles {
    private func note(_ key: String) throws -> Int64 { Int64(try database().first("SELECT value FROM control WHERE key=?", [.text(key)])?.text(0) ?? "") ?? 0 }
    private func setNote(_ key: String, _ value: Int64) throws {
        try database().run("INSERT OR REPLACE INTO control(key,value) VALUES (?,?)", [.text(key), .text(String(value))])
    }

    /// Lean engines (project folders): the retained copy of each current file shares its bytes with the file in the
    /// private copy (itself a clone of his file). An arrived file was written down once more here.
    func shareRetained(_ pace: BackendCloudGiveBackPace, stop: ((BackendCloudOneCopy.Step) throws -> Void)? = nil) throws -> BackendCloudGiveBackStep {
        guard lean else { return .init(done: true) }
        let db = try database(), until = Date().addingTimeInterval(pace.seconds)
        var step = BackendCloudGiveBackStep(), row = try note("oneCopyRow"), read: Int64 = 0
        if row == 0 {
            sharedThisPass = []
            BackendCloudOneCopy.tidy(stateRoot.appendingPathComponent("retained", isDirectory: true))
        }
        var roots: [String: URL] = [:]
        for source in sources { roots[source.sourceId] = source.root }
        paging: while true {
            let page = try db.rows("""
                SELECT rowid,source_id,path,raw_hash FROM files WHERE rowid>? AND archived=0 AND pending=0 AND raw_bytes>=? AND hash=raw_hash
                ORDER BY rowid LIMIT 256
                """, [.int(row), .int(BackendCloudOneCopy.smallest)])
            if page.isEmpty { step.done = true; break }
            for r in page {
                row = r.int(0)
                // Two files of his with the same bytes have one retained copy: it stays with the first of them.
                guard let root = roots[r.text(1)], Self.isHash(r.text(3)), sharedThisPass.insert(r.text(3)).inserted else { continue }
                let one = try BackendCloudOneCopy.share(retainedURL(r.text(3)), from: root.appendingPathComponent(r.text(2)), sha256: r.text(3), stop: stop)
                read += one.read
                if one.shared { step.changed += 1; step.bytes += one.read }
                if read >= pace.read || Date() >= until { break paging }
            }
            try Task.checkCancellation()
        }
        if step.done { sharedThisPass = [] }
        try setNote("oneCopyRow", step.done ? 0 : row)
        return step
    }

    /// Engines that are not lean (instruction files): what `applyPrepared` does for a lean one, for versions already put
    /// together and placed. A version's pieces go only when its retained copy is here and PROVEN by its fingerprint; and
    /// for a version that may still be sent from here again (the current one of a file, or held history), only when the
    /// very same records can be made from that copy. The rows stay, so a record sent again is still known and checked.
    func releasePlacedParts(_ pace: BackendCloudGiveBackPace, stop: (() throws -> Void)? = nil) throws -> BackendCloudGiveBackStep {
        let db = try database(), until = Date().addingTimeInterval(pace.seconds)
        var step = BackendCloudGiveBackStep(), row = try note("placedPartsRow"), read: Int64 = 0
        var proven: [String: Bool] = [:]
        while true {
            let page = try db.rows("""
                SELECT rowid,store_id,key,version,raw_hash,raw_bytes,parents,origin_device,created_at,project_id,root_id,source_id,relative,reason FROM resources
                WHERE rowid>? AND kind='put' AND status<>'waiting' ORDER BY rowid LIMIT 128
                """, [.int(row)])
            if page.isEmpty { step.done = true; break }
            var free: [(id: [DeckMemorySQL], keepsFirst: Bool)] = []
            for r in page {
                row = r.int(0)
                let id: [DeckMemorySQL] = [.text(r.text(1)), .text(r.text(2)), .text(r.text(3))], held = r.text(13) == "backlog_history"
                let parts = try db.rows("SELECT part,op_hash,length(body)+length(operation),length(body) FROM parts WHERE store_id=? AND key=? AND version=? AND kind='put' ORDER BY part", id)
                let bytes = parts.reduce(Int64(0)) { $0 + (held && $1.int(0) == 0 ? $1.int(3) : $1.int(2)) }
                guard bytes > 0, r.text(13) != "retained_waiting", Self.isHash(r.text(4)) else { continue }
                let hash = r.text(4), size = r.int(5)
                if proven[hash] == nil {
                    proven[hash] = (try? BackendCloudBrainMemoryHash.file(retainedURL(hash))) == hash
                    read += size
                }
                guard proven[hash] == true else { continue }
                let current = try db.first("SELECT 1 FROM files WHERE source_id=? AND path=? AND version=?", [.text(r.text(11)), .text(r.text(12)), .text(r.text(3))]) != nil
                if held || current {
                    let made = BackendCloudBrainFilesResource(sequence: 0, kind: .put, sourceId: r.text(11), relative: r.text(12), storeId: r.text(1), key: r.text(2),
                        version: r.text(3), parents: Self.strings(r.text(6)), createdAt: r.int(8), rawHash: hash, rawBytes: size, originDevice: r.text(7),
                        projectId: r.string(9), rootId: r.string(10), originalOperations: nil)
                    // A record that cannot be made again is a "no", never an end of the pass.
                    let same = (try? parts.enumerated().allSatisfy { index, part in
                        let (op, count) = try operation(made, index: index)
                        return try count == parts.count && Int(part.int(0)) == index && BackendCloudBrainMemoryHash.bytes(CloudWire.canonical(op)) == part.text(1)
                    }) == true
                    read += size
                    guard same else { continue }
                }
                free.append((id, held)); step.changed += 1; step.bytes += bytes
            }
            // One page, one write: all of its versions and the place reached, or none.
            try db.transaction {
                for one in free {
                    try db.run("UPDATE parts SET body=X'',operation=CASE WHEN ? AND part=0 THEN operation ELSE X'' END WHERE store_id=? AND key=? AND version=? AND kind='put'",
                               [.int(one.keepsFirst ? 1 : 0)] + one.id)
                }
                try stop?()
                try setNote("placedPartsRow", row)
            }
            if read >= pace.read || Date() >= until { return step }
            try Task.checkCancellation()
        }
        try setNote("placedPartsRow", 0)
        return step
    }

    /// `state.db` without its empty pages (see `giveBackEmptyPages`). The daily sweep remembers a row number of
    /// `resources`; a rewrite may number rows anew, so it is put aside first (0 = the next sweep keeps every arrival)
    /// and set to the same row afterwards.
    func compactState(freeDisk: Int64?, smallest: Int64 = 64 << 20,
                      reallyFreeDisk: @Sendable (URL) -> Int64? = CloudSyncStaging.volumeReallyFreeBytes) throws -> Int64 {
        let db = try database(), swept = try note("leanSweptRowid")
        let before = try db.space()
        guard before.free >= smallest, before.free * 4 >= before.file else { return 0 }
        let upTo = try db.first("SELECT COUNT(*) FROM resources WHERE rowid<=?", [.int(swept)])?.int(0) ?? 0
        if swept > 0 { try setNote("leanSweptRowid", 0) }
        // Put back whatever happens: a rewrite that did not run left the rows as they were.
        func restore() throws {
            guard swept > 0, upTo > 0 else { return }
            try setNote("leanSweptRowid", try db.first("SELECT rowid FROM resources ORDER BY rowid LIMIT 1 OFFSET ?", [.int(upTo - 1)])?.int(0) ?? 0)
        }
        do {
            let back = try db.giveBackEmptyPages(freeDisk: freeDisk,
                reallyFreeDisk: reallyFreeDisk(stateRoot.appendingPathComponent("state.db")), smallest: smallest)
            try restore()
            return back
        } catch { try? restore(); throw error }
    }
}

extension BackendCloudVersionKeeper {
    /// Kept versions and Bin items of one kind share their bytes with the file `source` names for the same fingerprint
    /// (the engine's retained copy). Dates, names and the versions themselves are not touched. `after` = the last
    /// fingerprint looked at; returns the next one.
    func shareContent(kind: String, after: String, source: (String) -> URL, _ pace: BackendCloudGiveBackPace,
                      stop: ((BackendCloudOneCopy.Step) throws -> Void)? = nil) throws -> (step: BackendCloudGiveBackStep, after: String) {
        let db = try database(), until = Date().addingTimeInterval(pace.seconds)
        var step = BackendCloudGiveBackStep(), after = after, read: Int64 = 0
        if after.isEmpty { BackendCloudOneCopy.tidy(root.appendingPathComponent(kind, isDirectory: true)) }
        while true {
            let page = try db.rows("""
                SELECT DISTINCT sha256 FROM (SELECT sha256 FROM versions WHERE kind=?1 AND sha256>?2 AND bytes>=?3
                    UNION SELECT sha256 FROM bin WHERE kind=?1 AND sha256>?2 AND bytes>=?3) ORDER BY sha256 LIMIT 256
                """, [.text(kind), .text(after), .int(BackendCloudOneCopy.smallest)]).map { $0.text(0) }
            if page.isEmpty { step.done = true; return (step, "") }
            for sha in page {
                after = sha
                guard Self.isSha(sha) else { continue }
                let one = try BackendCloudOneCopy.share(contentURL(kind: kind, sha256: sha), from: source(sha), sha256: sha, stop: stop)
                read += one.read
                if one.shared { step.changed += 1; step.bytes += one.read }
                if read >= pace.read || Date() >= until { return (step, after) }
            }
            try Task.checkCancellation()
        }
    }
}

extension BackendCloudFolder {
    /// Project folders, one small step per look (every 10 s): a whole pass once a day, once an hour while the disk is
    /// low. true = the disk is low and there is still something to give back, so this look makes no new copies yet.
    func giveDiskBack(at t: Int64, hurried: Bool) async -> Bool {
        guard profile.clonesCopies else { return false }
        let low = BackendCloudGiveBackRule.isLow(freeDisk())
        do {
            guard BackendCloudGiveBackRule.isDue(last: try control("diskBackAt").flatMap { Int64($0) }, at: t, low: low) else { return false }
            let since = try control("diskBackSince").flatMap { Int64($0) } ?? t
            if since == t { try setControl("diskBackSince", String(t)) }
            await enter()
            defer { leave() }
            let finished = try await diskBackStep(low ? .hurry : .quiet)
            if finished { try diskBackEnded(at: t) }
            return BackendCloudGiveBackRule.looksWait(low: low, finished: finished, hurried: hurried, since: since, at: t)
        } catch is CancellationError {
        } catch {
            // Said once; the next pass tries again.
            _ = CloudSyncDiagnostics.shared.report("space: " + profile.label, error)
            try? diskBackEnded(at: t)
        }
        return false
    }
    private func diskBackEnded(at t: Int64) throws {
        let back = try control("diskBackBytes").flatMap { Int64($0) } ?? 0
        if back > 0 { CloudSyncDiagnostics.shared.info("space: " + profile.label + ": " + String(format: "%.2f GB", Double(back) / 1e9) + " of second copies and empty space given back to the disk") }
        for key in ["diskBackBytes", "diskBackSince", "diskBackPart", "diskBackAfter"] { try setControl(key, nil) }
        try setControl("diskBackAt", String(t))
    }
    /// The parts of a pass in order; the place reached is kept, so a closed app goes on from there. true = all done.
    func diskBackStep(_ pace: BackendCloudGiveBackPace) async throws -> Bool {
        let engine = try core()
        var back: Int64 = 0, finished = false
        switch try control("diskBackPart") {
        case nil:
            let step = try await engine.shareRetained(pace)
            back = step.bytes
            if step.done { try setControl("diskBackPart", "kept") }
        case "kept":
            let retained = stateRoot.appendingPathComponent("engine/retained", isDirectory: true)
            let (step, after) = try keeper().shareContent(kind: profile.keeperKind, after: try control("diskBackAfter") ?? "", source: { retained.appendingPathComponent($0) }, pace)
            back = step.bytes
            try setControl("diskBackAfter", step.done ? nil : after)
            if step.done { try setControl("diskBackPart", "databases") }
        default:
            back = try await engine.compactState(freeDisk: freeDisk(), reallyFreeDisk: reallyFreeDisk)
            back += try state().giveBackEmptyPages(freeDisk: freeDisk(),
                reallyFreeDisk: reallyFreeDisk(stateRoot.appendingPathComponent("folder.db")))
            finished = true
        }
        if back > 0 { try setControl("diskBackBytes", String(back + (try control("diskBackBytes").flatMap { Int64($0) } ?? 0))) }
        return finished
    }
}

extension BackendCloudBootFiles {
    /// Instruction files, once a day: started by a look, then one small step a second on a background task of its own.
    func startDiskBack() {
        let last = (try? state().first("SELECT value FROM boot_meta WHERE key='disk-back'"))??.int(0) ?? 0, at = now()
        guard diskBackTask == nil, BackendCloudGiveBackRule.isDue(last: last == 0 ? nil : last, at: at, low: false) else { return }
        diskBackTask = Task(priority: .background) { [weak self] in
            var back: Int64 = 0
            while !Task.isCancelled, let step = await self?.diskBackStep() {
                back += step.bytes
                if step.done { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            await self?.diskBackEnded(back)
        }
    }
    func stopDiskBack() { diskBackTask?.cancel(); diskBackTask = nil }
    private func diskBackEnded(_ back: Int64) {
        guard !Task.isCancelled else { return }
        diskBackTask = nil
        if back > 0 { CloudSyncDiagnostics.shared.info("space: AI instruction files: " + String(format: "%.2f GB", Double(back) / 1e9) + " given back to the disk") }
    }
    /// One step; nil when it failed (said once, tried again tomorrow). The last one rewrites the database.
    func diskBackStep(reallyFreeDisk: @Sendable (URL) -> Int64? = CloudSyncStaging.volumeReallyFreeBytes) async -> BackendCloudGiveBackStep? {
        await enter()
        defer { leave() }
        do {
            let engine = try core()
            var step = try await engine.releasePlacedParts(.quiet)
            // What leaves the database is empty space first; it counts when the file is rewritten.
            step.bytes = 0
            guard step.done else { return step }
            step.bytes = try await engine.compactState(freeDisk: CloudSyncStaging.volumeFreeBytes(stateRoot), reallyFreeDisk: reallyFreeDisk)
            try state().run("INSERT OR REPLACE INTO boot_meta(key,value) VALUES ('disk-back',?)", [.int(now())])
            return step
        } catch is CancellationError { return nil } catch {
            _ = CloudSyncDiagnostics.shared.report("space: AI instruction files", error)
            _ = try? state().run("INSERT OR REPLACE INTO boot_meta(key,value) VALUES ('disk-back',?)", [.int(now())])
            return nil
        }
    }
}
