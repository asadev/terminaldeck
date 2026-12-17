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
}
