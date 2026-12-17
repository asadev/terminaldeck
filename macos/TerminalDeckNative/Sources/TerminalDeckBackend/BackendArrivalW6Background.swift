import Foundation
import TerminalDeckNativeCore

/// Account adapters only. The app retains the registries, process owner and account lease service.
public actor BackendArrivalW6Background: ArrivalSourcePort, ArrivalPlacementPort {
  public static let kinds: Set<String> = ["projects", "servers", "devices", "background"]

  /// U04: session history is not discovery authority. In particular, the older component's
  /// recentFolders heuristic must never enumerate outside folders on the W6 path.
  public static func discovery(ports: BackendArrivalDiscovery.Ports, home: URL, deck: URL,
    developmentRoot: URL? = nil, occupied: @escaping @Sendable (String) -> Bool) throws -> BackendArrivalDiscovery {
    try .init(ports: .init(projects: ports.projects, sessionFolders: { [] }, servers: ports.servers,
      devices: ports.devices, canonicalDirectory: ports.canonicalDirectory, mappedDestination: ports.mappedDestination),
      home: home, deck: deck, developmentRoot: developmentRoot, now: { 0 }, occupied: occupied)
  }

  /// Supply the existing lifecycle ports, retaining its process and account lease ownership.
  public static func background(deviceId: String, ports: BackendArrivalBackground.Ports, fence: Fence,
    launch: @escaping @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLease, Fence) async throws -> BackendArrivalBackgroundStart) throws -> BackendArrivalBackground {
    guard !(ports.lease is any BackendArrivalBackgroundClaimsV2),
      !(ports.execution is any BackendArrivalBackgroundExecutionV2) else { throw ArrivalFailure.unavailable }
    let managed: (@Sendable (BackendArrivalBackgroundDefinition, String) async throws -> BackendArrivalBackground.Outcome?)?
    if let owner = ports.managed {
      managed = { definition, request in
        try await fence.check()
        let result = try await owner(definition, request)
        try await fence.check()
        return result
      }
    } else { managed = nil }
    return try .init(deviceId: deviceId, ports: .init(definitions: {
      try await fence.check()
      let value = try await ports.definitions()
      try await fence.check()
      return value
    }, paths: {
      try await fence.check()
      let value = try await ports.paths()
      try await fence.check()
      return value
    }, authorize: { definition in
      try await fence.check()
      let value = try await ports.authorize(definition)
      try await fence.check()
      return value
    }, secret: { id in
      try await fence.check()
      let value = try await ports.secret(id)
      try await fence.check()
      return value
    }, lease: Lease(owner: ports.lease, fence: fence),
      execution: Execution(owner: ports.execution, fence: fence, launch: launch), changed: { event in
        guard (try? await fence.check()) != nil else { return }
        await ports.changed(event)
      }, managed: managed))
  }

  /// The enabled native assembly must use this typed path, including managed routine launches.
  public static func backgroundV2(deviceId: String, ports: BackendArrivalBackground.PortsV2,
    fence: Fence,
    launch: @escaping @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLeaseV2,
      any BackendArrivalBackgroundLaunchPermit, Fence) async throws -> BackendArrivalBackgroundStart) throws -> BackendArrivalBackground {
    let managed: (@Sendable (BackendArrivalBackgroundDefinition, String, BackendArrivalBackgroundLeaseV2,
      any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2?)?
    if let owner = ports.managed {
      managed = { definition, original, lease, permit in
        try await fence.check()
        return try await owner(definition, original, lease, try LaunchPermitV2(owner: permit, fence: fence))
      }
    } else { managed = nil }
    let wrapped = BackendArrivalBackground.PortsV2(definitions: {
      try await fence.check()
      let result = try await ports.definitions()
      try await fence.check()
      return result
    }, paths: {
      try await fence.check()
      let result = try await ports.paths()
      try await fence.check()
      return result
    }, authorize: { definition in
      try await fence.check()
      let result = try await ports.authorize(definition)
      try await fence.check()
      return result
    }, secret: { reference in
      try await fence.check()
      let result = try await ports.secret(reference)
      try await fence.check()
      return result
    }, lease: LeaseV2(owner: ports.lease, fence: fence),
      execution: ExecutionV2(owner: ports.execution, fence: fence, launch: launch), changed: { event in
        do { try await fence.check() } catch { return }
        await ports.changed(event)
      }, managed: managed)
    return try BackendArrivalBackground(deviceId: deviceId, ports: wrapped)
  }
  public struct LeaseV2: BackendArrivalBackgroundClaimsV2 {
    public let owner: any BackendArrivalBackgroundClaimsV2
    public let fence: Fence
    public init(owner: any BackendArrivalBackgroundClaimsV2, fence: Fence) { self.owner = owner
      self.fence = fence }
    public func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String, generation: String) async throws -> BackendArrivalBackgroundClaimV2 {
      try await fence.check()
      let result = try await CloudArrivalWriteLifetime.$current.withValue(fence.account) {
        try await owner.claim(itemId: itemId, deviceId: deviceId, requestId: requestId,
          definitionHash: definitionHash, generation: generation)
      }
      // The coordinator must receive the exact receipt even if revocation won during the await.
      // Its physical permit holds both lifetimes at the final launch; an unstarted receipt is releasable.
      return result
    }
    public func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) async throws -> BackendArrivalBackgroundObservationV2 {
      try await fence.check()
      let result = try await owner.renew(lease, requestId: requestId, generation: generation)
      try await fence.check()
      return result
    }
    public func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
      requestId: String) async throws -> BackendArrivalBackgroundObservationV2 {
      try await fence.check()
      let result = try await owner.isCurrent(lease, requestId: requestId)
      try await fence.check()
      return result
    }
    public func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) async throws -> BackendArrivalBackgroundReleaseV2 {
      // Cleanup is safe after this attachment closes, but the real signed client still requires
      // its own live account. A dead attachment never releases somebody else's replacement fence.
      try await owner.release(lease, requestId: requestId, generation: generation)
    }
  }
  public struct ExecutionV2: BackendArrivalBackgroundExecutionV2 {
    public let owner: any BackendArrivalBackgroundExecutionV2
    public let fence: Fence
    private let launch: @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLeaseV2,
      any BackendArrivalBackgroundLaunchPermit, Fence) async throws -> BackendArrivalBackgroundStart
    public init(owner: any BackendArrivalBackgroundExecutionV2, fence: Fence,
      launch: @escaping @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLeaseV2,
        any BackendArrivalBackgroundLaunchPermit, Fence) async throws -> BackendArrivalBackgroundStart) {
      self.owner = owner
      self.fence = fence
      self.launch = launch
    }
    public func executableAvailable(_ executable: String, cwd: String) async throws -> Bool {
      try await fence.check()
      let result = try await owner.executableAvailable(executable, cwd: cwd)
      try await fence.check()
      return result
    }
    public func portsAvailable(_ ports: [Int]) async throws -> Bool {
      try await fence.check()
      let result = try await owner.portsAvailable(ports)
      try await fence.check()
      return result
    }
    public func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
      permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart {
      do { try await fence.check() } catch { return .notStarted }
      guard let physical = permit as? any BackendArrivalBackgroundPhysicalPermitV2,
        physical.lease == lease else { throw ArrivalFailure.identityMismatch }
      return try await CloudArrivalWriteLifetime.$current.withValue(fence.account) {
        try await launch(invocation, lease, try LaunchPermitV2(owner: permit, fence: fence), fence)
      }
    }
    public func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws {
      // No authority to create work is needed to confirm the exact retained owned child is absent.
      try await owner.fenceAndConfirmExitV2(lease: lease)
    }
  }
  public struct LaunchPermitV2: BackendArrivalBackgroundPhysicalPermitV2 {
    public let owner: any BackendArrivalBackgroundPhysicalPermitV2
    public let fence: Fence
    public init(owner: any BackendArrivalBackgroundLaunchPermit, fence: Fence) throws {
      guard let owner = owner as? any BackendArrivalBackgroundPhysicalPermitV2 else { throw ArrivalFailure.unavailable }
      self.owner = owner
      self.fence = fence
    }
    public var lease: BackendArrivalBackgroundLeaseV2 { owner.lease }
    public var monotonicDeadline: Int64 { owner.monotonicDeadline }
    public var acknowledgedExpiresAt: Int64 { owner.acknowledgedExpiresAt }
    public var remainingMilliseconds: Int64 { owner.remainingMilliseconds }
    public func observeDeadline(_ changed: @escaping @Sendable () -> Void) -> UUID { owner.observeDeadline(changed) }
    public func removeDeadlineObserver(_ token: UUID) { owner.removeDeadlineObserver(token) }
    public func executionEnded() { owner.executionEnded() }
    public func registerExecutionFence(_ fence: @escaping @Sendable () async throws -> Void) throws {
      try owner.registerExecutionFence(fence)
    }
    public func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      try owner.withLaunch { try fence.withMutation(operation) }
    }
  }
  public struct Lease: BackendArrivalBackgroundLeasePort {
    public let owner: any BackendArrivalBackgroundLeasePort
    public let fence: Fence
    public init(owner: any BackendArrivalBackgroundLeasePort, fence: Fence) {
      self.owner = owner
      self.fence = fence
    }
    public func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) async throws -> BackendArrivalBackgroundClaim {
      try await fence.check()
      let result = try await CloudArrivalWriteLifetime.$current.withValue(fence.account) {
        try await owner.claim(itemId: itemId, deviceId: deviceId, requestId: requestId, definitionHash: definitionHash)
      }
      do { try await fence.check() }
      catch {
        // No execution was attempted by this adapter. Release only our exact acquired receipt.
        if case .acquired(let lease) = result, lease.itemId == itemId, lease.deviceId == deviceId,
          lease.requestId == requestId, lease.definitionHash == definitionHash { try await owner.release(lease) }
        throw error
      }
      return result
    }
    public func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool {
      try await fence.check()
      let current = try await owner.isCurrent(lease)
      try await fence.check()
      return current
    }
    public func release(_ lease: BackendArrivalBackgroundLease) async throws { try await owner.release(lease) }
  }

  public struct Execution: BackendArrivalBackgroundExecutionPort {
    public let owner: any BackendArrivalBackgroundExecutionPort
    public let fence: Fence
    private let launch: @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLease, Fence) async throws -> BackendArrivalBackgroundStart
    public init(owner: any BackendArrivalBackgroundExecutionPort, fence: Fence,
      launch: @escaping @Sendable (BackendArrivalBackgroundInvocation, BackendArrivalBackgroundLease, Fence) async throws -> BackendArrivalBackgroundStart) {
      self.owner = owner
      self.fence = fence
      self.launch = launch
    }
    public func executableAvailable(_ executable: String, cwd: String) async throws -> Bool {
      try await fence.check()
      let value = try await owner.executableAvailable(executable, cwd: cwd)
      try await fence.check()
      return value
    }
    public func portsAvailable(_ ports: [Int]) async throws -> Bool {
      try await fence.check()
      let value = try await owner.portsAvailable(ports)
      try await fence.check()
      return value
    }
    public func start(_ invocation: BackendArrivalBackgroundInvocation,
      lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart {
      do { try await fence.check() } catch { return .notStarted }
      // The actual launch owner rechecks account fencing, process identity and ports in its lease.
      // An uncertain launch must still throw: the existing coordinator retains the claim in that case.
      return try await CloudArrivalWriteLifetime.$current.withValue(fence.account) {
        try await launch(invocation, lease, fence)
      }
    }
  }

  /// The actual owner calls withMutation inside its exclusive writer, immediately around the save/spawn.
  /// This is also passed to execution bindings: checking before an await is not a writer fence.
  public struct Fence: Sendable {
    public let account: CloudArrivalWriteLifetime
    private let local: CloudArrivalWriteLifetime
    public var attachment: CloudArrivalWriteLifetime { local }
    private let current: @Sendable () async throws -> Void
    public init(account: CloudArrivalWriteLifetime, local: CloudArrivalWriteLifetime,
      current: @escaping @Sendable () async throws -> Void) {
      self.account = account
      self.local = local
      self.current = current
    }
    public func check() async throws {
      try local.check()
      try await current()
      try account.check()
      try local.check()
    }
    public func withMutation<T>(_ operation: () throws -> T) throws -> T {
      try account.withMutation { try local.withMutation(operation) }
    }
    /// W8 already holds this exact account lock. Acquire only W6's attachment, once.
    public func withAttachmentMutation<T>(account held: CloudArrivalWriteLifetime,
      _ operation: () throws -> T) throws -> T {
      guard held === account else { throw CancellationError() }
      return try local.withMutation(operation)
    }
  }

  public struct Owners: Sendable {
    public let discovery: BackendArrivalDiscovery
    public let background: BackendArrivalBackground
    public let revision: @Sendable (BackendArrivalDefinitionSource.Record) async throws -> BackendArrivalDefinitionSource.Revision
    /// Must distinguish a failed registry load from the proven empty list. No session-folder inference.
    public let projectIds: @Sendable () async throws -> [String]?
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    /// Existing kind keeper/writer; no new file, roster, mark or revision store is created here.
    public let apply: @Sendable (ArrivalEntry, Data, Fence) async throws -> ArrivalPlacementReceipt
    public let manual: BackendArrivalComposition.ManualAccess
    /// A subscription to existing owners, not another filesystem watcher or network pump.
    public let changes: @Sendable () async throws -> AsyncStream<String>
    public let catalog: @Sendable (ArrivalVerifiedIndex) async throws -> Void
    public let toolRead: (@Sendable (String, NativeRPCContext) async throws -> NativeRPCValue)?
    public let detach: @Sendable () async -> Void
    public init(discovery: BackendArrivalDiscovery, background: BackendArrivalBackground,
      revision: @escaping @Sendable (BackendArrivalDefinitionSource.Record) async throws -> BackendArrivalDefinitionSource.Revision,
      projectIds: @escaping @Sendable () async throws -> [String]?,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      apply: @escaping @Sendable (ArrivalEntry, Data, Fence) async throws -> ArrivalPlacementReceipt,
      manual: BackendArrivalComposition.ManualAccess,
      changes: @escaping @Sendable () async throws -> AsyncStream<String>,
      detach: @escaping @Sendable () async -> Void,
      toolRead: (@Sendable (String, NativeRPCContext) async throws -> NativeRPCValue)? = nil,
      catalog: @escaping @Sendable (ArrivalVerifiedIndex) async throws -> Void = { _ in }) {
      self.catalog = catalog
      self.toolRead = toolRead
      self.discovery = discovery
      self.background = background
      self.revision = revision
      self.projectIds = projectIds
      self.disposition = disposition
      self.apply = apply
      self.manual = manual
      self.changes = changes
      self.detach = detach
    }
  }

  private struct Identity: Hashable, Sendable {
    let kind: String
    let projectId: String?
    let recordId: String
    init(_ entry: ArrivalEntry) {
      kind = entry.kind
      projectId = entry.projectId
      recordId = entry.recordId
    }
  }

  private struct Staged: Sendable {
    let entry: ArrivalEntry
    let bytes: Data
    var received: Int
  }
  private let owners: Owners
  private let source: BackendArrivalDefinitionSource
  private let fence: Fence
  private let changed: @Sendable (String) async throws -> Void
  private let local: CloudArrivalWriteLifetime
  private var staged: [Identity: Staged] = [:]
  private var restored: [String: ArrivalEntry] = [:]
  private var observation: Task<Void, Never>?
  private var starting = false
  private var stopped = false

  public init(owners: Owners, lifetime: CloudArrivalWriteLifetime,
    check: @escaping @Sendable () async throws -> Void,
    changed: @escaping @Sendable (String) async throws -> Void,
    attachment: CloudArrivalWriteLifetime? = nil) {
    let local = attachment ?? CloudArrivalWriteLifetime()
    self.local = local
    self.owners = owners
    self.source = .init(discovery: owners.discovery, background: owners.background, revision: owners.revision)
    self.fence = Fence(account: lifetime, local: local, current: check)
    self.changed = changed
  }

  public nonisolated func attachment() -> BackendArrivalComposition.Attachment {
    .init(id: "w6", sourceKinds: Self.kinds, placementKinds: Self.kinds,
      projectIds: { try await self.projectIds() }, source: self, placement: self,
      disposition: { try await self.disposition($0) },
      start: { try await self.start() }, event: { try await self.event($0) },
      catalog: { try await self.catalog($0, result: $1) },
      manual: .init(owners: { try await self.manualOwners() }, contents: { try await self.manualContents() },
        open: { try await self.manualOpen($0, version: $1) }, useVersion: { try await self.manualUse($0, version: $1) }),
      tools: { try await self.tools(access: $0) }, stop: { await self.stop() })
  }

  public func projectIds() async throws -> [String]? {
    try await fence.check()
    let ids = try await owners.projectIds()
    try await fence.check()
    if let ids {
      guard Set(ids).count == ids.count else { throw ArrivalFailure.invalidWire }
      for id in ids { try CloudArrivalWire.stableId(id) }
    }
    return ids?.sorted()
  }

  public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition? {
    guard Self.kinds.contains(entry.kind) else { return nil }
    try await fence.check()
    let result = try await owners.disposition(entry)
    try await fence.check()
    return result
  }

  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    try await fence.check()
    guard Self.kinds.contains(kind) else { throw ArrivalFailure.invalidWire }
    let result: ArrivalSourceSnapshot
    if kind == "devices" {
      guard projectId == nil else { throw ArrivalFailure.invalidWire }
      var entries: [ArrivalEntry] = []
      for device in try await owners.discovery.devices() {
        let bytes = try CloudWire.canonical(device)
        let payload = try JSONDecoder().decode(CloudValue.self, from: bytes)
        let record = BackendArrivalDefinitionSource.Record(kind: kind, recordId: device.deviceId,
          projectId: nil, payload: payload, rawSha256: BackendCloudBrainMemoryHash.bytes(bytes))
        let revision = try await owners.revision(record)
        entries.append(try ArrivalEntry(kind: kind, recordId: device.deviceId, projectId: nil, rootId: nil,
          versionId: revision.versionId, parents: revision.parents, originDeviceId: revision.originDeviceId,
          modifiedAt: revision.modifiedAt, storageClass: .brain, keyEpoch: revision.keyEpoch,
          platforms: [.macos], payloadType: "td-arrival-definition-2", payload: payload,
          rawBytes: ArrivalCounter(Int64(bytes.count)), rawSha256: record.rawSha256, slices: []))
      }
      let captured = entries
      result = .init(scanComplete: true, entries: AsyncThrowingStream { continuation in
        for entry in captured { continuation.yield(entry) }
        continuation.finish()
      })
    } else {
      result = try await source.snapshot(projectId: projectId, kind: kind)
    }
    // Pulls are fenced as well as snapshot construction. A lazy stream cannot outlive sign-out.
    let rows = Rows(result.entries, fence: fence, disposition: owners.disposition)
    try await fence.check()
    return .init(scanComplete: result.scanComplete,
      entries: AsyncThrowingStream(unfolding: { try await rows.next() }))
  }

  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    try await fence.check()
    let bytes = try Self.validated(entry)
    guard maximumBytes > 0, offset.value >= 0, offset.value <= Int64(bytes.count) else {
      throw ArrivalFailure.invalidWire
    }
    let start = Int(offset.value)
    return bytes.subdata(in: start..<(start + min(maximumBytes, bytes.count - start)))
  }

  public func stage(entry: ArrivalEntry) async throws {
    try await fence.check()
    guard try await owners.disposition(entry) == .required else { throw ArrivalFailure.unavailable }
    let bytes = try Self.validated(entry)
    try await fence.check()
    staged[Identity(entry)] = Staged(entry: entry, bytes: bytes, received: 0)
  }

  public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
    try await fence.check()
    guard var stage = staged[Identity(entry)], stage.entry == entry,
      offset.value == Int64(stage.received), bytes.count <= stage.bytes.count - stage.received,
      stage.bytes.subdata(in: stage.received..<(stage.received + bytes.count)) == bytes else {
      throw ArrivalFailure.invalidWire
    }
    stage.received += bytes.count
    staged[Identity(entry)] = stage
  }

  public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try await fence.check()
    guard let stage = staged[Identity(entry)], stage.entry == entry, stage.received == stage.bytes.count,
      try await owners.disposition(entry) == .required else { throw ArrivalFailure.unavailable }
    try await fence.check()
    let receipt = try await CloudArrivalWriteLifetime.$current.withValue(fence.account) {
      try await owners.apply(entry, stage.bytes, fence)
    }
    try await fence.check()
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256 else { throw ArrivalFailure.invalidWire }
    staged.removeValue(forKey: Identity(entry))
    return receipt
  }

  public func abandon(entry: ArrivalEntry) async throws {
    if staged[Identity(entry)]?.entry == entry { staged.removeValue(forKey: Identity(entry)) }
  }

  public func start() async throws {
    try await fence.check()
    guard observation == nil, !starting else { return }
    starting = true
    defer { starting = false }
    let stream = try await owners.changes()
    try await fence.check()
    observation = Task { [weak self] in
      for await kind in stream {
        guard !Task.isCancelled else { return }
        do { try await self?.sourceChanged(kind) }
        catch { return }
      }
    }
  }

  private func sourceChanged(_ kind: String) async throws {
    try await fence.check()
    guard Self.kinds.contains(kind) else { return }
    try await changed(kind)
  }

  public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try await fence.check()
    try await owners.catalog(index)
    try await fence.check()
    // Project indexes cannot retire account-scoped lifecycle definitions.
    guard index.projectId == nil else { return }
    guard index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
    try await acceptCatalog(index.entries, receipts: result?.receipts)
  }

  // Called only after the common receiver verified the index. Kept separate for synthetic lifecycle checks.
  func acceptCatalog(_ entries: [ArrivalEntry], receipts: [ArrivalPlacementReceipt]?) async throws {
    try await fence.check()
    let current = entries.filter { $0.kind == "background" && $0.removed == nil }
    restored = restored.filter { _, previous in current.contains(previous) }
    await owners.background.retainV2(itemIds: Set(current.map(\.recordId)))
    // Verification alone is not placement. Only actual matching receipts unlock restoration.
    guard let receipts else { return }
    for entry in current {
      guard receipts.contains(where: { $0.recordId == entry.recordId && $0.versionId == entry.versionId
        && $0.rawSha256 == entry.rawSha256 }) else { continue }
      _ = try Self.validated(entry)
      restored[entry.recordId] = entry
      try await restore(entry)
    }
  }

  private func restore(_ entry: ArrivalEntry) async throws {
    try await fence.check()
    guard try await owners.disposition(entry) == .required else { return }
    let expected = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: Self.validated(entry))
    // Reconcile against the actual definition owner after placement, not stale catalogue metadata.
    guard try await owners.background.capture().contains(expected) else { throw ArrivalFailure.unavailable }
    try await fence.check()
    _ = try await owners.background.restored(itemId: expected.itemId, requestId: entry.versionId)
    try await fence.check()
  }

  public func event(_ type: String) async throws {
    if type == "arrival.background.suspend" || type == "arrival.background.wake" {
      await owners.background.suspendV2()
    }
    try await fence.check()
    if type == "arrival.background.wake" { await owners.background.resumeV2() }
    if type == "devices" { try await changed("devices") }
    // Existing authenticated socket events are hints to retry fencing, never an age takeover.
    if ["devices", "background", "connected", "arrival.background.wake"].contains(type) {
      for entry in restored.values.sorted(by: { $0.recordId < $1.recordId }) { try await restore(entry) }
    }
  }

  public func stop() async {
    guard !stopped else { return }
    stopped = true
    local.invalidate()
    let task = observation
    observation = nil
    task?.cancel()
    staged.removeAll()
    restored.removeAll()
    await owners.background.stopV2()
    await owners.detach()
    await task?.value
    // Shared processes/leases remain with the execution owner until confirmed exit.
  }

  private func manualOwners() async throws -> [String: any CloudDeleteOwning] {
    try await fence.check()
    let result = try await owners.manual.owners()
    try await fence.check()
    return result
  }
  private func manualContents() async throws -> [BackendCloudContents.Item] {
    try await fence.check()
    let result = try await owners.manual.contents()
    try await fence.check()
    return result
  }
  private func manualOpen(_ id: String, version: String?) async throws -> Data? {
    try await fence.check()
    let result = try await owners.manual.open(id, version)
    try await fence.check()
    return result
  }
  private func manualUse(_ id: String, version: String) async throws {
    try await fence.check()
    try await CloudArrivalWriteLifetime.$current.withValue(fence.account) { try await owners.manual.useVersion(id, version) }
    try await fence.check()
  }

  public func discoveryReply(_ id: String) async throws -> NativeRPCValue {
    try await fence.check()
    let result = try await BackendArrivalBackgroundTools.discoveryReply(for: id, discovery: owners.discovery)
    try await fence.check()
    return result
  }

  public func tools(access: BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition] {
    try await fence.check()
    // Arrival restoration is automatic. Do not contribute the old manual Run here affordance.
    return try BackendArrivalBackgroundTools.definitions().filter { $0.id != "cloud.arrival.background_start" }.map { spec in
      BackendDeckToolsDefinition(spec: spec, title: spec.title) { context, arguments in
        do {
          try await self.fence.check()
          guard !context.cancellation.isCancelled,
            context.allowedTools.contains(spec.id) || context.allowedTools.contains(spec.wireName),
            context.allowedTiers.contains(spec.tier) else { throw CancellationError() }
          try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: arguments)
          _ = try await access.caller(context)
          let rpc = try await access.rpc(context)
          try await access.authorize(context, spec.id, arguments, spec.tier, spec.description, false)
          try await self.fence.check()
          let task = Task {
            let value: NativeRPCValue
            if let reader = self.owners.toolRead { value = try await reader(spec.id, rpc) }
            else { value = try await self.invoke(spec.id, arguments: arguments) }
            return spec.id == "cloud.arrival.background" ? try await self.runningReplyV2(value) : value
          }
          let token = context.cancellation.observe { task.cancel() }
          defer { context.cancellation.removeObserver(token) }
          let output = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
          try await self.fence.check()
          try await access.record(context, spec.id, arguments, .object([]))
          return .value(output)
        } catch is CancellationError { throw CancellationError() }
        catch { return .failure("The arrival action could not be completed.") }
      }
    }
  }

  private func runningReplyV2(_ value: NativeRPCValue) async throws -> NativeRPCValue {
    guard let items = value["items"].elements else { throw ArrivalFailure.invalidWire }
    var rows: [NativeRPCValue] = []
    // Augment only the actual owner's already-scoped rows. Never fetch an account inventory to filter.
    for item in items {
      guard let id = item["itemId"].string else { throw ArrivalFailure.invalidWire }
      let running = await owners.background.runningElsewhereV2(itemId: id)
      try await fence.check()
      if let running {
        rows.append(item.setting("runningElsewhere", try NativeRPCValue.parseJSON(CloudWire.canonical(running))))
      } else { rows.append(item) }
    }
    return value.setting("items", .array(rows))
  }

  private func invoke(_ id: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
    try await fence.check()
    let result = try await BackendArrivalBackgroundTools.invoke(id, arguments: arguments,
      discovery: owners.discovery, background: owners.background)
    try await fence.check()
    return result
  }

  private static func validated(_ entry: ArrivalEntry) throws -> Data {
    try entry.validate()
    guard entry.slices.isEmpty, entry.normalizedSha256 == nil, kinds.contains(entry.kind), entry.payloadType == "td-arrival-definition-2",
      entry.removed == nil, UUID(uuidString: entry.versionId) != nil,
      UUID(uuidString: entry.originDeviceId) != nil, entry.parents.allSatisfy({ UUID(uuidString: $0) != nil }),
      entry.modifiedAt >= 0, entry.keyEpoch >= 0, entry.storageClass == .brain,
      entry.path == nil, entry.rootId == nil else { throw ArrivalFailure.invalidWire }
    let bytes = try CloudWire.canonical(entry.payload)
    guard Int64(bytes.count) == entry.rawBytes.value,
      BackendCloudBrainMemoryHash.bytes(bytes) == entry.rawSha256 else { throw ArrivalFailure.invalidWire }
    let decoder = JSONDecoder()
    switch entry.kind {
    case "projects":
      let value = try decoder.decode(BackendArrivalProject.self, from: bytes)
      guard value.projectId == entry.recordId, entry.projectId == value.projectId else { throw ArrivalFailure.invalidWire }
    case "servers":
      let value = try decoder.decode(BackendArrivalServer.self, from: bytes)
      guard value.serverId == entry.recordId, entry.projectId == nil, (1...65535).contains(value.port) else {
        throw ArrivalFailure.invalidWire
      }
    case "devices":
      let value = try decoder.decode(BackendArrivalDevice.self, from: bytes)
      guard value.deviceId == entry.recordId, entry.projectId == nil else { throw ArrivalFailure.invalidWire }
    case "background":
      let value = try decoder.decode(BackendArrivalBackgroundDefinition.self, from: bytes)
      try value.validate()
      guard value.itemId == entry.recordId, entry.projectId == nil else { throw ArrivalFailure.invalidWire }
    default: throw ArrivalFailure.invalidWire
    }
    return bytes
  }

  private actor Rows {
    var iterator: AsyncThrowingStream<ArrivalEntry, Error>.Iterator
    let fence: Fence
    let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    init(_ stream: AsyncThrowingStream<ArrivalEntry, Error>, fence: Fence,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition) {
      iterator = stream.makeAsyncIterator()
      self.fence = fence
      self.disposition = disposition
    }
    func next() async throws -> ArrivalEntry? {
      try await fence.check()
      while true {
        var pull = iterator
        let result = try await pull.next(isolation: self)
        iterator = pull
        try await fence.check()
        guard let result else { return nil }
        try result.validate()
        let state = try await disposition(result)
        try await fence.check()
        if state == .required { return result }
      }
    }
  }
}

extension BackendArrivalBackground {
  public struct PortsV2: Sendable {
    public let definitions: @Sendable () async throws -> [BackendArrivalBackgroundDefinition]
    public let paths: @Sendable () async throws -> BackendArrivalPaths
    public let authorize: @Sendable (BackendArrivalBackgroundDefinition) async throws -> Bool
    public let secret: @Sendable (String) async throws -> String?
    public let lease: any BackendArrivalBackgroundClaimsV2
    public let execution: any BackendArrivalBackgroundExecutionV2
    public let changed: @Sendable (Event) async -> Void
    public let managed: (@Sendable (BackendArrivalBackgroundDefinition, String,
      BackendArrivalBackgroundLeaseV2, any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2?)?
    public init(definitions: @escaping @Sendable () async throws -> [BackendArrivalBackgroundDefinition],
      paths: @escaping @Sendable () async throws -> BackendArrivalPaths,
      authorize: @escaping @Sendable (BackendArrivalBackgroundDefinition) async throws -> Bool,
      secret: @escaping @Sendable (String) async throws -> String?,
      lease: any BackendArrivalBackgroundClaimsV2, execution: any BackendArrivalBackgroundExecutionV2,
      changed: @escaping @Sendable (Event) async -> Void,
      managed: (@Sendable (BackendArrivalBackgroundDefinition, String,
        BackendArrivalBackgroundLeaseV2, any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundManagedV2?)? = nil) {
      self.definitions = definitions
      self.paths = paths
      self.authorize = authorize
      self.secret = secret
      self.lease = lease
      self.execution = execution
      self.changed = changed
      self.managed = managed
    }
  }
}
