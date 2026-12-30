import Foundation
import TerminalDeckNativeCore

// Cloud gives space back (step 2, the Mac half): what a project folder's owner knows about its versions.
// (a) A file still exactly as last agreed with the Cloud counts as not edited, also when versions in between are missing.
// (b) The versions of each project file, newest first, for the list of packs that may go (`CloudSpaceNames.swift`).

extension BackendCloudBrainFiles {
    /// How the arriving version's chain relates to some bytes: it holds them, it ends at a version that is not held here
    /// at all (cleared in the Cloud, or not read yet), or it is known to the end without them.
    enum Chain: Equatable { case holds, broken, apart }
    func chain(sourceId: String, relative: String, from versions: [String], rawHash: String) throws -> Chain {
        let db = try database()
        var queue = versions, seen = Set<String>(), broken = false
        while let version = queue.popLast() {
            guard seen.insert(version).inserted else { continue }
            // As `descends`: a bounded walk. Not walked to the end is not known: never "broken".
            guard seen.count <= 512 else { return .apart }
            let rows = try db.rows("""
                SELECT raw_hash,parents,kind FROM journal WHERE source_id=? AND path=? AND version=?
                UNION ALL SELECT raw_hash,parents,kind FROM resources WHERE source_id=? AND relative=? AND version=?
                """, [.text(sourceId), .text(relative), .text(version), .text(sourceId), .text(relative), .text(version)])
            if rows.isEmpty { broken = true }
            // A removal in the chain ends it, as in `descends`.
            for row in rows where row.text(2) == "put" {
                if row.text(0) == rawHash { return .holds }
                queue += Self.strings(row.text(1))
            }
        }
        return broken ? .broken : .apart
    }

    struct AgreedVersion: Sendable, Equatable {
        let version: String
        let createdAt: Int64
        /// The records that must be in the Cloud before these bytes count as agreed; empty for a version that came from there.
        let records: [String]
    }
    /// The version whose bytes these are. This Mac's own latest record of the path decides when it holds them: an edit
    /// made here that is not in the Cloud yet must never pass for an agreed file because the same bytes once arrived.
    func agreedVersion(sourceId: String, relative: String, rawHash: String) throws -> AgreedVersion? {
        if let own = try database().first("SELECT kind,raw_hash,version,created_at,raw_bytes FROM journal WHERE source_id=? AND path=? ORDER BY seq DESC LIMIT 1",
            [.text(sourceId), .text(relative)]), own.text(0) == "put", own.text(1) == rawHash {
            return .init(version: own.text(2), createdAt: own.int(3), records: Self.recordIds(version: own.text(2), bytes: own.int(4)))
        }
        return try arrivedVersion(sourceId: sourceId, relative: relative, rawHash: rawHash).map {
            .init(version: $0.version, createdAt: $0.createdAt, records: [])
        }
    }
    /// The ids of a version's records, as `operation(_:index:)` makes them.
    static func recordIds(version: String, bytes: Int64) -> [String] {
        let size = Int64(CloudBrainFilesFormat.partBytes)
        return (0..<max(1, (max(0, bytes) + size - 1) / size)).map { BackendCloudBrainMemoryHash.operationId(version + "\n" + String($0)) }
    }

    /// The files of a source with more than their current version here, in path order, every version from the newest to
    /// the oldest. A removed file is never among them: its last content stays in the Cloud. A file whose current version
    /// is not the newest by time, or with two versions of the same time, is `nil`: its order is not certain. So is one whose
    /// current version another version here was made from (a computer whose clock ran far ahead).
    func versionsByFile(sourceId: String, after: String?, limit: Int) throws -> [(path: String, versions: [[String]]?)] {
        let db = try database()
        let files = try db.rows("""
            SELECT f.path,f.version FROM files f WHERE f.source_id=? AND f.path>? AND f.archived=0 AND f.pending=0 AND (
              EXISTS (SELECT 1 FROM journal j WHERE j.source_id=f.source_id AND j.path=f.path AND j.kind='put' AND j.version<>f.version)
              OR EXISTS (SELECT 1 FROM resources r WHERE r.source_id=f.source_id AND r.relative=f.path AND r.kind='put' AND r.version<>f.version))
            ORDER BY f.path LIMIT ?
            """, [.text(sourceId), .text(after ?? ""), .int(Int64(limit))])
        return try files.map { file in
            var seen = Set<String>(), versions: [(id: String, at: Int64, bytes: Int64)] = [], parents = Set<String>()
            for row in try db.rows("""
                SELECT version,created_at,raw_bytes,parents,kind FROM journal WHERE source_id=? AND path=?
                UNION ALL SELECT version,created_at,raw_bytes,parents,kind FROM resources WHERE source_id=? AND relative=?
                """, [.text(sourceId), .text(file.text(0)), .text(sourceId), .text(file.text(0))]) {
                parents.formUnion(Self.strings(row.text(3)))
                if row.text(4) == "put", seen.insert(row.text(0)).inserted { versions.append((row.text(0), row.int(1), row.int(2))) }
            }
            versions.sort { $0.at > $1.at }
            guard versions.first?.id == file.text(1), !parents.contains(file.text(1)), Set(versions.map(\.at)).count == versions.count else { return (file.text(0), nil) }
            return (file.text(0), versions.map { Self.recordIds(version: $0.id, bytes: $0.bytes) })
        }
    }
}

extension BackendCloudFolder {
    /// (a) His file still has the bytes last agreed with the Cloud, and the arriving version's chain is broken here (the
    /// versions in between were cleared, or are not read yet). It is not edited when the version he holds is in the
    /// Cloud for certain and is not newer than the arriving one. Any doubt: false, and the ordinary rule for a file
    /// changed on both sides decides (both are kept). His bytes are kept 30 days either way.
    func unchangedAcrossGap(_ path: String, arrived: BackendCloudBrainFiles.VersionInfo, localHash: String,
                            engine: BackendCloudBrainFiles) async throws -> Bool {
        guard !arrived.parents.isEmpty,
              try await engine.chain(sourceId: profile.sourceId, relative: path, from: arrived.parents, rawHash: localHash) == .broken,
              let agreed = try await engine.agreedVersion(sourceId: profile.sourceId, relative: path, rawHash: localHash),
              agreed.version != arrived.version, agreed.createdAt <= arrived.createdAt else { return false }
        guard !agreed.records.isEmpty else { return true }
        guard let outbox else { return false }
        for record in agreed.records where try await outbox.cloudReceipt(operationId: record) == nil { return false }
        return true
    }
}

extension BackendCloudFolder: CloudSpaceSource {
    /// (b) A file with anything still on its way here (held history, an arrival or a removal not placed yet) is left out.
    public func replacedProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudSpaceFile], next: String?) {
        guard profile.domain == CloudFileKind.projectFolders.domain, limit > 0 else { throw CloudFailure.unsupportedFormat }
        let page = try await (try core()).versionsByFile(sourceId: profile.sourceId, after: after, limit: limit)
        let db = try state()
        let files = try page.compactMap { file -> CloudSpaceFile? in
            guard let versions = file.versions, try db.first("""
                SELECT 1 FROM folder_history WHERE path=?1 UNION ALL SELECT 1 FROM folder_arrived WHERE path=?1
                UNION ALL SELECT 1 FROM folder_arrived_versions WHERE path=?1 UNION ALL SELECT 1 FROM file_delete_heads WHERE place=?1
                UNION ALL SELECT 1 FROM file_delete_applying WHERE place=?1 LIMIT 1
                """, [.text(file.path)]) == nil else { return nil }
            return .init(versions: versions)
        }
        return (files, page.count == limit ? page.last?.path : nil)
    }
}
