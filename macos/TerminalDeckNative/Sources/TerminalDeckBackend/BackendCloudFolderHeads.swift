import Foundation
import TerminalDeckNativeCore

extension BackendCloudBrainFiles {
    /// Every file's current version, its removal included, from this engine's records: the same files, versions and record
    /// ids `snapshotHeadPages` reads whole, without opening one of them. Files that are there come first, then removals.
    func currentHeads(sourceId: String, after: String?, limit: Int) throws -> (files: [CloudCurrentProjectFile], next: String?) {
        let db = try database()
        var removed = after?.hasPrefix("1") == true, path = after.map { String($0.dropFirst()) } ?? "", files: [CloudCurrentProjectFile] = []
        while true {
            let rows = try db.rows("SELECT path,key,version,created_at,raw_bytes,origin_device FROM files WHERE source_id=? AND path>? AND archived=? AND pending=0 ORDER BY path LIMIT ?",
                                   [.text(sourceId), .text(path), .int(removed ? 1 : 0), .int(Int64(limit - files.count))])
            files += rows.map { row in
                .init(key: CloudSyncBytes.hash(Data(row.text(1).utf8)), version: row.text(2), at: row.int(3), deviceId: row.text(5),
                      records: removed ? [BackendCloudBrainMemoryHash.operationId(row.text(2) + "\narchive")] : Self.recordIds(version: row.text(2), bytes: row.int(4)))
            }
            if files.count >= limit { return (files, (removed ? "1" : "0") + (rows.last?.text(0) ?? path)) }
            if removed { return (files, nil) }
            removed = true; path = ""
        }
    }
}

extension BackendCloudFolder: CloudProjectHeadSource {
    public func currentProjectFiles(after: String?, limit: Int) async throws -> (files: [CloudCurrentProjectFile], next: String?) {
        guard profile.domain == CloudFileKind.projectFolders.domain, limit > 0 else { throw CloudFailure.unsupportedFormat }
        return try await (try core()).currentHeads(sourceId: profile.sourceId, after: after, limit: limit)
    }

    /// The same files with their whole content. No list is made from this any more; the tests compare the two.
    public func currentProjectFilePages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
        guard profile.domain == CloudFileKind.projectFolders.domain else {
            return AsyncThrowingStream { $0.finish(throwing: CloudFailure.unsupportedFormat) }
        }
        do { return await (try core()).snapshotHeadPages(cut: cut) }
        catch { return AsyncThrowingStream { $0.finish(throwing: error) } }
    }

    public func applyCurrentProjectFiles(_ prepared: CloudPreparedImport,
                                        origin: CloudImportOrigin) async throws -> CloudImportReceipt {
        guard profile.domain == CloudFileKind.projectFolders.domain else { throw CloudFailure.unsupportedFormat }
        return try await applyPrepared(prepared, origin: origin, currentProjectHeads: true)
    }
}
