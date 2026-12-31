import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// One local holding format, shared by all three owners. It is the SAME AES-GCM combined form and device-local
/// key already used by project-file waiting arrivals. No credential database, Keychain item or second key is made.
/// Only ciphertext is persisted; names, dates, old bytes and removal metadata are inside it too.
final class BackendProjectSecretFilesDeleteState {
    /// Decision 4 (review 15 Nov): a removal dated after 1 Jan 2100 (service ms) is not a real one. Checked when a
    /// removal arrives and when one is made, so it can never pass the check and then fail later.
    static let latestAt: Int64 = 4_102_444_800_000
    /// Decision 8: safety copies kept per item and in all (the newest ones).
    static let safetyPerItem = 3
    static let safetyInAll = 200
    /// Decision 5: copies that arrive only inside a removal (never on this Mac) fill at most this much of the Bin.
    static let carriedRows = 2_000
    static let carriedBytes = 8 * 1024 * 1024

    struct Binned: Codable, Equatable {
        let item: CloudDeleteItem
        let actor: CloudDeleteActor
        let record: CloudSecretRecord
        let until: Int64
        /// When THIS Mac put it into the Bin (service clock); nil until that clock is known here (filled in then).
        var binnedAt: Int64?
    }
    struct Version: Codable, Equatable {
        let version: String
        let digest: String?
        let fileMark: String?
    }
    struct Safety: Codable {
        let record: CloudSecretRecord
        let at: Int64
    }
    /// One entry that cannot be read is skipped on its own (decision 8): it never makes the whole holding unreadable.
    struct Lossy<T: Codable>: Codable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }
    struct ArrivalTransaction: Codable, Equatable {
        let pending: BackendArrivalW8Delete.PendingPublication
        let originals: [BackendArrivalW3Keys.Logical]
        let expected: [ArrivalEntry]
        let actor: CloudDeleteActor
        var complete: Bool
        var receipt: ArrivalIndexPublished? = nil
    }
    struct Held: Codable {
        // Earlier versions need only keyed fingerprints for J-7. Old secret bytes live only in the Bin.
        var history: [String: [Version]] = [:]
        var wireHeads: [String: String]? = [:]
        var safety: [String: Safety]? = [:]
        var newest: [String: CloudSecretRecord] = [:]
        /// Per item, the digest of the value this Mac last took from Cloud or that Cloud confirmed from it. `newest` is
        /// what the last look here found and moves with every local change, so it cannot say who changed (24 Dec review).
        var exchanged: [String: String]? = [:]
        /// When that value was changed: queued here, or on the Mac it came from (none when that is not known).
        var exchangedAt: [String: Int64]? = [:]
        var removals: [String: CloudSecretRemoval] = [:]
        var republications: [String: String]? = [:]
        var localRemovals: [String: CloudDeleteScope]? = [:]
        var sendable: Set<String>? = []
        var bin: [String: Binned] = [:]
        /// Decision 6: only these go out in the new (versioned) form: a deliberate Put back / Put in Cloud again made
        /// here, until the item's content changes or it is removed again.
        var deliberate: Set<String>? = []
        /// Decision 10: an Everywhere removal applied while the item's project folder was not on this Mac.
        var unplaced: Set<String>? = []
        /// A "Not on this Mac" mark made by hand that an arriving removal covered; it comes back when that removal ends.
        var byHand: Set<String>? = []
        var arrivalOriginals: [String: [BackendArrivalW3Keys.Logical]]? = [:]
        var arrivalHeads: [String: String]? = [:]
        var arrivalPublications: [String: ArrivalIndexAnswer]? = [:]
        var arrivalLegacyOperations: [String: CloudOperation]? = [:]
        var arrivalLegacyReceipts: [String: CloudImportOrigin]? = [:]
        var arrivalTransactions: [String: ArrivalTransaction]? = [:]
        var arrivalReceipts: [String: ArrivalIndexPublished]? = [:]
        var arrivalReceived: [String: ArrivalCounter]? = [:]
        var arrivalVerifiedRemovals: [String: ArrivalIndexAnswer]? = [:]
        var arrivalVerifiedEntries: [String: [ArrivalEntry]]? = [:]
        var arrivalAcceptedPending: [String: BackendArrivalW8Delete.PendingPublication]? = [:]
        var arrivalUntil: [String: Int64]? = [:]
        var arrivalCatalogEntries: [String: ArrivalEntry]? = [:]
        var localMarks: [String: CloudDeleteMark]?
        var arrivalMigratedEpochs: Set<Int>? = []
        var arrivalMigrationPending: Bool?
        /// 31 Dec: this holding keeps its large pieces by name (`BackendCloudKeptParts`); since when, and which app build made
        /// it so. Nil: the form of every version up to 0.23.8, whole. That version reads this form too and leaves the field out.
        var lightForm: LightForm?
        struct LightForm: Codable { let at: Int64; let by: String }
        /// Entries skipped while reading (not stored).
        var skipped = 0
        enum CodingKeys: String, CodingKey {
            case history, wireHeads, safety, newest, exchanged, exchangedAt, removals, republications, localRemovals, sendable, bin, deliberate, unplaced, byHand, arrivalOriginals, arrivalHeads, arrivalPublications, arrivalLegacyOperations, arrivalLegacyReceipts, arrivalTransactions, arrivalReceipts, arrivalReceived, arrivalVerifiedRemovals, arrivalVerifiedEntries, arrivalAcceptedPending, arrivalUntil, arrivalCatalogEntries, localMarks, arrivalMigratedEpochs, arrivalMigrationPending, lightForm
        }
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            var skipped = 0
            func map<T: Codable>(_ key: CodingKeys, _ type: T.Type) -> [String: T] {
                guard c.contains(key) else { return [:] }
                guard let raw = try? c.decode([String: Lossy<T>].self, forKey: key) else { skipped += 1; return [:] }
                let kept = raw.compactMapValues { $0.value }
                skipped += raw.count - kept.count
                return kept
            }
            func names(_ key: CodingKeys) -> Set<String> {
                guard c.contains(key) else { return [] }
                guard let value = try? c.decode(Set<String>.self, forKey: key) else { skipped += 1; return [] }
                return value
            }
            history = map(.history, [Version].self)
            wireHeads = map(.wireHeads, String.self)
            safety = map(.safety, Safety.self)
            newest = map(.newest, CloudSecretRecord.self)
            exchangedAt = map(.exchangedAt, Int64.self)
            // A holding of before 24 Dec: its last look stands in once, as it did until then.
            exchanged = c.contains(.exchanged) ? map(.exchanged, String.self) : newest.compactMapValues { try? BackendProjectSecretFilesDeleteState.valueDigest($0) }
            removals = map(.removals, CloudSecretRemoval.self)
            republications = map(.republications, String.self)
            localRemovals = map(.localRemovals, CloudDeleteScope.self)
            sendable = names(.sendable)
            bin = map(.bin, Binned.self)
            deliberate = names(.deliberate)
            unplaced = names(.unplaced)
            byHand = names(.byHand)
            // Original identities are recovery authority: corruption must not mint replacement versions.
            arrivalOriginals = try c.decodeIfPresent([String: [BackendArrivalW3Keys.Logical]].self, forKey: .arrivalOriginals) ?? [:]
            arrivalHeads = try c.decodeIfPresent([String: String].self, forKey: .arrivalHeads) ?? [:]
            arrivalPublications = try c.decodeIfPresent([String: ArrivalIndexAnswer].self, forKey: .arrivalPublications) ?? [:]
            arrivalLegacyOperations = try c.decodeIfPresent([String: CloudOperation].self, forKey: .arrivalLegacyOperations) ?? [:]
            arrivalLegacyReceipts = try c.decodeIfPresent([String: CloudImportOrigin].self, forKey: .arrivalLegacyReceipts) ?? [:]
            arrivalTransactions = try c.decodeIfPresent([String: ArrivalTransaction].self, forKey: .arrivalTransactions) ?? [:]
            arrivalReceipts = try c.decodeIfPresent([String: ArrivalIndexPublished].self, forKey: .arrivalReceipts) ?? [:]
            arrivalReceived = try c.decodeIfPresent([String: ArrivalCounter].self, forKey: .arrivalReceived) ?? [:]
            arrivalVerifiedRemovals = try c.decodeIfPresent([String: ArrivalIndexAnswer].self, forKey: .arrivalVerifiedRemovals) ?? [:]
            arrivalVerifiedEntries = try c.decodeIfPresent([String: [ArrivalEntry]].self, forKey: .arrivalVerifiedEntries) ?? [:]
            arrivalAcceptedPending = try c.decodeIfPresent([String: BackendArrivalW8Delete.PendingPublication].self, forKey: .arrivalAcceptedPending) ?? [:]
            arrivalUntil = try c.decodeIfPresent([String: Int64].self, forKey: .arrivalUntil) ?? [:]
            arrivalCatalogEntries = try c.decodeIfPresent([String: ArrivalEntry].self, forKey: .arrivalCatalogEntries) ?? [:]
            localMarks = try c.decodeIfPresent([String: CloudDeleteMark].self, forKey: .localMarks)
            arrivalMigratedEpochs = try c.decodeIfPresent(Set<Int>.self, forKey: .arrivalMigratedEpochs) ?? []
            arrivalMigrationPending = try c.decodeIfPresent(Bool.self, forKey: .arrivalMigrationPending)
            lightForm = try? c.decode(LightForm.self, forKey: .lightForm)   // unread: the step is made again, nothing is lost
            self.skipped = skipped
        }
    }
    let root: URL
    let source: String
    private var keys: CloudSecretsStoreKeys?
    private var file: URL?
    private var held = Held()
    private var db: BackendCloudBrainFilesDatabase?
    private(set) var problem = false
    private var arrivalDamaged = false
    /// Decision 8: one fixed line when part of the Bin could not be read and was set aside.
    private(set) var notice: String?
    /// Tests only: makes the next sealed saves fail (decision 2's failing case).
    var failSaves = false
    /// The two records hold the same secret for the same thing; only what rides beside it (a name) differs.
    private let sameSecret: ((CloudSecretRecord, CloudSecretRecord) -> Bool)?
    /// Only for a store that seals the pieces of its files one by one (key files, private AI files); nil: always whole.
    private let parts: BackendCloudKeptParts?
    private var texts: BackendCloudKeptTexts?
    init(root: URL, source: String, sameSecret: ((CloudSecretRecord, CloudSecretRecord) -> Bool)? = nil, parts: BackendCloudKeptParts? = nil) {
        self.root = root; self.source = source; self.sameSecret = sameSecret; self.parts = parts
    }

    func use(_ keys: CloudSecretsStoreKeys?) {
        guard let keys else {
            self.keys = nil; file = nil; held = Held(); db = nil; problem = false; notice = nil; arrivalDamaged = false; texts = nil
            return
        }
        let slot = keys.shared(Data(("delete-rule\n" + source).utf8))
        let file = root.appendingPathComponent(slot + ".sealed")
        if self.file == file, self.keys != nil { return }
        let retiredOriginals = self.keys.map { $0.epoch != keys.epoch } == true && !(held.arrivalOriginals ?? [:]).isEmpty
        self.keys = keys; self.file = file; held = Held(); db = nil; problem = false; notice = nil; arrivalDamaged = false
        texts = parts?.texts(keys)
        var found = false
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { problem = true; return }
        let path = root.appendingPathComponent(slot + ".sqlite")
        if let made = Self.openState(path) { db = made }
        else {
            for suffix in ["", "-wal", "-shm", "-journal"] { Self.setAside(URL(fileURLWithPath: path.path + suffix)) }
            db = Self.openState(path)
            notice = BackendProjectSecretFilesWords.binDamaged
            arrivalDamaged = true
        }
        guard db != nil else { problem = true; return }
        do {
            try db?.exec("CREATE TABLE IF NOT EXISTS arrival_control(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            if arrivalDamaged { try db?.run("INSERT OR REPLACE INTO arrival_control(key,value) VALUES('originals-unavailable','1')") }
            if try db?.rows("SELECT value FROM arrival_control WHERE key='originals-unavailable'").isEmpty == false { arrivalDamaged = true }
        } catch { problem = true; return }
        // Decision 8: a sealed holding that cannot be opened is set aside (renamed beside it, never deleted) and a fresh
        // one starts; single entries that cannot be read are skipped. Neither ever looks like "locked".
        do {
            if let data = try BackendAccountFiles.boundedRead(file, maximum: Int.max) {
                held = try Self.open(data, keys: keys, texts: texts)
                found = true
                if held.skipped > 0 { notice = BackendProjectSecretFilesWords.binDamaged }
            } else if retiredOriginals {
                try db?.run("INSERT OR REPLACE INTO arrival_control(key,value) VALUES('originals-unavailable','1')")
                arrivalDamaged = true
            }
        } catch {
            // Persist the refusal BEFORE setting the old ciphertext aside. A restart must not
            // interpret a damaged originals holding as a first local admission.
            do { try db?.run("INSERT OR REPLACE INTO arrival_control(key,value) VALUES('originals-unavailable','1')") }
            catch { problem = true; return }
            held = Held(); Self.setAside(file); notice = BackendProjectSecretFilesWords.binDamaged
            arrivalDamaged = true
        }
        do { try arrivalProjectMarks() } catch { problem = true; return }
        // Decision 2: an intent never outlives the action that wrote it. One left by a crash or a sign-out in the
        // middle of a delete is dropped here, so a later disappearance of that file is only ever a by-hand mark.
        var places = Set(held.newest.keys).union(held.removals.keys)
        for row in held.bin.values { places.insert(row.item.id) }
        for place in places { try? mutateState { try $0.clearIntent(at: place) } }
        settleForm(found: found)
    }
    /// Reopen only epoch slots authenticated by this account's existing content owner. Old
    /// ciphertext and raw references remain in place; migration never collects or re-seals raw bytes.
    func arrivalMigrate(to current: CloudSecretsStoreKeys, historical: [CloudSecretsStoreKeys]) throws {
        guard current.epoch > 0, Set(historical.map(\.epoch)).count == historical.count,
            historical.allSatisfy({ $0.epoch > 0 && $0.epoch < current.epoch }) else { throw CloudFailure.invalidRequest }
        var snapshots: [(Int, Held)] = []
        for key in historical.sorted(by: { $0.epoch < $1.epoch }) {
            let slot = key.shared(Data(("delete-rule\n" + source).utf8))
            let path = root.appendingPathComponent(slot + ".sealed")
            guard let bytes = try BackendAccountFiles.boundedRead(path, maximum: Int.max) else { continue }
            var snapshot = try Self.open(bytes, keys: key, texts: parts?.texts(key))
            guard snapshot.skipped == 0 else { throw CloudFailure.unavailable }
            if snapshot.localMarks == nil {
                snapshot.localMarks = try Self.arrivalReadMarks(root.appendingPathComponent(slot + ".sqlite"))
            }
            snapshots.append((key.epoch, snapshot))
        }
        let currentSlot = current.shared(Data(("delete-rule\n" + source).utf8))
        let hadCurrent = try BackendAccountFiles.boundedRead(root.appendingPathComponent(currentSlot + ".sealed"), maximum: Int.max) != nil
        use(current)
        try ready()
        guard held.skipped == 0 else { throw CloudFailure.unavailable }
        guard !arrivalDamaged || !hadCurrent || held.arrivalMigrationPending == true else { throw CloudFailure.unavailable }
        if held.arrivalMigrationPending == true { try arrivalFinishMigration() }
        let pending = snapshots.filter { held.arrivalMigratedEpochs?.contains($0.0) != true }
        guard !pending.isEmpty else {
            try arrivalReady()
            return
        }
        let before = held
        var merged = pending.last?.1 ?? Held()
        // Newer epochs own the mutable state. Older original identities remain immutable, and
        // their local deletion marks cannot disappear merely because an epoch slot was empty.
        func originals(_ other: Held) throws {
            for (id, incoming) in other.arrivalOriginals ?? [:] {
                var rows = merged.arrivalOriginals?[id] ?? []
                for original in incoming {
                    try BackendArrivalW3Keys.Value.logical(original).validate()
                    guard original.record.sourceId == source else { throw CloudFailure.invalidRequest }
                    if let old = (merged.arrivalOriginals ?? [:]).values.flatMap({ $0 }).first(where: {
                        $0.identity.versionId == original.identity.versionId
                    }), old != original { throw CloudFailure.versionChanged }
                    if !rows.contains(original) { rows.append(original) }
                }
                merged.arrivalOriginals?[id] = rows
            }
        }
        for (_, snapshot) in pending { try originals(snapshot) }
        try originals(before)
        func union<T>(_ earlier: [String: T]?, _ later: [String: T]?) -> [String: T] {
            (earlier ?? [:]).merging(later ?? [:]) { _, new in new }
        }
        // Keep current mutations, pending actions and authenticated receipts, including an action
        // interrupted between receipt persistence and acknowledgement.
        merged.history = union(merged.history, before.history)
        merged.wireHeads = union(merged.wireHeads, before.wireHeads)
        merged.safety = union(merged.safety, before.safety)
        merged.newest = union(merged.newest, before.newest)
        merged.exchanged = union(merged.exchanged, before.exchanged)
        merged.exchangedAt = union(merged.exchangedAt, before.exchangedAt)
        merged.removals = union(merged.removals, before.removals)
        merged.republications = union(merged.republications, before.republications)
        merged.localRemovals = union(merged.localRemovals, before.localRemovals)
        merged.bin = union(merged.bin, before.bin)
        merged.arrivalHeads = union(merged.arrivalHeads, before.arrivalHeads)
        merged.arrivalPublications = union(merged.arrivalPublications, before.arrivalPublications)
        merged.arrivalLegacyOperations = union(merged.arrivalLegacyOperations, before.arrivalLegacyOperations)
        merged.arrivalLegacyReceipts = union(merged.arrivalLegacyReceipts, before.arrivalLegacyReceipts)
        merged.arrivalTransactions = union(merged.arrivalTransactions, before.arrivalTransactions)
        merged.arrivalReceipts = union(merged.arrivalReceipts, before.arrivalReceipts)
        merged.arrivalReceived = union(merged.arrivalReceived, before.arrivalReceived)
        merged.arrivalVerifiedRemovals = union(merged.arrivalVerifiedRemovals, before.arrivalVerifiedRemovals)
        merged.arrivalVerifiedEntries = union(merged.arrivalVerifiedEntries, before.arrivalVerifiedEntries)
        merged.arrivalAcceptedPending = union(merged.arrivalAcceptedPending, before.arrivalAcceptedPending)
        merged.arrivalUntil = union(merged.arrivalUntil, before.arrivalUntil)
        merged.arrivalCatalogEntries = union(merged.arrivalCatalogEntries, before.arrivalCatalogEntries)
        merged.sendable = (merged.sendable ?? []).union(before.sendable ?? [])
        merged.deliberate = (merged.deliberate ?? []).union(before.deliberate ?? [])
        merged.unplaced = (merged.unplaced ?? []).union(before.unplaced ?? [])
        merged.byHand = (merged.byHand ?? []).union(before.byHand ?? [])
        if let currentMarks = before.localMarks {
            // An explicit Bring back in this epoch can clear an older mark.
            merged.localMarks = currentMarks
        } else {
            var marks: [String: CloudDeleteMark] = [:]
            for (_, snapshot) in pending {
                for (id, mark) in snapshot.localMarks ?? [:] {
                    if marks[id].map({ $0.at <= mark.at }) ?? true { marks[id] = mark }
                }
            }
            for mark in try state().marks() { marks[mark.place] = mark }
            merged.localMarks = marks
        }
        // A later epoch slot may predate migration support. Its existence alone cannot erase
        // an older explicit action, original import or accepted receipt after a crash.
        var transactions: [String: ArrivalTransaction] = [:]
        var receipts: [String: ArrivalIndexPublished] = [:]
        var accepted: [String: BackendArrivalW8Delete.PendingPublication] = [:]
        var operations: [String: CloudOperation] = [:]
        var origins: [String: CloudImportOrigin] = [:]
        var descriptors: [String: ArrivalEntry] = [:]
        func exact<T: Equatable>(_ incoming: [String: T]?, into result: inout [String: T]) throws {
            for (key, value) in incoming ?? [:] {
                if let old = result[key], old != value { throw CloudFailure.versionChanged }
                result[key] = value
            }
        }
        for snapshot in pending.map({ $0.1 }) + [before] {
            try exact(snapshot.arrivalReceipts, into: &receipts)
            try exact(snapshot.arrivalAcceptedPending, into: &accepted)
            try exact(snapshot.arrivalLegacyOperations, into: &operations)
            try exact(snapshot.arrivalLegacyReceipts, into: &origins)
            try exact(snapshot.arrivalCatalogEntries, into: &descriptors)
            for (group, incoming) in snapshot.arrivalTransactions ?? [:] {
                var transaction = incoming
                if let old = transactions[group] {
                    guard old.pending == incoming.pending, old.originals == incoming.originals,
                        old.expected == incoming.expected, old.actor == incoming.actor,
                        old.receipt == nil || incoming.receipt == nil || old.receipt == incoming.receipt else {
                        throw CloudFailure.versionChanged
                    }
                    transaction.complete = old.complete || incoming.complete
                    transaction.receipt = incoming.receipt ?? old.receipt
                }
                transactions[group] = transaction
            }
            merged.arrivalHeads = union(snapshot.arrivalHeads, merged.arrivalHeads)
            merged.newest = union(snapshot.newest, merged.newest)
            // Pending originals and their already-retained removal copies remain reachable even
            // when an intermediate slot never learned about that action.
            for (key, row) in snapshot.bin where transactions[row.actor.group] != nil || accepted[row.actor.group] != nil {
                if merged.bin[key] == nil { merged.bin[key] = row }
                let id = row.record.recordId
                if merged.removals[id] == nil, merged.newest[id] == row.record,
                    let removal = snapshot.removals[id], removal.fields[CloudDeleteTravel.group] == row.actor.group {
                    merged.removals[id] = removal
                    merged.localRemovals?[id] = snapshot.localRemovals?[id]
                    if snapshot.unplaced?.contains(id) == true { merged.unplaced?.insert(id) }
                    if snapshot.sendable?.contains(id) == true { merged.sendable?.insert(id) }
                }
            }
        }
        merged.arrivalTransactions = transactions
        merged.arrivalReceipts = receipts
        merged.arrivalAcceptedPending = accepted
        merged.arrivalLegacyOperations = operations
        merged.arrivalLegacyReceipts = origins
        merged.arrivalCatalogEntries = descriptors
        // A completed Bring back is positive evidence that this exact old removal ended. Merely
        // missing from a newer holding is not such evidence and cannot clear a lasting mark.
        for (id, group) in before.republications ?? [:] {
            if merged.removals[id]?.fields[CloudDeleteTravel.group] == group, before.removals[id] == nil {
                merged.removals[id] = nil
                merged.localRemovals?[id] = before.localRemovals?[id]
                if before.sendable?.contains(id) != true { merged.sendable?.remove(id) }
                if before.unplaced?.contains(id) != true { merged.unplaced?.remove(id) }
                if before.byHand?.contains(id) != true { merged.byHand?.remove(id) }
            }
            for (key, row) in merged.bin where row.item.id == id && row.actor.group == group && before.bin[key] == nil {
                merged.bin[key] = nil
            }
        }
        for (group, accepted) in merged.arrivalAcceptedPending ?? [:] {
            if let transaction = merged.arrivalTransactions?[group] {
                guard transaction.pending == accepted, let receipt = merged.arrivalReceipts?[group],
                    transaction.receipt == nil || transaction.receipt == receipt else { throw CloudFailure.versionChanged }
                merged.arrivalTransactions?[group] = nil
            }
        }
        merged.lightForm = before.lightForm   // of the current file, never of an older one
        merged.arrivalMigratedEpochs = (before.arrivalMigratedEpochs ?? []).union(pending.map(\.0))
        merged.arrivalMigrationPending = true
        held = merged
        do { try save() } catch { held = before; throw error }
        try arrivalFinishMigration()
    }
    private func arrivalFinishMigration() throws {
        do {
            try arrivalProjectMarks()
            try BackendArrivalW3Keys.withCurrentOwnerMutation {
                try db?.run("DELETE FROM arrival_control WHERE key='originals-unavailable'")
                held.arrivalMigrationPending = false
                try save()
                arrivalDamaged = false
            }
        } catch { held.arrivalMigrationPending = true; arrivalDamaged = true; throw error }
    }
    func arrivalNeedsMigration(keys: CloudSecretsStoreKeys) throws -> Bool {
        guard keys.epoch > 1 else { return false }
        // A truly new Mac has no local epoch holding to migrate. An unreadable directory is
        // unavailable, rather than an empty source. Shared opaque slots require authorized roots.
        var info = stat()
        if lstat(root.path, &info) != 0 {
            guard errno == ENOENT else { throw CloudFailure.unavailable }
            return false
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw CloudFailure.unavailable }
        let current = keys.shared(Data(("delete-rule\n" + source).utf8)) + ".sealed"
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .contains { $0.pathExtension == "sealed" && $0.lastPathComponent != current }
    }
    private static func arrivalReadMarks(_ path: URL) throws -> [String: CloudDeleteMark] {
        // This connection is read-only: migration cannot create a missing historical ledger.
        let reader = try DeckMemoryDatabase(path: path.path, readOnly: true)
        defer { reader.close() }
        guard try reader.rows("SELECT value FROM arrival_control WHERE key='originals-unavailable'").isEmpty else {
            throw CloudFailure.unavailable
        }
        var result: [String: CloudDeleteMark] = [:]
        for row in try reader.rows("SELECT place,mark,at FROM cloud_delete_marks") {
            guard let mark = CloudLocalMark(rawValue: row.text(1)), !row.text(0).isEmpty else { throw CloudFailure.unavailable }
            result[row.text(0)] = .init(place: row.text(0), mark: mark, at: row.int(2))
        }
        return result
    }
    private func arrivalProjectMarks() throws {
        guard let marks = held.localMarks, let db else { return }
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try db.transaction {
                let ledger = try state()
                for old in try ledger.marks() where marks[old.place] == nil { try ledger.clearMark(at: old.place) }
                for (id, mark) in marks {
                    guard mark.place == id else { throw CloudFailure.invalidRequest }
                    try ledger.putMark(mark)
                }
            }
        }
    }
    private static func openState(_ path: URL) -> BackendCloudBrainFilesDatabase? {
        guard let made = try? BackendCloudBrainFilesDatabase(path: path.path, engineTables: false),
              chmod(path.path, 0o600) == 0, (try? CloudDeleteState(files: made)) != nil else { return nil }
        return made
    }
    private static func setAside(_ url: URL) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        _ = rename(url.path, url.path + ".unreadable-" + String(Int64(Date().timeIntervalSince1970 * 1000)))
    }
    /// Locked only when the saved-passwords key is not here. A Bin that could not be made at all is "unavailable".
    func ready() throws {
        guard keys != nil, file != nil else { throw CloudFailure.secretsLocked }
        guard !problem, db != nil else { throw CloudFailure.unavailable }
    }
    func arrivalReady() throws {
        try ready()
        guard !arrivalDamaged else { throw CloudFailure.unavailable }
    }
    private func mutateState<T>(_ operation: (CloudDeleteState) throws -> T) throws -> T {
        try BackendArrivalW3Keys.withCurrentOwnerMutation { try operation(state()) }
    }
    private func state() throws -> CloudDeleteState {
        try ready()
        guard let db else { throw CloudFailure.unavailable }
        return try CloudDeleteState(files: db)
    }
    /// 22 Dec (0.23.7.8 write storm): inside `batched` a save only marks the holding changed; the outermost scope writes it
    /// ONCE. A capture of 33,420 parts had re-sealed and rewritten the whole (200 MB) holding per part.
    private var batchDepth = 0
    /// Changed in memory and not yet written (deferred inside a batch, or its write failed). The next save writes it.
    private var unsaved = false
    func save() throws {
        if batchDepth > 0 { try ready(); unsaved = true; return }
        try saveNow()
    }
    /// Runs `body` with every save in it deferred to one sealed save at the end. Also saves on the error path when
    /// anything changed, so nothing remembered is lost; the body's own error is the one thrown.
    func batched<T>(_ body: () throws -> T) throws -> T {
        batchDepth += 1
        let result: T
        do { result = try body() } catch {
            batchDepth -= 1
            if batchDepth == 0, unsaved { try? saveNow() }
            throw error
        }
        batchDepth -= 1
        if batchDepth == 0, unsaved { try saveNow() }
        return result
    }
    /// Writes now, even inside a batch (a step whose next step must find it on disk first).
    func saveNow() throws {
        try ready()
        unsaved = true
        guard !failSaves else { throw CloudFailure.unavailable }
        guard let keys, let file else { throw CloudFailure.secretsLocked }
        let combined = try Self.sealed(held, keys: keys, texts: texts)
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try BackendArrivalW3Keys.keeperLease?.require(BackendArrivalB9KeeperTransactions.expected)
            try BackendProjectSecretFilesStore.writePrivate(combined, to: file, root: root)
            let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw CloudFailure.unavailable }
            defer { close(fd) }
            guard fsync(fd) == 0, Self.readBackMatches(fd, SHA256.hash(data: combined), count: combined.count) else { throw CloudFailure.checksumMismatch }
            try BackendCloudBrainMemoryHash.synchronizeDirectory(root)
        }
        unsaved = false
        saves += 1
    }
    /// Read-back check by hash, in pieces: no second full copy of the holding in memory.
    private static func readBackMatches(_ fd: Int32, _ expected: SHA256.Digest, count: Int) -> Bool {
        guard lseek(fd, 0, SEEK_SET) == 0 else { return false }
        var hasher = SHA256(), total = 0
        var buffer = [UInt8](repeating: 0, count: 4 * 1024 * 1024)
        while true {
            let read = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if read < 0 { if errno == EINTR { continue }; return false }
            if read == 0 { break }
            total += read
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<read])) }
        }
        return total == count && hasher.finalize() == expected
    }
    // MARK: Large pieces by name (memory at rest, 31 Dec 2026)

    private static func open(_ data: Data, keys: CloudSecretsStoreKeys, texts: BackendCloudKeptTexts?) throws -> Held {
        let decoder = JSONDecoder()
        if let texts { decoder.userInfo[CloudSecretRecord.textsKey] = texts }
        return try decoder.decode(Held.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: data), using: keys.local))
    }
    /// In the old form every record is written whole: a light one is read from its piece first, and when that fails nothing
    /// is written.
    private static func sealed(_ held: Held, keys: CloudSecretsStoreKeys, texts: BackendCloudKeptTexts?) throws -> Data {
        let encoder = JSONEncoder()
        if held.lightForm != nil, let texts { encoder.userInfo[CloudSecretRecord.textsKey] = texts }
        guard let combined = try AES.GCM.seal(encoder.encode(held), using: keys.local).combined else { throw CloudFailure.secretsLocked }
        return combined
    }
    /// The build this app is (tests set another one), and this Mac's own clock.
    var build = ["CFBundleShortVersionString", "CFBundleVersion"].map { Bundle.main.infoDictionary?[$0] as? String ?? "" }.joined(separator: " ")
    var wall: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// Tests: told the name of each step of the move before it is made; an error stands for that step failing.
    @TaskLocal static var moveStep: (@Sendable (String) throws -> Void)?
    /// A file of this name in the folder: the holding is written in the old form again, whole, and stays so (the way back).
    static let wholeFormFile = "whole-form"
    static let oldFormSuffix = ".before-light"
    private static let newFormSuffix = ".new-form"
    private static let day: Int64 = 86_400_000

    /// After the holding was read. `found`: there was a file. The old form stays in use whenever this cannot be done.
    private func settleForm(found: Bool) {
        guard parts != nil, let file else { return }
        sweepOldForms(except: file)
        if FileManager.default.fileExists(atPath: root.appendingPathComponent(Self.wholeFormFile).path) {
            guard let form = held.lightForm else { return }
            held.lightForm = nil
            do {
                try saveNow()
                unlink(file.path + Self.oldFormSuffix)
                CloudSyncDiagnostics.shared.info("private files of " + source + ": written in the old form again, whole")
            } catch {
                held.lightForm = form; unsaved = false
                CloudSyncDiagnostics.shared.info("private files of " + source + ": the old form could not be written again (" + CloudSecretsLog.cause(error) + "); the new one stays in use")
            }
            return
        }
        if held.lightForm == nil {
            if found { moveToLightForm(file) } else { held.lightForm = .init(at: wall(), by: build) }
        }
        letOldFormGo()
    }
    /// The step from the old form to the new one, once per file. Nothing his is changed before the new file was written
    /// beside the old one, opened again and compared with it; then the old file gets a second name and the new one its place.
    private func moveToLightForm(_ file: URL) {
        guard let keys, let texts else { return }
        let read = held, beside = URL(fileURLWithPath: file.path + Self.newFormSuffix), old = file.path + Self.oldFormSuffix
        var step = ""
        func at(_ name: String) throws { step = name; try Self.moveStep?(name) }
        do {
            try at("reading the pieces back")
            var before = read, lost = 0
            for (id, record) in read.newest where BackendCloudKeptParts.withoutText(record) {
                let found = BackendCloudKeptParts.found(record, keys: keys, texts: texts)
                if found == nil { lost += 1 }
                before.newest[id] = found
            }
            var next = before, light = 0, inside = 0
            for (id, record) in before.newest {
                let made = BackendCloudKeptParts.light(record, keys: keys, texts: texts)   // opens the piece and compares it
                if made.kept != nil { light += 1 }
                else if (made.payload.raw[CloudSecretKept.field].string?.utf8.count ?? 0) >= BackendCloudKeptParts.smallest { inside += 1 }
                next.newest[id] = made
            }
            next.lightForm = .init(at: wall(), by: build)
            try at("writing the new form beside the old file")
            try BackendProjectSecretFilesStore.writePrivate(Self.sealed(next, keys: keys, texts: texts), to: beside, root: root)
            try at("reading the new form back")
            guard let bytes = try BackendAccountFiles.boundedRead(beside, maximum: Int.max) else { throw CloudFailure.unavailable }
            guard try Self.same(Self.open(bytes, keys: keys, texts: texts), before) else { throw CloudFailure.checksumMismatch }
            try at("keeping the old file")
            let naming = old + ".naming"
            unlink(naming)
            guard link(file.path, naming) == 0, rename(naming, old) == 0 else { throw CloudFailure.unavailable }
            unlink(naming)   // both names were the same file already (a stop in the middle of an earlier try)
            try BackendCloudBrainMemoryHash.synchronizeDirectory(root)
            try at("putting the new form in its place")
            guard rename(beside.path, file.path) == 0 else { throw CloudFailure.unavailable }
            held = next
            CloudSyncDiagnostics.shared.info("private files of " + source + ": \(light) pieces are kept in their own sealed files now, \(inside) stay inside"
                + (lost > 0 ? ", \(lost) had no piece left" : "") + "; the old file is kept beside")
            try? BackendCloudBrainMemoryHash.synchronizeDirectory(root)
        } catch {
            unlink(beside.path)
            var one = stat(), two = stat()
            if lstat(old, &one) == 0, lstat(file.path, &two) == 0, one.st_ino == two.st_ino { unlink(old) }   // only the second name
            CloudSyncDiagnostics.shared.info("private files of " + source + ": the new form was not taken, " + step + " failed ("
                + CloudSecretsLog.cause(error) + "); the old form stays in use")
        }
    }
    /// Everything the two hold is the same: the records one by one (a light one by its text's hash), the rest written out.
    private static func same(_ back: Held, _ before: Held) throws -> Bool {
        guard back.skipped == 0, back.newest.count == before.newest.count,
              before.newest.allSatisfy({ back.newest[$0.key] == $0.value }) else { return false }
        func sets(_ held: Held) -> [Set<String>] { [held.sendable, held.deliberate, held.unplaced, held.byHand].map { $0 ?? [] } }
        guard sets(back) == sets(before), (back.arrivalMigratedEpochs ?? []) == (before.arrivalMigratedEpochs ?? []) else { return false }
        func rest(_ held: Held) throws -> Data {
            var rest = held
            rest.newest = [:]; rest.lightForm = nil
            rest.sendable = nil; rest.deliberate = nil; rest.unplaced = nil; rest.byHand = nil; rest.arrivalMigratedEpochs = nil
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try encoder.encode(rest)
        }
        return try rest(back) == rest(before)
    }
    /// The old file is the way back for one version: it goes when a later build has read the new form and a week has passed,
    /// after 30 days in any case, and at once when something is gone from the Bin for good (it would still hold it).
    private func letOldFormGo(now: Bool = false) {
        guard let form = held.lightForm, let file else { return }
        let age = wall() - form.at
        guard now || age >= 30 * Self.day || (form.by != build && age >= 7 * Self.day) else { return }
        let old = file.path + Self.oldFormSuffix
        if unlink(old) == 0 { CloudSyncDiagnostics.shared.info("private files of " + source + ": the old file is removed, the new form is the only one") }
        else if errno != ENOENT { CloudSyncDiagnostics.shared.info("private files of " + source + ": the old file could not be removed (error \(errno))") }
    }
    /// The same for the old file of a key that is not used any more: nobody opens that holding again.
    private func sweepOldForms(except file: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
            where name.hasSuffix(Self.oldFormSuffix) && !name.hasPrefix(file.lastPathComponent) {
            var info = stat()
            let path = root.appendingPathComponent(name).path
            if lstat(path, &info) == 0, wall() - Int64(info.st_ctimespec.tv_sec) * 1000 >= 30 * Self.day { unlink(path) }
        }
    }
    /// A large piece that lies sealed in its own file is not kept in memory as well.
    private func lighten(_ record: CloudSecretRecord) -> CloudSecretRecord {
        guard let keys, let texts else { return record }
        return BackendCloudKeptParts.light(record, keys: keys, texts: texts)
    }

    /// Sealed saves made (tests count them).
    private(set) var saves = 0
    func arrivalOriginal(_ record: CloudSecretRecord, deviceId: String, epoch: Int,
        file: PortablePath) throws -> BackendArrivalW3Keys.Logical {
        try ready()
        guard !arrivalDamaged else { throw CloudFailure.unavailable }
        if let saved = held.arrivalOriginals?[record.recordId]?.last(where: { $0.record == record }) {
            try arrivalActivate(saved)
            return saved
        }
        // A new, previously unversioned local value is admitted once under this owner's durable writer.
        let prior = held.arrivalOriginals?[record.recordId]?.first { $0.identity.versionId == held.arrivalHeads?[record.recordId] }
        let identity = BackendArrivalKeys.Identity(recordId: prior?.identity.recordId ?? (source == BackendCloudBrowserPasswordsDomain.source ? record.recordId : record.sourceId + ":" + record.recordId),
            versionId: UUID().uuidString.lowercased(), parents: prior.map { [$0.identity.versionId] } ?? [],
            originDeviceId: deviceId, modifiedAt: 0)
        let made = BackendArrivalW3Keys.Logical(record: try record.whole(), identity: identity, keyEpoch: epoch, file: file)
        try arrivalAdopt(made)
        try arrivalActivate(made)
        return made
    }
    func arrivalAdopt(_ original: BackendArrivalW3Keys.Logical) throws {
        try ready()
        try BackendArrivalW3Keys.Value.logical(original).validate()
        guard original.record.sourceId == source else { throw CloudFailure.invalidRequest }
        var rows = held.arrivalOriginals?[original.record.recordId] ?? []
        if let old = rows.first(where: { $0.identity.versionId == original.identity.versionId }) {
            guard old == original else { throw CloudFailure.versionChanged }
            return
        }
        rows.append(original)
        let previous = held
        if original.record.kept != nil {   // an original is held whole, whatever becomes of the piece
            rows[rows.count - 1] = .init(record: try original.record.whole(), identity: original.identity, keyEpoch: original.keyEpoch, file: original.file)
        }
        held.arrivalOriginals?[original.record.recordId] = rows
        do { try save() } catch { held = previous; throw error }
    }
    func arrivalActivate(_ original: BackendArrivalW3Keys.Logical) throws {
        try ready()
        guard !arrivalDamaged else { throw CloudFailure.unavailable }
        if held.arrivalHeads?[original.record.recordId] == original.identity.versionId { return }
        let before = held
        held.arrivalHeads?[original.record.recordId] = original.identity.versionId
        do { try save() } catch { held = before; throw error }
    }
    func arrivalKnown() throws -> [BackendArrivalW3Keys.Logical] {
        try ready()
        guard !arrivalDamaged else { throw CloudFailure.unavailable }
        return (held.arrivalOriginals ?? [:]).compactMap { id, rows in
            guard !isDeleted(id), let head = held.arrivalHeads?[id] else { return nil }
            return rows.first { $0.identity.versionId == head }
        }
    }
    func arrivalCatalog(_ index: ArrivalVerifiedIndex) throws {
        try ready()
        guard !arrivalDamaged, let publication = index.publication,
            publication.generation == index.generation, publication.inventory == index.inventory,
            publication.members == index.members, index.scanComplete else { throw CloudFailure.unavailable }
        let before = held
        if let intent = publication.deleteIntent {
            guard let committedAt = publication.committedAt, committedAt > 0 else { throw CloudFailure.unavailable }
            if let old = held.arrivalVerifiedRemovals?[intent.group], old.generation.value > publication.generation.value { throw CloudFailure.versionChanged }
            held.arrivalVerifiedRemovals?[intent.group] = publication
            held.arrivalVerifiedEntries?[intent.group] = index.entries.filter { $0.removed?.group == intent.group }
        }
        for entry in index.entries where entry.kind == "keys" || entry.kind == "browser-logins" {
            for rows in (held.arrivalOriginals ?? [:]).values where rows.contains(where: { $0.identity.versionId == entry.versionId && $0.identity.recordId == entry.recordId }) {
                guard let original = rows.first(where: { $0.identity.versionId == entry.versionId }),
                    original.identity.parents == entry.parents, original.identity.originDeviceId == entry.originDeviceId,
                    original.identity.modifiedAt == entry.modifiedAt else { throw CloudFailure.versionChanged }
                held.arrivalPublications?[entry.versionId] = publication
                if let accepted = publication.committedAt, accepted > 0, accepted <= Int64.max - CloudBinGroup.retentionMilliseconds {
                    for replaced in rows where replaced.identity.versionId != entry.versionId
                        && replaced.identity.versionId != held.arrivalHeads?[replaced.record.recordId] {
                        if held.arrivalUntil?[replaced.identity.versionId] == nil {
                            held.arrivalUntil?[replaced.identity.versionId] = accepted + CloudBinGroup.retentionMilliseconds
                        }
                    }
                }
            }
        }
        do { try save() } catch { held = before; throw error }
    }
    /// Catalog handover retains the exact body descriptor already checked against this keeper's original.
    /// It never changes the live credential or manufactures an original from metadata alone.
    func arrivalRememberCatalog(_ entries: [ArrivalEntry], originals: [BackendArrivalW3Keys.Logical] = []) throws {
        try arrivalReady()
        var adopted = held.arrivalCatalogEntries ?? [:]
        var retained = held.arrivalOriginals ?? [:]
        for original in originals {
            try BackendArrivalW3Keys.Value.logical(original).validate()
            guard original.record.sourceId == source else { throw CloudFailure.invalidRequest }
            var rows = retained[original.record.recordId] ?? []
            if let old = rows.first(where: { $0.identity.versionId == original.identity.versionId }) {
                guard old == original else { throw CloudFailure.versionChanged }
            } else { rows.append(original) }
            retained[original.record.recordId] = rows
        }
        for entry in entries {
            guard let original = retained.values.flatMap({ $0 }).first(where: {
                $0.identity.recordId == entry.recordId && $0.identity.versionId == entry.versionId
            }) else {
                throw CloudFailure.unavailable
            }
            try BackendArrivalB3SecretAccess.validate(entry, original: original)
            if let old = adopted[entry.versionId], old != entry { throw CloudFailure.versionChanged }
            adopted[entry.versionId] = entry
        }
        let before = held
        held.arrivalCatalogEntries = adopted
        held.arrivalOriginals = retained
        do { try save() } catch { held = before; throw error }
    }
    func arrivalLegacy(_ operation: CloudOperation, origin: CloudImportOrigin, version: String) throws {
        try ready()
        if let old = held.arrivalLegacyOperations?[version] {
            guard old == operation else { throw CloudFailure.versionChanged }
            return
        }
        let before = held
        held.arrivalLegacyOperations?[version] = operation
        held.arrivalLegacyReceipts?[version] = origin
        do { try save() } catch { held = before; throw error }
    }
    func arrivalFind(recordId: String, version: String) throws -> BackendArrivalW3Keys.Logical? {
        try arrivalReady()
        return (held.arrivalOriginals ?? [:]).values.flatMap { $0 }.first {
            $0.identity.recordId == recordId && $0.identity.versionId == version
        }
    }
    func arrivalVersion(recordId: String, version: String, now: Int64) throws -> BackendArrivalW3Keys.Logical? {
        guard let original = try arrivalFind(recordId: recordId, version: version) else { return nil }
        if isDeleted(original.record.recordId) {
            return held.bin.values.contains(where: {
                $0.record == original.record && $0.until > now && $0.binnedAt != nil
            }) ? original : nil
        }
        if held.arrivalHeads?[original.record.recordId] == version { return original }
        guard let until = held.arrivalUntil?[version] else { throw CloudFailure.unavailable }
        return until > now ? original : nil
    }
    func arrivalAuthored(_ original: BackendArrivalW3Keys.Logical, record: CloudSecretRecord,
        deviceId: String, at: Int64, parents: [String]) throws -> BackendArrivalW3Keys.Logical {
        try ready()
        guard let keys, at > 0 else { throw CloudFailure.secretsLocked }
        let authored = BackendArrivalW3Keys.Logical(record: record,
            identity: .init(recordId: original.identity.recordId, versionId: UUID().uuidString.lowercased(),
                parents: parents, originDeviceId: deviceId, modifiedAt: at), keyEpoch: keys.epoch, file: original.file)
        try arrivalAdopt(authored)
        try remember(record)
        try restored(record.recordId, keepHandMark: false)
        try markDeliberate(record.recordId)
        try adoptVersion(record, authored.identity.versionId)
        try arrivalActivate(authored)
        return authored
    }
    func arrivalHead(_ record: String) throws -> BackendArrivalW3Keys.Logical? {
        try arrivalReady()
        guard let version = held.arrivalHeads?[record] else { return nil }
        return held.arrivalOriginals?[record]?.first { $0.identity.versionId == version }
    }
    func arrivalWasPublished(_ pending: BackendArrivalW8Delete.PendingPublication) -> Bool {
        held.arrivalAcceptedPending?[pending.intent.group] == pending && held.arrivalReceipts?[pending.intent.group] != nil
    }
    func arrivalBegin(_ transaction: ArrivalTransaction) throws {
        try arrivalReady()
        try transaction.pending.validate()
        guard let scope = CloudDeleteScope(rawValue: transaction.pending.intent.scope),
            transaction.originals.count == transaction.expected.count else { throw CloudFailure.invalidRequest }
        let authored = try BackendArrivalW8Delete.publication(transaction.expected, scope: scope, actor: transaction.actor)
        guard authored.entries == transaction.pending.entries, authored.intent == transaction.pending.intent else {
            throw CloudFailure.versionChanged
        }
        for (entry, original) in zip(transaction.expected, transaction.originals) {
            guard original.record.sourceId == source else { throw CloudFailure.invalidRequest }
            try BackendArrivalB3SecretAccess.validate(entry, original: original)
            guard try arrivalFind(recordId: entry.recordId, version: entry.versionId) == original else {
                throw CloudFailure.versionChanged
            }
        }
        let group = transaction.pending.intent.group
        if let accepted = held.arrivalAcceptedPending?[group] {
            guard accepted == transaction.pending else { throw CloudFailure.versionChanged }
            return
        }
        if let old = held.arrivalTransactions?[group] {
            guard old.pending == transaction.pending, old.originals == transaction.originals,
                old.expected == transaction.expected, old.actor == transaction.actor else { throw CloudFailure.versionChanged }
            return
        }
        let before = held
        held.arrivalTransactions?[group] = transaction
        do { try save() } catch { held = before; throw error }
    }
    func arrivalAlreadyRemoved(_ record: CloudSecretRecord, group: String) -> Bool {
        held.removals[record.recordId]?.fields[CloudDeleteTravel.group] == group && isDeleted(record.recordId)
    }
    func arrivalComplete(_ group: String) throws {
        let before = held
        guard held.arrivalTransactions?[group] != nil else { throw CloudFailure.versionChanged }
        held.arrivalTransactions?[group]?.complete = true
        do { try save() } catch { held = before; throw error }
    }
    func arrivalTransactions() throws -> [ArrivalTransaction] {
        try arrivalReady()
        return (held.arrivalTransactions ?? [:]).values.sorted { $0.pending.intent.group < $1.pending.intent.group }
    }
    func arrivalPending() throws -> [BackendArrivalW8Delete.PendingPublication] {
        try arrivalTransactions().filter(\.complete).map { transaction in
            .init(entries: transaction.pending.entries, intent: transaction.pending.intent,
                publicationReceipt: transaction.receipt)
        }
    }
    /// The first durable owner acknowledgement does not clear the action. A crash can replay this
    /// exact service receipt without publishing a second generation or changing its retention time.
    func arrivalRecordPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
        receipt: ArrivalIndexPublished) throws {
        try arrivalReady()
        _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
        let group = pending.intent.group
        guard !(held.arrivalReceipts ?? [:]).contains(where: { $0.key != group && $0.value.requestId == receipt.requestId }),
            !(held.arrivalTransactions ?? [:]).contains(where: { $0.key != group && $0.value.receipt?.requestId == receipt.requestId }) else {
            throw CloudFailure.versionChanged
        }
        if let accepted = held.arrivalAcceptedPending?[group] {
            guard accepted == pending, held.arrivalReceipts?[group] == receipt else { throw CloudFailure.versionChanged }
            return
        }
        guard let transaction = held.arrivalTransactions?[group], transaction.complete,
            transaction.pending == pending else { throw CloudFailure.versionChanged }
        if let old = transaction.receipt {
            guard old == receipt else { throw CloudFailure.versionChanged }
            return
        }
        let before = held
        held.arrivalTransactions?[group]?.receipt = receipt
        do { try save() } catch { held = before; throw error }
    }
    func arrivalPublished(_ pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished) throws {
        try arrivalReady()
        try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
        let group = pending.intent.group
        if let accepted = held.arrivalAcceptedPending?[group] {
            guard accepted == pending, held.arrivalReceipts?[group] == receipt else { throw CloudFailure.versionChanged }
            return
        }
        guard let transaction = held.arrivalTransactions?[group], transaction.complete,
            transaction.pending == pending, transaction.receipt == receipt else { throw CloudFailure.versionChanged }
        let acceptedAt = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
        let before = held
        do {
            try arrivalAccepted(group: group, at: acceptedAt)
            held.arrivalReceipts?[group] = receipt
            held.arrivalAcceptedPending?[group] = pending
            held.arrivalTransactions?[group] = nil
            try save()
        } catch { held = before; throw error }
    }
    func arrivalRequireVerified(_ entry: ArrivalEntry, intent: CloudDeleteIntent,
        generation: ArrivalCounter, at: Int64) throws {
        try ready()
        guard let answer = held.arrivalVerifiedRemovals?[intent.group], let captured = answer.deleteIntent,
            answer.generation == generation, answer.committedAt == at, at > 0,
            captured.group == intent.group, captured.mac == intent.mac, captured.by == intent.by.rawValue,
            captured.scope == intent.scope.rawValue, captured.at == intent.at,
            captured.session == intent.session, captured.agent == intent.agent,
            held.arrivalVerifiedEntries?[intent.group]?.contains(where: {
                $0.kind == entry.kind && $0.recordId == entry.recordId && $0.projectId == entry.projectId
                    && $0.rootId == entry.rootId && $0.parents.contains(entry.versionId)
                    && $0.removed?.place?.raw.string == intent.place
            }) == true else { throw CloudFailure.unavailable }
    }
    func arrivalReceived(group: String, generation: ArrivalCounter, at: Int64) throws {
        guard generation.value > 0, at > 0 else { throw CloudFailure.invalidRequest }
        if let old = held.arrivalReceived?[group], old.value > generation.value { throw CloudFailure.versionChanged }
        let before = held
        try arrivalAccepted(group: group, at: at)
        held.arrivalReceived?[group] = generation
        do { try save() } catch { held = before; throw error }
    }
    private func arrivalAccepted(group: String, at: Int64) throws {
        guard at > 0, at <= Int64.max - CloudBinGroup.retentionMilliseconds else { throw CloudFailure.invalidRequest }
        for (key, row) in held.bin where row.actor.group == group {
            held.bin[key] = .init(item: row.item, actor: row.actor, record: row.record,
                until: at + CloudBinGroup.retentionMilliseconds, binnedAt: at)
        }
    }
    func arrivalPublication(_ version: String) throws -> ArrivalIndexAnswer? {
        try ready()
        return held.arrivalPublications?[version]
    }
    func version(_ record: CloudSecretRecord) throws -> String {
        if held.newest[record.recordId] == record, let version = held.wireHeads?[record.recordId] { return version }
        return try fingerprint(record)
    }
    private func fingerprint(_ record: CloudSecretRecord) throws -> String {
        try ready()
        guard let keys else { throw CloudFailure.secretsLocked }
        return keys.shared(Data("removed-version\n".utf8) + (try CloudSecretsCanonical.encode(record)))
    }
    func remember(_ record: CloudSecretRecord) throws {
        try ready()
        let id = record.recordId
        if let known = held.newest[id], known == record {
            // The same value, now light (or in this key's pieces): nothing to write for it.
            if texts != nil, known.kept == nil || known.kept?.texts.place != texts?.place {
                let light = lighten(record)
                if light.kept != nil { held.newest[id] = light }
            }
            return
        }
        let record = lighten(record)
        if let old = held.newest[id] {
            let mark = try earlier(old)
            if !(held.history[id] ?? []).contains(mark) { held.history[id, default: []].append(mark) }
            // Changed content is an ordinary edit again: it goes out in the old form (decision 6).
            let before = old.payload.raw["mark"].string, after = record.payload.raw["mark"].string
            if before == nil || before != after { held.deliberate?.remove(id) }
            // The agreed secret under another name here is still the agreed one.
            if sameSecret?(old, record) == true, let agreed = held.exchanged?[id], try Self.valueDigest(old) == agreed {
                held.exchanged?[id] = try Self.valueDigest(record)
            }
        }
        held.newest[id] = record
        held.wireHeads?[id] = nil
        try save()
    }
    /// The replaced value as J-7 remembers it. A light one whose piece is gone or damaged is remembered without its
    /// fingerprint: the new value must not wait for a text nobody has any more.
    private func earlier(_ old: CloudSecretRecord) throws -> Version {
        let mark = old.payload.raw["mark"].string
        do { return .init(version: try version(old), digest: try fingerprint(old), fileMark: mark) }
        catch {
            guard let kept = old.kept, (try? old.whole()) == nil else { throw error }
            CloudSyncDiagnostics.shared.info("private files of " + source + ": a replaced piece could not be read (" + CloudSecretsLog.cause(error) + "); the new one is kept")
            return .init(version: held.wireHeads?[old.recordId] ?? "unread-" + kept.sha256, digest: nil, fileMark: mark)
        }
    }
    /// The same sealed holding, before a J-7 replacement or an ordinary incoming replacement. Not a second
    /// credential store and never a tool-readable history. A person's Bin purge also removes its matching copies.
    /// Decision 8: only the newest `safetyPerItem` per item and `safetyInAll` in all are kept.
    func keepSafety(_ record: CloudSecretRecord, at: Int64) throws {
        try ready()
        let record = try record.whole()   // a safety copy holds its own bytes
        var kept = held.safety ?? [:]
        kept[try fingerprint(record)] = .init(record: record, at: at)
        for (_, rows) in Dictionary(grouping: kept, by: { $0.value.record.recordId }) where rows.count > Self.safetyPerItem {
            for row in rows.sorted(by: { $0.value.at > $1.value.at }).dropFirst(Self.safetyPerItem) { kept[row.key] = nil }
        }
        if kept.count > Self.safetyInAll {
            for row in kept.sorted(by: { $0.value.at > $1.value.at }).dropFirst(Self.safetyInAll) { kept[row.key] = nil }
        }
        held.safety = kept
        try save()
    }
    func newest(_ id: String) -> CloudSecretRecord? { held.newest[id] }
    /// Not keyed (it must outlive a change of the saved-passwords key); it lies only inside the sealed holding.
    static func valueDigest(_ record: CloudSecretRecord) throws -> String { CloudSecretsCrypto.hash(try CloudSecretsCanonical.encode(record)) }
    /// This value is now the same here and in Cloud: taken from there, or read back by it after an upload.
    func exchanged(_ record: CloudSecretRecord, at: Int64? = nil) throws {
        try ready()
        let digest = try Self.valueDigest(record), known = held.exchangedAt?[record.recordId]
        let same = held.exchanged?[record.recordId] == digest
        let at = same ? [known, at].compactMap { $0 }.max() : at
        guard !same || known != at else { return }
        held.exchanged = (held.exchanged ?? [:]).merging([record.recordId: digest]) { _, new in new }
        var times = held.exchangedAt ?? [:]
        times[record.recordId] = at
        held.exchangedAt = times
        try save()
    }
    /// The value of the last look, only while it still is the one last exchanged with Cloud; nil: changed here since,
    /// never exchanged, or the arriving record is a change from before the one this Mac sent.
    func unchangedSinceExchange(_ id: String) -> CloudSecretRecord? {
        guard let record = held.newest[id], let agreed = held.exchanged?[id], (try? Self.valueDigest(record)) == agreed else { return nil }
        if let theirs = CloudSecretsArriving.changedAt {
            // An old value sent again, its time not known: it never replaces a different one.
            if theirs == CloudSecretsArriving.beforeTimes { return nil }
            if let mine = held.exchangedAt?[id], theirs < mine { return nil }
        }
        return record
    }
    func agreedAt(_ record: CloudSecretRecord) -> Int64? {
        guard let agreed = held.exchanged?[record.recordId], (try? Self.valueDigest(record)) == agreed else { return nil }
        return held.exchangedAt?[record.recordId] ?? CloudSecretsArriving.beforeTimes
    }
    func notYetExchanged() -> [CloudSecretRecord] {
        held.newest.values.filter { record in (try? Self.valueDigest(record)) != held.exchanged?[record.recordId] }
    }
    func knownIds() -> [String] { Array(held.newest.keys).sorted() }
    func hasVersion(_ record: CloudSecretRecord) throws -> Bool {
        if held.newest[record.recordId] == record { return true }
        let value = try fingerprint(record)
        return (held.history[record.recordId] ?? []).contains { ($0.digest ?? $0.version) == value }
    }
    /// Decision 6: a version id only for a deliberate Put back / Put in Cloud again; every other upload keeps the form
    /// build 5e1ecbae2 reads (nil).
    func uploadVersion(_ record: CloudSecretRecord) throws -> String? {
        guard held.deliberate?.contains(record.recordId) == true else { return nil }
        try remember(record)
        guard held.deliberate?.contains(record.recordId) == true else { return nil }
        if let version = held.wireHeads?[record.recordId] { return version }
        if held.wireHeads == nil { held.wireHeads = [:] }
        let version = UUID().uuidString.lowercased()
        held.wireHeads?[record.recordId] = version
        try save()
        return version
    }
    func markDeliberate(_ id: String) throws {
        if held.deliberate == nil { held.deliberate = [] }
        guard held.deliberate?.insert(id).inserted == true else { return }
        try save()
    }
    func earlierVersion(_ id: String, _ version: String) -> Bool {
        held.wireHeads?[id] != version && (held.history[id] ?? []).contains { $0.version == version }
    }
    func newVersion(_ id: String, _ version: String) -> Bool { held.wireHeads?[id] != version }
    func adoptVersion(_ record: CloudSecretRecord, _ version: String) throws {
        try remember(record)
        if let old = held.wireHeads?[record.recordId], old != version {
            held.history[record.recordId, default: []].append(.init(version: old, digest: try fingerprint(record), fileMark: record.payload.raw["mark"].string))
        }
        if held.wireHeads == nil { held.wireHeads = [:] }
        held.wireHeads?[record.recordId] = version
        try save()
    }
    func matches(_ record: CloudSecretRecord, _ removal: CloudSecretRemoval) throws -> Bool {
        // A leaked password must go everywhere (lead, 15 Nov): the removal applies whenever the CURRENT value here equals
        // the removed value, whatever happened in between (X, Y and back to X). Only a different current value refuses.
        if held.newest[record.recordId] == record, let version = held.wireHeads?[record.recordId], version == removal.version { return true }
        if held.removals[record.recordId] == removal, removal.removed == record { return true }
        let digest = try fingerprint(record)
        return removal.version == digest || removal.removedDigest == digest
    }
    func fileMarks(_ id: String) -> [String] {
        (held.history[id] ?? []).compactMap(\.fileMark) + (held.newest[id]?.payload.raw["mark"].string.map { [$0] } ?? [])
    }
    func mark(_ id: String) throws -> CloudDeleteMark? {
        try ready()
        if let marks = held.localMarks { return marks[id] }
        return try state().mark(at: id)
    }
    func mark(_ id: String, _ mark: CloudLocalMark, at: Int64) throws {
        try changeMark(id, to: .init(place: id, mark: mark, at: at))
    }
    func clearMark(_ id: String) throws { try changeMark(id, to: nil) }
    /// Several at once (15 Dec, SYNC-WRITES.md part 15): ONE sealed save. The sealed state holds everything (3.1 MB on the
    /// MacBook), and after a cold boot 56 files of one plugin folder went at once: 56 whole rewrites before.
    func mark(_ ids: [String], _ mark: CloudLocalMark, at: Int64) throws {
        guard !ids.isEmpty else { return }
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            let before = held
            var marks = try held.localMarks ?? Dictionary(uniqueKeysWithValues: state().marks().map { ($0.place, $0) })
            for id in ids { marks[id] = .init(place: id, mark: mark, at: at) }
            held.localMarks = marks
            do { try save() } catch { held = before; throw error }
            try arrivalProjectMarks()
        }
    }
    private func changeMark(_ id: String, to mark: CloudDeleteMark?) throws {
        try BackendArrivalW3Keys.withCurrentOwnerMutation {
            let before = held
            var marks = try held.localMarks ?? Dictionary(uniqueKeysWithValues: state().marks().map { ($0.place, $0) })
            marks[id] = mark
            held.localMarks = marks
            do { try save() } catch { held = before; throw error }
            try arrivalProjectMarks()
        }
    }
    func intent(_ id: String) throws -> CloudDeleteIntent? { try state().intent(at: id) }
    /// Keeps a by-hand "Not on this Mac" mark in mind while an arriving removal covers it (see `restored`).
    func keepHandMark(_ id: String) throws {
        if held.byHand == nil { held.byHand = [] }
        guard held.byHand?.insert(id).inserted == true else { return }
        try save()
    }
    /// The Bin row and the removal are saved (sealed) first; the intent is written LAST, only after that save
    /// succeeded (decision 2). Any failure leaves the holding as it was and no intent.
    func prepare(_ record: CloudSecretRecord, item: CloudDeleteItem, scope: CloudDeleteScope, actor: CloudDeleteActor, travel: Bool = true,
                 binnedAt: Int64? = nil) throws -> CloudSecretRemoval {
        try ready()
        guard UUID(uuidString: actor.group) != nil, actor.at > 0, actor.at <= Self.latestAt else { throw CloudDeleteRuleError.invalidState }
        let intent = actor.intent(place: record.recordId, scope: scope)
        let record = try record.whole()   // the Bin and the removal hold their own bytes, as always
        let before = held
        var fields: [String: String] = [:]
        CloudDeleteTravel.write(intent, into: &fields)
        let removal = CloudSecretRemoval(sourceId: record.sourceId, recordId: record.recordId, domain: record.domain,
            version: try version(record), fields: fields, mac: actor.mac, macName: actor.macName, at: actor.at, removed: record, removedDigest: try fingerprint(record))
        held.republications?[record.recordId] = nil
        held.deliberate?.remove(record.recordId)
        held.removals[record.recordId] = removal
        if held.sendable == nil { held.sendable = [] }
        if travel { held.sendable?.insert(record.recordId) } else { held.sendable?.remove(record.recordId) }
        held.bin[binKey(actor.group, record.recordId)] = .init(item: item, actor: actor, record: record,
            until: actor.at + CloudBinGroup.retentionMilliseconds, binnedAt: binnedAt)
        do { try save() } catch { held = before; throw error }
        do { try mutateState { try $0.putIntent(intent) } } catch { held = before; try? save(); throw error }
        return removal
    }
    /// Decision 2: the intent is cleared whatever happens here. When this cannot be completed, the Bin copy (sealed
    /// by `prepare`) stays, but the removal neither travels nor counts as done on this Mac.
    func finish(_ removal: CloudSecretRemoval, unplaced: Bool = false) throws {
        let id = removal.recordId
        defer { try? mutateState { try $0.clearIntent(at: id) } }
        let before = held
        held.removals[id] = removal
        if held.localRemovals == nil { held.localRemovals = [:] }
        let cloud = removal.fields[CloudDeleteTravel.scope] == "cloud"
        held.localRemovals?[id] = cloud ? .cloud : .everywhere
        if held.unplaced == nil { held.unplaced = [] }
        if unplaced && !cloud { held.unplaced?.insert(id) } else { held.unplaced?.remove(id) }
        do {
            try save()
            try mark(id, cloud ? .onlyOnThisMac : .notOnThisMac, at: removal.at)
        } catch {
            held = before; held.sendable?.remove(id); try? save()
            throw error
        }
    }
    /// What `prepare` replaces, so a removal that could not be completed (the value changed, a link in the
    /// way, the owner refused) is undone exactly: no stray Bin row, no leftover intent that a later look could
    /// mistake for this delete, and an earlier removal of the same item stays as it was.
    struct Undo { let id: String; let before: Held }
    func undo(for id: String, group: String) -> Undo { .init(id: id, before: held) }
    /// Decision 2: the intent goes FIRST, whether or not the rest can be saved.
    func cancel(_ undo: Undo) throws {
        try? mutateState { try $0.clearIntent(at: undo.id) }
        held = undo.before
        try save()
    }
    func pending() throws -> [CloudSecretRemoval] {
        try ready()
        return try held.removals.values.filter { removal in
            guard held.sendable?.contains(removal.recordId) == true, held.localRemovals?[removal.recordId] != nil else { return false }
            return try state().intent(at: removal.recordId) == nil
        }
    }
    func removal(_ id: String) -> CloudSecretRemoval? { held.removals[id] }
    func isDeleted(_ id: String) -> Bool { held.localRemovals?[id] == .everywhere }
    func isUnplaced(_ id: String) -> Bool { held.unplaced?.contains(id) == true }
    /// The file of an unplaced removal went into the Bin after all: from now on it counts as applied here.
    func placedUnplaced(_ id: String) throws {
        guard held.unplaced?.remove(id) != nil else { return }
        try save()
    }
    func superseded(_ removal: CloudSecretRemoval) -> Bool {
        held.republications?[removal.recordId] == removal.fields[CloudDeleteTravel.group]
    }
    func validate(_ removal: CloudSecretRemoval) throws {
        guard removal.at > 0, removal.at <= Self.latestAt else { throw CloudFailure.invalidRequest }
        if let removed = removal.removed {
            guard removed.sourceId == removal.sourceId, removed.recordId == removal.recordId,
                  removed.domain == removal.domain else { throw CloudFailure.invalidRequest }
            // Equality here is against this account's independently opened sealed holding, not
            // against an incoming echo. Old keyed fingerprints remain valid after an epoch move.
            if held.removals[removal.recordId] != removal,
                try fingerprint(removed) != (removal.removedDigest ?? removal.version) { throw CloudFailure.invalidRequest }
        }
    }
    /// Decision 5: room in the Bin for one more copy that arrived only inside a removal.
    func roomForCarried(_ record: CloudSecretRecord) -> Bool {
        guard held.bin.count < Self.carriedRows, let size = try? CloudSecretsCanonical.encode(record).count else { return false }
        var total = size
        for row in held.bin.values {
            total += (try? CloudSecretsCanonical.encode(row.record).count) ?? 0
            if total > Self.carriedBytes { return false }
        }
        return true
    }
    func republication(_ id: String) -> String? { held.republications?[id] }
    func reintroduces(_ id: String, group: String) -> Bool {
        held.removals[id]?.fields[CloudDeleteTravel.group] == group
    }
    /// The item is back in sync. `keepHandMark`: an arrival ended a removal that had covered his own by-hand mark, so
    /// that mark stays (it never comes back by itself). His own press or his own file passes false.
    func restored(_ id: String, keepHandMark: Bool = true) throws {
        if let group = held.removals[id]?.fields[CloudDeleteTravel.group] {
            if held.republications == nil { held.republications = [:] }
            held.republications?[id] = group
            if let record = held.newest[id], let version = held.wireHeads?[id] {
                held.history[id, default: []].append(.init(version: version, digest: try fingerprint(record), fileMark: record.payload.raw["mark"].string))
                held.wireHeads?[id] = nil
            }
        }
        held.removals[id] = nil
        held.sendable?.remove(id)
        held.localRemovals?[id] = nil
        held.unplaced?.remove(id)
        let hand = held.byHand?.remove(id) != nil
        // On disk before its intent and mark change, also inside a batch.
        try saveNow()
        try? mutateState { try $0.clearIntent(at: id) }
        if hand && keepHandMark {
            let at = (try mark(id))?.at ?? 0
            try mark(id, .notOnThisMac, at: at)
        } else {
            try clearMark(id)
        }
    }
    /// Decision 8: rows gone for good after 30 days; then the Bin's live rows. `now` is the SERVICE clock (nil while
    /// it is not known here: nothing ages).
    func entries(now: Int64?) throws -> [Binned] {
        try ready()
        try expire(now: now)
        return try held.bin.values.filter { try state().intent(at: $0.item.id) == nil }
    }
    /// The Bin never empties early (lead, 15 Nov): a row goes only when BOTH the removal's date and the date this Mac put
    /// it into the Bin are 30 days old by the service clock. A wall clock set forward, or an old removal applied late by a
    /// Mac that was off for weeks, never shortens its 30 days here. A row binned while the clock was unknown counts from
    /// the first moment it is known.
    func expire(now: Int64?) throws {
        try ready()
        letOldFormGo()
        guard let now, now > 0 else { return }
        var filled = false
        let expired = Set((held.arrivalUntil ?? [:]).filter { $0.value <= now }.keys)
        if !expired.isEmpty {
            for (id, originals) in held.arrivalOriginals ?? [:] {
                let remaining = originals.filter { original in
                    !expired.contains(original.identity.versionId) || held.arrivalHeads?[id] == original.identity.versionId
                        || held.bin.values.contains(where: { $0.record == original.record })
                }
                if remaining.count != originals.count {
                    let kept = Set(remaining.map { $0.identity.versionId })
                    for original in originals where !kept.contains(original.identity.versionId) {
                        held.arrivalLegacyOperations?[original.identity.versionId] = nil
                        held.arrivalLegacyReceipts?[original.identity.versionId] = nil
                        held.arrivalPublications?[original.identity.versionId] = nil
                        held.arrivalUntil?[original.identity.versionId] = nil
                    }
                    held.arrivalOriginals?[id] = remaining; filled = true
                }
            }
        }
        for (key, row) in held.bin where row.binnedAt == nil { held.bin[key]?.binnedAt = now; filled = true }
        let window = CloudBinGroup.retentionMilliseconds
        let old = held.bin.filter { $0.value.until <= now && ($0.value.binnedAt ?? now) <= now - window }
        guard !old.isEmpty else { if filled { try save() }; return }
        try drop(Set(old.keys), safetyToo: false)
    }
    func groups(now: Int64?) throws -> [CloudBinGroup] {
        let grouped = Dictionary(grouping: try entries(now: now), by: { $0.actor.group })
        return grouped.values.compactMap { entries in
            guard let first = entries.first else { return nil }
            let a = first.actor
            return .init(id: a.group, by: a.by, macName: a.macName, session: a.session, agent: a.agent, at: a.at,
                         items: entries.map(\.item).sorted { $0.name < $1.name })
        }.sorted { $0.at > $1.at }
    }
    /// Decision 8: a row that was put back is no longer listed.
    func putBackDone(group: String, id: String) throws {
        guard held.bin.removeValue(forKey: binKey(group, id)) != nil else { return }
        try save()
    }
    func forgetBin(_ items: [CloudDeleteItem]) throws {
        try ready()
        let ids = Set(items.map(\.id))
        try drop(Set(held.bin.filter { ids.contains($0.value.item.id) }.keys), safetyToo: true)
    }
    private func drop(_ keys: Set<String>, safetyToo: Bool) throws {
        let gone = keys.compactMap { held.bin[$0] }
        for key in keys { held.bin[key] = nil }
        if safetyToo {
            let ids = Set(gone.map(\.item.id))
            held.safety = held.safety?.filter { !ids.contains($0.value.record.recordId) }
        }
        for row in gone where !held.bin.values.contains(where: { $0.item.id == row.item.id }) {
            let record = row.record
            let keepLocal = (try mark(record.recordId))?.mark == .onlyOnThisMac
            let removedVersions = (held.arrivalOriginals?[record.recordId] ?? []).filter {
                $0.record == record && !(keepLocal && held.arrivalHeads?[record.recordId] == $0.identity.versionId)
            }.map { $0.identity.versionId }
            held.arrivalOriginals?[record.recordId]?.removeAll { removedVersions.contains($0.identity.versionId) }
            if let head = held.arrivalHeads?[record.recordId], removedVersions.contains(head) { held.arrivalHeads?[record.recordId] = nil }
            for version in removedVersions {
                held.arrivalLegacyOperations?[version] = nil; held.arrivalLegacyReceipts?[version] = nil
                held.arrivalUntil?[version] = nil; held.arrivalPublications?[version] = nil
            }
            // Do not retain a second copy of a gone Bin row in the J-7 history or the cached head.
            if held.newest[record.recordId] == record, try mark(record.recordId)?.mark == .notOnThisMac {
                held.newest[record.recordId] = nil
            }
            if let removal = held.removals[record.recordId] {
                held.removals[record.recordId] = .init(sourceId: removal.sourceId, recordId: removal.recordId, domain: removal.domain,
                    version: removal.version, fields: removal.fields, mac: removal.mac, macName: removal.macName, at: removal.at, removedDigest: removal.removedDigest)
            }
        }
        try save()
        if !gone.isEmpty { letOldFormGo(now: true) }
    }
    func marks() throws -> [CloudDeleteMark] {
        try ready()
        if let marks = held.localMarks { return marks.values.sorted { ($0.at, $0.place) < ($1.at, $1.place) } }
        return try state().marks()
    }
    private func binKey(_ group: String, _ id: String) -> String { group + "/" + id }
}

/// A saved-password owner uses its existing capture/merge writers. `remove` is compare-and-remove, supplied by
/// the real owner; it must not remove a changed value. Tools receive only CloudDeleteOwning's ordinary actions.
/// Review fix 1: who removed an item outside the app, and this Mac's own id and name for an AI removal's record.
public struct BackendCloudKeysVanished: Sendable {
    public let who: @Sendable (_ id: String, _ lastSeen: Int64, _ goneAt: Int64) async -> CloudDeleteWitnessAnswer
    public let device: @Sendable () async -> String?
    public let deviceName: @Sendable () async -> String
    /// false: only this Mac's id and name are given (a Cloud-only retire); an absent item is never judged.
    public let judgesAbsence: Bool
    public init(who: @escaping @Sendable (_ id: String, _ lastSeen: Int64, _ goneAt: Int64) async -> CloudDeleteWitnessAnswer,
                device: @escaping @Sendable () async -> String?, deviceName: @escaping @Sendable () async -> String, judgesAbsence: Bool = true) {
        self.who = who; self.device = device; self.deviceName = deviceName; self.judgesAbsence = judgesAbsence
    }
    /// Only this Mac's id and name (review fix D: API keys retire an old id from Cloud; nothing is judged).
    public static func identityOnly(device: @escaping @Sendable () async -> String?, deviceName: @escaping @Sendable () async -> String) -> Self {
        .init(who: { _, _, _ in .cannotKnow }, device: device, deviceName: deviceName, judgesAbsence: false)
    }
}

private final class BackendProjectSecretFilesSavedSignals: @unchecked Sendable {
    private let lock = NSLock()
    private var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    func changed() {
        let current = lock.withLock { Array(listeners.values) }
        for listener in current { listener.yield(()) }
    }
    func stream() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream { continuation in
            lock.withLock { listeners[id] = continuation }
            continuation.onTermination = { [weak self] _ in self?.remove(id) }
        }
    }
    private func remove(_ id: UUID) { _ = lock.withLock { listeners.removeValue(forKey: id) } }
}

/// What a saved secret belongs to (a server's address and user, a connection) and the secret itself, both only as hashes.
public struct BackendCloudReplaceableSecret: Equatable, Sendable {
    let place: String
    let secret: String
    init(place: [String], secret: [String]) throws {
        self.place = CloudSecretsCrypto.hash(try JSONEncoder().encode(place))
        self.secret = CloudSecretsCrypto.hash(try JSONEncoder().encode(secret))
    }
}
public actor BackendProjectSecretFilesSavedDeleteOwner: CloudImportRetryReadiness, CloudSecretsLogicalStore, CloudSecretsExchangedStore, CloudSecretsOriginalStore, CloudSecretsDeletingStore, CloudDeleteOwning, CloudSecretsQueueLeaveOut, CloudSecretsChangeMarking, CloudSecretsRepeatedRecords {
    /// fix12 leave-out: the key-files owner's checkout-only records (nil for every other kind).
    public func checkoutOnlyRecords() async throws -> Set<String>? { try await (store as? BackendCloudLooseKeyFiles)?.checkoutOnlyRecords() }
    /// fix12c: the production start path (`CloudSecretsService.captureChanged`) asks this.
    public func queueLeaveOut() async throws -> Set<String>? { try await checkoutOnlyRecords() }
    public nonisolated let sourceId: String
    public nonisolated let inventoryRow: String
    public nonisolated let domain: CloudSecretsDomain
    private let store: any CloudSecretsLogicalStore
    public nonisolated let mcpStore: BackendCloudSecretsMCPStore?
    private let remove: @Sendable (CloudSecretRecord) async throws -> Bool
    private let restore: @Sendable (CloudSecretRecord) async throws -> CloudApplyStatus
    private let name: @Sendable (CloudSecretRecord) -> String
    private let gate: @Sendable () async -> Bool
    private let now: @Sendable () -> Int64
    private let macName: @Sendable (String) async -> String?
    /// The service clock (nil while unknown); the Bin ages only by it.
    private let serviceClock: @Sendable () async -> Int64?
    /// Keys travel (15 Nov): the same VALUE although the record differs (the sending Mac's name or his own account name
    /// rides inside it). A removal applies when the value here equals the removed one, as for every saved password.
    private let sameValue: (@Sendable (CloudSecretRecord, CloudSecretRecord) -> Bool)?
    /// Review fix 1 (15 Nov): an item that disappears OUTSIDE the app (`claude mcp remove`) follows the delete rule:
    /// done by an AI session = everywhere; by his own hand = "Not on this Mac" here, never brought back by sync.
    /// nil = the kind cannot be removed outside the app (nothing is inferred from an absent record).
    private let vanished: BackendCloudKeysVanished?
    /// Kinds whose own store never overwrites (servers, task tokens, the voice key): what a record's secret belongs to and
    /// the secret itself, so a newer one from another Mac can take the place of the agreed one here. nil = never replaced.
    private let replaceable: (@Sendable (CloudSecretRecord) -> BackendCloudReplaceableSecret?)?
    private let hasAuxiliaryMaterial: Bool
    private let auxiliaryParent: @Sendable (CloudSecretRecord) -> String?
    private let retainAuxiliary: (@Sendable (CloudSecretRecord) async throws -> CloudApplyStatus)?
    private let locallyMissing: (@Sendable (CloudSecretRecord) async throws -> Bool)?
    /// When this owner last saw each item in a capture (memory only); the witness looks from then to now.
    private var seenAt: [String: Int64] = [:]
    /// s67: what the last whole capture of a store of files handed over, lent to its next one (`CloudSecretsRepeatingStore`).
    /// The very records the keeper holds, so they are in memory once. Empty for every other kind of store, and when locked.
    private var handed: [String: CloudSecretRecord] = [:]
    public nonisolated let repeatsRecords: Bool
    /// s67: sealed saves in which a capture wrote down what it had just read itself: no reason to read it all again.
    private var ownSaves = 0
    let keeper: BackendProjectSecretFilesDeleteState
    private var active = false
    private var activation: String?
    private var arrivalAdmission: CloudArrivalWriteLifetime?
    private var arrivalGraphFence: CloudArrivalWriteLifetime?
    private var arrivalAccountFence: CloudArrivalWriteLifetime?
    private var arrivalAccountSubject: String?
    private var arrivalDeviceId: String?
    private nonisolated let arrivalSignals = BackendProjectSecretFilesSavedSignals()
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    public init(store: any CloudSecretsLogicalStore, stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
                name: @escaping @Sendable (CloudSecretRecord) -> String,
                remove: @escaping @Sendable (CloudSecretRecord) async throws -> Bool,
                restore: (@Sendable (CloudSecretRecord) async throws -> CloudApplyStatus)? = nil,
                macName: @escaping @Sendable (String) async -> String? = { _ in nil },
                serviceClock: @escaping @Sendable () async -> Int64? = { nil },
                now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                sameValue: (@Sendable (CloudSecretRecord, CloudSecretRecord) -> Bool)? = nil,
                vanished: BackendCloudKeysVanished? = nil,
                hasAuxiliaryMaterial: Bool = false,
                auxiliaryParent: @escaping @Sendable (CloudSecretRecord) -> String? = { _ in nil },
                retainAuxiliary: (@Sendable (CloudSecretRecord) async throws -> CloudApplyStatus)? = nil,
                locallyMissing: (@Sendable (CloudSecretRecord) async throws -> Bool)? = nil,
                replaceable: (@Sendable (CloudSecretRecord) -> BackendCloudReplaceableSecret?)? = nil) {
        self.replaceable = replaceable
        self.hasAuxiliaryMaterial = hasAuxiliaryMaterial
        self.auxiliaryParent = auxiliaryParent; self.retainAuxiliary = retainAuxiliary; self.locallyMissing = locallyMissing
        self.store = store; self.remove = remove; self.name = name; self.gate = gate; self.now = now; self.macName = macName
        repeatsRecords = store is any CloudSecretsRepeatingStore
        self.serviceClock = serviceClock; self.sameValue = sameValue; self.vanished = vanished
        self.restore = restore ?? { try await store.merge($0) }
        mcpStore = store as? BackendCloudSecretsMCPStore
        sourceId = store.sourceId; inventoryRow = store.inventoryRow; domain = store.domain
        var sameSecret: ((CloudSecretRecord, CloudSecretRecord) -> Bool)?
        if let replaceable {
            sameSecret = { one, other in
                guard let mine = replaceable(one), let theirs = replaceable(other) else { return false }
                return mine == theirs
            }
        }
        keeper = .init(root: stateRoot.appendingPathComponent("sealed-bin", isDirectory: true), source: store.sourceId, sameSecret: sameSecret,
            parts: (store as? BackendCloudLooseKeyFiles)?.keptParts)
    }
    public func use(keys: CloudSecretsStoreKeys?) async {
        if keys != nil {
            if let arrivalAdmission, !arrivalAdmission.isActive { return }
            if let arrivalGraphFence, !arrivalGraphFence.isActive { return }
            if let arrivalAccountFence, !arrivalAccountFence.isActive { return }
        }
        let token = keys.map { key in key.shared(Data("arrival-activation".utf8)) + key.local.withUnsafeBytes { CloudSecretsCrypto.hash(Data($0)) } }
        if active, token == activation { return }
        handed = [:]
        if keys == nil {
            activation = nil; active = false; keeper.use(nil)
        } else {
            do {
                let operation = { self.activation = token; self.active = true; self.keeper.use(keys) }
                if let account = arrivalAccountFence, let graph = arrivalGraphFence {
                    let attachment = arrivalAdmission ?? graph
                    let scope = BackendArrivalW3Keys.mutationAuthority ?? .init(account: account, attachment: graph)
                    guard scope.account === account else { throw CloudFailure.versionChanged }
                    try BackendArrivalW3Keys.$mutationAuthority.withValue(scope) {
                        try BackendArrivalW3Keys.$additionalOwnerFences.withValue(BackendArrivalW3Keys.additionalOwnerFences + [graph, attachment]) {
                            try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
                        }
                    }
                } else { try BackendArrivalW3Keys.withCurrentOwnerMutation(operation) }
            } catch { activation = nil; active = false; keeper.use(nil); return }
        }
        await (store as? any CloudSecretsKeyedStore)?.use(keys: keys)
    }
    public func arrivalNeedsMigration(keys: CloudSecretsStoreKeys) throws -> Bool {
        try keeper.arrivalNeedsMigration(keys: keys)
    }
    public func arrivalAccount(_ account: CloudArrivalWriteLifetime, graph: CloudArrivalWriteLifetime, subject: String) throws {
        try account.check(); try graph.check(); try CloudArrivalWire.uuid(subject)
        if let old = arrivalAccountFence, old !== account { throw CloudFailure.idReused }
        if let old = arrivalGraphFence, old !== graph { throw CloudFailure.idReused }
        if let old = arrivalAccountSubject, old != subject { throw CloudFailure.idReused }
        arrivalAccountFence = account; arrivalGraphFence = graph; arrivalAccountSubject = subject
    }
    public func arrivalUse(keys: CloudSecretsStoreKeys, historical: [CloudSecretsStoreKeys]) async throws {
        await lock()
        defer { unlock() }
        let additional = BackendArrivalW3Keys.additionalOwnerFences + [arrivalGraphFence, arrivalAdmission].compactMap { $0 }
        let authority = BackendArrivalW3Keys.mutationAuthority ?? arrivalAccountFence.map {
            BackendArrivalW3Keys.MutationAuthority(account: $0, attachment: arrivalAdmission ?? arrivalGraphFence ?? $0)
        }
        if let authority, let account = arrivalAccountFence, authority.account !== account { throw CloudFailure.versionChanged }
        try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self)) {
            try await BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
                try await BackendArrivalW3Keys.$additionalOwnerFences.withValue(additional) {
                    try BackendArrivalW3Keys.withCurrentOwnerMutation {
                        try keeper.arrivalMigrate(to: keys, historical: historical)
                    }
                    await use(keys: keys)
                    try arrivalReady()
                }
            }
        }
    }
    /// Decision 7: whether "Everywhere" (and "Cloud") can be honoured right now; pages hide both buttons when false.
    public func canDeleteEverywhere() async -> Bool {
        guard active, (try? keeper.ready()) != nil else { return false }
        return await gate()
    }
    /// Decision 8's one fixed line, nil when the Bin was read whole.
    public func binNotice() -> String? { keeper.notice }
    // Store/CLI refusals can contain echoed input. Only fixed errors cross this owner's page/tool boundary.
    private func rawCapture() async throws -> [CloudSecretRecord] {
        do {
            let records: [CloudSecretRecord]
            if let repeating = store as? any CloudSecretsRepeatingStore { records = try await repeating.capture(kept: handed) }
            else { records = try await store.capture() }
            lastCaptureCause = nil
            return records
        } catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch {
            // 0.23.6 (silent-failure hunt): the refusal that kept API keys out of Cloud for 8 days was said only as "not
            // available just now". Its kind is written once per change (fixed words: a failure case or an error type and
            // code, never its text); the page still gets the fixed error.
            let cause = CloudSecretsLog.cause(error)
            if cause != lastCaptureCause { CloudSyncDiagnostics.shared.info("saved passwords: reading " + sourceId + " failed: " + cause) }
            lastCaptureCause = cause
            // A source that waits (an older session host) keeps its own plain state; it is not "not available".
            if let waiting = error as? any CloudSecretsSourceWaiting { throw waiting }
            throw CloudFailure.unavailable
        }
    }
    private var lastCaptureCause: String?
    private func withArrivalScope<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        guard let account = arrivalAccountFence, let graph = arrivalGraphFence else { return try await operation() }
        let attachment = arrivalAdmission ?? graph
        let authority = BackendArrivalW3Keys.mutationAuthority ?? .init(account: account, attachment: graph)
        guard authority.account === account else { throw CloudFailure.versionChanged }
        return try await BackendArrivalW3Keys.$mutationAuthority.withValue(authority) {
            try await BackendArrivalW3Keys.$additionalOwnerFences.withValue(BackendArrivalW3Keys.additionalOwnerFences + [graph, attachment], operation: operation)
        }
    }
    private func rawMerge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        do { return try await withArrivalScope { try await self.store.merge(record) } }
        catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch let waiting as any CloudSecretsSourceWaiting { throw waiting }
        catch { throw applyFailure(error, record: record, stage: "apply") }
    }
    /// Decision 9: "locked right now" stays locked (the arrival is retried when it opens); anything else is a refusal.
    private func rawValidate(_ record: CloudSecretRecord) async throws {
        do { try await store.validate(record) }
        catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch { throw applyFailure(error, record: record, stage: "check") }
    }
    private func rawVerify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        do {
            let verified = try await store.verify(record, outcome: outcome)
            if !verified { throw CloudFailure.checksumMismatch }
            return verified
        }
        catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch let waiting as any CloudSecretsSourceWaiting { throw waiting }
        catch { throw applyFailure(error, record: record, stage: "verify") }
    }
    public func importRetryReadiness() async throws -> String? {
        guard let owner = store as? any CloudImportRetryReadiness else { return nil }
        return try await owner.importRetryReadiness()
    }
    private func applyFailure(_ error: any Error, record: CloudSecretRecord, stage: String) -> any Error {
        let reason = BackendCloudSecretApplyFailure.reason(error, record: record, stage: stage)
        CloudSyncDiagnostics.shared.info(reason)
        return CloudRecordRefusal(reason: reason)
    }
    private func rawRestore(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        do { return try await withArrivalScope { try await self.restore(record) } } catch { throw CloudFailure.unavailable }
    }
    private func rawRemove(_ record: CloudSecretRecord) async throws -> Bool {
        do { return try await withArrivalScope { try await self.remove(record) } }
        catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch let waiting as any CloudSecretsSourceWaiting { throw waiting }
        catch let waiting as BackendCloudSecretsWaiting { throw waiting }
        catch { throw CloudFailure.unavailable }
    }
    /// One action at a time; a second one waits its turn (it never fails as "busy", so nothing is dropped or stalls).
    private func lock() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in waiters.append(waiter) }
    }
    private func unlock() {
        if BackendArrivalB3SecretAccess.ownerLease == ObjectIdentifier(self) { return }
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    private func enter() async throws {
        if BackendArrivalB3SecretAccess.ownerLease == ObjectIdentifier(self) { try keeper.ready(); return }
        await lock()
        do { try keeper.ready() } catch { unlock(); throw error }
    }
    public func arrivalBind(_ lifetime: CloudArrivalWriteLifetime, graph: CloudArrivalWriteLifetime? = nil,
        account: CloudArrivalWriteLifetime? = nil) throws {
        try lifetime.check()
        if let arrivalAdmission, arrivalAdmission !== lifetime { throw CloudFailure.idReused }
        arrivalAdmission = lifetime
        arrivalGraphFence = graph
        arrivalAccountFence = account
    }
    public nonisolated func arrivalSourceChanged() { arrivalSignals.changed() }
    public nonisolated func arrivalChanges() -> AsyncStream<Void> { arrivalSignals.stream() }
    public func arrivalConfigure(deviceId: String) throws {
        try CloudArrivalWire.uuid(deviceId)
        if let arrivalDeviceId, arrivalDeviceId != deviceId { throw CloudFailure.versionChanged }
        arrivalDeviceId = deviceId
    }
    public func arrivalRetain(_ original: BackendArrivalW3Keys.Logical) throws { try keeper.arrivalAdopt(original) }
    public func arrivalReady() throws { guard active else { throw CloudFailure.secretsLocked }; try keeper.arrivalReady() }
    public func arrivalWithWriter(_ operation: @Sendable () async throws -> BackendArrivalSigning.Placement) async throws -> BackendArrivalSigning.Placement {
        try await enter()
        defer { unlock() }
        return try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self), operation: operation)
    }
    public func arrivalCapture(deviceId: String, epoch: Int, file: PortablePath) async throws -> [BackendArrivalW3Keys.Logical] {
        try await enter()
        defer { unlock() }
        return try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self)) {
            try await capture().map { try keeper.arrivalOriginal($0, deviceId: deviceId, epoch: epoch, file: file) }
        }
    }
    public func arrivalCatalog(_ index: ArrivalVerifiedIndex) throws {
        if let subject = arrivalAccountSubject, !index.isForAccount(subject) { throw CloudFailure.invalidRequest }
        try keeper.arrivalCatalog(index)
    }
    public func arrivalPublication(_ version: String) throws -> ArrivalIndexAnswer? { try keeper.arrivalPublication(version) }
    public func arrivalKnown() throws -> [BackendArrivalW3Keys.Logical] { try keeper.arrivalKnown() }
    public func arrivalDisposition(_ recordId: String) throws -> BackendArrivalKeys.LocalState {
        try keeper.ready()
        switch try keeper.mark(recordId)?.mark {
        case .notOnThisMac: return .notOnThisDevice
        case .onlyOnThisMac: return .onlyOnThisDevice
        case nil: return .required
        }
    }
    public func arrivalMerge(_ original: BackendArrivalW3Keys.Logical) async throws -> CloudApplyStatus {
        try await enter()
        defer { unlock() }
        return try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self)) {
            guard original.record.sourceId == sourceId else { throw CloudFailure.invalidRequest }
            guard try arrivalDisposition(original.record.recordId) == .required else { throw ArrivalReceiveFailure.ownerBusy }
            try keeper.arrivalAdopt(original)
            let outcome = try await mergeVersioned(original.record, version: original.identity.versionId, removalGroup: nil)
            if outcome == .applied || outcome == .alreadyPresent { try keeper.arrivalActivate(original) }
            return outcome
        }
    }
    public func mergeOriginal(_ record: CloudSecretRecord, operation: CloudOperation, origin: CloudImportOrigin,
        version: String?, removalGroup: String?, epoch: Int) async throws -> CloudApplyStatus {
        try await enter(); defer { unlock() }
        return try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self)) {
            guard operation.source.sourceId == sourceId, operation.entityId == record.recordId,
                operation.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
            let versionId = version ?? operation.revision
            let original = BackendArrivalW3Keys.Logical(record: record,
                identity: .init(recordId: sourceId == BackendCloudBrowserPasswordsDomain.source ? record.recordId : sourceId + ":" + record.recordId, versionId: versionId, parents: operation.parents,
                    originDeviceId: operation.originDevice, modifiedAt: operation.createdAt), keyEpoch: epoch,
                file: try PortablePath(anchor: .deck, segments: ["keys", "logical", sourceId]))
            try keeper.arrivalLegacy(operation, origin: origin, version: versionId)
            try keeper.arrivalAdopt(original)
            let outcome = try await mergeVersioned(record, version: versionId, removalGroup: removalGroup)
            if outcome == .applied || outcome == .alreadyPresent { try keeper.arrivalActivate(original) }
            return outcome
        }
    }
    private func item(_ record: CloudSecretRecord) -> CloudDeleteItem {
        .init(id: record.recordId, kind: domain == .mcp ? "mcp-servers" : "saved-passwords", name: name(record), place: sourceId)
    }
    public func itemCount(_ records: [CloudSecretRecord]) async -> Int {
        await store.itemCount(hasAuxiliaryMaterial ? records.filter { auxiliaryParent($0) == nil } : records)
    }
    public func capture() async throws -> [CloudSecretRecord] { try await capture(only: nil) }
    public func capture(recordIds: Set<String>) async throws -> [CloudSecretRecord] { try await capture(only: recordIds) }
    private func capture(only recordIds: Set<String>?) async throws -> [CloudSecretRecord] {
        try await enter(); defer { unlock() }
        let all: [CloudSecretRecord]
        let fileFound: Bool?
        if let mcpStore {
            do { let read = try await mcpStore.captureRead(); all = read.records; fileFound = read.fileFound }
            catch let error as CancellationError { throw error }
            catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
            catch { throw CloudFailure.unavailable }
        } else if let recordIds { all = try await store.capture(recordIds: recordIds); fileFound = nil }
        else { all = try await rawCapture(); fileFound = nil }
        guard active else { throw CloudFailure.secretsLocked }
        try keeper.expire(now: await serviceClock())
        // s67: a file this capture just found is not missing; only the others are asked for one by one.
        if recordIds == nil, locallyMissing != nil { try await markMissingFiles(except: Set(all.map(\.recordId))) }
        guard active else { throw CloudFailure.secretsLocked }
        var rows: [CloudSecretRecord] = [], lent: [String: CloudSecretRecord] = [:]
        let lends = recordIds == nil && repeatsRecords
        if lends { lent.reserveCapacity(all.count) }
        let saves = keeper.saves
        // 22 Dec: one sealed save for the whole pass (written before the rows go back to the engine), never one per record.
        try keeper.batched {
            for record in all {
                if lends { lent[record.recordId] = record }
                if let parent = auxiliaryParent(record) {
                    if try keeper.mark(parent) == nil {
                        try keeper.remember(record)
                        // The keeper's own copy of the same value goes on, so it is in memory once.
                        let own = lends ? keeper.newest(record.recordId) ?? record : record
                        rows.append(own)
                        if lends { lent[record.recordId] = own }
                    }
                    continue
                }
                if let mark = try keeper.mark(record.recordId) {
                    if mark.mark == .onlyOnThisMac { continue }
                    // A value this owner already knows is ALWAYS kept away (lead, 15 Nov): a deleted password can come back
                    // without anyone saving it (a restore of the data folder, converting sign-ins from the earlier app, the
                    // store adopting a restored copy) and must never undo his Everywhere delete. A password comes back only by
                    // Put back from the Bin (it travels) or by saving a NEW value. Decision 10 holds for project files only.
                    if try keeper.hasVersion(record) { continue }
                    // A value made anew by its owner wins.
                    try keeper.restored(record.recordId, keepHandMark: false)
                }
                try keeper.remember(record)
                let own = lends ? keeper.newest(record.recordId) ?? record : record
                rows.append(own)
                if lends { lent[record.recordId] = own }
            }
        }
        if lends { handed = lent; ownSaves += keeper.saves - saves }
        if recordIds == nil { try await settleVanished(present: all, fileFound: fileFound) }
        return recordIds.map { ids in rows.filter { ids.contains($0.recordId) } } ?? rows
    }
    /// Review fix 1: known items missing from this capture, never marked yet and not in the middle of an app delete.
    /// `fileFound`: whether the source file was there (nil = this kind cannot say; an empty read then judges nothing).
    private func settleVanished(present: [CloudSecretRecord], fileFound: Bool?) async throws {
        let at = now()
        let here = Set(present.map(\.recordId))
        for id in here { seenAt[id] = at }
        guard let vanished, vanished.judgesAbsence else { return }
        // Review N1 / fix 4: a missing file says nothing about any one item (unreadable or invalid already threw).
        if fileFound == false { return }
        var gone: [(id: String, record: CloudSecretRecord)] = []
        for id in keeper.knownIds() where !here.contains(id) {
            guard try keeper.mark(id) == nil, !keeper.isDeleted(id), try keeper.intent(id) == nil, let record = keeper.newest(id) else { continue }
            gone.append((id, record))
        }
        // Review fix 4: an empty list is his choice only when exactly ONE known item went (his last one). Two or more
        // gone at once with nothing left looks like a damaged or replaced file: cannot tell, nothing changes.
        if here.isEmpty, gone.count >= 2 || fileFound == nil { return }
        try await markVanished(gone, at: at)
    }
    /// File owners can prove an individual original vanished, including many files at once.
    /// Unknown inventories still use the conservative logical-store rule above.
    private func markMissingFiles(only ids: Set<String>? = nil, except found: Set<String> = []) async throws {
        guard let locallyMissing else { return }
        var gone: [(id: String, record: CloudSecretRecord)] = []
        for id in ids.map({ $0.sorted() }) ?? keeper.knownIds() where !found.contains(id) {
            guard try keeper.mark(id) == nil, !keeper.isDeleted(id), try keeper.intent(id) == nil,
                let record = keeper.newest(id), auxiliaryParent(record) == nil else { continue }
            if try await locallyMissing(record) { gone.append((id, record)) }
        }
        try await markVanished(gone, at: now())
    }
    private func markVanished(_ gone: [(id: String, record: CloudSecretRecord)], at: Int64) async throws {
        // His own hand, or nobody can tell: marked all at once at the end, with one save (part 15).
        var byHand: [String] = []
        for (id, record) in gone {
            // Seen in this run: the witness judges the time since. Not seen since the app started: nobody can tell.
            let since = seenAt.removeValue(forKey: id)
            var who = CloudDeleteWitnessAnswer.cannotKnow
            if let since, let vanished { who = await vanished.who(id, since, at) }
            if await gate(), case .ai(let session, let agent, _, let group) = who, UUID(uuidString: group) != nil,
               let vanished, let device = await vanished.device(), !device.isEmpty, let stamp = await serviceClock() {
                let actor = CloudDeleteActor(by: .ai, mac: device, macName: await vanished.deviceName(), session: session, agent: agent, at: stamp, group: group)
                do {
                    let children = keeper.knownIds().compactMap { keeper.newest($0) }.filter { auxiliaryParent($0) == id }
                    for member in [record] + children {
                        let removal = try keeper.prepare(member, item: item(member), scope: .everywhere, actor: actor, travel: true, binnedAt: stamp)
                        try keeper.finish(removal)
                    }
                    continue
                } catch {}
            }
            // His own hand (or nobody can tell): this Mac only, the safe side; sync never brings it back here.
            byHand.append(id)
        }
        try keeper.mark(byHand, .notOnThisMac, at: at)
    }
    /// n4: the wrapped store's own mark, and every change of this owner's sealed holding (marks, Bin, versions) and gate.
    /// nil while an action is under way, or for a store that cannot say.
    public func changeMark() async throws -> String? {
        guard active, !busy, let marking = store as? any CloudSecretsChangeMarking, let below = try await marking.changeMark() else { return nil }
        let open = await gate()
        guard active, !busy else { return nil }
        return below + "\n" + String(keeper.saves - ownSaves) + (open ? " open" : " closed")
    }
    /// The mark was the same: every item last seen is still there, so the witness looks from now on, as after a capture.
    public func foundUnchanged() {
        let at = now()
        seenAt = seenAt.mapValues { _ in at }
    }
    /// The sealed saves made so far (tests).
    func keeperSavesForTests() -> Int { keeper.saves }
    /// Review fix 3: the newest value seen here for `id` (sealed state; nil when none), so an unchanged item is sent as
    /// the very record it came as. It moves with every look here: whether HE changed it is `unchangedSinceExchange`.
    public func lastExchanged(_ id: String) -> CloudSecretRecord? { keeper.newest(id) }
    public func unchangedSinceExchange(_ id: String) -> CloudSecretRecord? { keeper.unchangedSinceExchange(id) }
    /// Only the kinds that replace a value in place use it; the others (thousands of browser passwords) do no work.
    private var tellsWhoChanged: Bool { domain == .apiKey || domain == .mcp || domain == .whatsapp || replaceable != nil }
    public func notYetExchanged() -> [CloudSecretRecord] { tellsWhoChanged ? keeper.notYetExchanged() : [] }
    public func exchanged(_ uploads: [(record: CloudSecretRecord, at: Int64)]) {
        // Not saved (locked, signed out): the next upload or arrival says it again; until then both values are kept.
        try? keeper.batched { for upload in uploads { try keeper.exchanged(upload.record, at: upload.at) } }
    }
    public func agreedAt(_ record: CloudSecretRecord) -> Int64? { tellsWhoChanged ? keeper.agreedAt(record) : nil }
    /// Review fix 3: an id this Mac no longer uses in Cloud (two Macs agreed on the other one) leaves Cloud only. Called
    /// from inside this owner's own merge, so it takes no turn of its own. No Bin row (nothing of his went away).
    public func retireFromCloud(_ id: String) async {
        guard active, await gate(), let vanished, let record = keeper.newest(id), (try? keeper.mark(id)) == nil,
              let device = await vanished.device(), !device.isEmpty, let stamp = await serviceClock() else { return }
        let actor = CloudDeleteActor(by: .person, mac: device, macName: await vanished.deviceName(), at: stamp, group: UUID().uuidString.lowercased())
        guard let removal = try? keeper.prepare(record, item: item(record), scope: .cloud, actor: actor, travel: true, binnedAt: stamp) else { return }
        try? keeper.finish(removal)
        try? keeper.forgetBin([item(record)])
    }
    public func validate(_ record: CloudSecretRecord) async throws { try await rawValidate(record) }
    public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        try await enter(); defer { unlock() }
        return try await mergeUnlocked(record)
    }
    /// While its source waits, an arriving record is refused for now: the sync keeps it, applies every other record and
    /// tries it again later (contract: CloudRecordRefusal). Nothing is written or remembered for it.
    private func whileWaiting<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch let waiting as any CloudSecretsSourceWaiting { throw CloudRecordRefusal(reason: waiting.waitingWords) }
    }
    private func mergeUnlocked(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        try await whileWaiting { try await mergeUnlockedOnce(record) }
    }
    private func mergeUnlockedOnce(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        // A file's existing device choice covers its attachment material too. Retain
        // encrypted bytes for Bring back, without letting a late part place the file.
        if let parent = auxiliaryParent(record), let retainAuxiliary,
            try keeper.mark(parent) != nil || keeper.isDeleted(parent) {
            let outcome = try await retainAuxiliary(record)
            guard active else { throw CloudFailure.secretsLocked }
            try keeper.remember(record)
            return outcome
        }
        // Only this file can be replaced by this arrival. A full capture still judges every known file.
        if locallyMissing != nil, auxiliaryParent(record) == nil { try await markMissingFiles(only: [record.recordId]) }
        let mark = try keeper.mark(record.recordId)
        // A cloud-only tombstone is superseded only by a new put; record equality alone never supersedes it.
        if mark?.mark == .notOnThisMac, !keeper.isDeleted(record.recordId) { try keeper.remember(record); return .alreadyPresent }
        if mark != nil, try keeper.hasVersion(record) { return .alreadyPresent }
        var outcome = try await rawMerge(record)
        if outcome == .keptBoth { outcome = try await replaceAgreed(with: record) }
        guard active else { throw CloudFailure.secretsLocked }
        if outcome != .keptBoth {
            try keeper.batched { try keeper.remember(record); if tellsWhoChanged { try keeper.exchanged(record, at: CloudSecretsArriving.changedAt) } }
            try keeper.restored(record.recordId)
        }
        if locallyMissing != nil { seenAt[auxiliaryParent(record) ?? record.recordId] = now() }
        return outcome
    }
    /// Decision 7: the secret here is still the one last agreed with Cloud, so the newer one from his other Mac takes its
    /// place (compare-and-remove, then add; the replaced one stays in the sealed safety copies). Changed here too: both kept.
    private func replaceAgreed(with record: CloudSecretRecord) async throws -> CloudApplyStatus {
        guard active, let replaceable, let mine = keeper.unchangedSinceExchange(record.recordId),
              let old = replaceable(mine), let new = replaceable(record), old.place == new.place, old.secret != new.secret else { return .keptBoth }
        try keeper.keepSafety(mine, at: now())
        guard try await rawRemove(mine) else { return .keptBoth }
        do {
            let outcome = try await rawMerge(record)
            if outcome != .keptBoth { return outcome }
        } catch {
            _ = try? await rawMerge(mine)
            throw error
        }
        _ = try? await rawMerge(mine)
        return .keptBoth
    }
    public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        if try keeper.mark(record.recordId) != nil { return true }
        // Any owner can have remembered a record before a failed verification. Replays ask it again;
        // the saved version alone is never proof of placement.
        return try await rawVerify(record, outcome: outcome)
    }
    /// Decision 6: nil (the old form) for every ordinary upload, also while the gate is open.
    public func versionForUpload(_ record: CloudSecretRecord) async throws -> String? {
        try keeper.ready()
        guard await gate() else { return nil }
        return try keeper.uploadVersion(record)
    }
    public func mergeVersioned(_ record: CloudSecretRecord, version: String, removalGroup: String?) async throws -> CloudApplyStatus {
        try await enter(); defer { unlock() }
        try keeper.ready()
        guard UUID(uuidString: version) != nil else { throw CloudFailure.invalidRequest }
        if keeper.earlierVersion(record.recordId, version) { return .alreadyPresent }
        if keeper.newVersion(record.recordId, version), let mark = try keeper.mark(record.recordId),
           mark.mark == .onlyOnThisMac || keeper.isDeleted(record.recordId) { try keeper.restored(record.recordId) }
        if let removalGroup, keeper.reintroduces(record.recordId, group: removalGroup) { try keeper.restored(record.recordId) }
        let outcome = try await mergeUnlocked(record)
        if outcome != .keptBoth { try keeper.adoptVersion(record, version) }
        return outcome
    }
    public func republication(recordId: String) async throws -> String? {
        try keeper.ready()
        return await gate() ? keeper.republication(recordId) : nil
    }
    public func mergeReintroduced(_ record: CloudSecretRecord, removalGroup: String) async throws -> CloudApplyStatus {
        try keeper.ready()
        if keeper.reintroduces(record.recordId, group: removalGroup) { try keeper.restored(record.recordId) }
        return try await merge(record)
    }
    public func captureRemovals() async throws -> [CloudSecretRemoval] {
        guard await gate() else { return [] }
        return try keeper.pending()
    }
    public func validateRemoval(_ removal: CloudSecretRemoval) async throws {
        try keeper.ready()
        guard removal.sourceId == sourceId, removal.domain == domain.rawValue, (removal.version.count == 64 || UUID(uuidString: removal.version) != nil),
              !removal.recordId.isEmpty, removal.at > 0, removal.at <= BackendProjectSecretFilesDeleteState.latestAt,
              case .intent = try CloudDeleteTravel.read(removal.fields, place: removal.recordId, mac: removal.mac, at: removal.at) else { throw CloudFailure.invalidRequest }
        try keeper.validate(removal)
        if let removed = removal.removed { try await rawValidate(removed) }
    }
    public func mergeRemoval(_ removal: CloudSecretRemoval) async throws -> CloudApplyStatus {
        try await enter(); defer { unlock() }
        try await validateRemoval(removal)
        if keeper.superseded(removal) { return .alreadyPresent }
        guard case .intent(let intent) = try CloudDeleteTravel.read(removal.fields, place: removal.recordId, mac: removal.mac, at: removal.at) else { throw CloudFailure.invalidRequest }
        let found = try await whileWaiting { try await rawCapture() }.first { $0.recordId == removal.recordId }
        guard active else { throw CloudFailure.secretsLocked }
        guard let local = found ?? removal.removed else { return .alreadyPresent }
        guard try keeper.matches(local, removal) || removal.removed.map({ sameValue?(local, $0) ?? false }) == true else { return .keptBoth }
        // Decision 5: a copy that never was on this Mac fills only a bounded part of the Bin; put back runs it through
        // the owner's own arrival rules (its merge) like any arriving value.
        if found == nil, !keeper.roomForCarried(local) { return .keptBoth }
        let resolvedName = await macName(intent.mac)
        let actor = CloudDeleteActor(by: intent.by, mac: intent.mac, macName: resolvedName ?? "another device",
            session: intent.session, agent: intent.agent, at: intent.at, group: intent.group)
        try keeper.remember(local)
        let undo = keeper.undo(for: local.recordId, group: intent.group)
        _ = try keeper.prepare(local, item: item(local), scope: intent.scope, actor: actor, travel: false, binnedAt: await serviceClock())
        if intent.scope == .everywhere, found != nil {
            // Compare-and-remove by the owner's own writer. Changed meanwhile or refused: his value stays,
            // the removal is closed as not applied, and nothing of it is left behind. Only "not now" (locked, in use,
            // its command failed) keeps the removal waiting: the same value must not stay here for good.
            let removed: Bool
            do { removed = try await whileWaiting { try await rawRemove(local) } }
            catch let waiting as BackendCloudSecretsWaiting { try? keeper.cancel(undo); throw CloudRecordRefusal(reason: waiting.reason) }
            catch let error where error is CancellationError || error is CloudRecordRefusal || (error as? CloudFailure) == .secretsLocked {
                try? keeper.cancel(undo); throw error
            }
            catch { removed = false }
            guard removed else { try? keeper.cancel(undo); return .keptBoth }
        }
        guard active else { throw CloudFailure.secretsLocked }
        try keeper.finish(removal, unplaced: intent.scope == .everywhere && found == nil)
        return .applied
    }
    public func verifyRemoval(_ removal: CloudSecretRemoval, outcome: CloudApplyStatus) async throws -> Bool {
        if outcome != .applied { return true }
        return try keeper.mark(removal.recordId) != nil
    }
    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
        try await enter(); defer { unlock() }
        // Decision 7: while an older Mac exists, neither "Everywhere" nor "Cloud" can be honoured for these kinds.
        guard await gate() else { throw BackendCloudSecretsWaiting(reason: CloudDeleteWords.cloudNeedsUpdatedMacs) }
        var records = try await rawCapture()
        if locallyMissing != nil {
            let current = Set(records.map(\.recordId))
            records += keeper.knownIds().filter { !current.contains($0) }.compactMap { keeper.newest($0) }
        }
        guard active else { throw CloudFailure.secretsLocked }
        let selected = Set(items.map(\.id))
        for wanted in items {
            guard let record = records.first(where: { $0.recordId == wanted.id }), auxiliaryParent(record) == nil else { throw CloudFailure.invalidRequest }
        }
        let material = records.filter { auxiliaryParent($0).map(selected.contains) == true }.map { item($0) }
        var done: [CloudDeleteItem] = []
        for wanted in items + material {
            guard let record = records.first(where: { $0.recordId == wanted.id }), wanted.kind == item(record).kind else { throw CloudFailure.invalidRequest }
            try keeper.remember(record)
            let undo = keeper.undo(for: record.recordId, group: actor.group)
            let removal = try keeper.prepare(record, item: item(record), scope: scope, actor: actor, travel: true, binnedAt: await serviceClock())
            if scope == .everywhere {
                let removed: Bool
                do { removed = try await rawRemove(record) } catch { try? keeper.cancel(undo); throw error }
                guard removed else { try? keeper.cancel(undo); throw CloudFailure.versionChanged }
            }
            // Signed out meanwhile: the holding is closed; its intent is dropped when it opens again (decision 2).
            guard active else { throw CloudFailure.secretsLocked }
            try keeper.finish(removal); done.append(item(record))
        }
        return .init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent, at: actor.at, items: done.filter { selected.contains($0.id) })
    }
    /// Names for ordinary page rows. This never returns a Bin row or a saved value.
    public func items() async throws -> [CloudDeleteItem] {
        try keeper.ready()
        return try await rawCapture().filter { auxiliaryParent($0) == nil }.map { item($0) }
    }
    public func notHere() async throws -> [CloudNotHereItem] {
        try keeper.marks().compactMap { mark in
            guard !keeper.isDeleted(mark.place), let record = keeper.newest(mark.place), auxiliaryParent(record) == nil else { return nil }
            return .init(item: item(record), mark: mark.mark, at: mark.at)
        }
    }
    public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        try await enter(); defer { unlock() }
        var done: [CloudDeleteItem] = []
        for wanted in items {
            guard !keeper.isDeleted(wanted.id) else { throw CloudFailure.invalidRequest }
            guard let record = keeper.newest(wanted.id) else { continue }
            if to == .thisMac {
                let outcome = try await rawRestore(record)
                guard outcome != .keptBoth, try await rawVerify(record, outcome: outcome) else { throw CloudFailure.versionChanged }
            }
            guard active else { throw CloudFailure.secretsLocked }
            try keeper.restored(wanted.id, keepHandMark: false)
            if to == .cloud {
                try keeper.markDeliberate(wanted.id)
                for id in hasAuxiliaryMaterial ? keeper.knownIds() : [] {
                    guard let child = keeper.newest(id), auxiliaryParent(child) == wanted.id else { continue }
                    try keeper.restored(id, keepHandMark: false); try keeper.markDeliberate(id)
                }
            }
            done.append(item(record))
        }
        return done
    }
    public func binGroups() async throws -> [CloudBinGroup] {
        if !hasAuxiliaryMaterial { return try keeper.groups(now: await serviceClock()) }
        let stamp = await serviceClock()
        let hidden = Set(try keeper.entries(now: stamp).filter { auxiliaryParent($0.record) != nil }.map { $0.item.id })
        let groups = try keeper.groups(now: stamp)
        guard !hidden.isEmpty else { return groups }
        return groups.compactMap { group in
            let items = group.items.filter { !hidden.contains($0.id) }
            guard !items.isEmpty else { return nil }
            return .init(id: group.id, by: group.by, macName: group.macName, session: group.session, agent: group.agent,
                at: group.at, items: items, era: group.era)
        }
    }
    public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
        try await enter(); defer { unlock() }
        var done: [CloudDeleteItem] = []
        for entry in try keeper.entries(now: await serviceClock()).filter({ $0.actor.group == group }) {
            // The owner's own writer and its own arrival rules decide (the same as any arriving value).
            let outcome: CloudApplyStatus
            do { outcome = try await rawRestore(entry.record) } catch { continue }
            guard active else { throw CloudFailure.secretsLocked }
            guard outcome != .keptBoth, try await rawVerify(entry.record, outcome: outcome) else { continue }
            try keeper.remember(entry.record); try keeper.restored(entry.item.id, keepHandMark: false)
            try keeper.markDeliberate(entry.item.id)
            try keeper.putBackDone(group: group, id: entry.item.id)
            if auxiliaryParent(entry.record) == nil { done.append(entry.item) }
        }
        return done
    }
    public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
        try await enter(); defer { unlock() }
        if !hasAuxiliaryMaterial { try keeper.forgetBin(items); return }
        let selected = Set(items.map(\.id))
        let material = try keeper.entries(now: await serviceClock()).filter { auxiliaryParent($0.record).map(selected.contains) == true }.map(\.item)
        try keeper.forgetBin(items + material)
    }
}

extension BackendProjectSecretFilesSavedDeleteOwner: BackendArrivalW8DeleteRouting, BackendArrivalW8DeleteWriter {
    public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
        guard entry.kind == "keys" || entry.kind == "browser-logins" else { return nil }
        return try keeper.arrivalKnown().first(where: { $0.identity.recordId == entry.recordId }).map { item($0.record) }
    }
    public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
        try lease.check()
        guard let original = try keeper.arrivalKnown().first(where: { $0.identity.recordId == entry.recordId }) else { return nil }
        return try lease.withMutation { try keeper.mark(original.record.recordId) }
    }
    private func arrivalOriginalEntry(_ entry: ArrivalEntry, retaining: Bool = true) async throws -> BackendArrivalW3Keys.Logical {
        try entry.validate()
        if let original = try keeper.arrivalFind(recordId: entry.recordId, version: entry.versionId) {
            try BackendArrivalB3SecretAccess.validate(entry, original: original)
            return original
        }
        // W5 carries its complete logical password inside the secrets entry, never Safe Storage bytes.
        guard sourceId == BackendCloudBrowserPasswordsDomain.source, entry.kind == "browser-logins" else {
            throw CloudFailure.unavailable
        }
        let record = try BackendArrivalBrowserPasswords.record(entry)
        try await rawValidate(record)
        let original = BackendArrivalW3Keys.Logical(record: record,
            identity: .init(recordId: entry.recordId, versionId: entry.versionId, parents: entry.parents,
                originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt), keyEpoch: entry.keyEpoch,
            file: try PortablePath(anchor: .deck, segments: ["keys", "logical", sourceId]))
        if retaining { try keeper.arrivalAdopt(original) }
        return original
    }
    private func arrivalRemoveOriginal(_ original: BackendArrivalW3Keys.Logical, intent: CloudDeleteIntent,
        actor: CloudDeleteActor, acceptedAt: Int64?) async throws {
        if keeper.arrivalAlreadyRemoved(original.record, group: intent.group) { return }
        guard await gate() else { throw BackendCloudSecretsWaiting(reason: CloudDeleteWords.cloudNeedsUpdatedMacs) }
        let current = try await rawCapture().first { $0.recordId == original.record.recordId }
        guard current == nil || current == original.record else { throw CloudFailure.versionChanged }
        if try keeper.mark(original.record.recordId)?.mark == .notOnThisMac { try keeper.keepHandMark(original.record.recordId) }
        try keeper.remember(original.record)
        try keeper.adoptVersion(original.record, original.identity.versionId)
        let undo = keeper.undo(for: original.record.recordId, group: intent.group)
        let removal = try keeper.prepare(original.record, item: item(original.record), scope: intent.scope,
            actor: actor, travel: false, binnedAt: acceptedAt)
        if intent.scope == .everywhere, current != nil {
            do {
                guard try await rawRemove(original.record) else { throw CloudFailure.versionChanged }
            } catch { try keeper.cancel(undo); throw error }
        }
        guard active else { throw CloudFailure.secretsLocked }
        try keeper.finish(removal, unplaced: current == nil && intent.scope == .everywhere)
    }
    private func arrivalResume(_ transaction: BackendProjectSecretFilesDeleteState.ArrivalTransaction) async throws {
        if transaction.complete || keeper.arrivalWasPublished(transaction.pending) { return }
        guard let scope = CloudDeleteScope(rawValue: transaction.pending.intent.scope) else { throw CloudFailure.invalidRequest }
        for original in transaction.originals {
            let intent = transaction.actor.intent(place: original.record.recordId, scope: scope)
            try await arrivalRemoveOriginal(original, intent: intent, actor: transaction.actor, acceptedAt: nil)
        }
        try keeper.arrivalComplete(transaction.pending.intent.group)
    }
    private func arrivalRestoreOriginal(_ original: BackendArrivalW3Keys.Logical, parents: [String]) async throws -> BackendArrivalW3Keys.Logical {
        guard let deviceId = arrivalDeviceId, let at = await serviceClock(), at > 0 else { throw CloudFailure.unavailable }
        let current = try await rawCapture().first { $0.recordId == original.record.recordId }
        let outcome: CloudApplyStatus
        if let replacing = store as? any BackendArrivalB3ReplacingSecret {
            outcome = try await withArrivalScope { try await replacing.arrivalReplace(original.record, expecting: current) }
        } else {
            guard current == nil || current == original.record else { throw CloudFailure.unavailable }
            outcome = try await rawRestore(original.record)
        }
        guard outcome != .keptBoth, outcome != .blocked, try await rawVerify(original.record, outcome: outcome),
            let actual = try await rawCapture().first(where: { $0.recordId == original.record.recordId }) else { throw CloudFailure.checksumMismatch }
        return try keeper.arrivalAuthored(original, record: actual, deviceId: deviceId, at: at, parents: parents)
    }
    public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
        lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
        try lease.check()
        if let account = arrivalAccountFence, account !== lease.account { throw CloudFailure.versionChanged }
        try await enter(); defer { unlock() }
        let expected: [ArrivalEntry]
        switch action {
        case .delete(_, let entries, _, _), .catalog(let entries): expected = entries
        case .remove(let entry, _), .removeVerified(let entry, _, _, _): expected = [entry]
        case .restore(let entries, let current, _): expected = entries + current
        case .recordPublication(let pending, _), .published(let pending, _): expected = pending.entries
        case .bringBack, .putBack, .purge, .useVersion, .notHere, .binGroups, .pending: expected = []
        }
        let additional = BackendArrivalW3Keys.additionalOwnerFences + [arrivalGraphFence, arrivalAdmission].compactMap { $0 }
        return try await BackendArrivalW3Keys.$additionalOwnerFences.withValue(additional) {
          try await BackendArrivalB9KeeperTransactions.$expected.withValue(expected) {
            try await BackendArrivalB3SecretAccess.$ownerLease.withValue(ObjectIdentifier(self)) {
            try await BackendArrivalW3Keys.$keeperLease.withValue(lease) {
                switch action {
                case .notHere: return .marks(try await notHere())
                case .binGroups: return .groups(try await binGroups())
                case .purge(let items): try await deleteForGood(items); return .done
                case .bringBack(let items, let destination): return .items(try await bringBack(items, to: destination))
                case .putBack(let group): return .items(try await putBackGroup(group))
                case .delete(let items, let entries, let scope, let actor):
                    guard items.count == entries.count else { throw CloudFailure.invalidRequest }
                    var originals: [BackendArrivalW3Keys.Logical] = []
                    for entry in entries {
                        let original = try await arrivalOriginalEntry(entry)
                        guard items.contains(item(original.record)) else { throw CloudFailure.invalidRequest }
                        originals.append(original)
                    }
                    let publication = try BackendArrivalW8Delete.publication(entries, scope: scope, actor: actor)
                    let intent = actor.intent(place: "", scope: scope)
                    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: publication.entries, intent: intent)
                    let transaction = BackendProjectSecretFilesDeleteState.ArrivalTransaction(pending: pending,
                        originals: originals, expected: entries, actor: actor, complete: false)
                    try keeper.arrivalBegin(transaction)
                    try await arrivalResume(transaction)
                    return .group(.init(id: actor.group, by: actor.by, macName: actor.macName,
                        session: actor.session, agent: actor.agent, at: actor.at, items: items))
                case .catalog(let entries):
                    var originals: [BackendArrivalW3Keys.Logical] = []
                    for entry in entries { originals.append(try await arrivalOriginalEntry(entry, retaining: false)) }
                    // Validate the full cut before adopting any new browser original.
                    for original in originals { try await rawValidate(original.record) }
                    return try BackendArrivalB9KeeperTransactions.$expected.withValue(entries) {
                        try keeper.arrivalRememberCatalog(entries, originals: originals)
                        return .done
                    }
                case .pending:
                    for transaction in try keeper.arrivalTransactions() {
                        try await BackendArrivalB9KeeperTransactions.$expected.withValue(transaction.expected) {
                            try await arrivalResume(transaction)
                        }
                    }
                    return .pending(try keeper.arrivalPending())
                case .recordPublication(let pending, let receipt):
                    return try BackendArrivalB9KeeperTransactions.$expected.withValue(pending.entries) {
                        try keeper.arrivalRecordPublication(pending, receipt: receipt)
                        return .done
                    }
                case .published(let pending, let receipt):
                    if let subject = arrivalAccountSubject,
                        BackendArrivalB9KeeperTransactions.acceptedIndex?.isForAccount(subject) != true { throw CloudFailure.invalidRequest }
                    return try BackendArrivalB9KeeperTransactions.$expected.withValue(pending.entries) {
                        try keeper.arrivalPublished(pending, receipt: receipt)
                        return .done
                    }
                case .removeVerified(let entry, let intent, let generation, let committedAt):
                    try keeper.arrivalRequireVerified(entry, intent: intent, generation: generation, at: committedAt)
                    let original = try await arrivalOriginalEntry(entry)
                    guard committedAt > 0, generation.value > 0 else { throw CloudFailure.unavailable }
                    let actor = CloudDeleteActor(by: intent.by, mac: intent.mac,
                        macName: await macName(intent.mac) ?? "another device", session: intent.session,
                        agent: intent.agent, at: intent.at, group: intent.group)
                    try await arrivalRemoveOriginal(original, intent: intent, actor: actor, acceptedAt: committedAt)
                    try keeper.arrivalReceived(group: intent.group, generation: generation, at: committedAt)
                    return .receipt(.init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256,
                        normalizedSha256: entry.normalizedSha256))
                case .remove:
                    // Old compatible callers have no authenticated service retention time.
                    throw CloudFailure.unavailable
                case .useVersion(let recordId, let version):
                    guard let at = await serviceClock(), let original = try keeper.arrivalVersion(recordId: recordId, version: version, now: at) else { throw CloudFailure.unavailable }
                    let parent = try keeper.arrivalHead(original.record.recordId)?.identity.versionId
                    _ = try await arrivalRestoreOriginal(original, parents: parent.map { [$0] } ?? [])
                    return .done
                case .restore(let entries, let current, let group):
                    var restored: [ArrivalEntry] = []
                    for entry in entries {
                        let original = try await arrivalOriginalEntry(entry)
                        guard let tombstone = current.first(where: { $0.recordId == entry.recordId && $0.removed?.group == group }),
                            keeper.arrivalAlreadyRemoved(original.record, group: group) else { throw CloudFailure.versionChanged }
                        let authored = try await arrivalRestoreOriginal(original, parents: [tombstone.versionId])
                        try keeper.putBackDone(group: group, id: original.record.recordId)
                        restored.append(try BackendArrivalB3SecretAccess.entry(authored, kind: entry.kind))
                    }
                    return .entries(restored)
                }
              }
            }
          }
        }
    }

}

extension DeckMemoryStore {
    /// L3 uses the same identity and service clock as the shared gate; no second clock or device id store.
    public func projectSecretDeleteIdentity() -> (mac: String, at: Int64)? {
        guard let mac = cloudDeviceId, let at = DeckMemoryCloudClocks.shared.now(for: self), at > 0 else { return nil }
        return (mac, at)
    }
}

/// Review 7D S4: what the wrapped owner says it could not take (a signing identity waiting for his OK) reaches its row.
extension BackendProjectSecretFilesSavedDeleteOwner: CloudSecretsCaptureReporting {
    public func captureProblems() async -> [String] {
        await (store as? any CloudSecretsCaptureReporting)?.captureProblems() ?? []
    }
}
