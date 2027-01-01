import Foundation
import Darwin
import TerminalDeckNativeCore


/// Admission state only. Bytes, originals, marks and receipts remain in the retained owner.
/// An ordinary actor job and G02 reserve the owner's SAME exclusion; they never nest it.
struct BackendCloudOrdinaryFileBinding: Sendable {
  let access: BackendArrivalB1FileAuthority.OwnerAccess?
  let fence: CloudArrivalWriteLifetime
  let files: BackendArrivalB1FileAuthority?
  let sources: [String: BackendArrivalB1FileAuthority.Binding]

  init(access: BackendArrivalB1FileAuthority.OwnerAccess? = nil,
    fence: CloudArrivalWriteLifetime = .init(), files: BackendArrivalB1FileAuthority? = nil,
    sources: [String: BackendArrivalB1FileAuthority.Binding] = [:]) {
    self.access = access; self.fence = fence; self.files = files; self.sources = sources
  }

  func withCommit<T>(_ operation: () throws -> T) throws -> T {
    if let access {
      if let secret = BackendArrivalW3Keys.mutationAuthority, secret.account !== access.account {
        throw ArrivalFailure.identityMismatch
      }
      return try BackendArrivalB1FileAuthority.withMutation(account: access.account, attachment: access.generation) {
        func commit() throws -> T {
          try BackendArrivalB1FileAuthority.withMutation(account: fence) {
            try access.check()
            return try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
          }
        }
        if let attachment = access.attachment {
          return try BackendArrivalB1FileAuthority.withMutation(account: attachment, operation: commit)
        }
        return try commit()
      }
    }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation {
      try BackendArrivalB1FileAuthority.withMutation(account: fence, operation: operation)
    }
  }

  func source(for destination: URL) throws -> String {
    let path = destination.standardizedFileURL.path
    let matches = sources.flatMap { id, binding in
      binding.roots.compactMap { root -> (String, Int)? in
        let registered = root.standardizedFileURL.path
        return path == registered || path.hasPrefix(registered + "/") ? (id, registered.utf8.count) : nil
      }
    }
    guard let depth = matches.map(\.1).max() else { throw ArrivalFailure.unavailable }
    let ids = Set(matches.filter { $0.1 == depth }.map(\.0))
    guard ids.count == 1, let id = ids.first else { throw ArrivalFailure.unavailable }
    return id
  }

  func register(exclusion: BackendArrivalB1FileAuthority.Exclusion) throws {
    guard let access, let files, !sources.isEmpty else { throw ArrivalFailure.unavailable }
    try withCommit {
      // Validate the entire handover before registering any source. IDs come from the real
      // registry/format owner; a path is used only to select an already registered binding.
      for binding in sources.values {
        guard binding.exclusion === exclusion, binding.account === access.account,
          !binding.roots.isEmpty else { throw ArrivalFailure.identityMismatch }
        try binding.check()
      }
      do {
        for id in sources.keys.sorted() {
          guard let binding = sources[id] else { throw ArrivalFailure.unavailable }
          let live = BackendArrivalB1FileAuthority.Binding(roots: binding.roots, exclusion: binding.exclusion,
            additionalExclusions: binding.additionalExclusions, account: binding.account, attachment: binding.attachment,
            check: {
              try fence.check()
              try access.generation.check()
              try access.attachment?.check()
              try binding.check()
            })
          try files.registerArrivalOwner(sourceId: id, binding: live)
        }
      } catch {
        // G02 exposes no batch/unregister API. A failed partial handover is inert even
        // if the registry has already accepted an earlier source from this handover.
        fence.invalidate()
        throw error
      }
    }
  }
}

/// The ordinary Data writer reuses W1's descriptor-relative filesystem primitives.
/// It accepts no archive, portable identity or keeper state; the caller retains losers first.
enum BackendCloudOrdinaryFileDisk {
  typealias Directory = BackendArrivalW1Projects.Files.Directory

  static func write(root: URL, relative: String, bytes: Data, expecting: String?, modified: Int64?, mode requestedMode: UInt16? = nil) throws {
    let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard !parts.isEmpty, parts.allSatisfy(PortablePath.validSegment), let name = parts.last else {
      throw ArrivalReceiveFailure.unsafePath
    }
    let top = try Directory(root, create: false)
    let parent = try top.child(Array(parts.dropLast()), create: true)
    guard try parent.existingHash(name) == expecting else { throw CloudFailure.versionChanged }
    var mode: UInt16 = 0o644
    if expecting != nil {
      let old = try parent.file(name, flags: O_RDONLY)
      defer { Darwin.close(old) }
      var info = stat()
      guard fstat(old, &info) == 0 else { throw ArrivalReceiveFailure.diskIO }
      mode = UInt16(info.st_mode & 0o777)
    }
    if let requestedMode { mode = requestedMode }
    let temporary = ".td-ordinary-" + UUID().uuidString.lowercased()
    let staged = try parent.file(temporary, flags: O_CREAT | O_EXCL | O_RDWR)
    var canUnlink = true
    defer {
      Darwin.close(staged)
      if canUnlink { unlinkat(parent.fd, temporary, 0) }
    }
    try Directory.write(staged, offset: 0, bytes: bytes)
    if let modified { try Directory.metadata(staged, mode: mode, modified: modified) }
    else if fchmod(staged, mode_t(mode)) != 0 { throw ArrivalReceiveFailure.diskIO }
    try Directory.sync(staged)
    let expected = CloudSyncBytes.hash(bytes)
    let prepared = try Directory.digest(staged)
    guard prepared.hash == expected, prepared.bytes == Int64(bytes.count) else { throw CloudFailure.checksumMismatch }
    if let expecting {
      guard renameatx_np(parent.fd, temporary, parent.fd, name, UInt32(RENAME_SWAP)) == 0 else {
        throw ArrivalReceiveFailure.diskIO
      }
      canUnlink = false
      if (try? parent.hash(temporary)) != expecting {
        // Keep both names if rollback itself fails; unknown displaced bytes must never be
        // removed by cleanup. A receipt is withheld in either failure case.
        if renameatx_np(parent.fd, temporary, parent.fd, name, UInt32(RENAME_SWAP)) == 0 { canUnlink = true }
        try Directory.sync(parent.fd)
        throw CloudFailure.versionChanged
      }
      canUnlink = true
    } else {
      guard linkat(parent.fd, temporary, parent.fd, name, 0) == 0 else { throw CloudFailure.versionChanged }
      // The temporary hard name must go before independent readback rejects multiply linked files.
      guard unlinkat(parent.fd, temporary, 0) == 0 else { throw ArrivalReceiveFailure.diskIO }
    }
    if canUnlink, expecting != nil {
      guard unlinkat(parent.fd, temporary, 0) == 0 else { throw ArrivalReceiveFailure.diskIO }
    }
    try Directory.sync(parent.fd)
    guard try parent.hash(name) == expected else { throw CloudFailure.checksumMismatch }
  }
}

/// Only the root's absence is reported. Individual missing files are persistent local marks, never questions.
public struct CloudFolderAnswer: Sendable, Equatable {
    public let folderMissing: Bool
    public init(folderMissing: Bool) { self.folderMissing = folderMissing }
}

/// One file in the Cloud folder's Bin on this Mac (30 days), or one of its earlier versions. Names and dates only on screen.
public struct CloudFolderKept: Sendable, Equatable {
    public let path: String
    public let name: String
    public let place: String?
    public let at: Int64
    /// Device id of the Mac that made it (the page shows the Mac's name).
    public let device: String
    public let bytes: Int64
    public let keptUntil: Int64
    /// Never shown: which kept content this is.
    public let sha256: String
    public init(path: String, name: String, place: String?, at: Int64, device: String, bytes: Int64, keptUntil: Int64, sha256: String) {
        self.path = path; self.name = name; self.place = place; self.at = at; self.device = device; self.bytes = bytes
        self.keptUntil = keptUntil; self.sha256 = sha256
    }
}

/// Lane L3, slice 1: the Cloud folder (`~/Terminal Deck Cloud`) as records of the file engine (row I24, domain
/// `cloud-folder`).
///
/// Like instruction files (lane F), the engine is NEVER given his folder: it works on this Mac's private copy
/// (`<state>/copy`, APFS clones, so it costs no disk space for files that did not change). Everything between his folder
/// and the copy goes through this actor, one file at a time, by three fingerprints: the file in the folder, the copy,
/// and the bytes both last agreed on (`folder_base`).
///
///     folder --(rules; quiet 3 s; at most once a minute per busy file; removals: explicit intent or witnessed AI only)--> copy --engine--> Cloud
///     Cloud --engine (refusals first)--> copy --(the one rule; older bytes kept 30 days; removals to the Bin)--> folder
///
/// The safety law (memory seat, 14 Nov), for his files:
/// - Nothing in the folder is overwritten or removed by sync without a way back: the bytes replaced go to the 30-day
///   keeper (versions) and removed files to its Bin, BEFORE the folder is touched, and a safety copy of the folder is
///   made before the first such change on this Mac.
/// - Two different files with one name: the newer is used (Cloud revision order: a version made on top of another always
///   wins; two made apart: the later time, rule J first), the other is kept as a version he can open.
/// - By-hand disappearance is local-only. Explicit and witnessed AI removals travel, with no question or limit.
///   Arriving removals apply over the exact version removed, after keeper and safety copies.
/// - A Mac that joins sends nothing of its own until it has read the Cloud (`markCloudRead`), and the whole kind sends
///   nothing until every Mac of the account understands it (`everyMacUnderstands`), so an older build is never sent a
///   record it cannot take.
public actor BackendCloudFolder {
    public nonisolated let inventoryRows: [String]
    /// Lane L3 slice 2: which kind this owner carries (`.cloudFolder`, or `.artifacts` over the app's artifacts store).
    public nonisolated let profile: CloudFileKind
    /// His folder on this Mac (for artifacts: the app's own store of them).
    public nonisolated let folder: URL
    /// Where its paths live: `folder` alone, or many project folders (`CloudFileKind.projectFolders`).
    public nonisolated let roots: CloudFolderRoots
    let deviceId: String
    let stateRoot: URL
    let versionsRoot: URL
    let now: @Sendable () -> Int64
    /// The gate: every Mac of the account announced it understands Cloud folder records. Tests pass `{ true }`.
    private var everyMacUnderstands: @Sendable () async -> Bool
    /// Review 14 Nov (point 8): the names of the Macs that have not announced it yet (said on the page while closed).
    private var whoWaits: @Sendable () async -> [String] = { [] }
    /// Review 14 Nov (cost): the account's room left, as the service answered (`/state` budget `bytesLeft`); nil = not known.
    private var roomLeft: @Sendable () async -> Int64? = { nil }
    /// Review 14 Nov (cost): free space on this Mac's disk; nil = not known.
    let freeDisk: @Sendable () -> Int64?
    /// Only maintenance rewrites use this second reading; ordinary staging keeps its existing capacity rule.
    let reallyFreeDisk: @Sendable (URL) -> Int64?
    /// Review 14 Nov (point 9): a Mac's name by device id (for "plan (from MacBook Pro).md"); nil = not known.
    private var macName: @Sendable (String) async -> String? = { _ in nil }
    /// The account's room left was below the floor at the last look: this kind sends nothing.
    private var deleteRuleOpen: @Sendable () async -> Bool = { false }
    private var witness = CloudDeleteWitnessSlot.shared
    /// Review 15 Nov (MUST 4): has a device announced the delete rule? Until it is set, every device has (the safe reading:
    /// an arriving removal without its about-record keeps the file).
    var deleteRuleAnnounced: @Sendable (String) async -> Bool = { _ in true }
    /// One `CloudDeleteState` per owner (its tables are made once, not at every file of every look).
    var deleteStateMade: CloudDeleteState?
    /// Tests only: a named point of a removal where a crash is simulated by throwing.
    var crashPointForTests: (@Sendable (String) throws -> Void)?
    func setCrashPointForTests(_ hook: (@Sendable (String) throws -> Void)?) { crashPointForTests = hook }
    public func setDeleteRuleGate(_ gate: @escaping @Sendable () async -> Bool) { deleteRuleOpen = gate }
    public func setDeleteRuleAnnounced(_ read: @escaping @Sendable (String) async -> Bool) { deleteRuleAnnounced = read }
    func setDeleteWitness(_ slot: CloudDeleteWitnessSlot) { witness = slot }
    private var roomLow = false
    /// Lane L3 slice 2: the ONE daily budget shared by the file kinds of this Mac; nil = this owner's own count (slice 1).
    private var dayBudget: CloudDayBudget?
    /// Tests only: runs between reading a file's bytes and reading its size and time again (a writer still at work).
    var afterReadForTests: (@Sendable (String) -> Void)?
    func setAfterReadForTests(_ hook: (@Sendable (String) -> Void)?) { afterReadForTests = hook }
    var pump: BackendCloudBrainFilesPump?
    var outbox: (any CloudOutboxPort)?
    var subjectHash: String?
    private var built: BackendCloudBrainFiles?
    private var opened: BackendCloudBrainFilesDatabase?
    private var keeperMade: BackendCloudVersionKeeper?
    /// 13 Dec: this owner already set a damaged state folder aside once (`openStartingFreshIfDamaged`).
    private var startedFresh = false
    private var knownRecoveryBoundary: BackendCloudStateAside.Boundary?
    private let joinedAt: Int64
    var projectBacklogWaits: (@Sendable (CloudSequence?) async -> Bool?)?
    var projectHistoryFailed: Set<String> = []
    func setProjectBacklogWaits(_ read: @escaping @Sendable (CloudSequence?) async -> Bool?) { projectBacklogWaits = read }
    private var projectFiles: Bool { profile.domain == CloudFileKind.projectFolders.domain }
    /// Old removals belong to history, not to files already present when this Mac joined.
    /// Persist once so reopening never turns a delayed old removal into a fresh one.
    private func projectHistoryBoundary() throws -> Int64? {
        guard projectFiles else { return nil }
        // Open the state before looking beside it; a brand-new state has no parent directory yet.
        let saved = try control("projectHistoryBoundary")
        // A recovered owner already has an authoritative boundary. Joining again must not extend it.
        // Do not cache recovery here: its first incoming check must still notice unreadable state.
        switch BackendCloudStateAside.boundary(stateRoot) {
        case .before(let cutoff): return cutoff
        case .unreadable: throw CloudFailure.unavailable
        case .ordinary: break
        }
        if let saved, let at = Int64(saved) { return at }
        // fix9 C12: only a first join sets the boundary. A Mac that read the Cloud under an earlier build joined long
        // ago: removals made while it was closed are ordinary ones (applied over their exact parent bytes, into the Bin).
        if try hasReadCloud() { return nil }
        try setControl("projectHistoryBoundary", String(joinedAt))
        return joinedAt
    }
    private func recoveryBoundary() -> BackendCloudStateAside.Boundary {
        if let knownRecoveryBoundary { return knownRecoveryBoundary }
        let boundary = BackendCloudStateAside.boundary(stateRoot)
        if boundary != .unreadable { knownRecoveryBoundary = boundary }
        return boundary
    }
    /// Until the boundary is readable, use the recovery rules and leave placement waiting.
    func startedFreshHere() -> Bool { recoveryBoundary() != .ordinary }
    // MARK: After a fresh start (15 Dec 2026; notes/review-20261212/final2/SYNC-WRITES.md, part 11)
    //
    // This kind's state was set aside on this Mac, so this owner no longer knows which files he deleted or moved here. The
    // Cloud still holds what the other Macs sent before that day (MacBook: 26,000 packs of the Mac mini, up to 25 Nov).
    // 1. Until every Mac of the account understands this kind (what its own sends wait for), and while the disk is low, those
    //    packs stay in the Cloud: not fetched, not written, not lost.
    // 2. Later they never write by themselves either. A file that is not here is listed as "Not on this Mac" with Bring back,
    //    a newer file of his is never replaced, and a removal never takes a file from his folder.
    // What the other Macs send after that day is not touched by rule 2.

    /// Below this, a Mac that started fresh takes no more of this kind: the old packs alone could fill a small disk.
    static let freshStartFreeBytes: Int64 = 15_000_000_000
    enum ArrivalHold: Equatable { case macs([String]), disk }
    private(set) var arrivalHold: ArrivalHold?
    private var arrivalHoldSaid: String?
    private var arrivalsCheckedAt: Int64?
    /// True while nothing of this kind may come in. Asks again at most once a minute, or at once (`now`).
    @discardableResult public func arrivalsWait(now asked: Bool = false) async -> Bool {
        guard startedFreshHere(), let outbox else { return false }
        let t = now()
        if !asked, let last = arrivalsCheckedAt, t >= last, t - last < 60_000 { return arrivalHold != nil }
        arrivalsCheckedAt = t
        var next: ArrivalHold?
        if !(await everyMacUnderstands()) { next = .macs(await whoWaits()) }
        else if let free = freeDisk(), free < Self.freshStartFreeBytes { next = .disk }
        // Told every time it is asked: a sync core made anew does not know it.
        if next != nil { await outbox.hold(domains: [profile.domain]) } else { await outbox.takeAgain(domains: [profile.domain]) }
        let said: String?
        switch next {
        case .macs?: said = "every Mac has updated"
        case .disk?: said = "this Mac has 15 GB free"
        case nil: said = nil
        }
        if said != arrivalHoldSaid {
            CloudSyncDiagnostics.shared.info(profile.label + (said.map { ": its state started fresh on this Mac, so what the other Macs sent stays in the Cloud until " + $0 }
                ?? ": files from the other Macs come in again"))
        }
        arrivalHold = next; arrivalHoldSaid = said
        return next != nil
    }
    /// One such record (a file comes in many; asked once per pack). True when it is only listed: this Mac has no file there, and
    /// cannot know whether he deleted it. Only a file that may be replaced is read.
    private func onlyListed(_ path: String, hash: String, createdAt: Int64) throws -> Bool {
        // A place that is marked is never written by an arrival; as a waiting one it would only take the others' turn.
        if let mark = try deleteState().mark(at: path) { return mark.mark == .notOnThisMac }
        guard roots.locate(path) != nil else { return false }
        let known = try base(path), stamp = CloudFolderDisk.stamp(roots, path)
        if CloudFolderDisk.caseClash(roots, path) || (known == nil && stamp == nil && CloudFolderDisk.read(roots, path) == .absent) {
            try deleteState().putMark(.init(place: path, mark: .notOnThisMac, at: now()))
            return true
        }
        // His file equals a version this owner read only now; that says nothing about which is newer. Let the times decide.
        if let known, known.hash != hash, let stamp, stamp.modified > createdAt,
           case .file(let bytes) = CloudFolderDisk.read(roots, path), BackendCloudBrainMemoryHash.bytes(bytes) == known.hash { try setBase(path, nil) }
        return false
    }
    /// Places that still wait to be written (`folder_arrived`) and came from before the fresh start (`folder_arrived_old`): the
    /// pack's time is known only when it arrives, and the file may go meanwhile. Rows an earlier build left half-way did not say
    /// which they are, or used a rounded boundary: on the first use by this build they all count as old.
    private var leftRowsNoted = false
    private func noteRowsLeftByAnEarlierBuild() throws {
        guard !leftRowsNoted, startedFreshHere() else { return }
        if try control("recoveryBoundaryApplied") == nil {
            let db = try state()
            try db.transaction {
                try db.run("INSERT OR IGNORE INTO folder_arrived_old(path) SELECT path FROM folder_arrived", [])
                try setControl("recoveryBoundaryApplied", "1")
            }
        }
        leftRowsNoted = true
    }
    private func noteArrived(_ path: String, old: Bool) throws {
        if try deleteState().mark(at: path)?.mark == .notOnThisMac {
            try dropArrived(path)
            return
        }
        let db = try state()
        try db.transaction {
            try db.run("INSERT OR IGNORE INTO folder_arrived(path) VALUES (?)", [.text(path)])
            // Keep an older arrival's protection if we could not yet check for a local absence.
            if old { try db.run("INSERT OR IGNORE INTO folder_arrived_old(path) VALUES (?)", [.text(path)]) }
        }
    }
    private func dropArrived(_ path: String) throws {
        let db = try state()
        try db.transaction {
            try db.run("DELETE FROM folder_arrived WHERE path=?", [.text(path)])
            try db.run("DELETE FROM folder_arrived_old WHERE path=?", [.text(path)])
            try db.run("DELETE FROM folder_arrived_versions WHERE path=?", [.text(path)])
            try setControl("caseClashBeside:" + path, nil)
            try setControl("rejoinCloud:" + path, nil)
        }
    }
    private func arrivedOld(_ path: String) throws -> Bool {
        guard startedFreshHere() else { return false }
        return try state().first("SELECT 1 FROM folder_arrived_old WHERE path=?", [.text(path)]) != nil
    }
    public nonisolated let arrivalLocks: BackendArrivalB1FileAuthority.Locks
    public nonisolated let arrivalExclusion = BackendArrivalB1FileAuthority.Exclusion()
    private var arrivalFileAccess: BackendArrivalB1FileAuthority.OwnerAccess?
    private var arrivalWriter = BackendCloudOrdinaryFileBinding()
    private var arrivalJob: BackendCloudOrdinaryFileBinding?
    private var arrivalJobRoots: [String: URL]?
    public func arrivalBindFiles(_ access: BackendArrivalB1FileAuthority.OwnerAccess) throws {
        try installArrivalWriter(.init(access: access))
    }
    /// The G02 supplier hands over its real current registry/session/root bindings.
    /// The compatible access-only overload remains available to old compositions.
    public func arrivalBindFiles(_ access: BackendArrivalB1FileAuthority.OwnerAccess,
        files: BackendArrivalB1FileAuthority, sources: [String: BackendArrivalB1FileAuthority.Binding]) throws {
        let expected = roots.single.map { [$0] } ?? Array(roots.all.values)
        let registered = sources.values.flatMap(\.roots)
        guard !expected.isEmpty, Set(expected.map { $0.standardizedFileURL }) == Set(registered.map { $0.standardizedFileURL }) else {
            throw ArrivalReceiveFailure.unsafePath
        }
        let next = BackendCloudOrdinaryFileBinding(access: access, files: files, sources: sources)
        try next.register(exclusion: arrivalExclusion)
        try installArrivalWriter(next)
    }
    func arrivalOrdinaryBinding() -> BackendCloudOrdinaryFileBinding { arrivalWriter }
    private func installArrivalWriter(_ next: BackendCloudOrdinaryFileBinding) throws {
        try next.withCommit {}
        arrivalWriter.fence.invalidate()
        arrivalWriter = next; arrivalFileAccess = next.access
    }
    func ordinaryBindingSnapshot() -> BackendCloudOrdinaryFileBinding { arrivalWriter }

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
    private var watcher: DeckMemoryWatcher?
    private var looper: Task<Void, Never>?
    /// Something changed in the folder since the last look (file events), or work waits (quiet time).
    private var dirty = true
    private var lastFullLook: Int64 = 0
    /// Sync now: busy files go at once.
    private var hurry = false

    static let sourceId = "folder"
    /// 0.23.6: the shortest time between two whole looks at project folders (see `lookIfDue`).
    static let manyRootsLookGap: Int64 = 60_000
    /// 25 Dec: the same while the upload queue is full of project files. A look (72,000 files, about 15 s of work) can then
    /// only find what waits behind that queue anyway, so it comes as often as with no change at all. "Sync now" looks at once.
    static let fullQueueLookGap: Int64 = 300_000
    /// s65 (28 Dec: a fifth of a night's processor went into these looks): AI sessions change files in his projects all day,
    /// so a look was due every minute, whatever it cost. Now it also waits twelve times as long as the last one took (about
    /// a twelfth of one core at most), never longer than with no change at all (5 minutes). "Sync now" looks at once.
    static func manyRootsGap(queueFull: Bool, took: Int64) -> Int64 {
        queueFull ? fullQueueLookGap : min(fullQueueLookGap, max(manyRootsLookGap, took * 12))
    }
    /// How long the last timed look took, on this Mac's own steady clock (never the service's).
    private var lastLookTook: Int64 = 0
    /// s65: the files the last look found, and when. "Seen at" is asked only for a file that went away
    /// (`removals`), so the look writes the files that are gone since, with that time, and the new and changed ones; before, it wrote all 72,000 rows
    /// every minute. All of them are still written at the first look after a start and every `presenceGap`, so a stop of
    /// the app loses at most that much.
    private var lastSeenHere: (at: Int64, files: [String: CloudFolderWalk.Entry])?
    private var presenceWrittenAt: Int64?
    static let presenceGap: Int64 = 600_000
    private(set) var presenceRowsWritten = 0
    /// d24 perf: every look ended by comparing this Mac's whole private copy with the engine's records (60,000 files a minute
    /// while his projects change). Only this owner writes the copy, through `ordinaryWrite` and `ordinaryDisk`: the paths
    /// they wrote or removed are noted here and only those are compared. The whole copy is still compared at the first look
    /// after a start (a crash may have come between the write and the compare), at "Sync now", and every `copyLookGap`.
    private var copyTouched: Set<String> = []
    private var copyLookedAt: Int64?
    static let copyLookGap: Int64 = 600_000
    /// Tests: how many looks compared the whole copy.
    private(set) var copyLooks = 0
    private func compareCopy(_ engine: BackendCloudBrainFiles) async throws {
        let t = now(), touched = copyTouched
        // He changed only the capitals of a name: the copy keeps the old spelling, which only the whole compare finds.
        let whole = hurry || touched.count > 2_000 || (copyLookedAt.map { t < $0 || t - $0 >= Self.copyLookGap } ?? true)
            || CloudFolderDisk.otherSpelling(copyRoot, touched)
        guard whole || !touched.isEmpty else { return }
        copyTouched = []
        do {
            while try await engine.reconcile(sourceId: profile.sourceId, paths: whole ? nil : Array(touched), limit: 4096).remaining {}
        } catch { copyTouched.formUnion(touched); throw error }
        if whole { copyLookedAt = t; copyLooks += 1 }
    }
    /// 0.23.6: a file's "seen at" in the look, keeping the newer time when the file was recorded meanwhile.
    static let presenceUpsert = "INSERT INTO folder_presence(path,at) VALUES (?,?) ON CONFLICT(path) DO UPDATE SET at=max(at,excluded.at)"
    static let seenUpsert = """
        INSERT INTO folder_seen(path,bytes,modified,changed_at,sent_at,streak) VALUES (?,?,?,?,0,0)
        ON CONFLICT(path) DO UPDATE SET bytes=excluded.bytes,modified=excluded.modified,changed_at=excluded.changed_at
        """
    static let dayUpsert = """
        INSERT INTO folder_day(path,day,count) VALUES (?,?,1)
        ON CONFLICT(path) DO UPDATE SET count=CASE WHEN day=excluded.day THEN count+1 ELSE 1 END, day=excluded.day
        """
    /// The keeper's kind for this folder's versions and Bin (`BackendCloudContents.Kind.cloudFolder`).
    public static let kind = "cloudFolder"
    public static let engineRefusal = "Refused: the record does not match its own description."
    public static let notCarried = "Refused: this file does not travel in the Cloud folder."
    public static let diskLowRefusal = "Waiting: this Mac has less than 2 GB free. It is tried again later."

    /// - `folder`: his Cloud folder (`CloudFolderFormat.defaultFolder()`; a scratch folder in tests).
    /// - `stateRoot`: this identity's Cloud folder state (`<cloud>/<subject>/cloud-folder`), never inside `folder`.
    /// - `now`: the sync core's service clock, falling back to this Mac's clock.
    public init(deviceId: String, folder: URL, stateRoot: URL, versionsRoot: URL? = nil, kind: CloudFileKind = .cloudFolder, roots: CloudFolderRoots? = nil,
                everyMacUnderstands: @escaping @Sendable () async -> Bool,
                freeDisk: (@Sendable () -> Int64?)? = nil,
                now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
                arrivalLocks: BackendArrivalB1FileAuthority.Locks = .init(),
                reallyFreeDisk: @escaping @Sendable (URL) -> Int64? = CloudSyncStaging.volumeReallyFreeBytes) throws {
        guard UUID(uuidString: deviceId) != nil, folder.isFileURL, stateRoot.isFileURL else { throw CloudFailure.invalidRequest }
        let state = stateRoot.standardizedFileURL.path, mine = folder.standardizedFileURL.path
        guard state != mine, !state.hasPrefix(mine + "/"), !mine.hasPrefix(state + "/") else { throw CloudFailure.unsafeConfiguration }
        self.deviceId = deviceId.lowercased(); self.folder = folder.standardizedFileURL; self.stateRoot = stateRoot.standardizedFileURL
        self.roots = roots ?? CloudFolderRoots(single: folder.standardizedFileURL)
        self.versionsRoot = versionsRoot ?? BackendCloudVersionKeeper.root(besideStateRoot: stateRoot)
        self.everyMacUnderstands = everyMacUnderstands; self.now = now; self.arrivalLocks = arrivalLocks
        self.joinedAt = now()
        self.profile = kind; self.inventoryRows = [kind.inventoryRow]
        let near = stateRoot
        self.freeDisk = freeDisk ?? { Self.freeBytes(near: near) }
        self.reallyFreeDisk = reallyFreeDisk
    }
    public func setEveryMacUnderstands(_ check: @escaping @Sendable () async -> Bool) { everyMacUnderstands = check }
    public func setWhoWaits(_ names: @escaping @Sendable () async -> [String]) { whoWaits = names }
    public func setRoomLeft(_ read: @escaping @Sendable () async -> Int64?) { roomLeft = read }
    public func setMacName(_ read: @escaping @Sendable (String) async -> String?) { macName = read }
    public func setDayBudget(_ budget: CloudDayBudget?) { dayBudget = budget }
    /// Idle load (31 Dec): every owner of files asks this at every look (10 s), and macOS works out each answer anew (what
    /// it could clear counts too). With plenty of room an answer counts for half a minute; near the floor it is asked anew.
    private static let freeAnswers = FreeAnswers()
    private final class FreeAnswers: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [String: (bytes: Int64, at: TimeInterval)] = [:]
        func answer(_ path: String, at: TimeInterval) -> Int64? {
            lock.withLock { held[path].flatMap { at >= $0.at && at - $0.at < 30 && $0.bytes > 10_000_000_000 ? $0.bytes : nil } }
        }
        func keep(_ path: String, _ bytes: Int64, at: TimeInterval) { lock.withLock { held[path] = (bytes, at) } }
    }
    static func freeBytes(near: URL) -> Int64? {
        let at = ProcessInfo.processInfo.systemUptime
        if let known = freeAnswers.answer(near.path, at: at) { return known }
        let bytes = askFreeBytes(near: near)
        if let bytes { freeAnswers.keep(near.path, bytes, at: at) }
        return bytes
    }
    /// Free bytes on the disk that holds `near` (or its nearest existing folder above it).
    private static func askFreeBytes(near: URL) -> Int64? {
        var at = near.standardizedFileURL
        while !FileManager.default.fileExists(atPath: at.path), at.path != "/" { at = at.deletingLastPathComponent() }
        return (try? at.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: One job at a time

    private func enterQueue() async {
        if busy {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in waiters.append(continuation) }
        } else { busy = true; jobs.began() }
    }
    private func leaveQueue() {
        if waiters.isEmpty { busy = false; jobs.ended() } else { waiters.removeFirst().resume() }
    }
    /// d24: the same "a job runs" for the sync core, which must not wait for a look of minutes with a pack in its hand.
    nonisolated let jobs = CloudOwnerJobGate()
    func enter() async {
        await enterQueue()
        arrivalJob = arrivalWriter
        arrivalJobRoots = roots.all
        await arrivalExclusion.enterOrdinary()
    }
    func leave() {
        arrivalJob = nil; arrivalJobRoots = nil
        arrivalExclusion.left()
        leaveQueue()
    }

    /// Compound edits share the same owner job as normal refresh/apply/storeWrite paths.
    public func withArrivalFileEdit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        await enter(); defer { leave() }
        return try await operation()
    }

    public func withArrivalFileEdit<T: Sendable>(_ operation: @Sendable (isolated BackendCloudFolder) async throws -> T) async throws -> T {
        await enter(); defer { leave() }
        return try await operation(self)
    }

    /// Called only while this actor's ordinary exclusion is held, or by a synchronous
    /// withExclusive caller. A mapping/account change during an await cannot bless old bytes.
    func withOrdinaryFileCommit<T>(at destination: URL, privateCopy: Bool = false, operation: () throws -> T) throws -> T {
        let binding = arrivalJob ?? arrivalWriter
        // The private copy is this owner's own store, never a registered G02 destination.
        let source: String? = try privateCopy ? nil : binding.files.map { _ in try binding.source(for: destination) }
        let registered = source.flatMap { binding.sources[$0] }
        // Writer class, not arrival class: a G02 arrival reservation on this root excludes it,
        // while two ordinary owners never shut each other out machine-wide.
        let reservation = try arrivalLocks.reserve([destination], arrival: false)
        return try withExtendedLifetime(reservation) {
            try binding.withCommit {
                if let expected = arrivalJobRoots, expected != roots.all { throw CloudFailure.versionChanged }
                try registered?.check()
                return try operation()
            }
        }
    }

    /// G61 owns the historical body and replay journal. This caller never opens the Bin or
    /// writes that keeper's private tables, and acquires no ordinary gate around its await.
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
            dirty = true; arrivalChanged()
        }
        return receipt
    }

    private func ordinaryWrite(_ path: String, bytes: Data, expecting: String?, cloneFrom: URL? = nil,
        mirror: Bool = false, expectedMark: CloudDeleteMark? = nil, permission: CloudProjectFoldersRules.LocalPathPermission? = nil) throws {
        guard let destination = CloudFolderDisk.url(roots, path), let place = roots.locate(path) else {
            throw CloudFailure.unavailable
        }
        if mirror { copyTouched.insert(path) }
        try withOrdinaryFileCommit(at: destination) {
            guard permission?.isCurrent(path, in: roots) != false else { throw CloudFailure.versionChanged }
            if arrivalFileAccess != nil, try deleteState().mark(at: path) != expectedMark { throw CloudFailure.versionChanged }
            if (arrivalJob ?? arrivalWriter).files != nil {
                try BackendCloudOrdinaryFileDisk.write(root: mirror ? copyRoot : place.root,
                    relative: mirror ? path : place.relative, bytes: bytes, expecting: expecting, modified: nil)
            } else if mirror { try CloudFolderDisk.write(copyRoot, path, bytes: bytes, expecting: expecting, cloneFrom: cloneFrom) }
            else { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: expecting, cloneFrom: cloneFrom) }
        }
    }

    /// Bin, removal, restore and migration writes of this owner: the same G02 admission and final
    /// fence as ordinaryWrite. The delete flow owns its marks; `unmarked` re-checks only a
    /// caller that required no mark before its await.
    private func ordinaryDisk(_ path: String, mirror: Bool, unmarked: Bool = false, _ body: () throws -> Void) throws {
        if mirror { copyTouched.insert(path) }
        if let destination = CloudFolderDisk.url(roots, path) {
            try withOrdinaryFileCommit(at: destination) {
                if unmarked, try deleteState().mark(at: path) != nil { throw CloudFailure.versionChanged }
                try body()
            }
        } else if mirror {
            try withOrdinaryFileCommit(at: copyRoot.appendingPathComponent(path), privateCopy: true) {
                if unmarked, try deleteState().mark(at: path) != nil { throw CloudFailure.versionChanged }
                try body()
            }
        } else { throw CloudFailure.unavailable }
    }

    public func arrivalFileCustody() throws -> BackendArrivalB1FileAuthority.Custody {
        try BackendArrivalB1FileAuthority.Custody(keeper: keeper(), database: state(), marks: deleteState(),
            kind: profile.keeperKind, device: deviceId, now: now, locks: arrivalLocks, routeKind: profile.keeperKind)
    }

    // MARK: State

    static let schema = """
        CREATE TABLE IF NOT EXISTS folder_history(path TEXT PRIMARY KEY, operation BLOB NOT NULL, signer TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_history_old(path TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS folder_history_order(path TEXT NOT NULL, version TEXT NOT NULL, sequence INTEGER NOT NULL, place INTEGER NOT NULL,
            signer TEXT NOT NULL, listed INTEGER NOT NULL, old INTEGER NOT NULL, PRIMARY KEY(path,version));
        CREATE TABLE IF NOT EXISTS folder_current_project_heads(path TEXT PRIMARY KEY, version TEXT NOT NULL, at INTEGER NOT NULL, origin TEXT NOT NULL, signer TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_base(path TEXT PRIMARY KEY, hash TEXT NOT NULL, bytes INTEGER NOT NULL, modified INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_seen(path TEXT PRIMARY KEY, bytes INTEGER NOT NULL, modified INTEGER NOT NULL, changed_at INTEGER NOT NULL,
            sent_at INTEGER NOT NULL DEFAULT 0, streak INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS folder_gone(path TEXT PRIMARY KEY, since INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_lines(path TEXT PRIMARY KEY, device TEXT NOT NULL, kept_until INTEGER NOT NULL, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_control(key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_arrived(path TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS folder_arrived_old(path TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS folder_arrived_versions(path TEXT NOT NULL, version TEXT NOT NULL, hash TEXT NOT NULL,
            origin TEXT NOT NULL, at INTEGER NOT NULL, case_clash INTEGER NOT NULL, PRIMARY KEY(path,version));
        CREATE TABLE IF NOT EXISTS folder_presence(path TEXT PRIMARY KEY, at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_placed(path TEXT PRIMARY KEY, hash TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS folder_day(path TEXT PRIMARY KEY, day INTEGER NOT NULL, count INTEGER NOT NULL);
        """
    func state() throws -> BackendCloudBrainFilesDatabase {
        if let opened { return opened }
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = try BackendCloudBrainFilesDatabase(path: stateRoot.appendingPathComponent("folder.db").path, engineTables: false)
        try db.exec(Self.schema)
        // 31 Dec: the disk's change time at which these agreed bytes were last read and found right (0: not yet).
        if try !db.rows("PRAGMA table_info(folder_base)").contains(where: { $0.text(1) == "changed" }) {
            try db.exec("ALTER TABLE folder_base ADD COLUMN changed INTEGER NOT NULL DEFAULT 0")
        }
        try CloudFileDeleteRecords.create(in: db)
        try forgetPlacedElsewhere(roots.all, in: db)
        opened = db
        return db
    }
    /// What sync placed in a project's former folder says nothing about another folder of his. 31 Dec: also for a project
    /// that was pointed elsewhere while the app was closed: where each project's records were last kept is written down.
    /// A project that is not on this Mac now keeps its line, so it is judged when it comes back.
    private func forgetPlacedElsewhere(_ now: [String: URL], in db: BackendCloudBrainFilesDatabase) throws {
        guard !now.isEmpty else { return }
        let known = Dictionary(try db.rows("SELECT key,value FROM folder_control WHERE key>='root:' AND key<'root;'").map { ($0.text(0), $0.text(1)) },
                               uniquingKeysWith: { first, _ in first })
        let moved = now.filter { known["root:" + $0.key] != $0.value.standardizedFileURL.path }
        guard !moved.isEmpty else { return }
        try db.transaction {
            for (key, root) in moved {
                if known["root:" + key] != nil { try db.run("DELETE FROM folder_placed WHERE path>=? AND path<?", [.text(key + "/"), .text(key + "0")]) }
                try db.run("INSERT OR REPLACE INTO folder_control(key,value) VALUES (?,?)", [.text("root:" + key), .text(root.standardizedFileURL.path)])
            }
        }
    }
    func control(_ key: String) throws -> String? { try state().first("SELECT value FROM folder_control WHERE key=?", [.text(key)])?.string(0) }
    func setControl(_ key: String, _ value: String?) throws {
        if let value { try state().run("INSERT OR REPLACE INTO folder_control(key,value) VALUES (?,?)", [.text(key), .text(value)]) }
        else { try state().run("DELETE FROM folder_control WHERE key=?", [.text(key)]) }
    }
    func keeper() -> BackendCloudVersionKeeper {
        if let keeperMade { return keeperMade }
        let made = BackendCloudVersionKeeper(root: versionsRoot)
        keeperMade = made
        return made
    }
    var copyRoot: URL { stateRoot.appendingPathComponent("copy", isDirectory: true) }
    /// 13 Dec (MacBook: `project-folders/folder.db` cut short when the Mac went off): both databases are opened before
    /// this owner joins the sync core. One that is damaged sets the whole state folder aside, beside itself and never
    /// deleted, and this owner starts fresh. Only the owner starts fresh: the sync core keeps its place in the Cloud's
    /// feed, so nothing from before the damage is read again; this Mac's files are recorded and sent again as first
    /// copies, which never replace the account's version on the other Macs (rule J). Nothing is recorded before the
    /// "Cloud read" mark, and no delete is sent. Once per owner; a second damaged open is thrown as it is. His folder
    /// and roots never move.
    func openStartingFreshIfDamaged() async throws {
        // The engine opens its own database lazily: its store id is read here so a damaged one is found now too.
        do { _ = try state(); _ = try await core().storeId() }
        catch let damaged as CloudStateDamaged {
            guard !startedFresh else { throw damaged }
            startedFresh = true
            knownRecoveryBoundary = nil; leftRowsNoted = false
            opened?.close(); opened = nil; built = nil; deleteStateMade = nil; copyLookedAt = nil
            let mine = [folder] + Array(roots.all.values) + (roots.single.map { [$0] } ?? [])
            let aside: URL
            do { aside = try BackendCloudStateAside.setAside(stateRoot, keeping: mine) }
            catch {
                // A failure after the move leaves its dated sibling available for the next recovery check.
                CloudSyncDiagnostics.shared.info(stateRoot.lastPathComponent + ": " + damaged.description + "; could not finish setting its folder aside ("
                    + CloudSyncDiagnostics.kind(error) + ")")
                throw damaged
            }
            CloudSyncDiagnostics.shared.setAside(stateRoot.lastPathComponent + ": " + damaged.description + "; its folder was set aside as "
                + aside.lastPathComponent + " (nothing deleted) and starts fresh")
            _ = try state(); _ = try await core().storeId()
        }
    }
    private func openBeforeJoining() async throws {
        await enter()
        defer { leave() }
        try await openStartingFreshIfDamaged()
    }

    struct Base: Equatable { let hash: String; let bytes: Int64; let modified: Int64 }
    func base(_ path: String) throws -> Base? {
        try state().first("SELECT hash,bytes,modified FROM folder_base WHERE path=?", [.text(path)]).map { Base(hash: $0.text(0), bytes: $0.int(1), modified: $0.int(2)) }
    }
    /// `placed`: sync itself put this file here, at a place where he had none (or over one it had put there before).
    func setBase(_ path: String, _ value: Base?, placed: Bool = false) throws {
        try (arrivalJob ?? arrivalWriter).withCommit {
            let db = try state()
            // Presence and agreed bytes describe one placement. Commit them together under
            // the same writer fence, retaining FULL durability without two disk syncs per file.
            try db.transaction {
                if let value {
                    try db.run("INSERT OR REPLACE INTO folder_presence(path,at) VALUES (?,?)", [.text(path), .int(now())])
                    try db.run("INSERT OR REPLACE INTO folder_base(path,hash,bytes,modified) VALUES (?,?,?,?)", [.text(path), .text(value.hash), .int(value.bytes), .int(value.modified)])
                    if placed { try db.run("INSERT OR REPLACE INTO folder_placed(path,hash) VALUES (?,?)", [.text(path), .text(value.hash)]) }
                    else { try db.run("DELETE FROM folder_placed WHERE path=? AND hash<>?", [.text(path), .text(value.hash)]) }
                } else {
                    try db.run("DELETE FROM folder_base WHERE path=?", [.text(path)])
                    try db.run("DELETE FROM folder_placed WHERE path=?", [.text(path)])
                }
            }
        }
    }
    /// 26 Dec: whether sync put exactly these bytes at this place itself. His own files, there before this Mac joined or
    /// edited since, never are; neither is a file an earlier build placed (it kept no such note).
    func placedHere(_ path: String, hash: String) throws -> Bool {
        try state().first("SELECT 1 FROM folder_placed WHERE path=? AND hash=?", [.text(path), .text(hash)]) != nil
    }

    /// The file engine over this Mac's private copy. Construction performs no I/O beyond making the copy folder.
    func core() throws -> BackendCloudBrainFiles {
        if let built { return built }
        try FileManager.default.createDirectory(at: copyRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = copyRoot, mine = roots, profile = self.profile
        let source = BackendCloudBrainFilesSource(
            sourceId: profile.sourceId, root: copy, include: ["**"], exclude: BackendCloudBrainFilesNames.locks, optional: false,
            projection: .custom({ incoming in
                // The rules are asked again for every arriving path: a refused one is kept unread, never written.
                guard profile.refusal(incoming.relative) == nil, Int64(incoming.bytes.count) <= profile.maximumFileBytes else {
                    return .archiveOnly("not-carried")
                }
                // Review 14 Nov (point 9): a name that differs only by capitals from a file here is never written over
                // it: the bytes stay retained and the owner keeps them BESIDE it under a plain new name.
                if CloudFolderDisk.caseClash(copy, incoming.relative) || CloudFolderDisk.caseClash(mine, incoming.relative) {
                    return .archiveOnly("case-clash")
                }
                return .write(copy.appendingPathComponent(incoming.relative), incoming.bytes)
            }),
            // The one rule: a version's time is when HIS file was changed (the copy carries the folder file's time).
            modifiedAt: { relative in CloudFolderDisk.modified(copy, relative) })
        let made = try BackendCloudBrainFiles(inventoryRow: profile.inventoryRow, deviceId: deviceId,
                                              stateRoot: stateRoot.appendingPathComponent("engine", isDirectory: true), sources: [source], lean: true, now: now)
        built = made
        return made
    }

    static func itemKey(_ path: String) -> String { kind + ":" + path }
    /// This owner's keeper key for one path (the Cloud folder's is `itemKey` above).
    func itemKey(_ path: String) -> String { profile.keeperKind + ":" + path }
    static func name(_ path: String) -> String { CloudProjectFoldersRules.originalPath(path).split(separator: "/").last.map(String.init) ?? path }
    /// The folder inside the Cloud folder, said as names ("Plans › 2026"); nil at the top.
    static func place(_ path: String) -> String? {
        let parts = CloudProjectFoldersRules.originalPath(path).split(separator: "/").map(String.init)
        return parts.count > 1 ? parts.dropLast().joined(separator: " › ") : nil
    }
    func folderPresent() -> Bool {
        var info = stat()
        if roots.isMany { return !roots.all.isEmpty }
        return lstat(folder.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    // MARK: Joining the sync core

    /// Registers this adapter and starts the pump (journal to outbox), the folder's file events and the 2-second look.
    /// Nothing of this Mac's own is recorded until `markCloudRead` (after the first pull) and the gate is open.
    public func start(outbox: any CloudOutboxPort, subjectHash: String, watch: Bool = true) async throws {
        guard pump == nil, self.outbox == nil else { return }
        self.outbox = outbox
        self.subjectHash = subjectHash
        if projectFiles, let engine = outbox as? CloudSyncEngine {
            let domain = profile.domain
            projectBacklogWaits = { [weak self] sequence in
                do {
                    let waits = try await engine.backlogWaits(after: sequence, domain: domain)
                    await self?.backlogQuestion(failed: nil)
                    return waits
                } catch {
                    await self?.backlogQuestion(failed: error)
                    return nil
                }
            }
            await engine.projectFilesJoined()
        }
        do {
            // 13 Dec: a damaged database is found here, before joining, and set aside once.
            try await openBeforeJoining()
            // Before it joins: no pack may come in first.
            await arrivalsWait(now: true)
            try await outbox.register(adapter: self)
            let made = try BackendCloudBrainFilesPump(engine: try core(), outbox: CloudFileDeleteOutbox(base: outbox, expand: { [weak self] operations in
                guard let self else { throw CloudFailure.unavailable }; return try await self.travelOperations(operations)
            }), subjectHash: subjectHash, bound: pumpBound())
            await made.start()
            pump = made
        } catch {
            self.outbox = nil; self.subjectHash = nil
            throw error
        }
        guard watch else { return }
        if roots.isMany {
            watchRoots()
        } else {
            let base = folder.resolvingSymlinksInPath().path
            watcher = DeckMemoryWatcher(root: base) { [weak self] _, _ in Task { await self?.nudge() } }
        }
        let pause = profile.lookSeconds * 1_000_000_000
        // A large tree (project folders) is looked at on a low priority, so a first upload never slows the Mac.
        looper = Task(priority: roots.isMany ? .background : nil) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pause)
                guard let self else { return }
                await self.lookIfDue()
            }
        }
    }
    /// Sign-out or a closed gate: nothing is read, sent or written after this returns. Nothing is deleted.
    public func stop() async {
        looper?.cancel(); looper = nil
        watcher?.stop(); watcher = nil
        for one in rootWatchers { one.stop() }
        rootWatchers = []
        let running = pump
        pump = nil; outbox = nil; subjectHash = nil; projectBacklogWaits = nil
        await running?.stop()
    }
    func nudge() { dirty = true; arrivalChanged() }
    /// 0.23.4 (faults 1 and 3): project folders hand pieces to the upload queue only while that queue holds less than
    /// 256 MB of them, the disk has 5 GB free, and every Mac of the account said it understands them. The rest waits
    /// here (clones of his files) and goes at the owner's next look. Other kinds keep their own caps, as before.
    func pumpBound() -> BackendCloudBrainFilesPumpBound? {
        guard profile.inventoryRow == CloudProjectFoldersRules.inventoryRow else { return nil }
        let disk = freeDisk
        return .init(domain: profile.domain, freeDisk: disk, gateOpen: { [weak self] in await self?.gateOpen() ?? false })
    }
    func gateOpen() async -> Bool { await everyMacUnderstands() }
    /// Kinds that clone (project folders): the file to clone a new copy from, so the private copy takes no extra disk space.
    func cloneSource(folderFile path: String) -> URL? {
        guard profile.clonesCopies, let url = CloudFolderDisk.url(roots, path),
            (try? BackendArrivalProjects.Disk.local.node(url).type) == .file else { return nil }
        return url
    }
    func cloneSource(copyFile path: String) -> URL? { profile.clonesCopies ? copyRoot.appendingPathComponent(path) : nil }
    /// 31 Dec (row 23): the question "do older packs still wait?" could not be answered. The files that arrived then stay
    /// held until the next look; it was swallowed without a line. Said once, and once when it is answered again.
    private var backlogQuestionFailed = false
    private func backlogQuestion(failed error: (any Error)?) {
        guard (error != nil) != backlogQuestionFailed, !(error is CancellationError) else { return }
        backlogQuestionFailed = error != nil
        CloudSyncDiagnostics.shared.info(error.map { profile.label + ": could not read whether older packs still wait (" + CloudSyncDiagnostics.kind($0)
            + "); what arrived is held and tried again at the next look" } ?? profile.label + ": the older packs can be read again")
    }
    /// How many project folders have no file events now, as last said.
    private var unwatchedRoots = 0
    /// Project folders: one watcher per project folder on this Mac (file events only nudge the next look).
    private var rootWatchers: [DeckMemoryWatcher] = []
    /// Builds and checkouts (`code/`, `node_modules`, ...) IN the project change all the time and never travel: they never nudge
    /// a look. 31 Dec: only the part of a path below the project's folder is judged; a project kept in `~/code` had no file events.
    static func rootWatcher(_ root: URL, nudge: @escaping @Sendable () -> Void) -> DeckMemoryWatcher? {
        // The folder as the disk names it: events carry real paths.
        let real = realpath(root.path, nil), base = real.map { String(cString: $0) } ?? root.resolvingSymlinksInPath().path
        free(real)
        return DeckMemoryWatcher(root: base, leaving: CloudProjectFoldersRules.busyFolders) { paths, lost in
            // `lost`: macOS says it left events out (or the folder itself moved): then everything may have changed.
            if lost || CloudProjectFoldersRules.travels(anyOf: paths, below: base) { nudge() }
        }
    }
    private func watchRoots() {
        for one in rootWatchers { one.stop() }
        rootWatchers = roots.all.values.sorted { $0.path < $1.path }.compactMap { root in
            Self.rootWatcher(root) { [weak self] in Task { await self?.nudge() } }
        }
        // 31 Dec (row 23): its changes are then seen by the regular whole look only.
        let without = roots.all.count - rootWatchers.count
        eventsTrusted = without == 0 && !rootWatchers.isEmpty && roots.all.values.allSatisfy { CloudOwnDisk.holds($0) }
        guard without != unwatchedRoots else { return }
        unwatchedRoots = without
        CloudSyncDiagnostics.shared.info(without == 0 ? profile.label + ": every project folder is watched again"
            : profile.label + ": macOS gives no file events for \(without) of \(roots.all.count) project folders; their changes are found at the regular look")
    }
    /// Project folders: the projects on this Mac changed (added, moved, mapped). Their files are looked at next.
    private var rootsResolver: (@Sendable ([String]) async throws -> [String: URL])?
    public func setRootsResolver(_ resolve: @escaping @Sendable ([String]) async throws -> [String: URL]) {
        rootsResolver = resolve
    }
    public func setRoots(_ next: [String: URL]) {
        guard roots.isMany, next != roots.all else { return }
        // A suspended writer captured under the old mapping can never commit.
        let previous = arrivalWriter
        previous.fence.invalidate()
        do {
            let db = try state()
            // A project that is gone from this Mac: whatever stands there when it comes back is his.
            for key in roots.all.keys where next[key] == nil {
                try db.run("DELETE FROM folder_placed WHERE path>=? AND path<?", [.text(key + "/"), .text(key + "0")])
            }
            try forgetPlacedElsewhere(next, in: db)
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
        roots.set(next)
        // Access-only (legacy) cuts continue under a fresh fence. A registered G02 cut stays refused
        // until its supplier hands over the new roots; old registered roots are never reused.
        if previous.files == nil { arrivalWriter = .init(access: previous.access) }
        if outbox != nil { watchRoots() }
        dirty = true
        lastFullLook = 0 // A project came or moved: its files are looked at next, whatever the gap.
        arrivalChanged()
    }
    /// The first pull after start has returned: this Mac has read the Cloud, so its own files may be recorded now.
    /// Kept: a Mac reads the Cloud first only once.
    public func markCloudRead() throws {
        _ = try projectHistoryBoundary()
        try setControl("cloudRead", "1")
    }
    public func hasReadCloud() throws -> Bool { try control("cloudRead") == "1" }
    /// Sync now: everything waiting goes at once (busy files too).
    public func sendNow() async {
        hurry = true
        dirty = true
        await lookIfDue()
        hurry = false
    }

    /// Files noted other than they were agreed: they wait for a look.
    private static let differing = "SELECT s.path FROM folder_seen s LEFT JOIN folder_base b ON b.path=s.path WHERE b.path IS NULL OR b.bytes<>s.bytes OR abs(b.modified-s.modified)>1"
    /// Files that wait by a rule with a known end (the gap of a busy file, its six versions a day, a full folder, a project
    /// that is not there): until then a look can do nothing for them. What the last whole look found; memory only.
    private var waitsUntil: [String: Int64] = [:]
    /// A file waits to be agreed or to be found gone a second time, and its time has come. Changed meanwhile: its event says so.
    func somethingWaits(at t: Int64) -> Bool {
        guard let rows = try? state().rows(Self.differing + " UNION SELECT path FROM folder_gone") else { return false }
        return rows.contains { row in
            // A clock that was set back never holds one longer than the longest rule.
            guard let until = waitsUntil[row.text(0)], until - t <= CloudFolderFormat.stillAfterLimit else { return true }
            return t >= until
        }
    }
    func lookIfDue() async {
        await arrivalsWait()
        // 0.23.4: a pump held back (queue full, disk low, gate closed) tries again at each look.
        if let pump { await pump.resumeIfHolding() }
        let t = now()
        let pending = somethingWaits(at: t)
        // Review 14 Nov (cost): the daily sweep runs once a day (it was never called).
        let swept = ((try? control("sweptAt")) ?? nil).flatMap { Int64($0) }
        if swept.map({ t - $0 < 0 || t - $0 >= CloudFolderFormat.day }) ?? true {
            do { if try await sweepDaily() { try setControl("sweptAt", String(t)) } } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
        }
        // s31: second copies give their space back in small steps; with little room on the disk that comes before new copies.
        if await giveDiskBack(at: t, hurried: hurry) { return }
        guard dirty || pending || t - lastFullLook >= quietGap else { return }
        // 0.23.6 (CPU): project folders (on the Mac mini 4 trees, 71,443 files) are walked whole at most once a minute.
        // A file being written keeps a look due every 10 s, and each look reads every file's details. "Sync now" still
        // looks at once; a change noted meanwhile stays noted for the next look.
        let gap = Self.manyRootsGap(queueFull: await pump?.queueFull == true, took: lastLookTook)
        if roots.isMany, !hurry, lastFullLook > 0, t >= lastFullLook, t - lastFullLook < gap { return }
        dirty = false
        lastFullLook = t
        let began = ContinuousClock.now
        do { try await look() } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
        lastLookTook = Int64((ContinuousClock.now - began) / .milliseconds(1))
    }
    /// 1 Jan 2027: with nothing changed the project folders were still walked whole every five minutes, for ever (his Mac:
    /// 72,000 files, 6 seconds of work). Their file events say what changes; the walk without a sign is the net below
    /// them, every half hour. Five minutes as before while one of them has no events or is not on the app's own disk, while
    /// the last look left anything for the next one (`lookBody`), and while something waits that a look tries again.
    static let watchedLookGap: Int64 = 1_800_000
    var quietGap: Int64 {
        guard roots.isMany, eventsTrusted, lastLookWhole, let waiting = try? state().first("""
            SELECT EXISTS(SELECT 1 FROM cloud_delete_intents) + EXISTS(SELECT 1 FROM folder_arrived) + EXISTS(SELECT 1 FROM file_delete_heads)
                + EXISTS(SELECT 1 FROM file_delete_applying) + EXISTS(SELECT 1 FROM file_delete_withdrawn WHERE done=0)
            """), waiting.int(0) == 0 else { return 300_000 }
        return Self.watchedLookGap
    }
    private var lastLookWhole = false, eventsTrusted = false

    // MARK: Folder -> copy (this Mac's own changes)

    /// One reliable look: record changes, mark by-hand absences and journal intended removals.
    public func look() async throws {
        await enter()
        defer { leave() }
        try await lookBody()
    }
    /// One look inside the owner's serialized job.
    func lookBody() async throws {
        // True only at the very end, when everything was walked and judged and nothing was left for the next look.
        lastLookWhole = false; waitsUntil = [:]
        guard try hasReadCloud(), recoveryBoundary() != .unreadable else { return }
        guard await everyMacUnderstands() else {
            let waiting = await whoWaits()
            // 15 Dec: never nothing. Without a name the page called this kind complete while it sent nothing.
            try setControl("gateWaiting", waiting.isEmpty ? "One of your devices" : waiting.joined(separator: "\n"))
            return
        }
        try setControl("gateWaiting", nil)
        let engine = try core()
        var left = false
        if projectFiles, await projectBacklogWaits?(nil) == false { try await finishProjectHistory(engine: engine) }
        else if projectFiles, try state().first("SELECT 1 FROM folder_history LIMIT 1") != nil { left = true }
        // An arrived removal half applied before a crash is finished before anything reconciles (MUST 7).
        await finishArrivedRemovals(engine: engine)
        let walk = CloudFolderWalk.run(roots, kind: profile, travelling: lastSeenHere?.files ?? [:])
        let db = try state(), t = now()
        // Each saved intent on its own; nothing here can stop the look (MUST 2).
        await recoverDeleteIntents(engine: engine)
        let hadFiles = try db.first("SELECT 1 FROM folder_base LIMIT 1") != nil
        // Project folders: an unreadable item in one folder never stops the others, nor their removals (`removals`).
        let unavailable = roots.isMany ? (roots.all.isEmpty || (walk.files.isEmpty && hadFiles))
                                       : (!walk.present || !walk.reliable || (walk.files.isEmpty && hadFiles))
        try setControl("folderMissing", unavailable ? "1" : nil)
        guard !unavailable else {
            // The next reliable root starts a fresh pair of absent looks. Preserve old migration evidence until read.
            if try control("deleteRuleMigrated") == "1" { try db.run("DELETE FROM folder_gone") }
            return
        }
        await migrateDeleteRule(engine: engine)
        await retryRemovalHeads(engine: engine)
        await withdrawCloudRemovals(engine: engine)
        var captured: [String] = []
        let full = walk.bytes > profile.maximumFolderBytes
        try setControl("folderFull", full ? "1" : nil)
        try setControl("tooLarge", walk.skipped[.tooLarge].map(String.init))
        try setControl("secretNames", walk.secretNames.isEmpty ? nil : walk.secretNames.joined(separator: "\n"))
        try setControl("spellingNames", walk.spellingNames.isEmpty ? nil : walk.spellingNames.joined(separator: "\n"))
        try checkDisk()
        roomLow = profile.obeysRoomFloor ? ((await roomLeft()).map { $0 < CloudFolderFormat.roomFloor } ?? false) : false
        try setControl("roomLow", roomLow ? "1" : nil)
        _ = try daySent(at: t)
        let today = t / CloudFolderFormat.day
        var busy = 0
        // Paced (project folders): at most `bytesPerLook` recorded per look; the rest goes in the next looks.
        var recordedBytes: Int64 = 0
        // 0.23.6 (CPU, disk): "seen at" is written in ONE transaction per look (this database is disk-synced per transaction).
        notePresence(walk.files, in: db, at: t)
        // fix11 D13: the look's own bookkeeping rows (seen, versions of the day, sent at) are written together, one
        // transaction per ~200 files and at the end, as "seen at" is; each was its own fully synced commit before. The
        // agreed bytes (setBase) and the engine's capture keep their own durable commit per file.
        var seenRows: [(String, Int64, Int64)] = [], dayRows: [String] = [], sentRows: [(String, Int64)] = []
        func noteRows() {
            guard !(seenRows.isEmpty && dayRows.isEmpty && sentRows.isEmpty) else { return }
            let seenNow = seenRows, dayNow = dayRows, sentNow = sentRows
            seenRows = []; dayRows = []; sentRows = []
            do {
                try db.transaction {
                    for (path, bytes, modified) in seenNow { try db.run(Self.seenUpsert, [.text(path), .int(bytes), .int(modified), .int(t)]) }
                    for path in dayNow { try db.run(Self.dayUpsert, [.text(path), .int(today)]) }
                    for (path, next) in sentNow { try db.run("UPDATE folder_seen SET sent_at=?,streak=? WHERE path=?", [.int(t), .int(next), .text(path)]) }
                }
            } catch { _ = CloudSyncDiagnostics.shared.report(profile.label + ": noting the files looked at", error) }
        }
        defer { noteRows() }
        var localPaths = CloudProjectFoldersRules.LocalPaths()
        // d24 perf: marks and agreed bytes read once for the look; two queries per file before. They only pass over a file
        // that has no mark and is as agreed; every other file is judged with fresh reads as before.
        let marked = Set(try deleteState().marks().map(\.place))
        var later: [String: Int64] = [:], edited: [String] = []
        var agreed: [String: CloudFolderWalk.Entry] = [:]
        for row in try db.rows("SELECT path,bytes,modified,changed FROM folder_base") {
            agreed[row.text(0)] = .init(bytes: row.int(1), modified: row.int(2), changed: row.int(3))
        }
        // 1 Jan 2027: a file saved while a look runs is agreed as it is then, and its note here still says how the look found it.
        // That counted as "waits to be agreed" for up to an hour, so the folders were walked again every two minutes (his
        // Mac: 20 of the 21 waiting files). The note is put right when the file is found as agreed, and dropped when there is
        // nothing to agree: no such file on the disk (a save's own temporary name), or one that does not travel.
        let differing = Set(try db.rows(Self.differing).map { $0.text(0) })
        func dropNote(_ path: String) throws { try db.run("DELETE FROM folder_seen WHERE path=?", [.text(path)]) }
        for path in differing where walk.files[path] == nil {
            if walk.excludedPaths.contains(path) { try dropNote(path); continue }
            var info = stat()
            if walk.reliable, !walk.notWalked.contains(String(path.prefix { $0 != "/" })), let url = CloudFolderDisk.url(roots, path),
               lstat(url.path, &info) != 0, errno == ENOENT { try dropNote(path) } else { later[path] = t + 300_000 }
        }
        var rereads = Rereads()
        defer { noteRead(rereads, in: db) }
        for path in walk.files.keys.sorted() {
            if let pace = profile.bytesPerLook, recordedBytes >= pace { dirty = true; break }
            guard let entry = walk.files[path] else { continue }
            if seenRows.count + dayRows.count + sentRows.count >= 200 { noteRows() }
            var silent = false
            if !marked.contains(path), let known = agreed[path], known == entry {
                if differing.contains(path) { seenRows.append((path, entry.bytes, entry.modified)) }
                guard known.changed != entry.changed, try hasSilentEdit(path, entry: entry, rereads: &rereads) else { continue }
                silent = true; edited.append(path)
            }
            let mark = try deleteState().mark(at: path)
            if mark?.mark == .onlyOnThisMac { if differing.contains(path) { try dropNote(path) }; continue }
            if mark != nil {
                // A file back at a marked place: one path's error never stops the look (the mark stays; tried again).
                guard let permission = localPaths.permission(path, in: roots) else { left = true; continue }
                do { _ = try await settle(path, engine: engine, permission: permission) } catch CloudFailure.versionChanged { left = true; later[path] = t + 300_000 }
                catch { left = true; later[path] = t + 300_000; _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
                continue
            }
            let known = try base(path)
            if !silent, let known, known.bytes == entry.bytes, CloudFileTime.same(known.modified, entry.modified) {
                if differing.contains(path) { seenRows.append((path, entry.bytes, entry.modified)) }
                continue
            }
            let seen = try db.first("SELECT bytes,modified,changed_at,sent_at,streak FROM folder_seen WHERE path=?", [.text(path)])
            // A silent edit has stood still already (`hasSilentEdit`), and its size and time say nothing new.
            if silent {} else if seen == nil || seen!.int(0) != entry.bytes || !CloudFileTime.same(seen!.int(1), entry.modified) {
                seenRows.append((path, entry.bytes, entry.modified))
                if !hurry { continue }
            } else if t - seen!.int(2) < CloudFolderFormat.quiet, !hurry { continue }
            // Fix 15 Nov: a file back at a place whose "Cloud" choice a look cleared is checked once it is still, BEFORE
            // the send limits below (busy gap, daily count, full folder): putting the mark back sends nothing, so it never
            // waits for them. Unknown bytes fall through to those limits as his new file.
            do { if try await cloudChoiceStands(path, engine: engine) { continue } }
            catch { later[path] = t + 300_000; _ = CloudSyncDiagnostics.shared.report(profile.label, error); continue }
            let sentAt = seen?.int(3) ?? 0, streak = Int(seen?.int(4) ?? 0)
            let gap: Int64 = streak >= CloudFolderFormat.busyStreak ? CloudFolderFormat.busyLongGap : (streak >= 1 ? CloudFolderFormat.busyGap : 0)
            if !hurry, sentAt > 0, t - sentAt < gap { later[path] = sentAt + gap; continue }
            // Past 1 GB, new and changed files stay here (nothing is removed; one line says so).
            if full { later[path] = t + 300_000; continue }
            // Review 14 Nov (cost): at most 6 versions of one file a day; then it waits until it has been still an hour.
            let versionsToday = try db.first("SELECT count FROM folder_day WHERE path=? AND day=?", [.text(path), .int(today)])?.int(0) ?? 0
            if versionsToday >= Int64(CloudFolderFormat.versionsPerDay), t - (seen?.int(2) ?? t) < CloudFolderFormat.stillAfterLimit {
                busy += 1; later[path] = (seen?.int(2) ?? t) + CloudFolderFormat.stillAfterLimit; continue
            }
            let recorded: Bool
            // A path that is a file on one side and a folder on the other is skipped here (named on the page), never the look.
            guard let permission = localPaths.permission(path, in: roots) else { later[path] = t + 300_000; continue }
            do { recorded = try await settle(path, engine: engine, permission: permission) }
            catch CloudFailure.unsafeConfiguration { later[path] = t + 300_000; continue }
            catch CloudFailure.versionChanged { continue }
            if recorded {
                recordedBytes += entry.bytes
                dayRows.append(path)
                captured.append(path)
                // A file that keeps changing: each send within 10 minutes of the last one lengthens the gap.
                let next = sentAt > 0 && t - sentAt < CloudFolderFormat.busyLongGap ? streak + 1 : 1
                sentRows.append((path, Int64(next)))
            }
        }
        noteRows()
        try setControl("busyFiles", busy > 0 ? String(busy) : nil)
        try db.run("DELETE FROM folder_day WHERE day<?", [.int(today)])
        // Rows of files that stayed still for an hour are dropped (the gap starts afresh).
        try db.run("DELETE FROM folder_seen WHERE changed_at<? AND sent_at<?", [.int(t - 3_600_000), .int(t - 3_600_000)])
        // Review 15 Nov (point 9): "Only on this Mac" lives only where this Mac has the file. A kept file he later removed
        // by hand leaves no stale mark, so a new file he makes there syncs normally.
        for mark in try deleteState().marks() where mark.mark == .onlyOnThisMac && walk.files[mark.place] == nil && !walk.excludedPaths.contains(mark.place) {
            if case .absent = CloudFolderDisk.read(roots, mark.place) {
                try deleteState().clearMark(at: mark.place)
                try CloudFileDeleteRecords.rememberCleared(mark.place, in: state())
            }
        }
        try await removals(walk, engine: engine, at: t)
        try await compareCopy(engine)
        try await placeArrivals(engine: engine)
        // A file that went away in a project that is not there now is judged when the project is back.
        for row in try db.rows("SELECT path FROM folder_gone") where walk.notWalked.contains(String(row.text(0).prefix { $0 != "/" })) { later[row.text(0)] = t + 300_000 }
        waitsUntil = later
        // An edit that keeps the size and the time has no note that differs, so nothing but the next look finds it again.
        if edited.contains(where: { later[$0] != nil }) { left = true }
        lastLookWhole = !left && walk.reliable && walk.notWalked.isEmpty && rereads.putOff == 0
    }

    // MARK: An edit that keeps the size and the file time (31 Dec)

    /// The files one look reads again because only the disk's own change time moved. Paced: the first look after the update
    /// owes one reading of every project file, and a backup program that gives files a second name moves thousands at once.
    struct Rereads {
        static let files = 300, bytes: Int64 = 64_000_000
        var files = 0, bytes: Int64 = 0
        var right: [(path: String, changed: Int64)] = []
        /// Files this look may not judge yet (too fresh, past its pace, not readable now): the next one has to come.
        var putOff = 0
    }
    /// Tests set 0 (the disk's change time is the real clock's, never the test's).
    private var silentEditQuiet = CloudFolderFormat.quiet
    func setSilentEditQuietForTests(_ quiet: Int64) { silentEditQuiet = quiet }
    /// A file with the agreed size and time whose change time moved: true when its bytes are not the agreed ones any more.
    /// Bytes that are still right are noted with the change time, so the file is read once for each such move.
    private func hasSilentEdit(_ path: String, entry: CloudFolderWalk.Entry, rereads: inout Rereads) throws -> Bool {
        guard entry.changed > 0, let known = try base(path) else { return false }
        guard rereads.files < Rereads.files, rereads.bytes < Rereads.bytes,
              // Fresh moves wait for the next look: a second edit in the same moment would look the same.
              Date().timeIntervalSince1970 * 1000 - Double(entry.changed) > Double(silentEditQuiet),
              case .file(let bytes) = CloudFolderDisk.read(roots, path) else { rereads.putOff += 1; return false }
        rereads.files += 1; rereads.bytes += entry.bytes
        if BackendCloudBrainMemoryHash.bytes(bytes) == known.hash { rereads.right.append((path, entry.changed)); return false }
        return true
    }
    private func noteRead(_ rereads: Rereads, in db: BackendCloudBrainFilesDatabase) {
        guard !rereads.right.isEmpty else { return }
        do {
            try db.transaction {
                for (path, changed) in rereads.right { try db.run("UPDATE folder_base SET changed=? WHERE path=?", [.int(changed), .text(path)]) }
            }
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label + ": noting the files read again", error) }
    }

    /// What this look found (see `lastSeenHere`). A write that fails is said, and the next look writes everything.
    private func notePresence(_ files: [String: CloudFolderWalk.Entry], in db: BackendCloudBrainFilesDatabase, at t: Int64) {
        var rows: [(String, Int64)] = []
        if let last = lastSeenHere, let written = presenceWrittenAt, t >= written, t - written < Self.presenceGap {
            // A file that is new or was changed gets this time at once: after a stop of the app the witness must not look at
            // a window that still holds the AI's own writing of a file he then deleted by hand (D10: this Mac only).
            for (path, entry) in files where last.files[path] != entry { rows.append((path, t)) }
            for path in last.files.keys where files[path] == nil { rows.append((path, last.at)) }
        } else {
            rows = files.keys.map { ($0, t) }
            // Also what went away since the last look of this run.
            if let last = lastSeenHere { for path in last.files.keys where files[path] == nil { rows.append((path, last.at)) } }
            presenceWrittenAt = t
        }
        lastSeenHere = (t, files)
        guard !rows.isEmpty else { return }
        do {
            try db.transaction { for (path, at) in rows { try db.run(Self.presenceUpsert, [.text(path), .int(at)]) } }
            presenceRowsWritten += rows.count
        } catch {
            presenceWrittenAt = nil
            _ = CloudSyncDiagnostics.shared.report(profile.label + ": noting the files seen", error)
        }
    }

    // MARK: Cost (review 14 Nov)

    /// What this Mac sent of the Cloud folder today (bytes). A new day starts at 0.
    func daySent(at t: Int64) throws -> Int64 {
        let today = String(t / CloudFolderFormat.day)
        if try control("day") != today {
            try setControl("day", today); try setControl("daySent", "0"); try setControl("dayFull", nil)
            if dayBudget == nil { return 0 }
        }
        // Lane L3 slice 2: the budget shared with the other file kinds of this Mac, when there is one.
        if let dayBudget { return dayBudget.sent(day: t / CloudFolderFormat.day) }
        return try control("daySent").flatMap(Int64.init) ?? 0
    }
    /// May `bytes` more be recorded (and so sent) now? No while the account's room is low or today's budget would pass
    /// 200 MB (then one line says so). Sync now does not pass it.
    func mayRecord(_ bytes: Int64) throws -> Bool {
        if roomLow { return false }
        guard let cap = profile.dailySendBytes else { return true }
        if try daySent(at: now()) + bytes > cap { try setControl("dayFull", "1"); return false }
        return true
    }
    func spent(_ bytes: Int64) throws {
        if let dayBudget { _ = try daySent(at: now()); dayBudget.add(bytes, day: now() / CloudFolderFormat.day); return }
        let sent = try daySent(at: now())
        try setControl("daySent", String(sent + bytes))
    }
    /// Below 2 GB free: nothing that arrives is written or kept (one line). True while it is low.
    @discardableResult
    func checkDisk() throws -> Bool {
        let low = (freeDisk() ?? .max) < CloudFolderFormat.diskFloor
        try setControl("diskLow", low ? "1" : nil)
        return low
    }

    /// Final look 15 Nov (MUST 1): a place whose "Only on this Mac" mark a look cleared (the file was gone). Bytes this
    /// place held before get the mark back and are never uploaded (true); bytes never seen here are his new file (false,
    /// the memory goes). Without `localHash` the file is read here, and only a file whose size and time held still counts.
    func cloudChoiceStands(_ path: String, localHash known: String? = nil, engine: BackendCloudBrainFiles) async throws -> Bool {
        guard try CloudFileDeleteRecords.wasCleared(path, in: state()), try deleteState().mark(at: path) == nil else { return false }
        var localHash = known
        if localHash == nil {
            guard profile.refusal(path) == nil, !CloudFolderDisk.caseClash(roots, path), let before = CloudFolderDisk.stamp(roots, path),
                  case .file(let local) = CloudFolderDisk.read(roots, path),
                  CloudFolderDisk.stamp(roots, path) == before, Int64(local.count) == before.bytes else { return false }
            localHash = BackendCloudBrainMemoryHash.bytes(local)
        }
        guard let localHash else { return false }
        if try await engine.knownVersion(sourceId: profile.sourceId, relative: path, rawHash: localHash) {
            try deleteState().putMark(.init(place: path, mark: .onlyOnThisMac, at: now()))
            try CloudFileDeleteRecords.forgetCleared(path, in: state())
            return true
        }
        try CloudFileDeleteRecords.forgetCleared(path, in: state())
        return false
    }
    /// One path, folder to copy. True when the copy changed (the engine is told by the reconcile that follows).
    func settle(_ path: String, engine: BackendCloudBrainFiles, permission: CloudProjectFoldersRules.LocalPathPermission? = nil) async throws -> Bool {
        // Review 14 Nov (point 7): its size and time are read before AND after its bytes; a file still being written waits.
        // A name that differs only by capitals from the file on disk is not that file (point 9).
        guard permission?.isCurrent(path, in: roots) != false, profile.refusal(path) == nil,
              !CloudFolderDisk.caseClash(roots, path), let before = CloudFolderDisk.stamp(roots, path),
              case .file(let local) = CloudFolderDisk.read(roots, path) else { return false }
        afterReadForTests?(path)
        guard permission?.isCurrent(path, in: roots) != false, CloudFolderDisk.stamp(roots, path) == before, Int64(local.count) == before.bytes,
              Int64(local.count) <= profile.maximumFileBytes else { return false }
        let localHash = BackendCloudBrainMemoryHash.bytes(local)
        // Final look 15 Nov (MUST 1): his "Cloud" choice survives a branch switch. Bytes this place held before come back
        // as "Only on this Mac" and are never uploaded; bytes never seen here are his new file.
        if try await cloudChoiceStands(path, localHash: localHash, engine: engine) { return false }
        guard permission?.isCurrent(path, in: roots) != false else { return false }
        if let mark = try deleteState().mark(at: path) {
            if mark.mark == .onlyOnThisMac { return false }
            // J-7: an old checkout must never publish a rollback over a newer Cloud version. Review 15 Nov (point 10): the
            // mark is cleared only AFTER the check and its write succeeded; an error in between leaves it, so the next look
            // decides again and can never send the old checkout as a new version.
            let cloudAt = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.createdAt ?? 0
            // fix9 D00: ancestry before clocks. Only a place never agreed on this Mac (no base) may keep a newer file of
            // his by its time; a place he had here always takes the J-7 rule, whatever the file time (git, stash, copy).
            let newerProjectFile = try projectFiles && base(path) == nil && (CloudFolderDisk.modified(roots, path) ?? 0) > cloudAt
            if !newerProjectFile, try await wasCloudVersion(path, hash: localHash, engine: engine),
               case .file(let newest) = CloudFolderDisk.read(copyRoot, path) {
                guard permission?.isCurrent(path, in: roots) != false else { return false }
                let hash = BackendCloudBrainMemoryHash.bytes(newest)
                if hash != localHash {
                    guard try ensureSafetyCopy() else { return false }
                    try keepMine(path, at: now(), content: local, now: now())
                    try crashPointForTests?("j7:beforeWrite")
                    try ordinaryWrite(path, bytes: newest, expecting: localHash, expectedMark: mark, permission: permission)
                }
                try setBase(path, Base(hash: hash, bytes: Int64(newest.count), modified: CloudFolderDisk.modified(roots, path) ?? now()))
                try deleteState().clearMark(at: path)
                return false
            }
            // Unknown bytes are the person's new version ON TOP of the latest Cloud head, regardless of file dates.
            guard permission?.isCurrent(path, in: roots) != false, try mayRecord(Int64(local.count)) else { return false }
            var expecting: String?
            if case .file(let bytes) = CloudFolderDisk.read(copyRoot, path) {
                expecting = BackendCloudBrainMemoryHash.bytes(bytes)
                try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path), at: now(), device: deviceId, content: bytes, now: now())
            }
            try ordinaryWrite(path, bytes: local, expecting: expecting, cloneFrom: cloneSource(folderFile: path), mirror: true, expectedMark: mark, permission: permission)
            try spent(Int64(local.count))
            try setBase(path, Base(hash: localHash, bytes: Int64(local.count), modified: CloudFolderDisk.modified(roots, path) ?? now()))
            try deleteState().clearMark(at: path)
            return true
        }
        // The same reading of its time as the walk's (so an unchanged file is never looked at again).
        let modified = CloudFolderDisk.modified(roots, path) ?? before.modified
        let known = try base(path)
        let copy = CloudFolderDisk.read(copyRoot, path)
        if case .blocked = copy { return false }
        let copyHash: String? = { if case .file(let bytes) = copy { return BackendCloudBrainMemoryHash.bytes(bytes) }; return nil }()
        let copyModified = CloudFolderDisk.modified(copyRoot, path)
        let mine = Base(hash: localHash, bytes: Int64(local.count), modified: modified)
        if localHash == known?.hash || localHash == copyHash {
            // Only its time changed, or the copy already holds these bytes: nothing to send.
            try setBase(path, mine)
            return false
        }
        if copyHash == nil || copyHash == known?.hash {
            guard try mayRecord(Int64(local.count)) else { return false }
            try ordinaryWrite(path, bytes: local, expecting: copyHash, cloneFrom: cloneSource(folderFile: path), mirror: true, permission: permission)
            try spent(Int64(local.count))
            // 31 Dec: an edit that kept the size and the file time. The version it follows carries the same time, and the copy
            // is judged by size and time too: this one is 2 ms later (a set time can read back 1 ms less), so it is recorded and is the newer on every Mac.
            CloudFolderDisk.setModified(copyRoot, path, known?.bytes == mine.bytes && known.map { CloudFileTime.same($0.modified, modified) } == true ? max(modified, copyModified ?? 0) + 2 : modified)
            try setBase(path, mine)
            try state().run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
            // A file back at a place that was in the Bin is in use again (on the other Macs too, when it arrives).
            if copyHash == nil { try takeFromBin(itemKey(path), now: now()) }
            return true
        }
        // Both changed: the copy holds a version from another device not written here yet, the folder an edit not sent yet.
        return try await bothChanged(path, local: local, localHash: localHash, modified: modified, engine: engine, permission: permission)
    }

    /// fix9 C11: his file at a place never agreed on this Mac (no base, no mark), with other bytes and a newer time than
    /// a held project-history head: its bytes, else nil. After that head is projected into the copy (the engine row names
    /// it), `recordNewerLocalOnTop` records his file ON TOP of it, a successor every build accepts; the arrived version
    /// stays a version he can open.
    func newerUnagreedLocal(_ path: String, than arrivedAt: Int64, hash: String) throws -> Data? {
        // Cheapest first: most held heads have no file here at all. (The caller already checked capitals.)
        guard let before = CloudFolderDisk.stamp(roots, path), before.modified > arrivedAt,
              try base(path) == nil, try deleteState().mark(at: path) == nil,
              case .file(let local) = CloudFolderDisk.read(roots, path), CloudFolderDisk.stamp(roots, path) == before,
              Int64(local.count) == before.bytes, Int64(local.count) <= profile.maximumFileBytes,
              BackendCloudBrainMemoryHash.bytes(local) != hash else { return nil }
        return local
    }
    func mayRecordLocalNow() async throws -> Bool {
        guard try hasReadCloud() else { return false }
        return await everyMacUnderstands()
    }
    func recordNewerLocalOnTop(_ path: String, local: Data, arrivedHash: String, engine: BackendCloudBrainFiles,
                               permission: CloudProjectFoldersRules.LocalPathPermission) async throws -> Bool {
        guard permission.isCurrent(path, in: roots), try mayRecord(Int64(local.count)),
              case .file(let copy) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(copy) == arrivedHash,
              let modified = CloudFolderDisk.modified(roots, path) else { return false }
        let localHash = BackendCloudBrainMemoryHash.bytes(local)
        try ordinaryWrite(path, bytes: local, expecting: arrivedHash, cloneFrom: cloneSource(folderFile: path), mirror: true, permission: permission)
        try spent(Int64(local.count))
        CloudFolderDisk.setModified(copyRoot, path, modified)
        try setBase(path, Base(hash: localHash, bytes: Int64(local.count), modified: modified))
        try state().run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
        try await engine.captureKnownFiles(sourceId: profile.sourceId, paths: [path])
        return true
    }

    /// The one rule for one path whose folder file and copy both changed since they last agreed. True when the copy changed.
    func bothChanged(_ path: String, local: Data, localHash: String, modified: Int64, engine: BackendCloudBrainFiles,
                     permission: CloudProjectFoldersRules.LocalPathPermission? = nil) async throws -> Bool {
        guard case .file(let copyBytes) = CloudFolderDisk.read(copyRoot, path) else { return false }
        let copyHash = BackendCloudBrainMemoryHash.bytes(copyBytes)
        guard let arrived = try await engine.currentVersion(sourceId: profile.sourceId, relative: path), arrived.rawHash == copyHash else { return false }
        let agreedAt = try await engine.latestTime(sourceId: profile.sourceId, relative: path, versions: arrived.parents)
        guard permission?.isCurrent(path, in: roots) != false else { return false }
        let t = now()
        let localAt = CloudBootFilesRules.clamp(modified, agreedAt: projectFiles ? nil : agreedAt, now: t)
        // 14 Dec: after a fresh start neither side counts as a first copy: only the time decides (rule J off; review M1).
        let fresh = projectFiles || startedFreshHere()
        let localFirst = CloudBootFilesRules.firstCopy(parentless: try base(path) == nil, startedFresh: fresh)
        let arrivedFirst = CloudBootFilesRules.firstCopy(parentless: arrived.parents.isEmpty, startedFresh: fresh)
        let pick: CloudBootFilesNewest = projectFiles && modified > arrived.createdAt ? .local :
            CloudBootFilesRules.newest(local: .init(at: localAt, device: deviceId, firstCopy: localFirst),
                                      arrived: .init(at: arrived.createdAt, device: arrived.originDevice, firstCopy: arrivedFirst), now: t)
        let item = itemKey(path)
        if pick == .local {
            // His edit here is newer: it is recorded BESIDE the arrived version (same parents), so the other Mac sees two
            // versions made apart and uses this one by the same rule. The arrived one is kept 30 days here.
            // Review 14 Nov (cost): only within the day's budget and while the account has room; otherwise it waits.
            guard try mayRecord(Int64(local.count)) else { return false }
            try keepVersion(itemKey: item, name: Self.name(path), place: Self.place(path), at: arrived.createdAt,
                            device: arrived.originDevice, content: copyBytes, now: t)
            await engine.setNextParents(sourceId: profile.sourceId, relative: path, parents: arrived.parents)
            do {
                try ordinaryWrite(path, bytes: local, expecting: copyHash, cloneFrom: cloneSource(folderFile: path), mirror: true, permission: permission)
            } catch {
                await engine.setNextParents(sourceId: profile.sourceId, relative: path, parents: nil)
                throw error
            }
            try spent(Int64(local.count))
            CloudFolderDisk.setModified(copyRoot, path, modified)
            try setBase(path, Base(hash: localHash, bytes: Int64(local.count), modified: modified))
            return true
        }
        // The arrived version is newer: his edit is kept 30 days (a version he can open), then the newer one is written.
        guard try ensureSafetyCopy() else { return false }
        if projectFiles, (CloudFolderDisk.modified(roots, path) ?? 0) > arrived.createdAt { return false }
        // His own losing edit may exist nowhere else: kept under its own key, never trimmed, for its full 30 days.
        let until = try keepMine(path, at: localAt, content: local, now: t)
        try ordinaryWrite(path, bytes: copyBytes, expecting: localHash, cloneFrom: cloneSource(copyFile: path), permission: permission)
        CloudFolderDisk.setModified(roots, path, arrived.createdAt)
        try setBase(path, Base(hash: copyHash, bytes: Int64(copyBytes.count), modified: CloudFolderDisk.modified(roots, path) ?? arrived.createdAt))
        try state().run("INSERT OR REPLACE INTO folder_lines(path,device,kept_until,at) VALUES (?,?,?,?)", [.text(path), .text(arrived.originDevice), .int(until), .int(t)])
        return false
    }

    /// Two reliable looks at a nonempty root. An unknown witness is by hand and never travels.
    /// 30 Dec: over many project folders one unreadable item anywhere (also a file that went away during the look) held back
    /// every mark of every project. Each path is asked for by itself below, and only "there is no such file, and every folder
    /// above it is a real one" is gone: what cannot be read never is. A project that was not walked is passed over whole.
    func removals(_ walk: CloudFolderWalk, engine: BackendCloudBrainFiles, at t: Int64) async throws {
        guard walk.present, walk.reliable || roots.isMany, !walk.files.isEmpty else { return }
        let db = try state()
        // d24 perf: a file that is here needs its "gone since" row removed only when it has one (60,000 deletes of nothing before).
        let gone = Set(try db.rows("SELECT path FROM folder_gone").map { $0.text(0) })
        // s65: the same for the marks: one query for each of the thousands of marked places before. Judged afresh below.
        let marked = Set(try deleteState().marks().map(\.place))
        for row in try db.rows("SELECT path,hash,modified FROM folder_base") {
            let path = row.text(0)
            if walk.files[path] != nil || walk.excludedPaths.contains(path) {
                if gone.contains(path) { try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)]) }
                continue
            }
            if !walk.notWalked.isEmpty, walk.notWalked.contains(String(path.prefix { $0 != "/" })) { continue }
            guard !marked.contains(path), try deleteState().mark(at: path) == nil else {
                // Decided already: its "gone since" says nothing any more.
                if gone.contains(path) { try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)]) }
                continue
            }
            guard case .absent = CloudFolderDisk.read(roots, path) else {
                // Still there, only not readable: a removal later needs its own two looks.
                if gone.contains(path) { try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)]) }
                continue
            }
            guard let since = try db.first("SELECT since FROM folder_gone WHERE path=?", [.text(path)])?.int(0) else {
                try db.run("INSERT INTO folder_gone(path,since) VALUES (?,?)", [.text(path), .int(t)])
                continue
            }
            guard t - since >= CloudFolderFormat.quiet else { continue }
            // Review 15 Nov (MUST 1): only the witness decides here, never an intent left in the table, so a leftover can
            // never turn this by-hand delete into a travelling one.
            let answer = await witness.who(removed: CloudFolderDisk.url(roots, path) ?? folder.appendingPathComponent(path),
                lastSeen: Date(timeIntervalSince1970: Double(min(try db.first("SELECT at FROM folder_presence WHERE path=?", [.text(path)])?.int(0) ?? row.int(2), since)) / 1000),
                seenGoneAt: Date(timeIntervalSince1970: Double(since) / 1000))
            var travelled = false
            if case .ai(let session, let agent, _, let group) = answer,
               case .file(let copy) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(copy) == row.text(1) {
                let intent = CloudDeleteIntent(place: path, scope: .everywhere, by: .ai, mac: deviceId, session: session, agent: agent, at: t, group: group)
                do { try await removeItem(path, intent: intent, engine: engine, wasHere: false); travelled = true }
                catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
            }
            // By hand, or a newer Cloud edit arrived while the file was absent (it wins), or the AI's removal could not be
            // recorded: the safe side, a local mark.
            if !travelled {
                // What comes back to this place by hand is his. Before the mark: a stop between them only repeats this look.
                try db.run("DELETE FROM folder_placed WHERE path=?", [.text(path)])
                try deleteState().putMark(.init(place: path, mark: .notOnThisMac, at: t))
            }
            try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
        }
        // Without agreed bytes there is no removal to find: such a row would keep a look due for ever.
        if !gone.isEmpty { try db.run("DELETE FROM folder_gone WHERE path NOT IN (SELECT path FROM folder_base)") }
    }

    // MARK: Copy -> folder (what arrived from his other Macs)

    /// Every path an arrival touched (`folder_arrived`) whose copy holds bytes the folder has not agreed on yet is placed
    /// by the rules (new file, newer version over his unchanged one, or the one rule when both changed). A path that could
    /// not be placed now stays listed and is tried at the next look. Nothing is written while the folder is missing.
    private var lastPlacementPath: String?

    func placeArrivals(engine: BackendCloudBrainFiles) async throws {
        // 15 Dec: nothing reaches his folder while this kind is on hold, also not what was taken in before.
        guard arrivalHold == nil, recoveryBoundary() != .unreadable else { return }
        // A root that vanished (or was emptied) is never silently filled by a pull.
        guard try !rootUnavailable(), try !checkDisk() else { return }
        try noteRowsLeftByAnEarlierBuild()
        let db = try state()
        var clashes: [String] = []
        var localPaths = CloudProjectFoldersRules.LocalPaths()
        defer { try? setControl("clashNames", clashes.isEmpty ? nil : clashes.joined(separator: "\n")) }
        // A blocked path keeps its place in the queue, but doesn't get first turn on every pass.
        var batch: [DeckMemoryRow] = []
        if let lastPlacementPath {
            batch = try db.rows("SELECT path FROM folder_arrived WHERE path>? ORDER BY path LIMIT 2000", [.text(lastPlacementPath)])
        }
        if batch.isEmpty {
            batch = try db.rows("SELECT path FROM folder_arrived ORDER BY path LIMIT 2000")
        }
        for row in batch {
            let path = row.text(0)
            lastPlacementPath = path
            if try deleteState().mark(at: path)?.mark == .notOnThisMac { try dropArrived(path); continue }
            let old = try arrivedOld(path)
            guard let permission = localPaths.permission(path, in: roots) else { continue }
            let versions = try db.rows("SELECT version,hash,origin,at,case_clash FROM folder_arrived_versions WHERE path=? ORDER BY at,version", [.text(path)])
            if try deleteState().mark(at: path)?.mark == .onlyOnThisMac {
                // Removed again since it arrived: nothing is left to place.
                guard let version = try await engine.currentVersion(sourceId: profile.sourceId, relative: path) else { try dropArrived(path); continue }
                guard versions.contains(where: { $0.text(0) == version.version }),
                      permission.isCurrent(path, in: roots) else { continue }
                let local = CloudFolderDisk.read(roots, path)
                guard permission.isCurrent(path, in: roots) else { continue }
                if case .blocked = local { continue }
                if case .file(let bytes) = local, BackendCloudBrainMemoryHash.bytes(bytes) != version.rawHash {
                    let at = now()
                    try keepMine(path, at: at, content: bytes, now: at)
                    try setBase(path, Base(hash: BackendCloudBrainMemoryHash.bytes(bytes), bytes: Int64(bytes.count), modified: at))
                }
                try takeFromBin(itemKey(path), now: now())
                // This arriving successor restores a previous Cloud-only removal. Keep that
                // placement decision across a stop between clearing the mark and writing it.
                try setControl("rejoinCloud:" + path, "1")
                try deleteState().clearMark(at: path)
            }
            let hasClash = CloudFolderDisk.caseClash(copyRoot, path) || CloudFolderDisk.caseClash(roots, path)
            let clashesToPlace = versions.filter { $0.int(4) != 0 }
            if hasClash || !clashesToPlace.isEmpty {
                if projectFiles, try control("caseClashBeside:" + path) == nil {
                    for version in clashesToPlace {
                        if let bytes = await engine.retainedBytes(version.text(1)) {
                            try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path),
                                            at: version.int(3), device: version.text(2), content: bytes, now: now())
                        }
                    }
                    clashes.append(Self.name(path))
                    try dropArrived(path)
                    continue
                }
                var deferred = false
                for version in clashesToPlace {
                    if old, try onlyListed(path, hash: version.text(1), createdAt: version.int(3)) { continue }
                    if (try? await keptBesideByCapitals(path, hash: version.text(1), origin: version.text(2),
                                                        engine: engine, permission: permission)) == true {
                        try db.run("DELETE FROM folder_arrived_versions WHERE path=? AND version=?", [.text(path), .text(version.text(0))])
                    } else { deferred = true }
                }
                if !deferred { try dropArrived(path) }
                continue
            }
            guard profile.refusal(path) == nil, !CloudFolderDisk.caseClash(roots, path), case .file(let copyBytes) = CloudFolderDisk.read(copyRoot, path) else {
                try dropArrived(path); continue
            }
            // Review 14 Nov (point 8): a name that is a folder here and a file there (or the other way) stays apart, named.
            if CloudFolderDisk.fileFolderClash(roots, path) { clashes.append(Self.name(path)); continue }
            let copyHash = BackendCloudBrainMemoryHash.bytes(copyBytes)
            // From before the fresh start: the same rule as at its arrival, asked again now (he may have deleted the file since).
            if old {
                let version = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)
                if try onlyListed(path, hash: copyHash, createdAt: version?.createdAt ?? 0) { try dropArrived(path); continue }
            }
            guard permission.isCurrent(path, in: roots) else { continue }
            if copyHash != (try base(path))?.hash {
                do { try await arrive(path, copy: copyBytes, copyHash: copyHash, known: try base(path), engine: engine, permission: permission, waiting: true) }
                catch { continue }
                if try db.first("SELECT 1 FROM folder_arrived WHERE path=?", [.text(path)]) == nil { continue }
            }
            // Placed (or his newer edit is now the copy's): done. Otherwise it waits for the next look.
            if case .file(let held) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(held) == (try base(path))?.hash { try dropArrived(path) }
        }
    }

    func arrive(_ path: String, copy copyBytes: Data, copyHash: String, known: Base?, engine: BackendCloudBrainFiles,
                permission: CloudProjectFoldersRules.LocalPathPermission? = nil, waiting: Bool = false) async throws {
        guard permission?.isCurrent(path, in: roots) != false else { return }
        let t = now()
        switch CloudFolderDisk.read(roots, path) {
        case .blocked:
            return
        case .absent:
            // A previously agreed file disappeared here: let the two-look witness decide before any placement.
            if known != nil { return }
            try ordinaryWrite(path, bytes: copyBytes, expecting: nil, cloneFrom: cloneSource(copyFile: path), permission: permission)
            if let at = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.createdAt { CloudFolderDisk.setModified(roots, path, at) }
            // 31 Dec (sweep row 25): the agreed bytes and the end of the waiting (`waiting`: it came from the waiting list)
            // are one disk-confirmed save, after the file itself is safe on the disk.
            // A newer version that took its place in the private copy meanwhile keeps waiting.
            var current = false
            if waiting, case .file(let held) = CloudFolderDisk.read(copyRoot, path) { current = BackendCloudBrainMemoryHash.bytes(held) == copyHash }
            let db = try state()
            try db.transaction {
                try setBase(path, Base(hash: copyHash, bytes: Int64(copyBytes.count), modified: CloudFolderDisk.modified(roots, path) ?? t), placed: projectFiles)
                try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
                if current { try dropArrived(path) }
            }
            try takeFromBin(itemKey(path), now: t)
        case .file(let local):
            let localHash = BackendCloudBrainMemoryHash.bytes(local)
            if localHash == copyHash {
                try setBase(path, Base(hash: copyHash, bytes: Int64(local.count), modified: CloudFolderDisk.modified(roots, path) ?? t))
                return
            }
            // fix9 C07: agreement is decided by history, never by the file time. His bytes are the agreed ones when the
            // arriving version descends from a version with exactly these bytes (this Mac's own or one that arrived): the
            // other Mac saw them and changed them, so its successor replaces them even after a touch, stash or checkout.
            // A place never agreed with the other Mac (a first local capture, a hand copy) still compares its actual time.
            var unchangedAgreement = false
            if projectFiles, let known, localHash == known.hash, try !arrivedOld(path),
               let arrived = try await engine.currentVersion(sourceId: profile.sourceId, relative: path), arrived.rawHash == copyHash {
                unchangedAgreement = try await engine.descends(sourceId: profile.sourceId, relative: path, from: arrived.parents, rawHash: localHash)
                if !unchangedAgreement { unchangedAgreement = try await unchangedAcrossGap(path, arrived: arrived, localHash: localHash, engine: engine) }
                // 26 Dec: untouched since sync itself wrote it here: never his edit, so never sent as one.
                if !unchangedAgreement, let at = CloudFolderDisk.modified(roots, path), CloudFileTime.same(at, known.modified) { unchangedAgreement = try placedHere(path, hash: localHash) }
            }
            let seenModified = CloudFolderDisk.modified(roots, path)
            let rejoiningCloud = try projectFiles && control("rejoinCloud:" + path) == "1"
            if let known, localHash == known.hash, !projectFiles || rejoiningCloud || unchangedAgreement {
                // His file is the version both agreed on: the newer one replaces it; his is kept 30 days (a way back).
                guard try ensureSafetyCopy() else { return }
                // Bytes that never arrived from another device are HIS (an edit made here that lost to a newer one): kept
                // under his own key for their full 30 days. Bytes that came from another device: the one kept version.
                let wasArrived = try await engine.arrivedVersion(sourceId: profile.sourceId, relative: path, rawHash: localHash) != nil
                guard permission?.isCurrent(path, in: roots) != false else { return }
                if !wasArrived {
                    try keepMine(path, at: known.modified, content: local, now: t)
                } else {
                    try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path),
                                    at: known.modified, device: deviceId, content: local, now: t)
                }
                // Changed while its way back was being kept: the next look decides again.
                if projectFiles, !rejoiningCloud, CloudFolderDisk.modified(roots, path) != seenModified { return }
                let placed = try projectFiles && placedHere(path, hash: localHash)
                try ordinaryWrite(path, bytes: copyBytes, expecting: localHash, cloneFrom: cloneSource(copyFile: path), permission: permission)
                if let at = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.createdAt { CloudFolderDisk.setModified(roots, path, at) }
                try setBase(path, Base(hash: copyHash, bytes: Int64(copyBytes.count), modified: CloudFolderDisk.modified(roots, path) ?? t), placed: placed)
                return
            }
            // Both changed (or a file of the same name was here before he joined: rule J, his first copy loses and is kept).
            let modified = CloudFolderDisk.modified(roots, path) ?? t
            if try await bothChanged(path, local: local, localHash: localHash, modified: modified, engine: engine, permission: permission) {
                try await engine.captureKnownFiles(sourceId: profile.sourceId, paths: [path])
            }
        }
    }

    // MARK: Removals that arrive

    /// The engine retains a removal; the owner applies only over its exact parent, without questions or limits. The
    /// caller applies the saved heads once per pack (`retryRemovalHeads`).
    func removalArrived(path: String, version: String, parents: [String], createdAt: Int64, device: String,
                        travel: CloudDeleteTravelRemoval) throws {
        try CloudFileDeleteRecords.saveHead(in: state(), place: path, version: version, parents: parents,
            at: createdAt, mac: device, travel: travel)
    }

    public func waitingAnswer() throws -> CloudFolderAnswer? {
        try control("folderMissing") == "1" ? CloudFolderAnswer(folderMissing: true) : nil
    }
    /// Explicit root recreation, never performed by Sync. Restores Cloud bytes only on this person's press.
    public func makeFolderAgain() async throws {
        await enter(); defer { leave() }
        await finishArrivedRemovals(engine: try core())
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try setControl("folderMissing", nil)
        for row in try state().rows("SELECT path FROM folder_base") {
            try state().run("INSERT OR IGNORE INTO folder_arrived(path) VALUES (?)", [.text(row.text(0))])
        }
        let engine = try core()
        for row in try state().rows("SELECT path FROM folder_arrived") {
            let path = row.text(0)
            guard try deleteState().mark(at: path) == nil,
                  case .absent = CloudFolderDisk.read(roots, path),
                  case .file(let bytes) = CloudFolderDisk.read(copyRoot, path) else { continue }
            try ordinaryDisk(path, mirror: false, unmarked: true) { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: nil) }
            try setBase(path, Base(hash: BackendCloudBrainMemoryHash.bytes(bytes), bytes: Int64(bytes.count), modified: now()))
        }
        await retryRemovalHeads(engine: engine)
    }

    // MARK: The Bin, versions, the lines

    public func bin() throws -> [CloudFolderKept] {
        try keeper().binList(kind: profile.keeperKind).map {
            CloudFolderKept(path: $0.path, name: $0.name, place: $0.place, at: $0.removedAt, device: $0.device, bytes: $0.bytes, keptUntil: $0.keptUntil, sha256: $0.sha256)
        }
    }
    /// Every version kept of one file, newest first: the one kept arrival or replaced version, and ALL of his own
    /// losing edits (and files Put back displaced), each for its 30 days.
    public func versions(path: String) throws -> [CloudFolderKept] {
        let kept = try keeper().versions(itemKey: itemKey(path)) + keeper().versions(itemKey: mineKey(path))
        return kept.sorted { $0.at != $1.at ? $0.at > $1.at : $0.sha256 < $1.sha256 }.map {
            CloudFolderKept(path: path, name: $0.name, place: $0.place, at: $0.at, device: $0.device, bytes: $0.bytes, keptUntil: $0.keptUntil, sha256: $0.sha256)
        }
    }
    /// A kept version or Bin item as a file he can open (a copy in the app's own folder, named after the file).
    public func openable(path: String, sha256: String) throws -> URL? {
        guard let bytes = keeper().content(kind: profile.keeperKind, sha256: sha256) else { return nil }
        let target = stateRoot.appendingPathComponent("opened", isDirectory: true).appendingPathComponent(String(sha256.prefix(12)), isDirectory: true)
            .appendingPathComponent(Self.name(path))
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(contentsOf: target)) != bytes { try bytes.write(to: target, options: .atomic) }
        return target
    }
    /// Put back from the Bin: the file is written where it was (a different file there now is kept as a version first)
    /// and the next look sends it, on top of the removal, so it comes back on his other Macs too.
    @discardableResult
    public func putBack(path: String) async throws -> Bool {
        await enter()
        let item = itemKey(path), t = now()
        do {
            guard let binned = try keeper().bin(itemKey: item), let bytes = keeper().content(kind: profile.keeperKind, sha256: binned.sha256), folderPresent() else { leave(); return false }
            switch CloudFolderDisk.read(roots, path) {
            case .blocked: leave(); return false
            case .absent: try ordinaryDisk(path, mirror: false) { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: nil) }
            case .file(let there):
                let hash = BackendCloudBrainMemoryHash.bytes(there)
                if hash != binned.sha256 {
                    // The file Put back displaces is his: kept under its own key for its full 30 days.
                    try keepMine(path, at: t, content: there, now: t)
                    try ordinaryDisk(path, mirror: false) { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: hash) }
                }
            }
            try deleteState().clearMark(at: path)
            try takeFromBin(item, now: t)
        } catch { leave(); throw error }
        leave()
        dirty = true
        return true
    }
    /// "<Mac>'s newer <file> is in use; this Mac's version is kept until <date> · Show", one per replaced file, newest first.
    public func replacedLines(names: [String: String]) throws -> [CloudVersionReplacedLine] {
        let t = now()
        return try state().rows("SELECT path,device,kept_until FROM folder_lines WHERE kept_until>? ORDER BY at DESC", [.int(t)]).map {
            CloudVersionReplacedLine(device: names[$0.text(1).lowercased()] ?? "Another of your devices", name: Self.name($0.text(0)),
                                     project: Self.place($0.text(0)), keptUntil: $0.int(2), itemId: itemKey($0.text(0)))
        }
    }
    /// The Cloud page's numbers: files in the Cloud folder that travel, and their size (what this Mac and the Cloud agree on).
    /// Delete rule (integration): every file the Cloud page counts, by its path relative to the folder; read only, for
    /// the AI tools' targets (`counts()`'s rows). No Bin entry is here.
    public func trackedPaths() throws -> [String] {
        try state().rows("SELECT path FROM folder_base ORDER BY path").map { $0.text(0) }
    }
    public func counts() throws -> (files: Int, bytes: Int64) {
        let row = try state().first("SELECT COUNT(*),COALESCE(SUM(bytes),0) FROM folder_base")
        return (Int(row?.int(0) ?? 0), row?.int(1) ?? 0)
    }
    /// The daily sweep: kept versions and Bin items older than 30 days, and opened copies, go. Review 14 Nov (cost):
    /// the safety copy goes after its 30 days, and the engine's retained copies no current file or unsent change needs.
    /// Only on the service clock (as instruction files, `BackendCloudBootFilesApply.sweepDaily`): a Mac clock that is
    /// ahead must never empty the Bin, the kept versions or the safety copy. Returns false when it did not run.
    @discardableResult
    public func sweepDaily() async throws -> Bool {
        await enter()
        defer { leave() }
        guard outbox?.serviceTime() != nil else { return false }
        let t = now()
        try keeper().sweepVersions(kind: profile.keeperKind, keptUntilBefore: t)
        try keeper().sweepBin(kind: profile.keeperKind, keptUntilBefore: t)
        try state().run("DELETE FROM folder_lines WHERE kept_until<=?", [.int(t)])
        try? FileManager.default.removeItem(at: stateRoot.appendingPathComponent("opened", isDirectory: true))
        try sweepSafetyCopies(at: t)
        _ = try await core().sweepRetained()
        return true
    }
    /// Safety copies made more than 30 days ago go (a new one is made before the next replace or removal).
    func sweepSafetyCopies(at t: Int64) throws {
        let fm = FileManager.default
        let base = stateRoot.appendingPathComponent("safety", isDirectory: true)
        for name in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] where !name.hasPrefix(".") {
            let made = Self.safetyStamp.date(from: name).map { Int64($0.timeIntervalSince1970 * 1000) }
            guard let made, t - made > CloudFolderFormat.safetyKeptFor else { continue }
            let url = base.appendingPathComponent(name, isDirectory: true)
            try? fm.removeItem(at: url)
            if try control("safetyCopy") == url.path { try setControl("safetyCopy", nil) }
        }
    }
    static var safetyStamp: DateFormatter {
        let format = DateFormatter(); format.locale = Locale(identifier: "en_US_POSIX"); format.dateFormat = "yyyyMMdd-HHmmss"
        return format
    }
    /// A version kept for one file: only the newest stays (the ONE 30-day version he can open; review 14 Nov, cost).
    @discardableResult
    func keepVersion(itemKey: String, name: String, place: String?, at: Int64, device: String, content: Data, now: Int64) throws -> Int64 {
        let until = try keeper().keep(kind: profile.keeperKind, itemKey: itemKey, name: name, place: place, at: at, device: device, content: content, now: now)
        try keeper().keepNewestOnly(itemKey: itemKey)
        return until
    }
    /// His own work that sync set aside (an edit that lost to a newer one, a file Put back displaced): it may exist
    /// nowhere else, so it is kept under its own key (`<item>|mine`) that `keepNewestOnly` never touches; only the 30-day
    /// sweep removes it. Several pile up when several lose; all are kept.
    static func mineKey(_ path: String) -> String { itemKey(path) + "|mine" }
    func mineKey(_ path: String) -> String { itemKey(path) + "|mine" }
    @discardableResult
    func keepMine(_ path: String, at: Int64, content: Data, now: Int64) throws -> Int64 {
        try keeper().keep(kind: profile.keeperKind, itemKey: mineKey(path), name: Self.name(path), place: Self.place(path), at: at, device: deviceId,
                          content: content, now: now)
    }
    func keepBinnedHistory(_ path: String, replacingWith hash: String? = nil) throws {
        guard let old = try keeper().bin(itemKey: itemKey(path)), old.sha256 != hash,
              let bytes = keeper().content(kind: profile.keeperKind, sha256: old.sha256) else { return }
        // The normal single kept arrival may be trimmed; removed bytes keep their full 30 days under the existing
        // untrimmed own-history key, just like an edit displaced by Put back.
        try keeper().keep(kind: profile.keeperKind, itemKey: mineKey(path), name: old.name, place: old.place,
            at: old.removedAt, device: old.device, content: bytes, now: now())
    }
    func takeFromBin(_ itemKey: String, now: Int64) throws {
        let path = String(itemKey.dropFirst(profile.keeperKind.count + 1))
        try keepBinnedHistory(path)
        try keeper().binTake(itemKey: itemKey, now: now)
        try keeper().keepNewestOnly(itemKey: itemKey)
    }
    /// The Cloud page's lines for the Cloud folder, one per thing that holds files back or keeps them apart (names and
    /// plain words only). Empty when nothing does.
    public func pageLines() throws -> [String] {
        func names(_ key: String) throws -> [String] { try control(key).map { $0.split(separator: "\n").map(String.init) } ?? [] }
        var lines: [String] = []
        if try control("folderMissing") == "1" {
            lines.append(profile.keeperKind == Self.kind ? "Your Cloud folder is not on this Mac" : "Your artifacts folder is not on this Mac")
        }
        let words = profile.words
        // 15 Dec: an owner that did not read the Cloud yet sends nothing, and said nothing: the page called it complete.
        switch arrivalHold {
        case .macs(let names)?:
            let names = names.isEmpty ? ["One of your devices"] : names
            lines.append(words.gate(names))
            lines.append("What they sent earlier stays in your Cloud until then.")
        case .disk?:
            let read = try hasReadCloud()
            lines.append(profile.label + " from your other devices wait until this Mac has 15 GB free." + (read ? "" : " Nothing new from here is sent until then."))
        case nil:
            let read = try hasReadCloud(), waiting = try read ? names("gateWaiting") : []
            if !waiting.isEmpty, try roots.isMany || profile.sourceId == CloudFileKind.cloudFolder.sourceId || profile.sourceId == CloudFileKind.artifacts.sourceId || filesNotSentHere() {
                lines.append(words.gate(waiting))
            } else if !read, try roots.isMany || filesNotSentHere() {
                lines.append(profile.label + ": this Mac is still reading what your Cloud holds. Nothing new from here has been sent yet.")
            }
        }
        if try control("roomLow") == "1" { lines.append(words.roomLow) }
        if try control("folderFull") == "1" { lines.append(words.full) }
        if try control("dayFull") == "1", try control("day") == String(now() / CloudFolderFormat.day) { lines.append(words.dayFull) }
        if let busy = try control("busyFiles").flatMap(Int.init), busy > 0 { lines.append(words.busy(busy)) }
        if try control("diskLow") == "1" { lines.append(words.diskLow) }
        if let large = try control("tooLarge").flatMap(Int.init), large > 0 { lines.append(words.tooLarge(large)) }
        let secret = try names("secretNames"), spelling = try names("spellingNames"), clash = try names("clashNames")
        if !secret.isEmpty { lines.append(words.secret(secret)) }
        if !spelling.isEmpty { lines.append(words.spelling(spelling)) }
        if !clash.isEmpty { lines.append(words.clash(clash)) }
        return lines
    }

    /// A small folder only (project folders are never walked for a page line): a file here that is not in the Cloud yet.
    private func filesNotSentHere() throws -> Bool {
        for path in CloudFolderWalk.run(roots, kind: profile).files.keys where try base(path) == nil { return true }
        return false
    }

    // MARK: The safety copy

    /// Before the FIRST change that replaces or removes a file in his folder on this Mac: a copy of every file that
    /// travels, in the app's own folder (`<state>/safety/<date>`; APFS clones, so nearly free). Kept 30 days. A copy that
    /// cannot be made stops every replace and removal (one log line; tried again at the next look); new files still arrive.
    func ensureSafetyCopy() throws -> Bool {
        if let made = try control("safetyCopy"), FileManager.default.fileExists(atPath: made) { return true }
        let base = stateRoot.appendingPathComponent("safety", isDirectory: true)
        let target = base.appendingPathComponent(Self.safetyStamp.string(from: Date(timeIntervalSince1970: Double(now()) / 1000)), isDirectory: true)
        let staging = base.appendingPathComponent(".preparing", isDirectory: true)
        let fm = FileManager.default
        do {
            try? fm.removeItem(at: staging)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            for path in CloudFolderWalk.run(roots, kind: profile).files.keys {
                let to = staging.appendingPathComponent(path)
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let from = CloudFolderDisk.url(roots, path) else { continue }
                try fm.copyItem(at: from, to: to)
            }
            try fm.moveItem(at: staging, to: target)
        } catch {
            try? fm.removeItem(at: staging)
            CloudSyncDiagnostics.shared.info(profile.words.safetyCopyFailed)
            return false
        }
        try setControl("safetyCopy", target.path)
        return true
    }

    // MARK: Adding (the cloud.folder_add tool)

    /// Copies a file or folder into the top of the Cloud folder under a free name ("Name", "Name 2", ...). Returns the
    /// new path. Never the Cloud folder itself, anything inside it, or a folder that holds it.
    public func add(_ source: URL) throws -> URL {
        try arrivalExclusion.withExclusive {
            try withOrdinaryFileCommit(at: folder) {
        let from = source.resolvingSymlinksInPath().standardizedFileURL.path
        let mine = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard from != mine, !from.hasPrefix(mine + "/"), !mine.hasPrefix(from + "/"), FileManager.default.fileExists(atPath: from) else {
            throw NativeRPCError.invalidArguments("That cannot be copied into your Cloud folder (it is the folder itself, inside it, or not there).")
        }
        if !folderPresent() { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let name = URL(fileURLWithPath: from).lastPathComponent
        let ext = (name as NSString).pathExtension, stem = (name as NSString).deletingPathExtension
        for number in 1...99 {
            let candidate = number == 1 ? name : stem + " \(number)" + (ext.isEmpty ? "" : "." + ext)
            let target = folder.appendingPathComponent(candidate)
            if FileManager.default.fileExists(atPath: target.path) { continue }
            try FileManager.default.copyItem(at: URL(fileURLWithPath: from), to: target)
            try BackendCloudBrainMemoryHash.synchronizeDirectory(folder)
            dirty = true
            arrivalChanged()
            return target
        }
        throw NativeRPCError.invalidArguments("Your Cloud folder already holds 99 items called “\(name)”.")
            }
        }
    }

    // MARK: A store the app fills itself (lane L3 slice 2: artifacts)

    /// Writes one file into this owner's folder (the app's artifacts store) inside a job, so it never races an arrival
    /// being placed: a new file only when none is there (`expecting` nil), else only over exactly the bytes with
    /// fingerprint `expecting`; every folder on the way checked, never through a link. The next look records it.
    public func storeWrite(_ relative: String, bytes: Data, modified: Int64?, expecting: String?) async throws {
        guard let destination = CloudFolderDisk.url(roots, relative) else { throw CloudFailure.unavailable }
        try await withOrdinaryStoreMutation(at: destination) { owner in
            guard owner.profile.refusal(relative) == nil,
                (owner.arrivalWriter.files != nil || Int64(bytes.count) <= owner.profile.maximumFileBytes),
                !CloudFolderDisk.caseClash(owner.roots, relative) else { throw CloudFailure.unsafeConfiguration }
            guard owner.folderPresent(), try owner.control("folderMissing") != "1",
                try owner.deleteState().mark(at: relative) == nil else { throw CloudFailure.unavailable }
            if case .absent = CloudFolderDisk.read(owner.roots, relative), try owner.base(relative) != nil {
                throw CloudFailure.unavailable
            }
            if case .file(let old) = CloudFolderDisk.read(owner.roots, relative) {
                guard BackendCloudBrainMemoryHash.bytes(old) == expecting else { throw CloudFailure.versionChanged }
                try owner.keeper().keep(kind: owner.profile.keeperKind, itemKey: owner.itemKey(relative), name: Self.name(relative), place: relative,
                    at: CloudFolderDisk.modified(owner.roots, relative) ?? owner.now(), device: owner.deviceId, content: old, now: owner.now())
            } else if expecting != nil { throw CloudFailure.versionChanged }
            guard let place = owner.roots.locate(relative) else { throw CloudFailure.unavailable }
            try BackendCloudOrdinaryFileDisk.write(root: place.root, relative: place.relative, bytes: bytes,
                expecting: expecting, modified: modified)
            guard case .file(let back) = CloudFolderDisk.read(owner.roots, relative), back == bytes else { throw CloudFailure.checksumMismatch }
            owner.dirty = true
            owner.arrivalChanged()
        }
    }

    var beforeStoreCommitForTests: (@Sendable () async throws -> Void)?
    func setBeforeStoreCommitForTests(_ hook: (@Sendable () async throws -> Void)?) { beforeStoreCommitForTests = hook }

    /// Artifacts use this same path for root creation. The queue is actor serialization only;
    /// G02 acquires the real exclusion/OS/session/root reservations before the final callback.
    func withOrdinaryStoreMutation<T: Sendable>(at destination: URL,
        operation: @Sendable (isolated BackendCloudFolder) throws -> T) async throws -> T {
        await enterQueue()
        defer { leaveQueue() }
        let binding = arrivalWriter, expectedRoots = roots.all
        func commit() throws -> T {
            try binding.withCommit {
                guard expectedRoots == roots.all else { throw CloudFailure.versionChanged }
                if binding.files != nil {
                    let source = try binding.source(for: destination)
                    guard let registered = binding.sources[source] else { throw ArrivalFailure.unavailable }
                    try registered.check()
                }
                return try operation(self)
            }
        }
        if let files = binding.files, let access = binding.access {
            let source = try binding.source(for: destination)
            let reservation = try await files.reserveArrivalOwner(sourceId: source, entry: nil, lifetime: access.account)
            do {
                try await beforeStoreCommitForTests?()
                let result = try reservation.withCommit { try commit() }
                await reservation.release()
                return result
            } catch {
                await reservation.release()
                throw error
            }
        }
        await arrivalExclusion.enterOrdinary()
        defer { arrivalExclusion.left() }
        try await beforeStoreCommitForTests?()
        return try arrivalLocks.withWriter(at: destination) { try commit() }
    }
    /// Page remove is explicit Everywhere. Tools pass their AI actor through deleteItems instead.
    public func storeRemove(_ relative: String, expecting: String) async throws {
        let actor = await personActor()
        await enter(); defer { leave() }
        guard case .file(let bytes) = CloudFolderDisk.read(roots, relative), BackendCloudBrainMemoryHash.bytes(bytes) == expecting else {
            throw CloudFailure.versionChanged
        }
        try await removeItem(relative, intent: actor.intent(place: relative, scope: .everywhere), engine: core())
    }

}

// MARK: The sync core's adapter

extension BackendCloudFolder: CloudDomainAdapter {
    struct Incoming: Sendable {
        let operation: CloudOperation
        let archive: Bool
        let relative: String
        let hash: String
        let version: String
        let parents: [String]
    }
    /// Refusals before the engine stages a byte: another domain, an unreadable record, a key that is not
    /// `file/folder/<path>`, a path the Cloud folder never carries (secrets, hidden, links' names), a file over the limit.
    static func describe(_ operation: CloudOperation, kind: CloudFileKind = .cloudFolder) throws -> Incoming {
        func refuse(_ reason: String) -> CloudRecordRefusal { CloudRecordRefusal(operationIds: [operation.opId], reason: reason) }
        guard operation.domain == kind.domain else { throw refuse(notCarried) }
        let key: String, hash: String, size: Int64, archive: Bool, version: String, parents: [String]
        do {
            let payload = try CloudWire.canonical(operation.payload)
            switch operation.kind {
            case .put:
                let part = try CloudWire.decode(CloudBrainMemoryPart.self, from: payload, allowedKeys: BackendCloudBrainFiles.partKeys, maximumBytes: 65_536)
                guard let declared = Int64(part.bytes), declared >= 0 else { throw CloudFailure.invalidRequest }
                key = part.key; hash = part.resourceHash; size = declared; archive = false; version = part.version; parents = part.parents
            case .archive:
                let marker = try CloudWire.decode(CloudBrainFilesArchiveMarker.self, from: payload, allowedKeys: BackendCloudBrainFiles.markerKeys, maximumBytes: 65_536)
                key = marker.key; hash = marker.resourceHash; size = 0; archive = true; version = marker.version; parents = marker.parents
            default: throw CloudFailure.unsupportedFormat
            }
        } catch { throw refuse(engineRefusal) }
        let prefix = "file/" + kind.sourceId + "/"
        guard key.hasPrefix(prefix) else { throw refuse(notCarried) }
        let relative = String(key.dropFirst(prefix.count))
        guard kind.refusal(relative) == nil, size <= kind.maximumFileBytes else { throw refuse(notCarried) }
        return Incoming(operation: operation, archive: archive, relative: relative, hash: hash, version: version, parents: parents)
    }
    static func refusal(_ failure: CloudFailure) -> CloudRecordRefusal? {
        switch failure {
        case .invalidRequest, .unsupportedFormat, .checksumMismatch, .idReused: return CloudRecordRefusal(reason: engineRefusal)
        default: return nil
        }
    }

    public func sourceInventory() async throws -> [CloudSourceInventory] {
        try await coverage().map {
            CloudSourceInventory(sourceId: $0.sourceId, inventoryRow: $0.inventoryRow, domain: profile.domain, items: $0.items, bytes: $0.bytes,
                                 complete: $0.complete, blockedReasons: $0.blockedReasons, exclusions: $0.exclusions)
        }
    }
    /// What travels (counted), what waits (said plainly), and what is left out on purpose (named).
    public func coverage() async throws -> [CloudCoverage] {
        let counted = try counts()
        var gaps: [String] = []
        let pending = try state().first("SELECT (SELECT COUNT(*) FROM folder_history)+(SELECT COUNT(*) FROM folder_arrived)")?.int(0) ?? 0
        if projectFiles, pending > 0 { gaps.append("\(pending) project files are still being placed on this Mac.") }
        // Review 14 Nov: every line the page says (what holds files back, what stays behind, named).
        let large = try control("tooLarge").flatMap(Int.init) ?? 0
        gaps += try pageLines().filter { large == 0 || $0 != profile.words.tooLarge(large) }
        var exclusions = profile.words.exclusions
        if large > 0 { exclusions.append(profile.words.tooLarge(large)) }
        return [CloudCoverage(sourceId: "files/" + profile.inventoryRow + "/" + profile.sourceId, inventoryRow: profile.inventoryRow,
                              complete: gaps.isEmpty, items: counted.files, bytes: counted.bytes, blockedReasons: gaps, exclusions: exclusions)]
    }
    public func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot { throw CloudFailure.unsupportedFormat }
    public func snapshotPages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
        do { let engine = try core(); return await engine.snapshotPages(cut: cut) } catch {
            let failure = error
            return AsyncThrowingStream { $0.finish(throwing: failure) }
        }
    }
    public func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let engine = try await self.core()
                    for try await operation in await engine.changes(after: after) {
                        for record in try await travelOperations([operation]) { continuation.yield(record) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }
    public func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
        var refused: [String] = [], reason: String?
        for operation in operations {
            do {
                if CloudFileDeleteRecords.isAbout(operation) {
                    // Review 15 Nov (MUST 3): a damaged, newer-format or misplaced about-record is a refusal of that one
                    // record (the sync core parks it and the pack goes on), and its removal is applied the safe way.
                    guard operation.domain == profile.domain else {
                        throw CloudRecordRefusal(operationIds: [operation.opId], reason: CloudFileDeleteRecords.aboutRefusal)
                    }
                    do { _ = try CloudFileDeleteRecords.read(operation) }
                    catch { CloudFileDeleteRecords.noteRefused(operation, in: try state()); throw error }
                    continue
                }
                _ = try Self.describe(operation, kind: profile)
            }
            catch let refusal as CloudRecordRefusal {
                if reason == nil { reason = refusal.reason }
                if refusal.reason == reason { refused += refusal.operationIds }
            }
        }
        if let reason { throw CloudRecordRefusal(operationIds: refused, reason: reason) }
        // Review 14 Nov (cost): below 2 GB free nothing that arrives is kept; the records wait (parked, tried again later)
        // and the page says why. Packs are one domain each, so memory and everything else keep arriving.
        if try checkDisk() { throw CloudRecordRefusal(operationIds: operations.map(\.opId), reason: Self.diskLowRefusal) }
        do { return try await CloudFileDeleteRecords.prepare(operations, files: files, engine: core()) }
        catch let failure as CloudFailure { if let refusal = Self.refusal(failure) { throw refusal }; throw failure }
    }
    /// The engine keeps the records and writes the copy; then each touched path is settled into his folder here.
    public func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
        try await applyPrepared(prepared, origin: origin, currentProjectHeads: false)
    }
    /// A verified current-file copy can place its final resources immediately;
    /// ordinary feed imports keep waiting until their history is fully read.
    func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin,
                       currentProjectHeads: Bool) async throws -> CloudImportReceipt {
        await enter()
        defer { leave() }
        let engine = try core()
        let old: Bool
        var cutoff: Int64?
        switch recoveryBoundary() {
        case .ordinary: old = false
        case .before(let at): cutoff = at; old = origin.committedAt.map { $0 < at } ?? true
        case .unreadable:
            throw CloudRecordRefusal(operationIds: prepared.operations.map(\.opId),
                reason: "Waiting: this Mac could not read when it recovered the folder's sync state.")
        }
        try noteRowsLeftByAnEarlierBuild()
        // Review 15 Nov (MUST 4, 5): this pack's about-records are saved first, each checked against the VERIFIED signer
        // of the pack. A forged one is refused before anything of the pack takes effect.
        try CloudFileDeleteRecords.takeAbouts(prepared.operations, signer: origin.deviceId, domain: profile.domain, in: state())
        await finishArrivedRemovals(engine: engine)
        let incoming = try prepared.operations.filter { !CloudFileDeleteRecords.isAbout($0) }.map { try Self.describe($0, kind: profile) }
        // A freshly signed-in Mac maps its project folders here, inside this job. The change goes through setRoots (old
        // writers fenced) and this job takes the new map as its own, or every write of the pack is refused as a root change.
        if let rootsResolver {
            let next = try await rootsResolver(incoming.compactMap { $0.relative.split(separator: "/").first.map(String.init) })
            if roots.isMany, next != roots.all {
                setRoots(next)
                arrivalJob = arrivalWriter; arrivalJobRoots = roots.all
            }
        }
        let sequence = Int64(origin.sequence.rawValue) ?? 0
        let moreProjectHistory = projectFiles && !currentProjectHeads ? await projectBacklogWaits?(origin.sequence) : nil
        if projectFiles, currentProjectHeads || moreProjectHistory != nil {
            let receipt = try await CloudFileDeleteRecords.apply(prepared, origin: origin, engine: engine,
                db: state(), row: profile.inventoryRow, retainingOnly: true)
            for (index, item) in incoming.enumerated() {
                if currentProjectHeads { try rememberCurrentProjectHead(item, signer: origin.deviceId) }
                // fix9 C10: the fresh-start rule follows the held item. A current-file list is published after the fresh
                // start, so its own time says nothing: each head made before the cutoff counts as old.
                let itemOld = old || (currentProjectHeads && cutoff.map { item.operation.createdAt < $0 } == true)
                try holdProjectHistory(item, signer: origin.deviceId, at: .init(sequence: sequence, index: Int64(index)),
                    listed: currentProjectHeads, old: itemOld)
            }
            if currentProjectHeads || moreProjectHistory == false { try await finishProjectHistory(engine: engine) }
            return receipt
        }
        // fix9 C09: while project history is still held, a live removal of a file this Mac holds no version of yet joins
        // that history: its newest head decides at the finish. Dropped here, the held older put would bring the file back.
        var heldRemovals = Set<String>(), heldPaths = Set<String>()
        if projectFiles {
            var backlog = await projectBacklogWaits?(nil)
            // Live, while older packs still wait: it takes effect now, and has its place in the order played at the finish.
            if backlog == true {
                for (index, item) in incoming.enumerated() {
                    try noteProjectEvent(item, signer: origin.deviceId, at: .init(sequence: sequence, index: Int64(index)), old: old)
                }
            }
            for item in incoming where item.archive {
                guard try await engine.currentVersion(sourceId: profile.sourceId, relative: item.relative) == nil else { continue }
                var held = try state().first("SELECT 1 FROM folder_history WHERE path=?", [.text(item.relative)]) != nil
                if !held {
                    if backlog == nil { backlog = false }
                    held = backlog == true
                }
                if held { heldRemovals.insert(item.operation.opId); heldPaths.insert(item.relative) }
            }
        }
        let announced = await deleteRuleAnnounced(origin.deviceId.lowercased())
        var travels: [String: CloudDeleteTravelRemoval] = [:], cloudOnly: Set<String> = []
        for item in incoming where item.archive && !heldRemovals.contains(item.operation.opId) {
            // From before a fresh start: the safe way, his file stays.
            let travel = old ? .intent(CloudFileDeleteRecords.safeIntent(item.operation, place: item.relative, signer: origin.deviceId))
                : CloudFileDeleteRecords.arrivedRemoval(item.operation, place: item.relative, signer: origin.deviceId,
                                                        announced: announced, in: try state())
            travels[item.operation.opId] = travel
            if case .intent(let intent) = travel, intent.scope == .cloud { cloudOnly.insert(item.relative) }
        }
        // His unsent edits are recorded first, so an arrival can never pass for a successor of an edit it never saw.
        if try hasReadCloud(), await everyMacUnderstands() {
            var localPaths = CloudProjectFoldersRules.LocalPaths()
            var changed: Set<String> = []
            for path in Set(incoming.map(\.relative)) where !cloudOnly.contains(path) && !heldPaths.contains(path) {
                guard profile.refusal(path) == nil, let permission = localPaths.permission(path, in: roots) else { continue }
                do { if try await settle(path, engine: engine, permission: permission) { changed.insert(path) } }
                catch CloudFailure.unsafeConfiguration {}
                catch CloudFailure.versionChanged {}
            }
            try await engine.captureKnownFiles(sourceId: profile.sourceId, paths: changed)
        }
        let receipt: CloudImportReceipt
        do { receipt = try await CloudFileDeleteRecords.apply(prepared, origin: origin, engine: engine, db: state(), row: profile.inventoryRow) }
        catch let failure as CloudFailure { if let refusal = Self.refusal(failure) { throw refusal }; throw failure }
        var seen: Set<String> = []
        var localPaths = CloudProjectFoldersRules.LocalPaths()
        var queued = Set<String>()
        for item in incoming where !item.archive && queued.insert(item.relative + "\n" + item.version).inserted {
            try CloudFileDeleteRecords.forgetCleared(item.relative, in: state())
            try noteArrived(item.relative, old: old)
            let mark = try deleteState().mark(at: item.relative)?.mark
            let caseClash = mark == nil && (CloudFolderDisk.caseClash(copyRoot, item.relative) || CloudFolderDisk.caseClash(roots, item.relative))
            if caseClash, !localPaths.allows(item.relative, in: roots) {
                // Git prevented the original beside placement. Keep that pending action across a restart.
                try setControl("caseClashBeside:" + item.relative, "1")
            }
            if mark == .onlyOnThisMac || caseClash {
                try state().run("""
                    INSERT OR IGNORE INTO folder_arrived_versions(path,version,hash,origin,at,case_clash) VALUES (?,?,?,?,?,?)
                    """, [.text(item.relative), .text(item.version), .text(item.hash), .text(origin.deviceId), .int(item.operation.createdAt), .int(caseClash ? 1 : 0)])
            }
            if old, mark == nil, localPaths.allows(item.relative, in: roots),
               try onlyListed(item.relative, hash: item.hash, createdAt: item.operation.createdAt) {
                try dropArrived(item.relative)
            }
        }
        var removals = false, heldAny = false
        for (index, item) in incoming.enumerated() where seen.insert(item.version + "\n" + item.relative).inserted {
            if item.archive, heldRemovals.contains(item.operation.opId) {
                try holdProjectHistory(item, signer: origin.deviceId, at: .init(sequence: sequence, index: Int64(index)), old: old)
                heldAny = true
                continue
            }
            if item.archive {
                let travel = travels[item.operation.opId]
                    ?? .intent(CloudFileDeleteRecords.safeIntent(item.operation, place: item.relative, signer: origin.deviceId))
                try removalArrived(path: item.relative, version: item.version, parents: item.parents, createdAt: item.operation.createdAt,
                                   device: origin.deviceId.lowercased(), travel: travel)
                removals = true
                continue
            }
            try await keptBeside(item, engine: engine)
        }
        // The removals of this pack, applied once (one walk of the folder, not one per removal). Never an error of the pack.
        if removals { await retryRemovalHeads(engine: engine) }
        if heldAny, await projectBacklogWaits?(nil) == false { try await finishProjectHistory(engine: engine) }
        try await placeArrivals(engine: engine)
        // 26 Dec: a removal of a version from this same pack applies once that version is placed: now, not at the next look,
        // or a version that arrives in between is compared with a file that is already deleted.
        if removals { await retryRemovalHeads(engine: engine) }
        return receipt
    }
    /// A version the engine kept beside the copy (made apart from the copy's version): the newer of the two goes into
    /// the copy (and from there into his folder); the other is kept 30 days.
    func keptBeside(_ item: Incoming, engine: BackendCloudBrainFiles) async throws {
        guard let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: item.relative), current.version != item.version,
              current.rawHash != item.hash, case .file(let copyBytes) = CloudFolderDisk.read(copyRoot, item.relative),
              BackendCloudBrainMemoryHash.bytes(copyBytes) == current.rawHash, let arrivedBytes = await engine.retainedBytes(item.hash) else { return }
        // 26 Dec: parents first, times only between versions made apart. The one in use was made on top of this one: it stays,
        // also at the same time (an edit with an old file date carries exactly its parent's time).
        if try await engine.follows(sourceId: profile.sourceId, relative: item.relative, from: current.parents, version: item.version) { return }
        // Made on top of the one in use, which itself only came into use from this same pack: it replaces it.
        let successor = item.parents.contains(current.version)
        let t = now()
        // 14 Dec: after a fresh start neither side counts as a first copy: only the time decides (rule J off; review M1).
        let fresh = projectFiles || startedFreshHere()
        let currentFirst = CloudBootFilesRules.firstCopy(parentless: current.parents.isEmpty, startedFresh: fresh)
        let arrivedFirst = CloudBootFilesRules.firstCopy(parentless: item.parents.isEmpty, startedFresh: fresh)
        let pick: CloudBootFilesNewest = successor ? .arrived
            : CloudBootFilesRules.newest(local: .init(at: current.createdAt, device: current.originDevice, firstCopy: currentFirst),
                                         arrived: .init(at: item.operation.createdAt, device: item.operation.originDevice, firstCopy: arrivedFirst), now: t)
        let key = itemKey(item.relative)
        if pick == .local {
            try keepVersion(itemKey: key, name: Self.name(item.relative), place: Self.place(item.relative), at: item.operation.createdAt,
                              device: item.operation.originDevice, content: arrivedBytes, now: t)
            return
        }
        // The arrived one is newer: it becomes the copy's bytes, then reaches his folder. Echo fix (14 Nov): the copy's
        // row ADOPTS the arrived version (an import), so nothing is journaled or uploaded again: the other Mac picked the
        // same version by the same rule, and both now hold it under one version id.
        try ordinaryDisk(item.relative, mirror: true) {
            try CloudFolderDisk.write(copyRoot, item.relative, bytes: arrivedBytes, expecting: current.rawHash)
        }
        CloudFolderDisk.setModified(copyRoot, item.relative, item.operation.createdAt)
        try await engine.adoptArrival(sourceId: profile.sourceId, relative: item.relative, version: item.version, parents: item.parents,
                                      createdAt: item.operation.createdAt, rawHash: item.hash, rawBytes: Int64(arrivedBytes.count),
                                      originDevice: item.operation.originDevice)
        // The one line: the other Mac's newer file is in use; this Mac's version is kept (placing it keeps the bytes).
        try state().run("INSERT OR REPLACE INTO folder_lines(path,device,kept_until,at) VALUES (?,?,?,?)",
                        [.text(item.relative), .text(item.operation.originDevice), .int(t + CloudBootFilesRules.keptFor), .int(t)])
        while try await engine.reconcile(sourceId: profile.sourceId, paths: [item.relative], limit: 16).remaining {}
    }
    /// A file that arrived under a name that differs only by capitals from one here ("plan.md" while "Plan.md" is
    /// here): the engine kept its bytes aside (`case-clash`); it is written beside the file here as
    /// "plan (from MacBook Pro).md" (once: the same bytes already beside it are not written again). True when handled.
    func keptBesideByCapitals(_ path: String, hash: String, origin: String, engine: BackendCloudBrainFiles,
                             permission original: CloudProjectFoldersRules.LocalPathPermission) async throws -> Bool {
        guard try await engine.currentVersion(sourceId: profile.sourceId, relative: path) == nil,
              let bytes = await engine.retainedBytes(hash), folderPresent() else { return false }
        let mac = await macName(origin.lowercased()) ?? "another device"
        let parent = (path as NSString).deletingLastPathComponent, name = Self.name(path)
        var localPaths = CloudProjectFoldersRules.LocalPaths()
        for number in 1...99 {
            let besideName = CloudFolderFormat.besideName(name, mac: mac, number: number)
            let beside = parent.isEmpty ? besideName : parent + "/" + besideName
            guard profile.refusal(beside) == nil else { return true }
            guard let permission = localPaths.permission(beside, in: roots) else { continue }
            switch CloudFolderDisk.read(roots, beside) {
            case .file(let there):
                if BackendCloudBrainMemoryHash.bytes(there) == hash { return true }
                continue
            case .blocked: continue
            case .absent:
                if CloudFolderDisk.caseClash(roots, beside) { continue }
                try ordinaryDisk(beside, mirror: false, unmarked: true) {
                    guard original.isCurrent(path, in: roots), permission.isCurrent(beside, in: roots) else { throw CloudFailure.versionChanged }
                    try CloudFolderDisk.write(roots, beside, bytes: bytes, expecting: nil)
                }
                dirty = true
                return true
            }
        }
        return false
    }
    public func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification {
        try await CloudFileDeleteRecords.verify(receipt, db: state(), engine: core(), keeper: keeper(), kind: profile.keeperKind)
    }
}

/// The Cloud folder owns its domain from the start and never takes part in a first saved copy: its records travel as
/// ordinary packs only (like instruction files).
extension BackendCloudFolder: CloudImportTurn {
    public nonisolated func importTurn(within patience: Duration, free: @escaping @Sendable () -> Void) async -> Bool {
        await jobs.turn(within: patience, free: free)
    }
}
extension BackendCloudFolder: CloudDomainWithoutSetup {
    public nonisolated var declaredDomains: Set<String> { [profile.domain] }
}

extension BackendCloudFolder: CloudDeleteOwning {
    func deleteState() throws -> CloudDeleteState {
        if let deleteStateMade { return deleteStateMade }
        let made = try CloudDeleteState(files: state())
        deleteStateMade = made
        return made
    }
    public func localMark(path: String) throws -> CloudLocalMark? { try deleteState().mark(at: path)?.mark }
    func rootUnavailable() throws -> Bool {
        // Project folders: a whole walk per arrival would be costly; a project not on this Mac simply waits (`locate`).
        if roots.isMany { return roots.all.isEmpty }
        let walk = CloudFolderWalk.run(roots, kind: profile)
        let hadFiles = try state().first("SELECT 1 FROM folder_base LIMIT 1") != nil
        return !walk.present || !walk.reliable || (walk.files.isEmpty && hadFiles)
    }
    /// J-7: bytes this place held before (the copy now, this Mac's own journal, or what arrived). One query (point 12).
    func wasCloudVersion(_ path: String, hash: String, engine: BackendCloudBrainFiles) async throws -> Bool {
        if case .file(let bytes) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(bytes) == hash { return true }
        return try await engine.knownVersion(sourceId: profile.sourceId, relative: path, rawHash: hash)
    }
    func deleteItem(_ path: String) -> CloudDeleteItem {
        .init(id: path, kind: profile.keeperKind, name: Self.name(path), place: path)
    }
    func personActor() async -> CloudDeleteActor {
        let name = await macName(deviceId) ?? "This Mac"
        return .init(by: .person, mac: deviceId, macName: name, at: now(), group: UUID().uuidString.lowercased())
    }
    func group(_ intent: CloudDeleteIntent, path: String) async -> CloudBinGroup {
        let name = await macName(intent.mac.lowercased()) ?? (intent.mac.lowercased() == deviceId ? "This Mac" : "Another of your devices")
        return .init(id: intent.group, by: intent.by, macName: name, session: intent.session, agent: intent.agent,
                     at: intent.at, items: [deleteItem(path)])
    }
    /// Durable metadata is kept until the engine's removal reaches the outbox; it is not consumed on reads. Review 15 Nov
    /// (decision 6 as changed): the gate is read again HERE, at send time, and the queue never waits for it. Closed: an
    /// "Everywhere" removal goes now in the old compatible form (no about-record); a "Cloud" removal is withdrawn (not
    /// sent; `withdrawCloudRemovals` puts the file back in sync). Nothing new-format ever reaches an older build.
    func travelOperations(_ operations: [CloudOperation]) async throws -> [CloudOperation] {
        var result: [CloudOperation] = []
        for operation in operations {
            if operation.kind == .archive {
                let path = String(operation.source.recordId.dropFirst(("file/" + profile.sourceId + "/").count))
                let intent = try CloudFileDeleteRecords.intent(for: operation, place: path, in: state())
                if intent == nil, try state().first("SELECT 1 FROM file_delete_sending WHERE place=?", [.text(path)]) != nil {
                    // Never attach a newer delete's intent to an older journal entry at the same path.
                    // The owner wakes this same pump again as soon as the exact operation id is bound.
                    throw CloudFailure.unavailable
                }
                if let intent {
                    if try CloudFileDeleteRecords.isWithdrawn(operation, in: state()) { continue }
                    if await deleteRuleOpen() { result.append(try CloudFileDeleteRecords.operation(operation, intent: intent)) }
                    else if intent.scope == .cloud {
                        let parents = (try? Self.describe(operation, kind: profile))?.parents ?? []
                        try CloudFileDeleteRecords.withdraw(operation, place: path, parents: parents, in: state())
                        dirty = true
                        continue
                    }
                }
            }
            result.append(operation)
        }
        return result
    }
    /// Record the journal's exact removal id before exposing it to the pump.
    func rememberRemovalMetadata(_ path: String, intent: CloudDeleteIntent, engine: BackendCloudBrainFiles) async throws {
        if let row = try state().first("SELECT body,after_seq FROM file_delete_sending WHERE place=?", [.text(path)]), let bytes = row.data(0) {
            let saved = try JSONDecoder().decode(CloudDeleteIntent.self, from: bytes)
            var sequence = row.int(1), found = false
            while let resource = try await engine.journalResource(after: sequence) {
                sequence = resource.sequence
                guard resource.relative == path, resource.kind == .archive else { continue }
                let (operation, _) = try await engine.operation(resource, index: 0)
                try CloudFileDeleteRecords.saveAbout(CloudFileDeleteRecords.operation(operation, intent: saved), signer: deviceId, in: state())
                found = true
                break
            }
            guard found else { throw CloudFailure.unavailable }
        }
        try state().run("DELETE FROM file_delete_sending WHERE place=?", [.text(path)])
        engine.hub.post()
    }

    /// The single-item removal (review 15 Nov, MUST 1). Its intent is written HERE and lives only inside this call: any
    /// failure before the engine has journaled the removal clears it and undoes what was done (the private copy and his
    /// file come back, the Bin entry goes), so a press that showed an error can never delete anything afterwards. Only a
    /// crash past the Bin step leaves an intent, and only such an intent is resumed after a restart.
    /// `wasHere`: his file was in the folder when the act began (false for a removal an AI already made in the folder).
    func removeItem(_ path: String, intent: CloudDeleteIntent, engine: BackendCloudBrainFiles, wasHere: Bool = true) async throws {
        // 31 Dec: only a file that stands here when the act begins is put back by a failed one. "Everywhere" on a file he had
        // already removed here by hand ("Not on this Mac") failed after the Bin step and wrote that file into his folder.
        var wasHere = wasHere
        if case .absent = CloudFolderDisk.read(roots, path) { wasHere = false }
        guard profile.refusal(path) == nil, !CloudFolderDisk.caseClash(roots, path), !CloudFolderDisk.caseClash(copyRoot, path),
              try hasReadCloud(), await everyMacUnderstands() else { throw CloudFailure.unavailable }
        if intent.scope == .cloud, !(await deleteRuleOpen()) { throw NativeRPCError.invalidArguments(CloudDeleteWords.cloudNeedsUpdatedMacs) }
        try CloudFileDeleteRecords.forgetCleared(path, in: state())
        try deleteState().putIntent(intent)
        do {
            if intent.scope == .everywhere, case .file(let local) = CloudFolderDisk.read(roots, path) {
                try deleteState().clearMark(at: path)
                var copyHash: String?
                if case .file(let copy) = CloudFolderDisk.read(copyRoot, path) { copyHash = BackendCloudBrainMemoryHash.bytes(copy) }
                let hash = BackendCloudBrainMemoryHash.bytes(local)
                if hash != copyHash {
                    if case .file(let copy) = CloudFolderDisk.read(copyRoot, path) {
                        try keepVersion(itemKey: itemKey(path), name: Self.name(path), place: Self.place(path), at: now(), device: deviceId, content: copy, now: now())
                    }
                    try ordinaryDisk(path, mirror: true) {
                        try CloudFolderDisk.write(copyRoot, path, bytes: local, expecting: copyHash, cloneFrom: cloneSource(folderFile: path))
                    }
                }
                while try await engine.reconcile(sourceId: profile.sourceId, paths: [path], limit: 4096).remaining {}
            }
            try await journalRemoval(path, intent: intent, engine: engine)
        } catch {
            if try await engine.currentVersion(sourceId: profile.sourceId, relative: path) == nil, try CloudFileDeleteRecords.binned(place: path, in: state()) != nil {
                // The engine journaled the removal after all: it is done; only its bookkeeping is finished.
                await finishJournaled(path, intent: intent, engine: engine)
                return
            }
            await abandonRemoval(path, scope: intent.scope, engine: engine, restoreLocal: wasHere)
            throw error
        }
    }
    /// Undo an act that never reached the engine's journal: the intent and its markers go, the private copy comes back
    /// if it was removed, his file comes back if this act removed it, and a Bin entry for a file still here goes.
    /// Final look (point 2): its own markers are cleared LAST, after everything is put back; an undo that fails half-way
    /// (a disk error) stays recorded (`file_delete_undo`) and the next look's recovery runs it again, never the delete.
    func abandonRemoval(_ path: String, scope: CloudDeleteScope, engine: BackendCloudBrainFiles, restoreLocal: Bool) async {
        do {
            try state().run("INSERT OR REPLACE INTO file_delete_undo(place,scope,restore) VALUES (?,?,?)",
                            [.text(path), .text(scope.rawValue), .int(restoreLocal ? 1 : 0)])
            let binned = try CloudFileDeleteRecords.binned(place: path, in: state())
            if let binned, try await engine.currentVersion(sourceId: profile.sourceId, relative: path) != nil {
                let bytes = keeper().content(kind: profile.keeperKind, sha256: binned)
                if case .absent = CloudFolderDisk.read(copyRoot, path), let bytes {
                    try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.write(copyRoot, path, bytes: bytes, expecting: nil) }
                }
                if scope == .everywhere, restoreLocal, case .absent = CloudFolderDisk.read(roots, path), let bytes {
                    try ordinaryDisk(path, mirror: false) { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: nil) }
                }
                if case .file = CloudFolderDisk.read(roots, path), try keeper().bin(itemKey: itemKey(path))?.sha256 == binned {
                    try takeFromBin(itemKey(path), now: now())
                    try state().run("DELETE FROM file_delete_bin WHERE place=?", [.text(path)])
                }
            }
            try deleteState().clearIntent(at: path)
            try state().run("DELETE FROM file_delete_binned WHERE place=?", [.text(path)])
            try state().run("DELETE FROM file_delete_sending WHERE place=?", [.text(path)])
            try state().run("DELETE FROM file_delete_undo WHERE place=?", [.text(path)])
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
    }
    /// One removal of this Mac: Bin first, then his file (Everywhere), then the private copy, then the engine journals it.
    /// Everything up to the journal can throw (the caller undoes it); after the journal nothing shows an error.
    func journalRemoval(_ path: String, intent: CloudDeleteIntent, engine: BackendCloudBrainFiles) async throws {
        // Pin the format for this act. A gate change during an await must never turn Cloud into old Everywhere.
        let modern = await deleteRuleOpen()
        if intent.scope == .cloud, !modern { throw NativeRPCError.invalidArguments(CloudDeleteWords.cloudNeedsUpdatedMacs) }
        if let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path) {
            var retained: Data?
            if case .file(let bytes) = CloudFolderDisk.read(copyRoot, path) { retained = bytes }
            else if let binned = try keeper().bin(itemKey: itemKey(path)), binned.sha256 == current.rawHash {
                // A crash after the copy went, before the journal: the copy is made again from the Bin to finish.
                retained = keeper().content(kind: profile.keeperKind, sha256: binned.sha256)
                if let retained { try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.write(copyRoot, path, bytes: retained, expecting: nil) } }
            }
            guard let bytes = retained, BackendCloudBrainMemoryHash.bytes(bytes) == current.rawHash else { throw CloudFailure.unavailable }
            let local = CloudFolderDisk.read(roots, path)
            if case .blocked = local { throw CloudFailure.unsafeConfiguration }
            if intent.scope == .everywhere, case .file(let data) = local, BackendCloudBrainMemoryHash.bytes(data) != current.rawHash { throw CloudFailure.versionChanged }
            guard try ensureSafetyCopy() else { throw CloudFailure.unavailable }
            try keepBinnedHistory(path, replacingWith: BackendCloudBrainMemoryHash.bytes(bytes))
            try keeper().binPut(kind: profile.keeperKind, itemKey: itemKey(path), name: Self.name(path), place: Self.place(path), path: path,
                                removedAt: intent.at, device: intent.mac, content: bytes, shown: profile.listed(path), now: now())
            try CloudFileDeleteRecords.rememberBin(await group(intent, path: path), place: path, in: state())
            // Past the Bin step: only from here does a crash leave an intent that a restart resumes.
            try state().run("INSERT OR REPLACE INTO file_delete_binned(place,hash) VALUES (?,?)", [.text(path), .text(current.rawHash)])
            try crashPointForTests?("press:afterBin")
            if intent.scope == .everywhere, case .file(let data) = local {
                try ordinaryDisk(path, mirror: false) { try CloudFolderDisk.remove(roots, path, expecting: BackendCloudBrainMemoryHash.bytes(data)) }
            }
            // The pump can wake DURING reconcile. Persist attribution first, then bind its exact journal id.
            if modern {
                let after = try await engine.snapshotBegin()
                try state().run("INSERT OR REPLACE INTO file_delete_sending(place,body,after_seq) VALUES (?,?,?)",
                    [.text(path), .blob(try JSONEncoder().encode(intent)), .int(after)])
            }
            try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.remove(copyRoot, path, expecting: current.rawHash) }
            try crashPointForTests?("press:afterCopy")
            while try await engine.reconcile(sourceId: profile.sourceId, paths: [path], limit: 4096).remaining {}
            guard try await engine.currentVersion(sourceId: profile.sourceId, relative: path) == nil else { throw CloudFailure.unavailable }
        } else {
            // Nothing in the Cloud to remove: only a journaled removal of this act (a crash before its bookkeeping) is
            // finished. An item that was never in the Cloud is refused (and its intent cleared by the caller).
            guard try CloudFileDeleteRecords.binned(place: path, in: state()) != nil else { throw CloudFailure.unavailable }
        }
        await finishJournaled(path, intent: intent, engine: engine)
    }
    /// After the engine journaled the removal: bind its about-record, then clear the act. Never an error for the person;
    /// what fails here stays for the next look's recovery (the intent is past the Bin step).
    func finishJournaled(_ path: String, intent: CloudDeleteIntent, engine: BackendCloudBrainFiles) async {
        do {
            try await rememberRemovalMetadata(path, intent: intent, engine: engine)
            try setBase(path, nil)
            // Point 9: "Only on this Mac" only where this Mac has the file.
            if intent.scope == .cloud, case .file = CloudFolderDisk.read(roots, path) {
                try deleteState().putMark(.init(place: path, mark: .onlyOnThisMac, at: intent.at))
            } else { try deleteState().clearMark(at: path) }
            try deleteState().clearIntent(at: path)
            try state().run("DELETE FROM file_delete_binned WHERE place=?", [.text(path)])
            try state().run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
        dirty = true
    }
    /// One press or tool call: each item on its own, one group. An item that fails is named in the log and the rest go on
    /// (an AI working alone must not be stopped by one file); the group lists what was removed. Throws only when nothing
    /// could be removed.
    public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
        await enter(); defer { leave() }
        let engine = try core()
        guard !items.isEmpty, Set(items.map(\.id)).count == items.count, items.allSatisfy({ profile.refusal($0.id) == nil }) else { throw CloudFailure.invalidRequest }
        if scope == .cloud, !(await deleteRuleOpen()) { throw NativeRPCError.invalidArguments(CloudDeleteWords.cloudNeedsUpdatedMacs) }
        await finishArrivedRemovals(engine: engine)
        var removed: [CloudDeleteItem] = [], failed: [String] = [], first: Error?
        for item in items {
            do {
                try CloudFileDeleteRecords.setRowError(item.id, nil, at: now(), in: state())
                try await removeItem(item.id, intent: actor.intent(place: item.id, scope: scope), engine: engine)
                removed.append(item)
            } catch {
                first = first ?? error
                failed.append(Self.name(item.id))
                // The answer names what was not removed: the page reads it per row from `rowErrors()`.
                try? CloudFileDeleteRecords.setRowError(item.id, CloudFileDeleteRecords.notRemovedLine, at: now(), in: state())
            }
        }
        if !failed.isEmpty {
            CloudSyncDiagnostics.shared.info("\(profile.label) delete: \(removed.count) removed, not removed: " + CloudFolderFormat.names(failed))
        }
        if removed.isEmpty, let first { throw first }
        return .init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent, at: actor.at, items: removed)
    }
    public func notHere() async throws -> [CloudNotHereItem] {
        try deleteState().marks().filter { profile.listed($0.place) }.map { .init(item: deleteItem($0.place), mark: $0.mark, at: $0.at) }
    }
    /// The one line per row whose delete did not happen, by item id (a "Cloud" delete withdrawn because an older Mac
    /// appeared says `CloudDeleteWords.cloudNeedsUpdatedMacs`; an item that failed in a press says it was kept). The
    /// line goes when the person acts on that row again.
    public func rowErrors() throws -> [String: String] { try CloudFileDeleteRecords.rowErrors(in: state()) }
    /// Decision 6 as changed: a "Cloud" removal withdrawn at send time. Nothing was removed from the Cloud (the removal
    /// never left this Mac); this Mac's copy and engine come back on top of the version the other Macs hold, the "Only
    /// on this Mac" mark, Bin entry and intent go, and the file syncs normally again from the next reconcile.
    func withdrawCloudRemovals(engine: BackendCloudBrainFiles) async {
        do {
            for row in try state().rows("SELECT operation,place,parents FROM file_delete_withdrawn WHERE done=0") {
                let path = row.text(1)
                do {
                    if try await engine.currentVersion(sourceId: profile.sourceId, relative: path) == nil {
                        var bytes: Data?, here = false
                        if case .file(let local) = CloudFolderDisk.read(roots, path) { bytes = local; here = true }
                        else if let kept = try keeper().bin(itemKey: itemKey(path)) { bytes = keeper().content(kind: profile.keeperKind, sha256: kept.sha256) }
                        if let bytes {
                            if case .absent = CloudFolderDisk.read(copyRoot, path) {
                                try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.write(copyRoot, path, bytes: bytes, expecting: nil) }
                            }
                            await engine.setNextParents(sourceId: profile.sourceId, relative: path, parents: BackendCloudBrainFiles.strings(row.text(2)))
                            try setBase(path, Base(hash: BackendCloudBrainMemoryHash.bytes(bytes), bytes: Int64(bytes.count),
                                                   modified: CloudFolderDisk.modified(roots, path) ?? now()))
                            // In the Cloud, not on this Mac when he has no file here; otherwise simply in sync.
                            if here { try deleteState().clearMark(at: path) }
                            else { try deleteState().putMark(.init(place: path, mark: .notOnThisMac, at: now())) }
                            while try await engine.reconcile(sourceId: profile.sourceId, paths: [path], limit: 4096).remaining {}
                        }
                        if try keeper().bin(itemKey: itemKey(path)) != nil { try takeFromBin(itemKey(path), now: now()) }
                        try state().run("DELETE FROM file_delete_bin WHERE place=?", [.text(path)])
                    }
                    try deleteState().clearIntent(at: path)
                    try state().run("DELETE FROM file_delete_binned WHERE place=?", [.text(path)])
                    try CloudFileDeleteRecords.setRowError(path, CloudDeleteWords.cloudNeedsUpdatedMacs, at: now(), in: state())
                    try state().run("UPDATE file_delete_withdrawn SET done=1 WHERE operation=?", [.text(row.text(0))])
                    dirty = true
                } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
            }
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
    }
    public func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
        await enter(); defer { leave() }
        let engine = try core()
        guard folderPresent() else { throw CloudFailure.unavailable }
        await finishArrivedRemovals(engine: engine)
        var restored: [CloudDeleteItem] = []
        for item in items {
            let path = item.id
            guard profile.refusal(path) == nil else { throw CloudFailure.invalidRequest }
            try CloudFileDeleteRecords.setRowError(path, nil, at: now(), in: state())
            try CloudFileDeleteRecords.forgetCleared(path, in: state())
            if to == .cloud {
                guard case .file(let local) = CloudFolderDisk.read(roots, path) else { throw CloudFailure.unavailable }
                // A Cloud-scope removal archived the copy: fresh capture inherits that removal's version.
                try ordinaryDisk(path, mirror: true) {
                    if case .file(let old) = CloudFolderDisk.read(copyRoot, path) {
                        try CloudFolderDisk.remove(copyRoot, path, expecting: BackendCloudBrainMemoryHash.bytes(old))
                    }
                    try CloudFolderDisk.write(copyRoot, path, bytes: local, expecting: nil, cloneFrom: cloneSource(folderFile: path))
                }
                try setBase(path, Base(hash: BackendCloudBrainMemoryHash.bytes(local), bytes: Int64(local.count), modified: CloudFolderDisk.modified(roots, path) ?? now()))
                let before = try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.version
                while try await engine.reconcile(sourceId: profile.sourceId, paths: [path], limit: 4096).remaining {}
                if try await engine.currentVersion(sourceId: profile.sourceId, relative: path)?.version == before {
                    _ = try await engine.resend(sourceId: profile.sourceId, relative: path)
                }
                try deleteState().clearMark(at: path)
            } else {
                guard case .file(let bytes) = CloudFolderDisk.read(copyRoot, path) else { throw CloudFailure.unavailable }
                let local = CloudFolderDisk.read(roots, path)
                var hash: String?
                if case .blocked = local { throw CloudFailure.unsafeConfiguration }
                if case .file(let held) = local {
                    guard try ensureSafetyCopy() else { throw CloudFailure.unavailable }
                    try keepMine(path, at: now(), content: held, now: now())
                    hash = BackendCloudBrainMemoryHash.bytes(held)
                }
                try ordinaryDisk(path, mirror: false) { try CloudFolderDisk.write(roots, path, bytes: bytes, expecting: hash) }
                try deleteState().clearMark(at: path)
                try setBase(path, Base(hash: BackendCloudBrainMemoryHash.bytes(bytes), bytes: Int64(bytes.count), modified: CloudFolderDisk.modified(roots, path) ?? now()))
            }
            try takeFromBin(itemKey(path), now: now())
            restored.append(item)
        }
        return restored
    }
    /// The group a Bin entry belongs to (its press, or one group per Mac and day for entries from before the rule).
    func binGroupId(_ kept: CloudFolderKept) throws -> String {
        try CloudFileDeleteRecords.group(place: kept.path, in: state())?.id
            ?? CloudFileDeleteRecords.legacyGroupId(mac: kept.device, at: kept.at, era: .beforeNewRule)
    }
    public func binGroups() async throws -> [CloudBinGroup] {
        var groups: [CloudBinGroup] = []
        for kept in try bin() where profile.listed(kept.path) {
            if let group = try CloudFileDeleteRecords.group(place: kept.path, in: state()) { groups.append(group) }
            else {
                let name = await macName(kept.device.lowercased()) ?? "Another of your devices"
                groups.append(CloudFileDeleteRecords.legacyGroup(item: deleteItem(kept.path), mac: kept.device,
                    macName: name, at: kept.at, era: .beforeNewRule))
            }
        }
        return CloudFileDeleteRecords.merge(groups)
    }
    /// "Put back all" (review 15 Nov, point 11): the owner's only way back from a large AI delete. Every Bin entry of the
    /// group comes back, an artifact's description too; one that fails is named in the log and the rest go on. Answers
    /// what came back (the page compares with the group for what did not).
    public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
        var restored: [CloudDeleteItem] = [], failed: [String] = []
        for kept in try bin() {
            guard try binGroupId(kept) == group else { continue }
            do {
                if try await putBack(path: kept.path) { if profile.listed(kept.path) { restored.append(deleteItem(kept.path)) } }
                else if profile.listed(kept.path) { failed.append(kept.name) }
            } catch { if profile.listed(kept.path) { failed.append(kept.name) } }
        }
        if !failed.isEmpty {
            CloudSyncDiagnostics.shared.info("\(profile.label) Put back all: \(restored.count) back, not back: " + CloudFolderFormat.names(failed))
        }
        return restored
    }
    public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
        await enter(); defer { leave() }
        for item in items {
            guard profile.refusal(item.id) == nil else { throw CloudFailure.invalidRequest }
            try CloudFileDeleteRecords.deleteForGood(keeper(), itemKey: itemKey(item.id))
            try state().run("DELETE FROM file_delete_bin WHERE place=?", [.text(item.id)])
        }
    }

    // MARK: Removals that arrived (review 15 Nov, MUST 2 and 7)

    /// Every saved arrived removal on its own: one that fails waits for the next look and stops nothing; one that can
    /// never apply (never in the Cloud here, unreadable, a path the folder never carries) is dropped with one log line.
    func retryRemovalHeads(engine: BackendCloudBrainFiles) async {
        do {
            let heads = try CloudFileDeleteRecords.heads(in: state(), label: profile.label)
            guard !heads.isEmpty, try !rootUnavailable() else { return }
            var localPaths = CloudProjectFoldersRules.LocalPaths()
            for head in heads {
                guard let permission = localPaths.permission(head.place, in: roots) else { continue }
                do { try await applyHead(head, engine: engine, permission: permission) }
                catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
            }
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
    }
    func dropHead(_ head: CloudFileDeleteRecords.Head, why: String) throws {
        try CloudFileDeleteRecords.dropHead(place: head.place, in: state())
        CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: an arrived removal of \(Self.name(head.place)) was dropped (\(why)); nothing was removed")
    }
    func applyHead(_ head: CloudFileDeleteRecords.Head, engine: BackendCloudBrainFiles,
                   permission: CloudProjectFoldersRules.LocalPathPermission) async throws {
        let path = head.place
        guard profile.refusal(path) == nil else { return try dropHead(head, why: "this file does not travel") }
        guard let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path) else {
            return try dropHead(head, why: "it was never in the Cloud on this Mac")
        }
        // An edit made on top of the removed version wins (ancestry, never dates).
        guard head.parents.contains(current.version) else { return }
        let travel: CloudDeleteTravelRemoval
        do { travel = try head.travel } catch { return try dropHead(head, why: "it could not be read") }
        let local = CloudFolderDisk.read(roots, path)
        if case .blocked = local { return }
        var cloudScope = false
        if case .intent(let intent) = travel, intent.scope == .cloud { cloudScope = true }
        // Older than this Mac's join: his file that was here before stays. One the first read placed itself (the list of
        // current files can be older than the delete) goes the way of every arrived removal, into the Bin.
        if let boundary = try projectHistoryBoundary(), head.at < boundary {
            var placed = false
            // Also an earlier version sync placed: the removed one arrived in the same pack and is placed first (below).
            if case .file(let bytes) = local { placed = try placedHere(path, hash: BackendCloudBrainMemoryHash.bytes(bytes)) }
            if !placed { cloudScope = true }
        }
        // Recovery already compares the saved service boundary and the exact parent bytes below.
        // A later local join/clock must not reclassify a removal committed after that recovery.
        if projectFiles, !startedFreshHere(), case .file = local,
           (CloudFolderDisk.modified(roots, path) ?? 0) > head.at { cloudScope = true }
        // 15 Dec: removed on another Mac before this kind's fresh start here, and saved by an earlier build: his file stays.
        switch recoveryBoundary() {
        case .ordinary: break
        case .before(let cutoff): if head.at < cutoff { cloudScope = true }
        case .unreadable: return
        }
        let binGroup: CloudBinGroup
        if case .intent(let intent) = travel { binGroup = await group(intent, path: path) }
        else {
            let name = await macName(head.mac.lowercased()) ?? "Another of your devices"
            binGroup = CloudFileDeleteRecords.legacyGroup(item: deleteItem(path), mac: head.mac, macName: name, at: head.at, era: .olderVersion)
        }
        guard permission.isCurrent(path, in: roots) else { return }
        if cloudScope {
            // Scope Cloud never touches a device's file, including a differing local edit. The Cloud copy goes to the Bin.
            if case .file(let bytes) = CloudFolderDisk.read(copyRoot, path) {
                guard try ensureSafetyCopy() else { return }
                try keepBinnedHistory(path, replacingWith: BackendCloudBrainMemoryHash.bytes(bytes))
                try keeper().binPut(kind: profile.keeperKind, itemKey: itemKey(path), name: Self.name(path), place: Self.place(path), path: path,
                    removedAt: head.at, device: head.mac, content: bytes, shown: profile.listed(path), now: now())
                try CloudFileDeleteRecords.rememberBin(binGroup, place: path, in: state())
            }
            // Point 9: "Only on this Mac" only where this Mac has the file; with no file there is nothing to bring back.
            if case .file = local { try deleteState().putMark(.init(place: path, mark: .onlyOnThisMac, at: head.at)) }
            else { try deleteState().clearMark(at: path) }
        } else {
            if case .file(let bytes) = local, BackendCloudBrainMemoryHash.bytes(bytes) != current.rawHash { return }
            guard try ensureSafetyCopy() else { return }
            let retained: Data?
            if case .file(let bytes) = local { retained = bytes }
            else { retained = await engine.retainedBytes(current.rawHash) }
            guard let bytes = retained, permission.isCurrent(path, in: roots) else { return }
            try keepBinnedHistory(path, replacingWith: BackendCloudBrainMemoryHash.bytes(bytes))
            try keeper().binPut(kind: profile.keeperKind, itemKey: itemKey(path), name: Self.name(path), place: Self.place(path), path: path,
                removedAt: head.at, device: head.mac, content: bytes, shown: profile.listed(path), now: now())
            try CloudFileDeleteRecords.rememberBin(binGroup, place: path, in: state())
            if case .file = local {
                try ordinaryDisk(path, mirror: false) {
                    try crashPointForTests?("arrival:beforeLocalRemoval")
                    try CloudFolderDisk.removeArrived(roots, path, expecting: current.rawHash, byteCount: bytes.count) {
                        permission.isCurrent(path, in: roots)
                    }
                }
            }
            try deleteState().clearMark(at: path)
        }
        // MUST 7: the private copy's removal and the engine's "removed" are one step. The marker below is read before
        // anything reconciles (`finishArrivedRemovals`), so a crash between them never journals a removal of this Mac.
        try state().run("INSERT OR REPLACE INTO file_delete_applying(place) VALUES (?)", [.text(path)])
        try crashPointForTests?("arrival:beforeCopy")
        if case .file(let copy) = CloudFolderDisk.read(copyRoot, path) {
            guard BackendCloudBrainMemoryHash.bytes(copy) == current.rawHash else {
                try state().run("DELETE FROM file_delete_applying WHERE place=?", [.text(path)]); return
            }
            try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.remove(copyRoot, path, expecting: current.rawHash) }
        }
        try crashPointForTests?("arrival:afterCopy")
        try await finishHead(head, engine: engine)
    }
    func finishHead(_ head: CloudFileDeleteRecords.Head, engine: BackendCloudBrainFiles) async throws {
        try await engine.adoptRemoval(sourceId: profile.sourceId, relative: head.place, version: head.version,
            parents: head.parents, createdAt: head.at, originDevice: head.mac)
        try setBase(head.place, nil)
        try state().run("DELETE FROM folder_gone WHERE path=?", [.text(head.place)])
        try CloudFileDeleteRecords.dropHead(place: head.place, in: state())
    }
    /// Arrived removals whose private copy was being removed when the app stopped: finished (copy, then the engine's
    /// "removed") before anything can reconcile and read the missing copy as this Mac's own removal.
    func finishArrivedRemovals(engine: BackendCloudBrainFiles) async {
        do {
            for row in try state().rows("SELECT place FROM file_delete_applying") {
                let path = row.text(0)
                do {
                    guard let head = try CloudFileDeleteRecords.head(place: path, in: state()) else {
                        try state().run("DELETE FROM file_delete_applying WHERE place=?", [.text(path)]); continue
                    }
                    guard let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path) else {
                        // The engine already holds the removal: only the bookkeeping is left.
                        try setBase(path, nil)
                        try CloudFileDeleteRecords.dropHead(place: path, in: state())
                        continue
                    }
                    guard head.parents.contains(current.version) else {
                        try state().run("DELETE FROM file_delete_applying WHERE place=?", [.text(path)]); continue
                    }
                    if case .file(let copy) = CloudFolderDisk.read(copyRoot, path) {
                        guard BackendCloudBrainMemoryHash.bytes(copy) == current.rawHash else {
                            try state().run("DELETE FROM file_delete_applying WHERE place=?", [.text(path)]); continue
                        }
                        try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.remove(copyRoot, path, expecting: current.rawHash) }
                    }
                    try await finishHead(head, engine: engine)
                } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
            }
        } catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
    }

    // MARK: This Mac's own removals after a restart (review 15 Nov, MUST 1 and 2)

    /// Resumes ONLY removals already past the Bin step (a crash in the middle of an act). An intent that never reached the
    /// Bin is dropped; one whose file or Cloud version changed since is dropped too (his newer bytes win, never applied
    /// later). Each on its own: none can stop the look.
    func recoverDeleteIntents(engine: BackendCloudBrainFiles) async {
        guard folderPresent() else { return }
        let rows: [DeckMemoryRow]
        do { rows = try state().rows("SELECT place FROM cloud_delete_intents") }
        catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error); return }
        for row in rows {
            let path = row.text(0)
            var scope = CloudDeleteScope.cloud
            do {
                guard let intent = try deleteState().intent(at: path) else { continue }
                scope = intent.scope
                // An undo that failed half-way is finished, never the delete it undoes.
                if let undo = try CloudFileDeleteRecords.undoPending(path, in: state()) {
                    await abandonRemoval(path, scope: undo.scope, engine: engine, restoreLocal: undo.restore); continue
                }
                if case .blocked = CloudFolderDisk.read(roots, path) { continue }
                guard profile.refusal(path) == nil, let binned = try CloudFileDeleteRecords.binned(place: path, in: state()) else {
                    try deleteState().clearIntent(at: path)
                    CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: an unfinished delete of \(Self.name(path)) that never reached the Bin was dropped; nothing was removed")
                    continue
                }
                if let current = try await engine.currentVersion(sourceId: profile.sourceId, relative: path) {
                    var changed = current.rawHash != binned
                    if intent.scope == .everywhere, case .file(let local) = CloudFolderDisk.read(roots, path), BackendCloudBrainMemoryHash.bytes(local) != binned { changed = true }
                    if case .file(let copy) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(copy) != binned { changed = true }
                    if changed {
                        await abandonRemoval(path, scope: intent.scope, engine: engine, restoreLocal: false)
                        CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: an unfinished delete of \(Self.name(path)) was dropped because the file changed since; it is kept")
                        continue
                    }
                }
                try await journalRemoval(path, intent: intent, engine: engine)
            } catch {
                if (try? await engine.currentVersion(sourceId: profile.sourceId, relative: path)) == nil { continue }
                await abandonRemoval(path, scope: scope, engine: engine, restoreLocal: false)
                CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: an unfinished delete of \(Self.name(path)) could not be finished and was dropped; nothing more was removed")
            }
        }
    }

    // MARK: The once-only switch-over (spec E; review 15 Nov, MUST 2 and 8)

    /// Never an error of the look: a migration that cannot run now (no safety copy yet) is tried at the next look.
    func migrateDeleteRule(engine: BackendCloudBrainFiles) async {
        do { try await migrateDeleteRuleBody(engine: engine) }
        catch { _ = CloudSyncDiagnostics.shared.report(profile.label, error) }
    }
    /// One-time switch-over. A failed safety copy leaves every old row untouched and retries later. Every old row is
    /// removed as soon as it is handled, so a re-run after a half-way failure never handles it a second time.
    func migrateDeleteRuleBody(engine: BackendCloudBrainFiles) async throws {
        guard try control("deleteRuleMigrated") == nil else { return }
        if try control("deleteMigrationSafety") == nil {
            try setControl("safetyCopy", nil)
            guard try ensureSafetyCopy() else { return }
            try setControl("deleteMigrationSafety", "1")
        }
        let db = try state()
        func exists(_ table: String) throws -> Bool { try db.first("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [.text(table)]) != nil }
        let hasHeld = try exists("folder_held"), hasConfirmed = try exists("folder_confirmed")
        var intended = 0, marked = 0, held = 0, previouslyGone = 0
        let oldBinCount = try keeper().binAll(kind: profile.keeperKind).count
        let migrationWalk = CloudFolderWalk.run(roots, kind: profile)
        let mayMark = migrationWalk.present && migrationWalk.reliable && !migrationWalk.files.isEmpty
        // E1, intended: the old build's Remove press writes `folder_confirmed` (its storeRemove unlinked the file and the
        // next look would have sent it). Sent as Everywhere when the file is still gone and the copy still holds the
        // bytes both last agreed on; otherwise nothing travels.
        if hasConfirmed {
            for row in try db.rows("SELECT path FROM folder_confirmed") {
                let path = row.text(0)
                do {
                    if profile.refusal(path) == nil, case .absent = CloudFolderDisk.read(roots, path), let known = try base(path),
                       case .file(let copy) = CloudFolderDisk.read(copyRoot, path), BackendCloudBrainMemoryHash.bytes(copy) == known.hash {
                        let actor = await personActor()
                        try await removeItem(path, intent: actor.intent(place: path, scope: .everywhere), engine: engine, wasHere: false)
                        intended += 1
                    }
                } catch {
                    CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: the earlier Remove of \(Self.name(path)) was not sent; the file is kept in the Cloud")
                }
                try db.run("DELETE FROM folder_confirmed WHERE path=?", [.text(path)])
                try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
            }
        }
        // E1, by hand: every other queued absence is a local mark.
        for row in try db.rows("SELECT path FROM folder_gone") {
            let path = row.text(0)
            if mayMark, case .absent = CloudFolderDisk.read(roots, path), try deleteState().mark(at: path) == nil {
                try deleteState().putMark(.init(place: path, mark: .notOnThisMac, at: now())); marked += 1
            }
            try db.run("DELETE FROM folder_gone WHERE path=?", [.text(path)])
        }
        if hasHeld {
            for row in try db.rows("SELECT path,version,parents,created_at,device FROM folder_held") {
                let path = row.text(0)
                if case .file(let bytes) = CloudFolderDisk.read(roots, path) {
                    var expecting: String?
                    if case .file(let copy) = CloudFolderDisk.read(copyRoot, path) { expecting = BackendCloudBrainMemoryHash.bytes(copy) }
                    try ordinaryDisk(path, mirror: true) { try CloudFolderDisk.write(copyRoot, path, bytes: bytes, expecting: expecting) }
                    // Adopt only the old removal's ancestry, with bytes untouched, then capture on TOP of it.
                    try await engine.adoptRemoval(sourceId: profile.sourceId, relative: path, version: row.text(1),
                        parents: BackendCloudBrainFiles.strings(row.text(2)), createdAt: row.int(3), originDevice: row.text(4))
                    while try await engine.reconcile(sourceId: profile.sourceId, paths: [path], limit: 4096).remaining {}
                    held += 1
                }
                // Done for this row: a re-run never adopts it again over the version just captured.
                try db.run("DELETE FROM folder_held WHERE path=?", [.text(path)])
            }
            try crashPointForTests?("migration:afterHeld")
        }
        // Root guard wins even during migration: an unavailable/empty root creates no inferred marks.
        let walk = CloudFolderWalk.run(roots, kind: profile)
        if walk.present, walk.reliable, !walk.files.isEmpty {
            for row in try db.rows("SELECT path FROM folder_base") {
                let path = row.text(0)
                if case .absent = CloudFolderDisk.read(roots, path), try deleteState().mark(at: path) == nil,
                   try deleteState().intent(at: path) == nil {
                    try deleteState().putMark(.init(place: path, mark: .notOnThisMac, at: now())); previouslyGone += 1
                }
            }
        }
        try db.exec("DROP TABLE IF EXISTS folder_held; DROP TABLE IF EXISTS folder_confirmed; DELETE FROM folder_gone;")
        for key in ["massMissing", "brake:sentAt", "brake:sentCount", "brake:appliedAt", "brake:appliedCount"] { try setControl(key, nil) }
        try setControl("deleteRuleMigrated", "1")
        CloudSyncDiagnostics.shared.info("\(profile.label) delete rule: \(intended) intended, \(marked) queued marks, \(held) held files kept, \(previouslyGone) previously absent marks, \(oldBinCount) existing Bin items kept")
    }
}

// W8 reaches the retained kind's real writer, keeper and mark connection.
extension BackendCloudFolder: BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting {
    public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
        let binding = arrivalWriter
        guard let access = binding.access else { throw ArrivalFailure.unavailable }
        guard access.kinds.contains(entry.kind) else { return nil }
        return try arrivalExclusion.withExclusive {
            try binding.withCommit { try arrivalFileCustody().item(entry, kind: profile.keeperKind) }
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
