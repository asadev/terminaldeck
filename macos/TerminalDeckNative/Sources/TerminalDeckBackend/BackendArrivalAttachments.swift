import Foundation
import TerminalDeckNativeCore

extension BackendArrivalComposition {
  /// Person-only file-manager access. Tool contributions must never call these ports.
  public struct ManualAccess: Sendable {
    public let owners: @Sendable () async throws -> [String: any CloudDeleteOwning]
    public let contents: @Sendable () async throws -> [BackendCloudContents.Item]
    public let open: @Sendable (String, String?) async throws -> Data?
    public let useVersion: @Sendable (String, String) async throws -> Void
    public init(owners: @escaping @Sendable () async throws -> [String: any CloudDeleteOwning] = { [:] },
      contents: @escaping @Sendable () async throws -> [BackendCloudContents.Item] = { [] },
      open: @escaping @Sendable (String, String?) async throws -> Data? = { _, _ in nil },
      useVersion: @escaping @Sendable (String, String) async throws -> Void = { _, _ in throw ArrivalFailure.unavailable }) {
      self.owners = owners; self.contents = contents; self.open = open; self.useVersion = useVersion
    }
  }

  /// The wave contributes owners, never another account engine. Missing contributions are inert.
  /// Signatures are frozen at the seams commit; later engine work may only add members.
  public struct Attachment: Sendable {
    public let id: String
    public let sourceKinds: Set<String>
    public let placementKinds: Set<String>
    public let payloadTypes: Set<String>
    public let projectIds: @Sendable () async throws -> [String]?
    public let source: (any ArrivalSourcePort)?
    public let placement: (any ArrivalPlacementPort)?
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition?
    public let removal: (@Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt)?
    public let start: @Sendable () async throws -> Void
    public let event: @Sendable (String) async throws -> Void
    public var progress: (@Sendable () async throws -> Void)? = nil
    public let catalog: @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void
    public let beforeLocalSession: @Sendable () async throws -> Void
    public let action: @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Bool
    public let manual: ManualAccess?
    public let tools: @Sendable (BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition]
    public let stop: @Sendable () async -> Void
    var arrivalEvidenceReader: (@Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact])? = nil

    public init(id: String, sourceKinds: Set<String> = [], placementKinds: Set<String> = [],
      payloadTypes: Set<String> = [], projectIds: @escaping @Sendable () async throws -> [String]? = { nil },
      source: (any ArrivalSourcePort)? = nil,
      placement: (any ArrivalPlacementPort)? = nil,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition? = { _ in nil },
      removal: (@Sendable (ArrivalEntry) async throws -> ArrivalPlacementReceipt)? = nil,
      start: @escaping @Sendable () async throws -> Void = {},
      event: @escaping @Sendable (String) async throws -> Void = { _ in },
      catalog: @escaping @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void = { _, _ in },
      beforeLocalSession: @escaping @Sendable () async throws -> Void = {},
      action: @escaping @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Bool = { _, _ in false },
      manual: ManualAccess? = nil,
      tools: @escaping @Sendable (BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition] = { _ in [] },
      stop: @escaping @Sendable () async -> Void = {}) {
      self.id = id; self.sourceKinds = sourceKinds; self.placementKinds = placementKinds
      self.payloadTypes = payloadTypes; self.projectIds = projectIds; self.source = source; self.placement = placement
      self.disposition = disposition; self.removal = removal; self.start = start
      self.event = event; self.catalog = catalog; self.beforeLocalSession = beforeLocalSession; self.stop = stop
      self.manual = manual; self.tools = tools; self.action = action
    }
  }

  /// Common ports usable by each new-file implementation. All calls stay inside this account.
  public struct AttachmentContext: Sendable {
    public let subject: String
    public let device: CloudDeviceRegistration
    public let directory: URL
    public let capabilities: ArrivalCapabilities
    public let transport: CloudArrivalTransport
    public let engine: Engine
    public let lifetime: CloudArrivalWriteLifetime
    public let current: @Sendable () async throws -> Bool

    public init(subject: String, device: CloudDeviceRegistration, directory: URL,
      capabilities: ArrivalCapabilities, transport: CloudArrivalTransport, engine: Engine,
      lifetime: CloudArrivalWriteLifetime, current: @escaping @Sendable () async throws -> Bool) {
      self.subject = subject; self.device = device; self.directory = directory
      self.capabilities = capabilities; self.transport = transport; self.engine = engine
      self.lifetime = lifetime; self.current = current
    }

    public func check() async throws {
      try lifetime.check()
      guard try await current() else { throw CancellationError() }
      try lifetime.check()
    }
  }

  /// Exact payload routing lets app-chat knowledge share memory without taking memory records' writer.
  public actor Routes: ArrivalSourcePort, ArrivalPlacementPort {
    private let records: Records
    private var attachments: [Attachment] = []
    private var stopped = false
    private let recordKinds: Set<String> = ["memory", "seats", "settings", "tasks"]

    public init(records: Records) { self.records = records }

    public func attach(_ attachment: Attachment) throws {
      guard !stopped, !attachment.id.isEmpty, !attachments.contains(where: { $0.id == attachment.id }),
        attachment.sourceKinds.isEmpty || attachment.source != nil,
        (attachment.placementKinds.isEmpty && attachment.payloadTypes.isEmpty) || attachment.placement != nil,
        !attachments.contains(where: { !$0.placementKinds.isDisjoint(with: attachment.placementKinds)
          || !$0.payloadTypes.isDisjoint(with: attachment.payloadTypes) }),
        !attachment.placementKinds.contains("memory"), !attachment.placementKinds.contains("seats"),
        !attachment.placementKinds.contains("settings"), !attachment.placementKinds.contains("tasks"),
        attachment.removal == nil || !attachments.contains(where: { $0.removal != nil })
      else { throw ArrivalFailure.invalidWire }
      attachments.append(attachment)
    }

    public func start() async throws {
      guard !stopped else { throw CancellationError() }
      try await records.bindAttachmentDisposition { [weak self] entry in
        guard let self else { throw CancellationError() }
        return try await self.attachmentDisposition(entry)
      }
      for attachment in attachments {
        try Task.checkCancellation()
        guard !stopped else { throw CancellationError() }
        try await attachment.start()
      }
    }
    public func stop() async {
      guard !stopped else { return }
      stopped = true
      for attachment in attachments.reversed() { await attachment.stop() }
      attachments.removeAll()
    }
    public func event(_ type: String) async throws {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments { try await attachment.event(type) }
    }
    public func progressChanged() async throws {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments { try await attachment.progress?() }
    }
    public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments { try await attachment.catalog(index, result) }
    }
    public func beforeLocalSession() async throws {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments { try await attachment.beforeLocalSession() }
    }
    public func perform(_ action: ArrivalPageAction, context: NativeRPCContext? = nil) async throws {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments { if try await attachment.action(action, context) { return } }
      throw ArrivalFailure.unavailable
    }
    public func sourceKinds() throws -> Set<String> {
      guard !stopped else { throw CancellationError() }
      return attachments.reduce(recordKinds) { $0.union($1.sourceKinds) }
    }
    /// Expected identities come from the retained owner registry, never from the answers being checked.
    /// This reads no source snapshot, manual history or Bin port. Each owner checks its own account cut.
    public func arrivalEvidence(expectedSourceIds: Set<String>) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      try Task.checkCancellation()
      guard !stopped else { throw CancellationError() }
      let cut = attachments
      var facts: [BackendArrivalDelegatedEvidence.Fact] = []
      for attachment in cut {
        guard let read = attachment.arrivalEvidence else {
          guard attachment.sourceKinds.isEmpty else { throw ArrivalFailure.unavailable }
          continue
        }
        facts += try await read()
        try Task.checkCancellation()
        guard !stopped, attachments.map(\.id) == cut.map(\.id) else { throw CancellationError() }
      }
      try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expectedSourceIds)
      return facts
    }
    public func arrivalEvidence(expectedPartitions: Set<BackendArrivalDelegatedEvidence.Partition>) async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      let facts = try await arrivalEvidence(expectedSourceIds: Set(expectedPartitions.map(\.sourceId)))
      try BackendArrivalDelegatedEvidence.validate(facts, expectedPartitions: expectedPartitions)
      return facts
    }
    public func projects() async throws -> [String]? {
      guard !stopped else { throw CancellationError() }
      var answers: [[String]] = []
      for attachment in attachments { if let ids = try await attachment.projectIds() { answers.append(ids) } }
      guard answers.count <= 1 else { throw ArrivalReceiveFailure.ownerBusy }
      guard let ids = answers.first else { return nil }
      guard Set(ids).count == ids.count else { throw ArrivalFailure.invalidWire }
      for id in ids { try CloudArrivalWire.stableId(id) }
      return ids
    }
    public func manualAccess() throws -> [ManualAccess] {
      guard !stopped else { throw CancellationError() }
      return attachments.compactMap(\.manual)
    }
    public func toolDefinitions(access: BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition] {
      guard !stopped else { throw CancellationError() }
      var result: [BackendDeckToolsDefinition] = []
      for attachment in attachments { result += try await attachment.tools(access) }
      return result
    }
    public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
      guard !stopped else { throw CancellationError() }
      if let value = try await attachmentDisposition(entry) { return value }
      return recordKinds.contains(entry.kind) ? try await records.disposition(entry) : .required
    }
    private func attachmentDisposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition? {
      guard !stopped else { throw CancellationError() }
      for attachment in attachments {
        if let value = try await attachment.disposition(entry), value != .required { return value }
      }
      return nil
    }
    public func remove(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      guard !stopped, let remove = attachments.compactMap(\.removal).first else {
        throw ArrivalReceiveFailure.unsupportedPlacement
      }
      return try await remove(entry)
    }

    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      guard !stopped else { throw CancellationError() }
      var snapshots: [ArrivalSourceSnapshot] = []
      if recordKinds.contains(kind) { snapshots.append(try await records.snapshot(projectId: projectId, kind: kind)) }
      for attachment in attachments where attachment.sourceKinds.contains(kind) {
        guard let source = attachment.source else { throw ArrivalFailure.unavailable }
        snapshots.append(try await source.snapshot(projectId: projectId, kind: kind))
      }
      guard !snapshots.isEmpty else { throw ArrivalFailure.unavailable }
      let rows = SnapshotRows(snapshots)
      return .init(scanComplete: snapshots.allSatisfy(\.scanComplete),
        entries: AsyncThrowingStream(unfolding: { try await rows.next() }))
    }
    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      guard !stopped else { throw CancellationError() }
      if entry.payloadType == "td-arrival-owned-record-1" {
        return try await records.read(entry: entry, offset: offset, maximumBytes: maximumBytes)
      }
      guard let source = attachments.first(where: { $0.payloadTypes.contains(entry.payloadType) })?.source
        ?? attachments.first(where: { $0.sourceKinds.contains(entry.kind) })?.source else { throw ArrivalFailure.unavailable }
      return try await source.read(entry: entry, offset: offset, maximumBytes: maximumBytes)
    }
    private func owner(_ entry: ArrivalEntry) throws -> any ArrivalPlacementPort {
      guard !stopped else { throw CancellationError() }
      if let port = attachments.first(where: { $0.payloadTypes.contains(entry.payloadType) })?.placement { return port }
      if entry.payloadType == "td-arrival-owned-record-1", recordKinds.contains(entry.kind) { return records }
      guard let port = attachments.first(where: { $0.placementKinds.contains(entry.kind) })?.placement else {
        throw ArrivalReceiveFailure.unsupportedPlacement
      }
      return port
    }
    public func stage(entry: ArrivalEntry) async throws { try await owner(entry).stage(entry: entry) }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await owner(entry).write(entry: entry, offset: offset, bytes: bytes)
    }
    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await owner(entry).verifyAndCommit(entry: entry)
    }
    public func abandon(entry: ArrivalEntry) async throws {
      let placement: any ArrivalPlacementPort
      do { placement = try owner(entry) }
      catch ArrivalReceiveFailure.unsupportedPlacement { return }
      try await placement.abandon(entry: entry)
    }

    private actor SnapshotRows {
      let snapshots: [ArrivalSourceSnapshot]
      var index = 0
      var iterator: AsyncThrowingStream<ArrivalEntry, Error>.Iterator?
      init(_ snapshots: [ArrivalSourceSnapshot]) { self.snapshots = snapshots }
      func next() async throws -> ArrivalEntry? {
        while index < snapshots.count {
          if iterator == nil { iterator = snapshots[index].entries.makeAsyncIterator() }
          guard var pull = iterator else { throw ArrivalFailure.unavailable }
          let next = try await pull.next(isolation: self)
          iterator = pull
          if let next { return next }
          index += 1; iterator = nil
        }
        return nil
      }
    }
  }
}
