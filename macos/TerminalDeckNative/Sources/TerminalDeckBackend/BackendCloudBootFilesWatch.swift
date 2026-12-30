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

    /// Watches exactly these places. One that is new, or moved, counts as changed.
    func watch(_ places: [BackendCloudBootFilesPlace]) {
        let wanted = Dictionary(places.map { ($0.sourceId, $0) }, uniquingKeysWith: { first, _ in first })
        let held = lock.withLock { watched }
        for (id, one) in held where wanted[id] != one.place { one.watcher?.stop(); lock.withLock { watched[id] = nil; changed[id] = nil } }
        for (id, place) in wanted where held[id]?.place != place || held[id]?.watcher == nil {
            // The path as the disk names it: events carry real paths.
            guard let real = realpath(place.root.path, nil) else { continue }
            let base = String(cString: real); free(real)
            let watcher = DeckMemoryWatcher(root: base) { [weak self] paths, lost in self?.note(id, base: base, paths: paths, lost: lost) }
            lock.withLock { watched[id] = Watched(place: place, base: base, watcher: watcher); changed[id] = .now }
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
        lock.withLock { if found.rawValue > (changed[id]?.rawValue ?? 0) { changed[id] = found } }
    }
    /// nil: nothing that travels. Compared without capitals: a name in other capitals is a change of the listed one.
    static func counts(_ path: String, base: String, kind: CloudBootFilesPlaceKind) -> Changed? {
        guard path != base else { return .now }
        guard path.hasPrefix(base + "/") else { return nil }
        let relative = String(path.dropFirst(base.count + 1)), lower = relative.lowercased()
        let files = CloudBootFilesRules.files(kind) + CloudBootFilesRules.setupFiles(kind), folders = CloudBootFilesRules.folders(kind)
        // A listed file or folder, something in a listed folder, or a folder above one (it was moved or removed whole).
        let hit = files.contains { $0.lowercased() == lower || $0.lowercased().hasPrefix(lower + "/") }
            || folders.contains { let one = $0.lowercased(); return one == lower || lower.hasPrefix(one + "/") || one.hasPrefix(lower + "/") }
        guard hit else { return nil }
        return CloudBootFilesRules.privateWork(kind: kind, relative: relative) ? .atWork : .now
    }
    /// Events already on their way are taken in first.
    func flush() { for one in lock.withLock({ Array(watched.values) }) { one.watcher?.flush() } }
    func isWatched(_ id: String) -> Bool { lock.withLock { watched[id]?.watcher != nil } }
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
