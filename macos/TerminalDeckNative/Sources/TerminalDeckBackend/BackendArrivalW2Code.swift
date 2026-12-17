import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// Account-local adapters for the accepted repository, capture, restore and coordinator engines.
/// Construction is inert. Existing owners supply identity, credentials, leases and retained versions.
public enum BackendArrivalW2Code {
  public static let payloadType = "td-arrival-code-1"

  public struct Root: Equatable, Sendable {
    public let projectId: String
    public let rootId: String
    public let projectName: String
    public let directory: URL
    public init(projectId: String, rootId: String, projectName: String, directory: URL) {
      self.projectId = projectId
      self.rootId = rootId
      self.projectName = projectName
      self.directory = directory
    }
  }

  public struct Inventory: Sendable {
    public let roots: [Root]
    public let complete: Bool
    public init(roots: [Root], complete: Bool) {
      self.roots = roots
      self.complete = complete
    }
  }

  public struct Observation: Sendable {
    public let events: AsyncStream<Void>
    public let cancel: @Sendable () async -> Void
    public init(events: AsyncStream<Void>, cancel: @escaping @Sendable () async -> Void) {
      self.events = events
      self.cancel = cancel
    }
  }

  /// The actual writer must check this authority after acquiring its existing lease, and hold
  /// withMutation through each synchronous final commit. Neither an earlier scan nor a task grants it.
  public struct Authority: Sendable {
    public let account: CloudArrivalWriteLifetime
    public let attachment: CloudArrivalWriteLifetime
    private let operation: BackendArrivalCode.OperationAuthority?
    public init(account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime) {
      self.account = account
      self.attachment = attachment
      self.operation = BackendArrivalCode.operationAuthority
    }
    public func check() throws {
      try account.check()
      try attachment.check()
      try operation?.check()
    }
    public func withMutation<T>(_ work: () throws -> T) throws -> T {
      try BackendArrivalB1FileAuthority.withMutation(account: account, attachment: attachment) {
        if let operation { return try operation.withMutation(work) }
        return try work()
      }
    }
  }

  public typealias RestoreWork = @Sendable () async throws -> ArrivalGitRestoreResult
  public typealias WriterLease = @Sendable (BackendArrivalCode.Key, [PortablePath], Authority, RestoreWork) async throws -> ArrivalGitRestoreResult

  /// No defaults replace real owners. In particular, no empty keeper, guessed clock, synthetic
  /// credential reference or independent filesystem watcher can activate the production attachment.
  public struct Owners: Sendable {
    public let inventory: @Sendable () async throws -> Inventory
    public let exportPath: @Sendable (URL) async throws -> PortablePath
    public let projectPath: @Sendable (PortablePath) async throws -> URL
    public let identity: @Sendable (URL) async throws -> String
    public let credentialRef: @Sendable (String) async throws -> String
    public let remoteReachable: @Sendable (String, String) async throws -> Bool
    public let incrementalBase: @Sendable (CloudArrivalRepositoryFacts) async throws -> ArrivalGitCaptureBase?
    public let disposition: @Sendable (BackendArrivalCode.Key) async throws -> ArrivalLocalDisposition
    /// The actual file/mark owner preserves known Cloud bytes for hand-deleted/Only-here files,
    /// including their sealed references. A Git deletedPaths list alone grants no delete authority.
    public let preserveFiles: @Sendable (ArrivalGitCaptureResult, ArrivalGitCaptureResult?, Authority) async throws -> ArrivalGitCaptureResult
    public let writer: WriterLease
    public let cloneObjects: @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void
    public let submodule: @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void
    public let normalizedTime: @Sendable (Int64, String) async throws -> Int64
    public let localVersion: @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion?
    public let retainConflict: @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void
    public let offer: @Sendable (ArrivalGitRestoreResult) async throws -> Void
    public let authorName: @Sendable (String) async throws -> String
    public let changes: @Sendable () async throws -> Observation
    public let callerScope: (@Sendable (BackendMCPCallContext) async throws -> BackendArrivalB10Scope)?
    public let grantRevision: @Sendable (BackendMCPCallContext) async throws -> String
    public let progress: @Sendable (BackendArrivalCode.Status) async -> Void
    public let manual: BackendArrivalComposition.ManualAccess
    /// Reads the actual file owner's released local marks while its repository reservation is held.
    /// nil preserves the old adapter initializer for existing callers, never used by the B2 factory.
    public let fileDisposition: (@Sendable (PortablePath) throws -> ArrivalLocalDisposition)?
    public let rememberArrival: (@Sendable (CloudArrivalRepositoryFacts, [URL]) throws -> Void)?
    public let verifiedChildren: BackendArrivalVerifiedChildRepository.Owners?
    public let incomingVersion: (@Sendable (CloudArrivalRepositoryFacts, CloudArrivalRepositoryFacts.WorkingFile, ArrivalGitCaptureFile) async throws -> ArrivalGitRestoreWorkingVersion)?

    public init(inventory: @escaping @Sendable () async throws -> Inventory,
      exportPath: @escaping @Sendable (URL) async throws -> PortablePath,
      projectPath: @escaping @Sendable (PortablePath) async throws -> URL,
      identity: @escaping @Sendable (URL) async throws -> String,
      credentialRef: @escaping @Sendable (String) async throws -> String,
      remoteReachable: @escaping @Sendable (String, String) async throws -> Bool,
      incrementalBase: @escaping @Sendable (CloudArrivalRepositoryFacts) async throws -> ArrivalGitCaptureBase?,
      disposition: @escaping @Sendable (BackendArrivalCode.Key) async throws -> ArrivalLocalDisposition,
      preserveFiles: @escaping @Sendable (ArrivalGitCaptureResult, ArrivalGitCaptureResult?, Authority) async throws -> ArrivalGitCaptureResult,
      writer: @escaping WriterLease,
      cloneObjects: @escaping @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void,
      submodule: @escaping @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void,
      normalizedTime: @escaping @Sendable (Int64, String) async throws -> Int64,
      localVersion: @escaping @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion?,
      retainConflict: @escaping @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void,
      offer: @escaping @Sendable (ArrivalGitRestoreResult) async throws -> Void,
      authorName: @escaping @Sendable (String) async throws -> String,
      changes: @escaping @Sendable () async throws -> Observation,
      grantRevision: @escaping @Sendable (BackendMCPCallContext) async throws -> String,
      progress: @escaping @Sendable (BackendArrivalCode.Status) async -> Void,
      manual: BackendArrivalComposition.ManualAccess,
      callerScope: (@Sendable (BackendMCPCallContext) async throws -> BackendArrivalB10Scope)? = nil) {
      self.init(inventory: inventory, exportPath: exportPath, projectPath: projectPath, identity: identity,
        credentialRef: credentialRef, remoteReachable: remoteReachable, incrementalBase: incrementalBase,
        disposition: disposition, preserveFiles: preserveFiles, writer: writer, cloneObjects: cloneObjects,
        submodule: submodule, normalizedTime: normalizedTime, localVersion: localVersion,
        retainConflict: retainConflict, offer: offer, authorName: authorName, changes: changes,
        grantRevision: grantRevision, progress: progress, manual: manual, fileDisposition: nil, rememberArrival: nil,
        callerScope: callerScope)
    }

    public init(inventory: @escaping @Sendable () async throws -> Inventory,
      exportPath: @escaping @Sendable (URL) async throws -> PortablePath,
      projectPath: @escaping @Sendable (PortablePath) async throws -> URL,
      identity: @escaping @Sendable (URL) async throws -> String,
      credentialRef: @escaping @Sendable (String) async throws -> String,
      remoteReachable: @escaping @Sendable (String, String) async throws -> Bool,
      incrementalBase: @escaping @Sendable (CloudArrivalRepositoryFacts) async throws -> ArrivalGitCaptureBase?,
      disposition: @escaping @Sendable (BackendArrivalCode.Key) async throws -> ArrivalLocalDisposition,
      preserveFiles: @escaping @Sendable (ArrivalGitCaptureResult, ArrivalGitCaptureResult?, Authority) async throws -> ArrivalGitCaptureResult,
      writer: @escaping WriterLease,
      cloneObjects: @escaping @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void,
      submodule: @escaping @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void,
      normalizedTime: @escaping @Sendable (Int64, String) async throws -> Int64,
      localVersion: @escaping @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion?,
      retainConflict: @escaping @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void,
      offer: @escaping @Sendable (ArrivalGitRestoreResult) async throws -> Void,
      authorName: @escaping @Sendable (String) async throws -> String,
      changes: @escaping @Sendable () async throws -> Observation,
      grantRevision: @escaping @Sendable (BackendMCPCallContext) async throws -> String,
      progress: @escaping @Sendable (BackendArrivalCode.Status) async -> Void,
      manual: BackendArrivalComposition.ManualAccess,
      fileDisposition: (@Sendable (PortablePath) throws -> ArrivalLocalDisposition)?,
      rememberArrival: (@Sendable (CloudArrivalRepositoryFacts, [URL]) throws -> Void)? = nil,
      verifiedChildren: BackendArrivalVerifiedChildRepository.Owners? = nil,
      incomingVersion: (@Sendable (CloudArrivalRepositoryFacts, CloudArrivalRepositoryFacts.WorkingFile, ArrivalGitCaptureFile) async throws -> ArrivalGitRestoreWorkingVersion)? = nil,
      callerScope: (@Sendable (BackendMCPCallContext) async throws -> BackendArrivalB10Scope)? = nil) {
      self.inventory = inventory
      self.exportPath = exportPath
      self.projectPath = projectPath
      self.identity = identity
      self.credentialRef = credentialRef
      self.remoteReachable = remoteReachable
      self.incrementalBase = incrementalBase
      self.disposition = disposition
      self.preserveFiles = preserveFiles
      self.writer = writer
      self.cloneObjects = cloneObjects
      self.submodule = submodule
      self.normalizedTime = normalizedTime
      self.localVersion = localVersion
      self.retainConflict = retainConflict
      self.offer = offer
      self.authorName = authorName
      self.changes = changes
      self.callerScope = callerScope
      self.grantRevision = grantRevision
      self.progress = progress
      self.manual = manual
      self.fileDisposition = fileDisposition
      self.rememberArrival = rememberArrival
      self.verifiedChildren = verifiedChildren
      self.incomingVersion = incomingVersion
    }
  }

  /// All network/crypto resources are borrowed from C. Tests substitute only synthetic owners.
  public struct Services: Sendable {
    public let enabled: Bool
    public let account: BackendArrivalCode.Account
    public let directory: URL
    public let lifetime: CloudArrivalWriteLifetime
    public let check: @Sendable () async throws -> Void
    public let epoch: @Sendable () async throws -> Int
    public let root: @Sendable (Int) async throws -> Data
    public let signer: CloudSyncSigner
    public let journal: CloudArrivalJournal
    public let sender: any ArrivalSenderPort
    public let parts: any ArrivalReceivePartPort
    public let publish: @Sendable ([ArrivalEntry]) async throws -> BackendArrivalCode.Published
    public let sourceChanged: @Sendable () async -> Void
    public let engine: BackendArrivalComposition.Engine?
    public let now: @Sendable () -> Int64

    public init(enabled: Bool, account: BackendArrivalCode.Account, directory: URL,
      lifetime: CloudArrivalWriteLifetime, check: @escaping @Sendable () async throws -> Void,
      epoch: @escaping @Sendable () async throws -> Int,
      root: @escaping @Sendable (Int) async throws -> Data, signer: @escaping CloudSyncSigner,
      journal: CloudArrivalJournal, sender: any ArrivalSenderPort, parts: any ArrivalReceivePartPort,
      publish: @escaping @Sendable ([ArrivalEntry]) async throws -> BackendArrivalCode.Published,
      sourceChanged: @escaping @Sendable () async -> Void,
      now: @escaping @Sendable () -> Int64 = CloudSyncBytes.now,
      engine: BackendArrivalComposition.Engine? = nil) {
      self.enabled = enabled
      self.account = account
      self.directory = directory
      self.lifetime = lifetime
      self.check = check
      self.epoch = epoch
      self.root = root
      self.signer = signer
      self.journal = journal
      self.sender = sender
      self.parts = parts
      self.publish = publish
      self.sourceChanged = sourceChanged
      self.now = now
      self.engine = engine
    }
  }

  public static func make(services: Services, owners: Owners?) -> BackendArrivalComposition.Attachment {
    guard services.enabled, let owners else { return .init(id: "w2") }
    let runtime = Runtime(services: services, owners: owners)
    return runtime.attachment()
  }

  public static func referencedBundleIds(_ capture: ArrivalGitCaptureResult) -> Set<String> {
    Set(capture.files.flatMap { $0.slices.map(\.bundleId) })
  }

  public static func recordId(repoId: String) -> String {
    "git-repository-" + CloudSecretsCrypto.hash(Data(repoId.utf8))
  }

  public static func manifest(_ capture: ArrivalGitCaptureResult) throws -> Data {
    guard capture.facts.sourceStable, capture.facts.path.anchor == .project,
      capture.facts.path.projectId == capture.facts.projectId, capture.facts.path.rootId == capture.facts.rootId,
      capture.files.allSatisfy({ $0.storageClass == .secrets }),
      capture.files.contains(where: { $0.role == .history && $0.full && $0.prerequisites.isEmpty })
    else { throw BackendArrivalCodeFailure.invalidSnapshot }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(capture)
  }

  public static func decode(_ bytes: Data, entry: ArrivalEntry) throws -> ArrivalGitCaptureResult {
    guard entry.kind == "code", entry.payloadType == payloadType, entry.storageClass == .secrets,
      entry.removed == nil, Int64(bytes.count) == entry.rawBytes.value,
      CloudSecretsCrypto.hash(bytes) == entry.rawSha256 else { throw BackendArrivalCodeFailure.invalidSnapshot }
    let capture = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: bytes)
    let facts = capture.facts
    guard try manifest(capture) == bytes, facts.snapshotId == entry.versionId,
      facts.projectId == entry.projectId, facts.rootId == entry.rootId,
      facts.path == entry.path, facts.parents == entry.parents, entry.payload.raw["repoId"].string == facts.repoId,
      recordId(repoId: facts.repoId) == entry.recordId else { throw BackendArrivalCodeFailure.invalidSnapshot }
    return capture
  }

  /// Authenticated, bounded reads of an inner capture file. Its descriptor must be a member of
  /// the current verified catalog, and its exact file/version/offset slice must be in the GCM manifest.
  public static func read(file: ArrivalGitCaptureFile, offset: Int64, maximum: Int,
    account: String, projectId: String, epoch: Int, members: [ArrivalIndexMember],
    parts: any ArrivalReceivePartPort, root: @escaping @Sendable (Int) async throws -> Data,
    check: @escaping @Sendable () async throws -> Void) async throws -> Data {
    try await check()
    guard file.storageClass == .secrets, maximum > 0, offset >= 0, offset <= file.bytes.value else {
      throw ArrivalFailure.invalidLayout
    }
    var total: Int64 = 0
    for slice in file.slices {
      guard slice.length.value > 0, total <= file.bytes.value - slice.length.value else { throw ArrivalFailure.invalidLayout }
      total += slice.length.value
    }
    guard total == file.bytes.value else { throw ArrivalFailure.invalidLayout }
    if offset == file.bytes.value { return Data() }
    var base: Int64 = 0
    for slice in file.slices {
      guard slice.length.value > 0, base <= file.bytes.value - slice.length.value else { throw ArrivalFailure.invalidLayout }
      let end = base + slice.length.value
      if offset < end {
        guard members.contains(where: { $0.bundleId == slice.bundleId }) else { throw ArrivalFailure.checksumMismatch }
        let metadata = try await parts.descriptor(bundleId: slice.bundleId)
        try await check()
        try metadata.validate()
        let descriptor = metadata.descriptor
        guard members.contains(.init(bundleId: slice.bundleId, descriptorHash: metadata.descriptorHash)),
          descriptor.bundleId == slice.bundleId, descriptor.kind == "code", descriptor.projectId == projectId,
          descriptor.storageClass == .secrets, descriptor.keyEpoch > 0, descriptor.keyEpoch <= epoch, slice.partNumber == 1
        else { throw ArrivalFailure.checksumMismatch }
        let key = try await root(descriptor.keyEpoch)
        try await check()
        let ciphertext = try await parts.download(descriptor: descriptor, partNumber: slice.partNumber)
        try await check()
        let opened = try CloudArrivalBundle.open(ciphertext, descriptor: descriptor, subject: account,
          rootKey: key, authorKey: metadata.authorSignPublicJwk)
        guard opened.manifest.contains(where: { $0.entryId == file.entryId && $0.versionId == file.versionId
          && $0.fileOffset.value == base && $0.partOffset == slice.offset && $0.length == slice.length && $0.sha256 == slice.sha256 }),
          slice.offset.value <= Int64(opened.payload.count) - slice.length.value else { throw ArrivalFailure.invalidLayout }
        let first = Int(slice.offset.value)
        let data = opened.payload.subdata(in: first..<first + Int(slice.length.value))
        guard CloudSecretsCrypto.hash(data) == slice.sha256 else { throw ArrivalFailure.checksumMismatch }
        let start = Int(offset - base)
        try await check()
        return data.subdata(in: start..<start + min(maximum, data.count - start))
      }
      base = end
    }
    throw ArrivalFailure.invalidLayout
  }

  public actor Runtime: ArrivalSourcePort, ArrivalPlacementPort {
    private struct Repository: Sendable {
      let source: BackendArrivalCode.Source
      let root: Root
      let name: String
    }
    private struct Saved: Codable, Sendable {
      let subject: String
      let entry: ArrivalEntry
      let capture: ArrivalGitCaptureResult
      let sourceFacts: CloudArrivalRepositoryFacts
      var published: Bool
    }
    private struct Catalog: Sendable {
      let verified: ArrivalVerifiedIndex
      let generation: ArrivalCounter
      let root: String
      let members: [ArrivalIndexMember]
      let entries: [String: ArrivalEntry]
    }
    private struct Pending: Sendable {
      let entry: ArrivalEntry
      let file: String
      var bytes: Int64
    }
    private struct Waiter {
      let entry: ArrivalEntry
      let generation: ArrivalCounter
      let targetRoot: String
      let continuation: CheckedContinuation<ArrivalPlacementReceipt, Error>
    }

    private let services: Services
    private let owners: Owners
    private let localLifetime = CloudArrivalWriteLifetime()
    private let scanScope = ArrivalRepositoryScanTask.Scope()
    private var catalogLifetime = CloudArrivalWriteLifetime()
    private struct Work: Sendable {
      let cancel: @Sendable () -> Void
      let drain: @Sendable () async -> Void
    }
    private var work: [UUID: Work] = [:]
    private let revision = UUID().uuidString
    private let sleep: @Sendable (Int) async throws -> Void
    private var code: BackendArrivalCode?
    private var observation: Observation?
    private var observer: Task<Void, Never>?
    private var enqueuers: [UUID: Task<Void, Never>] = [:]
    private var waiters: [UUID: Waiter] = [:]
    private var repositories: [BackendArrivalCode.Key: Repository] = [:]
    private var saved: [String: Saved] = [:]
    private var incoming: [BackendArrivalCode.Key: Repository] = [:]
    private var sourceCuts: [String: CloudArrivalRepositoryFacts] = [:]
    private var pending: [String: Pending] = [:]
    private var catalog: Catalog?
    private var completed: [String: ArrivalPlacementReceipt] = [:]
    private var started = false
    private var stopped = false
    private var scanning = false

    public init(services: Services, owners: Owners,
      sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) }) {
      self.services = services
      self.owners = owners
      self.sleep = sleep
    }

    public nonisolated func attachment() -> BackendArrivalComposition.Attachment {
      .init(id: "w2", sourceKinds: ["code"], placementKinds: ["code"], payloadTypes: [BackendArrivalW2Code.payloadType],
        source: self, placement: self,
        disposition: { [self] entry in entry.kind == "code" ? try await disposition(entry) : nil },
        start: { [self] in try await start() }, event: { [self] in try await event($0) },
        catalog: { [self] index, result in try await accept(index, result: result) },
        action: { [self] action, context in try await actionFromPage(action, context: context) },
        manual: guardedManual(), tools: { [self] access in
          try BackendArrivalCodeTools.definitions(access: access, ports: toolPorts(access: access))
        }, stop: { [self] in await stop() })
    }

    private func check() async throws {
      try localLifetime.check()
      try services.lifetime.check()
      try await services.check()
      try localLifetime.check()
      try services.lifetime.check()
      try BackendArrivalCode.operationAuthority?.check()
      if let scope = BackendArrivalSourceBatch.retryScope {
        guard scope.subject == services.account.subject else { throw ArrivalFailure.identityMismatch }
        try scope.withCurrentGrant {}
      }
      guard !stopped else { throw CancellationError() }
      guard services.enabled else { throw ArrivalFailure.featureDisabled }
    }

    public func start() async throws {
      try await check()
      guard !started else { return }
      started = true
      do {
        let directory = try W2Directory(services.directory)
        try authority.withMutation { try directory.ensure("w2-code") }
        let state = try W2Directory(scratch)
        for name in try state.names() where name.hasPrefix("state-") && name.hasSuffix(".json") {
          let value = try JSONDecoder().decode(Saved.self, from: state.read(name))
          guard value.subject == services.account.subject, saved[value.entry.recordId] == nil,
            value.sourceFacts.repoId == value.capture.facts.repoId,
            value.sourceFacts.snapshotId == value.capture.facts.snapshotId,
            try BackendArrivalW2Code.decode(BackendArrivalW2Code.manifest(value.capture), entry: value.entry) == value.capture else {
            throw BackendArrivalCodeFailure.invalidSnapshot
          }
          saved[value.entry.recordId] = value
        }
        let coordinator = BackendArrivalCode(ports: nativePorts())
        code = coordinator
        try await coordinator.attach(account: services.account, events: AsyncStream { $0.finish() })
        let observing = try await owners.changes()
        do { try await check() } catch { await observing.cancel(); throw error }
        observation = observing
        observer = Task { [weak self] in
          for await _ in observing.events {
            guard !Task.isCancelled else { break }
            do { try await self?.changed() }
            catch { await self?.scanFailed() }
          }
        }
        do { try await changed() }
        catch is CancellationError { throw CancellationError() }
        catch { await scanFailed() }
      } catch {
        await stop()
        throw error
      }
    }

    private var scratch: URL { services.directory.appendingPathComponent("w2-code", isDirectory: true) }
    private var authority: Authority { .init(account: services.lifetime, attachment: localLifetime) }

    private func repositoryPorts() -> ArrivalRepositoryPorts {
      .init(git: W2ReadGit(base: ArrivalRepositoryNativeGit(scratch: scratch), scope: scanScope, check: { [weak self] in
        guard let self else { throw CancellationError() }; try await self.check()
      }), files: W2ReadFiles(base: ArrivalRepositoryNativeFiles(), scope: scanScope), exportPath: { [weak self] url in
        guard let self else { throw CancellationError() }
        return try await self.exportPath(url)
      }, identity: owners.identity, credentialRef: owners.credentialRef, remoteReachable: owners.remoteReachable)
    }

    private func exportPath(_ url: URL) async throws -> PortablePath {
      try await check()
      let physical = ArrivalNativeSystemPath.path(url.path)
      let roots = repositories.values.map(\.root.directory).sorted { $0.path.count > $1.path.count }
      var local = url
      for root in roots {
        let prefix = ArrivalNativeSystemPath.path(root.path)
        if physical == prefix || physical.hasPrefix(prefix + "/") {
          // Git returns a physical spelling; the existing owner retains its registered spelling.
          local = URL(fileURLWithPath: root.path + String(physical.dropFirst(prefix.count)), isDirectory: url.hasDirectoryPath)
          break
        }
      }
      let result = try await owners.exportPath(local)
      try await check()
      return result
    }

    private func scan() async throws {
      try await check()
      guard !scanning else { throw ArrivalReceiveFailure.ownerBusy }
      scanning = true
      defer { scanning = false }
      let inventory = try await ArrivalRepositoryScanTask.$current.withValue(scanScope) { try await owners.inventory() }
      try await check()
      guard inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
      let roots = inventory.roots.sorted { ($0.projectId, $0.rootId) < ($1.projectId, $1.rootId) }
      guard Set(roots.map { $0.projectId + "\n" + $0.rootId }).count == roots.count else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      for root in roots {
        try CloudArrivalWire.stableId(root.projectId)
        try CloudArrivalWire.stableId(root.rootId)
        _ = try W2Directory(root.directory)
        guard !Self.within(scratch, root.directory) else { throw ArrivalRepositoryFailure.unsafePath }
      }
      let discoveries = try await CloudArrivalRepository.discover(roots: roots.map(\.directory), ports: repositoryPorts())
      try await check()
      var next: [BackendArrivalCode.Key: Repository] = [:]
      for discovery in discoveries {
        guard !discovery.worktrees.isEmpty,
          (discovery.worktrees + [discovery.commonGitDirectory]).allSatisfy({ path in
            roots.contains { Self.within(path, $0.directory) }
          }), let root = roots.filter({ Self.within(discovery.commonGitDirectory, $0.directory) })
            .sorted(by: { $0.directory.path.count > $1.directory.path.count }).first else {
          throw ArrivalRepositoryFailure.unsafePath
        }
        let repoId = try await owners.identity(discovery.commonGitDirectory)
        try CloudArrivalWire.stableId(repoId)
        let key = BackendArrivalCode.Key(projectId: root.projectId, rootId: root.rootId, repoId: repoId)
        guard next[key] == nil else { throw BackendArrivalCodeFailure.invalidSnapshot }
        next[key] = Repository(source: .init(key: key, discovery: discovery), root: root,
          name: root.projectName + " / " + (discovery.worktrees.first?.lastPathComponent ?? root.directory.lastPathComponent))
      }
      try await check()
      repositories = next
    }

    private func changed() async throws {
      try await scan()
      try await replayPending()
      guard let code else { throw BackendArrivalCodeFailure.detached }
      for repository in repositories.values {
        try await check()
        if try await owners.disposition(repository.source.key) == .required {
          if let prior = saved[BackendArrivalW2Code.recordId(repoId: repository.source.key.repoId)] {
            let current = try await CloudArrivalRepository.captureFacts(repository.source.discovery,
              projectId: repository.source.key.projectId, rootId: repository.source.key.rootId,
              snapshotId: prior.sourceFacts.snapshotId, parents: prior.sourceFacts.parents, ports: repositoryPorts())
            if current.withHistoryObjects(prior.sourceFacts.historyObjects) == prior.sourceFacts { continue }
          }
          try await code.captureChanged(repository.source)
        }
      }
      await services.sourceChanged()
    }

    private func replayPending() async throws {
      for row in saved.values where !row.published {
        try await check()
        let disposition = try await owners.disposition(key(row.entry))
        guard disposition == .required else { continue }
        let publication = try await services.publish([row.entry])
        try validate(publication)
        try await check()
        try await persist(.init(subject: row.subject, entry: row.entry, capture: row.capture, sourceFacts: row.sourceFacts, published: true))
        try saveHead(repoId: row.capture.facts.repoId, snapshot: row.capture.facts.snapshotId)
      }
    }

    private func scanFailed() async {
      guard !stopped else { return }
      // The common catalog owner must treat this source as incomplete; no shorter catalog is emitted.
      await services.sourceChanged()
    }

    public func event(_ type: String) async throws {
      try await check()
      switch type {
      case "hello", "arrival.changed", "reconnect", "unlock", "resume":
        try await changed()
        guard let code else { throw BackendArrivalCodeFailure.detached }
        for status in await code.status() where status.phase == .waiting { try await code.retry(status.key) }
      case "signedOut": await stop()
      default: break
      }
    }

    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await check()
      guard started, kind == "code" else { throw ArrivalFailure.unavailable }
      let scope = BackendArrivalSourceBatch.retryScope
      if scope != nil, projectId == nil {
        return .init(scanComplete: true, entries: AsyncThrowingStream { $0.finish() })
      }
      if scope == nil { try await scan() }
      var entries: [ArrivalEntry] = []
      var complete = true
      for repository in repositories.values where projectId == nil || repository.source.key.projectId == projectId {
        let key = repository.source.key
        if let scope {
          do { try Self.require(scope, account: services.account.subject, repository: repository.source) }
          catch let error as NativeRPCError where error.code == "not-granted" { continue }
        }
        guard try await owners.disposition(key) == .required else { continue }
        guard let row = saved[BackendArrivalW2Code.recordId(repoId: key.repoId)] else {
          complete = false
          if let scope, let code {
            try await code.captureChanged(.init(key: key, discovery: repository.source.discovery, scope: scope))
          }
          continue
        }
        if let scope { try await selectPaths(row.capture, scope: scope) }
        // Re-read actual refs/index/files, not just the registered-folder list, before claiming this cut.
        let current = try await CloudArrivalRepository.captureFacts(repository.source.discovery,
          projectId: key.projectId, rootId: key.rootId, snapshotId: row.sourceFacts.snapshotId,
          parents: row.sourceFacts.parents, ports: repositoryPorts())
        if current.withHistoryObjects(row.sourceFacts.historyObjects) != row.sourceFacts {
          complete = false
          if let code { try await code.captureChanged(repository.source) }
          continue
        }
        entries.append(row.entry)
      }
      try await check()
      let ordered = entries.sorted { $0.recordId < $1.recordId }
      return .init(scanComplete: complete, entries: AsyncThrowingStream { continuation in
        ordered.forEach { continuation.yield($0) }
        continuation.finish()
      })
    }

    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await check()
      guard maximumBytes > 0, let row = saved[entry.recordId], row.entry == entry,
        try await disposition(entry) == .required else { throw ArrivalFailure.unavailable }
      let bytes = try BackendArrivalW2Code.manifest(row.capture)
      guard offset.value <= Int64(bytes.count) else { throw ArrivalFailure.invalidLayout }
      let start = Int(offset.value)
      return bytes.subdata(in: start..<start + min(maximumBytes, bytes.count - start))
    }

    private func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
      try await check()
      let key = try key(entry)
      if let scope = BackendArrivalSourceBatch.retryScope {
        guard let path = entry.path else { throw BackendArrivalCodeFailure.invalidSnapshot }
        let local = try await owners.projectPath(path)
        try scope.requireOwner(subject: services.account.subject, project: key.projectId, folder: local.path)
        try await check()
      }
      return try await owners.disposition(key)
    }

    private func key(_ entry: ArrivalEntry) throws -> BackendArrivalCode.Key {
      guard entry.kind == "code", entry.payloadType == BackendArrivalW2Code.payloadType,
        let project = entry.projectId, let root = entry.rootId,
        let repo = entry.payload.raw["repoId"].string, BackendArrivalW2Code.recordId(repoId: repo) == entry.recordId else {
        throw BackendArrivalCodeFailure.invalidSnapshot
      }
      return .init(projectId: project, rootId: root, repoId: repo)
    }

    func nativePorts() -> BackendArrivalCode.Ports {
      let native = BackendArrivalCode.Ports.native(unlock: { [weak self] _ in
        guard let self else { throw CancellationError() }
        try await self.unlock()
      }, capturePorts: { [weak self] _, source in
        guard let self else { throw CancellationError() }
        return try await self.capturePorts(source)
      }, package: { [weak self] _, _, snapshot in
        guard let self else { throw CancellationError() }
        return try await self.package(snapshot)
      }, parents: { [weak self] _, source in
        guard let self else { throw CancellationError() }
        return try await self.parents(source.key)
      }, publish: { [weak self] _, capture in
        guard let self else { throw CancellationError() }
        return try await self.publish(capture)
      }, restorePorts: { [weak self] _, ready in
        guard let self else { throw CancellationError() }
        return try await self.restorePorts(ready)
      }, journal: { [weak self] _, _ in
        guard let self else { throw CancellationError() }
        return try await self.restoreJournal()
      }, disposition: { [weak self] _, key in
        guard let self else { throw CancellationError() }
        try await self.check()
        return try await self.owners.disposition(key)
      }, progress: { [weak self] _, status in await self?.progress(status) })
      let ports = BackendArrivalCode.Ports(unlock: native.unlock, capture: { [weak self] account, source, snapshot, parents in
          guard let self else { throw CancellationError() }
          return try await self.ownedWork {
            try await self.captureWithPreservation(account: account, source: source,
              snapshot: snapshot, parents: parents, capture: native.capture)
          }
        }, parents: native.parents,
        publish: native.publish, restore: { [weak self] account, ready in
          guard let self else { throw CancellationError() }
          return try await self.ownedWork {
            try await self.restoreWithLease(account: account, ready: ready, restore: native.restore)
          }
        }, disposition: native.disposition, progress: native.progress, sleep: sleep)
      let scoped = BackendArrivalCode.ScopedPorts(parents: { [weak self] account, source, authority in
        guard let self else { throw CancellationError() }
        return try await Self.withAuthority(authority) {
          try await self.select(source.key, authority: authority, source: source)
          return try await native.parents(account, source)
        }
      }, capture: { [weak self] account, source, snapshot, parents, authority in
        guard let self else { throw CancellationError() }
        return try await Self.withAuthority(authority) {
          try await self.select(source.key, authority: authority, source: source)
          return try await ports.capture(account, source, snapshot, parents)
        }
      }, publish: { [weak self] account, capture, authority in
        guard let self else { throw CancellationError() }
        return try await Self.withAuthority(authority) {
          try await self.select(.init(projectId: capture.facts.projectId, rootId: capture.facts.rootId,
            repoId: capture.facts.repoId), authority: authority)
          try await self.selectPaths(capture, authority: authority)
          return try await ports.publish(account, capture)
        }
      }, restore: { [weak self] account, ready, authority in
        guard let self else { throw CancellationError() }
        return try await Self.withAuthority(authority) {
          try await self.select(ready.key, authority: authority)
          if let scope = ready.scope { try scope.requireSame(try Self.scope(authority)) }
          try await self.selectPaths(ready.capture, authority: authority)
          return try await ports.restore(account, ready)
        }
      }, disposition: { [weak self] account, key, authority in
        guard let self else { throw CancellationError() }
        return try await Self.withAuthority(authority) {
          try await self.select(key, authority: authority)
          return try await ports.disposition(account, key)
        }
      })
      let bound = BackendArrivalCode.Ports(unlock: ports.unlock, capture: ports.capture, parents: ports.parents,
        publish: ports.publish, restore: ports.restore, disposition: ports.disposition,
        progress: ports.progress, sleep: ports.sleep, scoped: scoped)
      if let engine = services.engine { return bound.routingRetries(through: engine) }
      return bound
    }

    private static func withAuthority<T: Sendable>(_ authority: BackendArrivalCode.OperationAuthority,
      operation: @escaping @Sendable () async throws -> T) async throws -> T {
      try authority.check()
      guard let scope = authority.scope else { throw BackendArrivalCodeFailure.unavailable }
      if let inherited = BackendArrivalSourceBatch.retryScope { try scope.requireSame(inherited) }
      return try await BackendArrivalSourceBatch.$retryScope.withValue(scope) {
        try await BackendArrivalCode.$operationAuthority.withValue(authority, operation: operation)
      }
    }

    private static func scope(_ authority: BackendArrivalCode.OperationAuthority) throws -> BackendArrivalB10Scope {
      try authority.check()
      guard let scope = authority.scope, let inherited = BackendArrivalSourceBatch.retryScope else {
        throw BackendArrivalCodeFailure.unavailable
      }
      try scope.requireSame(inherited)
      return scope
    }

    static func require(_ scope: BackendArrivalB10Scope, account: String, repository: BackendArrivalCode.Source) throws {
      // A repository is one Git transaction. Every linked worktree and the common directory
      // must be in the original selection before that transaction reads any repository bytes.
      for path in repository.discovery.worktrees + [repository.discovery.commonGitDirectory] {
        try scope.requireOwner(subject: account, project: repository.key.projectId, folder: path.path)
      }
    }

    private func select(_ key: BackendArrivalCode.Key, authority: BackendArrivalCode.OperationAuthority,
      source: BackendArrivalCode.Source? = nil) async throws {
      let scope = try Self.scope(authority)
      try await check()
      guard let repository = repositories[key] ?? incoming[key] else { throw BackendArrivalCodeFailure.unavailable }
      if let source {
        if let original = source.scope { try scope.requireSame(original) }
        guard source.discovery.commonGitDirectory == repository.source.discovery.commonGitDirectory,
          source.discovery.worktrees == repository.source.discovery.worktrees else { throw BackendArrivalCodeFailure.invalidSnapshot }
      }
      try Self.require(scope, account: services.account.subject, repository: repository.source)
      try authority.check()
    }

    private func selectPaths(_ capture: ArrivalGitCaptureResult, authority: BackendArrivalCode.OperationAuthority) async throws {
      let scope = try Self.scope(authority)
      try await selectPaths(capture, scope: scope)
      try authority.check()
    }

    private func selectPaths(_ capture: ArrivalGitCaptureResult, scope: BackendArrivalB10Scope) async throws {
      let paths = Set([capture.facts.path] + capture.facts.worktrees.map(\.path)
        + capture.facts.submodules.map(\.path) + capture.facts.worktrees.flatMap { $0.files.map(\.path) })
      for path in paths {
        try await check()
        let local = try await owners.projectPath(path)
        try scope.requireOwner(subject: services.account.subject, project: path.projectId, folder: local.path)
        try await check()
      }
    }

    private func ownedWork<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
      try await check()
      let id = UUID()
      let scope = scanScope
      let task = Task { try await ArrivalRepositoryScanTask.$current.withValue(scope, operation: operation) }
      work[id] = Work(cancel: { task.cancel() }, drain: { _ = await task.result })
      defer { work.removeValue(forKey: id) }
      return try await withTaskCancellationHandler {
        let value = try await task.value
        try await check()
        return value
      } onCancel: { task.cancel() }
    }

    private func captureWithPreservation(account: BackendArrivalCode.Account, source: BackendArrivalCode.Source,
      snapshot: String, parents: [String],
      capture: @escaping @Sendable (BackendArrivalCode.Account, BackendArrivalCode.Source, String, [String]) async throws -> ArrivalGitCaptureResult)
      async throws -> ArrivalGitCaptureResult {
      try await check()
      let raw = try await capture(account, source, snapshot, parents)
      try await check()
      let previous = saved[BackendArrivalW2Code.recordId(repoId: source.key.repoId)]?.capture
      if let scope = BackendArrivalSourceBatch.retryScope {
        try await selectPaths(raw, scope: scope)
        if let previous { try await selectPaths(previous, scope: scope) }
      }
      let preserved = try await owners.preserveFiles(raw, previous, authority)
      try await check()
      guard preserved.facts.repoId == raw.facts.repoId, preserved.facts.projectId == raw.facts.projectId,
        preserved.facts.rootId == raw.facts.rootId, preserved.facts.path == raw.facts.path,
        preserved.facts.snapshotId == raw.facts.snapshotId, preserved.facts.parents == raw.facts.parents,
        preserved.facts.sourceStable else { throw BackendArrivalCodeFailure.invalidSnapshot }
      _ = try BackendArrivalW2Code.manifest(preserved)
      // Cloud preservation and the physical source fingerprint are different proofs.
      sourceCuts[snapshot] = raw.facts
      return preserved
    }

    private func restoreWithLease(account: BackendArrivalCode.Account, ready: BackendArrivalCode.Ready,
      restore: @escaping @Sendable (BackendArrivalCode.Account, BackendArrivalCode.Ready) async throws -> ArrivalGitRestoreResult)
      async throws -> ArrivalGitRestoreResult {
      try await check()
      let authority = authority
      let plan: BackendArrivalVerifiedChildRepository.Plan?
      if !ready.capture.facts.submodules.isEmpty {
        guard let dependencies = owners.verifiedChildren, let fileDisposition = owners.fileDisposition,
          let verified = catalog?.verified,
          let entry = catalog?.entries[BackendArrivalW2Code.recordId(repoId: ready.key.repoId)] else {
          throw BackendArrivalVerifiedChildRepository.Failure.unavailable
        }
        plan = try await BackendArrivalVerifiedChildRepository.prepare(entry: entry, capture: ready.capture,
          index: verified, subject: services.account.subject, content: .init(dependencies),
          parts: services.parts, root: services.root,
          check: { [weak self] in guard let self else { throw CancellationError() }; try await self.checkReady(ready) },
          disposition: { [weak self] entry in guard let self else { throw CancellationError() }; return try await self.disposition(entry) },
          fileDisposition: fileDisposition)
      } else { plan = nil }
      if let scope = BackendArrivalSourceBatch.retryScope, let plan {
        for node in plan.nodes.values { try await selectPaths(node.capture, scope: scope) }
      }
      let paths = plan?.roots ?? Array(Set([ready.capture.facts.path] + ready.capture.facts.worktrees.map(\.path))).sorted { $0.template < $1.template }
      let catalogFence = catalogLifetime
      let fileDisposition = owners.fileDisposition
      let rememberArrival = owners.rememberArrival
      let commit = ArrivalGitRestoreAuthority(disposition: { path in
        return try fileDisposition?(path) ?? .required
      }, commit: { mutation in
        try authority.withMutation { try BackendArrivalB1FileAuthority.withMutation(account: catalogFence, operation: mutation) }
      }, published: { facts, destinations in try rememberArrival?(facts, destinations) })
      let result = try await owners.writer(ready.key, paths, authority) { [weak self] in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        try authority.check()
        // The true S2 writer delivers its final root/original/grant check only after acquiring
        // its own reservation. Do not replace that capability with our catalog/lifetime fence.
        let reserved = ArrivalGitRestoreAuthority.current
        if plan != nil && reserved == nil { throw BackendArrivalVerifiedChildRepository.Failure.unreserved }
        let transaction = ArrivalGitRestoreAuthority(disposition: { path in
          let actual = try reserved?.disposition(path) ?? .required
          if actual != .required { return actual }
          return try commit.disposition(path)
        }, commit: { mutation in
          if let reserved { try reserved.commit { try commit.commit(mutation) } }
          else { try commit.commit(mutation) }
        }, published: { facts, destinations in
          try reserved?.published(facts, destinations)
          try commit.published(facts, destinations)
        })
        let result = try await ArrivalGitRestoreAuthority.$current.withValue(transaction) {
          try await CloudArrivalWriteLifetime.$current.withValue(authority.account) {
            if let plan {
              return try await self.restoreNested(account: account, ready: ready, plan: plan, restore: restore)
            }
            return try await restore(account, ready)
          }
        }
        try await self.checkReady(ready)
        try authority.check()
        try await self.recordRestore(result, ready: ready, plan: plan, commit: transaction)
        return result
      }
      try await check()
      return result
    }

    private func recordRestore(_ result: ArrivalGitRestoreResult, ready: BackendArrivalCode.Ready,
      plan: BackendArrivalVerifiedChildRepository.Plan?, commit: ArrivalGitRestoreAuthority) throws {
      guard result.snapshotId == ready.capture.facts.snapshotId else { throw BackendArrivalCodeFailure.invalidSnapshot }
      guard result.excludedSubmodules.isEmpty, result.fileReceipts.allSatisfy({ $0.disposition == .required }) else {
        // E5 must consume the per-file required set before the common receipt can acknowledge
        // an excluded repository. Never credit absent bytes as a fully arrived manifest.
        throw BackendArrivalB2CodeOwners.Unavailable.partialRequiredReceipt
      }
      try commit.commit {
        for choice in result.fileReceipts {
          guard try (owners.fileDisposition?(choice.path) ?? .required) == choice.disposition else { throw ArrivalGitRestoreFailure.verification }
        }
        if let plan {
          guard let parent = plan.nodes[plan.parent], let destination = result.destinations.first else {
            throw BackendArrivalVerifiedChildRepository.Failure.changed
          }
          try BackendArrivalVerifiedChildRepository.validateResult(result, entry: parent.entry, plan: plan,
            destination: destination, disposition: { path in try owners.fileDisposition?(path) ?? .required })
          for node in plan.nodes.values {
            guard catalog?.entries[node.entry.recordId] == node.entry else { throw ArrivalReceiveFailure.unknownIndex }
            try CloudArrivalWire.uuid(node.entry.versionId)
            try W2Directory(scratch).write("head-" + CloudSecretsCrypto.hash(Data(node.capture.facts.repoId.utf8)), Data(node.entry.versionId.utf8))
            completed[pendingKey(node.entry)] = .init(recordId: node.entry.recordId, versionId: node.entry.versionId,
              rawSha256: node.entry.rawSha256, normalizedSha256: node.entry.normalizedSha256)
          }
        } else {
          try CloudArrivalWire.uuid(result.snapshotId)
          try W2Directory(scratch).write("head-" + CloudSecretsCrypto.hash(Data(ready.key.repoId.utf8)), Data(result.snapshotId.utf8))
        }
      }
    }

    private func restoreNested(account: BackendArrivalCode.Account, ready: BackendArrivalCode.Ready,
      plan: BackendArrivalVerifiedChildRepository.Plan,
      restore: @escaping @Sendable (BackendArrivalCode.Account, BackendArrivalCode.Ready) async throws -> ArrivalGitRestoreResult) async throws -> ArrivalGitRestoreResult {
      guard let dependencies = owners.verifiedChildren else { throw BackendArrivalVerifiedChildRepository.Failure.unavailable }
      let check: @Sendable () async throws -> Void = { [weak self] in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
      }
      try await BackendArrivalVerifiedChildRepository.retain(plan, content: .init(dependencies), authority: authority, check: check)
      let ports = try await restorePorts(ready)
      let journal = try await restoreJournal()
      let session = BackendArrivalVerifiedChildRepository.Session(plan: plan, owners: dependencies,
        authority: authority, ports: ports, journal: journal, authorName: owners.authorName, check: check,
        childRead: { [weak self] node, file, offset, maximum in
          guard let self else { throw CancellationError() }
          return try await self.readChild(node, file: file, offset: offset, maximum: maximum, ready: ready, plan: plan)
        })
      return try await BackendArrivalVerifiedChildRepository.Session.$current.withValue(session) {
        try await restore(account, ready)
      }
    }

    private func readChild(_ node: BackendArrivalVerifiedChildRepository.Node, file: ArrivalGitCaptureFile,
      offset: Int64, maximum: Int, ready: BackendArrivalCode.Ready,
      plan: BackendArrivalVerifiedChildRepository.Plan) async throws -> Data {
      try await checkReady(ready)
      guard let catalog, catalog.entries[node.entry.recordId] == node.entry,
        node.capture.files.contains(file), plan.index.isForAccount(services.account.subject),
        BackendArrivalVerifiedChildRepository.sameIndex(catalog.verified, plan.index),
        try await disposition(node.entry) == .required else { throw ArrivalReceiveFailure.unknownIndex }
      if let scope = BackendArrivalSourceBatch.retryScope { try await selectPaths(node.capture, scope: scope) }
      if let working = node.capture.facts.worktrees.flatMap(\.files).first(where: { $0.recordId == file.entryId }) {
        guard let fileDisposition = owners.fileDisposition, try fileDisposition(working.path) == .required else {
          throw BackendArrivalCodeFailure.unavailable
        }
      }
      return try await BackendArrivalW2Code.read(file: file, offset: offset, maximum: maximum,
        account: services.account.subject, projectId: node.capture.facts.projectId, epoch: node.entry.keyEpoch,
        members: catalog.members, parts: services.parts, root: services.root,
        check: { [weak self] in guard let self else { throw CancellationError() }; try await self.checkReady(ready) })
    }

    private func unlock() async throws {
      try await check()
      let epoch = try await services.epoch()
      _ = try await services.root(epoch)
      try await check()
    }

    private func capturePorts(_ source: BackendArrivalCode.Source) async throws -> ArrivalGitCapturePorts {
      try await check()
      guard repositories[source.key] != nil else { throw ArrivalRepositoryFailure.unsafePath }
      let epoch = try await services.epoch()
      let root = try await services.root(epoch)
      try await check()
      let sealer = try ArrivalGitCaptureBundleSealer(context: .init(subject: services.account.subject,
        projectId: source.key.projectId, kind: "code", storageClass: .secrets, keyEpoch: epoch,
        createdBy: services.account.deviceId, createdAt: services.now()), rootKey: root,
        signer: services.signer, journal: services.journal, sender: services.sender)
      return .init(repository: repositoryPorts(), git: W2CaptureGit(base: ArrivalGitCaptureNativeGit(scratch: scratch),
        scope: scanScope, check: { [weak self] in
          guard let self else { throw CancellationError() }
          try await self.check()
        }),
        seal: { [weak self] id, version, count, read in
          guard let self else { throw CancellationError() }
          try await self.check()
          let slices = try await sealer.seal(entryId: id, versionId: version, bytes: count, read: read)
          try await self.check()
          return slices
        }, incrementalBase: owners.incrementalBase)
    }

    private func package(_ snapshot: String) async throws -> URL {
      try await check()
      try CloudArrivalWire.uuid(snapshot)
      return scratch.appendingPathComponent("capture-" + snapshot, isDirectory: true)
    }

    private func parents(_ key: BackendArrivalCode.Key) async throws -> [String] {
      try await check()
      let directory = try W2Directory(scratch)
      let name = "head-" + CloudSecretsCrypto.hash(Data(key.repoId.utf8))
      guard try directory.names().contains(name) else { return [] }
      let snapshot = String(decoding: try directory.read(name), as: UTF8.self)
      try CloudArrivalWire.uuid(snapshot)
      return [snapshot]
    }

    private func saveHead(repoId: String, snapshot: String) throws {
      try CloudArrivalWire.uuid(snapshot)
      try authority.withMutation {
        try W2Directory(scratch).write("head-" + CloudSecretsCrypto.hash(Data(repoId.utf8)), Data(snapshot.utf8))
      }
    }

    private func persist(_ row: Saved) async throws {
      try await check()
      let bytes = try JSONEncoder().encode(row)
      let directory = try W2Directory(scratch)
      try authority.withMutation { try directory.write("state-" + CloudSecretsCrypto.hash(Data(row.entry.recordId.utf8)) + ".json", bytes) }
      saved[row.entry.recordId] = row
    }

    private func publish(_ capture: ArrivalGitCaptureResult) async throws -> BackendArrivalCode.Published {
      try await check()
      let facts = capture.facts
      let key = BackendArrivalCode.Key(projectId: facts.projectId, rootId: facts.rootId, repoId: facts.repoId)
      let disposition = try await owners.disposition(key)
      guard disposition == .required else { throw BackendArrivalCodeFailure.excluded(disposition) }
      guard let sourceFacts = sourceCuts[facts.snapshotId] else { throw BackendArrivalCodeFailure.invalidSnapshot }
      let bytes = try BackendArrivalW2Code.manifest(capture)
      let epoch = try await services.epoch()
      let root = try await services.root(epoch)
      try await check()
      let sealer = try ArrivalGitCaptureBundleSealer(context: .init(subject: services.account.subject,
        projectId: facts.projectId, kind: "code", storageClass: .secrets, keyEpoch: epoch,
        createdBy: services.account.deviceId, createdAt: services.now()), rootKey: root,
        signer: services.signer, journal: services.journal, sender: services.sender)
      let id = BackendArrivalW2Code.recordId(repoId: facts.repoId)
      let slices = try await sealer.seal(entryId: id, versionId: facts.snapshotId, bytes: .init(Int64(bytes.count)),
        read: { offset, maximum in
          guard offset >= 0, offset <= Int64(bytes.count), maximum > 0 else { throw ArrivalFailure.invalidLayout }
          let start = Int(offset)
          return bytes.subdata(in: start..<start + min(maximum, bytes.count - start))
        })
      try await check()
      let entry = ArrivalEntry(kind: "code", recordId: id, projectId: facts.projectId, rootId: facts.rootId,
        versionId: facts.snapshotId, parents: facts.parents, originDeviceId: services.account.deviceId,
        modifiedAt: services.now(), storageClass: .secrets, keyEpoch: epoch, platforms: [.macos], path: facts.path,
        payloadType: BackendArrivalW2Code.payloadType, payload: CloudValue(.object([.init("repoId", .string(facts.repoId))])),
        rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: slices)
      try await persist(.init(subject: services.account.subject, entry: entry, capture: capture, sourceFacts: sourceFacts, published: false))
      let local = try await owners.disposition(key)
      guard local == .required else { throw BackendArrivalCodeFailure.excluded(local) }
      try await check()
      // C owns exhaustive inventory, signed union/CAS, members, leaves and explicit deletion authority.
      let answer = try await services.publish([entry])
      try validate(answer)
      try await check()
      try await persist(.init(subject: services.account.subject, entry: entry, capture: capture, sourceFacts: sourceFacts, published: true))
      try saveHead(repoId: facts.repoId, snapshot: facts.snapshotId)
      sourceCuts.removeValue(forKey: facts.snapshotId)
      if BackendArrivalSourceBatch.retryScope == nil { await services.sourceChanged() }
      return answer
    }

    private func validate(_ publication: BackendArrivalCode.Published) throws {
      guard publication.generation.value > 0 else { throw BackendArrivalCodeFailure.invalidSnapshot }
      try CloudArrivalWire.hash(publication.targetRoot)
    }

    private func accept(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      try await check()
      guard index.isForAccount(services.account.subject) else { throw ArrivalFailure.identityMismatch }
      guard index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
      let members = index.members ?? []
      if let prior = catalog, index.generation.value < prior.generation.value { throw ArrivalReceiveFailure.invalidIndex }
      let entries = index.entries.filter { $0.kind == "code" && $0.removed == nil && $0.payloadType == BackendArrivalW2Code.payloadType }
      guard Set(entries.map(\.recordId)).count == entries.count else { throw ArrivalReceiveFailure.invalidIndex }
      guard entries.isEmpty || index.members != nil else { throw ArrivalReceiveFailure.invalidIndex }
      let next = Dictionary(uniqueKeysWithValues: entries.map { ($0.recordId, $0) })
      if let prior = catalog, index.generation == prior.generation {
        guard prior.root == index.inventory.root, prior.members == members, prior.entries == next else {
          throw ArrivalReceiveFailure.invalidIndex
        }
      }
      if catalog?.generation != index.generation || catalog?.root != index.inventory.root {
        catalogLifetime.invalidate()
        catalogLifetime = CloudArrivalWriteLifetime()
      }
      catalog = Catalog(verified: index, generation: index.generation, root: index.inventory.root, members: members, entries: next)
      incoming = incoming.filter { key, _ in next[BackendArrivalW2Code.recordId(repoId: key.repoId)] != nil }
      completed = completed.filter { _, receipt in next[receipt.recordId]?.versionId == receipt.versionId }
      for (id, waiter) in waiters where next[waiter.entry.recordId] != waiter.entry {
        finish(id, result: .failure(ArrivalReceiveFailure.unknownIndex))
      }
      // A verified catalog supplies membership before placement; it never turns retained generations into Ready.
      if result != nil { try await check() }
    }

    public func stage(entry: ArrivalEntry) async throws {
      try await check()
      guard catalog?.entries[entry.recordId] == entry, entry.storageClass == .secrets,
        entry.removed == nil, try await disposition(entry) == .required else { throw ArrivalReceiveFailure.unknownIndex }
      let id = pendingKey(entry)
      if let old = pending.removeValue(forKey: id) { try W2Directory(scratch).remove(old.file) }
      let file = "incoming-" + UUID().uuidString.lowercased()
      try authority.withMutation { try W2Directory(scratch).write(file, Data()) }
      pending[id] = Pending(entry: entry, file: file, bytes: 0)
    }

    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await check()
      let id = pendingKey(entry)
      guard var value = pending[id], value.entry == entry, catalog?.entries[entry.recordId] == entry,
        offset.value == value.bytes, Int64(bytes.count) <= entry.rawBytes.value - value.bytes,
        try await disposition(entry) == .required else { throw ArrivalFailure.invalidLayout }
      try authority.withMutation { try W2Directory(scratch).append(value.file, bytes) }
      value.bytes += Int64(bytes.count)
      pending[id] = value
    }

    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await check()
      let pendingId = pendingKey(entry)
      guard let staged = pending[pendingId], staged.entry == entry, staged.bytes == entry.rawBytes.value,
        let catalog, catalog.entries[entry.recordId] == entry, let code,
        try await disposition(entry) == .required else { throw ArrivalReceiveFailure.unknownIndex }
      let capture = try BackendArrivalW2Code.decode(W2Directory(scratch).read(staged.file), entry: entry)
      let key = try self.key(entry)
      let inventory = try await ArrivalRepositoryScanTask.$current.withValue(scanScope) { try await owners.inventory() }
      guard inventory.complete, let registered = inventory.roots.first(where: { $0.projectId == key.projectId && $0.rootId == key.rootId }) else {
        throw ArrivalReceiveFailure.incompleteScan
      }
      let destination = try await owners.projectPath(capture.facts.path)
      try await check()
      incoming[key] = .init(source: .init(key: key, discovery: .init(commonGitDirectory: destination.appendingPathComponent(".git"), worktrees: [destination])),
        root: registered, name: registered.projectName + " / " + destination.lastPathComponent)
      let name = try await owners.authorName(entry.originDeviceId)
      try await check()
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BackendArrivalCodeFailure.invalidSnapshot }
      let ready = BackendArrivalCode.Ready(account: services.account.subject, generation: catalog.generation,
        targetRoot: catalog.root, originDeviceId: entry.originDeviceId, originDeviceName: name, capture: capture)
      if let receipt = completed[pendingKey(entry)] {
        try await abandon(entry: entry)
        return receipt
      }
      let waiterId = UUID()
      let receipt: ArrivalPlacementReceipt = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
          waiters[waiterId] = Waiter(entry: entry, generation: ready.generation, targetRoot: ready.targetRoot, continuation: continuation)
          enqueuers[waiterId] = Task { [weak self] in
            do { try await code.restoreReady(ready) }
            catch { await self?.finish(waiterId, result: .failure(error)) }
          }
        }
      } onCancel: { [weak self] in Task { await self?.finish(waiterId, result: .failure(CancellationError())) } }
      try await abandon(entry: entry)
      return receipt
    }

    public func abandon(entry: ArrivalEntry) async throws {
      if let value = pending.removeValue(forKey: pendingKey(entry)) { try W2Directory(scratch).remove(value.file) }
    }

    private func restorePorts(_ ready: BackendArrivalCode.Ready) async throws -> ArrivalGitRestorePorts {
      try await check()
      guard let catalog, catalog.generation == ready.generation, catalog.root == ready.targetRoot,
        let entry = catalog.entries[BackendArrivalW2Code.recordId(repoId: ready.key.repoId)], entry.versionId == ready.capture.facts.snapshotId,
        try await disposition(entry) == .required else { throw ArrivalReceiveFailure.unknownIndex }
      // Ports.native runs this complete transaction inside the existing writer's lease.
      // Owner callbacks retain their own atomic lifetime checks at the final mutation.
      return .init(git: W2RestoreGit(base: ArrivalGitRestoreNativeGit(scratch: scratch), scope: scanScope, check: { [weak self] in
        guard let self else { throw CancellationError() }; try await self.checkReady(ready)
      }), read: { [weak self] file, offset, maximum in
        guard let self else { throw CancellationError() }
        return try await self.readCurrent(file, offset: offset, maximum: maximum, ready: ready, entry: entry)
      }, project: { [weak self] path in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        return try await self.projectRegistered(path, ready: ready)
      }, cloneObjects: { [weak self] remote, destination, format in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        try await self.owners.cloneObjects(remote, destination, format)
        try await self.checkReady(ready)
      }, submodule: { [weak self] child, destination in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        try await self.owners.submodule(child, destination)
        try await self.checkReady(ready)
      }, normalizedTime: { [weak self] time, device in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        return try await self.owners.normalizedTime(time, device)
      }, localVersion: { [weak self] path in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        return try await self.owners.localVersion(path)
      }, retainConflict: { [weak self] conflict in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        try await self.owners.retainConflict(conflict)
        try await self.checkReady(ready)
      }, offer: { [weak self] result in
        guard let self else { throw CancellationError() }
        try await self.checkReady(ready)
        try await self.owners.offer(result)
        try await self.checkReady(ready)
      }, checkpoint: { [weak self] _ in
        guard let self else { throw CancellationError() }; try await self.checkReady(ready)
      }, verifiedSubmodule: { request in
        guard let session = BackendArrivalVerifiedChildRepository.Session.current else {
          throw BackendArrivalVerifiedChildRepository.Failure.unreserved
        }
        return try await session.restoreChild(request, parent: entry.recordId)
      }, verifiedSubmoduleReadback: { request in
        guard let session = BackendArrivalVerifiedChildRepository.Session.current else {
          throw BackendArrivalVerifiedChildRepository.Failure.unreserved
        }
        try await session.check()
        try session.authority.check()
        return try await BackendArrivalVerifiedChildRepository.childReadback(request, parent: entry.recordId,
          plan: session.plan, ports: session.ports)
      }, incomingVersion: owners.incomingVersion)
    }

    private func projectRegistered(_ path: PortablePath, ready: BackendArrivalCode.Ready) async throws -> URL {
      try path.validate()
      guard path.anchor == .project else { throw ArrivalRepositoryFailure.unsafePath }
      if let scope = BackendArrivalSourceBatch.retryScope {
        guard let repository = incoming[ready.key] ?? repositories[ready.key],
          repository.root.projectId == path.projectId, repository.root.rootId == path.rootId else {
          throw ArrivalPathFailure.unknownRoot
        }
        try Self.require(scope, account: services.account.subject, repository: repository.source)
      } else {
        let inventory = try await ArrivalRepositoryScanTask.$current.withValue(scanScope) { try await owners.inventory() }
        guard inventory.complete, inventory.roots.contains(where: { $0.projectId == path.projectId && $0.rootId == path.rootId }) else {
          throw ArrivalPathFailure.unknownRoot
        }
      }
      let destination = try await owners.projectPath(path)
      if let scope = BackendArrivalSourceBatch.retryScope {
        try scope.requireOwner(subject: services.account.subject, project: path.projectId, folder: destination.path)
      }
      try await checkReady(ready)
      return destination
    }

    private func checkReady(_ ready: BackendArrivalCode.Ready) async throws {
      try await check()
      guard let catalog, catalog.generation == ready.generation, catalog.root == ready.targetRoot,
        let entry = catalog.entries[BackendArrivalW2Code.recordId(repoId: ready.key.repoId)],
        entry.versionId == ready.capture.facts.snapshotId, entry.originDeviceId == ready.originDeviceId else {
        throw ArrivalReceiveFailure.unknownIndex
      }
      let disposition = try await owners.disposition(ready.key)
      guard disposition == .required else { throw BackendArrivalCodeFailure.excluded(disposition) }
      try await check()
      guard self.catalog?.generation == ready.generation, self.catalog?.root == ready.targetRoot,
        self.catalog?.entries[entry.recordId] == entry else { throw ArrivalReceiveFailure.unknownIndex }
    }

    private func readCurrent(_ file: ArrivalGitCaptureFile, offset: Int64, maximum: Int,
      ready: BackendArrivalCode.Ready, entry: ArrivalEntry) async throws -> Data {
      try await check()
      guard let catalog, catalog.generation == ready.generation, catalog.root == ready.targetRoot,
        catalog.entries[entry.recordId] == entry, ready.capture.files.contains(file) else { throw ArrivalReceiveFailure.unknownIndex }
      if let working = ready.capture.facts.worktrees.flatMap(\.files).first(where: { $0.recordId == file.entryId }),
        let disposition = owners.fileDisposition, try disposition(working.path) != .required {
        throw BackendArrivalCodeFailure.unavailable
      }
      return try await BackendArrivalW2Code.read(file: file, offset: offset, maximum: maximum,
        account: services.account.subject, projectId: ready.key.projectId, epoch: entry.keyEpoch,
        members: catalog.members, parts: services.parts, root: services.root,
        check: { [weak self] in guard let self else { throw CancellationError() }; try await self.checkReady(ready) })
    }

    private func restoreJournal() async throws -> CloudArrivalGitRestoreJournal {
      try await check()
      try authority.withMutation { try W2Directory(scratch).ensure("restore") }
      return .init(directory: scratch.appendingPathComponent("restore", isDirectory: true))
    }

    private func progress(_ status: BackendArrivalCode.Status) async {
      do { try await check() }
      catch {
        for id in Array(waiters.keys) { finish(id, result: .failure(CancellationError())) }
        return
      }
      if status.direction == .download {
        if status.phase == .restored, let snapshot = status.snapshotId,
          let publication = status.publication, let catalog,
          publication.generation == catalog.generation, publication.targetRoot == catalog.root,
          let entry = catalog.entries[BackendArrivalW2Code.recordId(repoId: status.key.repoId)], entry.versionId == snapshot {
          completed[pendingKey(entry)] = .init(recordId: entry.recordId, versionId: entry.versionId,
            rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
        }
        let selected = waiters.filter { (try? key($0.value.entry)) == status.key }
        for (id, waiter) in selected {
          if status.phase == .restored, status.snapshotId == waiter.entry.versionId,
            status.publication?.generation == waiter.generation, status.publication?.targetRoot == waiter.targetRoot {
            finish(id, result: .success(.init(recordId: waiter.entry.recordId, versionId: waiter.entry.versionId,
              rawSha256: waiter.entry.rawSha256, normalizedSha256: waiter.entry.normalizedSha256)))
          } else if status.phase == .waiting {
            finish(id, result: .failure(ArrivalReceiveFailure.ownerBusy))
          }
        }
      }
      await owners.progress(status)
    }

    private func finish(_ id: UUID, result: Result<ArrivalPlacementReceipt, Error>) {
      enqueuers.removeValue(forKey: id)?.cancel()
      guard let waiter = waiters.removeValue(forKey: id) else { return }
      if case .success(let receipt) = result { completed[pendingKey(waiter.entry)] = receipt }
      waiter.continuation.resume(with: result)
    }

    private func pendingKey(_ entry: ArrivalEntry) -> String { entry.recordId + "\n" + entry.versionId }

    private nonisolated func guardedManual() -> BackendArrivalComposition.ManualAccess {
      .init(owners: { [self] in try await manualOwners() },
        contents: { [self] in try await manualContents() },
        open: { [self] id, version in try await manualOpen(id, version: version) },
        useVersion: { [self] id, version in try await manualUse(id, version: version) })
    }
    private func manualOwners() async throws -> [String: any CloudDeleteOwning] {
      try await check()
      let value = try await owners.manual.owners()
      try await check()
      return value
    }
    private func manualContents() async throws -> [BackendCloudContents.Item] {
      try await check()
      let value = try await owners.manual.contents()
      try await check()
      return value
    }
    private func manualOpen(_ id: String, version: String?) async throws -> Data? {
      try await check()
      let value = try await owners.manual.open(id, version)
      try await check()
      return value
    }
    private func manualUse(_ id: String, version: String) async throws {
      try await check()
      try await CloudArrivalWriteLifetime.$current.withValue(services.lifetime) {
        try await owners.manual.useVersion(id, version)
      }
      try await check()
    }

    public nonisolated func toolPorts(access: BackendDeckToolsAppAccess) -> BackendArrivalCodeTools.Ports {
      .init(scope: { [self] context, arguments in try await scope(context, arguments: arguments, access: access) },
        read: { [self] context, scope in try await toolRead(context, scope: scope, access: access) },
        action: { [self] context, scope, action in try await toolAction(context, scope: scope, action: action, access: access) })
    }

    private func scope(_ context: BackendMCPCallContext, arguments: NativeRPCValue,
      access: BackendDeckToolsAppAccess) async throws -> BackendArrivalCodeTools.Scope {
      try await check()
      if context.cancellation.isCancelled { throw CancellationError() }
      _ = try await access.caller(context)
      let original = try await owners.callerScope?(context)
      if let original {
        guard original.subject == services.account.subject else { throw ArrivalFailure.identityMismatch }
        try original.withCurrentGrant {}
      }
      let grant = try await owners.grantRevision(context)
      guard !grant.isEmpty else { throw BackendArrivalCodeFailure.unavailable }
      var keys: Set<BackendArrivalCode.Key> = []
      for repository in incoming.merging(repositories, uniquingKeysWith: { _, local in local }).values {
        if let project = arguments["project"].string, repository.root.projectName != project { continue }
        if let name = arguments["repository"].string, repository.name != name { continue }
        guard let root = repository.source.discovery.worktrees.first else { continue }
        do {
          if let original { try Self.require(original, account: services.account.subject, repository: repository.source) }
          let folder = try await access.knownFolder(context, root.path)
          guard URL(fileURLWithPath: folder).standardizedFileURL == root.standardizedFileURL else { continue }
          keys.insert(repository.source.key)
        } catch let error as NativeRPCError where error.code == "not-granted" || error.code == "access-denied" || error.code == "not-permitted" {
          continue
        }
      }
      try await check()
      guard try await owners.grantRevision(context) == grant else {
        throw NativeRPCError(code: "scope-changed", message: "Code arrival access changed.")
      }
      return .init(account: services.account.subject, keys: keys, revision: revision + ":" + grant, original: original)
    }

    private func validateScope(_ context: BackendMCPCallContext, scope: BackendArrivalCodeTools.Scope,
      access: BackendDeckToolsAppAccess) async throws {
      let current = try await self.scope(context, arguments: .object([]), access: access)
      if let original = scope.original {
        guard let fresh = current.original else { throw BackendArrivalCodeFailure.unavailable }
        try original.requireSame(fresh)
        try original.withCurrentGrant {}
      } else if current.original != nil { throw BackendArrivalCodeFailure.unavailable }
      guard current.account == scope.account, current.revision == scope.revision, scope.keys.isSubset(of: current.keys) else {
        throw NativeRPCError(code: "scope-changed", message: "Code arrival access changed.")
      }
    }

    private func toolRead(_ context: BackendMCPCallContext, scope: BackendArrivalCodeTools.Scope,
      access: BackendDeckToolsAppAccess) async throws -> [BackendArrivalCodeTools.Row] {
      try await validateScope(context, scope: scope, access: access)
      guard let code else { throw BackendArrivalCodeFailure.detached }
      let statuses = await code.status()
      try await validateScope(context, scope: scope, access: access)
      return statuses.compactMap { status in
        guard scope.keys.contains(status.key), let repository = repositories[status.key] ?? incoming[status.key] else { return nil }
        return .init(key: status.key, name: repository.name, status: status)
      }
    }

    private func toolAction(_ context: BackendMCPCallContext, scope: BackendArrivalCodeTools.Scope,
      action: BackendArrivalCodeTools.Action, access: BackendDeckToolsAppAccess) async throws {
      try await validateScope(context, scope: scope, access: access)
      guard scope.keys.count == 1, let key = scope.keys.first, let code else { throw BackendArrivalCodeFailure.detached }
      let restoreOnly: Bool
      switch action { case .retry: restoreOnly = false; case .restore: restoreOnly = true }
      guard let original = scope.original else { throw BackendArrivalCodeFailure.unavailable }
      if original.isRestricted {
        try await code.retry(key, scope: original, restoreOnly: restoreOnly)
      } else {
        // Unrestricted calls keep the existing lifecycle replay, which revalidates each saved scope.
        try original.withCurrentGrant {}
        try await code.retry(key, restoreOnly: restoreOnly)
      }
      try await check()
    }

    private func actionFromPage(_ action: ArrivalPageAction, context: NativeRPCContext?) async throws -> Bool {
      guard case .retry(let kind, let project) = action, kind == "code" else { return false }
      guard let context else { throw BackendArrivalCodeFailure.unavailable }
      try BackendCompositionRoot.requireLocalUI(context)
      try await check()
      guard let code else { throw BackendArrivalCodeFailure.detached }
      for status in await code.status() where project == nil || status.key.projectId == project { try await code.retry(status.key) }
      return true
    }

    public func stop() async {
      guard !stopped else { return }
      stopped = true
      localLifetime.invalidate()
      catalogLifetime.invalidate()
      let observer = observer
      observer?.cancel()
      self.observer = nil
      let running = Array(work.values)
      for task in running { task.cancel() }
      let observation = observation
      self.observation = nil
      let coordinator = code
      code = nil
      await coordinator?.signOut()
      for id in Array(waiters.keys) { finish(id, result: .failure(CancellationError())) }
      for task in enqueuers.values { task.cancel() }
      enqueuers.removeAll()
      await observation?.cancel()
      // Borrowed writer callbacks can await their owner's work. Cancellation and the
      // retired lifetime fence them; only this attachment's native scan workers drain here.
      await scanScope.cancelAndDrain()
      await observer?.value
      repositories.removeAll()
      incoming.removeAll()
      sourceCuts.removeAll()
      catalog = nil
      // Incomplete scratch and durable ciphertext/journals remain retryable by this account.
      pending.removeAll()
      completed.removeAll()
      saved.removeAll()
    }

    private static func within(_ child: URL, _ root: URL) -> Bool {
      child.isFileURL && root.isFileURL && (child.standardizedFileURL == root.standardizedFileURL
        || child.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/"))
    }
  }
}

private struct W2ReadGit: ArrivalRepositoryGitPort {
  let base: any ArrivalRepositoryGitPort
  let scope: ArrivalRepositoryScanTask.Scope
  let check: @Sendable () async throws -> Void
  func run(at root: URL, arguments: [String]) async throws -> ArrivalRepositoryCommandResult {
    try await check()
    let answer = try await ArrivalRepositoryScanTask.$current.withValue(scope) {
      try await base.run(at: root, arguments: arguments)
    }
    try await check()
    return answer
  }
}

private struct W2ReadFiles: ArrivalRepositoryFilePort {
  let base: any ArrivalRepositoryFilePort
  let scope: ArrivalRepositoryScanTask.Scope
  func repositoryCandidates(in root: URL) async throws -> [URL] {
    try await ArrivalRepositoryScanTask.$current.withValue(scope) { try await base.repositoryCandidates(in: root) }
  }
  func fact(at path: URL) async throws -> ArrivalRepositoryFileFact? {
    try await ArrivalRepositoryScanTask.$current.withValue(scope) { try await base.fact(at: path) }
  }
  func lfsObjects(in root: URL) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    try await ArrivalRepositoryScanTask.$current.withValue(scope) { try await base.lfsObjects(in: root) }
  }
}

private struct W2CaptureGit: ArrivalGitCaptureGitPort {
  let base: any ArrivalGitCaptureGitPort
  let scope: ArrivalRepositoryScanTask.Scope
  let check: @Sendable () async throws -> Void
  private func worker<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let original = BackendArrivalSourceBatch.retryScope
    let authority = BackendArrivalCode.operationAuthority
    return try await ArrivalRepositoryScanTask.$current.withValue(scope) {
      try await ArrivalRepositoryScanTask.run {
        try await BackendArrivalSourceBatch.$retryScope.withValue(original) {
          try await BackendArrivalCode.$operationAuthority.withValue(authority) {
            try await check()
            let value = try await operation()
            try await check()
            return value
          }
        }
      }
    }
  }
  func pack(at root: URL, roots: [String], prerequisites: [String], output: URL) async throws {
    try await worker { try await base.pack(at: root, roots: roots, prerequisites: prerequisites, output: output) }
  }
  func lfsPointers(at root: URL, roots: [String]) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    try await worker { try await base.lfsPointers(at: root, roots: roots) }
  }
}

private struct W2RestoreGit: ArrivalGitRestoreGitPort {
  let base: any ArrivalGitRestoreGitPort
  let scope: ArrivalRepositoryScanTask.Scope
  let check: @Sendable () async throws -> Void
  private func worker<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let authority = ArrivalGitRestoreAuthority.current
    let lifetime = CloudArrivalWriteLifetime.current
    let original = BackendArrivalSourceBatch.retryScope
    let operationAuthority = BackendArrivalCode.operationAuthority
    return try await ArrivalRepositoryScanTask.$current.withValue(scope) {
      try await ArrivalRepositoryScanTask.run {
        try await BackendArrivalSourceBatch.$retryScope.withValue(original) {
          try await BackendArrivalCode.$operationAuthority.withValue(operationAuthority) {
            try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
              try await ArrivalGitRestoreAuthority.$current.withValue(authority) {
                try await check()
                let value = try await operation()
                try await check()
                return value
              }
            }
          }
        }
      }
    }
  }
  func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult {
    try await worker { try await base.run(at: root, gitDirectory: gitDirectory, arguments: arguments, input: input) }
  }
  func importPack(at root: URL, pack: URL) async throws {
    try await worker { try await base.importPack(at: root, pack: pack) }
  }
  func exportObjects(at root: URL, roots: [String], output: URL) async throws {
    try await worker { try await base.exportObjects(at: root, roots: roots, output: output) }
  }
}

/// Descriptor-relative scratch access. Existing parents and new children never follow symlinks.
private final class W2Directory {
  let fd: Int32
  init(_ url: URL) throws {
    guard url.isFileURL, url.path.hasPrefix("/") else { throw ArrivalRepositoryFailure.unsafePath }
    var current = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard current >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    do {
      for part in ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init) {
        guard PortablePath.validSegment(part) else { throw ArrivalRepositoryFailure.unsafePath }
        let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw ArrivalRepositoryFailure.unsafePath }
        close(current)
        current = next
      }
      fd = current
    } catch { close(current); throw error }
  }
  deinit { close(fd) }
  private func name(_ name: String) throws {
    guard !name.isEmpty, !name.contains("/"), !name.contains("\0"), name != ".", name != ".." else {
      throw ArrivalRepositoryFailure.unsafePath
    }
  }
  func ensure(_ name: String) throws {
    try self.name(name)
    if mkdirat(fd, name, 0o700) != 0, errno != EEXIST { throw ArrivalRepositoryFailure.unavailable }
    let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard child >= 0 else { throw ArrivalRepositoryFailure.unsafePath }
    close(child)
    guard fsync(fd) == 0 else { throw ArrivalRepositoryFailure.unavailable }
  }
  func names() throws -> [String] {
    let copy = dup(fd)
    guard copy >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    guard let stream = fdopendir(copy) else { close(copy); throw ArrivalRepositoryFailure.unavailable }
    defer { closedir(stream) }
    rewinddir(stream)
    var names: [String] = []
    errno = 0
    while let entry = readdir(stream) {
      var raw = entry.pointee.d_name
      let capacity = MemoryLayout.size(ofValue: raw)
      let value = withUnsafePointer(to: &raw) {
        $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
      }
      if value != "." && value != ".." { names.append(value) }
      errno = 0
    }
    guard errno == 0 else { throw ArrivalRepositoryFailure.unavailable }
    return names.sorted()
  }
  func read(_ name: String) throws -> Data {
    try self.name(name)
    let file = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
    return try FileHandle(fileDescriptor: file, closeOnDealloc: false).readToEnd() ?? Data()
  }
  func write(_ name: String, _ bytes: Data) throws {
    try self.name(name)
    let temporary = "write-" + UUID().uuidString.lowercased()
    let file = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(file); unlinkat(fd, temporary, 0) }
    try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: bytes)
    guard fsync(file) == 0, renameat(fd, temporary, fd, name) == 0, fsync(fd) == 0 else {
      throw ArrivalRepositoryFailure.unavailable
    }
  }
  func append(_ name: String, _ bytes: Data) throws {
    try self.name(name)
    let file = openat(fd, name, O_WRONLY | O_APPEND | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
    try FileHandle(fileDescriptor: file, closeOnDealloc: false).write(contentsOf: bytes)
    guard fsync(file) == 0 else { throw ArrivalRepositoryFailure.unavailable }
  }
  func remove(_ name: String) throws {
    try self.name(name)
    guard unlinkat(fd, name, 0) == 0 || errno == ENOENT else { throw ArrivalRepositoryFailure.unavailable }
  }
}
