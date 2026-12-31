import Darwin
import Foundation
import TerminalDeckNativeCore

/// 25 Dec 2026 (his Mac mini): every time he came to the app, all AI instruction files of all projects and accounts were
/// looked at again: 20 s of work at 100 to 250 %, with nothing changed. File events now say which folder needs a look.
///
/// Only paths that travel count (the files and folders `CloudBootFilesRules` lists). What an AI writes all day while it
/// works (`privateWork`: plans, tasks, file history) makes its folder due at the slow pace, every other change at once.
/// An event that says "I lost count" makes its folder due at once.
final class BackendCloudBootFilesWatch: @unchecked Sendable {
    enum Changed: Int { case atWork = 1, now }
    private struct Watched { let place: BackendCloudBootFilesPlace, base: String, watcher: DeckMemoryWatcher? }
    private let lock = NSLock()
    private var watched: [String: Watched] = [:]
    private var changed: [String: Changed] = [:]
    /// How many changes of each sort a place has had. Unlike `changed`, no look takes them away: two equal answers mean that
    /// nothing was reported between them.
    struct Moves: Equatable { var now = 0, atWork = 0 }
    private var moves: [String: Moves] = [:]

    /// Watches exactly these places. One that is new, or moved, counts as changed.
    func watch(_ places: [BackendCloudBootFilesPlace]) {
        let wanted = Dictionary(places.map { ($0.sourceId, $0) }, uniquingKeysWith: { first, _ in first })
        let held = lock.withLock { watched }
        for (id, one) in held where wanted[id] != one.place { one.watcher?.stop(); lock.withLock { watched[id] = nil; changed[id] = nil } }
        for (id, place) in wanted where held[id]?.place != place || held[id]?.watcher == nil {
            // The path as the disk names it: events carry real paths.
            guard let real = realpath(place.root.path, nil) else { continue }
            let base = String(cString: real); free(real)
            let watcher = DeckMemoryWatcher(root: base, leaving: Self.busy(place.kind)) { [weak self] paths, lost in self?.note(id, base: base, paths: paths, lost: lost) }
            lock.withLock { watched[id] = Watched(place: place, base: base, watcher: watcher); changed[id] = .now; moves[id, default: .init()].now += 1 }
        }
    }
    func note(_ id: String, base: String, paths: [String], lost: Bool) {
        guard let place = lock.withLock({ watched[id]?.place }) else { return }
        var found: Changed? = lost ? .now : nil
        for path in paths where found != .now {
            guard let one = Self.counts(path, base: base, kind: place.kind) else { continue }
            if one.rawValue > (found?.rawValue ?? 0) { found = one }
        }
        guard let found else { return }
        lock.withLock {
            if found.rawValue > (changed[id]?.rawValue ?? 0) { changed[id] = found }
            if found == .now { moves[id, default: .init()].now += 1 } else { moves[id, default: .init()].atWork += 1 }
        }
    }
    /// What travels of each kind of place, in small letters: the files, the folders, and the first name of each (31 Dec: most
    /// events are of something else, a transcript an AI writes to all day, and end at the first name).
    private static let listed: [CloudBootFilesPlaceKind: (files: [String], folders: [String], tops: Set<String>)] = Dictionary(uniqueKeysWithValues: CloudBootFilesPlaceKind.allCases.map { kind in
        let files = (CloudBootFilesRules.files(kind) + CloudBootFilesRules.setupFiles(kind)).map { $0.lowercased() }, folders = CloudBootFilesRules.folders(kind).map { $0.lowercased() }
        return (kind, (files, folders, Set((files + folders).map { String($0.prefix { $0 != "/" }) })))
    })
    /// What an AI or a build writes all day directly in such a place, none of it listed: macOS is asked to report nothing of it.
    static func busy(_ kind: CloudBootFilesPlaceKind) -> [String] {
        switch kind {
        case .project: return CloudProjectFoldersRules.busyFolders
        case .claude: return ["projects", "todos", "debug", "shell-snapshots", "session-env", "statsig", "telemetry", "cache"]
        case .codex: return ["sessions", "archived_sessions", "log", "tmp", ".tmp", "cache", "shell_snapshots", "sqlite"]
        case .gemini: return ["tmp", "history", "cache"]
        case .agents: return []
        }
    }
    /// nil: nothing that travels. Compared without capitals: a name in other capitals is a change of the listed one.
    static func counts(_ path: String, base: String, kind: CloudBootFilesPlaceKind) -> Changed? {
        guard path != base else { return .now }
        let relative: String
        if path.utf8.starts(with: base.utf8), path.utf8.dropFirst(base.utf8.count).first == UInt8(ascii: "/") {
            relative = String(Substring(path.utf8.dropFirst(base.utf8.count + 1)))
        } else {
            guard path.hasPrefix(base + "/") else { return nil }
            relative = String(path.dropFirst(base.count + 1))
        }
        guard let listed = Self.listed[kind], listed.tops.contains(relative.prefix { $0 != "/" }.lowercased()) else { return nil }
        let lower = relative.lowercased()
        // A listed file or folder, something in a listed folder, or a folder above one (it was moved or removed whole).
        let hit = listed.files.contains { $0 == lower || $0.hasPrefix(lower + "/") }
            || listed.folders.contains { one in one == lower || lower.hasPrefix(one + "/") || one.hasPrefix(lower + "/") }
        guard hit else { return nil }
        return CloudBootFilesRules.privateWork(kind: kind, relative: relative) ? .atWork : .now
    }
    /// Events already on their way are taken in first.
    func flush() { for one in lock.withLock({ Array(watched.values) }) { one.watcher?.flush() } }
    func isWatched(_ id: String) -> Bool { lock.withLock { watched[id]?.watcher != nil } }
    /// nil: no events come for this place, so nothing can be said about it.
    func moves(_ id: String) -> Moves? { lock.withLock { watched[id]?.watcher == nil ? nil : moves[id] } }
    func state(_ id: String) -> Changed? { lock.withLock { changed[id] } }
    /// Taken BEFORE the look, so a change made during it counts again.
    func take(_ id: String) -> Changed? { lock.withLock { changed.removeValue(forKey: id) } }
    func putBack(_ id: String, _ state: Changed) { lock.withLock { if state.rawValue > (changed[id]?.rawValue ?? 0) { changed[id] = state } } }
    func stop() {
        let all = lock.withLock { let all = Array(watched.values); watched = [:]; changed = [:]; return all }
        for one in all { one.watcher?.stop() }
    }
}

extension BackendCloudBootFiles {
    /// The last look at one place. `rest`: everything in it was in step, nothing waited and nothing was missing (a file marked
    /// "Not on this Mac" is not missing).
    /// `left`: what that look could not bring in step (a file that is "Only on this Mac", one that waits for his yes, one that
    /// cannot be read). 30 Dec: one such file kept its place from ever resting: six whole looks an hour for as long as it
    /// was there. A look that leaves the same as the one before it changes nothing, so the place rests: an event, an
    /// arrival or the hourly look asks for it again.
    struct Looked { let place: BackendCloudBootFilesPlace, at: Int64, rest: Bool, left: Set<String> }
    /// The shortest time between two looks at a place that no event asks for at once.
    static let calmGap: Int64 = 600_000
    /// The net: every place is looked at whole once an hour, whatever the events said. 30 Dec: it was once a day, but macOS does
    /// not always report a removal inside `~/Terminal Deck`, and a removed CLAUDE.md went unnoticed that long.
    static let netGap: Int64 = 3_600_000

    /// The app: file events decide which places a look visits. Without it every look visits all of them, as before.
    public func watchPlaces() { if watch == nil { watch = BackendCloudBootFilesWatch() } }

    func placeDue(_ place: BackendCloudBootFilesPlace, at: Int64) -> Bool {
        guard let watch, let last = looked[place.sourceId], last.place == place, rootAvailable(place) else { return true }
        // The service's clock may step a little either way.
        let gone = abs(at - last.at)
        if gone >= Self.netGap { return true }
        guard watch.isWatched(place.sourceId) else { return gone >= Self.calmGap }
        switch watch.state(place.sourceId) {
        case .now: return true
        case .atWork: return gone >= Self.calmGap
        case nil: return !last.rest && gone >= Self.calmGap
        }
    }
    /// Idle load (31 Dec): the sync core asks "what do you hold" after every arrival and every look at the code, and each time
    /// all AI folders were walked whole for the same few numbers. What the last walk of a place counted is the answer until
    /// something in it changed; an AI's own work counts anew after ten minutes and everything after an hour, as in `placeDue`.
    struct Counted {
        let place: BackendCloudBootFilesPlace, skipSetup: Bool, moves: BackendCloudBootFilesWatch.Moves, at: Int64
        let items: Int, bytes: Int64, gaps: [String], exclusions: [String]
    }
    /// `moves`: read BEFORE the walk, so a change made during it counts. A walk that could not read everything is not kept.
    func keepCount(_ place: BackendCloudBootFilesPlace, _ walk: BackendCloudBootFilesDisk.Walk, moves: BackendCloudBootFilesWatch.Moves?) {
        guard let moves, walk.reliable else { counted[place.sourceId] = nil; return }
        counted[place.sourceId] = .init(place: place, skipSetup: settingsManaged, moves: moves, at: now(), items: walk.files.count, bytes: walk.bytes,
                                        gaps: Self.gapLines(walk), exclusions: Self.exclusionLines(walk))
    }
    func keptCount(_ place: BackendCloudBootFilesPlace) -> Counted? {
        guard let held = counted[place.sourceId], held.place == place, held.skipSetup == settingsManaged,
              let moves = watch?.moves(place.sourceId), moves.now == held.moves.now else { return nil }
        let gone = abs(now() - held.at)
        guard gone < Self.netGap, moves.atWork == held.moves.atWork || gone < Self.calmGap, rootAvailable(place) else { return nil }
        return held
    }
    /// Nobody came to the app: has a place waited for its hourly look? Compares times only, no file and no event is read.
    public func netIsDue() -> Bool {
        guard watch != nil else { return false }
        let at = now()
        return order.contains { id in looked[id].map { abs(at - $0.at) >= Self.netGap } ?? false }
    }
    /// He came to the app: is there anything to look at? Also yes once in ten minutes, for what else that look sets going
    /// (projects and memory that wait). Costs no file.
    public func lookIsDue() -> Bool {
        guard let watch else { return true }
        watch.flush()
        let at = now()
        guard order.contains(where: { id in places[id].map { placeDue($0, at: at) } ?? false }) || frontLookAt.map({ abs(at - $0) >= Self.calmGap }) ?? true
        else { return false }
        frontLookAt = at
        return true
    }
}
