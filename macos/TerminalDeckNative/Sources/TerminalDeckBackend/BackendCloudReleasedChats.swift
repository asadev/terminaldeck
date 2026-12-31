import Foundation
import Darwin
import TerminalDeckNativeCore

/// The released account's chat owners. These are ordinary SYNC adapters, not Arrival
/// catalogue entries. A listing never claims, moves or launches the conversation it downloads.
public actor BackendCloudReleasedChats {
  public struct Ports: Sendable {
    public let homes: @Sendable () async throws -> [BackendCloudConversationHome]
    public let projects: @Sendable () async -> [BackendCloudBrainProjectRoot]
    public let resolveProject: @Sendable (String, String) async -> URL?
    public let filesArrived: @Sendable () async -> Void
    public let mayUpload: @Sendable () async -> Bool
    public let chatCut: @Sendable () async throws -> BackendCloudReleasedChatCut
    public let isListed: @Sendable (Set<String>, Set<String>) async -> Bool?
    /// fix9 C47/C56: the three picture paths new in 0.23.7.8 (Hoot screenshots, browser screenshots, project pictures)
    /// are captured only once every recent Mac understands them; a 0.23.7 Mac would park every piece. Chats go on.
    public let picturesMayUpload: @Sendable () async -> Bool
    public init(homes: @escaping @Sendable () async throws -> [BackendCloudConversationHome],
      projects: @escaping @Sendable () async -> [BackendCloudBrainProjectRoot],
      resolveProject: @escaping @Sendable (String, String) async -> URL?,
      filesArrived: @escaping @Sendable () async -> Void = {},
      mayUpload: @escaping @Sendable () async -> Bool,
      chatCut: @escaping @Sendable () async throws -> BackendCloudReleasedChatCut,
      isListed: @escaping @Sendable (Set<String>, Set<String>) async -> Bool?,
      picturesMayUpload: @escaping @Sendable () async -> Bool = { true }) {
      self.homes = homes; self.projects = projects; self.resolveProject = resolveProject
      self.filesArrived = filesArrived; self.chatCut = chatCut; self.isListed = isListed; self.mayUpload = mayUpload
      self.picturesMayUpload = picturesMayUpload
    }
  }

  public static let rows: Set<String> = ["I08", "I17", "I18", "I19", "I20"]
  public static let domains = Set(CloudConversationProvider.allCases.map(\.domain) +
    [CloudBrainFilesFormat.domain("I08"), CloudBrainFilesFormat.domain("I20")])
  private let outbox: any CloudOutboxPort
  private let content: any CloudContentPort
  private let device: String
  private let subjectHash: String
  private let dataRoot: URL
  private let hootRoot: URL
  private let directory: URL
  private let ports: Ports
  private let gate = BackendReleasedChatGate()
  private let projectMap = BackendReleasedChatProjects()
  private let pictures = BackendReleasedChatPictures()
  private var providers: [CloudConversationProvider: BackendCloudConversationAdapter] = [:]
  private var files: [BackendCloudBrainFiles] = []
  private var pumps: [BackendCloudBrainFilesPump] = []
  private var registered = Set<String>()
  private var domainsToRegister: [BackendReleasedChatDomain] = []
  private var archive: BackendCloudConversationArchive?
  private var homeKeys: BackendCloudConversationHomeKeys?
  private var history: BackendCloudReleasedChatHistory?
  private var watchers: [DeckMemoryWatcher] = []
  private var links: BackendCloudReleasedChatLinks?
  private var appSources: [BackendCloudBrainFilesSource] = []
  private var selectedRoots: [CloudConversationRoot] = []
  private var work: Task<Void, Never>?
  private var again = false
  private var stopped = true
  private var starting = false
  private var starts: Task<Void, Never>?
  // 26 Dec: a full pass (links, every folder walked, everything captured) ran at the end of every chat round, every 37 s,
  // also when nothing had changed. It runs for a reason now; see `fullPassNeeded`.
  /// The net under every reason: one full pass at least this often.
  public static let fullPassEvery: Duration = .seconds(30 * 60)
  /// The last look of the lists and of the uploader's own sources and Bin marks.
  private var look: BackendCloudReleasedChatRelations.Look?
  /// A full pass is owed: something changed, or the last one did not get to its end.
  private var owed = true
  /// False while a folder has no watcher: then every round is a full pass, as before.
  private var watching = false
  private var unwatchedSaid = false
  private var fullPassAt: ContinuousClock.Instant?
  private(set) var fullPasses = 0
  /// 1 Jan 2027: a chat of a working session is saved whole every few seconds. Its file is recorded now and then, and once
  /// when it is quiet; until `lookAt` a save of only such files is no reason for a pass. `later` wakes the owner then, once.
  private var heldFiles = Set<String>()
  private var lookAt: ContinuousClock.Instant?
  private var later: Task<Void, Never>?
  private var pace = BackendCloudReleasedChats.chatPace
  func setPace(_ value: BackendCloudBrainFilesPace) { pace = value }
  /// Whole saved conversations and nothing else: each save is the conversation again, a little longer. Drafts, unsent messages, jobs,
  /// settings, pictures, links and the notes of `I08` keep every version.
  static let chatPace = BackendCloudBrainFilesPace(applies: { source, relative in
    guard ["session-chats", "hoot-chat", "hoot-tasks", "hoot-lasting"].contains(source) else { return false }
    let name = (relative as NSString).lastPathComponent
    return name == "chat.json" || (name.hasPrefix("chat-") && name.hasSuffix(".json"))
  })
  var clock: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
  func setClock(_ value: @escaping @Sendable () -> ContinuousClock.Instant) { clock = value }

  /// The raw archive: every history file of the AI apps themselves (Claude, Codex, Gemini), helper agents' too. The app's own
  /// chats, Hoot's, job chats, drafts and knowledge (rows I08 and I20) are not part of it and always travel.
  public static let rawDomains = Set(CloudConversationProvider.allCases.map(\.domain))
  /// The raw archive is off by default. It can queue ahead of newer notes, so the owner opts in.
  /// `BackendCloudChatsUploader` sends session chats separately.
  public static let switchKey = "cloud.rawChatHistoriesTravel"
  public static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: switchKey) as? Bool ?? false }
  private var raw: Bool
  private func carries(_ domain: String) -> Bool { raw || !Self.rawDomains.contains(domain) }
  /// The switch changed while the app runs: everything stops and is taken off the sync core; `keepStarting` begins again with
  /// what the switch allows now.
  public func setRawArchive(_ on: Bool) async {
    guard raw != on else { return }
    await stop()
    raw = on
  }
  /// The sync core keeps no owner that stopped: a record of its kinds waits then, and the feed goes on.
  private func takeOff() async {
    let mine = registered
    registered = []
    if !mine.isEmpty { await outbox.withdraw(domains: mine) }
  }

  public init(outbox: any CloudOutboxPort, content: any CloudContentPort, deviceId: String,
    subjectHash: String, dataRoot: URL, hootRoot: URL, directory: URL, ports: Ports,
    rawArchive: Bool = BackendCloudReleasedChats.isOn()) throws {
    try BackendCloudConversationAccount.check(directory, subjectHash: subjectHash)
    try CloudSyncBytes.transportID(deviceId)
    self.outbox = outbox; self.content = content; device = deviceId.lowercased(); self.subjectHash = subjectHash
    self.dataRoot = dataRoot; self.hootRoot = hootRoot; self.directory = directory; self.ports = ports; raw = rawArchive
  }

  /// Seconds before each further try; the last one stays.
  public static let retryDelays: [UInt64] = [30, 60, 120, 300, 600]
  /// Starts, and keeps trying by itself until it runs or is stopped (15 Dec 2026). The first Cloud read waits its turn
  /// (`firstRead`), which can take long, and a lost network or a lock can still end a try. Before, a refused read failed the
  /// setup of EVERY kind: all of it ran again every ten minutes for ever, and the log said nothing (a busy refusal writes
  /// no line). Each try that does not start has its own line now, and the other kinds are left alone.
  /// `started` runs once, after the start.
  public func keepStarting(watch: Bool = true,
                           pause: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0 * 1_000_000_000) },
                           started: @escaping @Sendable () async -> Void = {}) {
    guard starts == nil, stopped else { return }
    starts = Task { [weak self] in await self?.startUntilRunning(watch: watch, pause: pause, started: started) }
  }
  private func startUntilRunning(watch: Bool, pause: @Sendable (UInt64) async throws -> Void, started: @Sendable () async -> Void) async {
    var tries = 0
    while !Task.isCancelled {
      do {
        // A start that was stopped may still be on its way out; `start` would return at once and look like a success.
        guard !starting else { throw CloudFailure.unavailable }
        try await start(watch: watch)
        guard !Task.isCancelled else { return }
        starts = nil
        if tries > 0 { CloudSyncDiagnostics.shared.info("chats and drafts: started (try \(tries + 1))") }
        await started()
        return
      } catch {
        // A stop or a sign-out ended it: nothing is tried again, and `stop` already let go of this task.
        guard !Task.isCancelled else { return }
        let wait = Self.retryDelays[min(tries, Self.retryDelays.count - 1)]
        tries += 1
        CloudSyncDiagnostics.shared.info("chats and drafts: not started (\(CloudSyncDiagnostics.kind(error))); tried again in \(wait) s")
        do { try await pause(wait) } catch { return }
      }
    }
  }

  /// Pull before the local baseline, through exactly the same released engine as memory/files.
  /// A failed first pull leaves capture off; `keepStarting` tries again.
  public func start(watch: Bool = true) async throws {
    guard !starting else { return }
    starting = true
    defer { starting = false }
    stopped = false
    owed = true; look = nil; fullPassAt = nil; watching = false
    gate.open()
    let lifetime = try gate.current()
    do {
      if files.isEmpty { try prepareFiles() }
      if raw, archive == nil { try await prepareRawArchive() }
      try lifetime.check()
      for domain in domainsToRegister where carries(domain.domain) && !registered.contains(domain.domain) {
        try await outbox.register(adapter: domain)
        registered.insert(domain.domain)
      }
      try await outbox.firstRead(owner: "chats and drafts", domains: registered)
      try lifetime.check()
      projectMap.set(await ports.projects())
      try await reproject()
      await ports.filesArrived()
      if watch { try await watchHomes() }
      try lifetime.check()
      for pump in pumps { await pump.start() }
      nudge()
    } catch {
      gate.close(); stopped = true
      for pump in pumps { await pump.stop() }
      for watcher in watchers { watcher.stop() }; watchers = []
      await takeOff()
      throw error
    }
  }

  /// The AI apps' own homes: only with the raw archive's switch on. After `prepareFiles` (it uses the links made there).
  private func prepareRawArchive() async throws {
    guard let links else { throw CloudFailure.unavailable }
    let keys = try BackendCloudConversationHomeKeys(directory: directory.appendingPathComponent("homes"), subjectHash: subjectHash)
    let roots = try await keys.roots(ports.homes())
    let archive = try BackendCloudConversationArchive(directory: directory.appendingPathComponent("archive"), content: content, subjectHash: subjectHash)
    let chunks = try BackendCloudConversationChunks(directory: directory.appendingPathComponent("chunks"), content: content, subjectHash: subjectHash)
    let journal = try BackendCloudConversationReconciler(directory: directory.appendingPathComponent("journal"), subjectHash: subjectHash)
    let history = try BackendCloudReleasedChatHistory(directory: directory.appendingPathComponent("native-history"), gate: gate, links: links)
    var made: [CloudConversationProvider: BackendCloudConversationAdapter] = [:], domains: [BackendReleasedChatDomain] = []
    for provider in CloudConversationProvider.allCases {
      let selected = roots.filter { $0.provider == provider }
      guard !selected.isEmpty else { throw CloudFailure.unavailable }
      let adapter = try BackendCloudConversationAdapter(provider: provider, roots: selected,
        chunks: chunks, archive: archive, reconciler: journal, deviceID: device, subjectHash: subjectHash)
      await adapter.setCaptureAdmission { file in
        _ = try links.gate.current()
        return links.providerCaptureAllowed(file)
      }
      made[provider] = adapter
      domains.append(.init(adapter: adapter, domain: provider.domain, gate: gate,
        received: { [weak self] origins in await self?.received(origins: origins) }))
    }
    // All of it or nothing: a failed try builds it again.
    homeKeys = keys; selectedRoots = roots; self.history = history; providers = made; domainsToRegister += domains
    self.archive = archive
  }
  /// The app's own chats, Hoot's, job chats, drafts and knowledge (I20, I08), and the links that say which session each is of.
  private func prepareFiles() throws {
    let links = BackendCloudReleasedChatLinks(directory: directory, device: device, gate: gate, isListed: ports.isListed)
    let gate = gate, projectMap = projectMap, ports = ports, pictures = pictures
    let appSources = BackendCloudBrainAppChats.sources(dataRoot: dataRoot, hootRoot: hootRoot)
    self.appSources = appSources
    links.declareSources(appSources)
    guard let linkSource = links.source() else { throw CloudFailure.invalidRequest }
    let linkedAppSources = [linkSource] + appSources.map { source in
      BackendCloudBrainFilesSource(sourceId: source.sourceId, root: source.root, include: source.include,
        exclude: source.exclude, localOnlyRemovals: source.localOnlyRemovals, leanParts: source.leanParts, excludeExecutables: source.excludeExecutables, binaryBlockedReason: source.binaryBlockedReason,
        optional: source.optional, projection: .custom { incoming in
          guard try await links.incomingAllowed(source: incoming.sourceId, relative: incoming.relative, origin: incoming.originDevice) else {
            return .waiting("This chat is waiting for the released chat owner's current listing or Put back.")
          }
          switch source.projection {
          case .createOnly(let transform):
            var bytes = try transform?(incoming.relative, incoming.bytes) ?? incoming.bytes
            if source.sourceId == "session-chats", (incoming.relative as NSString).lastPathComponent == "job.json" {
              var job = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
              if let original = job["historyPath"].string {
                guard let path = try links.ownedPath(original, origin: incoming.originDevice, file: true),
                  FileManager.default.fileExists(atPath: path.path) else { return .waiting("This job's own history is still arriving.") }
                job = job.setting("historyPath", .string(path.path))
              }
              if let project = job["session"]["projectId"].string, project != PROJProjects.independentID {
                guard let path = await ports.resolveProject(project, "root") else { return .waiting("This job's project folder is still arriving.") }
                job = job.setting("session", job["session"].setting("cwd", .string(path.path)))
              } else if let original = job["session"]["cwd"].string,
                let path = try links.ownedPath(original, origin: incoming.originDevice, file: false) {
                job = job.setting("session", job["session"].setting("cwd", .string(path.path)))
              }
              bytes = try job.encodedJSON()
            }
            return .write(source.root.appendingPathComponent(incoming.relative), bytes)
          case .archiveOnly(let reason): return .archiveOnly(reason)
          case .custom(let place): return try await place(incoming)
          }
        }, project: source.project, modifiedAt: source.modifiedAt)
    }
    var knowledgeSources = BackendCloudBrainFlow.sources(dataRoot: dataRoot, hootRoot: hootRoot,
      projects: [], resolveProject: ports.resolveProject).filter { $0.sourceId != "flow" }
    knowledgeSources = knowledgeSources.map { source in
      guard source.sourceId == "knowledge" else { return source }
      return .init(sourceId: source.sourceId, root: source.root, include: source.include, exclude: source.exclude,
        projection: source.projection, project: { projectMap.identity($0) })
    }
    var made: [BackendCloudBrainFiles] = [], handers: [BackendCloudBrainFilesPump] = [], domains: [BackendReleasedChatDomain] = []
    for (row, sources) in [("I20", linkedAppSources), ("I08", knowledgeSources)] {
      var dynamicSource: (@Sendable (String) -> BackendCloudBrainFilesSource?)? = nil
      var captureAdmission: (@Sendable (String, String) -> Bool)? = nil
      if row == "I20" {
        dynamicSource = { id in links.source(id) }
        captureAdmission = { source, relative in
          (!BackendReleasedChatPictures.isNew(source: source, relative: relative) || pictures.open) && links.captureAllowed(source: source, relative: relative)
        }
      }
      let file = try BackendCloudBrainFiles(inventoryRow: row, deviceId: device,
        stateRoot: directory.appendingPathComponent(row), sources: sources,
        dynamicSource: dynamicSource, pace: row == "I20" ? pace : nil, captureAdmission: captureAdmission)
      made.append(file)
      handers.append(try .init(engine: file, outbox: BackendReleasedChatOutbox(base: outbox, gate: gate, lifetime: nil, mayUpload: ports.mayUpload), subjectHash: subjectHash,
        bound: .init(domain: CloudBrainFilesFormat.domain(row), freeDisk: { CloudSyncStaging.volumeFreeBytes(self.directory) },
          gateOpen: {
            guard (try? gate.current()) != nil else { return false }
            return await ports.mayUpload()
          })))
      domains.append(.init(adapter: file, domain: CloudBrainFilesFormat.domain(row), gate: gate,
        received: { [weak self] origins in await self?.received(origins: origins) }, mayUpload: ports.mayUpload))
    }
    // All of it or nothing: a failed try builds it again.
    self.links = links; files = made; pumps = handers; domainsToRegister += domains
  }

  /// A path as FSEvents says it.
  private nonisolated static func realPath(_ url: URL) -> String { ArrivalNativeSystemPath.path(url.resolvingSymlinksInPath().path) }

  /// FSEvents is shared with the existing file owners. The account's own Cloud state is
  /// excluded, so downloaded bytes and journal writes cannot create a self-sustaining scan.
  private func watchHomes() async throws {
    for watcher in watchers { watcher.stop() }; watchers = []; watching = false
    var homes: [BackendCloudConversationHome] = []
    if raw { homes = try await ports.homes() }
    let data = Self.realPath(dataRoot)
    // Every folder that is captured is watched (project pictures and browser screenshots were not; only the round saw them).
    let captured = appSources.map(\.root)
    let candidates = homes.map(\.directory) + [dataRoot, hootRoot] + captured.filter { !Self.realPath($0).hasPrefix(data + "/") }
    let appRoots = (["session-chats", "hoot", "hoot-tasks", "hoot-lasting", "chat-drafts", "chat-outgoing", "copilot", "knowledge"]
        + (raw ? ["agent-homes", "account-logins", "profiles"] : []))
      .map { Self.realPath(dataRoot.appendingPathComponent($0)) }
    let relevant = Array(Set(homes.map { Self.realPath($0.directory) } + appRoots + captured.map(Self.realPath)))
    let profilesFile = Self.realPath(dataRoot.appendingPathComponent("profiles.json"))
    var watched = Set<String>(), all = true
    for candidate in candidates {
      var root = candidate
      while !FileManager.default.fileExists(atPath: root.path), root.path != "/" { root.deleteLastPathComponent() }
      let folder = Self.realPath(root)
      guard watched.insert(folder).inserted else { continue }
      if let watcher = DeckMemoryWatcher(root: folder, event: { [weak self] paths, overflow in
        let changed = overflow || paths.contains { path in
          guard !path.hasPrefix(data + "/cloud/") else { return false }
          return path == profilesFile || relevant.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        if changed { Task { await self?.changed(overflow ? [] : paths.filter { !$0.hasPrefix(data + "/cloud/") }) } }
      }) { watchers.append(watcher) } else { all = false }
    }
    watching = all
    // 31 Dec (row 23): without file events every round is a full pass. Said once, and once when it is over.
    if all == unwatchedSaid {
      unwatchedSaid = !all
      CloudSyncDiagnostics.shared.info(all ? "chats: every folder of chats is watched again"
        : "chats: macOS gives no file events for a folder of chats; every round looks at all of them until it does")
    }
  }

  public func refresh() async throws {
    guard !stopped else { return }
    let lifetime = try gate.current()
    projectMap.set(await ports.projects())
    if raw, let keys = homeKeys {
      let roots = try await keys.roots(ports.homes())
      selectedRoots = roots
      for (provider, adapter) in providers { try await adapter.setRoots(roots.filter { $0.provider == provider }) }
    }
    try lifetime.check()
    try await reproject()
    for pump in pumps { await pump.resumeIfHolding() }
    await ports.filesArrived()
    nudge()
    await work?.value
    for pump in pumps { try await pump.handOverAvailable() }
    await received()
  }

  /// The end of every chat round. `relations`: what the lists and the uploader say now; nil while a list is not read.
  public func listed(_ rows: [BackendCloudSessionsRead.Row], relations: BackendCloudReleasedChatRelations?,
    send: @escaping BackendCloudChatsUploader.Send) async {
    guard !stopped, (try? gate.current()) != nil else { return }
    // Other Macs' raw files come down only with the raw archive: nothing on this Mac reads them.
    if raw, let history { await history.listed(rows, send: send) }
    if let now = relations?.look, now != look { look = now; owed = true }
    if await fullPassNeeded() {
      owed = true
      do { try await refresh() } catch {
        // 31 Dec (row 23): this fault left no line; what arrived is placed all the same.
        if !(error is CancellationError) { _ = CloudSyncDiagnostics.shared.report("Cloud native chat history, a full pass", error) }
        await received()
      }
      return
    }
    // What waits for a listing, a project folder or another file is tried again each round, and so is a held handover.
    await received()
    for pump in pumps {
      do { try await pump.handOverAvailable() }
      catch is CancellationError { return }
      catch { _ = CloudSyncDiagnostics.shared.report("Cloud app chat capture", error) }
    }
  }
  /// Changes in the folders themselves come through the watchers (`nudge`). Here: everything they cannot see.
  private func fullPassNeeded() async -> Bool {
    // The AI apps' own histories (off by default) keep a full pass each round: their placing depends on more than this.
    if raw { return true }
    // While a Mac of the account is too old nothing may be captured; the pass stays owed and runs when this opens.
    guard await ports.mayUpload() else { owed = true; return false }
    if owed || !watching { return true }
    guard let fullPassAt, clock() - fullPassAt < Self.fullPassEvery else { return true }
    return await ports.picturesMayUpload() != pictures.open
  }

  private var receiving = false
  private var receiveAgain = false
  private var receiveWaiters: [CheckedContinuation<Void, Never>] = []
  private func reproject() async throws {
    let lifetime = try gate.current()
    for file in files {
      _ = try await CloudArrivalWriteLifetime.$current.withValue(lifetime) { try await file.reproject(all: true) }
    }
  }
  private func received(origins: Set<String> = []) async {
    guard !stopped else { return }
    // Parts arriving before their owner's relationship document cannot place anything yet.
    // Avoid rereading entire waiting conversations on every partial pack.
    if let links, !origins.allSatisfy({ links.metadataExists(origin: $0) }) { return }
    receiveAgain = true
    if receiving {
      await withCheckedContinuation { receiveWaiters.append($0) }
      return
    }
    receiving = true
    defer {
      receiving = false
      let waiting = receiveWaiters; receiveWaiters = []
      for waiter in waiting { waiter.resume() }
    }
    repeat {
      receiveAgain = false
      do {
        let lifetime = try gate.current()
        try await reproject()
        if raw, let archive, let history { try await history.place(archive: archive) }
        try lifetime.check()
        await ports.filesArrived()
      } catch is CancellationError { return }
      catch { _ = CloudSyncDiagnostics.shared.report("Cloud native chat history", error); return }
    } while receiveAgain && !stopped
  }

  /// `paths`: what the watcher named; empty = anything. Saves of chats that wait for their time change nothing before it.
  private func changed(_ paths: [String]) {
    if let lookAt, !paths.isEmpty, ContinuousClock.now < lookAt, paths.allSatisfy(isHeld) { return }
    nudge()
  }
  /// A waiting chat, or the name its bytes have for the moment before they take its place
  /// (`BackendHootChatStore` calls it ".hoot-save-…", macOS adds ".sb-…").
  private func isHeld(_ path: String) -> Bool {
    if heldFiles.contains(path) || (path as NSString).lastPathComponent.hasPrefix(".hoot-save-") { return true }
    return path.range(of: ".sb-", options: .backwards).map { heldFiles.contains(String(path[..<$0.lowerBound])) } ?? false
  }
  private func lookLater(_ wait: Int64?, held: [String]) {
    later?.cancel(); later = nil
    heldFiles = Set(held)
    guard let wait else { lookAt = nil; return }
    lookAt = ContinuousClock.now + .milliseconds(wait)
    later = Task(priority: .utility) { [weak self] in
      do { try await Task.sleep(for: .milliseconds(wait + 50)) } catch { return }
      await self?.nudge()
    }
  }
  private func nudge() {
    guard !stopped else { return }
    again = true
    guard work == nil else { return }
    work = Task(priority: .utility) { [weak self] in await self?.reconcile() }
  }
  private func reconcile() async {
    defer { work = nil }
    while again, !stopped {
      again = false; owed = false
      let began = clock()
      var deferred = 0
      defer {
        if deferred > 0 { CloudSyncDiagnostics.shared.info("chats: \(deferred) busy file captures deferred until the next round") }
      }
      do {
        let lifetime = try gate.current()
        guard await ports.mayUpload() else { owed = true; return }
        fullPasses += 1
        // Read before each full walk: once it opens, this walk captures the pictures that waited (none was ever a removal).
        pictures.open = await ports.picturesMayUpload()
        projectMap.set(await ports.projects())
        if raw, let keys = homeKeys {
          let roots = try await keys.roots(ports.homes())
          selectedRoots = roots
          for (provider, adapter) in providers { try await adapter.setRoots(roots.filter { $0.provider == provider }) }
        }
        if let links { try await links.update(cut: ports.chatCut(), roots: raw ? selectedRoots : [], sources: appSources) }
        try await reproject()
        var wait: Int64?, held: [String] = []
        for file in files {
          var more = true
          while more {
            try lifetime.check(); try Task.checkCancellation()
            let result = try await file.reconcile(limit: 128, deferChangingFiles: true)
            more = result.remaining
            deferred += result.deferred
            if result.deferred > 0 { owed = true }
            if let next = result.lookInMilliseconds { wait = min(wait ?? next, next) }
            await Task.yield()
          }
          held += await file.heldPaths()
        }
        lookLater(wait, held: held)
        // The existing FIFO outbox gets owner relationships before the files they qualify.
        for pump in pumps { try await pump.handOverAvailable() }
        await sayPutAside()
        for adapter in raw ? Array(providers.values) : [] {
          try lifetime.check(); try Task.checkCancellation()
          do { _ = try await adapter.reconcile(cut: .init(snapshotId: UUID().uuidString.lowercased(),
            at: outbox.serviceTime() ?? CloudSyncBytes.now(), watermarks: [:]), outbox: BackendReleasedChatOutbox(base: outbox, gate: gate, lifetime: lifetime, mayUpload: ports.mayUpload)) }
          catch is CancellationError { throw CancellationError() }
          catch { _ = CloudSyncDiagnostics.shared.report("Cloud provider chat capture", error) }
        }
        fullPassAt = began
      } catch is CancellationError { owed = true; return }
      catch { owed = true; _ = CloudSyncDiagnostics.shared.report("Cloud app chat capture", error) }
    }
  }

  private func sayPutAside() async {
    var count = 0
    for file in files { count += await file.takePutAside() }
    if count > 0 { CloudSyncDiagnostics.shared.info("chats: \(count) earlier saves of chats that still waited here were left out; the newest of each goes up") }
  }
  public func stop() async {
    starts?.cancel(); starts = nil
    later?.cancel(); later = nil
    // The app quits in the middle of a turn: the chat as it is now is recorded, and goes up at the next start.
    if !stopped, (try? gate.current()) != nil, await ports.mayUpload() { for file in files { try? await file.recordHeld() } }
    stopped = true; gate.close()
    let pending = work; work = nil; pending?.cancel()
    for watcher in watchers { watcher.stop() }; watchers = []
    for pump in pumps { await pump.stop() }
    await pending?.value
    await takeOff()
  }
}

/// A stopped kind cannot place an in-flight file after the person's switch/sign-out.
/// The existing write lifetime is a local fence here; it does not activate Arrival.
final class BackendReleasedChatGate: @unchecked Sendable {
  private let lock = NSLock()
  private var lifetime: CloudArrivalWriteLifetime?
  func open() { lock.withLock { if lifetime == nil { lifetime = .init() } } }
  func close() { lock.withLock { lifetime?.invalidate(); lifetime = nil } }
  func current() throws -> CloudArrivalWriteLifetime {
    try lock.withLock { guard let lifetime else { throw CancellationError() }; try lifetime.check(); return lifetime }
  }
}

private final class BackendReleasedChatProjects: @unchecked Sendable {
  private let lock = NSLock()
  private var projects: [String: (String, String)] = [:]
  func set(_ values: [BackendCloudBrainProjectRoot]) {
    lock.withLock { projects = Dictionary(values.map { (BackendKnowledgeFormat.projectKey($0.path.resolvingSymlinksInPath().path), ($0.projectId, $0.rootId)) }, uniquingKeysWith: { a, _ in a }) }
  }
  func identity(_ relative: String) -> (projectId: String, rootId: String)? {
    guard let key = relative.split(separator: "/").first else { return nil }
    return lock.withLock { projects[String(key)].map { (projectId: $0.0, rootId: $0.1) } }
  }
}

/// fix9 C47/C56: the picture paths that wait for every recent Mac. A skipped capture is not a removal (the walk still sees
/// the file), so nothing is archived while it waits; the first walk after it opens captures them.
final class BackendReleasedChatPictures: @unchecked Sendable {
  private let lock = NSLock()
  private var value = false
  var open: Bool {
    get { lock.lock(); defer { lock.unlock() }; return value }
    set { lock.lock(); value = newValue; lock.unlock() }
  }
  static func isNew(source: String, relative: String) -> Bool {
    source == "project-logos" || source == "browser-screenshots" || (source == "hoot-chat" && relative.hasPrefix("screenshots/"))
  }
}

/// Registered while the owner runs. A stop closes the local fence and takes the kind off the sync core.
private struct BackendReleasedChatDomain: CloudDomainAdapter, CloudDomainWithoutSetup {
  let adapter: any CloudDomainAdapter
  let domain: String
  let gate: BackendReleasedChatGate
  let received: @Sendable (Set<String>) async -> Void
  /// Closed: what is here was not sent, and the page says so (15 Dec; before, it counted as complete).
  var mayUpload: @Sendable () async -> Bool = { true }
  var inventoryRows: [String] { adapter.inventoryRows }
  var declaredDomains: Set<String> { [domain] }
  func sourceInventory() async throws -> [CloudSourceInventory] {
    _ = try gate.current()
    let sources = try await adapter.sourceInventory()
    if await mayUpload() { return sources }
    return sources.map { $0.items == 0 ? $0 : .init(sourceId: $0.sourceId, inventoryRow: $0.inventoryRow, domain: $0.domain, items: $0.items,
      bytes: $0.bytes, complete: false, blockedReasons: $0.blockedReasons + ["Waiting until every Mac of yours has updated."], exclusions: $0.exclusions) }
  }
  func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot { _ = try gate.current(); return try await adapter.snapshot(cut: cut) }
  func snapshotPages(cut: CloudSnapshotCut) async -> AsyncThrowingStream<CloudDomainSnapshot, Error> {
    guard await mayUpload() else { return AsyncThrowingStream { $0.finish(throwing: CloudFailure.gateClosed) } }
    return await adapter.snapshotPages(cut: cut)
  }
  func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> {
    guard await mayUpload() else { return AsyncThrowingStream { $0.finish() } }
    return await adapter.changes(after: after)
  }
  func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
    _ = try gate.current(); return try await adapter.validateIncoming(operations, files: files)
  }
  func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
    let lifetime = try gate.current()
    let receipt = try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
      try await adapter.applyPrepared(prepared, origin: origin)
    }
    // No engine call from inside apply: SYNC must finish its receipt before another pull.
    Task { await received(Set(prepared.operations.map(\.originDevice))) }
    return receipt
  }
  func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification { try await adapter.verify(receipt) }
}

/// Capture uses the same outbox. The local fence is checked again for each streamed page.
private struct BackendReleasedChatOutbox: CloudOutboxPort {
  let base: any CloudOutboxPort
  let gate: BackendReleasedChatGate
  let lifetime: CloudArrivalWriteLifetime?
  let mayUpload: @Sendable () async -> Bool
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
    try lifetime?.check(); try Task.checkCancellation(); _ = try gate.current()
    guard await mayUpload() else { throw CloudFailure.unavailable }
    try lifetime?.check(); try Task.checkCancellation(); _ = try gate.current()
    return try await base.enqueue(operations, files: files)
  }
  func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? { try await base.queuedBytes(domain: domain, stopAfter: stopAfter) }
  func coverage(sourceId: String) async throws -> CloudCoverage { try await base.coverage(sourceId: sourceId) }
  func flush() async throws -> [CloudReceipt] { try await base.flush() }
  func restoreProgress() async throws -> CloudRestoreProgress { try await base.restoreProgress() }
  func contextReady(projectId: String) async throws -> CloudContextReady { try await base.contextReady(projectId: projectId) }
  func register(adapter: any CloudDomainAdapter) async throws { try await base.register(adapter: adapter) }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { try await base.bootstrap(snapshots) }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { try await base.bootstrap(sources: sources, cut: cut) }
  func pull() async throws -> [CloudImportReceipt] { try await base.pull() }
  func firstRead(owner: String, domains: Set<String>) async throws { try await base.firstRead(owner: owner, domains: domains) }
  func withdraw(domains: Set<String>) async { await base.withdraw(domains: domains) }
  func hold(domains: Set<String>) async { await base.hold(domains: domains) }
  func takeAgain(domains: Set<String>) async { await base.takeAgain(domains: domains) }
  func setPaused(_ paused: Bool) async throws { try await base.setPaused(paused) }
}

/// Real provider-native files in an inert per-source home. They are deliberately outside
/// the homes the launcher/capture owns: signing in must neither start a CLI nor take its lease.
/// The original encrypted archive remains the authority for Continue and for all raw bytes.
actor BackendCloudReleasedChatHistory {
  private let directory: URL
  private let gate: BackendReleasedChatGate
  private let links: BackendCloudReleasedChatLinks?
  private let persistence: BackendTaskPersistence
  private var placed: [String: String]?
  private var placing = false
  private var listing = false
  private var rows: [BackendCloudSessionsRead.Row] = []
  init(directory: URL, gate: BackendReleasedChatGate, links: BackendCloudReleasedChatLinks? = nil) throws {
    self.directory = directory; self.gate = gate; self.links = links
    persistence = try .init(directory: directory, ownership: .exclusive)
    // place() stages each file beside its target, so its own folder must exist before the first arrival.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }
  private func load() throws -> [String: String] {
    if let placed { return placed }
    let value = try persistence.readOwnedBytes("placed.json", maximumBytes: 64 * 1024 * 1024)
      .map { try JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    placed = value
    return value
  }

  func listed(_ rows: [BackendCloudSessionsRead.Row], send: @escaping BackendCloudChatsUploader.Send) async {
    self.rows = rows
    guard !listing else { return }
    listing = true
    defer { listing = false }
    // Older releases uploaded these raw streams before the full conversation adapter was enabled.
    // Read them directly. In particular, do not call /sessions/move (even its take/ask side).
    for row in rows where row.mine != true && row.kind != "hoot" && row.kind != "chat" {
      do {
        let lifetime = try gate.current()
        try Task.checkCancellation()
        let key = BackendCloudChats.hex(Data(row.ref.utf8))
        let folder = directory.appendingPathComponent("listed/" + key)
        let stream = "raw"
        let file = folder.appendingPathComponent("source.jsonl")
        let known = try load()[key + "/gen"].flatMap(Int.init)
        if known == nil { try? FileManager.default.removeItem(at: file) }
        let checkedSend: BackendCloudChatsUploader.Send = { method, path, body in
          try lifetime.check(); try Task.checkCancellation()
          return try await send(method, path, body)
        }
        var got = await BackendCloudSessionMoveWire.download(checkedSend, ref: row.ref, stream: stream, gen: known, into: file)
        // An overwritten snapshot is a new generation, not an append to the previous document.
        if got == nil, known != nil {
          try lifetime.check()
          try? FileManager.default.removeItem(at: file)
          got = await BackendCloudSessionMoveWire.download(checkedSend, ref: row.ref, stream: stream, gen: nil, into: file)
        }
        guard let got, got.length > 0 else { continue }
        try lifetime.check()
        var marks = try load()
        // 15 Dec (SYNC-WRITES.md, part 9): this runs every 30 s. With nothing new, the file made from it before is still
        // the right one: making it again wrote and read every history in full (1.26 GB on the MacBook) each time.
        let copied = (got.gen.map(String.init) ?? "-") + ":" + String(got.length)
        if marks[key + "/copied"] == copied { continue }
        if let gen = got.gen { marks[key + "/gen"] = String(gen) }
        if stream == "raw", let provider = row.ai, let conversation = row.conversationId,
          let cwd = row.cwd, cwd.hasPrefix("/") {
          let request = BackendCloudSessionMove.PlaceRequest(downloaded: file, tools: [:], provider: provider,
            conversationId: conversation, oldCwd: cwd, newCwd: cwd,
            home: folder.appendingPathComponent("provider-home").path, startedAt: Int64(row.startedAt ?? 0))
          if let target = BackendCloudSessionMovePlace.target(request) {
            let temporary = folder.appendingPathComponent("projected")
            try? FileManager.default.removeItem(at: temporary)
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let provider = CloudConversationProvider(rawValue: provider) else { throw CloudFailure.unsupportedFormat }
            let handle = try FileHandle(forWritingTo: temporary)
            do {
              try BackendCloudConversationProjectionWriter.rewrite(source: file, into: handle, provider: provider,
                conversationID: conversation, oldPath: cwd, newPath: cwd)
              try handle.synchronize(); try handle.close()
            } catch { try? handle.close(); throw error }
            try lifetime.withMutation { try install(temporary, target: target, key: key + "/native", marks: &marks) }
            try? FileManager.default.removeItem(at: temporary)
          }
        }
        marks[key + "/copied"] = copied
        try lifetime.withMutation { try save(marks) }
      } catch is CancellationError { return }
      catch { _ = CloudSyncDiagnostics.shared.report("Cloud listed chat history", error) }
    }
  }

  /// No raw-age filter. Support files, helper conversations, inactive homes and empty files
  /// are all placed from the archive's existing manifests, without a readable-chat reconstruction.
  func place(archive: BackendCloudConversationArchive) async throws {
    guard !placing else { return }
    placing = true
    defer { placing = false }
    let lifetime = try gate.current()
    var after: String?
    while true {
      let page = try await archive.manifests(after: after, limit: 200)
      if page.isEmpty { return }
      for manifest in page {
        try lifetime.check(); try Task.checkCancellation()
        after = manifest.opId
        // One conversation that cannot be read or placed is kept aside (unmarked, so the next pass tries it again);
        // every later conversation still arrives. Cancellation and a closed lifetime still stop the whole pass.
        do { try await placeOne(manifest, archive: archive, lifetime: lifetime) }
        catch let error as CancellationError { throw error }
        catch {
          let raw = manifest.payload.raw
          let name = (raw["provider"].string ?? "chat") + " " + (raw["relativePath"].string.map { ($0 as NSString).lastPathComponent } ?? manifest.entityId)
          _ = CloudSyncDiagnostics.shared.report("Cloud native chat history, kept aside: " + name, error)
        }
      }
    }
  }
  private func placeOne(_ manifest: CloudOperation, archive: BackendCloudConversationArchive,
    lifetime: CloudArrivalWriteLifetime) async throws {
    var marks = try load()
    if marks[manifest.entityId + "/revision"] == manifest.opId { return }
    guard let links, try await links.incomingAllowed(key: manifest.entityId, origin: manifest.originDevice) else { return }
    let raw = manifest.payload.raw
    guard let provider = raw["provider"].string, let relative = raw["relativePath"].string,
      let prefix = raw["relativePrefix"].string, CloudConversationEnumerator.safeRelative(relative),
      prefix.isEmpty || CloudConversationEnumerator.safeRelative(prefix) else { throw CloudFailure.invalidRequest }
    let source = BackendCloudChats.hex(Data((manifest.originDevice + "/" + manifest.source.sourceId).utf8))
    let home = directory.appendingPathComponent("providers/" + provider + "/" + source + "/provider-home")
    let target = home.appendingPathComponent(prefix).appendingPathComponent(relative)
    let temporary = directory.appendingPathComponent("part-" + manifest.opId)
    try? FileManager.default.removeItem(at: temporary)
    guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
      throw CloudFailure.unavailable
    }
    defer { try? FileManager.default.removeItem(at: temporary) }
    let handle = try FileHandle(forWritingTo: temporary)
    do {
      var index = 0, bytes: Int64 = 0
      while let part = try await archive.chunkAt(manifestID: manifest.opId, index: index) {
        try lifetime.check(); try Task.checkCancellation()
        try handle.write(contentsOf: part); bytes += Int64(part.count); index += 1
      }
      guard String(bytes) == raw["bytes"].string else { throw CloudFailure.checksumMismatch }
      try handle.synchronize(); try handle.close()
    } catch { try? handle.close(); throw error }
    try lifetime.withMutation {
      marks = try load()
      try install(temporary, target: target, key: manifest.entityId + "/native", marks: &marks)
      marks[manifest.entityId + "/revision"] = manifest.opId
      try save(marks)
    }
  }
  private func save(_ marks: [String: String]) throws {
    try persistence.writeBytes("placed.json", data: JSONEncoder().encode(marks))
    placed = marks
  }
  private func install(_ source: URL, target: URL, key: String, marks: inout [String: String]) throws {
    let hash = try BackendNodelessPackagingFiles.digest(source, within: directory)
    let old = try? BackendNodelessPackagingFiles.digest(target, within: directory)
    if old == hash { marks[key] = hash; return }
    // The inert native file may have been explicitly adopted/edited meanwhile. Preserve it.
    let destination: URL
    if FileManager.default.fileExists(atPath: target.path), old != marks[key] {
      destination = directory.appendingPathComponent("conflicts/" + hash + "/" + target.lastPathComponent)
    } else { destination = target }
    let relative = String(destination.path.dropFirst(directory.path.count + 1))
    let temporary = directory.appendingPathComponent(relative + ".incoming")
    try? FileManager.default.removeItem(at: temporary)
    let handle = try NativeTranscriptPaths.createCloudProjectionFile(relative: relative + ".incoming", in: directory)
    do {
      let input = try FileHandle(forReadingFrom: source)
      defer { try? input.close() }
      while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty { try handle.write(contentsOf: bytes) }
      try handle.synchronize(); try handle.close()
      guard rename(temporary.path, destination.path) == 0 else { throw CloudFailure.unavailable }
      guard try BackendNodelessPackagingFiles.digest(destination, within: directory) == hash else { throw CloudFailure.checksumMismatch }
      try BackendCloudBrainMemoryHash.synchronizeDirectory(destination.deletingLastPathComponent())
      if destination == target { marks[key] = hash }
    } catch { try? handle.close(); try? FileManager.default.removeItem(at: temporary); throw error }
  }
}
