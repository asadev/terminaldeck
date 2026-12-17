import Foundation
import TerminalDeckNativeCore

public struct BackendCloudConversationContinueRequest: Sendable {
  public let manifestID: String
  public let conversationID: String
  public let projectID: String
  public let rootID: String
  public let provider: CloudConversationProvider
  public let oldPath: String
  public let newPath: String
  public let expectedGeneration: CloudSequence
  /// Continuing a superseded version leaves out later turns; it needs this explicit choice.
  public let allowOlderVersion: Bool
  public init(manifestID: String, conversationID: String, projectID: String, rootID: String, provider: CloudConversationProvider,
              oldPath: String, newPath: String, expectedGeneration: CloudSequence, allowOlderVersion: Bool = false) {
    self.manifestID = manifestID; self.conversationID = conversationID; self.projectID = projectID; self.rootID = rootID
    self.provider = provider; self.oldPath = oldPath; self.newPath = newPath; self.expectedGeneration = expectedGeneration
    self.allowOlderVersion = allowOlderVersion
  }
}
public struct BackendCloudConversationLaunchReceipt: Sendable {
  public let conversationID: String
  public let sessionID: String
  public let resumed: Bool
  public init(conversationID: String, sessionID: String, resumed: Bool) {
    self.conversationID = conversationID; self.sessionID = sessionID; self.resumed = resumed
  }
}
public struct BackendCloudConversationContinueReceipt: Sendable {
  public let launch: BackendCloudConversationLaunchReceipt
  public let lease: BackendCloudConversationLeaseHolder
  public let projectedFile: BackendCloudConversationProjectedFile
}

/// Holds one conversation lease for the life of the continued session: renews every 25 s (spec: at most 30 s),
/// releases when the session ends. A failed renewal is recorded; the running session is never stopped by it.
public actor BackendCloudConversationLeaseHolder {
  public static let renewSeconds = 25
  public private(set) var lease: CloudLease
  public private(set) var renewals = 0
  public private(set) var lost = false
  public private(set) var released = false
  private let deviceID: String
  private let acquire: @Sendable (CloudLeaseRequest) async throws -> CloudLease
  private let release: @Sendable (CloudLease) async throws -> Void
  private let sleep: @Sendable (Int) async throws -> Void
  private let now: @Sendable () -> Int64
  private var loop: Task<Void, Never>?
  private var watcher: Task<Void, Never>?
  init(lease: CloudLease, deviceID: String, acquire: @escaping @Sendable (CloudLeaseRequest) async throws -> CloudLease,
       release: @escaping @Sendable (CloudLease) async throws -> Void, sleep: @escaping @Sendable (Int) async throws -> Void,
       now: @escaping @Sendable () -> Int64) {
    self.lease = lease; self.deviceID = deviceID; self.acquire = acquire; self.release = release; self.sleep = sleep; self.now = now
  }
  func start(sessionEnded: @escaping @Sendable () async -> Void) {
    guard loop == nil, !released else { return }
    let sleep = self.sleep, interval = Self.renewSeconds
    // Both tasks hold the holder until the session ends, so dropping the receipt cannot end the renewals early.
    loop = Task {
      while !Task.isCancelled {
        do { try await sleep(interval) } catch { return }
        guard !Task.isCancelled else { return }
        let renewed = await self.renew()
        if !renewed { return }
      }
    }
    watcher = Task {
      await sessionEnded()
      await self.stop()
    }
  }
  /// Same call as the first take, with the current generation, while the session actually runs.
  func renew() async -> Bool {
    guard !released, !lost else { return false }
    do {
      let next = try await acquire(.init(resourceId: lease.resourceId, expectedGeneration: lease.generation, ttlSeconds: 60))
      // The session ended while this renewal was in flight: give back what was just taken.
      if released { if next.deviceId == deviceID { try? await release(next) }; return false }
      guard next.resourceId == lease.resourceId, next.deviceId == deviceID, next.until > now(),
        next.generation >= lease.generation else { lost = true; return false }
      lease = next; renewals += 1
      return true
    } catch { lost = true; return false }
  }
  public func stop() async {
    guard !released else { return }
    released = true
    loop?.cancel(); loop = nil; watcher = nil
    try? await release(lease)
  }
}

/// A supplies the existing resolver/launcher and SYNC's lease port. No network or process is constructed here.
public actor BackendCloudConversationContinue {
  public struct Ports: Sendable {
    public let context: @Sendable (String) async throws -> CloudContextReady
    public let checkMappingAndProvider: @Sendable (BackendCloudConversationContinueRequest) async throws -> Void
    public let acquire: @Sendable (CloudLeaseRequest) async throws -> CloudLease
    public let release: @Sendable (CloudLease) async throws -> Void
    /// Starts the provider in the projected private home through the existing launcher; returns its session id.
    public let launchFile: @Sendable (BackendCreateSessionInput, BackendCloudConversationProjectedFile) async throws -> BackendCloudConversationLaunchReceipt
    /// Returns when that session has ended. Required: without a renewal owner nothing is launched.
    public let sessionEnded: @Sendable (String) async -> Void
    public let sleep: @Sendable (Int) async throws -> Void
    public init(context: @escaping @Sendable (String) async throws -> CloudContextReady,
                checkMappingAndProvider: @escaping @Sendable (BackendCloudConversationContinueRequest) async throws -> Void,
                acquire: @escaping @Sendable (CloudLeaseRequest) async throws -> CloudLease,
                release: @escaping @Sendable (CloudLease) async throws -> Void,
                launchFile: @escaping @Sendable (BackendCreateSessionInput, BackendCloudConversationProjectedFile) async throws -> BackendCloudConversationLaunchReceipt,
                sessionEnded: @escaping @Sendable (String) async -> Void,
                sleep: @escaping @Sendable (Int) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0) * 1_000_000_000) }) {
      self.context = context; self.checkMappingAndProvider = checkMappingAndProvider; self.acquire = acquire; self.release = release
      self.launchFile = launchFile; self.sessionEnded = sessionEnded; self.sleep = sleep
    }
  }
  private let archive: BackendCloudConversationArchive
  private let branches: BackendCloudConversationBranches
  private let ports: Ports
  private let deviceID: String
  private let now: @Sendable () -> Int64
  private var active = Set<String>()
  public init(archive: BackendCloudConversationArchive, branches: BackendCloudConversationBranches, ports: Ports, deviceID: String,
              now: @escaping @Sendable () -> Int64 = { CloudSyncBytes.now() }) {
    self.archive = archive; self.branches = branches; self.ports = ports; self.deviceID = deviceID; self.now = now
  }
  public func explicitlyContinue(_ request: BackendCloudConversationContinueRequest) async throws -> BackendCloudConversationContinueReceipt {
    try Task.checkCancellation()
    let resource = "conversation:" + request.provider.rawValue + ":" + request.conversationID
    guard active.insert(resource).inserted else { throw CloudFailure.versionChanged }
    defer { active.remove(resource) }
    let context = try await ports.context(request.projectID)
    guard context.projectId == request.projectID, context.verified, context.sourceCounts.blocked == 0, context.missingSources.isEmpty else { throw CloudFailure.unavailable }
    try await ports.checkMappingAndProvider(request)
    let metadata = try await archive.metadata(manifestID: request.manifestID)
    guard metadata.payload.raw["provider"].string == request.provider.rawValue else { throw CloudFailure.invalidRequest }
    // Only the current version, unless an older one was chosen explicitly.
    let heads = try await archive.heads(fileID: metadata.entityId)
    if !request.allowOlderVersion { guard heads.map(\.opId) == [request.manifestID] else { throw CloudFailure.versionChanged } }
    if request.provider == .claude {
      guard let relative = metadata.payload.raw["relativePath"].string,
        URL(fileURLWithPath: relative).lastPathComponent == request.conversationID + ".jsonl" else { throw CloudFailure.unsupportedFormat }
    }
    let projected = try await BackendCloudConversationProjectionWriter.project(archive: archive, manifestID: request.manifestID,
      provider: request.provider, conversationID: request.conversationID, projectID: request.projectID, rootID: request.rootID,
      oldPath: request.oldPath, newPath: request.newPath, stagingDirectory: branches.directory)
    // Registered before launch: turns made from now on are in an approved, uploaded home with their branch link.
    try await branches.register(branchID: projected.branchID, provider: request.provider, providerHome: projected.providerHome,
      branch: .init(parentManifest: request.manifestID, conversationId: request.conversationID, deviceId: deviceID))
    try Task.checkCancellation()
    let lease = try await ports.acquire(.init(resourceId: resource, expectedGeneration: request.expectedGeneration, ttlSeconds: 60))
    let holder = BackendCloudConversationLeaseHolder(lease: lease, deviceID: deviceID, acquire: ports.acquire, release: ports.release,
      sleep: ports.sleep, now: now)
    do {
      guard lease.resourceId == resource, lease.deviceId == deviceID, lease.until > now(),
        lease.generation > request.expectedGeneration else { throw CloudFailure.versionChanged }
      var input = BackendCreateSessionInput(cwd: request.newPath, provider: request.provider.rawValue)
      input.projectId = request.projectID; input.resume = true; input.resumeConversationId = request.conversationID
      input.forkSession = false; input.pickConversation = false
      input.cloudContinue = .continuing
      try Task.checkCancellation()
      let launched = try await ports.launchFile(input, projected)
      guard launched.resumed, launched.conversationID == request.conversationID, !launched.sessionID.isEmpty else { throw CloudFailure.unsupportedFormat }
      let ended = ports.sessionEnded, session = launched.sessionID
      await holder.start(sessionEnded: { await ended(session) })
      return .init(launch: launched, lease: holder, projectedFile: projected)
    } catch {
      // Never release a lease this device does not hold.
      if lease.deviceId == deviceID, lease.resourceId == resource { await holder.stop() }
      throw error
    }
  }
}

/// Arrival's adapter to the retained native writer. This object owns transfer handles only;
/// originals, home identities, pending intents and resume links remain in their existing owners.
/// Unlike explicitlyContinue, none of these ports can launch a provider or send a prompt.
public actor BackendCloudConversationArrivalPlacement {
  public typealias Record = BackendArrivalChats.Record
  public typealias Association = BackendArrivalChatPaths.ResumeAssociation

  public struct State: Equatable, Sendable {
    public let identity: BackendArrivalChatPaths.HomeIdentity
    public let home: PortablePath
    public let branchHome: PortablePath
    public let branchId: String
    public let localHead: Record?
    /// The true writer's revision covers both destinations, local choices and marks.
    public let revision: String
    public let disposition: ArrivalLocalDisposition
    public init(identity: BackendArrivalChatPaths.HomeIdentity, home: PortablePath,
      branchHome: PortablePath, branchId: String, localHead: Record?, revision: String,
      disposition: ArrivalLocalDisposition) {
      self.identity = identity
      self.home = home
      self.branchHome = branchHome
      self.branchId = branchId
      self.localHead = localHead
      self.revision = revision
      self.disposition = disposition
    }
    public func check(_ record: Record, paths: BackendArrivalPaths) throws {
      try identity.check(record)
      try CloudArrivalWire.uuid(branchId)
      guard !revision.isEmpty, home != branchHome,
        try paths.project(home) != paths.project(branchHome) else { throw BackendArrivalChats.Failure.ownerConflict }
      if let localHead {
        try localHead.validate()
        try identity.check(localHead)
        guard localHead.recordId == record.recordId,
          localHead.conversationId == record.conversationId else { throw BackendArrivalChats.Failure.ownerConflict }
      }
    }
  }

  public struct Target: Sendable {
    public let state: State
    /// Must be the ordinary provider/home writer's binding, including host/session exclusion.
    /// Creating an Exclusion just for Arrival does not supply this capability.
    public let binding: BackendArrivalB1FileAuthority.Binding
    public init(state: State, binding: BackendArrivalB1FileAuthority.Binding) {
      self.state = state
      self.binding = binding
    }
  }

  /// An independently verified G05/G06 original with an immutable bounded view. The supplied
  /// close releases just this pin; it must not drain the account's shared content/stage owner.
  public final class Pin: Sendable {
    public let original: ArrivalPinnedRangeStage.Original
    public let raw: BackendArrivalChats.Raw
    private let release: Release
    private let active: CloudArrivalWriteLifetime
    private actor Release {
      let operation: @Sendable () async -> Void
      var pending: Task<Void, Never>?
      init(_ operation: @escaping @Sendable () async -> Void) { self.operation = operation }
      func close() async {
        if let pending { await pending.value; return }
        let operation = self.operation
        let task = Task { await operation() }
        pending = task
        await task.value
      }
    }
    public init(original: ArrivalPinnedRangeStage.Original, raw: BackendArrivalChats.Raw,
      close: @escaping @Sendable () async -> Void) {
      self.original = original
      let active = CloudArrivalWriteLifetime()
      self.active = active
      self.raw = .init(length: raw.length, read: { offset, maximum in
        try active.withMutation { try raw.read(offset, maximum) }
      }, unchanged: { try active.withMutation { try raw.unchanged() } })
      release = Release(close)
    }
    public func close() async {
      active.invalidate()
      await release.close()
    }
    public func check(_ record: Record) throws {
      let expected = Self.identity(record)
      guard original == expected, raw.length == record.byteLength, try raw.unchanged(),
        try BackendArrivalChatPaths.digest(length: raw.length, read: raw.read).sha256 == record.rawSha256,
        try raw.read(raw.length, 1).isEmpty, try raw.unchanged() else { throw BackendArrivalChats.Failure.ownerVerification }
    }
    public static func identity(_ record: Record) -> ArrivalPinnedRangeStage.Original {
      .init(sourceId: record.sourceId, originalId: record.versionId, rawBytes: record.byteLength,
        rawSha256: record.rawSha256, storageClass: .brain, keyEpoch: record.keyEpoch)
    }
  }

  public struct NativePorts: Sendable {
    public let archive: BackendCloudConversationArchive
    public let target: @Sendable (Record) async throws -> Target
    /// Runs only under G02's actual reservation/final synchronous commit. It must read the
    /// same native owner again, not echo the Target supplied to the asynchronous planner.
    public let current: @Sendable (Record) throws -> State
    /// Persist a recoverable intent in that native owner BEFORE rename. Replays must compare
    /// the complete association and expected revision; a conflicting pending intent refuses.
    public let prepare: @Sendable (Association, String) throws -> Void
    /// Finish the same native intent and persist its inert draft/resume association. A crash
    /// between rename and this call is recovered by that owner's existing pending transaction.
    public let associate: @Sendable (Association) throws -> Void
    public let association: @Sendable (String, String, PortablePath) throws -> Association?
    public let receive: @Sendable (Record, BackendArrivalOriginalContent, ArrivalPinnedRangeStage) async throws -> Pin
    public let localOriginal: @Sendable (Record) async throws -> Pin
    /// Cancellation/drain is scoped to this binding's native subscriptions, never sessions.
    public let stop: @Sendable () async -> Void
    public init(archive: BackendCloudConversationArchive,
      target: @escaping @Sendable (Record) async throws -> Target,
      current: @escaping @Sendable (Record) throws -> State,
      prepare: @escaping @Sendable (Association, String) throws -> Void,
      associate: @escaping @Sendable (Association) throws -> Void,
      association: @escaping @Sendable (String, String, PortablePath) throws -> Association?,
      receive: @escaping @Sendable (Record, BackendArrivalOriginalContent, ArrivalPinnedRangeStage) async throws -> Pin,
      localOriginal: @escaping @Sendable (Record) async throws -> Pin,
      stop: @escaping @Sendable () async -> Void) {
      self.archive = archive
      self.target = target
      self.current = current
      self.prepare = prepare
      self.associate = associate
      self.association = association
      self.receive = receive
      self.localOriginal = localOriginal
      self.stop = stop
    }
  }

  private struct Key: Hashable, Sendable {
    let record: String
    let version: String
    init(_ record: Record) { self.record = record.recordId; version = record.versionId }
  }
  private struct Received: Sendable {
    let record: Record
    let pin: Pin
  }
  private struct Planned: Sendable {
    let record: Record
    let target: Target
  }
  private struct Work: Sendable {
    let cancel: @Sendable () -> Void
    let drain: @Sendable () async -> Void
  }
  private let authority: BackendArrivalW4AI.Authority
  private let active = CloudArrivalWriteLifetime()
  private let paths: BackendArrivalPaths
  private let files: BackendArrivalB1FileAuthority
  private let retaining: @Sendable (Record, Pin) async throws -> Void
  private let receiving: @Sendable (Record) async throws -> Pin
  private let native: NativePorts
  private var received: [Key: Received] = [:]
  private var planned: [Key: Planned] = [:]
  private var retained = Set<Key>()
  private var work: [UUID: Work] = [:]
  private var stopping: Task<Void, Never>?

  public init(authority: BackendArrivalW4AI.Authority, paths: BackendArrivalPaths,
    files: BackendArrivalB1FileAuthority, content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage,
    keeper: any BackendArrivalRawChatKeeping, native: NativePorts) throws {
    guard CloudSyncBytes.hash(Data(authority.subject.utf8)) == native.archive.subjectHash else {
      throw ArrivalFailure.identityMismatch
    }
    self.authority = authority
    self.paths = paths
    self.files = files
    self.native = native
    receiving = { record in try await native.receive(record, content, stage) }
    retaining = { record, pin in
      try pin.check(record)
      let entry = try record.entry()
      let original = try await content.retain(entry: entry, read: { offset, maximum in try pin.raw.read(offset, maximum) })
      guard original == pin.original else { throw BackendArrivalChats.Failure.ownerVerification }
      try await keeper.retainOriginal(entry, original: original)
    }
  }

  /// The retained graph can bind its custody transaction directly. This constructor does not
  /// install a supplier, create an archive or weaken any final writer/reservation checks.
  init(authority: BackendArrivalW4AI.Authority, paths: BackendArrivalPaths,
    files: BackendArrivalB1FileAuthority, native: NativePorts,
    receiving: @escaping @Sendable (Record) async throws -> Pin,
    retaining: @escaping @Sendable (Record, Pin) async throws -> Void) throws {
    guard CloudSyncBytes.hash(Data(authority.subject.utf8)) == native.archive.subjectHash else {
      throw ArrivalFailure.identityMismatch
    }
    self.authority = authority
    self.paths = paths
    self.files = files
    self.native = native
    self.receiving = receiving
    self.retaining = retaining
  }

  public nonisolated func ports() -> BackendArrivalChats.PlacePorts {
    .init(paths: paths, disposition: { try await self.target($0).disposition },
      target: { record in
        let state = try await self.target(record)
        return .init(home: state.home, branchHome: state.branchHome,
          localHead: state.localHead, revision: state.revision)
      }, raw: { try await self.raw($0) }, retain: { try await self.retain($0) },
      commit: { try await self.commit($0) }, readBack: { try await self.readBack($0) })
  }

  private func check() async throws {
    try active.check()
    try await authority.check()
    try active.check()
  }
  private func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await check()
    let id = UUID()
    let task = Task { try await operation() }
    work[id] = .init(cancel: { task.cancel() }, drain: { _ = await task.result })
    defer { work[id] = nil }
    return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
  }

  private func target(_ record: Record) async throws -> State {
    try record.validate()
    try await check()
    let target = try await run { [native] in try await native.target(record) }
    try await check()
    try target.state.check(record, paths: paths)
    guard target.binding.account === authority.lifetime else { throw ArrivalFailure.identityMismatch }
    // Both roots must be reserved even if only one will receive bytes. A branch is not an
    // escape from an active ordinary target or a lasting local mark on that conversation.
    for home in [target.state.home, target.state.branchHome] {
      let destination = URL(fileURLWithPath: try paths.project(home)).standardizedFileURL.path
      guard target.binding.roots.contains(where: {
        let root = $0.standardizedFileURL.path
        return destination == root || destination.hasPrefix(root + "/")
      }) else { throw BackendArrivalChats.Failure.ownerConflict }
    }
    try files.registerArrivalOwner(sourceId: record.sourceId, binding: target.binding)
    planned[Key(record)] = .init(record: record, target: target)
    return target.state
  }

  private func raw(_ record: Record) async throws -> BackendArrivalChats.ReceivePorts {
    try record.validate()
    try await check()
    let key = Key(record)
    if let old = received[key] {
      guard old.record == record else { throw BackendArrivalChats.Failure.ownerConflict }
      return receivePorts(old)
    }
    let pin = try await run { [receiving, active, authority] in
      let pin = try await receiving(record)
      do {
        try await authority.check()
        try active.check()
        try authority.checkSynchronous()
        try pin.check(record)
        return pin
      } catch { await pin.close(); throw error }
    }
    do {
      try active.check()
      try authority.checkSynchronous()
      // A concurrent retry may have installed the same original while receive was suspended.
      if let old = received[key] {
        await pin.close()
        guard old.record == record else { throw BackendArrivalChats.Failure.ownerConflict }
        return receivePorts(old)
      }
      let value = Received(record: record, pin: pin)
      received[key] = value
      return receivePorts(value)
    } catch { await pin.close(); throw error }
  }

  private func receivePorts(_ value: Received) -> BackendArrivalChats.ReceivePorts {
    let raw = value.pin.raw, record = value.record, active = active, authority = authority
    let read: @Sendable (Int64, Int) throws -> Data = { offset, maximum in
      try active.check()
      try authority.checkSynchronous()
      guard offset >= 0, offset <= raw.length, maximum > 0,
        maximum <= BackendArrivalChatPaths.bufferBytes, try raw.unchanged() else { throw BackendArrivalChats.Failure.invalidRange }
      let count = Int(min(Int64(maximum), raw.length - offset))
      let bytes = try raw.read(offset, count)
      guard bytes.count == count, try raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
      return bytes
    }
    // receive() can reuse already verified, durably pinned originals. Its repair callback may
    // only confirm the immutable bytes here; it cannot mutate the archive or invent a cache.
    return .init(read: read, write: { offset, bytes in
      guard !bytes.isEmpty, bytes.count <= BackendArrivalChatPaths.bufferBytes,
        try read(offset, bytes.count) == bytes else { throw BackendArrivalChats.Failure.ownerVerification }
    }, fetch: { range in
      guard record.ranges.contains(range) else { throw BackendArrivalChats.Failure.invalidRange }
      var result = Data()
      var offset = range.offset
      while result.count < range.length {
        let bytes = try read(offset, min(BackendArrivalChatPaths.bufferBytes, range.length - result.count))
        guard !bytes.isEmpty else { throw BackendArrivalChats.Failure.invalidRange }
        result.append(bytes)
        offset += Int64(bytes.count)
      }
      guard CloudSyncBytes.hash(result) == range.sha256 else { throw BackendArrivalChats.Failure.ownerVerification }
      return result
    })
  }

  private func retain(_ record: Record) async throws {
    guard let value = received[Key(record)], value.record == record else { throw BackendArrivalChats.Failure.ownerConflict }
    try await retain(record, pin: value.pin)
    retained.insert(Key(record))
  }
  private func retain(_ record: Record, pin: Pin) async throws {
    try await run { [retaining] in
      try pin.check(record)
      try await retaining(record, pin)
    }
    try await check()
  }

  private func commit(_ plan: BackendArrivalChats.Placement) async throws {
    try await check()
    let key = Key(plan.record)
    guard let planned = planned[key], planned.record == plan.record,
      let received = received[key], received.record == plan.record, retained.contains(key) else { throw BackendArrivalChats.Failure.ownerConflict }
    let state = planned.target.state
    try state.check(plan.record, paths: paths)
    let mustBranch: Bool
    if let local = state.localHead {
      if local.byteLength > plan.record.byteLength { mustBranch = true }
      else { mustBranch = try BackendArrivalChatPaths.digest(length: local.byteLength, read: received.pin.raw.read).sha256 != local.rawSha256 }
    } else { mustBranch = false }
    let home = plan.branched ? state.branchHome : state.home
    guard plan.branched == mustBranch, state.disposition == .required, plan.home == home, plan.expectedRevision == state.revision,
      plan.destination == (try BackendArrivalChatPaths.destination(provider: plan.record.provider,
        format: plan.record.sourceFormat, layout: plan.record.layout, conversationId: plan.record.conversationId,
        workingDirectory: plan.record.workingDirectory, home: home, paths: paths)),
      plan.entry == (try plan.record.entry(destination: plan.destination)) else { throw BackendArrivalChats.Failure.ownerConflict }
    let association = try Association(record: plan.record, home: home, destination: plan.destination,
      branchId: plan.branched ? state.branchId : nil)
    try await run { [files, authority, native, paths, active, retaining] in
      let reservation = try await files.reserveArrivalOwner(sourceId: plan.record.sourceId,
        entry: plan.entry, lifetime: authority.lifetime)
      do {
        try active.check()
        try await authority.check()
        // Preserve the raw local tail before any replacement. The native pin is read only while
        // the actual writer reservation excludes its ordinary editor/session/host operations.
        if let local = state.localHead, local != plan.record {
          let loser = try await native.localOriginal(local)
          do {
            try loser.check(local)
            try await retaining(local, loser)
            await loser.close()
          } catch { await loser.close(); throw error }
        }
        let writer = Writer(reservation: reservation, state: state, association: association,
          authority: authority, active: active, native: native, paths: paths, plan: plan)
        // PlacePorts is callable by another adapter. A supplied Projection can carry a different
        // root map even when its portable entry looks identical; only our retained map may stage.
        let projection = BackendArrivalChats.Projection(record: plan.record, home: home,
          destination: plan.destination, paths: paths)
        let placement = CloudArrivalPlacement(subject: authority.subject, projection: projection, owner: writer)
        // Use our retained pin, never a caller-supplied receive closure embedded in a plan.
        try await placement.stage(entry: plan.entry)
        var offset: Int64 = 0
        while offset < plan.record.byteLength {
          try Task.checkCancellation()
          try active.check()
          let count = Int(min(Int64(BackendArrivalChatPaths.bufferBytes), plan.record.byteLength - offset))
          let bytes = try received.pin.raw.read(offset, count)
          guard bytes.count == count, try received.pin.raw.unchanged() else { throw BackendArrivalChats.Failure.changedSource }
          try await placement.write(entry: plan.entry, offset: ArrivalCounter(offset), bytes: bytes)
          offset += Int64(bytes.count)
        }
        let receipt = try await placement.verifyAndCommit(entry: plan.entry)
        try Self.checkReceipt(receipt, record: plan.record)
        await reservation.release()
      } catch {
        // Prepared placement journals belong to the real writer's crash recovery. Releasing a
        // handle must not erase that durable intent or unlink any placed provider transcript.
        await reservation.release()
        throw error
      }
    }
    try await check()
  }

  nonisolated static func checkReceipt(_ receipt: ArrivalPlacementReceipt, record: Record) throws {
    guard receipt.recordId == record.recordId, receipt.versionId == record.versionId,
      receipt.rawSha256 == record.rawSha256,
      receipt.normalizedSha256 == record.normalizedSha256 else { throw BackendArrivalChats.Failure.ownerVerification }
  }

  private struct Writer: ArrivalPlacementOwnerPort {
    let reservation: BackendArrivalB1FileAuthority.ArrivalOwnerReservation
    let state: State
    let association: Association
    let authority: BackendArrivalW4AI.Authority
    let active: CloudArrivalWriteLifetime
    let native: NativePorts
    let paths: BackendArrivalPaths
    let plan: BackendArrivalChats.Placement
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      guard entry == plan.entry, destination.path == (try paths.project(plan.destination)) else { throw BackendArrivalChats.Failure.ownerConflict }
      return try reservation.withCommit {
        try authority.withAttachmentMutation(under: authority.lifetime) {
          try active.withMutation {
            guard try native.current(plan.record) == state, state.disposition == .required else { throw BackendArrivalChats.Failure.ownerConflict }
            try authority.checkSynchronous()
            try active.check()
            try native.prepare(association, state.revision)
            try authority.checkSynchronous()
            try active.check()
            let receipt = try operation()
            try native.associate(association)
            guard try native.association(association.recordId, association.versionId, association.destination) == association else {
              throw BackendArrivalChats.Failure.ownerVerification
            }
            _ = try BackendArrivalChatPaths.nativeReadBack(record: plan.record, home: plan.home,
              destination: plan.destination, paths: paths)
            return receipt
          }
        }
      }
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      guard entry == plan.entry, destination.path == (try paths.project(plan.destination)) else { return false }
      _ = try BackendArrivalChatPaths.nativeReadBack(record: plan.record, home: plan.home,
        destination: plan.destination, paths: paths)
      return true
    }
  }

  private func readBack(_ plan: BackendArrivalChats.Placement) async throws -> BackendArrivalChats.ReadBack {
    try await check()
    guard let target = planned[Key(plan.record)], target.record == plan.record else { throw BackendArrivalChats.Failure.ownerConflict }
    let state = target.target.state
    let home = plan.branched ? state.branchHome : state.home
    guard plan.home == home, plan.expectedRevision == state.revision,
      plan.destination == (try BackendArrivalChatPaths.destination(provider: plan.record.provider,
        format: plan.record.sourceFormat, layout: plan.record.layout, conversationId: plan.record.conversationId,
        workingDirectory: plan.record.workingDirectory, home: home, paths: paths)),
      plan.entry == (try plan.record.entry(destination: plan.destination)) else { throw BackendArrivalChats.Failure.ownerConflict }
    let expected = try Association(record: plan.record, home: plan.home, destination: plan.destination,
      branchId: plan.branched ? target.target.state.branchId : nil)
    let checked = try await run { [paths, native, files, authority, active] in
      let reservation = try await files.reserveArrivalOwner(sourceId: plan.record.sourceId,
        entry: plan.entry, lifetime: authority.lifetime)
      do {
        let checked = try reservation.withCommit {
          try authority.withAttachmentMutation(under: authority.lifetime) {
            try active.withMutation {
              let digest = try BackendArrivalChatPaths.nativeReadBack(record: plan.record, home: plan.home,
                destination: plan.destination, paths: paths)
              guard try native.association(expected.recordId, expected.versionId, expected.destination) == expected else {
                throw BackendArrivalChats.Failure.ownerVerification
              }
              return BackendArrivalChats.ReadBack(normalizedSha256: digest.sha256, resumeFound: true)
            }
          }
        }
        await reservation.release()
        return checked
      } catch { await reservation.release(); throw error }
    }
    try await check()
    if let value = received.removeValue(forKey: Key(plan.record)) { await value.pin.close() }
    planned[Key(plan.record)] = nil
    retained.remove(Key(plan.record))
    return checked
  }

  public nonisolated func cancel() { active.invalidate() }

  public func stop() async {
    if let stopping { await stopping.value; return }
    cancel()
    let pending = Array(work.values), pins = received.values.map(\.pin), native = native
    received.removeAll()
    planned.removeAll()
    retained.removeAll()
    for operation in pending { operation.cancel() }
    let task = Task {
      for operation in pending { await operation.drain() }
      for pin in pins { await pin.close() }
      await native.stop()
    }
    stopping = task
    await task.value
  }
}
