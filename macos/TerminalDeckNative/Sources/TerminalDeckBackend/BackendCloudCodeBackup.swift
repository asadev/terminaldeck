import Foundation
import TerminalDeckNativeCore

/// Code's small index/adapter on the released SYNC path. Capture, sealing, object
/// transfer and recovery all belong to the existing backup and sync owners.
public actor BackendCloudCodeBackup: CloudDomainAdapter, CloudDomainWithoutSetup {
  public nonisolated let inventoryRows = ["I23"]
  public nonisolated let declaredDomains: Set<String> = ["backup"]
  public typealias Fetch = @Sendable (CloudBlobRef, String) async throws -> CloudLocalBlob
  public typealias Projects = @Sendable () async throws -> [PROJProject]
  public typealias Recover = @Sendable (String, String, URL, URL, @escaping @Sendable () throws -> Void) async throws -> Void
  /// The project-folders root owner's `resolve`: folder keys to this Mac's folders. Empty input returns every folder.
  /// A copy is named by that key (the same on every Mac), never by a folder's position in this Mac's list.
  public typealias Roots = @Sendable ([String]) async throws -> [String: URL]
  /// What the project-folders owner saves of this folder by itself, asked with a path in it. nil: they do not travel.
  public typealias Carried = @Sendable (URL) -> (@Sendable (String) -> Bool)?
  private struct Saved: Codable {
    var operations: [String: CloudOperation] = [:]
    var captured: [String: String] = [:]
    var repositories: [String: [String]] = [:]
    var placed: [String: String] = [:]
    var receipts: [String: CloudImportReceipt] = [:]
    var problems: [String]? = nil
    /// Bytes a folder held when it was last copied (15 Dec; absent in older files).
    var sizes: [String: Int64]? = nil
    /// When a folder's last whole copy was handed over (24 Dec; absent in older files).
    var wholeAt: [String: Int64]? = nil
    /// Checkouts whose history is not in a folder's last copy (31 Dec; absent in older files and when there is none).
    var withoutHistory: [String: Int]? = nil
    /// What could not be copied safely and is not in a folder's last copy, by kind (1 Jan 2027; absent when there is none).
    var leftOut: [String: [String: Int]]? = nil
  }
  /// fix11 D15 (his D08, 19 Nov: "do not leave files out to fit our caps"): no limit unless one is set in this Mac's
  /// defaults, as a stricter choice. A set limit applies to growth since the last copy, or to the full size for a first
  /// copy, and the Cloud page and log say why a copy was skipped. Was: 150 MB by default, so the code of three of his
  /// projects never reached the Cloud. A later copy sends only the history that is new (`CloudCodeBackupGit.layered`).
  public static let limitKey = "cloud.codeBackupLimitMB"
  public static func limit(_ defaults: UserDefaults = .standard) -> Int64? {
    guard let megabytes = defaults.object(forKey: limitKey) as? Int else { return nil }
    return Int64(max(0, megabytes)) * 1_000_000
  }
  struct TooLarge: Error { let megabytes: Int64 }
  /// fix11 D15: with no cap the one real limit left is this Mac's own disk. d24: a copy goes up in parts, so it never
  /// needs room for itself whole: only for what the send queue holds at once, and for the history and databases it
  /// writes here. One that would leave less than 15 GB free waits, said once, and goes on by itself when there is room.
  /// Small copies always go, as before.
  struct NoRoom: Error { let bytes: Int64 }
  static let keepFreeBytes: Int64 = 15_000_000_000, smallCopyBytes: Int64 = 100_000_000
  static let queueBytes = CloudSyncStaging().maximumStagedBytes
  /// One part of a large copy, sealed: a few fit in the send queue together, beside what else waits there.
  public static let partBytes: Int64 = 64 * 1024 * 1024
  /// d24: this Mac's record of a copy holds about 40,000 files at most, and the whole file list goes up with every copy.
  /// A folder with more than this is not started; nothing of it is cloned, read or sealed.
  /// 31 Dec (row 31): a folder with more goes without what is saved another way (`CloudCodeBackupPackage.Leaving`): his
  /// Two real projects had 44,000 and 212,000 files, nearly all project files the Cloud already holds or a second
  /// checkout of the same repository. Only a folder that is still over a third more than this is not started.
  struct TooManyFiles: Error {}
  public static let mostItems = 30_000
  /// d24: a copy larger than the send queue starts only when his project files are up (nearly: his sessions write files
  /// all the time), because it waits behind them and its package would hold old file versions on the disk meanwhile.
  struct AfterProjectFiles: Error {}
  static let projectFilesUpBytes: Int64 = 8_000_000
  /// d24: one code copy waits in the send queue at a time. It goes up last, for days while his project files go, and a
  /// second one would be read and sealed at every look only to be refused.
  struct AfterOtherCopies: Error {}
  /// d24: a folder whose copy is larger than the send queue rests this long after a whole one: while it changes, every
  /// look would clone it, read it three times and send its whole file list again.
  static let restAfterLargeCopy: Int64 = 6 * 3_600_000
  /// d24: a copy that failed is not made again at every look: each try clones, reads and seals the whole folder.
  /// A folder that changed while it was being copied (his sessions write in it) rests 30 minutes, any other cause 6 hours.
  static func pause(after error: any Error) -> Int64 { error as? CloudBackupError == .changedDuringRead ? 30 * 60_000 : 6 * 3_600_000 }
  /// d24: the copy is not whole in the Cloud yet; the send queue takes the next part later, and it goes on from there.
  struct StillGoingUp: Error {}
  /// d24: a version whose sending Mac has not sent all of it yet.
  struct NotWholeYet: Error {}
  /// A copy that is going up: its package stays in `captures` (clones: no room taken) until the last part went, so a
  /// refusal or a restart goes on with the same files instead of starting again.
  private struct Going: Codable {
    let fingerprint: String
    let repositories: [String]
    let size: Int64
    let databases: [String: CloudBackupDatabaseProof]
    /// The last part handed over, and when. The next ones wait until the Cloud has it.
    var last: String? = nil
    var lastAt: Int64? = nil
    var withoutHistory: Int? = nil
    /// By kind (`CloudCodeBackupPackage.LeftOut`).
    var leftOut: [String: Int]? = nil
  }
  /// The bytes free on the disk that holds `url` (nil: unknown, then nothing waits for room).
  public static func freeBytes(_ url: URL) -> Int64? {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else { return nil }
    return Int64(clamping: UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_bsize)).partialValue)
  }
  private let directory: URL
  private let deviceId: String
  private let brain: any CloudContentPort
  private let secrets: any CloudContentPort
  private let outbox: any CloudOutboxPort
  private let fetch: Fetch
  private let projects: Projects
  private let recover: Recover
  private let roots: Roots
  private let carried: Carried
  /// Folders found to hold more files than one copy, this launch: the queue is asked before they are looked through.
  private var large: Set<String> = []
  private var hashes: [String: CloudCodeBackupPackage.FileHashes] = [:]
  private let allowed: @Sendable () -> Bool
  private let limit: @Sendable () -> Int64?
  private let freeRoom: @Sendable (URL) -> Int64?
  private var saidTooLarge: Set<String> = []
  /// Why a slot's last copy ended, as the log was told (this launch only).
  private var saidWaiting: [String: String] = [:]
  /// What a slot's last copy left out, as the log was told (this launch only).
  private var saidLeftOut: [String: [String: Int]] = [:]
  private let partBytes: Int64
  private let mostItems: Int
  private let now: @Sendable () -> Int64
  /// What ended a slot's last copy, and when (this launch only).
  private var failed: [String: (error: any Error, at: Int64)] = [:]
  /// Since when a slot's copy waits for the one in the queue (this launch only).
  private var waitingSince: [String: Int64] = [:]
  private let lifetime: CloudArrivalWriteLifetime
  private var cleared = false
  /// Versions found not whole yet, so they are read once per launch.
  private var notWhole: Set<String> = []
  private var saved: Saved
  private var busy = false
  private var registered = false
  private var ready = false
  private var capturing: Set<String> = []
  private var problems: [String] = []
  /// fix11 C24: the lines the last arrival pass added, so the next pass replaces them instead of adding them again.
  private var arrivalLines: Set<String> = []
  private var arrivalRequested = false
  private var arrivalTask: Task<Void, Never>?
  private var actions: BackendCodeBackupActions?
  private let bindingId = UUID()

  public init(directory: URL, deviceId: String, brain: any CloudContentPort, secrets: any CloudContentPort,
    outbox: any CloudOutboxPort, fetch: @escaping Fetch, projects: @escaping Projects, roots: @escaping Roots,
    recover: @escaping Recover, allowed: @escaping @Sendable () -> Bool = { true },
    limit: @escaping @Sendable () -> Int64? = { BackendCloudCodeBackup.limit() },
    lifetime: CloudArrivalWriteLifetime = .init(),
    freeRoom: @escaping @Sendable (URL) -> Int64? = { BackendCloudCodeBackup.freeBytes($0) },
    partBytes: Int64 = BackendCloudCodeBackup.partBytes, mostItems: Int = BackendCloudCodeBackup.mostItems,
    now: @escaping @Sendable () -> Int64 = { CloudSyncBytes.now() }, carried: @escaping Carried = { _ in nil }) throws {
    guard UUID(uuidString: deviceId) != nil, directory.isFileURL else { throw CloudFailure.invalidRequest }
    self.directory = directory; self.deviceId = deviceId; self.brain = brain; self.secrets = secrets
    self.outbox = outbox; self.fetch = fetch; self.projects = projects; self.roots = roots; self.recover = recover
    self.allowed = allowed; self.limit = limit; self.lifetime = lifetime; self.freeRoom = freeRoom
    self.partBytes = partBytes; self.mostItems = mostItems; self.now = now; self.carried = carried
    let file = directory.appendingPathComponent("index.json")
    if FileManager.default.fileExists(atPath: file.path) { saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)) }
    else { saved = .init() }
    problems = saved.problems ?? []
  }

  /// Safe to call again after a failed start: the adapter registers once (SYNC refuses a
  /// second owner of "backup"), and capture waits until one read of the Cloud succeeded.
  public func start(actions: BackendCodeBackupActions? = nil) async throws {
    if ready { await look(); return }
    try check()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    await clearLeftovers()
    if self.actions == nil, let actions {
      self.actions = actions
      await actions.bindCloudCode(id: bindingId) { [weak self] in await self?.look() }
    }
    if !registered { try await outbox.register(adapter: self); registered = true }
    // Read first, then capture. The clean Mac must never upload its app-made empty
    // project folder as a competing code snapshot before seeing the old backup.
    // 15 Dec: the read waits its turn; refused while sync was busy, nothing was copied from 13 Dec on.
    try await outbox.firstRead(owner: "code backup", domains: declaredDomains)
    ready = true
    arrivalRequested = false
    await look()
  }

  /// Once per launch, before anything is copied: working folders of copies that ended leave the disk (the rule is
  /// `CloudBackupLeftovers`: only what no index, ledger or queue row names; when one cannot be read, nothing goes).
  private func clearLeftovers() async {
    guard !cleared else { return }
    cleared = true
    let directory = self.directory
    let result = await Task.detached(priority: .utility) {
      Result { try CloudBackupLeftovers.clear(snapshots: directory.appendingPathComponent("snapshots", isDirectory: true),
        ledgers: [directory.appendingPathComponent("index.json")],
        queue: directory.deletingLastPathComponent().appendingPathComponent("sync.sqlite")) }
    }.value
    switch result {
    case .success(let gone) where gone.folders > 0:
      CloudSyncDiagnostics.shared.info("code backup: removed \(gone.folders) unfinished copies left on this Mac, "
        + String(format: "%.1f", Double(gone.bytes) / 1_000_000_000) + " GB given back")
    case .success: break
    case .failure(let error):
      CloudSyncDiagnostics.shared.info("code backup: old unfinished copies were not looked at, nothing removed (" + CloudSyncDiagnostics.kind(error) + ")")
    }
  }

  public func stop() async {
    lifetime.invalidate()
    arrivalRequested = false
    arrivalTask?.cancel()
    arrivalTask = nil
    await actions?.unbindCloudCode(id: bindingId)
    actions = nil
  }

  private func check() throws {
    try lifetime.check()
    try Task.checkCancellation()
    guard allowed() else { throw CloudFailure.unavailable }
  }
  private func persist() throws {
    try check()
    try lifetime.withMutation {
      try CloudWire.canonical(saved).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }
  }
  /// The last look's file hashes of one slot (memory first, then this Mac's private copy). A lost or unreadable
  /// copy only means one full read of that folder.
  private func fileHashes(_ slot: String) throws -> CloudCodeBackupPackage.FileHashes {
    if let known = hashes[slot] { return known }
    let file = directory.appendingPathComponent("hashes/" + slot + ".json")
    let loaded = FileManager.default.fileExists(atPath: file.path)
      ? (try? JSONDecoder().decode(CloudCodeBackupPackage.FileHashes.self, from: Data(contentsOf: file))) ?? [:] : [:]
    hashes[slot] = loaded
    return loaded
  }
  private func keepFileHashes(_ slot: String, _ next: CloudCodeBackupPackage.FileHashes) throws {
    guard hashes[slot] != next else { return }
    try check()
    let folder = directory.appendingPathComponent("hashes", isDirectory: true)
    try lifetime.withMutation {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      try CloudWire.canonical(next).write(to: folder.appendingPathComponent(slot + ".json"), options: .atomic)
    }
    hashes[slot] = next
  }
  private func reader() -> CloudRestoreReader {
    let fetch = self.fetch
    return CloudRestoreReader(fetch: { ref in
      let file = try await fetch(ref, "code-backup")
      return try Data(contentsOf: file.localURL)
    }, brain: brain, secrets: secrets)
  }

  /// Existing five-minute Code look and the project-folder/sign-in events call
  /// the same pass. No extra timer, service, option or transport is introduced.
  public func look() async {
    // Before the first successful read of the Cloud nothing is captured or placed
    // (a failed start is retried by the Cloud setup on this Mac).
    guard ready, !busy else { return }
    busy = true
    defer { busy = false; scheduleArrival() }
    do {
      try check()
      problems = []
      try await placeWaiting()
      // A slot whose arrival is still waiting is never captured as a competing copy.
      let waiting = try waitingSlots()
      let known = try await projects(), folders = try await roots([])
      try adoptOldNames(known, folders)
      var turns: [(project: PROJProject, rootId: String, root: URL, slot: String)] = []
      for project in known {
        for (rootId, root) in Self.folders(of: project.id, in: folders) {
          turns.append((project, rootId, root, try CloudBackupDigest.of([project.id, rootId])))
        }
      }
      // One copy waits in the queue at a time, so the one that waited longest goes first; else the usual order.
      let order = turns.enumerated().sorted { a, b in
        let first = waitingSince[a.element.slot] ?? .max, second = waitingSince[b.element.slot] ?? .max
        return first == second ? a.offset < b.offset : first < second
      }
      for (project, rootId, root, slot) in order.map(\.element) {
        try check()
        if waiting.projects.contains(project.id) || waiting.slots.contains(slot) { continue }
        let path = root.path
        if BackendProjectFolders.holdsOnlyCloudFiles(path) { continue }
        if let actions, await actions.cloudCodeIsOff(project.id) { continue }
        // A folder's deletion is not a new empty backup and never deletes code
        // on a different Mac. The released deletion/Bin rules are unchanged.
        guard CloudProjectFoldersRules.realFolder(root) else { continue }
        do { try await capture(projectId: project.id, rootId: rootId, root: root) }
        catch is CancellationError { throw CancellationError() }
        catch let large as TooLarge {
          problems.append("Code for " + Self.name(project) + " is not copied: more than \(large.megabytes) MB would go up at once.")
          if saidTooLarge.insert(slot).inserted {
            CloudSyncDiagnostics.shared.info("code backup: " + project.id + " is not copied, more than \(large.megabytes) MB would go up at once (said once per launch)")
          }
        }
        catch let room as NoRoom {
          let gigabytes = max(1, (room.bytes + 999_999_999) / 1_000_000_000)
          problems.append("Code for " + Self.name(project) + " waits for room on this Mac: about \(gigabytes) GB more free space lets it go up. It goes on by itself.")
          if saidTooLarge.insert(slot).inserted {
            CloudSyncDiagnostics.shared.info("code backup: " + project.id + " waits for disk room, \(room.bytes / 1_000_000) MB more needed (said once per launch)")
          }
        }
        catch is TooManyFiles {
          problems.append("Code for " + Self.name(project) + " has too many files for a copy.")
          if saidTooLarge.insert(slot).inserted {
            CloudSyncDiagnostics.shared.info("code backup: " + project.id + " is not copied, more than \(mostItems) files and folders (said once per launch)")
          }
        }
        catch is AfterOtherCopies { problems.append("Code copies go up one at a time, after your project files. They go on by themselves.") }
        catch is AfterProjectFiles { problems.append("Code for " + Self.name(project) + " waits until your project files are up. It goes on by itself.") }
        catch is StillGoingUp { problems.append("Code for " + Self.name(project) + " is still going up. It goes on by itself.") }
        catch {
          problems.append("Code for " + Self.name(project) + " is waiting: " + Self.reason(error))
          let kind = (error as? CloudBackupError).map { "\($0)" } ?? CloudSyncDiagnostics.kind(error)
          if saidWaiting[slot] != kind {
            saidWaiting[slot] = kind
            CloudSyncDiagnostics.shared.info("code backup: " + project.id + " is waiting, the last copy ended with " + kind + " (said when the reason changes)")
          }
        }
      }
    } catch is CancellationError { }
    catch { problems = ["Code backup is waiting: " + Self.reason(error)] }
    arrivalLines = []
    problems = Self.unique(problems)
    if saved.problems != problems { saved.problems = problems; try? persist() }
    if let engine = outbox as? CloudSyncEngine { try? await engine.refreshCoverage() }
  }

  /// The authenticated index is durable before the download queue is released.
  /// Recovery owns a separate, coalesced pass; its pending slots remain visible
  /// in sourceInventory until disk publication succeeds. A restart uses that same index.
  private func scheduleArrival() {
    guard ready, !busy, arrivalRequested, arrivalTask == nil, lifetime.isActive else { return }
    arrivalTask = Task { [weak self] in await self?.runArrival() }
  }
  private func runArrival() async {
    defer { arrivalTask = nil; scheduleArrival() }
    guard !busy else { return }
    busy = true
    defer { busy = false }
    while arrivalRequested, !Task.isCancelled {
      arrivalRequested = false
      // fix11 C24: a pass replaces what the pass before it said; before, each failing pass added its line again.
      problems.removeAll { arrivalLines.contains($0) }
      let kept = Set(problems)
      // Incoming old snapshots do not trigger a fresh read/capture of every
      // local project. The existing first/periodic/event look owns that work.
      do { try check(); try await placeWaiting() }
      catch is CancellationError { break }
      catch { problems.append("Code from your other Mac is waiting: " + Self.reason(error)) }
      problems = Self.unique(problems)
      arrivalLines = Set(problems).subtracting(kept)
      if saved.problems != problems { saved.problems = problems; try? persist() }
    }
    if let engine = outbox as? CloudSyncEngine { try? await engine.refreshCoverage() }
  }

  public func capture(projectId: String, rootId: String = BackendCloudCodeBackup.mainRoot, root: URL) async throws {
    try check()
    guard PROJProjects.isValidID(projectId), Self.key(projectId: projectId, rootId: rootId) != nil else { throw CloudFailure.invalidRequest }
    guard !BackendCodeBackupActions.atOrAboveProtected(root.path, bounds: .live()) else { throw CloudBackupError.unsafePath }
    let slot = try CloudBackupDigest.of([projectId, rootId])
    guard capturing.insert(slot).inserted else { throw CloudFailure.versionChanged }
    defer { capturing.remove(slot) }
    let captures = directory.appendingPathComponent("captures", isDirectory: true)
    let stablePackage = captures.appendingPathComponent(slot, isDirectory: true)
    // d24: a copy that is going up is finished first; what changed in the folder since goes with the next one.
    if let going = goingUp(slot) {
      if let last = going.last, let at = going.lastAt, CloudSyncBytes.now() - at < 86_400_000,
        try await outbox.cloudReceipt(operationId: last) == nil { throw StillGoingUp() }
      // Waiting for room, the package must not hold any: the later copy seals only what did not go yet.
      do { try waitForRoom(min(Self.sealed(going.size), Self.queueBytes)) } catch { forgetGoing(slot); throw error }
      if going.last == nil { try await waitForOtherCopies(slot) }
      try await send(slot, projectId: projectId, rootId: rootId, package: stablePackage, going)
      return
    }
    if let at = saved.wholeAt?[slot], let size = saved.sizes?[slot], Self.sealed(size) > Self.queueBytes || large.contains(slot),
      (0..<Self.restAfterLargeCopy).contains(now() - at) { return }
    // The page keeps saying what ended the last copy until it is tried again.
    if let last = failed[slot], (0..<Self.pause(after: last.error)).contains(now() - last.at) { throw last.error }
    let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let copied = saved.captured[slot] != nil
    // A folder copied by an earlier version goes on as before: what it holds now counts as copied.
    if copied, saved.sizes?[slot] == nil { try rememberSize(slot, root); try persist() }
    let leaving: CloudCodeBackupPackage.Leaving?
    do { leaving = try await leavingOut(slot, projectId, root, scratch: scratch) }
    catch let error as AfterOtherCopies { throw error }
    catch let error as AfterProjectFiles { throw error }
    catch { remember(slot, error); throw error }
    // Never copied: asked before any of its files is read.
    if !copied { try await refuseTooLarge(slot, root, leaving) }
    let looked = try await CloudCodeBackupPackage.fingerprint(source: root, scratch: scratch, known: try fileHashes(slot), leaving: leaving)
    let fingerprint = looked.digest
    try keepFileHashes(slot, looked.hashes)
    if saved.captured[slot] == fingerprint {
      waitingSince[slot] = nil
      // Looking through such a folder is work of its own: unchanged, it rests like after a copy.
      if leaving != nil {
        var wholeAt = saved.wholeAt ?? [:]
        wholeAt[slot] = now()
        saved.wholeAt = wholeAt
        try persist()
      }
      return
    }
    if copied { try await refuseTooLarge(slot, root, leaving) }
    let going: Going
    do { going = try await makePackage(slot, root: root, package: stablePackage, captures: captures, scratch: scratch, fingerprint: fingerprint, leaving: leaving) }
    catch { remember(slot, error); throw error }
    if let out = going.leftOut, !out.isEmpty, saidLeftOut[slot] != out {
      saidLeftOut[slot] = out
      CloudSyncDiagnostics.shared.info("code backup: " + projectId + " goes without \(out.values.reduce(0, +)) items that cannot be copied safely: "
        + CloudCodeBackupPackage.LeftOut.allCases.compactMap { kind in out[kind.rawValue].map(kind.words) }.joined(separator: ", ") + " (said when it changes)")
    }
    try await send(slot, projectId: projectId, rootId: rootId, package: stablePackage, going)
  }
  /// A cancel, a sign-out or quitting is no failure of the copy.
  private func remember(_ slot: String, _ error: any Error) {
    guard !(error is CancellationError), !Task.isCancelled, lifetime.isActive, allowed() else { return }
    failed[slot] = (error, now())
  }

  /// What a folder with more files than one copy holds leaves out; nil for every other folder, which is copied whole.
  private func leavingOut(_ slot: String, _ projectId: String, _ root: URL, scratch: URL) async throws -> CloudCodeBackupPackage.Leaving? {
    guard let carried = self.carried(root) else { return nil }
    if !large.contains(slot) {
      guard try CloudCodeBackupPackage.measure(source: root, stopAfter: .max, stopAfterItems: mostItems).items > mostItems else { return nil }
    } else {
      // Known from an earlier look: while others go first it is not looked through again every five minutes.
      try await waitForOtherCopies(slot)
      try await waitForProjectFiles()
    }
    let leaving = try await CloudCodeBackupPackage.leaving(source: root, scratch: scratch, carried: carried)
    if large.insert(slot).inserted {
      CloudSyncDiagnostics.shared.info("code backup: " + projectId + " holds more than \(mostItems) files and folders, so files its project folders save and the unchanged files of \(leaving.worktrees) worktrees are not copied a second time"
        + (leaving.withoutHistory == 0 ? "" : "; \(leaving.withoutHistory) checkouts whose history is not whole on this Mac go as files only") + " (said once per launch)")
    }
    return leaving
  }
  private func makePackage(_ slot: String, root: URL, package stablePackage: URL, captures: URL, scratch: URL, fingerprint: String,
    leaving: CloudCodeBackupPackage.Leaving?) async throws -> Going {
    let package = directory.appendingPathComponent("package-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: package) }
    // fix11 D15: this slot's history packs stay here between copies, so a copy sends only the history that is new.
    let history = directory.appendingPathComponent("history", isDirectory: true).appendingPathComponent(slot, isDirectory: true)
    let description = try await CloudCodeBackupPackage.capture(source: root, package: package, scratch: scratch,
      preservingRepositories: saved.repositories[slot] ?? [], history: history, leaving: leaving)
    guard description.sourceDigest == fingerprint else {
      // Changed since the look, or a stale hash: the next look reads every byte of this folder again.
      try keepFileHashes(slot, [:])
      throw CloudBackupError.changedDuringRead
    }
    try check()
    try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try lifetime.withMutation {
      // A note without its package (or the other way round) says nothing about the new one.
      forgetGoing(slot)
      if FileManager.default.fileExists(atPath: stablePackage.path) { try FileManager.default.removeItem(at: stablePackage) }
      try FileManager.default.moveItem(at: package, to: stablePackage)
    }
    do {
      let databases = try Self.exportDatabases(package: stablePackage, source: root)
      let going = Going(fingerprint: fingerprint, repositories: description.repositories,
        size: try CloudCodeBackupPackage.measure(source: root, stopAfter: .max, leaving: leaving).total, databases: databases.mapValues(\.proof),
        withoutHistory: description.withoutHistory, leftOut: description.leftOut)
      try keepGoing(slot, going)
      return going
    } catch { forgetGoing(slot); throw error }
  }

  private func goingFile(_ slot: String) -> URL { directory.appendingPathComponent("captures/" + slot + ".json") }
  private func goingUp(_ slot: String) -> Going? {
    guard CloudProjectFoldersRules.realFolder(directory.appendingPathComponent("captures/" + slot, isDirectory: true)),
      let data = try? Data(contentsOf: goingFile(slot)) else { return nil }
    return try? JSONDecoder().decode(Going.self, from: data)
  }
  private func keepGoing(_ slot: String, _ going: Going) throws {
    try check()
    try lifetime.withMutation { try CloudWire.canonical(going).write(to: goingFile(slot), options: .atomic) }
  }
  private func forgetGoing(_ slot: String) {
    try? FileManager.default.removeItem(at: goingFile(slot))
    try? FileManager.default.removeItem(at: directory.appendingPathComponent("captures/" + slot, isDirectory: true))
  }

  /// Hands the package over, in parts when it is large. The queue being full keeps everything for the next look.
  private func send(_ slot: String, projectId: String, rootId: String, package: URL, _ going: Going) async throws {
    let engine = CloudBackupEngine(stateDirectory: directory.appendingPathComponent("snapshots", isDirectory: true), brain: brain, secrets: secrets,
      classify: { path, source in CloudCodeBackupPackage.classification(path: path, sourceId: source) }, outbox: outbox)
    let databases = Dictionary(uniqueKeysWithValues: going.databases.map { path, proof in
      (path, CloudBackupDatabaseReceipt(file: package.appendingPathComponent(path), proof: proof))
    })
    do {
      let snapshot = try await engine.snapshot(.init(projectId: projectId, rootId: rootId, deviceId: deviceId, directory: package,
        verifiedDatabases: databases),
        eventCursor: going.fingerprint, at: outbox.serviceTime() ?? CloudSyncBytes.now(), requireComplete: true, preserveAbsent: true,
        partBytes: partBytes, partSaved: { [weak self] part in try await self?.partWent(part, slot: slot, going) })
      guard snapshot.manifest.scanComplete else { throw CloudBackupError.incomplete }
      let op = snapshot.operation
      saved.operations[op.opId] = op
      saved.captured[slot] = going.fingerprint
      var sizes = saved.sizes ?? [:]
      sizes[slot] = going.size
      saved.sizes = sizes
      var wholeAt = saved.wholeAt ?? [:]
      wholeAt[slot] = now()
      saved.wholeAt = wholeAt
      saved.repositories[slot] = going.repositories
      rememberHistory(slot, going.withoutHistory ?? 0, leftOut: going.leftOut ?? [:])
      // This is our existing local tree, not an arrival to reapply to ourselves.
      saved.placed[slot] = op.opId
      waitingSince[slot] = nil
      try persist()
      forgetGoing(slot)
    }
    catch is CloudBackupQueueFull { throw StillGoingUp() }
    catch is CancellationError { throw CancellationError() }
    // Signed out or quitting is no fault of the package: the next start goes on with it.
    catch { if lifetime.isActive { forgetGoing(slot) }; remember(slot, error); throw error }
  }
  private func partWent(_ part: CloudOperation, slot: String, _ going: Going) throws {
    saved.operations[part.opId] = part
    // Our own copy on its way up is never an arrival to place here.
    if saved.placed[slot] == nil { saved.placed[slot] = part.opId }
    waitingSince[slot] = nil
    try persist()
    var next = going
    next.last = part.opId; next.lastAt = CloudSyncBytes.now()
    try keepGoing(slot, next)
  }

  private func rememberHistory(_ slot: String, _ folders: Int, leftOut: [String: Int]) {
    var all = saved.withoutHistory ?? [:], items = saved.leftOut ?? [:]
    all[slot] = folders > 0 ? folders : nil
    items[slot] = leftOut.isEmpty ? nil : leftOut
    saved.withoutHistory = all.isEmpty ? nil : all
    saved.leftOut = items.isEmpty ? nil : items
  }
  private func rememberSize(_ slot: String, _ root: URL) throws {
    var sizes = saved.sizes ?? [:]
    sizes[slot] = try CloudCodeBackupPackage.size(source: root, stopAfter: .max)
    saved.sizes = sizes
  }
  /// Only what came since the last copy counts; a folder never copied counts whole.
  private func refuseTooLarge(_ slot: String, _ root: URL, _ leaving: CloudCodeBackupPackage.Leaving?) async throws {
    let base = saved.captured[slot] == nil ? 0 : saved.sizes?[slot] ?? 0
    // A stricter limit he set on this Mac (none by default, fix11 D15).
    if let limit = self.limit(), try CloudCodeBackupPackage.measure(source: root, stopAfter: limit + base, leaving: leaving).total - base > limit {
      throw TooLarge(megabytes: limit / 1_000_000)
    }
    let most = leaving == nil ? mostItems : mostItems / 3 * 4
    let holds = try CloudCodeBackupPackage.measure(source: root, stopAfter: .max, stopAfterItems: most, leaving: leaving)
    // Remembered like a failed copy, so its files are not counted again at every look.
    guard holds.items <= most else { remember(slot, TooManyFiles()); throw TooManyFiles() }
    try await waitForOtherCopies(slot)
    let growth = max(0, holds.total - base), sealed = Self.sealed(growth)
    // A folder without its project files waits for them at any size: they are the other half of it.
    if sealed > Self.queueBytes || leaving != nil { try await waitForProjectFiles() }
    // This Mac's own free room (see NoRoom).
    // On this Mac's own disk only new history and the databases are written; a folder on another disk is copied whole.
    var here = stat(), there = stat()
    let cloned = lstat(directory.path, &here) == 0 && lstat(root.path, &there) == 0 && here.st_dev == there.st_dev
    let written = cloned ? min(growth, holds.history) + holds.databases : holds.total
    try waitForRoom(min(sealed, Self.queueBytes) + written)
  }
  private func waitForProjectFiles() async throws {
    let waiting: Int64?
    do { waiting = try await outbox.queuedBytes(domain: "project-folders", stopAfter: Self.projectFilesUpBytes) }
    catch is CancellationError { throw CancellationError() }
    catch { throw AfterProjectFiles() }
    // nil: this queue is not measured, so nothing is known to wait in it.
    if let waiting, waiting >= Self.projectFilesUpBytes { throw AfterProjectFiles() }
  }
  private func waitForOtherCopies(_ slot: String) async throws {
    let queued: Int64?
    do { queued = try await outbox.queuedBytes(domain: "backup", stopAfter: 0) }
    catch is CancellationError { throw CancellationError() }
    catch { queued = 1 }
    // nil: this queue is not measured, so nothing is known to wait in it.
    guard let queued, queued > 0 else { return }
    if waitingSince[slot] == nil { waitingSince[slot] = now() }
    throw AfterOtherCopies()
  }
  /// What these bytes take once sealed: about a third more.
  private static func sealed(_ bytes: Int64) -> Int64 { bytes / 3 * 4 + bytes % 3 }
  private func waitForRoom(_ needed: Int64) throws {
    guard needed >= Self.smallCopyBytes, let free = freeRoom(directory), free - needed < Self.keepFreeBytes else { return }
    throw NoRoom(bytes: Self.keepFreeBytes - (free - needed))
  }

  /// A project's SQLite files travel with its code: each raw copy in the package is replaced by the existing
  /// exporter's consistent snapshot of the live file (committed WAL included), and its copied sidecars are dropped.
  static func exportDatabases(package: URL, source: URL) throws -> [String: CloudBackupDatabaseReceipt] {
    let work = package.appendingPathComponent("work", isDirectory: true)
    guard let walker = FileManager.default.enumerator(atPath: work.path) else { throw CloudBackupError.unavailable }
    var found: [String] = []
    for case let relative as String in walker {
      var info = stat()
      guard lstat(work.appendingPathComponent(relative).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
      let name = (relative as NSString).lastPathComponent
      if name.hasSuffix("-wal") || name.hasSuffix("-shm") || name.hasSuffix("-journal") { continue }
      let ext = (name as NSString).pathExtension.lowercased()
      if ["db", "sqlite", "sqlite3"].contains(ext) { found.append(relative); continue }
      guard let handle = FileHandle(forReadingAtPath: work.appendingPathComponent(relative).path) else { throw CloudBackupError.unavailable }
      let head = try handle.read(upToCount: 16) ?? Data()
      try? handle.close()
      if head.starts(with: Data("SQLite format 3\u{0}".utf8)) { found.append(relative) }
    }
    var receipts: [String: CloudBackupDatabaseReceipt] = [:]
    for relative in found {
      let copy = work.appendingPathComponent(relative)
      for suffix in ["", "-wal", "-shm", "-journal"] {
        let path = copy.path + suffix
        if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
      }
      let storageClass = CloudCodeBackupPackage.classification(path: "work/" + relative, sourceId: "code-backup").storageClass
      // A file that only looks like a database (or any other engine) keeps the whole capture waiting, as before.
      guard case .snapshot(let receipt) = try CloudBackupDatabase.snapshot(engine: "sqlite", source: source.appendingPathComponent(relative),
        destination: copy, storageClass: storageClass) else { throw CloudBackupError.incomplete }
      receipts["work/" + relative] = receipt
    }
    return receipts
  }

  /// Which failure, not only its kind (two causes must never read as one), in plain words. These lines reach this Mac's
  /// Cloud page and coverage, so a path, a service message or a code name never goes in (fix11 C24: they said
  /// "CloudBackupError.invalidManifest").
  static func reason(_ error: Error) -> String {
    let again = " It is tried again by itself."
    if let failure = error as? CloudBackupError {
      switch failure {
      case .unsafePath: return "a folder in it could not be read safely." + again
      case .changedDuringRead: return "its files changed while they were being read." + again
      case .unsupportedFile: return "it holds a kind of file that cannot be copied." + again
      case .invalidManifest: return "the copy in your Cloud could not be checked." + again
      case .limitExceeded: return "it is larger than one copy can hold."
      case .destinationChanged: return "its folder changed while the code was being put in place." + again
      case .alreadyExists: return "its folder already holds code, so nothing was put over it."
      case .readbackFailed: return "the copy did not match when it was checked." + again
      case .unavailable: return "its files could not be opened right now." + again
      case .incomplete: return "not all of it could be read yet." + again
      }
    }
    if let failure = error as? CloudFailure {
      switch failure {
      case .secretsLocked: return "it waits for your saved-password key on this Mac."
      case .storageRequired: return "your Cloud has no room left for it."
      case .budgetPaused: return "sending is paused for now and goes on by itself."
      case .deviceRevoked: return "this Mac is no longer one of your devices in your Cloud."
      case .remote: return "your Cloud did not accept it this time." + again
      case .unavailable: return "your Cloud cannot be reached right now." + again
      case .gateClosed: return "your Cloud is not open on this Mac yet." + again
      case .versionChanged, .idReused: return "it changed while it was being saved." + again
      case .checksumMismatch: return "a part did not arrive intact." + again
      case .invalidRequest, .unsupportedFormat, .unsafeConfiguration: return "your Cloud refused its form." + again
      }
    }
    return "something stopped it." + again
  }
  /// The project's own name on the page, never its id (fix11 C24).
  static func name(_ project: PROJProject) -> String {
    let name = project.name.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? project.id : name
  }
  static func unique(_ lines: [String]) -> [String] {
    var seen = Set<String>()
    return lines.filter { seen.insert($0).inserted }
  }
  /// A project's main folder and its other folders, named as the project-folders owner names them on every Mac
  /// (main, or the folder's stable root id). "code-N" is the old name (position in one Mac's sorted list): read, never written.
  public static let mainRoot = "folder-main"
  static func rootIndex(_ value: String) -> Int? {
    guard value.hasPrefix("code-"), let index = Int(value.dropFirst(5)), (0..<128).contains(index), value == "code-" + String(index) else { return nil }
    return index
  }
  static func key(projectId: String, rootId: String) -> String? {
    let main = CloudProjectFoldersRules.key(projectId: projectId)
    if rootId == mainRoot { return main }
    guard rootId.hasPrefix("folder-"), let id = UUID(uuidString: String(rootId.dropFirst(7))),
      rootId == "folder-" + id.uuidString.lowercased() else { return nil }
    return main + "-r" + id.uuidString.lowercased()
  }
  static func rootId(projectId: String, key: String) -> String? {
    let main = CloudProjectFoldersRules.key(projectId: projectId)
    if key == main { return mainRoot }
    guard key.hasPrefix(main + "-r"), let id = UUID(uuidString: String(key.dropFirst(main.count + 2))) else { return nil }
    return "folder-" + id.uuidString.lowercased()
  }
  /// The main folder first, then the others by name.
  static func folders(of projectId: String, in roots: [String: URL]) -> [(rootId: String, url: URL)] {
    roots.compactMap { key, url -> (rootId: String, url: URL)? in rootId(projectId: projectId, key: key).map { (rootId: $0, url: url) } }
      .sorted { ($0.rootId == mainRoot ? "" : $0.rootId) < ($1.rootId == mainRoot ? "" : $1.rootId) }
  }
  /// Old-named copies of a project: only a lone "code-0" says which folder it was (the only one, so the main one).
  private func oldNames(_ projectId: String) -> Set<String> {
    Set(saved.operations.values.filter { $0.projectId == projectId }.compactMap(\.rootId).filter { Self.rootIndex($0) != nil })
  }
  private func hasNewName(_ projectId: String) -> Bool {
    saved.operations.values.contains { $0.projectId == projectId && $0.rootId.map { Self.rootIndex($0) == nil } == true && saved.placed[$0.entityId] != nil }
  }
  /// Slots that wait for an arrival, and projects whose old-named copies cannot be told apart yet.
  private func waitingSlots() throws -> (slots: Set<String>, projects: Set<String>) {
    var slots = Set<String>(), projects = Set<String>()
    for op in saved.operations.values where saved.placed[op.entityId] == nil {
      guard let project = op.projectId, let root = op.rootId else { continue }
      slots.insert(op.entityId)
      guard Self.rootIndex(root) != nil else { continue }
      if oldNames(project) == ["code-0"] { slots.insert(try CloudBackupDigest.of([project, Self.mainRoot])) } else { projects.insert(project) }
    }
    return (slots, projects)
  }
  /// This Mac's own old-named captures are read once into the new names (same folder: its position in this Mac's
  /// list is what named it), so no arrival is placed again over code this Mac already holds.
  private func adoptOldNames(_ projects: [PROJProject], _ roots: [String: URL]) throws {
    var changed = false
    for project in projects {
      let named = Self.folders(of: project.id, in: roots)
      for (index, path) in project.folders.enumerated() {
        guard let rootId = named.first(where: { $0.url.path == path })?.rootId else { continue }
        let old = try CloudBackupDigest.of([project.id, "code-" + String(index)]), new = try CloudBackupDigest.of([project.id, rootId])
        guard saved.captured[old] != nil else { continue }
        if saved.placed[new] == nil, let placed = saved.placed[old] { saved.placed[new] = placed; changed = true }
        if saved.repositories[new] == nil, let repositories = saved.repositories[old] { saved.repositories[new] = repositories; changed = true }
      }
    }
    if changed { try persist() }
  }
  private func reference(_ op: CloudOperation) throws -> CloudBlobRef {
    guard op.v == 1, op.domain == "backup", op.kind == .put, op.opId == op.revision,
      UUID(uuidString: op.opId) != nil, UUID(uuidString: op.originDevice) != nil,
      let project = op.projectId, PROJProjects.isValidID(project), let root = op.rootId,
      Self.rootIndex(root) != nil || Self.key(projectId: project, rootId: root) != nil,
      op.entityId == (try CloudBackupDigest.of([project, root])), op.source.sourceId == op.entityId,
      op.source.recordId == op.opId, op.payloadHash == (try CloudBackupDigest.of(op.payload)) else { throw CloudFailure.invalidRequest }
    let ref = try CloudWire.decode(CloudBlobRef.self, from: CloudWire.canonical(op.payload))
    guard ref.storageClass == .brain, ref.purpose == .backup else { throw CloudFailure.invalidRequest }
    return ref
  }

  private func placeWaiting() async throws {
    // Keep every authenticated version, choose one head only for first placement.
    // Later cloud versions never rewrite a repository the person is working in.
    let heads = Dictionary(grouping: saved.operations.values, by: \.entityId).compactMap { slot, versions -> (String, CloudOperation)? in
      guard saved.placed[slot] == nil, let op = versions.max(by: {
        $0.createdAt == $1.createdAt ? $0.opId < $1.opId : $0.createdAt < $1.createdAt
      }) else { return nil }
      return (slot, op)
    }
    guard !heads.isEmpty else { return }
    // The folder of another Mac's root is found (or made once) the project-folders way, before the projects are read.
    var folders = try await roots([])
    for (_, op) in heads {
      guard let project = op.projectId, let root = op.rootId, let key = Self.key(projectId: project, rootId: root), folders[key] == nil else { continue }
      do {
        let found = try await roots([key])
        folders.merge(found) { _, new in new }
      }
      catch is CancellationError { throw CancellationError() }
      catch {
        let listed = (try? await projects()) ?? []
        let named = listed.first(where: { $0.id == project }).map { Self.name($0) } ?? project
        problems.append("Code for " + named + " is waiting: " + Self.reason(error))
      }
    }
    let known = try await projects()
    // Main folders first: another folder of the project may be made inside the main one.
    for (slot, op) in heads.sorted(by: { ($0.1.rootId == Self.mainRoot ? "" : $0.0) < ($1.1.rootId == Self.mainRoot ? "" : $1.0) }) {
      guard let project = known.first(where: { $0.id == op.projectId }), let rootId = op.rootId else { continue }
      var also: String?
      let key: String
      if Self.rootIndex(rootId) != nil {
        // An old name says only a position in the sending Mac's list. A lone "code-0" was its only folder;
        // several cannot be told apart and wait for the new names (the sending Mac's next look sends them).
        let main = try CloudBackupDigest.of([project.id, Self.mainRoot])
        guard oldNames(project.id) == ["code-0"] else {
          if hasNewName(project.id) { saved.placed[slot] = op.opId; try persist() }
          else { problems.append("Code for " + Self.name(project) + " is waiting: saved by an older version with several folders, until that Mac saves it again.") }
          continue
        }
        if let done = saved.placed[main] { saved.placed[slot] = done; try persist(); continue }
        also = main
        key = CloudProjectFoldersRules.key(projectId: project.id)
      } else {
        guard let named = Self.key(projectId: project.id, rootId: rootId) else { continue }
        key = named
      }
      guard let folder = folders[key]?.path, project.folders.contains(folder),
        CloudProjectFoldersRules.realFolder(URL(fileURLWithPath: folder)) else { continue }
      try check()
      // A folder that already is a repository is the person's own work. Recovery is
      // first arrival only and never touches it; this Mac's own backup continues.
      var own = stat()
      if lstat(folder + "/.git", &own) == 0 {
        saved.placed[slot] = op.opId
        if let also { saved.placed[also] = op.opId }
        try persist()
        continue
      }
      // One slot that cannot be placed yet never stops the other projects.
      do {
        // d24: a large copy goes up in parts, each a version that says it is not whole. The newest whole one is placed.
        let versions = saved.operations.values.filter { $0.entityId == slot && !notWhole.contains($0.opId) }
          .sorted { $0.createdAt == $1.createdAt ? $0.opId > $1.opId : $0.createdAt > $1.createdAt }
        var done: String?
        for version in versions where done == nil {
          do {
            try await place(slot: slot, op: version, projectId: project.id, name: Self.name(project), folder: folder)
            done = version.opId
          } catch is NotWholeYet { notWhole.insert(version.opId) }
        }
        guard let done else {
          problems.append("Code for " + Self.name(project) + " is still going up from your other computer. It comes by itself.")
          continue
        }
        if let also { saved.placed[also] = done; saved.repositories[also] = saved.repositories[slot]; try persist() }
      }
      catch is CancellationError { throw CancellationError() }
      catch { problems.append("Code for " + Self.name(project) + " is waiting: " + Self.reason(error)) }
    }
  }

  private func place(slot: String, op: CloudOperation, projectId: String, name: String, folder: String) async throws {
      let opened = reader(), ref = try reference(op)
      let manifest = try await opened.manifest(ref)
      guard manifest.projectId == op.projectId, manifest.rootId == op.rootId, manifest.snapshotId == op.opId,
        manifest.deviceId == op.originDevice else { throw CloudBackupError.invalidManifest }
      guard manifest.scanComplete else { throw NotWholeYet() }
      let staging = directory.appendingPathComponent("restore-" + UUID().uuidString, isDirectory: true)
      defer { try? FileManager.default.removeItem(at: staging) }
      let planner = CloudRestorePlanner(reader: opened, fetchConcurrency: 6)
      let plan = try await planner.plan(manifest: manifest, sourceManifestHash: ref.sha256, destination: staging)
      let receipt = try await planner.restore(restoreId: plan.restoreId, planDigest: plan.digest)
      guard receipt.ready, receipt.destination == staging.path else { throw CloudBackupError.readbackFailed }
      // A file under a link is left out alone (never written through the link); the rest of the code is placed.
      for item in plan.refused { problems.append("Code for " + name + ": " + item.relativePath + " was not placed: " + item.reason) }
      let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
      try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let lifetime = self.lifetime, allowed = self.allowed
      try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await recover(projectId, folder, staging, scratch, {
          try lifetime.check()
          try Task.checkCancellation()
          guard allowed() else { throw CloudFailure.unavailable }
        })
      }
      try check()
      let captures = directory.appendingPathComponent("captures", isDirectory: true)
      try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let backup = CloudBackupEngine(stateDirectory: directory.appendingPathComponent("snapshots"), brain: brain, secrets: secrets,
        classify: { path, source in CloudCodeBackupPackage.classification(path: path, sourceId: source) }, outbox: outbox)
      try await backup.adoptVerifiedManifest(manifest, sourceDirectory: captures.appendingPathComponent(slot))
      let description = try JSONDecoder().decode(CloudCodeBackupPackage.Description.self,
        from: Data(contentsOf: staging.appendingPathComponent("code.json")))
      saved.repositories[slot] = description.repositories
      rememberHistory(slot, description.withoutHistory, leftOut: description.leftOut)
      saved.placed[slot] = op.opId
      try persist()
  }

  public func sourceInventory() async throws -> [CloudSourceInventory] {
    let waiting = Set(saved.operations.values.map(\.entityId)).subtracting(saved.placed.keys)
    // 15 Dec: before its first look it cannot say that everything is copied.
    let reasons = (ready ? [] : ["This Mac's code was not compared with your Cloud yet. Nothing new was copied."]) + problems + (waiting.isEmpty ? [] : ["Code is waiting for its project folder or saved-password key."])
    var sources: [CloudSourceInventory] = [.init(sourceId: "code-backup", inventoryRow: "I23", domain: "backup", items: saved.operations.count, bytes: 0,
      complete: reasons.isEmpty, blockedReasons: reasons)]
    for (slot, versions) in Dictionary(grouping: saved.operations.values, by: \.entityId) {
      let pending = saved.placed[slot] == nil
      sources.append(.init(sourceId: slot, inventoryRow: "I23", domain: "backup", items: versions.count, bytes: 0,
        complete: !pending && problems.isEmpty, blockedReasons: pending ? ["Code is waiting for recovery on this Mac."] : problems))
    }
    // Said on the page's Code row and in the tools, and never a reason to wait: the copies are up.
    let lines = [CloudCodeBackupPackage.historyLine((saved.withoutHistory ?? [:]).values.reduce(0, +)),
      CloudCodeBackupPackage.leftOutLine((saved.leftOut ?? [:]).values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: +) })].compactMap { $0 }
    if !lines.isEmpty {
      let whole = sources[0]
      sources[0] = .init(sourceId: whole.sourceId, inventoryRow: whole.inventoryRow, domain: whole.domain, items: whole.items, bytes: whole.bytes,
        complete: whole.complete, blockedReasons: whole.blockedReasons, exclusions: [lines.joined(separator: " · ")])
    }
    return sources
  }
  public func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
    .init(cut: cut, operations: saved.operations.values.sorted { $0.opId < $1.opId }, files: [], coverage: [])
  }
  public func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
  public func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
    try check()
    guard !operations.isEmpty else { throw CloudFailure.invalidRequest }
    for op in operations {
      _ = try reference(op)
      if let old = saved.operations[op.opId], old != op { throw CloudFailure.idReused }
    }
    return .init(preparationId: BackendCloudBrainMemoryHash.operationId(try CloudBackupDigest.of(operations)), operations: operations, files: files)
  }
  public func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    let checked = try await validateIncoming(prepared.operations, files: prepared.files)
    guard checked.preparationId == prepared.preparationId else { throw CloudFailure.idReused }
    // Upgrade an older blocked recovery receipt once. New receipts are stable:
    // replay does not rewrite the whole index or fetch an already placed tree.
    if let receipt = saved.receipts[prepared.preparationId], receipt.counts.files == 0,
      receipt.counts.blocked == 0, receipt.results.allSatisfy({ $0.status == .applied }) {
      if prepared.operations.contains(where: { saved.placed[$0.entityId] == nil }) { arrivalRequested = true; scheduleArrival() }
      return receipt
    }
    for op in prepared.operations { saved.operations[op.opId] = op }
    // The pack imports the authenticated backup index, not its entire old tree.
    // Do not hold every domain's download queue while restoring these nested objects.
    // Coverage still reads the durable pending slots, never this metadata receipt's
    // record count as a count of files already on this Mac.
    let results = prepared.operations.map { op in
      CloudItemResult(entityId: op.entityId, status: .applied)
    }
    let receipt = CloudImportReceipt(preparationId: prepared.preparationId, inventoryRow: "I23", results: results,
      counts: .init(domains: 1, records: results.count, files: 0, bytes: 0, blocked: 0))
    saved.receipts[receipt.preparationId] = receipt
    try persist()
    if prepared.operations.contains(where: { saved.placed[$0.entityId] == nil }) { arrivalRequested = true; scheduleArrival() }
    return receipt
  }
  public func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification {
    .init(verified: saved.receipts[receipt.preparationId] == receipt, counts: receipt.counts, reasons: [])
  }
}

extension BackendCodeBackupActions {
  public func cloudCodeIsOff(_ projectId: String) -> Bool { ledger.mode(projectId) == .off }
}
