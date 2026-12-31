import Foundation
import Darwin
import TerminalDeckNativeCore

/// One place boot files live on THIS Mac: the folder the person chose for a project, or the settings folder
/// ("home") of one AI account the app manages. Given by the wiring from the app's own project and account lists;
/// lane F finds no folder by itself.
public struct BackendCloudBootFilesPlace: Sendable, Equatable {
    public let kind: CloudBootFilesPlaceKind
    /// What travels: the project id, or the account home's identity. The same on every Mac. Never a path or a
    /// folder name.
    public let identity: String
    /// This Mac's folder. It never travels.
    public let root: URL
    /// For a project: true only when the person CHOSE `root` as this project's boot-file folder on this Mac (lane A2's
    /// project-to-folder mapping). Never "the project's first folder": the project list sorts its folders, so adding
    /// one could silently move where boot files land (security review S2). A project place without it is not used:
    /// its files wait, with the reason `no-chosen-folder`. Ignored for an AI account home.
    public let chosen: Bool
    public let projectID: String?
    public let rootID: String?
    public let optional: Bool
    public init(kind: CloudBootFilesPlaceKind, identity: String, root: URL, chosen: Bool = false, projectID: String? = nil, rootID: String? = nil, optional: Bool = false) {
        self.kind = kind; self.identity = identity; self.root = root; self.chosen = chosen
        self.projectID = projectID; self.rootID = rootID; self.optional = optional
    }
    public var sourceId: String { BackendCloudBootFiles.sourceId(kind: kind, identity: identity) }
}

/// Lean first version, item 8 (inventory row I09): boot files as records of lane A's file engine.
///
/// Lane A's engine is used for what it is good at: versions, the journal, the parts on the wire, checking and
/// keeping arrived bytes. It is NEVER given a folder the person owns. It reads and writes one private folder, this
/// Mac's copy of the Cloud's boot files (`copy/<place>/<path>` inside the signed-in identity's Cloud folder).
/// Everything between that copy and a real folder goes through `BackendCloudBootFilesDisk` and
/// `CloudBootFilesRules`, in both directions, one file at a time:
///
///     folder  --(read without following links; allow-list; text; size)-->  copy  --engine-->  Cloud
///     Cloud  --engine (refusals first)-->  copy  --(the decision below)-->  folder
///
/// The decision for one path uses three fingerprints (`CloudBootFilesRules.step`): the file in the folder, the
/// copy, and the bytes both last agreed on. Construction opens nothing; with Cloud off nothing here ever runs.
public actor BackendCloudBootFiles {
    public nonisolated let inventoryRows: [String]
    let deviceId: String
    let stateRoot: URL
    let now: @Sendable () -> Int64
    var places: [String: BackendCloudBootFilesPlace] = [:]
    var order: [String] = []
    var pump: BackendCloudBrainFilesPump?
    var outbox: (any CloudOutboxPort)?
    var subjectHash: String?
    private var built: BackendCloudBrainFiles?
    private var opened: BackendCloudBrainFilesDatabase?
    /// 15 Dec (SYNC-CPU.md): what earlier looks found out about each file (in boot.db); see `BackendCloudBootFilesLooks`.
    private var looksMade: BackendCloudBootFilesLooks?
    private var keeperMade: BackendCloudVersionKeeper?
    /// 13 Dec: this owner already set a damaged state folder aside once (`openStartingFreshIfDamaged`).
    private var startedFresh = false
    /// Where older versions are kept 30 days (the one rule). Beside this identity's other Cloud folders by default.
    let versionsRoot: URL
    public nonisolated let arrivalLocks: BackendArrivalB1FileAuthority.Locks
    public nonisolated let arrivalExclusion = BackendArrivalB1FileAuthority.Exclusion()
    private var arrivalFileAccess: BackendArrivalB1FileAuthority.OwnerAccess?
    private var arrivalWriter = BackendCloudOrdinaryFileBinding()
    private var arrivalJob: BackendCloudOrdinaryFileBinding?
    private var arrivalJobPlaces: [String: BackendCloudBootFilesPlace]?
    public func arrivalBindFiles(_ access: BackendArrivalB1FileAuthority.OwnerAccess) throws {
        try installArrivalWriter(.init(access: access))
    }
    /// The G02 supplier hands over its real current registry/session/root bindings.
    /// The compatible access-only overload remains available to old compositions.
    public func arrivalBindFiles(_ access: BackendArrivalB1FileAuthority.OwnerAccess,
        files: BackendArrivalB1FileAuthority, sources: [String: BackendArrivalB1FileAuthority.Binding]) throws {
        let expected = places.values.map(\.root), registered = sources.values.flatMap(\.roots)
        guard !expected.isEmpty, Set(expected.map { $0.standardizedFileURL }) == Set(registered.map { $0.standardizedFileURL }) else {
            throw ArrivalReceiveFailure.unsafePath
        }
        let next = BackendCloudOrdinaryFileBinding(access: access, files: files, sources: sources)
        try next.register(exclusion: arrivalExclusion)
        try installArrivalWriter(next)
    }
    private func installArrivalWriter(_ next: BackendCloudOrdinaryFileBinding) throws {
        try next.withCommit {}
        arrivalWriter.fence.invalidate()
        arrivalWriter = next; arrivalFileAccess = next.access
    }
    public func arrivalUnbindFiles(_ id: UUID) {
        guard arrivalFileAccess?.id == id else { return }
        arrivalWriter.fence.invalidate()
        arrivalWriter = .init(); arrivalFileAccess = nil
    }
    private var arrivalObservers: [UUID: @Sendable () -> Void] = [:]
    public func arrivalObserve(_ changed: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID(); arrivalObservers[id] = changed; return id
    }
    public func arrivalUnobserve(_ id: UUID) { arrivalObservers[id] = nil }
    private func arrivalChanged() { for changed in arrivalObservers.values { changed() } }

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    /// Paths seen absent once. A removal is recorded only when the file is still absent at the next look, so an
    /// editor that deletes and rewrites a file is not read as a removal.
    private var missing: [String: Int64] = [:]
    /// s31: the daily giving back of disk space (`BackendCloudDiskGiveBack.swift`).
    var diskBackTask: Task<Void, Never>?
    /// 25 Dec: which places a look visits (`BackendCloudBootFilesWatch.swift`). nil: all of them.
    var watch: BackendCloudBootFilesWatch?
    var looked: [String: Looked] = [:]
    var frontLookAt: Int64?
    /// What the last walk of each place counted (`keptCount`), and for tests how often `coverage` had to walk one.
    var counted: [String: Counted] = [:]
    /// The placed files as last counted for the progress line (`releasedPlacementMeasurement`).
    var placedAnswer: PlacedAnswer?
    var placedCounts: [String: PlacedCount] = [:]
    var placedReads: [String: PlacedRead] = [:]
    /// Tests: how many folders the counts of the placed files looked at.
    private(set) var placedFoldersCounted = 0
    func forgetFoldersCounted() { placedFoldersCounted = 0 }
    func countedFolder() { placedFoldersCounted += 1 }
    private(set) var coverageWalks = 0
    /// Tests: how many places were looked at since the start.
    private(set) var placesLooked = 0
    private var witness = CloudDeleteWitnessSlot.shared
    var deleteRuleOpen: @Sendable () async -> Bool = { false }
    var macName: @Sendable (String) async -> String? = { _ in nil }
    /// Review 15 Nov (MUST 4): has a device announced the delete rule? Until set, every device has (the safe reading).
    var deleteRuleAnnounced: @Sendable (String) async -> Bool = { _ in true }
    /// One `CloudDeleteState` per owner (its tables are made once, not at every file of every look).
    var deleteStateMade: CloudDeleteState?
    /// Tests only: a named point of a removal where a crash is simulated by throwing.
    var crashPointForTests: (@Sendable (String) throws -> Void)?
    func setCrashPointForTests(_ hook: (@Sendable (String) throws -> Void)?) { crashPointForTests = hook }
    public func setDeleteRuleGate(_ gate: @escaping @Sendable () async -> Bool) { deleteRuleOpen = gate }
    public func setDeleteRuleAnnounced(_ read: @escaping @Sendable (String) async -> Bool) { deleteRuleAnnounced = read }
    /// 14 Dec (SYNC-UPLOADER.md, B): the sync core's answer for an arriving pack (`CloudSyncEngine.backlogWaits`): nil =
    /// an ordinary arrival; true = it waited for its kind and a later one of this kind still waits; false = the last one.
    /// Asked with nil at a look: whether anything of that backlog still waits. Unset (tests, other queues): nil.
    var backlogWaits: (@Sendable (CloudSequence?) async -> Bool?)?
    public func setBacklogWaits(_ read: @escaping @Sendable (CloudSequence?) async -> Bool?) { backlogWaits = read }
    /// One log line per launch each: versions held from the backlog (B), and left-out records that arrived (M1).
    var backlogSaid = false, leftOutSaid = false
    /// Inside a pack's own apply (`applyPrepared`): its receipt is verified against this Mac's copy right after, so nothing here
    /// may write that copy for a decision of its own; the next look makes it.
    var inArrival = false
    /// Held backlog versions whose decision failed, each named in the log once per launch (it is tried at every look).
    var backlogFailed: Set<String> = []
    public func setMacName(_ read: @escaping @Sendable (String) async -> String?) { macName = read }
    func setDeleteWitness(_ slot: CloudDeleteWitnessSlot) { witness = slot }
    /// Places given to `setPlaces` and not used, with why (`no-chosen-folder`, `home-folder`). Their files wait.
    var refusedPlaces: [String: String] = [:]

    public static let waitingForFolder = "Waiting for a folder on this Mac."
    /// Owner, 13 Nov: with "Automatically, with my account" a file that can run a command or grant tools is applied
    /// without the Accept step, and listed under "Changed from your other devices" with "Put the earlier version
    /// back" like every other file applied by itself. In "Ask me for each new device" it waits for Accept as before.
    /// Off unless the composition turns it on; no tool reaches it.
    private(set) var autoAccept = false
    public func setAutoAccept(_ on: Bool) { if on != autoAccept { looked = [:] }; autoAccept = on }
    /// Runs before each project place is looked at (`BackendAISetupKeeper.align(project:)` in the app).
    private(set) var setupKeeper: (@Sendable (URL) -> Void)?
    public func setSetupKeeper(_ keeper: (@Sendable (URL) -> Void)?) { setupKeeper = keeper }
    /// The daily sweep deletes only on the service clock: a Mac clock that jumps forward must not delete what is kept.
    /// Without a sync core there is no service clock; tests turn this on to sweep on their own clock.
    private(set) var sweepOnLocalClock = false
    func setSweepOnLocalClock(_ on: Bool) { sweepOnLocalClock = on }
    /// Proof 2 (13 Nov): told (outside this adapter's job, never awaited by it) after a pack from another device was
    /// applied here, so the Cloud page's list and the places are looked at again without a page visit.
    var arrivalNotice: (@Sendable () async -> Void)?
    public func setArrivalNotice(_ notice: (@Sendable () async -> Void)?) { arrivalNotice = notice }

    /// `now`: the sync core's service clock (`outbox.serviceTime()`), falling back to this Mac's clock.
    public init(deviceId: String, stateRoot: URL, versionsRoot: URL? = nil,
                now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                arrivalLocks: BackendArrivalB1FileAuthority.Locks = .init()) throws {
        guard UUID(uuidString: deviceId) != nil, stateRoot.isFileURL else { throw CloudFailure.invalidRequest }
        inventoryRows = [CloudBootFilesFormat.inventoryRow]
        self.deviceId = deviceId.lowercased(); self.stateRoot = stateRoot; self.now = now; self.arrivalLocks = arrivalLocks
        self.versionsRoot = versionsRoot ?? BackendCloudVersionKeeper.root(besideStateRoot: stateRoot)
    }

    /// The 30-day keeper of older versions (the one rule, first slice: instruction files).
    func keeper() -> BackendCloudVersionKeeper {
        if let keeperMade { return keeperMade }
        let made = BackendCloudVersionKeeper(root: versionsRoot)
        keeperMade = made
        return made
    }

    var fileKindsGate: @Sendable () async -> Bool = { true }
    public func setFileKindsGate(_ gate: @escaping @Sendable () async -> Bool) { fileKindsGate = gate }
    var settingsManaged = false
    /// Production gives settings to the existing sealed graph; old I09 records remain readable but cannot race its writer.
    public func setSettingsManaged(_ managed: Bool) { settingsManaged = managed }
    private var projectResolver: (@Sendable (String, String) async throws -> BackendCloudBootFilesPlace?)?
    public func setProjectResolver(_ resolve: @escaping @Sendable (String, String) async throws -> BackendCloudBootFilesPlace?) {
        projectResolver = resolve
    }
    private var homeResolver: (@Sendable (CloudBootFilesPlaceKind, String) async throws -> BackendCloudBootFilesPlace?)?
    public func setHomeResolver(_ resolve: @escaping @Sendable (CloudBootFilesPlaceKind, String) async throws -> BackendCloudBootFilesPlace?) {
        homeResolver = resolve
    }
    /// A provider home first seen in Cloud is admitted by the local profile owner before I09's normal apply.
    func resolveHomes(_ operations: [CloudOperation]) async throws {
        guard homeResolver != nil || projectResolver != nil else { return }
        var next = Array(places.values), seen = Set<String>(), changed = false
        for operation in operations where !CloudFileDeleteRecords.isAbout(operation) {
            let item = try Self.describe(operation)
            // 31 Dec (row 29): said as what it is, a record that is wrong, and never a bare "invalidRequest".
            do { _ = try await core().check(operation) }
            catch let failure as CloudFailure {
                guard let refusal = Self.refusal(failure) else { throw failure }
                throw CloudRecordRefusal(operationIds: [operation.opId], reason: refusal.reason)
            }
            guard seen.insert(item.sourceId).inserted else { continue }
            if let current = places[item.sourceId], rootAvailable(current) { continue }
            let resolved: BackendCloudBootFilesPlace?
            if item.kind == .project {
                guard let projectResolver, let project = item.operation.projectId, let root = item.operation.rootId,
                    UUID(uuidString: root) != nil, BackendCloudBrainFilesNames.untoken(item.token) == root else { continue }
                resolved = try await projectResolver(project, root)
            } else {
                guard let homeResolver, let identity = BackendCloudBrainFilesNames.untoken(item.token) else { continue }
                resolved = try await homeResolver(item.kind, identity)
            }
            guard let place = resolved, place.sourceId == item.sourceId else { continue }
            if let index = next.firstIndex(where: { $0.sourceId == place.sourceId }) {
                if next[index] != place { next[index] = place; changed = true }
            } else { next.append(place); changed = true }
        }
        guard changed else { return }
        do { try await setPlaces(next) }
        catch let failure as CloudFailure where Self.refusal(failure) != nil {
            // 31 Dec (row 29): the new place is known now; the look over ALL places that follows it met a fault of some
            // other file on this Mac. That is no fault of the record that arrives: before, it was refused for it, with
            // the bare word "invalidRequest", and waited for the next start.
            CloudSyncDiagnostics.shared.info("AI instruction files: the look after a new folder did not finish (" + CloudSyncDiagnostics.kind(failure) + "); what arrives goes on")
        }
    }

    // MARK: Identity of a place (what the key is made of)

    /// `project/<project id>` or `home/<provider>/<home identity>`, each id as lane A's reversible token.
    /// A record's key is `file/<this>/<path relative to the place>`: never an absolute path, never a folder name.
    public static func sourceId(kind: CloudBootFilesPlaceKind, identity: String) -> String {
        let token = BackendCloudBrainFilesNames.token(identity)
        return kind == .project ? "project/" + token : "home/" + kind.rawValue + "/" + token
    }
    static func parse(sourceId: String) -> (kind: CloudBootFilesPlaceKind, token: String)? {
        let fields = sourceId.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        func token(_ text: String) -> Bool {
            !text.isEmpty && text.utf8.count <= 80 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || $0 == 104 }
        }
        if fields.count == 2, fields[0] == "project", token(fields[1]) { return (kind: CloudBootFilesPlaceKind.project, token: fields[1]) }
        if fields.count == 3, fields[0] == "home", let kind = CloudBootFilesPlaceKind(rawValue: fields[1]), kind != .project, token(fields[2]) {
            return (kind: kind, token: fields[2])
        }
        return nil
    }
    static func coverageId(_ sourceId: String) -> String { "files/" + CloudBootFilesFormat.inventoryRow + "/" + sourceId }

    // MARK: One job at a time

    func enter() async {
        if busy {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in waiters.append(continuation) }
        } else { busy = true }
        arrivalJob = arrivalWriter
        arrivalJobPlaces = places
        await arrivalExclusion.enterOrdinary()
    }
    func leave() {
        arrivalJob = nil; arrivalJobPlaces = nil
        arrivalExclusion.left()
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    /// Compound edits share the same owner job as normal refresh/apply/storeWrite paths.
    public func withArrivalFileEdit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await enter(); defer { leave() }
        return try await operation()
    }

    public func withArrivalFileEdit<T: Sendable>(_ operation: @Sendable (isolated BackendCloudBootFiles) async throws -> T) async throws -> T {
        await enter(); defer { leave() }
        return try await operation(self)
    }

    func withOrdinaryFileCommit<T>(place: BackendCloudBootFilesPlace, operation: () throws -> T) throws -> T {
        let binding = arrivalJob ?? arrivalWriter
        let source = try binding.files.map { _ in try binding.source(for: place.root) }
        let registered = source.flatMap { binding.sources[$0] }
        // Writer class: a G02 arrival reservation on this root excludes it; owners never exclude each other.
        let reservation = try arrivalLocks.reserve([place.root], arrival: false)
        return try withExtendedLifetime(reservation) {
            try binding.withCommit {
                guard places[place.sourceId] == place else { throw CloudFailure.versionChanged }
                if let expected = arrivalJobPlaces, expected != places { throw CloudFailure.versionChanged }
                try registered?.check()
                return try operation()
            }
        }
    }

    public func arrivalRestore(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
        destination: URL, stage: ArrivalPinnedRangeStage,
        lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
        let binding = arrivalWriter
        guard let access = binding.access, let files = binding.files,
            access.account === lifetime, access.kinds.contains(entry.kind) else { throw ArrivalFailure.unavailable }
        try binding.withCommit {}
        _ = try binding.source(for: destination)
        let receipt = try await BackendArrivalOrdinaryFileRestore.restore(entry: entry, original: original,
            destination: destination, files: files, stage: stage, lifetime: lifetime)
        try binding.withCommit {
            guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
                receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
                throw ArrivalReceiveFailure.ownerVerification
            }
            arrivalChanged()
        }
        return receipt
    }

    private func ordinaryWrite(place: BackendCloudBootFilesPlace, relative: String, mirror: Bool,
        bytes: Data, expecting: String?, expectedMark: CloudDeleteMark?) throws {
        try withOrdinaryFileCommit(place: place) {
            let key = place.sourceId + "\n" + relative
            guard try deleteState().mark(at: key) == expectedMark else { throw CloudFailure.versionChanged }
            let root = mirror ? copy(place.sourceId) : place.root
            if !mirror, let expecting {
                guard case .file(let old) = BackendCloudBootFilesDisk.read(root: root, relative: relative),
                    BackendCloudBrainMemoryHash.bytes(old) == expecting else { throw CloudFailure.versionChanged }
                try keep(old, hash: expecting, sourceId: place.sourceId, relative: relative, device: deviceId,
                    at: Self.modifiedTime(root: root, relative: relative) ?? now())
            }
            if (arrivalJob ?? arrivalWriter).files != nil {
                try BackendCloudOrdinaryFileDisk.write(root: root, relative: relative, bytes: bytes,
                    expecting: expecting, modified: nil, mode: BackendCloudBootFilesDisk.isScript(bytes) ? 0o755 : 0o644)
            } else if let expecting {
                try BackendCloudBootFilesDisk.replace(root: root, relative: relative, bytes: bytes, expecting: expecting)
            } else { try BackendCloudBootFilesDisk.create(root: root, relative: relative, bytes: bytes) }
        }
    }

    public func arrivalFileCustody() throws -> BackendArrivalB1FileAuthority.Custody {
        try BackendArrivalB1FileAuthority.Custody(keeper: keeper(), database: state(), marks: deleteState(),
            kind: BackendCloudVersionKeeper.instructionFiles, device: deviceId, now: now, locks: arrivalLocks, routeKind: Self.binKind)
    }

    // MARK: State

    static let schema = """
        CREATE TABLE IF NOT EXISTS boot_base(source_id TEXT NOT NULL, path TEXT NOT NULL, hash TEXT NOT NULL, PRIMARY KEY(source_id, path));
        CREATE TABLE IF NOT EXISTS boot_accepted(source_id TEXT NOT NULL, path TEXT NOT NULL, hash TEXT NOT NULL, at INTEGER NOT NULL,
            PRIMARY KEY(source_id, path, hash));
        CREATE TABLE IF NOT EXISTS boot_origin(source_id TEXT NOT NULL, path TEXT NOT NULL, hash TEXT NOT NULL, origin TEXT NOT NULL,
            PRIMARY KEY(source_id, path, hash));
        CREATE TABLE IF NOT EXISTS boot_items(id TEXT PRIMARY KEY, kind TEXT NOT NULL, source_id TEXT NOT NULL, identity TEXT, path TEXT NOT NULL,
            hash TEXT NOT NULL, bytes INTEGER NOT NULL, origin TEXT NOT NULL, reasons TEXT NOT NULL, at INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS boot_items_path ON boot_items(source_id, path);
        CREATE TABLE IF NOT EXISTS boot_applied(seq INTEGER PRIMARY KEY AUTOINCREMENT, source_id TEXT NOT NULL, path TEXT NOT NULL, hash TEXT NOT NULL,
            origin TEXT NOT NULL, how TEXT NOT NULL, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS boot_versions(source_id TEXT NOT NULL, path TEXT NOT NULL, version TEXT NOT NULL, hash TEXT NOT NULL,
            PRIMARY KEY(source_id, path, version));
        CREATE TABLE IF NOT EXISTS boot_meta(key TEXT PRIMARY KEY, value INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS boot_replaced(seq INTEGER PRIMARY KEY, hash TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS boot_backlog(source_id TEXT NOT NULL, path TEXT NOT NULL, version TEXT NOT NULL, parents TEXT NOT NULL,
            created_at INTEGER NOT NULL, hash TEXT NOT NULL, origin_device TEXT NOT NULL, origin TEXT NOT NULL, held_at INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY(source_id, path));
        CREATE TABLE IF NOT EXISTS boot_left_out_receipts(id TEXT PRIMARY KEY, body BLOB NOT NULL, inner BLOB);
        CREATE INDEX IF NOT EXISTS boot_replaced_hash ON boot_replaced(hash);
        """

    /// Lane F's own small bookkeeping (what both sides last agreed on, what waits, what was accepted, what was
    /// written from another device). Its own file; it never opens lane A's database.
    func state() throws -> BackendCloudBrainFilesDatabase {
        if let opened { return opened }
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        let db = try BackendCloudBrainFilesDatabase(path: stateRoot.appendingPathComponent("boot.db").path)
        try db.exec(Self.schema)
        try CloudFileDeleteRecords.create(in: db)
        try db.exec("CREATE TABLE IF NOT EXISTS boot_seen(place TEXT PRIMARY KEY, at INTEGER NOT NULL);")
        opened = db
        return db
    }

    /// nil when the table cannot be made: every file is then read and checked at every look, as before. Said in the log.
    func looks() -> BackendCloudBootFilesLooks? {
        if let looksMade { return looksMade }
        do { looksMade = try BackendCloudBootFilesLooks(database: state()) }
        catch {
            if !looksFailed { CloudSyncDiagnostics.shared.info("ai files: earlier looks could not be read (" + CloudSyncDiagnostics.kind(error) + "); every file is read at every look") }
            looksFailed = true
        }
        return looksMade
    }
    private var looksFailed = false
    /// One folder as it is now: only new and changed files are read and checked for passwords.
    func look(_ root: URL, _ kind: CloudBootFilesPlaceKind, skipSetup: Bool = false) -> BackendCloudBootFilesDisk.Walk {
        BackendCloudBootFilesDisk.walk(root: root, kind: kind, skipSetup: skipSetup, looks: looks())
    }
    /// Tests: how long a file must have stood still before a look remembers it.
    func setLookSettling(_ nanoseconds: Int64) { looks()?.settleNanoseconds = nanoseconds }
    /// How many files were settled one by one since the start (tests: an unchanged folder settles none).
    private(set) var settledFiles = 0

    /// 13 Dec (MacBook): both databases are opened before this owner joins the sync core. One that is damaged
    /// (`CloudStateDamaged`, most often cut short when the Mac went off while it was written) sets the whole state
    /// folder aside, beside itself and never deleted, and this owner starts fresh. Only the owner starts fresh: the
    /// sync core keeps its place in the Cloud's feed, so nothing from before the damage is read again. This Mac's files
    /// go up as first copies; on the other Macs a first copy never replaces the account's version (rule J) and is kept
    /// there as the other version. No delete is sent (nothing was agreed yet). Once per owner; a second damaged open
    /// is thrown as it is.
    func openStartingFreshIfDamaged() async throws {
        // The engine opens its own database lazily: its store id is read here so a damaged one is found now too.
        do { _ = try state(); _ = try await core().storeId() }
        catch let damaged as CloudStateDamaged {
            guard !startedFresh else { throw damaged }
            startedFresh = true
            opened?.close(); opened = nil; built = nil; deleteStateMade = nil; looksMade = nil
            let aside: URL
            do { aside = try BackendCloudStateAside.setAside(stateRoot, keeping: places.values.map(\.root)) }
            catch {
                // Not moved (already once this run, or a folder of his would move with it): the damaged file stays named.
                CloudSyncDiagnostics.shared.info("AI instruction files: " + damaged.description + "; its folder was not set aside ("
                    + CloudSyncDiagnostics.kind(error) + ")")
                throw damaged
            }
            CloudSyncDiagnostics.shared.setAside("AI instruction files: " + damaged.description + "; its folder was set aside as "
                + aside.lastPathComponent + " (nothing deleted) and starts fresh")
            _ = try state(); _ = try await core().storeId()
        }
    }

    var copyRoot: URL { stateRoot.appendingPathComponent("copy", isDirectory: true) }
    /// This Mac's copy of the Cloud's boot files for one place. Private to the app; no AI tool reads it.
    func copy(_ sourceId: String) -> URL { copyRoot.appendingPathComponent(sourceId, isDirectory: true) }

    /// Lane A's engine over the private copy. Built again whenever the set of places changes: a place this Mac
    /// has is a walked source; a place it does not have is a source whose records wait.
    func core() throws -> BackendCloudBrainFiles {
        if let built { return built }
        let fm = FileManager.default
        let idle = stateRoot.appendingPathComponent("copy-idle", isDirectory: true)
        try fm.createDirectory(at: idle, withIntermediateDirectories: true)
        var sources: [BackendCloudBrainFilesSource] = []
        for id in order {
            guard let place = places[id] else { continue }
            try fm.createDirectory(at: copy(id), withIntermediateDirectories: true)
            sources.append(Self.source(place, copy: copy(id)))
        }
        // The engine wants at least one source. This one matches nothing lane F accepts.
        sources.append(BackendCloudBrainFilesSource(sourceId: "idle", root: idle, include: ["idle"], projection: .archiveOnly("idle")))
        let made = try BackendCloudBrainFiles(inventoryRow: CloudBootFilesFormat.inventoryRow, deviceId: deviceId,
                                              stateRoot: stateRoot.appendingPathComponent("engine", isDirectory: true), sources: sources,
                                              dynamicSource: Self.elsewhere(idle.appendingPathComponent("not-on-this-mac", isDirectory: true)), now: now)
        built = made
        return made
    }

    static func source(_ place: BackendCloudBootFilesPlace, copy: URL) -> BackendCloudBrainFilesSource {
        let project: String? = place.kind == .project ? place.projectID ?? place.identity : nil
        return BackendCloudBrainFilesSource(
            sourceId: place.sourceId, root: copy, include: CloudBootFilesRules.patterns(place.kind), exclude: BackendCloudBrainFilesNames.locks,
            projection: .custom({ incoming in .write(copy.appendingPathComponent(incoming.relative), incoming.bytes) }),
            project: { _ in project.map { (projectId: $0, rootId: place.rootID ?? CloudBootFilesFormat.projectRoot) } },
            // The one rule: a version's time is when the person's file was changed, not when this Mac recorded it.
            modifiedAt: { [root = place.root] relative in BackendCloudBootFiles.modifiedTime(root: root, relative: relative) })
    }
    /// The modification time (ms) of the file at `relative` itself, never through a link at its last part.
    static func modifiedTime(root: URL, relative: String) -> Int64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(relative).path),
              let date = attributes[.modificationDate] as? Date else { return nil }
        return Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
    }
    /// A place this Mac does not have: its records are checked and kept by the engine and WAIT. Nothing is written.
    static func elsewhere(_ placeholder: URL) -> @Sendable (String) -> BackendCloudBrainFilesSource? {
        { id in
            guard let parsed = BackendCloudBootFiles.parse(sourceId: id) else { return nil }
            return BackendCloudBrainFilesSource(sourceId: id, root: placeholder, include: CloudBootFilesRules.patterns(parsed.kind),
                                                exclude: BackendCloudBrainFilesNames.locks,
                                                projection: .custom({ _ in .waiting(BackendCloudBootFiles.waitingForFolder) }))
        }
    }

    // MARK: Places

    /// Folders a project's boot files must never land in or above (security review S3): this Mac's home folder and
    /// the standard settings folders of the AI tools in it. `setPlaces` adds every account home it is given.
    public static func defaultAccountHomes() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [home] + [".claude", ".codex", ".gemini", ".agents"].map { home.appendingPathComponent($0, isDirectory: true) }
    }

    /// Why a place is not used, or nil. A project needs a folder the person chose (S2), and that folder may not be
    /// `/`, the home folder, an AI account home or a folder above one (S3): its `.claude/agents` would be the GLOBAL
    /// `~/.claude/agents` and its `CLAUDE.md` would be read for every project below it.
    public static func placeRefusal(_ place: BackendCloudBootFilesPlace, accountHomes: [URL]) -> String? {
        guard place.kind == .project else { return nil }
        guard place.chosen else { return "no-chosen-folder" }
        // Both spellings (as given and with links resolved); letter case ignored, as the disk ignores it.
        func forms(_ url: URL) -> [String] {
            [url.standardizedFileURL.path, url.resolvingSymlinksInPath().standardizedFileURL.path].map { $0.lowercased() }
        }
        let homes = accountHomes.flatMap(forms)
        for root in forms(place.root) {
            if root == "/" || root.isEmpty { return "home-folder" }
            let trimmed = root.hasSuffix("/") ? String(root.dropLast()) : root
            if homes.contains(where: { $0 == trimmed || $0.hasPrefix(trimmed + "/") }) { return "home-folder" }
        }
        return nil
    }

    /// The places boot files live on this Mac NOW. Call at start and whenever a project gets or loses its folder
    /// or an AI account is added or removed. Files that waited for one of these places are placed.
    /// A project is used only with the folder the person chose for it on this Mac (`chosen`), and never when that
    /// folder is the home folder or holds an AI account home (`accountHomes` adds to `defaultAccountHomes()`):
    /// such a project's files wait, listed with the reason. Neither is an error.
    public func setPlaces(_ next: [BackendCloudBootFilesPlace], accountHomes: [URL] = []) async throws {
        try await setPlacesHeld(next, accountHomes: accountHomes)
        await coverageChanged()
        arrivalChanged()
    }
    private func setPlacesHeld(_ next: [BackendCloudBootFilesPlace], accountHomes: [URL]) async throws {
        await enter()
        defer { leave() }
        var byId: [String: BackendCloudBootFilesPlace] = [:], ids: [String] = [], refused: [String: String] = [:]
        let own = stateRoot.standardizedFileURL.path
        let homes = Self.defaultAccountHomes() + accountHomes + next.filter { $0.kind != .project }.map { $0.root }
        for place in next {
            if let why = Self.placeRefusal(place, accountHomes: homes) {
                guard refused[place.sourceId] == nil, byId[place.sourceId] == nil else { throw CloudFailure.invalidRequest }
                refused[place.sourceId] = why
                continue
            }
            let root = place.root.standardizedFileURL.path
            // This Mac's own Cloud folder is never a boot-file folder and never sits inside a folder that travels.
            var inside = root == own || root.hasPrefix(own + "/")
            for folder in CloudBootFilesRules.folders(place.kind) {
                let listed = root + "/" + folder
                if own == listed || own.hasPrefix(listed + "/") { inside = true }
            }
            guard place.root.isFileURL, !place.identity.isEmpty, byId[place.sourceId] == nil, refused[place.sourceId] == nil, !inside,
                  BackendCloudBrainFilesSource.validSourceId(place.sourceId) else { throw CloudFailure.invalidRequest }
            byId[place.sourceId] = place
            ids.append(place.sourceId)
        }
        let rebuild = built == nil || Set(ids) != Set(order)
        places = byId
        arrivalJobPlaces = byId
        order = ids
        refusedPlaces = refused
        // What already waits says why: no folder on this Mac, or a folder that is refused.
        let db = try state()
        try db.run("UPDATE boot_items SET reasons='no-folder' WHERE kind='waiting-folder'")
        for (id, why) in refused { try db.run("UPDATE boot_items SET reasons=? WHERE kind='waiting-folder' AND source_id=?", [.text(why), .text(id)]) }
        if rebuild {
            let running = pump
            pump = nil
            await running?.stop()
            built = nil
            let engine = try core()
            if let outbox, let subjectHash {
                let fresh = try filePump(engine: engine, outbox: outbox, subjectHash: subjectHash)
                await fresh.start()
                pump = fresh
            }
            // Records that waited for one of these places now have somewhere to go in this Mac's copy.
            _ = try await engine.reproject(limit: 100_000)
        }
        // Watched before the look: a change made during it counts. Another list of places is looked at whole.
        watch?.watch(ids.compactMap { byId[$0] })
        try await refreshAll(onlyDue: watch != nil && !rebuild)
    }

    // MARK: Folder <-> copy

    /// Brings every place in step, both directions. Call when a watched folder changed, on wake and when the
    /// Cloud page opens. Reads only the listed files; writes only what `CloudBootFilesRules.step` allows.
    public func refresh() async throws {
        try await refreshHeld()
        arrivalChanged()
        await coverageChanged()
    }
    func refreshHeld() async throws {
        await enter()
        defer { leave() }
        try await refreshAll()
    }
    /// 13 Nov leftover: the Cloud page's Boot files row is the sync core's coverage of this adapter. After anything
    /// that changes what waits here outside a pull (a folder chosen, a file written, accepted or kept), the sync core
    /// is asked to take it again, so the row says what is true now. Called with no job of this adapter running.
    func coverageChanged() async {
        guard let outbox else { return }
        try? await outbox.refreshCoverage()
    }

    /// `onlyDue`: places where nothing changed since they were last looked at are passed over (`placeDue`).
    func refreshAll(onlyDue: Bool = false) async throws {
        let engine = try core()
        if onlyDue { watch?.flush() }
        // An arrived removal half applied before a crash is finished before anything reconciles (MUST 7).
        await finishBootArrivals(engine: engine)
        try arrivalsHaveAFolder()
        // Each saved intent on its own; nothing here can stop the refresh (MUST 2).
        await recoverBootIntents(engine: engine)
        await withdrawBootCloudRemovals(engine: engine)
        // 31 Dec (row 53): the hourly look by name, so the log shows that it happened and what it cost.
        let hourly = onlyDue && netIsDue() ? (places: placesLooked, files: settledFiles, at: DispatchTime.now().uptimeNanoseconds) : nil
        for id in order {
            guard let place = places[id] else { continue }
            if onlyDue, !placeDue(place, at: now()) { await retryBootRemovals(place, engine: engine); continue }
            let asked = watch?.take(id)
            do { try await settlePlace(place, engine: engine) } catch { watch?.putBack(id, asked ?? .now); throw error }
            // In small steps: whatever else waits goes between two folders.
            await Task.yield()
        }
        if let hourly {
            let files = settledFiles - hourly.files, tenths = (DispatchTime.now().uptimeNanoseconds - hourly.at) / 100_000_000
            CloudSyncDiagnostics.shared.info("AI instruction files: the hourly look visited \(placesLooked - hourly.places) of \(order.count) folders, "
                + (files == 0 ? "everything in step" : "\(files) files compared one by one") + ", \(tenths / 10).\(tenths % 10) s")
        }
        // 14 Dec (SYNC-UPLOADER.md, B): versions held from the kind-waiting backlog are decided once nothing of it waits.
        // A waiting pack that can never be applied (gone from the service, a checksum fault) would hold them for ever:
        // a file whose newest held version is a day old is decided anyway (at most one more write if a newer one comes).
        if try state().first("SELECT 1 FROM boot_backlog LIMIT 1") != nil {
            let done = await backlogWaits?(nil) == false
            try await decideBacklog(engine, heldBefore: done ? nil : now() - 86_400_000)
        }
        // Versions "kept beside" before this build, and any an earlier pass could not settle, follow the one rule.
        try await resolveKeptBeside(engine)
        try sweepDaily()
        if outbox != nil { startDiskBack() }
        // A gate opening is retried by this existing owner refresh, even if no file changed.
        await pump?.resumeIfHolding()
    }

    func settlePlace(_ place: BackendCloudBootFilesPlace, engine: BackendCloudBrainFiles) async throws {
        // One setup for every AI (19 Nov): what arrived and what changed here is made the same for every AI first, so
        // the made files travel in this same look. Set by the composition (`BackendAISetupKeeper`); nil in tests.
        if place.kind == .project, let keeper = setupKeeper { keeper(place.root) }
        // Taken before the walk: a file was certainly still there then.
        let seenAt = now()
        placesLooked += 1
        let before = looked[place.sourceId]
        looked[place.sourceId] = nil
        let moves = watch?.moves(place.sourceId)
        let walk = look(place.root, place.kind, skipSetup: settingsManaged)
        keepCount(place, walk, moves: moves)
        // A missing/unreadable/empty project or AI home is never evidence of a deletion.
        guard rootAvailable(place) else {
            missing = missing.filter { !$0.key.hasPrefix(place.sourceId + "\n") }
            return
        }
        // Release fix R3 (16 Nov): something in the place could not be read. The files that WERE read still travel both
        // ways; nothing the walk could not read is looked at, written over or taken as removed (no removal retry, no
        // "Only on this Mac" clean-up, no look for missing paths). The unreadable item stays a "could not be read" gap.
        guard walk.reliable else {
            missing = missing.filter { !$0.key.hasPrefix(place.sourceId + "\n") }
            let quiet = try quietFiles(place, walk, copied: look(copy(place.sourceId), place.kind), marks: deleteState().marks(of: place.sourceId))
            try rememberSeen(place, walk.files, at: seenAt)
            for entry in walk.files where !quiet.contains(entry.relative) { _ = try await settle(place, entry.relative, engine: engine) }
            while try await engine.reconcile(sourceId: place.sourceId, limit: 4096).remaining {}
            try await recordJournal(engine)
            let left = try notInStep(place, walk, quiet: quiet).union(["unreadable"])
            looked[place.sourceId] = .init(place: place, at: seenAt, rest: left == before?.left, left: left)
            return
        }
        await retryBootRemovals(place, engine: engine)
        // Review 15 Nov (point 9): "Only on this Mac" lives only where this Mac has the file; a new file there later
        // syncs normally.
        let present = Set(walk.files.map(\.relative))
        // Read once for the whole look. A mark cleared just below names a file that is not here, so nothing later asks for it.
        let marks = try deleteState().marks(of: place.sourceId), prefix = place.sourceId + "\n", lead = prefix.count
        for mark in marks where mark.mark == .onlyOnThisMac {
            let relative = String(mark.place.dropFirst(lead))
            if !present.contains(relative), !walk.present.contains(relative), case .absent = BackendCloudBootFilesDisk.read(root: place.root, relative: relative) {
                try deleteState().clearMark(at: mark.place)
                try CloudFileDeleteRecords.rememberCleared(mark.place, in: state())
            }
        }
        // 15 Dec (SYNC-CPU.md): a file that is in step has nothing to settle, and the times of all files seen are written
        // together (one by one, each was its own write to the disk: 26,860 per look, 23 GB in 5 hours on the MacBook).
        let copied = look(copy(place.sourceId), place.kind)
        let quiet = try quietFiles(place, walk, copied: copied, marks: marks)
        try rememberSeen(place, walk.files, at: seenAt)
        for entry in walk.files where !quiet.contains(entry.relative) { _ = try await settle(place, entry.relative, engine: engine) }
        // Paths this Mac knows that the walk did not return: removed here, or arrived and not written yet.
        // A path that is still there but no longer a boot file (a link, too large, not text) is left alone.
        // 26 Dec (s39): a file marked "Not on this Mac" that this reliable walk did not find has nothing to settle, so it is
        // passed over: no disk, no query, and the place can rest. One AI account had 4,738 of them (old plugin versions its
        // program had replaced), each read, hashed and searched for again at every look. One that comes back is in `walk.files`.
        let notWanted = Set(marks.filter { $0.mark == .notOnThisMac }.map { String($0.place.dropFirst(lead)) })
        var absent: Set<String> = [], removing = false
        // 31 Dec: what is an AI app's own (`appsOwn`) is not looked at, so it is never taken for a file he removed.
        for relative in try known(place, copied: copied) where !present.contains(relative) && !walk.present.contains(relative)
            && !CloudBootFilesRules.appsOwn(kind: place.kind, relative: relative) {
            if notWanted.contains(relative) {
                if !missing.isEmpty { missing.removeValue(forKey: prefix + relative) }
                continue
            }
            _ = try await settle(place, relative, engine: engine)
            let key = prefix + relative
            // Seen gone once: the second look marks it, so the place is due for that.
            if missing[key] != nil { removing = true }
            else if try deleteState().mark(at: key) == nil { absent.insert(relative + "\ngone") }
        }
        // The engine journals whatever changed in the copy (also what an interrupted earlier pass left).
        while try await engine.reconcile(sourceId: place.sourceId, limit: 4096).remaining {}
        try await recordJournal(engine)
        let left = try notInStep(place, walk, quiet: quiet).union(absent)
        looked[place.sourceId] = .init(place: place, at: seenAt, rest: !removing && (left.isEmpty || left == before?.left), left: left)
    }
    /// The files this look did not bring in step, each with the bytes it had. Asked again only when it settled any: the
    /// copy's files that did not move are not read for it (`looks`).
    private func notInStep(_ place: BackendCloudBootFilesPlace, _ walk: BackendCloudBootFilesDisk.Walk, quiet: Set<String>) throws -> Set<String> {
        guard walk.files.contains(where: { !quiet.contains($0.relative) }) else { return [] }
        let now = try quietFiles(place, walk, copied: look(copy(place.sourceId), place.kind), marks: deleteState().marks(of: place.sourceId))
        return Set(walk.files.filter { !now.contains($0.relative) }.map { $0.relative + "\n" + $0.hash })
    }

    /// The files with nothing to do: the folder, this Mac's copy and what both last agreed on are the same bytes, and nothing
    /// is marked, listed or remembered for the path. For these `settle` would read both files again and answer `.nothing`.
    private func quietFiles(_ place: BackendCloudBootFilesPlace, _ walk: BackendCloudBootFilesDisk.Walk,
                            copied: BackendCloudBootFilesDisk.Walk, marks: [CloudDeleteMark]) throws -> Set<String> {
        let db = try state(), id = place.sourceId, prefix = id + "\n"
        guard rootAvailable(place) else { return [] }
        var base: [String: String] = [:]
        for row in try db.rows("SELECT path,hash FROM boot_base WHERE source_id=?", [.text(id)]) { base[row.text(0)] = row.text(1) }
        var held: [String: String] = [:]
        for entry in copied.files { held[entry.relative] = entry.hash }
        var noted = Set(try db.rows("SELECT path FROM boot_items WHERE source_id=?", [.text(id)]).map { $0.text(0) })
        for mark in marks { noted.insert(String(mark.place.dropFirst(prefix.count))) }
        for key in try CloudFileDeleteRecords.cleared(in: db) where key.hasPrefix(prefix) { noted.insert(String(key.dropFirst(prefix.count))) }
        var quiet: Set<String> = []
        for entry in walk.files where base[entry.relative] == entry.hash && held[entry.relative] == entry.hash && !noted.contains(entry.relative) {
            quiet.insert(entry.relative)
            if !missing.isEmpty { missing.removeValue(forKey: prefix + entry.relative) }
        }
        return quiet
    }
    /// When each file was last seen in its folder (the delete rule's witness asks), one write for the whole look.
    private func rememberSeen(_ place: BackendCloudBootFilesPlace, _ files: [BackendCloudBootFilesDisk.Walk.Entry], at: Int64) throws {
        guard !files.isEmpty else { return }
        let db = try state(), prefix = place.sourceId + "\n"
        try db.transaction {
            for entry in files {
                try db.run("INSERT INTO boot_seen(place,at) VALUES (?,?) ON CONFLICT(place) DO UPDATE SET at=excluded.at",
                           [.text(prefix + entry.relative), .int(at)])
            }
        }
    }
    /// 15 Dec (SYNC-CPU.md): the second look at folders where a look just saw a file absent (`missing`: a removal needs two
    /// looks three seconds apart); nothing when no file is missing. Before, every folder was looked at a second time.
    public func lookAgainAtMissing() async throws {
        guard !missing.isEmpty else { return }
        let newest = missing.values.max() ?? 0
        let wait = min(CloudFolderFormat.quiet, max(0, newest + CloudFolderFormat.quiet - now())) + 50
        try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
        try await lookAgainHeld()
        arrivalChanged()
        await coverageChanged()
    }
    private func lookAgainHeld() async throws {
        await enter()
        defer { leave() }
        let engine = try core()
        // The folder that misses a file is walked again whole, so an unreadable or unmounted folder is still no removal.
        let folders = Set(missing.keys.map { String($0.prefix { $0 != "\n" }) })
        for id in order where folders.contains(id) {
            if let place = places[id] { try await settlePlace(place, engine: engine) }
        }
    }

    /// Which bytes each of this Mac's own versions had: the engine's journal, each entry read once. Lane F needs
    /// it to tell "the next version of the bytes this Mac holds" from "another version" (see `successor`).
    func recordJournal(_ engine: BackendCloudBrainFiles) async throws {
        let db = try state()
        let start = try db.first("SELECT value FROM boot_meta WHERE key='journal'")?.int(0) ?? 0
        var sequence = start
        while let resource = try await engine.journalResource(after: sequence) {
            // A removal is remembered with the bytes it removed: a file made again after it follows those bytes.
            try db.run("INSERT OR REPLACE INTO boot_versions(source_id,path,version,hash) VALUES (?,?,?,?)",
                       [.text(resource.sourceId), .text(resource.relative), .text(resource.version), .text(resource.rawHash)])
            sequence = resource.sequence
        }
        if sequence != start {
            try db.run("INSERT INTO boot_meta(key,value) VALUES ('journal',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [.int(sequence)])
        }
    }

    func settlePaths(_ place: BackendCloudBootFilesPlace, _ paths: [String], engine: BackendCloudBrainFiles, decidingBacklog: Bool = false) async throws {
        var changed = false
        for relative in paths {
            if try await settle(place, relative, engine: engine, decidingBacklog: decidingBacklog) { changed = true }
        }
        if changed {
            while try await engine.reconcile(sourceId: place.sourceId, paths: paths, limit: 4096).remaining {}
            try await recordJournal(engine)
        }
    }

    /// Every path this Mac holds for a place: what both sides agreed on, and what sits in the copy.
    func known(_ place: BackendCloudBootFilesPlace, copied: BackendCloudBootFilesDisk.Walk) throws -> [String] {
        var paths = try Set(state().rows("SELECT path FROM boot_base WHERE source_id=?", [.text(place.sourceId)]).map { $0.text(0) })
        for entry in copied.files { paths.insert(entry.relative) }
        return paths.sorted()
    }

    /// A version of this file waits in the kind-waiting backlog (`holdBacklog`).
    func backlogHolds(_ sourceId: String, _ relative: String) throws -> Bool {
        try state().first("SELECT 1 FROM boot_backlog WHERE source_id=? AND path=? LIMIT 1", [.text(sourceId), .text(relative)]) != nil
    }
    /// The fingerprint the folder and the copy last agreed on for this path.
    func agreed(_ sourceId: String, _ relative: String) throws -> String? {
        try state().first("SELECT hash FROM boot_base WHERE source_id=? AND path=?", [.text(sourceId), .text(relative)])?.string(0)
    }
    func setBase(_ sourceId: String, _ relative: String, _ hash: String?) throws {
        try (arrivalJob ?? arrivalWriter).withCommit {
            let db = try state()
            if let hash {
                try db.run("INSERT OR REPLACE INTO boot_seen(place,at) VALUES (?,?)", [.text(sourceId + "\n" + relative), .int(now())])
                try db.run("INSERT INTO boot_base(source_id,path,hash) VALUES (?,?,?) ON CONFLICT(source_id,path) DO UPDATE SET hash=excluded.hash",
                           [.text(sourceId), .text(relative), .text(hash)])
            } else {
                try db.run("DELETE FROM boot_base WHERE source_id=? AND path=?", [.text(sourceId), .text(relative)])
            }
        }
    }

    /// One path, both directions. True when this Mac's copy changed (the engine is then told).
    func settle(_ place: BackendCloudBootFilesPlace, _ relative: String, engine: BackendCloudBrainFiles, decidingBacklog: Bool = false) async throws -> Bool {
        // The rules are asked again for every path, whoever supplied it.
        guard CloudBootFilesRules.refusal(kind: place.kind, relative: relative) == nil else { return false }
        if settingsManaged, CloudBootFilesRules.settingsFile(kind: place.kind, relative: relative) { return false }
        settledFiles += 1
        let id = place.sourceId, mirror = copy(id), key = id + "\n" + relative
        var expectedMark = try deleteState().mark(at: key)
        guard rootAvailable(place) else { missing.removeValue(forKey: key); return false }
        let copyBytes: Data?
        switch BackendCloudBootFilesDisk.read(root: mirror, relative: relative) {
        case .absent: copyBytes = nil
        case .file(let bytes): copyBytes = bytes
        case .blocked: missing.removeValue(forKey: key); return false
        }
        let copyHash = copyBytes.map { BackendCloudBrainMemoryHash.bytes($0) }
        let base = try agreed(id, relative)
        let localBytes: Data?
        switch BackendCloudBootFilesDisk.read(root: place.root, relative: relative) {
        case .absent: localBytes = nil
        case .file(let bytes):
            // Not text: not a boot file. Neither captured nor read as removed.
            guard CloudBootFilesRules.acceptsContent(kind: place.kind, relative: relative, bytes: bytes) else { return false }
            // A setup file holding a password or key: stays on this Mac (counted by the walk), never captured.
            if BackendCloudBootFilesDisk.setupHoldsSecret(kind: place.kind, relative: relative, bytes: bytes) {
                // fix9 C46: a version another Mac sent for it never vanishes silently. His file stays as it is; the
                // arrived version is kept 30 days in its versions and listed there, once.
                if let copyBytes, let copyHash, copyHash != base, copyHash != BackendCloudBrainMemoryHash.bytes(bytes) {
                    let info = try await engine.currentVersion(sourceId: id, relative: relative)
                    let arrived = info?.rawHash == copyHash ? info : nil
                    try keep(copyBytes, hash: copyHash, sourceId: id, relative: relative, device: arrived?.originDevice ?? deviceId,
                             at: arrived?.createdAt ?? now())
                    try setBase(id, relative, copyHash)
                }
                return false
            }
            localBytes = bytes
        case .blocked(let reason):
            missing.removeValue(forKey: key)
            // A link, a twin or a folder stands where the file would be. Nothing is read through it or written over it.
            // Of a file he does not want on this Mac nothing would be written, so nothing is "in the way" of it.
            if expectedMark?.mark != .notOnThisMac { try obstructed(place, relative, reason: reason, copy: copyBytes, base: base) }
            return false
        }
        let localHash = localBytes.map { BackendCloudBrainMemoryHash.bytes($0) }
        // Final look 15 Nov (MUST 1): his "Cloud" choice survives a branch switch. Bytes this place held before come back
        // as "Only on this Mac" and are never uploaded; bytes never seen here are his new file.
        if let localHash, try CloudFileDeleteRecords.wasCleared(key, in: state()), try deleteState().mark(at: key) == nil {
            let journaled = try await engine.knownVersion(sourceId: id, relative: relative, rawHash: localHash)
            let arrived = try state().first("SELECT 1 FROM boot_versions WHERE source_id=? AND path=? AND hash=? LIMIT 1", [.text(id), .text(relative), .text(localHash)]) != nil
            try CloudFileDeleteRecords.forgetCleared(key, in: state())
            if journaled || arrived {
                missing.removeValue(forKey: key)
                try deleteState().putMark(.init(place: key, mark: .onlyOnThisMac, at: now()))
                return false
            }
        }
        if let mark = try deleteState().mark(at: key) {
            if mark.mark == .onlyOnThisMac || localBytes == nil { return false }
            // J-7. Review 15 Nov (point 10): the mark is cleared only AFTER the check and its write succeeded.
            if let localHash, let localBytes, let copyBytes, let copyHash {
                // Point 12: one query per file over this Mac's journal and what arrived, plus the arrived list.
                let journaled = try await engine.knownVersion(sourceId: id, relative: relative, rawHash: localHash)
                let arrived = try state().first("SELECT 1 FROM boot_versions WHERE source_id=? AND path=? AND hash=? LIMIT 1", [.text(id), .text(relative), .text(localHash)]) != nil
                if localHash == copyHash || journaled || arrived {
                    if localHash != copyHash {
                        guard try ensureBootSafety(place) else { return false }
                        try keep(localBytes, hash: localHash, sourceId: id, relative: relative, device: deviceId, at: now())
                        try crashPointForTests?("j7:beforeWrite")
                        try ordinaryWrite(place: place, relative: relative, mirror: false, bytes: copyBytes, expecting: localHash, expectedMark: expectedMark)
                    }
                    try setBase(id, relative, copyHash)
                    try deleteState().clearMark(at: key)
                    return false
                }
                try keep(copyBytes, hash: copyHash, sourceId: id, relative: relative, device: deviceId, at: now())
                try ordinaryWrite(place: place, relative: relative, mirror: true, bytes: localBytes, expecting: copyHash, expectedMark: expectedMark)
                try setBase(id, relative, localHash)
                try deleteState().clearMark(at: key)
                return true
            }
            // A file at a marked place with nothing in the Cloud to compare: his new file, recorded by the steps below.
            try withOrdinaryFileCommit(place: place) {
                guard try deleteState().mark(at: key) == expectedMark else { throw CloudFailure.versionChanged }
                try deleteState().clearMark(at: key)
            }
            expectedMark = nil
        }
        // The one rule: both changed (the copy holds an arrived version, the folder an edit not recorded yet). The
        // newer one is used; which is decided from the two versions' times. 15 Dec (SYNC-WRITES.md, part 12): the times are
        // read for a next version over his unchanged file too (below).
        var newest: CloudBootFilesNewest?, arrived: BackendCloudBrainFiles.VersionInfo?, localAt: Int64 = 0
        if localBytes != nil, let localHash, let copyHash, copyHash != base, localHash != copyHash,
           let info = try await engine.currentVersion(sourceId: id, relative: relative), info.rawHash == copyHash {
            let agreedAt = try await engine.latestTime(sourceId: id, relative: relative, versions: info.parents)
            let clock = now()
            let modified = Self.modifiedTime(root: place.root, relative: relative) ?? clock
            // The time this edit's version will carry when recorded (the same bounds the engine applies).
            localAt = CloudBootFilesRules.clamp(modified, agreedAt: agreedAt, now: clock)
            // 14 Dec: AI instruction files go newest wins; rule J (a first saved copy loses) does not apply to them.
            newest = CloudBootFilesRules.newestInstructionFile(local: .init(at: localAt, device: deviceId),
                                                               arrived: .init(at: info.createdAt, device: info.originDevice), now: clock)
            arrived = info
        }
        // A new file here carries the version's own time too, so a later version is never taken for an older one.
        if arrived == nil, localBytes == nil, let copyHash, copyHash != base,
           let info = try await engine.currentVersion(sourceId: id, relative: relative), info.rawHash == copyHash { arrived = info }
        var runs: [String] = [], accepted = false
        if let copyBytes, let copyHash, copyHash != base, localHash == base || newest == .arrived {
            runs = CloudBootFilesRules.runReasons(relative: relative, bytes: copyBytes)
            if !runs.isEmpty { accepted = try isAccepted(id, relative, copyHash) }
        }
        var step: CloudBootFilesStep = localHash == nil && base != nil && copyHash != nil ? .captureRemoval
            : CloudBootFilesRules.step(local: localHash, copy: copyHash, base: base, runs: !runs.isEmpty, accepted: accepted, newest: newest)
        // Replay can contain alternating versions. Keep the newer local instruction file and retain
        // the older arrival for 30 days. Equal timestamps still follow the normal apply rules.
        if step == .write || step == .needsAccept, localHash == base, let arrived, localAt > arrived.createdAt {
            // Not inside a pack's apply: recording his file writes this Mac's copy, which that pack's receipt is checked against.
            if inArrival { return false }
            step = .useLocal
        }
        // While versions of this file wait in the backlog, nothing that arrived is written: the newest is decided once.
        if !decidingBacklog, [.write, .needsAccept, .useArrived, .useLocal, .keepBoth].contains(step), try backlogHolds(id, relative) { return false }
        if step != .captureRemoval { missing.removeValue(forKey: key) }
        switch step {
        case .nothing:
            if base != localHash { try setBase(id, relative, localHash) }
            try inStep(place, relative, hash: localHash)
            return false
        case .captureLocal:
            guard let localBytes, let localHash else { return false }
            if let copyHash { try ordinaryWrite(place: place, relative: relative, mirror: true, bytes: localBytes, expecting: copyHash, expectedMark: expectedMark) }
            else { try ordinaryWrite(place: place, relative: relative, mirror: true, bytes: localBytes, expecting: nil, expectedMark: expectedMark) }
            try setBase(id, relative, localHash)
            try inStep(place, relative, hash: localHash)
            return true
        case .captureRemoval:
            guard copyHash != nil, rootAvailable(place) else { return false }
            // Two absent looks 3 s apart; no intent means ask the one witness exactly once per path.
            guard let since = missing[key] else { missing[key] = now(); return false }
            guard now() - since >= CloudFolderFormat.quiet else { return false }
            // Review 15 Nov (MUST 1): only the witness decides, never an intent left in the table.
            let last = try state().first("SELECT at FROM boot_seen WHERE place=?", [.text(key)])?.int(0) ?? since
            let answer = await witness.who(removed: place.root.appendingPathComponent(relative),
                lastSeen: Date(timeIntervalSince1970: Double(min(last, since)) / 1000),
                seenGoneAt: Date(timeIntervalSince1970: Double(since) / 1000))
            missing.removeValue(forKey: key)
            if case .ai(let session, let agent, _, let group) = answer, copyHash == base {
                let intent = CloudDeleteIntent(place: key, scope: .everywhere, by: .ai, mac: deviceId, session: session, agent: agent, at: now(), group: group)
                do { try await removeBoot(place, relative, intent: intent, engine: engine, wasHere: false); return true }
                catch { _ = CloudSyncDiagnostics.shared.report("instruction files", error) }
            }
            try deleteState().putMark(.init(place: key, mark: .notOnThisMac, at: now()))
            return false
        case .useLocal:
            // This Mac's edit is newer: it becomes the newest version and travels; the arrived one is kept 30 days.
            guard let localBytes, let localHash, let copyBytes, let copyHash, let arrived else { return false }
            try keep(copyBytes, hash: copyHash, sourceId: id, relative: relative, device: arrived.originDevice, at: arrived.createdAt)
            // Recorded BESIDE the arrived version (same parents), not on top of it: the other Mac then sees two versions
            // made apart, uses this newer one by the same rule, keeps its own and gets the one line.
            await engine.setNextParents(sourceId: id, relative: relative, parents: arrived.parents)
            try ordinaryWrite(place: place, relative: relative, mirror: true, bytes: localBytes, expecting: copyHash, expectedMark: expectedMark)
            try setBase(id, relative, localHash)
            try inStep(place, relative, hash: localHash)
            return true
        case .write, .needsAccept, .keepBoth, .useArrived:
            guard let copyBytes, let copyHash else { return false }
            try withOrdinaryFileCommit(place: place) {
                guard try deleteState().mark(at: key) == expectedMark else { throw CloudFailure.versionChanged }
                try arrive(place, relative, step: step, bytes: copyBytes, hash: copyHash, local: localHash, runs: runs, localAt: localAt,
                    arrivedAt: arrived?.createdAt)
            }
            return false
        }
    }

    // MARK: Out (capture)

    /// What this Mac has of each place, in the sync core's shape.
    public func sourceInventory() async throws -> [CloudSourceInventory] {
        let allowed = await fileKindsGate()
        return try await coverage().map {
            CloudSourceInventory(sourceId: $0.sourceId, inventoryRow: $0.inventoryRow, domain: CloudBootFilesFormat.domain, items: $0.items, bytes: $0.bytes,
                                 complete: $0.complete && (allowed || $0.items == 0),
                                 blockedReasons: $0.blockedReasons + (!allowed && $0.items > 0 ? ["Waiting until every Mac of yours has updated."] : []), exclusions: $0.exclusions)
        }
    }

    public func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
        // Paged only, like the engine: a folder is never gathered into one unbounded page.
        throw CloudFailure.unsupportedFormat
    }
    public func snapshotPages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
        let reader = BackendCloudBootFilesPages(owner: self, cut: cut)
        return AsyncThrowingStream(unfolding: { try await reader.next() })
    }
    /// Folders are read first, so the snapshot is this Mac's files as they are now.
    func snapshotBegin() async throws -> (engine: BackendCloudBrainFiles, watermark: Int64) {
        guard await fileKindsGate() else { throw CloudFailure.gateClosed }
        // Called by the sync core itself: it is not asked back from here.
        try await refreshHeld()
        let engine = try core()
        let watermark = try await engine.snapshotBegin()
        return (engine, watermark)
    }
    public func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard await self.fileKindsGate() else { continuation.finish(); return }
                    let engine = try await self.core()
                    for try await operation in await engine.changes(after: after) {
                        for record in try await self.travelOperations([operation]) { continuation.yield(record) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
    /// The journal, one record at a time, as lane A's pump reads it.
    func localChange(after: String?) async throws -> BackendCloudBrainFilesLocalChange? {
        guard await fileKindsGate() else { return nil }
        let engine = try core()
        return try await engine.localChange(after: after)
    }

    // MARK: Coverage lines

    static func count(_ count: Int, _ one: String, _ many: String) -> String { count == 1 ? "1 " + one : "\(count) " + many }

    /// Gaps: something that should be saved and is not.
    static func gapLines(_ walk: BackendCloudBootFilesDisk.Walk) -> [String] {
        var lines: [String] = []
        for code in walk.gaps.keys.sorted() {
            let number = walk.gaps[code] ?? 0
            switch code {
            case "unreachable": lines.append("This folder is not reachable on this Mac.")
            case "unreadable": lines.append(count(number, "item could not be read.", "items could not be read."))
            case "twin": lines.append(count(number, "name differs from another only in letter case and is not saved.", "names differ from another only in letter case and are not saved."))
            case "name": lines.append(count(number, "file has a name this version cannot carry.", "files have a name this version cannot carry."))
            case "too-many": lines.append("More than 2,000 boot files in this folder. Not saved: " + String(number) + ".")
            case "too-deep": lines.append(count(number, "folder is nested too deep to save.", "folders are nested too deep to save."))
            default: lines.append(count(number, "item is not saved.", "items are not saved."))
            }
        }
        return lines
    }
    /// Left out on purpose: the named rules, then what this folder holds of each.
    static func exclusionLines(_ walk: BackendCloudBootFilesDisk.Walk) -> [String] {
        var lines = CloudBootFilesRules.exclusions
        for code in walk.excluded.keys.sorted() {
            let number = walk.excluded[code] ?? 0
            switch code {
            case "link": lines.append(count(number, "linked item stays on this Mac.", "linked items stay on this Mac."))
            case "too-large": lines.append(count(number, "file larger than 1 MB stays on this Mac.", "files larger than 1 MB stay on this Mac."))
            case "not-text": lines.append(count(number, "file that is not text stays on this Mac.", "files that are not text stay on this Mac."))
            case "hidden": lines.append(count(number, "hidden item stays on this Mac.", "hidden items stay on this Mac."))
            case "never": lines.append(count(number, "settings, hooks or sign-in item stays on this Mac.", "settings, hooks or sign-in items stay on this Mac."))
            case "rebuildable": lines.append(count(number, "folder of installed packages stays on this Mac.", "folders of installed packages stay on this Mac."))
            case "secret": lines.append(count(number, "private instruction file travels with saved passwords.", "private instruction files travel with saved passwords."))
            default: break
            }
        }
        return lines
    }

    /// What travels (counted), what is left out on purpose (named), what waits and why: one line per place, plus
    /// one line for files whose place is not on this Mac.
    public func coverage() async throws -> [CloudCoverage] {
        var out: [CloudCoverage] = []
        // Events already on their way count before a kept answer is used.
        watch?.flush()
        for id in order {
            guard let place = places[id] else { continue }
            func add(items: Int, bytes: Int64, gaps found: [String], exclusions: [String]) throws {
                let gaps = try found + waitLines(id)
                out.append(CloudCoverage(sourceId: Self.coverageId(id), inventoryRow: CloudBootFilesFormat.inventoryRow, complete: gaps.isEmpty,
                                         items: items, bytes: bytes, blockedReasons: gaps, exclusions: exclusions))
            }
            if let held = keptCount(place) { try add(items: held.items, bytes: held.bytes, gaps: held.gaps, exclusions: held.exclusions); continue }
            let moves = watch?.moves(id)
            coverageWalks += 1
            var walk = look(place.root, place.kind, skipSetup: settingsManaged)
            var info = stat()
            if place.optional, lstat(place.root.path, &info) != 0, errno == ENOENT,
                CloudProjectFoldersRules.realFolder(place.root.deletingLastPathComponent()),
                FileManager.default.isReadableFile(atPath: place.root.deletingLastPathComponent().path),
                look(copy(id), place.kind).files.isEmpty {
                walk = .init()
            }
            keepCount(place, walk, moves: moves)
            try add(items: walk.files.count, bytes: walk.bytes, gaps: Self.gapLines(walk), exclusions: Self.exclusionLines(walk))
        }
        if let waiting = try notOnThisMac() { out.append(waiting) }
        return out
    }
}

/// The engine's snapshot, one record a page, ending with lane F's own coverage.
private actor BackendCloudBootFilesPages {
    private let owner: BackendCloudBootFiles
    private let cut: CloudSnapshotCut
    private var engine: BackendCloudBrainFiles?
    private var watermark: Int64 = 0
    private var rowid: Int64 = 0
    private var resource: BackendCloudBrainFilesResource?
    private var index = 0
    private var finished = false
    init(owner: BackendCloudBootFiles, cut: CloudSnapshotCut) { self.owner = owner; self.cut = cut }

    func next() async throws -> CloudDomainSnapshot? {
        guard !finished else { return nil }
        if engine == nil {
            let begun = try await owner.snapshotBegin()
            engine = begun.engine
            watermark = begun.watermark
        }
        guard let engine else { return nil }
        if resource == nil {
            guard let pair = try await engine.snapshotResource(after: rowid) else {
                finished = true
                let coverage = try await owner.coverage()
                return CloudDomainSnapshot(cut: CloudSnapshotCut(snapshotId: cut.snapshotId, at: cut.at,
                                                                 watermarks: ["files/" + CloudBootFilesFormat.inventoryRow: String(watermark)]),
                                           operations: [], files: [], coverage: coverage)
            }
            resource = pair.0
            rowid = pair.1
            index = 0
        }
        guard let current = resource else { return nil }
        let (operation, count) = try await engine.operation(current, index: index)
        index += 1
        if index >= count { resource = nil }
        return CloudDomainSnapshot(cut: cut, operations: [operation], files: [], coverage: [])
    }
}

// W8 reaches the retained kind's real writer, keeper and mark connection.
extension BackendCloudBootFiles: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
    public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
        let binding = arrivalWriter
        guard let access = binding.access else { throw ArrivalFailure.unavailable }
        guard access.kinds.contains(entry.kind) else { return nil }
        return try arrivalExclusion.withExclusive {
            try binding.withCommit { try arrivalFileCustody().item(entry, kind: Self.binKind) }
        }
    }
    public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
        await enter(); defer { leave() }
        guard let binding = arrivalJob, let access = binding.access else { throw ArrivalFailure.unavailable }
        try binding.withCommit {}
        return try BackendArrivalB1FileAuthority.withKeeperMutation(lease: lease, access: access) {
            try access.check()
            return try arrivalFileCustody().mark(entry)
        }
    }
    public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
        await enter(); defer { leave() }
        guard let binding = arrivalJob, let access = binding.access else { throw ArrivalFailure.unavailable }
        try binding.withCommit {}
        guard lease.account === access.account else { throw ArrivalFailure.identityMismatch }
        let answer = try arrivalFileCustody().perform(action, lease: lease, access: access)
        arrivalChanged()
        return answer
    }
}
