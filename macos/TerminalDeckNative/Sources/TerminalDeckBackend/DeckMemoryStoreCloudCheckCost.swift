import Foundation
import TerminalDeckNativeCore

struct DeckMemoryCloudProjectCheck: Hashable, Sendable {
    let project: String
    let origin: String
}

struct DeckMemoryCloudCheckStamp: Equatable, Sendable {
    let root: URL
    let account: URL?
    let changes: Int64
    let mainVersion: Int64
    let cloudVersion: Int64?
    let resolver: Int
    let folders: [DeckMemoryFileStamp?]
    let targets: [DeckMemoryCloudProjectCheck: String]
    let files: [String: DeckMemoryFileStamp?]
    let captureLost: Bool
}

extension DeckMemoryStore {
    /// Progress asks every 2–10 seconds, even when memory did not change. A cached answer is tied to database writes
    /// (including another connection), project placement answers and the active-context files it actually checked.
    /// Ordinary notes never need a second readiness walk just because the page asks again.
    func cloudCheckStamp() throws -> DeckMemoryCloudCheckStamp {
        var targets: [DeckMemoryCloudProjectCheck: String] = [:]
        for item in Array(cloudCheckedProjects) {
            let target = try cloudProjectPlacement(item.project, origin: item.origin)
            targets[item] = target.map { ($0.archived ? "archive/" : "projects/") + $0.id } ?? "waiting"
        }
        var files: [String: DeckMemoryFileStamp?] = [:]
        for path in cloudReadinessFiles { files.updateValue(DeckMemoryFiles.fingerprint(root.appendingPathComponent(path)), forKey: path) }
        return try .init(root: root, account: cloudStateRoot, changes: db.first("SELECT total_changes()")?.int(0) ?? 0,
                         mainVersion: db.first("PRAGMA main.data_version")?.int(0) ?? 0,
                         cloudVersion: cloudAttached() ? db.first("PRAGMA cloud.data_version")?.int(0) : nil,
                         resolver: cloudResolverGeneration,
                         folders: ["projects", "archive/projects"].map { DeckMemoryLeanProjectsCache.directoryStamp(root.appendingPathComponent($0)) },
                         targets: targets, files: files, captureLost: cloudCaptureLost || db.captureLost != nil)
    }

    /// Idle load (31 Dec): what the progress line needs of memory. It asks every few seconds for as long as anything waits to
    /// go up; every note and every place in the Bin was read again each time. The answer stands while neither database, nor
    /// the Bin's, nor a file the check rests on changed; ten minutes at most, for a file he moved by hand.
    func cloudPlacementNumbers() throws -> (here: Int, coming: Int, missing: Int, verified: Bool) {
        let time = now()
        let binFile = cloudStateRoot.map { BackendCloudVersionKeeper.root(besideStateRoot: $0).appendingPathComponent("versions.sqlite") }
        func bin() -> DeckMemoryFileStamp? {
            guard let binFile else { return nil }
            return DeckMemoryFiles.fingerprint(binFile)
        }
        let before = try cloudCheckStamp(), binBefore = bin()
        if let kept = cloudPlacementKept, kept.stamp == before, kept.bin == binBefore, abs(time.timeIntervalSince(kept.at)) < 600 { return kept.numbers }
        cloudPlacementReads += 1
        let page = try cloudPageRead(withTitles: false, includeBin: false)
        // Readiness only decides whether this subset is still being checked. An unreadable answer is "checking",
        // never done, and never hides the notes that are on this Mac's disk.
        let verified = (try? cloudMemoryReadiness())?.verified == true
        let here: Int = page.here.values.reduce(0, +), coming: Int = page.arriving.values.reduce(0, +), missing: Int = page.missing.values.reduce(0, +)
        let numbers = (here: here, coming: coming, missing: missing, verified: verified)
        let after = try cloudCheckStamp(), binAfter = bin()
        cloudPlacementKept = nil
        if before == after, binBefore == binAfter { cloudPlacementKept = (stamp: after, bin: binAfter, at: time, numbers: numbers) }
        return numbers
    }
}
