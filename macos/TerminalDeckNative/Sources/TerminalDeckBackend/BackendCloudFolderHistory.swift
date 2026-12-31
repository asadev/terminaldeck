import Foundation
import TerminalDeckNativeCore

extension BackendCloudFolder {
    /// A selected current head remains a boundary while older authenticated
    /// packages are retained later, including after this owner is reopened.
    /// `decided`: the order of events chose it (`playedProjectHead`), whatever its time.
    func rememberCurrentProjectHead(_ item: Incoming, signer: String, decided: Bool = false) throws {
        let db = try state()
        if !decided, let previous = try db.first("SELECT version,at,origin FROM folder_current_project_heads WHERE path=?", [.text(item.relative)]) {
            if previous.text(0) == item.version { return }
            let pick = CloudBootFilesRules.newestInstructionFile(
                local: .init(at: previous.int(1), device: previous.text(2)),
                arrived: .init(at: item.operation.createdAt, device: item.operation.originDevice), now: now())
            if pick == .local { return }
        }
        try db.run("INSERT OR REPLACE INTO folder_current_project_heads(path,version,at,origin,signer) VALUES (?,?,?,?,?)",
            [.text(item.relative), .text(item.version), .int(item.operation.createdAt), .text(item.operation.originDevice), .text(signer)])
    }

    func currentProjectHeadWins(_ item: Incoming) throws -> Bool {
        guard let selected = try state().first("SELECT version,at,origin FROM folder_current_project_heads WHERE path=?", [.text(item.relative)]),
            selected.text(0) != item.version else { return false }
        return CloudBootFilesRules.newestInstructionFile(
            local: .init(at: selected.int(1), device: selected.text(2)),
            arrived: .init(at: item.operation.createdAt, device: item.operation.originDevice), now: now()) == .local
    }

    /// Where an event stands in the service's one order: its pack, and its place in that pack.
    struct Position { let sequence: Int64, index: Int64 }

    /// 26 Dec: while old packs arrive nothing is decided and no intermediate working copy appears: each event of a path is
    /// only noted at its place in the service's order. `playedProjectHead` plays them at the finish.
    /// `listed`: the list of current files named this version; it is placed at once, and it counts at the finish only
    /// where older events are no longer in the Cloud.
    /// `old`: it came from before this kind's fresh start here (fix9 C10): at the finish it is placed by the fresh-start rule.
    func holdProjectHistory(_ item: Incoming, signer: String, at position: Position, listed: Bool = false, old: Bool = false) throws {
        let db = try state(), path = item.relative
        let known = try db.first("SELECT 1 FROM folder_history_order WHERE path=? LIMIT 1", [.text(path)]) != nil
        // The history of this path was finished before; an older pack read again later never undoes it.
        if !listed, !known, try currentProjectHeadWins(item) { return }
        try db.transaction {
            // Held by an earlier build, which kept no order: it was read before this one.
            if !known, let raw = try db.first("SELECT operation,signer FROM folder_history WHERE path=?", [.text(path)]), let bytes = raw.data(0) {
                let held = try Self.describe(JSONDecoder().decode(CloudOperation.self, from: bytes), kind: profile)
                try noteProjectEvent(held, signer: raw.text(1), at: .init(sequence: 0, index: 0),
                    old: db.first("SELECT 1 FROM folder_history_old WHERE path=?", [.text(path)]) != nil)
            }
            if listed { try db.run("UPDATE folder_history_order SET listed=0 WHERE path=?", [.text(path)]) }
            try noteProjectEvent(item, signer: signer, at: position, listed: listed, old: old)
            try db.run("INSERT OR REPLACE INTO folder_history(path,operation,signer) VALUES (?,?,?)",
                [.text(item.relative), .blob(try CloudWire.canonical(item.operation)), .text(signer)])
            if old { try db.run("INSERT OR IGNORE INTO folder_history_old(path) VALUES (?)", [.text(item.relative)]) }
            else { try db.run("DELETE FROM folder_history_old WHERE path=?", [.text(item.relative)]) }
        }
    }

    /// A file in several packs is whole, and so in use, with its last piece.
    func noteProjectEvent(_ item: Incoming, signer: String, at position: Position, listed: Bool = false, old: Bool = false) throws {
        try state().run("""
            INSERT INTO folder_history_order(path,version,sequence,place,signer,listed,old) VALUES (?,?,?,?,?,?,?)
            ON CONFLICT(path,version) DO UPDATE SET sequence=max(sequence,excluded.sequence),
                place=CASE WHEN excluded.sequence>=sequence THEN excluded.place ELSE place END, listed=max(listed,excluded.listed)
            """, [.text(item.relative), .text(item.version), .int(position.sequence), .int(position.index), .text(signer),
                  .int(listed ? 1 : 0), .int(old ? 1 : 0)])
    }

    struct PlayedHead { let version: String, signer: String, old: Bool, events: Set<String> }
    /// What a computer that was connected all along has in use after the same events, by its own rules, one after the
    /// other: a version made on top of the one in use replaces it, as does one with the same bytes; of two made apart the
    /// newer one is used; any version brings a deleted file back; a delete takes only exactly the version it was made on.
    /// Times are never compared with a delete. nil: nothing noted (or nothing whole yet).
    private func playedProjectHead(_ path: String, engine: BackendCloudBrainFiles) async throws -> PlayedHead? {
        var rows = try state().rows("SELECT version,signer,old,listed FROM folder_history_order WHERE path=? ORDER BY sequence,place,rowid", [.text(path)])
        guard !rows.isEmpty else { return nil }
        let events = Set(rows.map { $0.text(0) }), versions = try await engine.heldVersions(sourceId: profile.sourceId, relative: path)
        // Older versions were cleared from the Cloud: what the list of current files named is the start.
        if let head = rows.firstIndex(where: { $0.int(3) == 1 }),
           versions.values.contains(where: { events.contains($0.info.version) && !$0.info.parents.allSatisfy { versions[$0] != nil } }) {
            rows.removeFirst(head)
        }
        func behind(_ version: BackendCloudBrainFiles.HeldVersion, _ older: String) -> Bool {
            var queue = version.info.parents, seen = Set<String>()
            while let next = queue.popLast(), seen.count < 512 {
                if next == older { return true }
                if seen.insert(next).inserted, let held = versions[next] { queue += held.info.parents }
            }
            return false
        }
        var used: (row: DeckMemoryRow, version: BackendCloudBrainFiles.HeldVersion)?
        for row in rows {
            guard let next = versions[row.text(0)] else { continue }
            guard let current = used else { used = (row, next); continue }
            // Parents first: what the one in use was made on never replaces it, wherever it stands.
            if behind(current.version, next.info.version) { continue }
            let replaces: Bool
            if next.removal { replaces = current.version.removal || next.info.parents.contains(current.version.info.version) }
            else {
                replaces = current.version.removal || next.info.rawHash == current.version.info.rawHash
                    || next.info.parents.contains(current.version.info.version)
                    || CloudBootFilesRules.newestInstructionFile(
                        local: .init(at: current.version.info.createdAt, device: current.version.info.originDevice),
                        arrived: .init(at: next.info.createdAt, device: next.info.originDevice), now: now()) == .arrived
            }
            if replaces { used = (row, next) }
        }
        return used.map { .init(version: $0.version.info.version, signer: $0.row.text(1), old: $0.row.int(2) == 1, events: events) }
    }

    private func historyDone(_ path: String) throws {
        let db = try state()
        try db.transaction { try forgetHistory(path, in: db) }
    }
    private func forgetHistory(_ path: String, in db: BackendCloudBrainFilesDatabase) throws {
        try db.run("DELETE FROM folder_history WHERE path=?", [.text(path)])
        try db.run("DELETE FROM folder_history_old WHERE path=?", [.text(path)])
    }

    /// 26 Dec: the list of current files was older than the last edits of a file that was then deleted, so this first read
    /// placed an earlier version than the removed one. The removed version takes its place first; the removal then applies
    /// over exactly its parent, and the Bin holds the last content. False (the removal passes by) for a file that is not
    /// exactly as sync placed it.
    private func placeRemovedVersion(_ item: Incoming, over current: BackendCloudBrainFiles.VersionInfo, signer: String,
                                     engine: BackendCloudBrainFiles, permission: CloudProjectFoldersRules.LocalPathPermission) async throws -> Bool {
        let path = item.relative
        guard let removed = item.parents.first,
              case .file(let local) = CloudFolderDisk.read(roots, path), BackendCloudBrainMemoryHash.bytes(local) == current.rawHash,
              try placedHere(path, hash: current.rawHash),
              let bytes = await engine.retainedBytes(item.hash) else { return false }
        try await engine.projectRetainedVersion(sourceId: profile.sourceId, relative: path, version: removed, signer: signer, bytes: bytes)
        try crashPointForTests?("history:afterRemovedVersion")
        guard try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.version == removed else { return false }
        try await arrive(path, copy: bytes, copyHash: item.hash, known: try base(path), engine: engine, permission: permission)
        return true
    }

    /// 31 Dec: the app stopped after the removed version had taken its place in the private copy and before it reached his
    /// folder (`placeRemovedVersion`). The removal then met an earlier version there, took it for his own edit and left it,
    /// marked "Only on this Mac". A file that is still exactly as sync placed it gets that version first, as without the stop.
    private func finishStoppedPlacement(_ path: String, current: BackendCloudBrainFiles.VersionInfo, engine: BackendCloudBrainFiles,
                                        permission: CloudProjectFoldersRules.LocalPathPermission) async throws {
        guard case .file(let local) = CloudFolderDisk.read(roots, path) else { return }
        let localHash = BackendCloudBrainMemoryHash.bytes(local)
        guard localHash != current.rawHash, try placedHere(path, hash: localHash), let bytes = await engine.retainedBytes(current.rawHash) else { return }
        try await arrive(path, copy: bytes, copyHash: current.rawHash, known: try base(path), engine: engine, permission: permission)
    }

    /// The backlog is finished. Project each final head once, retaining existing local edits by file time.
    /// Rows survive a crash or failed write, and the regular folder look retries them.
    func finishProjectHistory(engine: BackendCloudBrainFiles) async throws {
        let db = try state()
        var paths = CloudProjectFoldersRules.LocalPaths(), recordsMissing = 0, contentMissing = 0, noPlace = 0
        for row in try db.rows("SELECT path,operation,signer FROM folder_history ORDER BY path") {
            try Task.checkCancellation()
            do {
                let path = row.text(0), played = try await playedProjectHead(path, engine: engine)
                var operation = try JSONDecoder().decode(CloudOperation.self, from: row.data(1) ?? Data())
                if let played, try Self.describe(operation, kind: profile).version != played.version {
                    if let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path), current.version == played.version {
                        // 31 Dec: in the private copy already, but a stop may have come before it was listed for his folder.
                        if try base(path)?.hash != current.rawHash, try deleteState().mark(at: path) == nil {
                            let older = startedFreshHere() && played.old
                            try db.transaction {
                                try db.run("INSERT OR IGNORE INTO folder_arrived(path) VALUES (?)", [.text(path)])
                                if older { try db.run("INSERT OR IGNORE INTO folder_arrived_old(path) VALUES (?)", [.text(path)]) }
                                try forgetHistory(path, in: db)
                            }
                        } else { try historyDone(path) }
                        continue
                    }
                    guard let chosen = try await engine.heldOperation(sourceId: profile.sourceId, relative: path, version: played.version) else {
                        // It was in use here already, and his own change or a newer version stands on it: nothing is left to place.
                        if try await engine.wasPlaced(sourceId: profile.sourceId, relative: path, version: played.version) { try historyDone(path) }
                        else if projectHistoryFailed.insert(path).inserted { recordsMissing += 1 }
                        continue
                    }
                    operation = chosen
                }
                let item = try Self.describe(operation, kind: profile), signer = played?.signer ?? row.text(2), events = played?.events ?? []
                let old = try startedFreshHere() && (played?.old ?? (db.first("SELECT 1 FROM folder_history_old WHERE path=?", [.text(path)]) != nil))
                // Held by an earlier build only. Also covers a stop after the selected boundary was saved but
                // before it replaced a previously queued historical parent.
                if try played == nil && currentProjectHeadWins(item) {
                    try historyDone(path)
                    continue
                }
                guard let permission = paths.permission(path, in: roots) else {
                    if projectHistoryFailed.insert(path).inserted { noPlace += 1 }
                    continue
                }
                if item.archive {
                    // No intermediate put reached the working folder. An old deletion leaves an existing file alone;
                    // an absent file stays absent. The removal still remains in authenticated history and the Bin.
                    let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)
                    if let current, item.parents.contains(current.version) {
                        try await finishStoppedPlacement(path, current: current, engine: engine, permission: permission)
                    }
                    if let current, !item.parents.contains(current.version) {
                        // An event of this history was in use here, and the removal came after it. Anything else (his own
                        // edit, a version this history does not know) is never rolled back to the removed parent.
                        guard events.contains(current.version),
                              try await placeRemovedVersion(item, over: current, signer: signer, engine: engine, permission: permission) else {
                            try historyDone(path)
                            continue
                        }
                    }
                    if current == nil, let parent = item.parents.first, let bytes = await engine.retainedBytes(item.hash) {
                        try await engine.projectRetainedVersion(sourceId: profile.sourceId, relative: path,
                            version: parent, signer: signer, bytes: bytes)
                    }
                    // fix9 C10: from before the fresh start, the safe way: his file stays.
                    let travel: CloudDeleteTravelRemoval
                    if old {
                        travel = .intent(CloudFileDeleteRecords.safeIntent(operation, place: path, signer: signer))
                    } else {
                        let announced = await deleteRuleAnnounced(signer.lowercased())
                        travel = CloudFileDeleteRecords.arrivedRemoval(operation, place: path, signer: signer,
                            announced: announced, in: db)
                    }
                    try removalArrived(path: path, version: item.version, parents: item.parents,
                        createdAt: operation.createdAt, device: signer, travel: travel)
                    // fix9 C08: the applied removal stays a boundary, so an older put retried later never brings it back.
                    try db.transaction {
                        try rememberCurrentProjectHead(item, signer: signer, decided: played != nil)
                        try forgetHistory(path, in: db)
                    }
                    continue
                } else {
                    guard let bytes = await engine.retainedBytes(item.hash) else {
                        if projectHistoryFailed.insert(path).inserted { contentMissing += 1 }
                        continue
                    }
                    if CloudFolderDisk.caseClash(roots, path) || CloudFolderDisk.caseClash(copyRoot, path) {
                        try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path),
                            at: operation.createdAt, device: operation.originDevice, content: bytes, now: now())
                        try historyDone(path)
                        continue
                    }
                    // A place agreed here before: his unsent edit is recorded first, so this head can never pass for its successor.
                    if try base(path) != nil, try await settle(path, engine: engine, permission: permission) {
                        try await engine.captureKnownFiles(sourceId: profile.sourceId, paths: [path])
                    }
                    // fix9 C08: a newer head already here (a live arrival, his recorded edit, or a removal applied since,
                    // which `currentVersion` would not show) stays; this older one is kept as a version only.
                    if let head = try await engine.headIncludingRemoved(sourceId: profile.sourceId, relative: path),
                       head.info.version != item.version, !events.contains(head.info.version),
                       // Parents first: one made on top of this one stays, also at the same time.
                       try await engine.follows(sourceId: profile.sourceId, relative: path, from: head.info.parents, version: item.version)
                        || CloudBootFilesRules.newestInstructionFile(local: .init(at: head.info.createdAt, device: head.info.originDevice),
                         arrived: .init(at: operation.createdAt, device: operation.originDevice), now: now()) == .local {
                        if !head.removed {
                            try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path),
                                at: operation.createdAt, device: operation.originDevice, content: bytes, now: now())
                        }
                        try historyDone(path)
                        continue
                    }
                    // fix9 C11: the head is projected BEFORE his file is looked at. An identical file then just agrees
                    // (nothing is sent again) and a newer file of his is recorded on top of this version.
                    let newerLocal = old ? nil : try newerUnagreedLocal(path, than: operation.createdAt, hash: item.hash)
                    // His newer file is recorded only once this Mac may record (it read the Cloud; every Mac understands).
                    if newerLocal != nil, !(try await mayRecordLocalNow()) { continue }
                    try await engine.projectRetainedVersion(sourceId: profile.sourceId, relative: path,
                        version: item.version, signer: signer, bytes: bytes)
                    try crashPointForTests?("history:afterProjection")
                    if let newerLocal {
                        try rememberCurrentProjectHead(item, signer: signer, decided: played != nil)
                        try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path),
                            at: operation.createdAt, device: operation.originDevice, content: bytes, now: now())
                        // Not recorded now (budget, a writer at work): the row stays and the next look tries again.
                        guard try await recordNewerLocalOnTop(path, local: newerLocal, arrivedHash: item.hash,
                            engine: engine, permission: permission) else { continue }
                        try historyDone(path)
                        continue
                    }
                    let onlyHere = try deleteState().mark(at: path)?.mark == .onlyOnThisMac
                    // One commit per file: the boundary, what waits to be placed, and the finished history row.
                    try db.transaction {
                        try rememberCurrentProjectHead(item, signer: signer, decided: played != nil)
                        // fix9 C08: at a place marked "Only on this Mac" the placement looks for this version, as for a live arrival.
                        if onlyHere {
                            try db.run("""
                                INSERT OR IGNORE INTO folder_arrived_versions(path,version,hash,origin,at,case_clash) VALUES (?,?,?,?,?,0)
                                """, [.text(path), .text(item.version), .text(item.hash), .text(signer), .int(operation.createdAt)])
                        }
                        try db.run("INSERT OR IGNORE INTO folder_arrived(path) VALUES (?)", [.text(path)])
                        // fix9 C10: from before the fresh start: listed "Not on this Mac" where he has no file, never written.
                        if old { try db.run("INSERT OR IGNORE INTO folder_arrived_old(path) VALUES (?)", [.text(path)]) }
                        try forgetHistory(path, in: db)
                    }
                    continue
                }
            } catch let error as CancellationError { throw error }
            catch {
                if projectHistoryFailed.insert(row.text(0)).inserted {
                    _ = CloudSyncDiagnostics.shared.report("project file arrival; the other files continue", error)
                }
            }
        }
        if recordsMissing > 0 {
            CloudSyncDiagnostics.shared.info("project file history: \(recordsMissing) files keep waiting, the record of their chosen version is missing")
        }
        // 31 Dec (row 23): these two passed by without a line. Each file is counted once per run; its row stays and is tried again.
        if contentMissing > 0 {
            CloudSyncDiagnostics.shared.info("project file history: \(contentMissing) files keep waiting, the content of their newest version is not in this Mac's store")
        }
        if noPlace > 0 {
            CloudSyncDiagnostics.shared.info("project file history: \(noPlace) files keep waiting, their project folder cannot be written on this Mac now")
        }
        // The whole history was read and played: only a path that could not be placed yet still needs its order.
        if await projectBacklogWaits?(nil) == false {
            try db.run("DELETE FROM folder_history_order WHERE path NOT IN (SELECT path FROM folder_history)", [])
        }
        await retryRemovalHeads(engine: engine)
        // Drain all writable final heads now. A blocked path cannot cause a loop or hold the other projects.
        var previous = Int64.max
        while let remaining = try db.first("SELECT COUNT(*) FROM folder_arrived")?.int(0), remaining > 0, remaining < previous {
            previous = remaining
            try await placeArrivals(engine: engine)
        }
    }
}

extension BackendCloudBrainFiles {
    struct HeldVersion: Sendable { let info: VersionInfo, removal: Bool }
    /// Every version and removal of a path that arrived whole, by its version.
    func heldVersions(sourceId: String, relative: String) throws -> [String: HeldVersion] {
        Dictionary(try database().rows("SELECT version,parents,created_at,raw_hash,origin_device,kind FROM resources WHERE source_id=? AND relative=?",
                                       [.text(sourceId), .text(relative)]).map {
            ($0.text(0), HeldVersion(info: .init(version: $0.text(0), parents: Self.strings($0.text(1)), createdAt: $0.int(2),
                                                 rawHash: $0.text(3), originDevice: $0.text(4)), removal: $0.text(5) == "archive"))
        }, uniquingKeysWith: { first, _ in first })
    }
    /// Is `version` one of these versions, or behind them? Bounded walk, as `descends`.
    func follows(sourceId: String, relative: String, from versions: [String], version: String) throws -> Bool {
        let db = try database()
        var queue = versions, seen = Set<String>()
        while let next = queue.popLast() {
            if next == version { return true }
            guard seen.insert(next).inserted, seen.count <= 512 else { continue }
            for row in try db.rows("""
                SELECT parents FROM journal WHERE source_id=? AND path=? AND version=?
                UNION ALL SELECT parents FROM resources WHERE source_id=? AND relative=? AND version=?
                """, [.text(sourceId), .text(relative), .text(next), .text(sourceId), .text(relative), .text(next)]) { queue += Self.strings(row.text(0)) }
        }
        return false
    }
    /// This version arrived and is no longer held for the finish: it was brought into use here (or stood aside for his own file).
    func wasPlaced(sourceId: String, relative: String, version: String) throws -> Bool {
        try database().first("""
            SELECT 1 FROM resources WHERE source_id=? AND relative=? AND version=? AND kind='put' AND status<>'waiting'
              AND COALESCE(reason,'')<>'backlog_history'
            """, [.text(sourceId), .text(relative), .text(version)]) != nil
    }
    /// The record a held version came in (its first piece). nil once it was placed and its record let go.
    func heldOperation(sourceId: String, relative: String, version: String) throws -> CloudOperation? {
        guard let bytes = try database().first("""
            SELECT p.operation FROM parts p JOIN resources r ON r.store_id=p.store_id AND r.key=p.key AND r.version=p.version
            WHERE r.source_id=? AND r.relative=? AND r.version=? ORDER BY p.part LIMIT 1
            """, [.text(sourceId), .text(relative), .text(version)])?.data(0), !bytes.isEmpty else { return nil }
        return try JSONDecoder().decode(CloudOperation.self, from: bytes)
    }
}
