import Darwin
import Foundation
import TerminalDeckNativeCore

/// 15 Dec 2026 (MacBook, 0.23.6.9; notes/review-20261212/final2/SYNC-CPU.md): what this Mac already found out about each
/// AI instruction file. Every look read, hashed and checked for passwords all 26,860 files (1.18 GB) again, several times
/// per look, so the app never rested and each step of the sync waited for a look.
///
/// An UNCHANGED file keeps its answer. Unchanged = the same file on the same disk with the same size, the same modified
/// time AND the same change time. The change time is the disk's own: no program can set it back, so an edit that keeps the
/// size and puts the modified time back is still seen. A new or changed file is always read and checked; a file that
/// changed in the last two seconds is not remembered (a second edit in the same moment could look the same).
///
/// The answers belong to one set of rules (`rules`): another build of the app or another secret pattern drops them all,
/// and every file is read and checked once more. Only a file's fingerprint and yes/no answers are kept, never its text.
final class BackendCloudBootFilesLooks {
    /// The file as the disk describes it.
    struct Stamp: Equatable, Sendable {
        let device: Int64, inode: Int64, size: Int64, modified: Int64, changed: Int64
        init(device: Int64, inode: Int64, size: Int64, modified: Int64, changed: Int64) {
            self.device = device; self.inode = inode; self.size = size; self.modified = modified; self.changed = changed
        }
        init(_ info: stat) {
            func nanoseconds(_ time: timespec) -> Int64 { Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec) }
            self.init(device: Int64(info.st_dev), inode: Int64(bitPattern: UInt64(info.st_ino)), size: Int64(info.st_size),
                      modified: nanoseconds(info.st_mtimespec), changed: nanoseconds(info.st_ctimespec))
        }
    }
    struct Verdict: Equatable, Sendable {
        let stamp: Stamp
        /// The bytes' fingerprint; empty when the file does not travel (not text, or it holds a password or key).
        let hash: String
        /// `CloudBootFilesRules.acceptsContent`.
        let accepted: Bool
        /// Whether the text holds a password, key or token. nil = its path was not one that is checked: never read as "no".
        let secret: Bool?
        var travels: Bool { accepted && secret != true }
    }
    /// One walk over one folder: what was known before, and what this walk found.
    final class Pass {
        fileprivate let place: String
        fileprivate let before: [String: Verdict]
        fileprivate var after: [String: Verdict] = [:]
        fileprivate let settled: Int64
        fileprivate init(place: String, before: [String: Verdict], settled: Int64) { self.place = place; self.before = before; self.settled = settled }

        /// Whether this path had an answer at an earlier look (made with these same rules): the path itself is allowed.
        func has(_ relative: String) -> Bool { before[relative] != nil }
        /// The earlier answer for the file that stands under this name now, when it is still the same file. nil: read it.
        func known(_ folder: Int32, _ name: String, relative: String, kind: CloudBootFilesPlaceKind) -> Verdict? {
            guard let held = before[relative] else { return nil }
            var info = stat()
            // The same conditions as a read (`BackendCloudBootFilesDisk.read`): a plain file with one name, never a link.
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG, BackendCloudBootFilesDisk.oneName(info),
                  Stamp(info) == held.stamp else { return nil }
            if held.accepted, held.secret == nil, CloudBootFilesRules.secretChecked(kind: kind, relative: relative)
                || CloudBootFilesRules.privateWork(kind: kind, relative: relative) { return nil }
            after[relative] = held
            return held
        }
        func learned(_ relative: String, _ verdict: Verdict) {
            guard verdict.stamp.changed < settled else { return }
            after[relative] = verdict
        }
    }

    private let database: BackendCloudBrainFilesDatabase
    private var places: [String: [String: Verdict]] = [:]
    private var said = false
    /// How long a file must have stood still before its answer is kept. Tests set 0.
    var settleNanoseconds: Int64 = 2_000_000_000

    /// What the answers were made with: the app's build and every secret pattern. Raise the first word when a rule that
    /// the patterns do not show (also one about paths, `CloudBootFilesRules.refusal`) changes inside one build.
    static let rules: String = {
        let app = ["CFBundleShortVersionString", "CFBundleVersion"].map { Bundle.main.infoDictionary?[$0] as? String ?? "" }
        let patterns = BackendSharedRedact.compiledRules.map { String($0.options.rawValue) + " " + $0.pattern }
        return BackendCloudBrainMemoryHash.bytes(Data((["looks-5-values-that-look-like-keys"] + app + patterns).joined(separator: "\n").utf8))
    }()

    init(database: BackendCloudBrainFilesDatabase, rules: String = BackendCloudBootFilesLooks.rules) throws {
        self.database = database
        try database.exec("""
            CREATE TABLE IF NOT EXISTS boot_looks(place TEXT NOT NULL, path TEXT NOT NULL, device INTEGER NOT NULL, inode INTEGER NOT NULL,
                size INTEGER NOT NULL, modified INTEGER NOT NULL, changed INTEGER NOT NULL, hash TEXT NOT NULL, accepted INTEGER NOT NULL,
                secret INTEGER, PRIMARY KEY(place, path)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS boot_looks_rules(one INTEGER PRIMARY KEY, rules TEXT NOT NULL);
            """)
        guard try database.first("SELECT rules FROM boot_looks_rules WHERE one=1")?.string(0) != rules else { return }
        try database.transaction {
            try database.run("DELETE FROM boot_looks")
            try database.run("INSERT OR REPLACE INTO boot_looks_rules(one,rules) VALUES (1,?)", [.text(rules)])
        }
    }

    static func place(_ root: URL, _ kind: CloudBootFilesPlaceKind) -> String {
        String(BackendCloudBrainMemoryHash.bytes(Data((kind.rawValue + "\n" + root.path).utf8)).prefix(16))
    }
    private func load(_ place: String) -> [String: Verdict] {
        if let held = places[place] { return held }
        var found: [String: Verdict] = [:]
        do {
            for row in try database.rows("SELECT path,device,inode,size,modified,changed,hash,accepted,secret FROM boot_looks WHERE place=?", [.text(place)]) {
                found[row.text(0)] = Verdict(stamp: .init(device: row.int(1), inode: row.int(2), size: row.int(3), modified: row.int(4), changed: row.int(5)),
                                             hash: row.text(6), accepted: row.int(7) == 1, secret: row.isNull(8) ? nil : row.int(8) == 1)
            }
        } catch { found = [:]; report(error) }
        places[place] = found
        return found
    }
    func begin(_ root: URL, _ kind: CloudBootFilesPlaceKind) -> Pass {
        var time = timespec()
        clock_gettime(CLOCK_REALTIME, &time)
        let place = Self.place(root, kind)
        return Pass(place: place, before: load(place),
                    settled: Int64(time.tv_sec) &* 1_000_000_000 &+ Int64(time.tv_nsec) &- settleNanoseconds)
    }
    /// `whole`: the walk could read everything. Otherwise what it did not reach keeps its earlier answer.
    func end(_ pass: Pass, whole: Bool) {
        let before = pass.before
        let next = whole ? pass.after : before.merging(pass.after) { _, new in new }
        places[pass.place] = next
        let changed = pass.after.filter { before[$0.key] != $0.value }
        let gone = whole ? before.keys.filter { next[$0] == nil } : []
        guard !changed.isEmpty || !gone.isEmpty else { return }
        do {
            try database.transaction {
                for path in gone { try database.run("DELETE FROM boot_looks WHERE place=? AND path=?", [.text(pass.place), .text(path)]) }
                for (path, verdict) in changed {
                    try database.run("INSERT OR REPLACE INTO boot_looks(place,path,device,inode,size,modified,changed,hash,accepted,secret) VALUES (?,?,?,?,?,?,?,?,?,?)",
                        [.text(pass.place), .text(path), .int(verdict.stamp.device), .int(verdict.stamp.inode), .int(verdict.stamp.size),
                         .int(verdict.stamp.modified), .int(verdict.stamp.changed), .text(verdict.hash), .int(verdict.accepted ? 1 : 0),
                         verdict.secret.map { DeckMemorySQL.int($0 ? 1 : 0) } ?? DeckMemorySQL.null])
                }
            }
        } catch { report(error) }
    }
    /// Every answer kept for one folder, by path.
    func answers(_ root: URL, _ kind: CloudBootFilesPlaceKind) -> [String: Verdict] { load(Self.place(root, kind)) }
    /// The answer, when the file is still the same one at this moment; nil when it changed or is gone.
    static func current(_ held: Verdict?, root: URL, relative: String) -> Verdict? {
        guard let held else { return nil }
        var info = stat()
        guard lstat(root.path + "/" + relative, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, BackendCloudBootFilesDisk.oneName(info),
              Stamp(info) == held.stamp else { return nil }
        return held
    }
    /// The answers are only a saving: without the table the files are read again after the next start. Said once.
    private func report(_ error: any Error) {
        guard !said else { return }
        said = true
        CloudSyncDiagnostics.shared.info("ai files: what the look found could not be kept (" + CloudSyncDiagnostics.kind(error)
            + "); the files are read again after the next start")
    }
}
