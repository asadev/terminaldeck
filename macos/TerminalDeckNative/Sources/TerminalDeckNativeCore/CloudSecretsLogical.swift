import Foundation

public protocol CloudSecretsLogicalStore: Sendable {
    var sourceId: String { get }
    var inventoryRow: String { get }
    var domain: CloudSecretsDomain { get }
    func capture() async throws -> [CloudSecretRecord]
    /// Read back only records just imported; a partial read must never judge other records absent.
    func capture(recordIds: Set<String>) async throws -> [CloudSecretRecord]
    func itemCount(_ records: [CloudSecretRecord]) async -> Int
    func validate(_ record: CloudSecretRecord) async throws
    /// Must atomically keep an existing different local value. Conflict bytes
    /// remain in the encrypted incoming operation; they are never discarded.
    func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus
    func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool
}

extension CloudSecretsLogicalStore {
    public func capture(recordIds: Set<String>) async throws -> [CloudSecretRecord] {
        try await capture().filter { recordIds.contains($0.recordId) }
    }
}

/// n4 (25 Dec): a store that can say cheaply whether a whole read could find anything else than the last one did. Read
/// before the capture it vouches for, so a change made meanwhile gives another mark and is read at the next look. Only a
/// comparison: never a name, a path or a value, never written down or logged. nil (or an error): it cannot say, read all.
public protocol CloudSecretsChangeMarking: Sendable {
    func changeMark() async throws -> String?
    /// The mark was the same: everything the last capture found is still there as it was.
    func foundUnchanged() async
}
extension CloudSecretsChangeMarking {
    public func foundUnchanged() async {}
}

/// s67 (28 Dec): a store of files that can hand over again what it handed over last, for every file that is on the disk
/// exactly as it was then: such a file is not read, not encoded and not written again. `kept`: the records of its last whole
/// capture by their ids (whoever keeps them lends them, so they are in memory once). It checks each one it hands over
/// again; a record that is missing or of another version is read from its file.
public protocol CloudSecretsRepeatingStore: CloudSecretsLogicalStore {
    func capture(kept: [String: CloudSecretRecord]) async throws -> [CloudSecretRecord]
}
/// s67: an owner whose captures hand over the very same records again while nothing moved, so whoever checked and marked
/// one of them need not do it again.
public protocol CloudSecretsRepeatedRecords: Sendable {
    var repeatsRecords: Bool { get }
}

/// s67 (28 Dec): what this Mac holds, for the count kept beside the Cloud's (`CloudSyncEngine.refreshCoverage`). A source
/// whose content mark did not move since its last count gives that count again without reading one record. Only a count: a
/// change is still found, and sent, by the source's own captures, and whoever must know what is there now asks
/// `sourceInventory`.
public protocol CloudKeptInventory: Sendable {
    func keptInventory() async throws -> [CloudSourceInventory]
}

/// Cheap local owner readiness, checked only when sync already runs. No secret-content read or Cloud request.
/// A changed value lets records waiting for a newly arrived owner retry before their ordinary back-off.
public protocol CloudImportRetryReadiness: Sendable {
    func importRetryReadiness() async throws -> String?
}

/// d24 (24 Dec): an owner whose own long job (a look at every project folder) can keep an arriving pack waiting. Asked
/// before a pack is opened; the answer never waits for that job.
public protocol CloudImportTurn: Sendable {
    /// True: the owner takes a pack now. False: its job still ran after `patience`; `free` is called once when it ends.
    func importTurn(within patience: Duration, free: @escaping @Sendable () -> Void) async -> Bool
}

/// Whether an owner's job runs, readable without a turn on that owner (its actor can be busy for the whole job).
public final class CloudOwnerJobGate: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = false
    private var waiting: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var tell: (@Sendable () -> Void)?
    public init() {}
    public func began() { lock.withLock { busy = true } }
    public func ended() {
        let (waits, call) = lock.withLock { () -> ([CheckedContinuation<Bool, Never>], (@Sendable () -> Void)?) in
            defer { busy = false; waiting = [:]; tell = nil }
            return (Array(waiting.values), tell)
        }
        for wait in waits { wait.resume(returning: true) }
        call?()
    }
    public func turn(within patience: Duration, free: @escaping @Sendable () -> Void) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { (wait: CheckedContinuation<Bool, Never>) in
            let now = lock.withLock { () -> Bool in
                if busy { waiting[id] = wait }
                return !busy
            }
            if now { wait.resume(returning: true); return }
            Task { try? await Task.sleep(for: patience); self.giveUp(id, free) }
        }
    }
    private func giveUp(_ id: UUID, _ free: @escaping @Sendable () -> Void) {
        let wait = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            guard let wait = waiting.removeValue(forKey: id) else { return nil }
            tell = free
            return wait
        }
        wait?.resume(returning: false)
    }
}

/// A source whose owner waits for something outside this app (an older session host still running): its capture
/// throws this and it is tried again at the next sync. Not a failure, and nothing else waits for it.
public protocol CloudSecretsSourceWaiting: Error {
    /// Plain words for an arriving record of this source that is kept back until then.
    var waitingWords: String { get }
}

/// Review P2-M3: a store whose records can be far too many to hold at once (browser downloads cut into 16 KB parts).
/// One look is `beginPages`, then `nextPage` until nil, then `endPages` (always, also after a failure). Each page is
/// at most about `maximumBytes` of record data, read when that page is made. `capture()` keeps its one-list contract.
public protocol CloudSecretsPagedStore: CloudSecretsLogicalStore {
    func beginPages(maximumBytes: Int) async throws -> UUID
    func nextPage(_ look: UUID) async throws -> [CloudSecretRecord]?
    func endPages(_ look: UUID) async
}

/// Reports native storage gaps without turning unavailable values into a complete zero.
public protocol CloudSecretsCaptureReporting: Sendable {
    func captureProblems() async -> [String]
    func captureItemCount() async -> Int?
}
extension CloudSecretsCaptureReporting {
    public func captureItemCount() async -> Int? { nil }
}

public extension CloudSecretsLogicalStore {
    func itemCount(_ records: [CloudSecretRecord]) async -> Int { records.count }
}

/// Optional original-revision handover at the actual secret writer. The encrypted operation and
/// authenticated import receipt remain intact; legacy callers keep their existing signatures.
public protocol CloudSecretsOriginalStore: CloudSecretsLogicalStore {
    func mergeOriginal(_ record: CloudSecretRecord, operation: CloudOperation, origin: CloudImportOrigin,
        version: String?, removalGroup: String?, epoch: Int) async throws -> CloudApplyStatus
}

/// A store that remembers which value it and Cloud last agreed on, apart from what a local look finds. Only that can
/// tell "changed on the other Mac only" from "changed on both". An arriving record it took counts by itself; this tells
/// it about its own uploads once the cloud has read them back.
public protocol CloudSecretsExchangedStore: CloudSecretsLogicalStore {
    /// Records as last seen here whose value is not (yet) the agreed one.
    func notYetExchanged() async -> [CloudSecretRecord]
    /// `at`: when this Mac queued the value.
    func exchanged(_ uploads: [(record: CloudSecretRecord, at: Int64)]) async
    /// When the agreed value was changed, if `record` still is that value; nil: it is a new change.
    func agreedAt(_ record: CloudSecretRecord) async -> Int64?
}
/// When the arriving record being merged was changed on its own Mac. A Mac sends before it takes, so a change made
/// before its own can still arrive after it.
public enum CloudSecretsArriving {
    @TaskLocal public static var changedAt: Int64?
    /// Stands for the time of a value agreed on before its time was kept (24 Dec 2026): older than every change since.
    public static let beforeTimes: Int64 = 1_798_070_400_000
}

/// A store that lists removals made on another device instead of applying them.
public protocol CloudSecretsRemovalListing: Sendable {
    func listRemoval(recordId: String) async throws
}

/// Delete metadata is carried only inside the existing saved-passwords seal. `version` names exactly the
/// removed logical edit (an opaque UUID; a keyed fingerprint for an unversioned local value), never a date. The backend uses CloudDeleteTravel's six fields.
public struct CloudSecretRemoval: Codable, Equatable, Sendable {
    public let sourceId: String
    public let recordId: String
    public let domain: String
    public let version: String
    public let removedDigest: String?
    public let fields: [String: String]
    public let mac: String
    public let macName: String
    public let at: Int64
    /// Lets a newly joined Mac identify the destination and compare its file without an earlier ledger. Still
    /// entirely inside the saved-passwords pack; an erased local Bin may retain only the opaque tombstone.
    public let removed: CloudSecretRecord?
    public init(sourceId: String, recordId: String, domain: String, version: String, fields: [String: String], mac: String, macName: String, at: Int64, removed: CloudSecretRecord? = nil, removedDigest: String? = nil) {
        self.sourceId = sourceId; self.recordId = recordId; self.domain = domain; self.version = version
        self.fields = fields; self.mac = mac; self.macName = macName; self.at = at; self.removed = removed; self.removedDigest = removedDigest
    }
}

/// A deliberate Put back / Put in Cloud again must be distinguishable from replaying the old put. This
/// wrapper exists only inside the saved-passwords seal; ordinary puts keep their old wire form ALWAYS, also while
/// the gate is open (decision 6): an owner returns a version only for a deliberate Put back made on this Mac.
private struct CloudSecretVersionedPut: Codable {
    let record: CloudSecretRecord
    let version: String
    let removalGroup: String?
}

/// Only owners with a sealed local Bin may opt in. No inference from an absent record happens in the adapter.
public protocol CloudSecretsDeletingStore: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
    func versionForUpload(_ record: CloudSecretRecord) async throws -> String?
    func mergeVersioned(_ record: CloudSecretRecord, version: String, removalGroup: String?) async throws -> CloudApplyStatus
    func republication(recordId: String) async throws -> String?
    func mergeReintroduced(_ record: CloudSecretRecord, removalGroup: String) async throws -> CloudApplyStatus
    func captureRemovals() async throws -> [CloudSecretRemoval]
    func validateRemoval(_ removal: CloudSecretRemoval) async throws
    func mergeRemoval(_ removal: CloudSecretRemoval) async throws -> CloudApplyStatus
    func verifyRemoval(_ removal: CloudSecretRemoval, outcome: CloudApplyStatus) async throws -> Bool
}

/// One source owner per adapter; a payload cannot rename itself to another domain.
/// fix12c (24 Dec): a store whose already-queued records of some files must leave the send queue once per start (never
/// sent; nothing deleted). nil: this store has nothing of the kind; a set: the whole-file record ids (their "/part/n" go too).
public protocol CloudSecretsQueueLeaveOut: Sendable {
    func queueLeaveOut() async throws -> Set<String>?
}

public actor CloudSecretsLogicalAdapter: CloudDomainAdapter, CloudImportRetryReadiness, CloudKeptInventory {
    /// fix12c: see `CloudSecretsQueueLeaveOut`; nil when the store does not take part.
    public func queueLeaveOut() async throws -> Set<String>? { try await (store as? any CloudSecretsQueueLeaveOut)?.queueLeaveOut() }
    public nonisolated let inventoryRows: [String]
    public nonisolated let sourceId: String
    public nonisolated let domain: CloudSecretsDomain
    private let store: any CloudSecretsLogicalStore
    private let content: any CloudContentPort
    private let policy: CloudSecretsPolicy
    private let deviceId: String
    private let retainIncomingConflict: @Sendable (CloudOperation) async throws -> Void
    private let keepConflicts: @Sendable ([CloudOperation]) async throws -> CloudLocalReceipt
    private var preparedDigests: [String: String] = [:]
    private var verified: [String: CloudVerification] = [:]
    private var busy = false
    // Keyed fingerprints (root-derived HMAC of the record id and of the record)
    // remain local and are never part of an operation. With a known store they
    // survive restarts, so an app start uploads only what changed (L7).
    private var known: [String: String] = [:]
    private var knownEpoch: Int?
    private var importing: [String: String] = [:]
    private var importingEpoch: Int?
    private var outgoing: [String: (record: String, key: String, digest: String, epoch: Int, queue: String?)] = [:]
    private let knownStore: (any CloudSecretsKnownStore)?
    private let admissionLifetime: CloudArrivalWriteLifetime?
    private var knownSlot: String?
    private var knownDirty = false
    private var knownQueue: String?
    // Queued but not yet confirmed by the cloud (round-6 review: the mark is
    // written only on the cloud's read-back receipt). In memory only: after a
    // restart an unconfirmed record is simply queued once more.
    private var inFlight: [String: (key: String, digest: String, epoch: Int, queue: String?, at: Int64)] = [:]
    // The outbox's identity, set by the service before anything is queued.
    private var queueId: String?
    // Per record: left on this Mac because it is too large to send. Kept until
    // that record changes or disappears.
    private var tooLarge: [String: String] = [:]
    /// n4: the mark read just before the last whole capture whose changes were queued, and when. In memory only: every
    /// start reads whole, and so does a look a day after the last whole one, whatever the mark says.
    private var captured: (mark: String, at: Int64)?
    public static let wholeLookMs: Int64 = 86_400_000
    /// Moves at the start and the end of every arrival: a capture leaves out what is arriving at that moment, so the
    /// first look after it reads whole again.
    private var importTurns = 0
    /// s65: one keyed fingerprint of everything the last whole read found (never a name or a value), in memory only. Every
    /// whole read makes it anyway, so the list for the phones knows without reading whether a source holds what it held.
    private var contentSeen: (digest: String, epoch: Int, at: Int64)?
    /// The sync reads every source each 10 minutes (or its own change mark says nothing moved); older than this it is read.
    public static let contentSeenMs: Int64 = 1_200_000
    /// s67: the last count of what this source holds, the content mark it stands for, and what was left on this Mac then.
    private var inventoried: (mark: String, items: Int, bytes: Int64, left: Set<String>, problems: [String])?
    private static func steady() -> Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    // Records whose sealed size a snapshot has measured exactly.
    private var measured: Set<String> = []
    // Plain reasons, with counts, for incoming items closed without applying.
    private var notes: [String: Int] = [:]
    public func notices() -> [String: Int] { notes }
    /// The person has seen them.
    public func clearNotices() { notes.removeAll() }
    private var watchers: [UUID: AsyncThrowingStream<CloudOperation, Error>.Continuation] = [:]
    public init(store: any CloudSecretsLogicalStore, content: any CloudContentPort, policy: CloudSecretsPolicy, deviceId: String,
                keepConflicts: @escaping @Sendable ([CloudOperation]) async throws -> CloudLocalReceipt,
                retainIncomingConflict: @escaping @Sendable (CloudOperation) async throws -> Void,
                known knownStore: (any CloudSecretsKnownStore)? = nil,
                admissionLifetime: CloudArrivalWriteLifetime? = nil) {
        self.store = store; self.content = content; self.policy = policy; self.deviceId = deviceId; self.keepConflicts = keepConflicts; self.retainIncomingConflict = retainIncomingConflict
        self.knownStore = knownStore; self.admissionLifetime = admissionLifetime
        inventoryRows = [store.inventoryRow]; sourceId = store.sourceId; domain = store.domain
    }
    /// s67: records an owner hands over again and again as the very same (`CloudSecretsRepeatedRecords`): each was checked,
    /// written out and marked once under this key and queue, and only a new or changed one goes that way again. In memory
    /// only, the owner's own copies; gone with `seal()`.
    private struct Repeated {
        let record: CloudSecretRecord
        let epoch: Int
        var marked: (queue: String?, key: String, value: String, bytes: Int64)?
    }
    private var repeated: [String: Repeated] = [:]
    private var seals = 0
    /// Tests: records checked, and records written out to be marked, so far.
    private(set) var recordsChecked = 0
    private(set) var recordsMarked = 0
    private var repeats: Bool { (store as? any CloudSecretsRepeatedRecords)?.repeatsRecords == true }
    /// The keyed name and mark of one record, and its size written out.
    private func marked(_ record: CloudSecretRecord, _ marks: Digest, epoch: Int) async throws -> (key: String, value: String, bytes: Int64) {
        let id = record.recordId
        var version: String?
        if repeats {
            if let owner = store as? any CloudSecretsDeletingStore { version = try await owner.versionForUpload(record) }
            // A deliberate Put back goes out in another form until it is there: always made anew.
            if version == nil, let held = repeated[id], held.epoch == epoch, let made = held.marked, made.queue == marks.queue, held.record == record {
                return (made.key, made.value, made.bytes)
            }
        }
        recordsMarked += 1
        let plain = try await encodedRecord(record)
        let made = (key: marks.id(id), value: marks.record(plain), bytes: Int64(plain.count))
        if repeats, version == nil, let held = repeated[id], held.epoch == epoch, held.record == record {
            repeated[id]?.marked = (marks.queue, made.key, made.value, made.bytes)
        }
        return made
    }
    private struct Digest {
        let keyed: CloudSecretsFingerprinter?
        /// The queue these marks belong to (it is part of their key).
        let queue: String?
        func id(_ recordId: String) -> String { mark(Data("id\n".utf8) + Data(recordId.utf8)) }
        func slot(_ sourceId: String) -> String { mark(Data("source\n".utf8) + Data(sourceId.utf8)) }
        func record(_ plain: Data) -> String { mark(Data("record\n".utf8) + plain) }
        private func mark(_ bytes: Data) -> String { keyed.map { $0(bytes) } ?? CloudSecretsCrypto.hash(bytes) }
    }
    /// The outbox's identity (`CloudOutboxPort.outboxIdentity()`); nil when it
    /// cannot state one, and then no mark is kept across restarts.
    public func useOutbox(queue: String?) {
        queueId = queue.flatMap { $0.isEmpty ? nil : $0 }
    }
    /// Plain words for records left on this Mac.
    private var ownerProblems: [String] = []
    public func gaps() -> [String] { Array(Set(Array(tooLarge.values) + ownerProblems)).sorted() }
    /// The sync core's own record limits (CloudWire, set by the sync owner), for
    /// every caller of this adapter: capture, bootstrap pages, "keep both".
    static func fits(_ operation: CloudOperation) throws -> Bool {
        try CloudSecretsCanonical.encode(operation.payload).count <= CloudWire.maximumRecordPayloadBytes
            && CloudSecretsCanonical.encode(operation).count <= CloudWire.maximumRecordBytes
    }
    /// n4: everything a capture's outcome rests on, without reading one item: the store's own mark, the key generation, the
    /// queue the "already sent" marks belong to, and arrivals. nil: not known (or closed, locked, arriving): read whole.
    public func changeMark() async -> String? {
        guard let owner = store as? any CloudSecretsChangeMarking, !busy, let queueId else { return nil }
        guard (try? await policy.require(domain.purpose, stage: .capture)) != nil else { return nil }
        let state = await content.state(storageClass: .secrets), turns = importTurns
        guard state.available, let mark = try? await owner.changeMark(), !busy, importTurns == turns else { return nil }
        return [mark, String(state.epoch), queueId, String(turns)].joined(separator: "\n")
    }
    /// True when the last whole capture was made under this very mark, less than a day ago.
    func holds(_ mark: String, now: Int64) async -> Bool {
        guard let captured, captured.mark == mark, now >= captured.at, now - captured.at < Self.wholeLookMs else { return false }
        await (store as? any CloudSecretsChangeMarking)?.foundUnchanged()
        contentSeen?.at = Self.steady()
        return true
    }
    /// s65: what this source held at the last whole read (the sync's own, or `exportMarked`), and arrivals since. nil: never
    /// read whole in this run, the last whole read failed, or the key generation changed: read it.
    public func contentMark() async -> String? {
        let state = await content.state(storageClass: .secrets)
        guard state.available, let contentSeen, contentSeen.epoch == state.epoch,
              Self.steady() - contentSeen.at < Self.contentSeenMs else { return nil }
        return [contentSeen.digest, String(contentSeen.epoch), String(importTurns)].joined(separator: "\n")
    }
    /// The records with the mark that stands for exactly these records (nil when no key is here to make one).
    public func exportMarked() async throws -> (records: [CloudSecretRecord], mark: String?) {
        do {
            let turns = importTurns, records = try await exportRecords()
            let state = await content.state(storageClass: .secrets)
            guard state.available, let marks = try? await digest(epoch: state.epoch) else { contentSeen = nil; return (records, nil) }
            var seen: [String] = []
            for record in records {
                let made = try await marked(record, marks, epoch: state.epoch)
                seen.append(made.key + made.value)
            }
            noteContent(seen, epoch: state.epoch)
            // Something arrived while it was read: these records may be of before or after it.
            return (records, turns == importTurns ? await contentMark() : nil)
        } catch { contentSeen = nil; throw error }
    }
    private func noteContent(_ seen: [String], epoch: Int) {
        contentSeen = (CloudSecretsCrypto.hash(Data(seen.sorted().joined(separator: "\n").utf8)), epoch, Self.steady())
    }
    func wasCaptured(_ mark: String?, now: Int64) { captured = mark.map { ($0, now) } }
    /// Operations queued but not yet confirmed by the cloud.
    public func pendingOperationIds() -> [String] { Array(inFlight.keys) }
    /// The cloud read these back: only now is "already uploaded" written.
    public func confirmed(operationIds: Set<String>) async {
        var uploaded: [Int: [String: Int64]] = [:]
        for id in operationIds {
            guard let saved = inFlight.removeValue(forKey: id) else { continue }
            knownDirty = true
            if knownEpoch == saved.epoch, knownQueue == saved.queue { setKnown(saved.key, saved.digest) }
            uploaded[saved.epoch, default: [:]][saved.key + "\n" + saved.digest] = saved.at
        }
        await persistKnown()
        guard !uploaded.isEmpty, let owner = store as? any CloudSecretsExchangedStore else { return }
        let candidates = await owner.notYetExchanged()
        var agreed: [(record: CloudSecretRecord, at: Int64)] = []
        for (epoch, sent) in uploaded {
            guard let marks = try? await digest(epoch: epoch) else { continue }
            for record in candidates {
                guard let plain = try? await encodedRecord(record) else { continue }
                if let at = sent[marks.id(record.recordId) + "\n" + marks.record(plain)] { agreed.append((record, at)) }
            }
        }
        if !agreed.isEmpty { await owner.exchanged(agreed) }
    }
    static func tooLargeWords(_ domain: CloudSecretsDomain) -> String {
        let item: String
        switch domain {
        case .apiKey: item = "An API key"
        case .server: item = "A server password or key"
        case .ssh: item = "An SSH file"
        case .mcp: item = "An MCP server"
        case .taskConnection: item = "A task connection token"
        case .receiver: item = "The Receiver's secrets"
        case .browserCookies: item = "A browser sign-in"
        case .browserPassword: item = "A saved browser password"
        case .project: item = "A project's secret settings"
        case .app: item = "An app sign-in"
        case .aiSubscription: item = "An AI subscription sign-in"
        case .whatsapp: item = "A WhatsApp agent's key"
        }
        return item + " is too large to save in Cloud. It stays on this Mac."
    }
    private func digest(epoch: Int) async throws -> Digest {
        let queue = queueId
        guard let secrets = content as? CloudSecretsContent else { return Digest(keyed: nil, queue: queue) }
        let label = queue.map { sourceId + "\nqueue:" + $0 } ?? sourceId
        return Digest(keyed: try await secrets.fingerprinter(label: label, epoch: epoch), queue: queue)
    }
    /// Switch to `epoch` and the current queue: load their durable marks. Marks
    /// persist only with a queue identity, so a lost or rebuilt queue (new
    /// identity, or none) never leaves an unchanged secret skipped. A failed
    /// load only means some records upload again.
    private func useKnown(epoch: Int, marks: Digest) async {
        guard knownEpoch != epoch || knownQueue != queueId else { return }
        knownEpoch = epoch; knownQueue = queueId
        known = [:]; knownDirty = false; inFlight = [:]
        knownSlot = marks.keyed == nil || queueId == nil ? nil : marks.slot(sourceId)
        guard let knownStore, let knownSlot else { return }
        if let saved = try? await knownStore.load(slot: knownSlot, epoch: epoch) {
            known = saved.entries
            for (operation, value) in saved.pending {
                let parts = value.split(separator: "\n", omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                inFlight[operation] = (String(parts[0]), String(parts[1]), epoch, queueId, policy.now())
            }
        }
    }
    private func setKnown(_ key: String, _ value: String?) {
        guard known[key] != value else { return }
        known[key] = value; knownDirty = true
    }
    private func persistKnown() async {
        // Only keyed fingerprints are written, and only when something changed.
        guard knownDirty, let knownStore, let knownEpoch, let knownSlot else { return }
        let pending = inFlight.mapValues { $0.key + "\n" + $0.digest }
        if (try? await knownStore.save(slot: knownSlot, epoch: knownEpoch, entries: known, pending: pending)) != nil { knownDirty = false }
    }
    public func check(_ record: CloudSecretRecord, stage: CloudSecretsStage) async throws {
        try admissionLifetime?.check()
        try await policy.require(domain.purpose, stage: stage)
        guard record.sourceId == sourceId, record.domain == domain.rawValue, !record.recordId.isEmpty else { throw CloudFailure.invalidRequest }
        if stage == .importRecords { try await ownerStep(stage: "check") { try await self.store.validate(record) } }
        else { try await store.validate(record) }
    }
    /// A keyed store (project secret files) gets this generation's keys before it captures or judges a record; nil
    /// while the key is not here, so it can neither name nor accept anything.
    private func provideKeys() async throws {
        try admissionLifetime?.check()
        guard let keyed = store as? any CloudSecretsKeyedStore else { return }
        let state = await content.state(storageClass: .secrets)
        guard state.available, let secrets = content as? CloudSecretsContent else { await keyed.use(keys: nil); return }
        // A failed epoch lookup must not ask a keyed owner to capture an empty replacement
        // ledger. The owner retains its old encrypted originals until activation can succeed.
        let keys = try await secrets.storeKeys(label: sourceId, epoch: state.epoch)
        try admissionLifetime?.check()
        try Task.checkCancellation()
        await keyed.use(keys: keys)
        do {
            try admissionLifetime?.check()
            try Task.checkCancellation()
        } catch {
            await keyed.use(keys: nil)
            throw error
        }
    }
    private func encodedRecord(_ record: CloudSecretRecord) async throws -> Data {
        if let owner = store as? any CloudSecretsDeletingStore, let version = try await owner.versionForUpload(record) {
            let group = try await owner.republication(recordId: record.recordId)
            return try CloudSecretsCanonical.encode(CloudSecretVersionedPut(record: record, version: version, removalGroup: group))
        }
        return try CloudSecretsCanonical.encode(record)
    }
    private func beforeCapture() async throws {
        try admissionLifetime?.check()
        try await provideKeys()
        try admissionLifetime?.check()
        try await policy.require(domain.purpose, stage: .capture)
        guard await content.state(storageClass: .secrets).available else { throw CloudFailure.secretsLocked }
    }
    public func exportRecords() async throws -> [CloudSecretRecord] {
        try await beforeCapture()
        let records = try await store.capture()
        ownerProblems = await (store as? any CloudSecretsCaptureReporting)?.captureProblems() ?? []
        guard Set(records.map(\.recordId)).count == records.count else { throw CloudFailure.idReused }
        guard repeats else {
            for record in records { recordsChecked += 1; try await check(record, stage: .export) }
            return records
        }
        // s67: the same rules, once for all of them; a record is checked by itself only when it is not the one checked before.
        try admissionLifetime?.check()
        try await policy.require(domain.purpose, stage: .export)
        let epoch = await content.state(storageClass: .secrets).epoch, turn = seals, last = repeated
        var next: [String: Repeated] = [:]
        next.reserveCapacity(records.count)
        for record in records {
            if let held = last[record.recordId], held.epoch == epoch, held.record == record { next[record.recordId] = held; continue }
            recordsChecked += 1
            try await check(record, stage: .export)
            next[record.recordId] = Repeated(record: record, epoch: epoch)
        }
        if turn == seals { repeated = next }
        return records
    }
    /// The size of one page a paged store hands over (review P2-M3). Internal so a test can read it.
    static let pageBytes = 2 * 1024 * 1024
    /// Only a paged store without a sealed Bin reads page by page; every other store keeps its one list.
    private var pagedStore: (any CloudSecretsPagedStore)? {
        store is any CloudSecretsDeletingStore ? nil : store as? any CloudSecretsPagedStore
    }
    /// One look of a paged store: the same checks as `exportRecords`, applied to each page before `body` sees it.
    /// Returns every record id of the look (ids only, never the records).
    private func eachPage(_ paged: any CloudSecretsPagedStore, _ body: ([CloudSecretRecord]) async throws -> Void) async throws -> Set<String> {
        try await beforeCapture()
        let look = try await paged.beginPages(maximumBytes: Self.pageBytes)
        var ids: Set<String> = []
        do {
            ownerProblems = await (store as? any CloudSecretsCaptureReporting)?.captureProblems() ?? []
            while let page = try await paged.nextPage(look) {
                for record in page {
                    guard ids.insert(record.recordId).inserted else { throw CloudFailure.idReused }
                    try await check(record, stage: .export)
                }
                try await body(page)
            }
        } catch {
            await paged.endPages(look)
            throw error
        }
        await paged.endPages(look)
        return ids
    }
    /// Review P2-M3: a paged store's changed records are sealed and handed to `send` one page at a time (the caller
    /// queues each page before the next is read), so a look never holds more than one page of a large download.
    /// Nil for a store that hands one list: the caller uses `changedSnapshot`.
    public func sendChangedPages(cut: CloudSnapshotCut,
                                 send: @Sendable (CloudDomainSnapshot) async throws -> CloudLocalReceipt) async throws -> [CloudLocalReceipt]? {
        guard let paged = pagedStore else { return nil }
        var whole = false
        defer { if !whole { contentSeen = nil } }
        let state = await content.state(storageClass: .secrets)
        guard state.available else { throw CloudFailure.secretsLocked }
        let marks = try await self.digest(epoch: state.epoch)
        var seen: [String] = []
        if knownEpoch != state.epoch || knownQueue != queueId { outgoing.removeAll(); await useKnown(epoch: state.epoch, marks: marks) }
        var receipts: [CloudLocalReceipt] = []
        let ids = try await eachPage(paged) { page in
            let waiting = Set(inFlight.values.filter { $0.epoch == state.epoch && $0.queue == queueId }.map { $0.key + "\n" + $0.digest })
            var changed: [CloudSecretRecord] = []
            for record in page {
                let key = marks.id(record.recordId), value = marks.record(try await encodedRecord(record))
                seen.append(key + value)
                if known[key] != value, !waiting.contains(key + "\n" + value),
                   !(importingEpoch == state.epoch && importing[key] == value) { changed.append(record) }
            }
            guard !changed.isEmpty else { return }
            let snapshot = try await snapshot(records: changed, cut: cut)
            guard !snapshot.operations.isEmpty else { return }
            receipts.append(try await send(snapshot))
        }
        tooLarge = tooLarge.filter { id, _ in ids.contains(id) }
        noteContent(seen, epoch: state.epoch); whole = true
        return receipts
    }
    /// Review P2-M3: the first saved copy of a paged store, one bounded page at a time. Each page's coverage holds the
    /// totals so far, so the last page states the whole source (the sync core keeps the last coverage of a source).
    public func snapshotPages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
        let reader = CloudSecretsPageReader(adapter: self, cut: cut, paged: pagedStore)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }
    fileprivate func beginSnapshotPages(_ paged: any CloudSecretsPagedStore) async throws -> UUID {
        try await beforeCapture()
        let look = try await paged.beginPages(maximumBytes: Self.pageBytes)
        ownerProblems = await (store as? any CloudSecretsCaptureReporting)?.captureProblems() ?? []
        return look
    }
    /// One page of the first saved copy; nil once the look has no more records. `pass` carries the look's totals.
    fileprivate func nextSnapshotPage(_ paged: any CloudSecretsPagedStore, look: UUID, cut: CloudSnapshotCut,
                                      pass before: CloudSecretsPagePass) async throws -> (CloudDomainSnapshot?, CloudSecretsPagePass) {
        var pass = before
        guard let page = try await paged.nextPage(look) else {
            tooLarge = tooLarge.filter { id, _ in pass.ids.contains(id) }
            guard !pass.emitted else { return (nil, pass) }
            // A source with nothing to save still states its (empty) coverage once.
            pass.emitted = true
            return (try await snapshot(records: [], cut: cut), pass)
        }
        for record in page {
            guard pass.ids.insert(record.recordId).inserted else { throw CloudFailure.idReused }
            try await check(record, stage: .export)
        }
        let made = try await snapshot(records: page, cut: cut)
        pass.emitted = true
        for item in made.coverage { pass.items += item.items; pass.bytes += item.bytes }
        return (.init(cut: cut, operations: made.operations, files: [], coverage: [.init(sourceId: sourceId,
            inventoryRow: store.inventoryRow, complete: gaps().isEmpty, items: pass.items, bytes: pass.bytes, blockedReasons: gaps())]), pass)
    }
    public func keptInventory() async throws -> [CloudSourceInventory] {
        try admissionLifetime?.check()
        try await policy.require(domain.purpose, stage: .capture)
        // The mark is of the last whole read, at most `contentSeenMs` old; a failed read, an arrival or another key end it.
        guard let mark = await contentMark(), let held = inventoried, held.mark == mark,
              held.left == Set(tooLarge.keys), held.problems == ownerProblems else { return try await sourceInventory() }
        return [.init(sourceId: sourceId, inventoryRow: store.inventoryRow, domain: domain.rawValue,
                      items: held.items, bytes: held.bytes, complete: gaps().isEmpty, blockedReasons: gaps())]
    }
    /// The count just made, kept with the mark of the very records it counted. `turns`: arrivals seen before they were read.
    private func keepInventory(_ seen: [String]?, epoch: Int, turns: Int, items: Int, bytes: Int64) async {
        inventoried = nil
        guard let seen, turns == importTurns else { return }
        noteContent(seen, epoch: epoch)
        guard let mark = await contentMark(), turns == importTurns else { return }
        inventoried = (mark, items, bytes, Set(tooLarge.keys), ownerProblems)
    }
    public func sourceInventory() async throws -> [CloudSourceInventory] {
        if let paged = pagedStore { return try await pagedInventory(paged) }
        let turns = importTurns
        let all = try await exportRecords()
        tooLarge = tooLarge.filter { id, _ in all.contains { $0.recordId == id } }
        // Right after a start nothing has been measured yet: judge each record
        // by an upper estimate of its sealed size (base64 of the ciphertext plus
        // the envelope), so a too-large one is never counted as saved before a
        // capture measures it exactly (round-7 S-1).
        // A record whose mark shows the cloud already has it is never flagged
        // (round-8 S-1): no capture would ever measure it again to clear it.
        // Locked or no key: no marks to compare, so the estimate alone decides.
        let state = await content.state(storageClass: .secrets)
        var marks: Digest?
        if state.available { marks = try? await self.digest(epoch: state.epoch) }
        if let marks, knownEpoch != state.epoch || knownQueue != queueId { await useKnown(epoch: state.epoch, marks: marks) }
        var seen: [String]? = marks == nil ? nil : [], bytes: Int64 = 0, records: [CloudSecretRecord] = []
        for record in all {
            let size = try await estimate(record, marks, epoch: state.epoch, seen: &seen)
            // A record left on this Mac is not counted as saved, and the source is
            // not complete while any is left.
            guard tooLarge[record.recordId] == nil else { continue }
            records.append(record); bytes += size
        }
        var items = await store.itemCount(records)
        if let reported = await (store as? any CloudSecretsCaptureReporting)?.captureItemCount() { items = reported }
        await keepInventory(seen, epoch: state.epoch, turns: turns, items: items, bytes: bytes)
        return [.init(sourceId: sourceId, inventoryRow: store.inventoryRow, domain: domain.rawValue,
                      items: items, bytes: bytes, complete: gaps().isEmpty, blockedReasons: gaps())]
    }
    /// One record of an inventory, written out once: its mark goes to `seen`, it is flagged when it looks too large to send
    /// (see `sourceInventory`), and its own size is the answer.
    private func estimate(_ record: CloudSecretRecord, _ marks: Digest?, epoch: Int, seen: inout [String]?) async throws -> Int64 {
        let size: Int64, saved: Bool
        if let marks {
            let made = try await marked(record, marks, epoch: epoch)
            seen?.append(made.key + made.value)
            size = made.bytes; saved = knownEpoch == epoch && known[made.key] == made.value
        } else { size = Int64(try await encodedRecord(record).count); saved = false }
        if !measured.contains(record.recordId), tooLarge[record.recordId] == nil, !saved,
           (size + 2) / 3 * 4 + 1024 > Int64(CloudWire.maximumRecordPayloadBytes) { tooLarge[record.recordId] = Self.tooLargeWords(domain) }
        return size
    }
    /// `sourceInventory` for a paged store: the same estimate and sums, one page at a time.
    private func pagedInventory(_ paged: any CloudSecretsPagedStore) async throws -> [CloudSourceInventory] {
        let turns = importTurns
        let state = await content.state(storageClass: .secrets)
        var marks: Digest?
        if state.available { marks = try? await self.digest(epoch: state.epoch) }
        if let marks, knownEpoch != state.epoch || knownQueue != queueId { await useKnown(epoch: state.epoch, marks: marks) }
        var bytes: Int64 = 0, items = 0, seen: [String]? = marks == nil ? nil : []
        let ids = try await eachPage(paged) { page in
            var kept: [CloudSecretRecord] = []
            for record in page {
                let size = try await estimate(record, marks, epoch: state.epoch, seen: &seen)
                guard tooLarge[record.recordId] == nil else { continue }
                kept.append(record); bytes += size
            }
            items += await store.itemCount(kept)
        }
        tooLarge = tooLarge.filter { id, _ in ids.contains(id) }
        if let reported = await (store as? any CloudSecretsCaptureReporting)?.captureItemCount() { items = reported }
        await keepInventory(seen, epoch: state.epoch, turns: turns, items: items, bytes: bytes)
        return [.init(sourceId: sourceId, inventoryRow: store.inventoryRow, domain: domain.rawValue,
                      items: items, bytes: bytes, complete: gaps().isEmpty, blockedReasons: gaps())]
    }
    public func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
        let records = try await exportRecords()
        return try await snapshotWithRemovals(records: records, cut: cut)
    }
    public func changedSnapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
        var whole = false
        defer { if !whole { contentSeen = nil } }
        let rows = try await exportRecords()
        let state = await content.state(storageClass: .secrets)
        guard state.available else { throw CloudFailure.secretsLocked }
        let marks = try await self.digest(epoch: state.epoch)
        if knownEpoch != state.epoch || knownQueue != queueId { outgoing.removeAll(); await useKnown(epoch: state.epoch, marks: marks) }
        tooLarge = tooLarge.filter { id, _ in rows.contains { $0.recordId == id } }
        let waiting = Set(inFlight.values.filter { $0.epoch == state.epoch && $0.queue == queueId }.map { $0.key + "\n" + $0.digest })
        var changed: [CloudSecretRecord] = [], seen: [String] = []
        for record in rows {
            let (key, value, _) = try await marked(record, marks, epoch: state.epoch)
            seen.append(key + value)
            if known[key] != value, !waiting.contains(key + "\n" + value),
               !(importingEpoch == state.epoch && importing[key] == value) { changed.append(record) }
        }
        noteContent(seen, epoch: state.epoch); whole = true
        return try await snapshotWithRemovals(records: changed, cut: cut)
    }
    public func markPublished(_ snapshot: CloudDomainSnapshot, receipt: CloudLocalReceipt) async throws {
        guard Set(receipt.operationIds) == Set(snapshot.operations.map(\.opId)) else { throw CloudFailure.checksumMismatch }
        for operation in snapshot.operations {
            guard let saved = outgoing[operation.opId], saved.record == operation.entityId else { throw CloudFailure.invalidRequest }
            if (knownEpoch == nil || saved.epoch > knownEpoch!) && saved.queue == queueId {
                let marks = try await digest(epoch: saved.epoch)
                await useKnown(epoch: saved.epoch, marks: marks)
            }
            // Queued is not uploaded: wait for the cloud's receipt. A record
            // queued for another queue or epoch is dropped and uploads again.
            if knownEpoch == saved.epoch, knownQueue == saved.queue {
                inFlight[operation.opId] = (saved.key, saved.digest, saved.epoch, saved.queue, operation.createdAt); knownDirty = true
            }
            outgoing[operation.opId] = nil
        }
        await persistKnown()
    }
    private func snapshotWithRemovals(records: [CloudSecretRecord], cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
        let puts = try await snapshot(records: records, cut: cut)
        guard let owner = store as? any CloudSecretsDeletingStore else { return puts }
        let state = await content.state(storageClass: .secrets)
        guard state.available else { throw CloudFailure.secretsLocked }
        let marks = try await digest(epoch: state.epoch)
        let waiting = Set(inFlight.values.map { $0.key + "\n" + $0.digest })
        var operations = puts.operations
        for removal in try await owner.captureRemovals() {
            try await owner.validateRemoval(removal)
            let plain = try CloudSecretsCanonical.encode(removal)
            let key = marks.id(removal.recordId), value = marks.record(plain)
            guard known[key] != value, !waiting.contains(key + "\n" + value) else { continue }
            try await policy.require(domain.purpose, stage: .upload)
            let envelope = try await content.seal(plain, blobId: UUID().uuidString.lowercased(), storageClass: .secrets,
                purpose: domain.purpose, epoch: state.epoch, codec: .identity)
            let payload = CloudValue(try NativeRPCValue.parseJSON(JSONEncoder().encode(envelope)))
            let id = UUID().uuidString.lowercased()
            let operation = CloudOperation(v: 1, opId: id, originDevice: deviceId, domain: domain.rawValue,
                entityId: removal.recordId, revision: id, parents: [], kind: .archive,
                source: .init(sourceId: sourceId, recordId: removal.recordId), createdAt: cut.at,
                payload: payload, payloadHash: try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(payload)))
            guard try Self.fits(operation) else { throw CloudFailure.invalidRequest }
            outgoing[id] = (removal.recordId, key, value, state.epoch, queueId)
            operations.append(operation)
        }
        return .init(cut: cut, operations: operations, files: [], coverage: puts.coverage)
    }
    public func snapshot(records: [CloudSecretRecord], cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
        for record in records { try await check(record, stage: .export) }
        let state = await content.state(storageClass: .secrets)
        guard state.available else { throw CloudFailure.secretsLocked }
        var operations: [CloudOperation] = []
        var bytes: Int64 = 0
        let marks = try await self.digest(epoch: state.epoch)
        var kept: [CloudSecretRecord] = []
        for record in records {
            try await check(record, stage: .upload)
            let plain = try await encodedRecord(record)
            bytes += Int64(plain.count)
            let envelope = try await content.seal(plain, blobId: UUID().uuidString.lowercased(), storageClass: .secrets,
                purpose: domain.purpose, epoch: state.epoch, codec: .identity)
            let value = CloudValue(try NativeRPCValue.parseJSON(JSONEncoder().encode(envelope)))
            let operationId = UUID().uuidString.lowercased()
            // Sent again (a renewed key, a rebuilt queue), an old value keeps its own time: it must never look like a
            // new change to a Mac that has a newer one.
            let changedAt = await (store as? any CloudSecretsExchangedStore)?.agreedAt(record) ?? cut.at
            let operation = CloudOperation(v: 1, opId: operationId, originDevice: deviceId,
                // The sync core requires revision == opId (CloudSyncSupport.validate).
                domain: domain.rawValue, entityId: record.recordId, revision: operationId, parents: [], kind: .put,
                source: .init(sourceId: sourceId, recordId: record.recordId), createdAt: changedAt,
                payload: value, payloadHash: try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(value)))
            // Measured against the sync core's own record limits, for every
            // caller. Over them: not queued, not marked, reported.
            measured.insert(record.recordId)
            guard try Self.fits(operation) else { tooLarge[record.recordId] = Self.tooLargeWords(domain); continue }
            tooLarge[record.recordId] = nil
            outgoing[operationId] = (record.recordId, marks.id(record.recordId), marks.record(plain), state.epoch, queueId)
            operations.append(operation)
            kept.append(record)
        }
        let itemCount = await store.itemCount(kept)
        return .init(cut: cut, operations: operations, files: [], coverage: [.init(sourceId: sourceId,
            inventoryRow: store.inventoryRow, complete: gaps().isEmpty, items: itemCount, bytes: bytes, blockedReasons: gaps())])
    }
    public func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> {
        // Durable replay belongs to the shared outbox. An old observer cursor
        // requires a source snapshot rather than silently skipping missed changes.
        guard after == nil else { return AsyncThrowingStream { $0.finish(throwing: CloudFailure.unavailable) } }
        let id = UUID()
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            watchers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeWatcher(id) } }
        }
    }
    public func seal() async {
        await (store as? any CloudSecretsKeyedStore)?.use(keys: nil)
        preparedDigests.removeAll(); verified.removeAll()
        known.removeAll(); importing.removeAll(); outgoing.removeAll(); knownEpoch = nil; importingEpoch = nil; knownQueue = nil
        inFlight.removeAll(); tooLarge.removeAll(); measured.removeAll(); notes.removeAll(); captured = nil; contentSeen = nil
        repeated.removeAll(); seals += 1; inventoried = nil
        for continuation in watchers.values { continuation.finish(throwing: CloudFailure.gateClosed) }
        watchers.removeAll()
    }
    private func removeWatcher(_ id: UUID) { watchers[id] = nil }
    public func publishChanged(_ snapshot: CloudDomainSnapshot) {
        for (id, continuation) in watchers {
            for operation in snapshot.operations {
                switch continuation.yield(operation) {
                case .dropped: continuation.finish(throwing: CloudFailure.unavailable); watchers[id] = nil
                case .terminated: watchers[id] = nil
                case .enqueued: break
                @unknown default: continuation.finish(throwing: CloudFailure.unavailable); watchers[id] = nil
                }
            }
        }
    }
    static let olderEpochWords = "Items saved before \"Start new saved passwords\" were skipped. They belong to the older archive."
    static let notAppliedWords = "A removal from another device could not be checked, so nothing was removed here."
    /// Opens incoming records. A record sealed under an epoch older than this
    /// Mac's key belongs to the archive kept by "Start new saved passwords":
    /// nobody in the current epoch can open it, so it is skipped and counted,
    /// never a failure that stalls restore (round-6 review R6-2).
    /// Older epochs receive a final skipped result. A removal instead needs its own valid saved-passwords
    /// envelope and an opted-in owner with a sealed Bin; a put relabelled as an archive is never authority.
    private func decodeIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> (pairs: [(CloudSecretRecord, CloudOperation)], removals: [(CloudSecretRemoval, CloudOperation)], versioned: [String: CloudSecretVersionedPut], refused: [CloudItemResult]) {
        try await provideKeys()
        try await policy.require(domain.purpose, stage: .download)
        guard files.isEmpty else { throw CloudFailure.invalidRequest }
        let current = await content.state(storageClass: .secrets)
        var versioned: [String: CloudSecretVersionedPut] = [:]
        var pairs: [(CloudSecretRecord, CloudOperation)] = [], removals: [(CloudSecretRemoval, CloudOperation)] = [], refused: [CloudItemResult] = []
        for operation in operations {
            guard operation.v == 1, operation.domain == domain.rawValue, operation.source.sourceId == sourceId,
                  operation.entityId == operation.source.recordId,
                  try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(operation.payload)) == operation.payloadHash else { throw CloudFailure.invalidRequest }
            guard operation.kind == .put else {
                // Review 15 Nov (decision 4, R8-3): every other kind (`append`, `supersede`) and EVERY failure while
                // opening a removal (its envelope, class, purpose, seal, decoding, checks, an absurd date) ends with a
                // FINAL "not applied" row: no writer runs and the feed never stalls. Only "locked right now" retries.
                // A removal is only ever authority when it opens under the saved-passwords key as a typed removal of
                // this source, for an owner with a sealed Bin.
                guard operation.kind == .archive, let owner = store as? any CloudSecretsDeletingStore else {
                    refused.append(.init(entityId: operation.entityId, status: .alreadyPresent, reason: Self.notAppliedWords)); continue
                }
                do {
                    let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(operation.payload), maximumBytes: CloudWire.maximumBlobBytes)
                    guard envelope.storageClass == .secrets, envelope.purpose == domain.purpose else { throw CloudFailure.invalidRequest }
                    if current.available, envelope.epoch < current.epoch {
                        refused.append(.init(entityId: operation.entityId, status: .alreadyPresent, reason: Self.olderEpochWords)); continue
                    }
                    let plain = try await content.open(envelope)
                    let removal = try CloudWire.decode(CloudSecretRemoval.self, from: plain, maximumBytes: CloudWire.maximumPlainChunkBytes)
                    guard removal.sourceId == sourceId, removal.domain == domain.rawValue, removal.recordId == operation.entityId else { throw CloudFailure.invalidRequest }
                    try await owner.validateRemoval(removal)
                    removals.append((removal, operation))
                } catch CloudFailure.secretsLocked {
                    throw CloudFailure.secretsLocked
                } catch {
                    refused.append(.init(entityId: operation.entityId, status: .alreadyPresent, reason: Self.notAppliedWords))
                }
                continue
            }
            let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(operation.payload), maximumBytes: CloudWire.maximumBlobBytes)
            guard envelope.storageClass == .secrets, envelope.purpose == domain.purpose else { throw CloudFailure.invalidRequest }
            if current.available, envelope.epoch < current.epoch {
                refused.append(.init(entityId: operation.entityId, status: .alreadyPresent, reason: Self.olderEpochWords)); continue
            }
            let plain = try await content.open(envelope)
            let record: CloudSecretRecord
            if let put = try? CloudWire.decode(CloudSecretVersionedPut.self, from: plain, maximumBytes: CloudWire.maximumPlainChunkBytes) {
                guard store is any CloudSecretsDeletingStore, UUID(uuidString: put.version) != nil,
                      put.removalGroup.map({ UUID(uuidString: $0) != nil }) ?? true else {
                    refused.append(.init(entityId: operation.entityId, status: .alreadyPresent, reason: Self.notAppliedWords)); continue
                }
                record = put.record; versioned[operation.opId] = put
            } else {
                record = try CloudWire.decode(CloudSecretRecord.self, from: plain, maximumBytes: CloudWire.maximumPlainChunkBytes)
            }
            guard record.recordId == operation.entityId else { throw CloudFailure.invalidRequest }
            try await check(record, stage: .importRecords)
            pairs.append((record, operation))
        }
        return (pairs, removals, versioned, refused)
    }
    public func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
        _ = try await decodeIncoming(operations, files: files)
        let id = UUID().uuidString.lowercased()
        let preparation = CloudPreparedImport(preparationId: id, operations: operations, files: [])
        preparedDigests[id] = try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(preparation))
        return preparation
    }
    public func importRetryReadiness() async throws -> String? {
        guard let owner = store as? any CloudImportRetryReadiness else { return nil }
        return try await owner.importRetryReadiness()
    }
    /// Only owner work is a per-record refusal. Opening, policy and trust checks keep their existing stops.
    private func ownerStep<T: Sendable>(stage: String, _ work: () async throws -> T) async throws -> T {
        do { return try await work() }
        catch let error as CancellationError { throw error }
        catch CloudFailure.secretsLocked { throw CloudFailure.secretsLocked }
        catch let refusal as CloudRecordRefusal { throw refusal }
        catch {
            let kind: String
            switch sourceId {
            case "ai-settings": kind = "AI settings"
            case "key-files": kind = "key files"
            default: kind = "saved passwords (" + domain.rawValue + ")"
            }
            let reason = kind + " " + stage + " refused (" + CloudSecretsLog.caseName(error) + "). This record is kept for another try."
            CloudSyncDiagnostics.shared.info(reason)
            throw CloudRecordRefusal(reason: reason)
        }
    }
    public func applyPrepared(_ preparation: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
        try admissionLifetime?.check()
        guard !busy, UUID(uuidString: preparation.preparationId) != nil else { throw CloudFailure.invalidRequest }
        busy = true; importTurns += 1
        defer { busy = false; importTurns += 1; importing.removeAll(); importingEpoch = nil }
        let digest = try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(preparation))
        if let expected = preparedDigests[preparation.preparationId], expected != digest { throw CloudFailure.checksumMismatch }
        // SYNC persists the ciphertext preparation. Reopen and validate every
        // record after restart; a process-local cache is never the authority.
        let decoded = try await decodeIncoming(preparation.operations, files: preparation.files)
        let pairs = decoded.pairs
        // Revalidate the exact ciphertext preparation before any writer runs.
        for (record, operation) in pairs {
            guard operation.domain == domain.rawValue, operation.entityId == record.recordId,
                  try CloudSecretsCrypto.hash(CloudSecretsCanonical.encode(operation.payload)) == operation.payloadHash else { throw CloudFailure.checksumMismatch }
            let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(operation.payload), maximumBytes: CloudWire.maximumBlobBytes)
            let expected: Data
            if let put = decoded.versioned[operation.opId] {
                expected = try CloudSecretsCanonical.encode(put)
            } else { expected = try CloudSecretsCanonical.encode(record) }
            guard try await content.open(envelope) == expected else { throw CloudFailure.checksumMismatch }
            try await check(record, stage: .importRecords)
        }
        let importState = await content.state(storageClass: .secrets)
        guard importState.available else { throw CloudFailure.secretsLocked }
        let marks = try await self.digest(epoch: importState.epoch)
        if knownEpoch != importState.epoch || knownQueue != queueId { outgoing.removeAll(); await useKnown(epoch: importState.epoch, marks: marks) }
        importingEpoch = importState.epoch
        for (record, operation) in pairs {
            let plain = try decoded.versioned[operation.opId].map { try CloudSecretsCanonical.encode($0) } ?? CloudSecretsCanonical.encode(record)
            importing[marks.id(record.recordId)] = marks.record(plain)
        }
        var settled: Set<String> = []
        var results: [CloudItemResult] = [], count = 0
        for (record, operation) in pairs {
            try await check(record, stage: .importRecords)
            let outcome: CloudApplyStatus
            // Released adapters have no Arrival admission. Their feed must not depend on
            // retained originals, whose keys and availability belong to the new path.
            outcome = try await CloudSecretsArriving.$changedAt.withValue(operation.createdAt) { try await ownerStep(stage: "apply") {
                if self.admissionLifetime != nil, let owner = self.store as? any CloudSecretsOriginalStore {
                    let put = decoded.versioned[operation.opId]
                    return try await CloudArrivalWriteLifetime.$current.withValue(self.admissionLifetime ?? CloudArrivalWriteLifetime.current) {
                        try await owner.mergeOriginal(record, operation: operation, origin: origin,
                            version: put?.version, removalGroup: put?.removalGroup, epoch: importState.epoch)
                    }
                } else if let put = decoded.versioned[operation.opId], let owner = self.store as? any CloudSecretsDeletingStore {
                    return try await CloudArrivalWriteLifetime.$current.withValue(self.admissionLifetime ?? CloudArrivalWriteLifetime.current) {
                        try await owner.mergeVersioned(record, version: put.version, removalGroup: put.removalGroup)
                    }
                } else {
                    return try await CloudArrivalWriteLifetime.$current.withValue(self.admissionLifetime ?? CloudArrivalWriteLifetime.current) {
                        try await self.store.merge(record)
                    }
                }
            } }
            try await ownerStep(stage: "verify") {
                guard outcome != .blocked, try await self.store.verify(record, outcome: outcome) else { throw CloudFailure.checksumMismatch }
            }
            if outcome == .keptBoth {
                // Retain the incoming encrypted value independently of SYNC's
                // replay journal before acknowledging a successful conflict.
                try await retainIncomingConflict(operation)
                try await policy.require(domain.purpose, stage: .capture)
                let captured = try await ownerStep(stage: "read back") { try await self.store.capture(recordIds: [record.recordId]) }
                var localRows: [CloudSecretRecord] = []
                for local in captured where local.recordId == record.recordId {
                    if known[marks.id(local.recordId)] != marks.record(try await encodedRecord(local)) { localRows.append(local) }
                }
                if !localRows.isEmpty {
                    let local = try await snapshot(records: localRows, cut: .init(snapshotId: UUID().uuidString.lowercased(), at: policy.now(), watermarks: [:]))
                    try await policy.require(domain.purpose, stage: .upload)
                    let saved = try await keepConflicts(local.operations)
                    try await markPublished(local, receipt: saved)
                }
            } else if knownEpoch == importingEpoch {
                setKnown(marks.id(record.recordId), importing[marks.id(record.recordId)])
                settled.insert(record.recordId)
            }
            count += 1
            results.append(.init(entityId: record.recordId, status: outcome))
        }
        // Only reached after opening this source's saved-passwords envelope. SYNC admits these domains only
        // through its secrets-pack path; a plain/brain tombstone fails decodeIncoming before any owner runs.
        var closed: [CloudItemResult] = []
        for (removal, _) in decoded.removals {
            settled.remove(removal.recordId)
            guard let owner = store as? any CloudSecretsDeletingStore else { throw CloudFailure.invalidRequest }
            // Decision 4: a removal that cannot be applied here (any failure but "locked" or "not now") is closed with a
            // final "not applied" row, so the next record still applies. Locked: retried when the store opens (decision 9).
            let outcome: CloudApplyStatus
            do {
                outcome = try await owner.mergeRemoval(removal)
                guard outcome != .blocked, try await owner.verifyRemoval(removal, outcome: outcome) else { throw CloudFailure.checksumMismatch }
            } catch let error as CancellationError {
                throw error
            } catch CloudFailure.secretsLocked {
                throw CloudFailure.secretsLocked
            } catch let refusal as CloudRecordRefusal {
                // Not now (a session runs on it, a command failed): SYNC keeps this removal and tries it again.
                throw refusal
            } catch {
                closed.append(.init(entityId: removal.recordId, status: .alreadyPresent, reason: Self.notAppliedWords)); continue
            }
            setKnown(marks.id(removal.recordId), try marks.record(CloudSecretsCanonical.encode(removal)))
            count += 1
            results.append(.init(entityId: removal.recordId, status: outcome))
        }
        // An owner may store an imported value in its own normal form (Claude
        // Code adds a default "type" to an MCP server). Remember what is now on
        // this Mac, so that form is not uploaded back as a "change"; an entry that
        // is gone is forgotten, so it is never treated as already uploaded.
        if !settled.isEmpty, knownEpoch == importingEpoch {
            let readIds = settled
            let rows = try await ownerStep(stage: "read back") { try await self.store.capture(recordIds: readIds) }
            let local = Dictionary(rows.map { ($0.recordId, $0) }, uniquingKeysWith: { first, _ in first })
            for id in settled {
                if let row = local[id] {
                    let mark = marks.record(try await encodedRecord(row))
                    setKnown(marks.id(id), mark)
                }
                else if !(store is any CloudSecretsDeletingStore) { setKnown(marks.id(id), nil) }
            }
        }
        await persistKnown()
        let finalRows = decoded.refused + closed
        results += finalRows
        for reason in finalRows.compactMap(\.reason) { notes[reason, default: 0] += 1 }
        let counts = CloudCounts(domains: 1, records: count, files: 0, bytes: 0, blocked: 0)
        let reasons = Array(Set(finalRows.compactMap(\.reason))).sorted()
        verified[preparation.preparationId] = .init(verified: true, counts: counts, reasons: reasons)
        preparedDigests[preparation.preparationId] = nil
        return .init(preparationId: preparation.preparationId, inventoryRow: store.inventoryRow, results: results, counts: counts)
    }
    public func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification {
        guard let result = verified[receipt.preparationId], result.counts == receipt.counts else { throw CloudFailure.invalidRequest }
        return result
    }
}

/// The running totals of one paged first copy (review P2-M3): record ids only, never the records.
struct CloudSecretsPagePass: Sendable {
    var ids: Set<String> = []
    var items = 0
    var bytes: Int64 = 0
    var emitted = false
}
/// Pulls a paged store's first copy one page per request of the sync core. A store that hands one list gives its
/// single snapshot, as before. When the sync core stops early, the look is ended when this reader goes away.
private actor CloudSecretsPageReader {
    let adapter: CloudSecretsLogicalAdapter
    let cut: CloudSnapshotCut
    let paged: (any CloudSecretsPagedStore)?
    private var look: UUID?
    private var pass = CloudSecretsPagePass()
    private var done = false
    init(adapter: CloudSecretsLogicalAdapter, cut: CloudSnapshotCut, paged: (any CloudSecretsPagedStore)?) {
        self.adapter = adapter; self.cut = cut; self.paged = paged
    }
    func next() async throws -> CloudDomainSnapshot? {
        guard !done else { return nil }
        guard let paged else { done = true; return try await adapter.snapshot(cut: cut) }
        do {
            let current: UUID
            if let look { current = look } else { current = try await adapter.beginSnapshotPages(paged); look = current }
            let (page, running) = try await adapter.nextSnapshotPage(paged, look: current, cut: cut, pass: pass)
            pass = running
            if page == nil { done = true; look = nil; await paged.endPages(current) }
            return page
        } catch {
            done = true
            if let look { self.look = nil; await paged.endPages(look) }
            throw error
        }
    }
    deinit {
        guard let look, let paged else { return }
        Task { await paged.endPages(look) }
    }
}

public actor CloudSecretsService: CloudSecretsPort {
    private let recovery: CloudRecoveryCoordinator
    private let policy: CloudSecretsPolicy
    private let content: any CloudContentPort
    private let outbox: any CloudOutboxPort
    private var adapters: [String: CloudSecretsLogicalAdapter]
    private let prepareSynchronization: @Sendable () async throws -> Void
    private let restoreLocalStores: @Sendable () async throws -> Void
    private var accountRootReady: (@Sendable () async throws -> Void)?
    public func onAccountRootReady(_ prepare: @escaping @Sendable () async throws -> Void) {
        guard !admissionClosed else { return }
        accountRootReady = prepare
    }
    public init(recovery: CloudRecoveryCoordinator, policy: CloudSecretsPolicy, content: any CloudContentPort,
                outbox: any CloudOutboxPort, adapters: [CloudSecretsLogicalAdapter],
                prepareSynchronization: @escaping @Sendable () async throws -> Void,
                restoreLocalStores: @escaping @Sendable () async throws -> Void) throws {
        guard Set(adapters.map(\.sourceId)).count == adapters.count else { throw CloudFailure.idReused }
        self.recovery = recovery; self.policy = policy; self.content = content; self.outbox = outbox
        self.adapters = Dictionary(uniqueKeysWithValues: adapters.map { ($0.sourceId, $0) })
        self.prepareSynchronization = prepareSynchronization; self.restoreLocalStores = restoreLocalStores
    }
    private var admissionClosed = false
    public func admit(_ adapter: CloudSecretsLogicalAdapter) throws {
        guard !admissionClosed else { throw CloudFailure.unavailable }
        if let existing = adapters[adapter.sourceId] {
            guard existing === adapter else { throw CloudFailure.idReused }
            return
        }
        guard !adapters.values.contains(where: { $0.domain == adapter.domain }) else { throw CloudFailure.idReused }
        adapters[adapter.sourceId] = adapter
    }
    public func closeAdmission() { admissionClosed = true; accountRootReady = nil }
    public func seal() async {
        await recovery.dismissPresentation()
        for adapter in adapters.values { await adapter.seal() }
    }
    public func status() async throws -> CloudSecretsStatus {
        let status = try await recovery.status()
        await noteCloudEpoch(status.epoch)
        return status
    }
    /// The cloud's current epoch (from status, or A's vault notice). While it is
    /// newer than this Mac's key, nothing is sealed (round-6 review R6-2).
    public func noteCloudEpoch(_ epoch: Int) async {
        await (content as? CloudSecretsContent)?.noteCloudEpoch(epoch)
    }
    public func beginSetup() async throws { try await recovery.setup(); try await synchronizeUnlocked() }
    /// Owner's decision (14 Nov): on by default. The first device makes the key with no sheet and no words.
    public func setupSilently() async throws { try await recovery.setupSilently(); try await synchronizeUnlocked() }
    /// Automatic hand-over: answers one request when every check holds (see the coordinator); nil when skipped.
    public func answerAutomatically(id: String) async throws -> String? { try await recovery.answerAutomatically(id: id) }
    public func takeLeftUnsigned() async -> Bool { await recovery.takeLeftUnsigned() }
    /// Review blocker 1: open this Mac's own copy after an interrupted set-up, then synchronise.
    public func reopenOwnCopy() async throws -> Bool {
        guard try await recovery.reopenOwnCopy() else { return false }
        try await synchronizeUnlocked()
        return true
    }
    /// The answer already waiting for a Mac with no key (its notice was missed), then synchronise.
    public func takeWaitingAnswer() async throws -> Bool {
        guard try await recovery.takeWaitingAnswer() else { return false }
        try await synchronizeUnlocked()
        return true
    }
    public func waitsForClick() async -> Bool { await recovery.waitsForClick() }
    public func nobodyCanOpen() async -> Bool { await recovery.nobodyCanOpen() }
    public func recoveryWordsExist() async -> Bool? { await recovery.recoveryWordsExist() }
    /// "Start again" (review point 5): a fresh Cloud copy from this Mac; nothing local is deleted.
    public func startAgain() async throws { try await recovery.resetSilently(); try await synchronizeUnlocked() }
    public func waitingRequest() async -> CloudApproval? { await recovery.waitingRequest() }
    /// A lost Mac signed out from another device (design B2/B3): take the new key's copy, or make the due key change.
    /// Either way the saved passwords are then sealed again under the new key by the existing per-generation
    /// "already sent" marks (every record counts as unsent at a new generation), and nothing local is deleted.
    @discardableResult
    public func keyChange() async throws -> CloudRecoveryCoordinator.KeyChange {
        let done = try await recovery.keyChange()
        if done != .nothing { try await synchronizeUnlocked() }
        return done
    }
    /// This Mac holds a key of an older generation than the Cloud's.
    public func keyBehind() async -> Bool { await recovery.keyBehind() }
    /// The passkey spare key (PASSWORDS-2 slice 2).
    public func offerSpareOnce(passkey: (any CloudSecretsPasskeyPort)?) async -> Bool { await recovery.offerSpareOnce(passkey: passkey) }
    /// "Make a passkey spare key" (his press on the Cloud page).
    public func makeSpare(passkey: any CloudSecretsPasskeyPort) async -> CloudRecoveryCoordinator.SpareOutcome { await recovery.makeSpare(passkey: passkey) }
    /// The service says this generation has no spare (and this Mac holds the confirmed key).
    public func spareMissing() async -> Bool { await recovery.spareMissing() }
    /// Who sealed this Mac's copy, and the devices this Mac knows hold the key (names only).
    public func copyFrom() async -> String? { await recovery.copyFrom() }
    public func holdersKnownHere() async -> [String] { await recovery.holdersKnownHere() }
    public func spareCanOpen(passkey: (any CloudSecretsPasskeyPort)?) async -> Bool {
        guard let passkey, await passkey.available() else { return false }
        return await recovery.spareOnFile() == true
    }
    /// Who made this generation's spare and when, from the service's own record (`name` nil = this Mac).
    public func spareMade() async -> (name: String?, at: Int64)? { await recovery.spareMade() }
    /// PASSWORDS-5 point 1: this Mac's open passkey sheet is withdrawn when a fresh status shows a spare of its generation.
    @discardableResult
    public func withdrawSpareSheetIfMade() async -> Bool { await recovery.withdrawSpareSheetIfMade() }
    /// PASSWORDS-5 point 4: a second passkey was made here after this generation's spare existed (said on the page).
    public func spareOrphaned() async -> Bool { await recovery.spareOrphaned() }
    /// Point 4 repair: "Make my spare key again" (his press on the Cloud page).
    public func repairSpare(passkey: any CloudSecretsPasskeyPort) async -> CloudRecoveryCoordinator.SpareRepair { await recovery.repairSpare(passkey: passkey) }
    /// Who last replaced this generation's spare and when (`name` nil = this Mac).
    public func spareReplaced() async -> (name: String?, at: Int64)? { await recovery.spareReplaced() }
    public func openWithSpare(passkey: any CloudSecretsPasskeyPort) async throws {
        try await recovery.openWithSpare(passkey: passkey); try await synchronizeUnlocked()
    }
    /// The owner's stricter setting (see the coordinator). Only the Cloud page's switch changes it.
    public func askOnNewDevice() async -> Bool { await recovery.askOnNewDevice() }
    public func askHint() async -> Bool { await recovery.askHint() }
    public func askState() async -> CloudSecretsAskState { await recovery.askState() }
    /// The requests the page lists for his click (computers only, never a wrongly signed one).
    public func approvalsForPerson() async -> [CloudApproval] { await recovery.approvalsForPerson() }
    @discardableResult
    public func bindArrivalPolicy(_ action: CloudRecoveryArrivalPolicy?) async { await recovery.bindArrivalPolicy(action) }
    public func setAskOnNewDevice(_ value: Bool) async throws -> Bool { try await recovery.setAskOnNewDevice(value) }
    /// 15 Nov: "Keep saved passwords and secret files off my phones" (see the coordinator). Only the Cloud page's switch changes it.
    public func phonesOff() async -> Bool { await recovery.phonesOff() }
    @discardableResult
    public func setPhonesOff(_ value: Bool) async throws -> Bool { try await recovery.setPhonesOff(value) }
    public func requestApproval() async throws -> CloudApproval { try await recovery.requestApproval() }
    public func requestNeedsSignatureRetry() async -> Bool { await recovery.requestNeedsSignatureRetry() }
    public func openApproval(id: String) async throws { try await recovery.approve(id: id) }
    public func beginRecovery() async throws { try await recovery.recover(); try await synchronizeUnlocked() }
    public func beginReset() async throws { try await recovery.reset(); await seal(); try await synchronizeUnlocked() }
    /// Unlock and synchronise only when a key was actually installed. A quiet
    /// "still waiting" (leftover envelope) never reaches the local-store switch
    /// or secret-domain registration (round-4 review N1).
    public func receiveApproval() async throws {
        guard try await recovery.receiveApproval() else { return }
        try await synchronizeUnlocked()
    }
    /// Finish a Mac that saved its key but never got the cloud's confirmation.
    @discardableResult
    public func finishPendingAcknowledgement() async throws -> Bool {
        guard try await recovery.confirmPendingAcknowledgement() else { return false }
        try await synchronizeUnlocked()
        return true
    }
    public func protection() async -> CloudSecretsProtection { await recovery.protection() }
    /// Account escrow has already acknowledged and saved the existing root. Resume the
    /// same local-store recovery, registration, catch-up and flush used by device handover.
    public func resumeAfterAccountUnlock() async throws {
        guard await recovery.protection() == .protected else { throw CloudFailure.secretsLocked }
        try await synchronizeUnlocked()
    }
    private func synchronizeUnlocked() async throws {
        // Escrow an acknowledged first root before any protected content is uploaded.
        // The unavailable-service path retains the existing handover behavior.
        try? await accountRootReady?()
        try await restoreLocalStores()
        // A registers/routes the secret domains after root readiness, not before.
        try await prepareSynchronization()
        // Preserve each current local source in the durable outbox before merging
        // remote secrets. A blocked source never becomes an empty successful save.
        for adapter in adapters.values.sorted(by: { $0.sourceId < $1.sourceId }) {
            if adapter.domain == .aiSubscription {
                do { try await policy.require(.aiSubscription, stage: .capture) }
                catch CloudFailure.gateClosed { continue }
            }
            // A source that waits for something outside it is skipped, not a failure: its arriving records are
            // refused and kept (CloudRecordRefusal), so no remote value replaces what it has not preserved.
            do { _ = try await captureChanged(sourceId: adapter.sourceId) }
            catch let waiting where waiting is any CloudSecretsSourceWaiting { continue }
        }
        _ = try await outbox.pull()
        _ = try await outbox.flush()
        for adapter in adapters.values { await settle(adapter) }
    }
    public func exportLogical(source: String) async throws -> [CloudSecretRecord] {
        guard let adapter = adapters[source] else { throw CloudFailure.invalidRequest }
        return try await adapter.exportRecords()
    }
    public func importLogical(_ records: [CloudSecretRecord], conflictPolicy: CloudConflictPolicy) async throws -> CloudVerification {
        // Internal caller only. Journal encrypted operations before any local writer.
        // The tool contribution never exposes this method or accepts logical bytes.
        var work: [(CloudSecretsLogicalAdapter, CloudPreparedImport)] = []
        for (source, rows) in Dictionary(grouping: records, by: \.sourceId).sorted(by: { $0.key < $1.key }) {
            guard let adapter = adapters[source] else { throw CloudFailure.invalidRequest }
            let snapshot = try await adapter.snapshot(records: rows, cut: .init(snapshotId: UUID().uuidString.lowercased(), at: policy.now(), watermarks: [:]))
            let preparation = try await adapter.validateIncoming(snapshot.operations, files: [])
            work.append((adapter, preparation))
        }
        for (adapter, preparation) in work {
            try await policy.require(adapter.domain.purpose, stage: .upload)
            _ = try await outbox.enqueue(preparation.operations, files: [])
        }
        var count = 0
        for (adapter, preparation) in work {
            let receipt = try await adapter.applyPrepared(preparation, origin: .init(deviceId: preparation.operations.first?.originDevice ?? "", sequence: .zero))
            guard try await adapter.verify(receipt).verified else { throw CloudFailure.checksumMismatch }
            count += receipt.counts.records
        }
        return .init(verified: true, counts: .init(domains: work.count, records: count, files: 0, bytes: 0, blocked: 0), reasons: [])
    }
    public func classify(relativePath: String, sourceId: String) async throws -> CloudSecretClassification {
        CloudSecretsPolicy.classify(relativePath: relativePath, sourceId: sourceId)
    }
    public func protectProjectSettings(projectId: String, rootId: String, bytes: Data) async throws -> CloudSecretRecord {
        try await policy.require(.secret, stage: .upload)
        _ = try CloudSecretsCrypto.uuidBytes(projectId); _ = try CloudSecretsCrypto.uuidBytes(rootId)
        let state = await content.state(storageClass: .secrets)
        guard state.available else { throw CloudFailure.secretsLocked }
        let envelope = try await content.seal(bytes, blobId: UUID().uuidString.lowercased(), storageClass: .secrets,
                                             purpose: .secret, epoch: state.epoch, codec: .identity)
        return .init(sourceId: "project/" + projectId, recordId: rootId, domain: CloudSecretsDomain.project.rawValue,
                     payload: .init(try NativeRPCValue.parseJSON(JSONEncoder().encode(envelope))))
    }
    /// Plain-words gaps per source (too large to save in Cloud). Shown with
    /// coverage and in the status tool.
    public func gaps() async -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (id, adapter) in adapters { let words = await adapter.gaps(); if !words.isEmpty { result[id] = words } }
        return result
    }
    /// Plain reasons, with counts, for incoming items closed on this Mac without being applied (records of an
    /// older archive, a removal listed instead of applied). Passed to the page and the status tool like the
    /// gaps (round-8 S-5), so the person is told once; `dismissNotices()` when they have seen them.
    public func notices() async -> [String: Int] {
        var result: [String: Int] = [:]
        for adapter in adapters.values {
            for (reason, count) in await adapter.notices() { result[reason, default: 0] += count }
        }
        return result
    }
    public func dismissNotices() async {
        for adapter in adapters.values { await adapter.clearNotices() }
    }
    /// The sign-out guard's facts (R5); see `CloudRecoveryCoordinator.signOutState()`.
    public func signOutState() async -> CloudSecretsSignOutState { await recovery.signOutState() }
    /// Write "already uploaded" only for records the cloud has read back.
    private func settle(_ adapter: CloudSecretsLogicalAdapter) async {
        let pending = await adapter.pendingOperationIds()
        guard !pending.isEmpty else { return }
        let confirmed: Set<String>
        do { confirmed = try await outbox.cloudReceived(operationIds: pending) }
        catch { return }   // none is counted as uploaded; the next look asks again
        if !confirmed.isEmpty { await adapter.confirmed(operationIds: confirmed) }
    }
    /// Store change callbacks feed this one outbox; never a second sender or scheduler.
    public func captureChanged(sourceId: String) async throws -> CloudLocalReceipt {
        let receipt = try await captureChangedOnce(sourceId: sourceId)
        if let adapter = adapters[sourceId] { await leaveOutOnce(adapter) }
        return receipt
    }
    /// n4 [c7edc9768a7f]: a look nobody asked for (the 10-minute look, a reconnect). The same outcome as `captureChanged`,
    /// but a source that says nothing moved since its last whole capture is not read again. What waits for the Cloud's
    /// receipt is still settled. False: nothing was read.
    @discardableResult
    public func captureIfMoved(sourceId: String) async throws -> Bool {
        guard let adapter = adapters[sourceId] else { throw CloudFailure.invalidRequest }
        await adapter.useOutbox(queue: try? await outbox.outboxIdentity())
        let mark = await adapter.changeMark()
        if let mark, await adapter.holds(mark, now: policy.now()) {
            await settle(adapter)
            await leaveOutOnce(adapter)
            return false
        }
        await adapter.wasCaptured(nil, now: policy.now())
        _ = try await captureChanged(sourceId: sourceId)
        await adapter.wasCaptured(mark, now: policy.now())
        return true
    }
    /// fix12c (24 Dec): the start-time leave-out runs here, after a source's production capture (its keys are in), once
    /// per start and source; one line for every outcome. Before, it hung on the dormant arrival-owner activation.
    private var leftOutSources: Set<String> = []
    private var leaveOutSaid: [String: String] = [:]
    private func leaveOutOnce(_ adapter: CloudSecretsLogicalAdapter) async {
        let source = adapter.sourceId
        guard !leftOutSources.contains(source) else { return }
        let label = source == "key-files" ? "key files" : source
        func say(_ line: String) {
            guard leaveOutSaid[source] != line else { return }
            leaveOutSaid[source] = line
            CloudSyncDiagnostics.shared.info(label + ": " + line)
        }
        do {
            guard let files = try await adapter.queueLeaveOut() else {
                leftOutSources.insert(source)
                if source == "key-files" { say("the send queue was not looked at for code-checkout files (this store has none of that kind)") }
                return
            }
            guard !files.isEmpty else {
                leftOutSources.insert(source)
                say("no queued file of a code checkout counted only by a folder name")
                return
            }
            let left = try await outbox.leaveOutQueued(domain: adapter.domain.rawValue, where: CloudSyncEngine.filesAndTheirParts(files))
            leftOutSources.insert(source)
            say("\(left) queued records of \(files.count) files in a code checkout are not sent (they counted only by a folder name); nothing was deleted")
        } catch {
            say("taking code-checkout files out of the send queue did not finish (" + CloudSyncDiagnostics.kind(error) + "); it is tried again at the next look")
        }
    }
    private func captureChangedOnce(sourceId: String) async throws -> CloudLocalReceipt {
        guard let adapter = adapters[sourceId] else { throw CloudFailure.invalidRequest }
        let queue = try? await outbox.outboxIdentity()
        await adapter.useOutbox(queue: queue)
        await settle(adapter)
        let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: policy.now(), watermarks: [:])
        let sink = outbox
        if let receipt = try await Self.queueChangedPages(adapter, cut: cut, policy: policy, enqueue: { try await sink.enqueue($0, files: []) }) {
            return receipt
        }
        let snapshot = try await adapter.changedSnapshot(cut: cut)
        try await policy.require(adapter.domain.purpose, stage: .upload)
        guard !snapshot.operations.isEmpty else { return .init(operationIds: [], queued: 0, bytes: 0, savedAt: policy.now()) }
        let receipt = try await outbox.enqueue(snapshot.operations, files: [])
        try await adapter.markPublished(snapshot, receipt: receipt)
        await adapter.publishChanged(snapshot)
        return receipt
    }
    /// Review P2-M3: a paged store's look is queued page by page (each page queued and marked before the next is
    /// read), so nothing larger than one page is held. Nil for a store that hands one list.
    static func queueChangedPages(_ adapter: CloudSecretsLogicalAdapter, cut: CloudSnapshotCut, policy: CloudSecretsPolicy,
                                  enqueue: @escaping @Sendable ([CloudOperation]) async throws -> CloudLocalReceipt) async throws -> CloudLocalReceipt? {
        guard let receipts = try await adapter.sendChangedPages(cut: cut, send: { snapshot in
            try await policy.require(adapter.domain.purpose, stage: .upload)
            let receipt = try await enqueue(snapshot.operations)
            try await adapter.markPublished(snapshot, receipt: receipt)
            await adapter.publishChanged(snapshot)
            return receipt
        }) else { return nil }
        try await policy.require(adapter.domain.purpose, stage: .upload)
        return .init(operationIds: receipts.flatMap(\.operationIds), queued: receipts.reduce(0) { $0 + $1.queued },
                     bytes: receipts.reduce(Int64(0)) { $0 + $1.bytes }, savedAt: receipts.last?.savedAt ?? policy.now())
    }
}
