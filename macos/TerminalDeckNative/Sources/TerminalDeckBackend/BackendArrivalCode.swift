import Foundation
import TerminalDeckNativeCore

public enum BackendArrivalCodeFailure: Error, Equatable, Sendable {
  case detached, invalidSnapshot, unavailable
  case excluded(ArrivalLocalDisposition)
}

/// Inert account-owned code lane. L2g supplies authenticated events, journals and existing owners.
/// There is no filesystem watcher, account lookup, Git command or transport created by this type.
public actor BackendArrivalCode {
  public struct Account: Equatable, Sendable {
    public let subject: String
    public let deviceId: String
    public let deviceName: String
    public init(subject: String, deviceId: String, deviceName: String) {
      self.subject = subject
      self.deviceId = deviceId
      self.deviceName = deviceName
    }
  }

  public struct Key: Hashable, Sendable {
    public let projectId: String
    public let rootId: String
    public let repoId: String
    public init(projectId: String, rootId: String, repoId: String) {
      self.projectId = projectId
      self.rootId = rootId
      self.repoId = repoId
    }
  }

  public struct Source: Sendable {
    public let key: Key
    public let discovery: ArrivalRepositoryDiscovery
    public let scope: BackendArrivalB10Scope?
    public init(key: Key, discovery: ArrivalRepositoryDiscovery, scope: BackendArrivalB10Scope? = nil) {
      self.key = key
      self.discovery = discovery
      self.scope = scope
    }
  }

  /// Only current, authenticated L2c code entries belong here, never retained Bin generations.
  /// The receiver owner verifies the index/descriptor signatures, membership and disposition first.
  public struct Ready: Sendable {
    public let account: String
    public let generation: ArrivalCounter
    public let targetRoot: String
    /// Authenticated arriving entry author and its catalog display name, not the receiving computer.
    public let originDeviceId: String
    public let originDeviceName: String
    public let capture: ArrivalGitCaptureResult
    public let scope: BackendArrivalB10Scope?
    public var key: Key {
      .init(projectId: capture.facts.projectId, rootId: capture.facts.rootId, repoId: capture.facts.repoId)
    }
    public init(account: String, generation: ArrivalCounter, targetRoot: String,
      originDeviceId: String, originDeviceName: String, capture: ArrivalGitCaptureResult,
      scope: BackendArrivalB10Scope? = nil) {
      self.account = account
      self.originDeviceId = originDeviceId
      self.originDeviceName = originDeviceName
      self.generation = generation
      self.targetRoot = targetRoot
      self.capture = capture
      self.scope = scope
    }
  }

  /// Returned only after L2b's durable bundle receipts and signed CAS index publication.
  public struct Published: Equatable, Sendable {
    public let generation: ArrivalCounter
    public let targetRoot: String
    public init(generation: ArrivalCounter, targetRoot: String) {
      self.generation = generation
      self.targetRoot = targetRoot
    }
  }

  public enum Phase: String, Sendable { case queued, capturing, publishing, restoring, available, restored, waiting }
  public enum Direction: String, Sendable { case upload, download }
  public enum Wait: String, Sendable {
    case unlock, source, authentication, objects, disk, busy, submodule, transfer
    case notOnThisDevice = "not_on_this_device"
    case syncOff = "sync_off"
    case onlyOnThisDevice = "only_here"
  }
  public struct Status: Equatable, Sendable {
    public let key: Key
    public var phase: Phase
    public var direction: Direction
    /// These are owner-verified catalog facts, never a claim that the whole device is Here.
    public var publication: Published?
    public var snapshotId: String?
    public var reason: Wait?
    public var providerId: String?
  }

  public enum Event: Sendable {
    case changed(Source)
    case ready(Ready)
    /// The lifecycle owner replays its durable source/receiver queues on reconnect/unlock/resume.
    case signedOut
  }

  protocol Grant: Sendable {
    func withCurrentGrant<T>(_ scope: BackendArrivalB10Scope, _ operation: () throws -> T) throws -> T
  }
  private struct ServingGrant: Grant {
    func withCurrentGrant<T>(_ scope: BackendArrivalB10Scope, _ operation: () throws -> T) throws -> T {
      try scope.withCurrentGrant(operation)
    }
  }

  /// The real writer consumes this inside its existing reservation and synchronous commit.
  /// Checking it before an await cannot authorize a later write.
  public struct OperationAuthority: Sendable {
    public let scope: BackendArrivalB10Scope?
    private let lifetime: CloudArrivalWriteLifetime
    private let grant: any Grant
    fileprivate init(scope: BackendArrivalB10Scope?, lifetime: CloudArrivalWriteLifetime, grant: any Grant) {
      self.scope = scope
      self.lifetime = lifetime
      self.grant = grant
    }
    public func withMutation<T>(_ operation: () throws -> T) throws -> T {
      try lifetime.withMutation {
        if let scope { return try grant.withCurrentGrant(scope, operation) }
        return try operation()
      }
    }
    public func check() throws { try withMutation {} }
  }

  @TaskLocal public static var operationAuthority: OperationAuthority?

  /// Scoped adapters are explicit: legacy callbacks cannot accidentally perform account-wide work.
  /// Each callback must select at the real owner before reading and consume authority at final commit.
  public struct ScopedPorts: Sendable {
    public let parents: @Sendable (Account, Source, OperationAuthority) async throws -> [String]
    public let capture: @Sendable (Account, Source, String, [String], OperationAuthority) async throws -> ArrivalGitCaptureResult
    public let publish: @Sendable (Account, ArrivalGitCaptureResult, OperationAuthority) async throws -> Published
    public let restore: @Sendable (Account, Ready, OperationAuthority) async throws -> ArrivalGitRestoreResult
    public let disposition: @Sendable (Account, Key, OperationAuthority) async throws -> ArrivalLocalDisposition
    public init(parents: @escaping @Sendable (Account, Source, OperationAuthority) async throws -> [String],
      capture: @escaping @Sendable (Account, Source, String, [String], OperationAuthority) async throws -> ArrivalGitCaptureResult,
      publish: @escaping @Sendable (Account, ArrivalGitCaptureResult, OperationAuthority) async throws -> Published,
      restore: @escaping @Sendable (Account, Ready, OperationAuthority) async throws -> ArrivalGitRestoreResult,
      disposition: @escaping @Sendable (Account, Key, OperationAuthority) async throws -> ArrivalLocalDisposition) {
      self.parents = parents
      self.capture = capture
      self.publish = publish
      self.restore = restore
      self.disposition = disposition
    }
  }

  /// Outside operations must honor task cancellation and the supplied account before committing a side effect.
  /// L2b/L3c retain their durable journals; L2g replays those owners on a new attachment.
  public struct Ports: Sendable {
    public let unlock: @Sendable (Account) async throws -> Void
    public let capture: @Sendable (Account, Source, String, [String]) async throws -> ArrivalGitCaptureResult
    /// Read the existing catalog/journal head after reattachment, retaining ancestry across restarts.
    public let parents: @Sendable (Account, Source) async throws -> [String]
    /// Publish facts AND files as one sealed code manifest. Union with the current catalog;
    /// use CloudArrivalSender.publishIndex, preserving explicit deleteIntent, members and leaves.
    /// A shorter scan never creates removal authority. CAS retry belongs to that existing owner.
    public let publish: @Sendable (Account, ArrivalGitCaptureResult) async throws -> Published
    public let restore: @Sendable (Account, Ready) async throws -> ArrivalGitRestoreResult
    /// Existing local marks/kind choice gate, checked again before publication or placement.
    public let disposition: @Sendable (Account, Key) async throws -> ArrivalLocalDisposition
    /// Feed the existing progress owner; it computes/report counts and roots, not this queue.
    public let progress: @Sendable (Account, Status) async -> Void
    public let scoped: ScopedPorts?
    public let scopedRetry: (@Sendable (BackendArrivalB10Scope) async throws -> Void)?
    public let sleep: @Sendable (Int) async throws -> Void
    public init(unlock: @escaping @Sendable (Account) async throws -> Void,
      capture: @escaping @Sendable (Account, Source, String, [String]) async throws -> ArrivalGitCaptureResult,
      parents: @escaping @Sendable (Account, Source) async throws -> [String],
      publish: @escaping @Sendable (Account, ArrivalGitCaptureResult) async throws -> Published,
      restore: @escaping @Sendable (Account, Ready) async throws -> ArrivalGitRestoreResult,
      disposition: @escaping @Sendable (Account, Key) async throws -> ArrivalLocalDisposition,
      progress: @escaping @Sendable (Account, Status) async -> Void,
      sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) },
      scoped: ScopedPorts? = nil,
      scopedRetry: (@Sendable (BackendArrivalB10Scope) async throws -> Void)? = nil) {
      self.unlock = unlock
      self.capture = capture
      self.parents = parents
      self.publish = publish
      self.restore = restore
      self.disposition = disposition
      self.progress = progress
      self.sleep = sleep
      self.scoped = scoped
      self.scopedRetry = scopedRetry
    }

    public func routingRetries(through engine: BackendArrivalComposition.Engine) -> Self {
      .init(unlock: unlock, capture: capture, parents: parents, publish: publish, restore: restore,
        disposition: disposition, progress: progress, sleep: sleep, scoped: scoped,
        scopedRetry: { scope in try await engine.sourceChanged("code", scope: scope) })
    }

    /// Concrete L3b/L3c bindings. Factories select account-owned scratch, keys, journals and path ports.
    /// Capture's seal uses L2b; restore's read uses L2c and offer uses the existing session/folder owner.
    public static func native(
      unlock: @escaping @Sendable (Account) async throws -> Void,
      capturePorts: @escaping @Sendable (Account, Source) async throws -> ArrivalGitCapturePorts,
      package: @escaping @Sendable (Account, Source, String) async throws -> URL,
      parents: @escaping @Sendable (Account, Source) async throws -> [String],
      publish: @escaping @Sendable (Account, ArrivalGitCaptureResult) async throws -> Published,
      restorePorts: @escaping @Sendable (Account, Ready) async throws -> ArrivalGitRestorePorts,
      journal: @escaping @Sendable (Account, Ready) async throws -> CloudArrivalGitRestoreJournal,
      disposition: @escaping @Sendable (Account, Key) async throws -> ArrivalLocalDisposition,
      progress: @escaping @Sendable (Account, Status) async -> Void,
      retained: RetainedRouting? = nil) -> Self {
      .init(unlock: unlock, capture: { account, source, snapshot, parents in
        try Task.checkCancellation()
        let ports = try await capturePorts(account, source)
        try Task.checkCancellation()
        let output = try await package(account, source, snapshot)
        try Task.checkCancellation()
        let captured = try await CloudArrivalGitCapture.capture(source.discovery, projectId: source.key.projectId,
          rootId: source.key.rootId, snapshotId: snapshot, parents: parents, package: output, ports: ports)
        if let retained { try await retained.retain(captured) }
        return captured
      }, parents: parents, publish: publish, restore: { account, ready in
        try Task.checkCancellation()
        let originalPorts = try await restorePorts(account, ready)
        let ports: ArrivalGitRestorePorts
        if let retained { ports = try await retained.restorePorts(originalPorts, account: account, ready: ready) }
        else { ports = originalPorts }
        try Task.checkCancellation()
        let state = try await journal(account, ready)
        try Task.checkCancellation()
        // L3c always stages and uses a sibling for an occupied tree, including an active session.
        return try await CloudArrivalGitRestore.restore(ready.capture, account: account.subject,
          deviceId: ready.originDeviceId, deviceName: ready.originDeviceName, journal: state, ports: ports)
      }, disposition: disposition, progress: progress)
    }
  }

  /// Material comes from the real range/capture owner; this router never reconstructs an original
  /// from current bytes, a path, a clock or the repository capture UUID.
  public struct OriginalMember: Sendable {
    public let relativePath: String
    public let fingerprint: String
    public let entry: ArrivalEntry
    public let material: ArrivalPinnedRangeStage.Original
    public init(relativePath: String, fingerprint: String, entry: ArrivalEntry,
      material: ArrivalPinnedRangeStage.Original) {
      self.relativePath = relativePath
      self.fingerprint = fingerprint
      self.entry = entry
      self.material = material
    }
  }

  public struct VerifiedChild: Sendable {
    public let entry: ArrivalEntry
    public let index: ArrivalVerifiedIndex
    public init(entry: ArrivalEntry, index: ArrivalVerifiedIndex) {
      self.entry = entry
      self.index = index
    }
  }

  /// Borrowed from the same retained CodeBackupActions graph. No second keeper, sender or catalog.
  public struct RetainedRouting: Sendable {
    private let ledger: BackendCodeBackupLedger
    private let keeper: any BackendArrivalCodeKeeping
    private let authority: BackendArrivalW2Code.Authority
    private let ranges: BackendArrivalOriginalContent
    private let originals: @Sendable (ArrivalGitCaptureResult) async throws -> [OriginalMember]
    private let children: @Sendable (Ready) async throws -> [VerifiedChild]

    public init(ledger: BackendCodeBackupLedger, actions: BackendCodeBackupActions,
      authority: BackendArrivalW2Code.Authority, ranges: BackendArrivalOriginalContent,
      originals: @escaping @Sendable (ArrivalGitCaptureResult) async throws -> [OriginalMember],
      children: @escaping @Sendable (Ready) async throws -> [VerifiedChild]) async throws {
      try authority.check()
      // The supplied pieces contain no retained CodeBackupActions keeper factory.
      throw BackendArrivalCodeFailure.unavailable
    }

    public func retain(_ capture: ArrivalGitCaptureResult) async throws {
      try check()
      let members = try await originals(capture)
      try check()
      let files = capture.files.filter { $0.role == .workingFile }
      let facts = capture.facts.worktrees.flatMap(\.files)
      guard Set(files.map(\.entryId)).count == files.count,
        Set(members.map { $0.entry.recordId }).count == members.count,
        Set(members.map { $0.entry.recordId }) == Set(files.map(\.entryId)),
        Set(facts.map(\.recordId)) == Set(files.map(\.entryId)) else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      // Validate the entire cut before admitting any member into the retained keeper.
      for member in members {
        guard let file = files.first(where: { $0.entryId == member.entry.recordId }),
          let fact = facts.first(where: { $0.recordId == member.entry.recordId }) else {
          throw BackendArrivalCodeFailure.invalidSnapshot
        }
        let original = try authority.withMutation {
          try Self.withCallerGrant {
            try ledger.arrivalOriginal(repositoryId: capture.facts.repoId,
              relativePath: member.relativePath, fingerprint: member.fingerprint)
          }
        }
        try Self.validate(member.entry, original: original, file: file, fact: fact,
          project: capture.facts.projectId, root: capture.facts.rootId)
      }
      for member in members {
        try check()
        try await keeper.retainOriginal(member.entry, material: member.material)
        try check()
      }
    }

    /// Shared with tests: a byte fingerprint is not permission to replace original metadata.
    static func validate(_ entry: ArrivalEntry, original: BackendArrivalProjects.Version,
      file: ArrivalGitCaptureFile, fact: CloudArrivalRepositoryFacts.WorkingFile,
      project: String, root: String) throws {
      guard entry.removed == nil, entry.kind == "code", entry.storageClass == .secrets,
        entry.projectId == project, entry.rootId == root, entry.path == fact.path,
        entry.recordId == fact.recordId, entry.recordId == file.entryId,
        entry.versionId == original.id, entry.versionId == file.versionId,
        entry.parents == original.parents, entry.originDeviceId == original.deviceId,
        entry.modifiedAt == original.modifiedAt, entry.rawSha256 == fact.sha256,
        entry.rawSha256 == file.sha256, entry.rawBytes.value == fact.bytes,
        entry.rawBytes == file.bytes, entry.slices == file.slices,
        original.published == nil || original.published == entry else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
    }

    public func restorePorts(_ base: ArrivalGitRestorePorts, account: Account, ready: Ready) async throws -> ArrivalGitRestorePorts {
      try check()
      guard ready.account == account.subject else { throw BackendArrivalCodeFailure.invalidSnapshot }
      let proofs = try await children(ready)
      try check()
      let required = ready.capture.facts.submodules
      guard proofs.count == required.count else { throw BackendArrivalCodeFailure.unavailable }
      for child in required {
        let matches = proofs.filter { $0.entry.path == child.path && $0.entry.payload.raw["repoId"].string == child.repoId }
        guard matches.count == 1, let proof = matches.first,
          proof.index.isForAccount(account.subject), proof.index.generation == ready.generation,
          proof.entry.removed == nil, proof.index.entries.contains(proof.entry),
          proof.entry.kind == "code", proof.entry.payloadType == BackendArrivalW2Code.payloadType,
          proof.entry.storageClass == .secrets else { throw BackendArrivalCodeFailure.invalidSnapshot }
      }
      return .init(git: base.git, read: base.read, project: base.project, cloneObjects: base.cloneObjects,
        submodule: { child, destination in
          try check()
          guard let proof = proofs.first(where: { $0.entry.path == child.path && $0.entry.payload.raw["repoId"].string == child.repoId }) else {
            throw BackendArrivalCodeFailure.unavailable
          }
          let result = try await BackendArrivalVerifiedChildRepository.restore(proof.entry, index: proof.index,
            destination: destination, authority: authority, ranges: ranges)
          try check()
          guard result.snapshotId == proof.entry.versionId, result.excludedSubmodules.isEmpty else {
            throw BackendArrivalCodeFailure.invalidSnapshot
          }
        }, normalizedTime: base.normalizedTime, localVersion: base.localVersion,
        retainConflict: base.retainConflict, offer: base.offer, checkpoint: base.checkpoint)
    }

    private func check() throws {
      try Task.checkCancellation()
      try authority.check()
      try Self.withCallerGrant {}
    }
    private static func withCallerGrant<T>(_ operation: () throws -> T) throws -> T {
      if let operationAuthority = BackendArrivalCode.operationAuthority {
        return try operationAuthority.withMutation(operation)
      }
      if let scope = BackendArrivalSourceBatch.retryScope { return try scope.withCurrentGrant(operation) }
      return try operation()
    }
  }

  private struct CallerKey: Hashable {
    let subject: String
    let revision: String
    let request: UUID
    let caller: String
    let owner: String
    let origin: URL?
    let capabilities: Set<String>
    let projects: Set<String>?
    let folders: [String]?
    let providers: Set<String>?
    init(_ scope: BackendArrivalB10Scope) {
      subject = scope.subject
      revision = scope.revision
      request = scope.rpc.requestID
      caller = scope.rpc.caller.rawValue
      owner = scope.rpc.ownerID
      origin = scope.rpc.origin
      capabilities = scope.rpc.capabilities
      projects = scope.projects
      folders = scope.folders
      providers = scope.providers
    }
  }
  private struct QueueKey: Hashable {
    let repository: Key
    let caller: CallerKey?
    init(_ key: Key, scope: BackendArrivalB10Scope?) {
      repository = key
      caller = scope.map(CallerKey.init)
    }
  }

  private let ports: Ports
  private let grant: any Grant
  private var account: Account?
  private var epoch = UUID()
  private var lifetime = CloudArrivalWriteLifetime()
  private var observer: Task<Void, Never>?
  private var window: Task<Void, Never>?
  private var worker: Task<Void, Never>?
  private var dirty: [QueueKey: Source] = [:]
  private var captures: [QueueKey: Source] = [:]
  private var restores: [QueueKey: Ready] = [:]
  private var sources: [QueueKey: Source] = [:]
  private var received: [QueueKey: Ready] = [:]
  private var states: [Key: Status] = [:]
  private var captureParents: [Key: String] = [:]
  private var restored: [Key: String] = [:]

  public init(ports: Ports) {
    self.ports = ports
    self.grant = ServingGrant()
  }
  // Tests inject the serving authority port; public construction always uses the actual G35 owner.
  init(ports: Ports, grant: any Grant) {
    self.ports = ports
    self.grant = grant
  }
  deinit {
    observer?.cancel()
    window?.cancel()
    worker?.cancel()
  }

  /// Nothing starts until the account composition explicitly attaches. Events are an existing owner's stream.
  public func attach(account: Account, events: AsyncStream<Event>) throws {
    guard !account.subject.isEmpty, UUID(uuidString: account.deviceId) != nil else {
      throw BackendArrivalCodeFailure.invalidSnapshot
    }
    signOut()
    self.account = account
    let token = epoch
    observer = Task { [weak self] in
      for await event in events {
        guard !Task.isCancelled else { return }
        await self?.event(event, token: token)
      }
    }
  }

  public func signOut() {
    epoch = UUID()
    lifetime.invalidate()
    lifetime = CloudArrivalWriteLifetime()
    observer?.cancel()
    window?.cancel()
    worker?.cancel()
    observer = nil
    window = nil
    worker = nil
    account = nil
    dirty.removeAll()
    captures.removeAll()
    restores.removeAll()
    sources.removeAll()
    received.removeAll()
    states.removeAll()
    captureParents.removeAll()
    restored.removeAll()
  }

  /// Account owners use the drained stop when detaching the graph. Reattachment may proceed while
  /// the old callbacks unwind; epoch/lifetime fencing keeps that old work from touching the new graph.
  public func stop() async {
    let tasks = [observer, window, worker].compactMap { $0 }
    signOut()
    for task in tasks { await task.value }
  }

  /// A fixed ten-second event window: idle means no task, timer, scan or network request.
  public func captureChanged(_ source: Source) throws {
    let scope = try resolvedScope(source.scope)
    let source = Source(key: source.key, discovery: source.discovery, scope: scope)
    try validate(scope, key: source.key)
    guard account != nil else { throw BackendArrivalCodeFailure.detached }
    guard !source.key.projectId.isEmpty, !source.key.rootId.isEmpty, !source.key.repoId.isEmpty,
      source.discovery.commonGitDirectory.isFileURL else { throw BackendArrivalCodeFailure.invalidSnapshot }
    let request = QueueKey(source.key, scope: scope)
    sources[request] = source
    dirty[request] = source
    if states[source.key] == nil { states[source.key] = status(source.key, phase: .queued, direction: .upload) }
    guard window == nil else { return }
    let token = epoch
    let sleep = ports.sleep
    window = Task { [weak self] in
      do {
        try await sleep(10_000)
        try Task.checkCancellation()
        await self?.flush(token)
      } catch { await self?.windowFailed(token) }
    }
  }

  /// Queues only verified current live content; neither this method nor its tools can select Bin history.
  public func restoreReady(_ ready: Ready) throws {
    let scope = try resolvedScope(ready.scope)
    let ready = Ready(account: ready.account, generation: ready.generation, targetRoot: ready.targetRoot,
      originDeviceId: ready.originDeviceId, originDeviceName: ready.originDeviceName, capture: ready.capture, scope: scope)
    try validate(scope, key: ready.key)
    let request = QueueKey(ready.key, scope: scope)
    guard let account else { throw BackendArrivalCodeFailure.detached }
    guard ready.account == account.subject, ready.capture.facts.sourceStable, ready.generation.value > 0,
      UUID(uuidString: ready.originDeviceId) != nil, !ready.originDeviceName.isEmpty,
      Self.hash(ready.targetRoot) else { throw BackendArrivalCodeFailure.invalidSnapshot }
    if let prior = received[request] {
      if ready.generation.value < prior.generation.value { return }
      if ready.capture.facts.snapshotId == prior.capture.facts.snapshotId {
        guard ready.capture == prior.capture, ready.originDeviceId == prior.originDeviceId else {
          throw BackendArrivalCodeFailure.invalidSnapshot
        }
      }
      if ready.generation == prior.generation {
        guard ready.targetRoot == prior.targetRoot, ready.capture == prior.capture,
          ready.originDeviceId == prior.originDeviceId else {
          throw BackendArrivalCodeFailure.invalidSnapshot
        }
      }
    }
    received[request] = ready
    if states[ready.key] == nil { states[ready.key] = status(ready.key, phase: .queued, direction: .download) }
    if restored[ready.key] == ready.capture.facts.snapshotId,
      states[ready.key]?.publication == Published(generation: ready.generation, targetRoot: ready.targetRoot) { return }
    restores[request] = ready
    startWorker()
  }

  /// Lifecycle replay preserves every original request; it never converts a scoped failure to account work.
  public func retry(_ key: Key, restoreOnly: Bool = false) throws {
    guard account != nil else { throw BackendArrivalCodeFailure.detached }
    let scope = BackendArrivalSourceBatch.retryScope
    if let scope { try validate(scope, key: key) }
    guard states[key]?.phase == .waiting else { return }
    let selected = scope.map { QueueKey(key, scope: $0) }
    for (request, ready) in received where request.repository == key && (selected == nil || selected == request) {
      try validate(ready.scope, key: key)
      if restored[key] != ready.capture.facts.snapshotId { restores[request] = ready }
    }
    if !restoreOnly {
      for (request, source) in sources where request.repository == key && (selected == nil || selected == request) {
        try validate(source.scope, key: key)
        captures[request] = source
      }
    }
    startWorker()
  }

  /// The existing action owner supplies the already approved original serving snapshot.
  /// Capture goes back through the common source queue, which retains this exact RPC/grant.
  public func retry(_ key: Key, scope: BackendArrivalB10Scope, restoreOnly: Bool = false) async throws {
    try validate(scope, key: key)
    let token = epoch
    guard sources.keys.contains(where: { $0.repository == key }) || received.keys.contains(where: { $0.repository == key }) else {
      throw BackendArrivalCodeFailure.unavailable
    }
    if restoreOnly {
      guard let ready = received.values.filter({ $0.key == key }).max(by: { $0.generation.value < $1.generation.value }) else {
        throw BackendArrivalCodeFailure.unavailable
      }
      try restoreReady(.init(account: ready.account, generation: ready.generation, targetRoot: ready.targetRoot,
        originDeviceId: ready.originDeviceId, originDeviceName: ready.originDeviceName, capture: ready.capture, scope: scope))
    } else {
      guard let route = ports.scopedRetry else { throw BackendArrivalCodeFailure.unavailable }
      try await route(scope)
      try current(token)
      try validate(scope, key: key)
    }
  }

  public func status(scope: BackendArrivalB10Scope) throws -> [Status] {
    try validate(scope, key: nil)
    let caller = CallerKey(scope)
    let keys = Set(sources.keys.filter { $0.caller == caller }.map(\.repository))
      .union(received.keys.filter { $0.caller == caller }.map(\.repository))
    return keys.compactMap { states[$0] }.sorted { Self.order($0.key, $1.key) }
  }

  /// L2g must filter these through the existing caller scope before returning names/progress to a tool.
  public func status() -> [Status] {
    states.values.sorted { Self.order($0.key, $1.key) }
  }

  private func event(_ event: Event, token: UUID) async {
    guard epoch == token else { return }
    do {
      switch event {
      case .changed(let source): try captureChanged(source)
      case .ready(let ready): try restoreReady(ready)
      case .signedOut: signOut()
      }
    } catch {
      // Outside diagnostics may contain credential URLs. Expose only a bounded reason.
      let key: Key
      switch event {
      case .changed(let source): key = source.key
      case .ready(let ready): key = ready.key
      case .signedOut: return
      }
      if states[key] != nil {
        let direction: Direction
        switch event {
        case .changed: direction = .upload
        case .ready: direction = .download
        case .signedOut: return
        }
        await update(key, phase: .waiting, reason: .source, direction: direction, token: token)
      }
    }
  }

  private func flush(_ token: UUID) {
    guard epoch == token else { return }
    window = nil
    captures.merge(dirty) { _, latest in latest }
    dirty.removeAll()
    startWorker()
  }

  private func windowFailed(_ token: UUID) async {
    guard epoch == token else { return }
    window = nil
    let keys = Array(dirty.keys)
    dirty.removeAll()
    for key in keys { await update(key.repository, phase: .waiting, reason: .source, direction: .upload, token: token) }
  }

  private func startWorker() {
    guard worker == nil, account != nil, !captures.isEmpty || !restores.isEmpty else { return }
    let token = epoch
    worker = Task { [weak self] in
      await BackendArrivalSourceBatch.$retryScope.withValue(nil) { await self?.drain(token) }
    }
  }

  private func drain(_ token: UUID) async {
    while epoch == token, let account, !Task.isCancelled {
      // A verified incoming repository is usable before another outgoing capture.
      if let key = restores.keys.sorted(by: Self.queueOrder).first, let ready = restores.removeValue(forKey: key) {
        let authority = OperationAuthority(scope: ready.scope, lifetime: lifetime, grant: grant)
        await BackendArrivalSourceBatch.$retryScope.withValue(ready.scope) {
          await Self.$operationAuthority.withValue(authority) { await receive(ready, account: account, token: token) }
        }
      } else if let key = captures.keys.sorted(by: Self.queueOrder).first, let source = captures.removeValue(forKey: key) {
        let authority = OperationAuthority(scope: source.scope, lifetime: lifetime, grant: grant)
        await BackendArrivalSourceBatch.$retryScope.withValue(source.scope) {
          await Self.$operationAuthority.withValue(authority) { await send(source, account: account, token: token) }
        }
      } else { break }
    }
    if epoch == token { worker = nil }
  }

  private func send(_ source: Source, account: Account, token: UUID) async {
    let key = source.key
    var blocked: Wait = .unlock
    do {
      try current(token)
      try validate(BackendArrivalSourceBatch.retryScope, key: key)
      try await ports.unlock(account)
      try current(token)
      try await requireLocal(account, key, token: token)
      try current(token)
      await update(key, phase: .capturing, direction: .upload, token: token)
      try current(token)
      blocked = .source
      let parents: [String]
      if let prior = captureParents[key] { parents = [prior] }
      else if let authority = Self.operationAuthority, authority.scope != nil {
        guard let scoped = ports.scoped else { throw BackendArrivalCodeFailure.unavailable }
        parents = try await scoped.parents(account, source, authority)
      } else { parents = try await ports.parents(account, source) }
      try current(token)
      guard parents.allSatisfy({ UUID(uuidString: $0) != nil }), Set(parents).count == parents.count else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      let snapshot = UUID().uuidString.lowercased()
      let captured: ArrivalGitCaptureResult
      if let authority = Self.operationAuthority, authority.scope != nil {
        guard let scoped = ports.scoped else { throw BackendArrivalCodeFailure.unavailable }
        captured = try await scoped.capture(account, source, snapshot, parents, authority)
      } else { captured = try await ports.capture(account, source, snapshot, parents) }
      try current(token)
      guard captured.facts.repoId == key.repoId, captured.facts.projectId == key.projectId,
        captured.facts.rootId == key.rootId, captured.facts.snapshotId == snapshot, captured.facts.parents == parents, captured.facts.sourceStable else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      try await requireLocal(account, key, token: token)
      try current(token)
      await update(key, phase: .publishing, direction: .upload, token: token)
      try current(token)
      blocked = .transfer
      let published: Published
      if let authority = Self.operationAuthority, authority.scope != nil {
        guard let scoped = ports.scoped else { throw BackendArrivalCodeFailure.unavailable }
        published = try await scoped.publish(account, captured, authority)
      } else { published = try await ports.publish(account, captured) }
      try current(token)
      guard Self.hash(published.targetRoot), published.generation.value > 0 else { throw BackendArrivalCodeFailure.invalidSnapshot }
      if let prior = states[key]?.publication, published.generation.value <= prior.generation.value {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      captureParents[key] = snapshot
      await update(key, phase: .available, publication: published, snapshot: snapshot, direction: .upload, token: token)
    } catch is CancellationError {
      if !Task.isCancelled { await update(key, phase: .waiting, reason: blocked, direction: .upload, token: token) }
    } catch BackendArrivalCodeFailure.excluded(let disposition) {
      await update(key, phase: .waiting, reason: Self.reason(disposition), direction: .upload, token: token)
    } catch { await update(key, phase: .waiting, reason: blocked, direction: .upload, token: token) }
  }

  private func receive(_ ready: Ready, account: Account, token: UUID) async {
    // Duplicate events can arrive while a restore is suspended. Do not repeat a completed placement.
    if let prior = states[ready.key]?.publication, ready.generation.value < prior.generation.value { return }
    if restored[ready.key] == ready.capture.facts.snapshotId {
      await update(ready.key, phase: .restored, publication: .init(generation: ready.generation, targetRoot: ready.targetRoot),
        snapshot: ready.capture.facts.snapshotId, direction: .download, token: token)
      return
    }
    var blocked: Wait = .unlock
    do {
      try current(token)
      try validate(ready.scope, key: ready.key)
      try await ports.unlock(account)
      try current(token)
      try await requireLocal(account, ready.key, token: token)
      try current(token)
      blocked = .objects
      await update(ready.key, phase: .restoring, direction: .download, token: token)
      try current(token)
      let result: ArrivalGitRestoreResult
      if let authority = Self.operationAuthority, authority.scope != nil {
        guard let scoped = ports.scoped else { throw BackendArrivalCodeFailure.unavailable }
        result = try await scoped.restore(account, ready, authority)
      } else { result = try await ports.restore(account, ready) }
      try current(token)
      guard result.snapshotId == ready.capture.facts.snapshotId else { throw BackendArrivalCodeFailure.invalidSnapshot }
      restored[ready.key] = result.snapshotId
      captureParents[ready.key] = result.snapshotId
      await update(ready.key, phase: .restored, publication: .init(generation: ready.generation, targetRoot: ready.targetRoot),
        snapshot: result.snapshotId, direction: .download, token: token)
    } catch is CancellationError {
      if !Task.isCancelled { await update(ready.key, phase: .waiting, reason: blocked, direction: .download, token: token) }
    } catch BackendArrivalCodeFailure.excluded(let disposition) {
      await update(ready.key, phase: .waiting, reason: Self.reason(disposition), direction: .download, token: token)
    } catch let auth as ArrivalGitRestoreAuthentication {
      await update(ready.key, phase: .waiting, reason: .authentication, provider: auth.providerId, direction: .download, token: token)
    } catch let failure as ArrivalGitRestoreFailure {
      let reason: Wait
      if case .waiting(let wait) = failure {
        switch wait {
        case .authentication: reason = .authentication
        case .objects: reason = .objects
        case .disk: reason = .disk
        case .busy: reason = .busy
        case .submodule: reason = .submodule
        }
      } else { reason = .objects }
      await update(ready.key, phase: .waiting, reason: reason, direction: .download, token: token)
    } catch { await update(ready.key, phase: .waiting, reason: blocked, direction: .download, token: token) }
  }

  private func update(_ key: Key, phase: Phase, reason: Wait? = nil, publication: Published? = nil,
    snapshot: String? = nil, provider: String? = nil, direction: Direction, token: UUID) async {
    guard epoch == token, let account else { return }
    var value = states[key] ?? status(key, phase: phase, direction: direction)
    value.phase = phase
    value.direction = direction
    value.reason = reason
    value.providerId = provider
    if let publication {
      if let prior = value.publication, publication.generation.value < prior.generation.value { return }
      value.publication = publication
    }
    if let snapshot { value.snapshotId = snapshot }
    states[key] = value
    // Q1: a limited action must never trigger a full-account progress query through this sink.
    if BackendArrivalSourceBatch.retryScope == nil { await ports.progress(account, value) }
  }

  private func status(_ key: Key, phase: Phase, direction: Direction) -> Status {
    .init(key: key, phase: phase, direction: direction, publication: nil, snapshotId: nil, reason: nil, providerId: nil)
  }
  private func requireLocal(_ account: Account, _ key: Key, token: UUID) async throws {
    let disposition: ArrivalLocalDisposition
    if let authority = Self.operationAuthority, authority.scope != nil {
      guard let scoped = ports.scoped else { throw BackendArrivalCodeFailure.unavailable }
      disposition = try await scoped.disposition(account, key, authority)
    } else { disposition = try await ports.disposition(account, key) }
    try current(token)
    if disposition != .required { throw BackendArrivalCodeFailure.excluded(disposition) }
  }
  private static func reason(_ disposition: ArrivalLocalDisposition) -> Wait {
    switch disposition {
    case .required: .source
    case .notOnThisDevice: .notOnThisDevice
    case .syncOff: .syncOff
    case .onlyOnThisDevice: .onlyOnThisDevice
    }
  }
  private func current(_ token: UUID) throws {
    try Task.checkCancellation()
    guard epoch == token, account != nil else { throw CancellationError() }
    try Self.operationAuthority?.check()
    if let scope = BackendArrivalSourceBatch.retryScope { try grant.withCurrentGrant(scope) {} }
  }
  private func resolvedScope(_ supplied: BackendArrivalB10Scope?) throws -> BackendArrivalB10Scope? {
    if let inherited = BackendArrivalSourceBatch.retryScope {
      if let supplied { try supplied.requireSame(inherited) }
      return inherited
    }
    return supplied
  }

  private func validate(_ scope: BackendArrivalB10Scope?, key: Key?) throws {
    guard let account else { throw BackendArrivalCodeFailure.detached }
    guard let scope else { return }
    guard scope.subject == account.subject, !scope.revision.isEmpty, ports.scoped != nil else {
      throw BackendArrivalCodeFailure.unavailable
    }
    try grant.withCurrentGrant(scope) {}
    if let key, let projects = scope.projects, !projects.contains(key.projectId) {
      throw NativeRPCError(code: "not-granted", message: "This repository is outside the original selection.")
    }
    // Folder and provider selection go intact to the scoped owner before it enumerates or reads.
  }

  private static func queueOrder(_ a: QueueKey, _ b: QueueKey) -> Bool {
    if a.repository != b.repository { return order(a.repository, b.repository) }
    return (a.caller?.request.uuidString ?? "") < (b.caller?.request.uuidString ?? "")
  }

  private static func order(_ a: Key, _ b: Key) -> Bool {
    (a.projectId, a.rootId, a.repoId) < (b.projectId, b.rootId, b.repoId)
  }
  private static func hash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}
