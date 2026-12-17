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
  private struct Saved: Codable {
    var operations: [String: CloudOperation] = [:]
    var captured: [String: String] = [:]
    var repositories: [String: [String]] = [:]
    var placed: [String: String] = [:]
    var receipts: [String: CloudImportReceipt] = [:]
    /// Bytes a folder held when it was last copied (15 Dec; absent in older files).
    var sizes: [String: Int64]? = nil
  }
  /// A copy includes the project's files and full repository history, uncompressed. The limit applies to growth since
  /// the last copy, or to the full size for a first copy. If the limit is exceeded, the Cloud page and log report why
  /// the copy was skipped. The limit is set in this Mac's defaults.
  public static let limitKey = "cloud.codeBackupLimitMB", limitMegabytes = 150
  public static func limit(_ defaults: UserDefaults = .standard) -> Int64 {
    Int64(max(0, defaults.object(forKey: limitKey) as? Int ?? limitMegabytes)) * 1_000_000
  }
  struct TooLarge: Error { let megabytes: Int64 }
  private let directory: URL
  private let deviceId: String
  private let brain: any CloudContentPort
  private let secrets: any CloudContentPort
  private let outbox: any CloudOutboxPort
  private let fetch: Fetch
  private let projects: Projects
  private let recover: Recover
  private let roots: Roots
  private var hashes: [String: CloudCodeBackupPackage.FileHashes] = [:]
  private let allowed: @Sendable () -> Bool
  private let limit: @Sendable () -> Int64
  private var saidTooLarge: Set<String> = []
  private let lifetime: CloudArrivalWriteLifetime
  private var saved: Saved
  private var busy = false
  private var registered = false
  private var ready = false
  private var capturing: Set<String> = []
  private var problems: [String] = []
  private var actions: BackendCodeBackupActions?
  private let bindingId = UUID()

  public init(directory: URL, deviceId: String, brain: any CloudContentPort, secrets: any CloudContentPort,
    outbox: any CloudOutboxPort, fetch: @escaping Fetch, projects: @escaping Projects, roots: @escaping Roots,
    recover: @escaping Recover, allowed: @escaping @Sendable () -> Bool = { true },
    limit: @escaping @Sendable () -> Int64 = { BackendCloudCodeBackup.limit() },
    lifetime: CloudArrivalWriteLifetime = .init()) throws {
    guard UUID(uuidString: deviceId) != nil, directory.isFileURL else { throw CloudFailure.invalidRequest }
    self.directory = directory; self.deviceId = deviceId; self.brain = brain; self.secrets = secrets
    self.outbox = outbox; self.fetch = fetch; self.projects = projects; self.roots = roots; self.recover = recover
    self.allowed = allowed; self.limit = limit; self.lifetime = lifetime
    let file = directory.appendingPathComponent("index.json")
    if FileManager.default.fileExists(atPath: file.path) { saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)) }
    else { saved = .init() }
  }

  /// Safe to call again after a failed start: the adapter registers once (SYNC refuses a
  /// second owner of "backup"), and capture waits until one read of the Cloud succeeded.
  public func start(actions: BackendCodeBackupActions? = nil) async throws {
    if ready { await look(); return }
    try check()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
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
    await look()
  }

  public func stop() async {
    lifetime.invalidate()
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
    defer { busy = false }
    do {
      try check()
      problems = []
      try await placeWaiting()
      // A slot whose arrival is still waiting is never captured as a competing copy.
      let waiting = try waitingSlots()
      let known = try await projects(), folders = try await roots([])
      try adoptOldNames(known, folders)
      for project in known {
        try check()
        for (rootId, root) in Self.folders(of: project.id, in: folders) {
          let slot = try CloudBackupDigest.of([project.id, rootId])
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
            problems.append("Code for " + project.id + " is not copied: more than \(large.megabytes) MB would go up at once.")
            if saidTooLarge.insert(slot).inserted {
              CloudSyncDiagnostics.shared.info("code backup: " + project.id + " is not copied, more than \(large.megabytes) MB would go up at once (said once per launch)")
            }
          }
          catch { problems.append("Code for " + project.id + " is waiting: " + Self.reason(error)) }
        }
      }
    } catch is CancellationError { }
    catch { problems = ["Code recovery or backup is waiting: " + Self.reason(error)] }
    if let engine = outbox as? CloudSyncEngine { try? await engine.refreshCoverage() }
  }

  public func capture(projectId: String, rootId: String = BackendCloudCodeBackup.mainRoot, root: URL) async throws {
    try check()
    guard PROJProjects.isValidID(projectId), Self.key(projectId: projectId, rootId: rootId) != nil else { throw CloudFailure.invalidRequest }
    guard !BackendCodeBackupActions.atOrAboveProtected(root.path, bounds: .live()) else { throw CloudBackupError.unsafePath }
    let slot = try CloudBackupDigest.of([projectId, rootId])
    guard capturing.insert(slot).inserted else { throw CloudFailure.versionChanged }
    defer { capturing.remove(slot) }
    let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let copied = saved.captured[slot] != nil
    // A folder copied by an earlier version goes on as before: what it holds now counts as copied.
    if copied, saved.sizes?[slot] == nil { try rememberSize(slot, root); try persist() }
    // Never copied: asked before any of its files is read.
    if !copied { try refuseTooLarge(slot, root) }
    let looked = try await CloudCodeBackupPackage.fingerprint(source: root, scratch: scratch, known: try fileHashes(slot))
    let fingerprint = looked.digest
    try keepFileHashes(slot, looked.hashes)
    if saved.captured[slot] == fingerprint { return }
    if copied { try refuseTooLarge(slot, root) }
    let package = directory.appendingPathComponent("package-" + UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: package) }
    let description = try await CloudCodeBackupPackage.capture(source: root, package: package, scratch: scratch,
      preservingRepositories: saved.repositories[slot] ?? [])
    guard description.sourceDigest == fingerprint else {
      // Changed since the look, or a stale hash: the next look reads every byte of this folder again.
      try keepFileHashes(slot, [:])
      throw CloudBackupError.changedDuringRead
    }
    try check()
    let captures = directory.appendingPathComponent("captures", isDirectory: true)
    try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let stablePackage = captures.appendingPathComponent(slot, isDirectory: true)
    try lifetime.withMutation {
      if FileManager.default.fileExists(atPath: stablePackage.path) { try FileManager.default.removeItem(at: stablePackage) }
      try FileManager.default.moveItem(at: package, to: stablePackage)
    }
    defer { try? FileManager.default.removeItem(at: stablePackage) }
    let databases = try Self.exportDatabases(package: stablePackage, source: root)
    let state = directory.appendingPathComponent("snapshots", isDirectory: true)
    let engine = CloudBackupEngine(stateDirectory: state, brain: brain, secrets: secrets,
      classify: { path, source in CloudCodeBackupPackage.classification(path: path, sourceId: source) }, outbox: outbox)
    let snapshot = try await engine.snapshot(.init(projectId: projectId, rootId: rootId, deviceId: deviceId, directory: stablePackage,
      verifiedDatabases: databases),
      eventCursor: fingerprint, at: outbox.serviceTime() ?? CloudSyncBytes.now(), requireComplete: true, preserveAbsent: true)
    guard snapshot.manifest.scanComplete else { throw CloudBackupError.incomplete }
    let op = try Self.operation(snapshot)
    saved.operations[op.opId] = op
    saved.captured[slot] = fingerprint
    try rememberSize(slot, root)
    saved.repositories[slot] = description.repositories
    // This is our existing local tree, not an arrival to reapply to ourselves.
    saved.placed[slot] = op.opId
    try persist()
  }

  private func rememberSize(_ slot: String, _ root: URL) throws {
    var sizes = saved.sizes ?? [:]
    sizes[slot] = try CloudCodeBackupPackage.size(source: root, stopAfter: .max)
    saved.sizes = sizes
  }
  /// Only what came since the last copy counts; a folder never copied counts whole.
  private func refuseTooLarge(_ slot: String, _ root: URL) throws {
    let limit = self.limit(), base = saved.captured[slot] == nil ? 0 : saved.sizes?[slot] ?? 0
    guard try CloudCodeBackupPackage.size(source: root, stopAfter: limit + base) - base > limit else { return }
    throw TooLarge(megabytes: limit / 1_000_000)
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

  private static func operation(_ snapshot: CloudBackupSnapshot) throws -> CloudOperation {
    let m = snapshot.manifest, identity = try CloudBackupDigest.of([m.projectId, m.rootId])
    let payload = CloudValue(try NativeRPCValue.parseJSON(CloudWire.canonical(snapshot.root)))
    return .init(v: 1, opId: m.snapshotId, originDevice: m.deviceId, domain: "backup", entityId: identity,
      revision: m.snapshotId, parents: m.parentSnapshotId.map { [$0] } ?? [], kind: .put,
      projectId: m.projectId, rootId: m.rootId, source: .init(sourceId: identity, recordId: m.snapshotId), createdAt: m.at,
      payload: payload, payloadHash: try CloudBackupDigest.of(payload))
  }
  /// Which failure, not only its kind (two causes must never read as one). Only payload-free cases are named:
  /// these lines reach this Mac's Cloud page and coverage, so a path or a service message never goes in.
  static func reason(_ error: Error) -> String {
    if let failure = error as? CloudBackupError { return "CloudBackupError." + String(describing: failure) }
    if let failure = error as? CloudFailure {
      if case .remote(_) = failure { return "CloudFailure.remote" }
      return "CloudFailure." + String(describing: failure)
    }
    return String(describing: type(of: error))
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
      catch { problems.append("Code for " + project + " is waiting: " + Self.reason(error)) }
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
          else { problems.append("Code for " + project.id + " is waiting: saved by an older version with several folders, until that Mac saves it again.") }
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
        try await place(slot: slot, op: op, projectId: project.id, folder: folder)
        if let also { saved.placed[also] = op.opId; saved.repositories[also] = saved.repositories[slot]; try persist() }
      }
      catch is CancellationError { throw CancellationError() }
      catch { problems.append("Code for " + project.id + " is waiting: " + Self.reason(error)) }
    }
  }

  private func place(slot: String, op: CloudOperation, projectId: String, folder: String) async throws {
      let opened = reader(), ref = try reference(op)
      let manifest = try await opened.manifest(ref)
      guard manifest.projectId == op.projectId, manifest.rootId == op.rootId, manifest.snapshotId == op.opId,
        manifest.deviceId == op.originDevice, manifest.scanComplete else { throw CloudBackupError.invalidManifest }
      let staging = directory.appendingPathComponent("restore-" + UUID().uuidString, isDirectory: true)
      defer { try? FileManager.default.removeItem(at: staging) }
      let planner = CloudRestorePlanner(reader: opened)
      let plan = try await planner.plan(manifest: manifest, sourceManifestHash: ref.sha256, destination: staging)
      let receipt = try await planner.restore(restoreId: plan.restoreId, planDigest: plan.digest)
      guard receipt.ready, receipt.destination == staging.path else { throw CloudBackupError.readbackFailed }
      // A file under a link is left out alone (never written through the link); the rest of the code is placed.
      for item in plan.refused { problems.append("Code for " + projectId + ": " + item.relativePath + " was not placed: " + item.reason) }
      let scratch = directory.appendingPathComponent("scratch", isDirectory: true)
      try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let lifetime = self.lifetime, allowed = self.allowed
      try await recover(projectId, folder, staging, scratch, {
        try lifetime.check()
        try Task.checkCancellation()
        guard allowed() else { throw CloudFailure.unavailable }
      })
      try check()
      let captures = directory.appendingPathComponent("captures", isDirectory: true)
      try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let backup = CloudBackupEngine(stateDirectory: directory.appendingPathComponent("snapshots"), brain: brain, secrets: secrets,
        classify: { path, source in CloudCodeBackupPackage.classification(path: path, sourceId: source) }, outbox: outbox)
      try await backup.adoptVerifiedManifest(manifest, sourceDirectory: captures.appendingPathComponent(slot))
      let description = try JSONDecoder().decode(CloudCodeBackupPackage.Description.self,
        from: Data(contentsOf: staging.appendingPathComponent("code.json")))
      saved.repositories[slot] = description.repositories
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
    if let receipt = saved.receipts[prepared.preparationId] { return receipt }
    for op in prepared.operations { saved.operations[op.opId] = op }
    try persist()
    // No reentrant pull/flush here: nested downloads use SYNC's existing sealedFile
    // route, while the current pack keeps its authenticated signer and journal.
    do { try await placeWaiting() }
    catch is CancellationError { throw CancellationError() }
    catch { problems = ["Code is saved and waiting for recovery on this Mac."] }
    let results = prepared.operations.map { op in
      CloudItemResult(entityId: op.entityId, status: saved.placed[op.entityId] == nil ? .blocked : .applied,
        reason: saved.placed[op.entityId] == nil ? "waiting_for_code_recovery" : nil)
    }
    let receipt = CloudImportReceipt(preparationId: prepared.preparationId, inventoryRow: "I23", results: results,
      counts: .init(domains: 1, records: results.count, files: results.filter { $0.status == .applied }.count, bytes: 0,
        blocked: results.filter { $0.status == .blocked }.count))
    saved.receipts[receipt.preparationId] = receipt
    try persist()
    return receipt
  }
  public func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification {
    .init(verified: saved.receipts[receipt.preparationId] == receipt, counts: receipt.counts, reasons: [])
  }
}

extension BackendCodeBackupActions {
  public func cloudCodeIsOff(_ projectId: String) -> Bool { ledger.mode(projectId) == .off }
}
