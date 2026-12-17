import Foundation
import TerminalDeckNativeCore

/// Account-owned progress adapter. It reads authenticated complete page sets and never
/// derives presence, totals or ETA from the requesting computer.
public actor BackendArrivalW7Progress {
  public struct Presentation: Sendable {
    public let labels: CloudArrivalProgress.Labels
    public let choices: CloudArrivalProgress.DeviceChoices
    public init(labels: CloudArrivalProgress.Labels = .init(), choices: CloudArrivalProgress.DeviceChoices = .init()) {
      self.labels = labels
      self.choices = choices
    }
  }

  public struct Ports: Sendable {
    public let check: @Sendable () async throws -> Void
    public let fetch: CloudArrivalProgress.Fetch
    public let presentation: @Sendable (String) async throws -> Presentation
    public let sign: @Sendable (Data) async throws -> String
    public let submit: @Sendable (ArrivalProgressReport) async throws -> ArrivalProgressAccepted
    public let save: @Sendable (Data) throws -> Void
    public let load: @Sendable () throws -> Data?
    public let now: @Sendable () -> Int64
    public let descriptor: (@Sendable (String) async throws -> ArrivalDescriptorAnswer)?
    public init(check: @escaping @Sendable () async throws -> Void,
      fetch: @escaping CloudArrivalProgress.Fetch,
      presentation: @escaping @Sendable (String) async throws -> Presentation,
      sign: @escaping @Sendable (Data) async throws -> String,
      submit: @escaping @Sendable (ArrivalProgressReport) async throws -> ArrivalProgressAccepted,
      save: @escaping @Sendable (Data) throws -> Void, load: @escaping @Sendable () throws -> Data?,
      now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
      descriptor: (@Sendable (String) async throws -> ArrivalDescriptorAnswer)? = nil) {
      self.check = check
      self.fetch = fetch
      self.presentation = presentation
      self.sign = sign
      self.submit = submit
      self.save = save
      self.load = load
      self.now = now
      self.descriptor = descriptor
    }
  }

  private struct Journal: Codable {
    var sequence: ArrivalCounter = .zero
    var pending: [ArrivalProgressReport] = []
  }
  private let subject: String
  private let deviceId: String
  private let lifetime: CloudArrivalWriteLifetime
  private let attachment = CloudArrivalWriteLifetime()
  private let ports: Ports
  private var journal: Journal?
  private var sending = false
  private var submission: Task<ArrivalProgressAccepted, Error>?
  private var lastSubmission: ContinuousClock.Instant?
  private var stopped = false
  private var reads: [UUID: Task<CloudArrivalProgress.Model, Error>] = [:]
  private var code: [BackendArrivalCode.Key: BackendArrivalCode.Status] = [:]
  private var transferDescriptors: [String: ArrivalDescriptorAnswer] = [:]
  private struct ToolScope: Sendable {
    let scope: BackendArrivalB10Scope
    let arguments: NativeRPCValue
  }
  private enum CallScope { @TaskLocal static var current: ToolScope? }

  /// Owner facts stay separate from signed byte counters and service-authored ETA.
  public func codeStatus(_ status: BackendArrivalCode.Status) async throws {
    try await check()
    code[status.key] = status
  }

  public func codeStatuses() async throws -> [BackendArrivalCode.Status] {
    try await check()
    return code.values.sorted {
      ($0.key.projectId, $0.key.rootId, $0.key.repoId) < ($1.key.projectId, $1.key.rootId, $1.key.repoId)
    }
  }

  public init(subject: String, deviceId: String, lifetime: CloudArrivalWriteLifetime, ports: Ports) {
    self.subject = subject
    self.deviceId = deviceId
    self.lifetime = lifetime
    self.ports = ports
  }

  private func check() async throws {
    guard !stopped else { throw CancellationError() }
    try await ports.check()
    try Task.checkCancellation()
    try lifetime.check()
    try attachment.check()
    guard !stopped else { throw CancellationError() }
  }

  public func read(_ query: ArrivalPageQuery = .init()) async throws -> CloudArrivalProgress.Model {
    try await check()
    let device = query.deviceId ?? deviceId
    let ports = ports
    let id = UUID()
    let task = Task {
      let presentation = try await ports.presentation(device)
      return try await CloudArrivalProgress.read(deviceId: device, generation: query.generation,
        labels: presentation.labels, choices: presentation.choices) { device, generation, cursor in
        try await ports.check()
        let page = try await ports.fetch(device, generation, cursor)
        try await ports.check()
        return page
      }
    }
    reads[id] = task
    defer { reads[id] = nil }
    let value = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    try await check()
    return value
  }

  /// Q1 keeps service progress account-wide. Refuse restricted callers before even
  /// resolving device labels; discovery's independently scoped owner reads remain usable.
  public nonisolated func tools(access: BackendDeckToolsAppAccess,
    requireUnrestricted: @escaping @Sendable (BackendMCPCallContext) async throws -> Void,
    perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext) async throws -> Void) throws -> [BackendDeckToolsDefinition] {
    try tools(access: access, requireUnrestricted: requireUnrestricted, perform: perform,
      callerScope: nil, discoveryRead: nil)
  }

  public nonisolated func tools(access: BackendDeckToolsAppAccess,
    requireUnrestricted: @escaping @Sendable (BackendMCPCallContext) async throws -> Void,
    perform: @escaping @Sendable (ArrivalPageAction, NativeRPCContext) async throws -> Void,
    callerScope: (@Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> BackendArrivalB10Scope)?,
    discoveryRead: (@Sendable (String, NativeRPCContext) async throws -> NativeRPCValue)?) throws -> [BackendDeckToolsDefinition] {
    let recheck: @Sendable (BackendMCPCallContext) async throws -> Void = { call in
      if call.cancellation.isCancelled { throw CancellationError() }
      if let callerScope, let entered = CallScope.current {
        let current = try await callerScope(call, entered.arguments)
        try entered.scope.requireSame(current)
        try await self.requireAccountScope(current)
      }
      try await requireUnrestricted(call)
      try Task.checkCancellation()
    }
    let scope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> ArrivalPageQuery = { call, args in
      try await recheck(call)
      if call.cancellation.isCancelled { throw CancellationError() }
      return try await self.resolveQuery(args)
    }
    let definitions = try BackendArrivalProgressTools.definitions(access: access, ports: .init(scope: scope, read: { call, query in
      try await recheck(call)
      if call.cancellation.isCancelled { throw CancellationError() }
      let model = try await Self.withCall(call) { try await self.read(query) }
      try await recheck(call)
      return model
    }, action: { call, query, action in
      try await recheck(call)
      // Mutating actions operate here through the existing router, never on the
      // remote computer whose progress happened to be selected.
      try await self.validateActionTarget(query)
      let rpc = try await access.rpc(call)
      if let entered = CallScope.current {
        let expected = entered.scope.rpc
        guard rpc.requestID == expected.requestID, rpc.caller == expected.caller,
          rpc.ownerID == expected.ownerID, rpc.origin == expected.origin,
          rpc.capabilities == expected.capabilities else { throw ArrivalFailure.identityMismatch }
      }
      if call.cancellation.isCancelled { throw CancellationError() }
      try Task.checkCancellation()
      try await Self.withCall(call) {
        try await recheck(call)
        try await self.validateActionTarget(query)
        try await perform(action, rpc)
      }
    }))
    // The composed catalogue never offers the withdrawn project "Run here" (U03); the plain owner keeps join 5's
    // full set and W9's install strips it there (BackendArrivalW9Tools.install).
    let composed = callerScope != nil || discoveryRead != nil
    return try definitions.filter { !composed || $0.id != "cloud.arrival.run_here" }.map { original in
      let definition: BackendDeckToolsDefinition
      if discoveryRead != nil, ["cloud.arrival.projects", "cloud.arrival.devices"].contains(original.id) {
        // The discovery seam has no device/generation/kind query. Do not accept a
        // progress filter and quietly answer an unfiltered roster instead.
        let title = original.id == "cloud.arrival.projects" ? "Read your registered projects" : "Read your computers"
        let spec = try BackendMCPTool(id: original.id, wireName: original.wireName,
          description: title + " within your existing access.", inputSchema: .object([
            .init("type", .string("object")), .init("properties", .object([])),
            .init("additionalProperties", .bool(false))]), tier: .read)
        definition = .init(spec: spec, title: title, index: original.index, aliases: original.aliases,
          audience: original.audience, keyIndex: original.keyIndex, keyGrant: original.keyGrant, handler: original.handler)
      } else { definition = original }
      return BackendDeckToolsDefinition(spec: definition.spec, title: definition.title, index: definition.index,
        aliases: definition.aliases, audience: definition.audience, keyIndex: definition.keyIndex,
        keyGrant: definition.keyGrant) { call, arguments in
        let entered = try await callerScope?(call, arguments)
        let operation: @Sendable () async throws -> BackendMCPToolReply = {
          if let discoveryRead, ["cloud.arrival.projects", "cloud.arrival.devices"].contains(definition.id) {
            return try await Self.discovery(definition, call: call, arguments: arguments, access: access,
              scope: callerScope, entered: entered, read: discoveryRead)
          }
          let reply = try await definition.handler(call, arguments)
          // Re-prove the entered caller scope after the reply; without one, the ports already rechecked.
          if callerScope != nil { try await recheck(call) }
          if definition.id == "cloud.arrival.status", !reply.isError,
            arguments["device"].isNullish, let value = reply.structuredContent {
            let facts = try await self.codeStatuses()
            try await recheck(call)
            return .value(value.setting("code", .array(facts.map(Self.codeFact))))
          }
          return reply
        }
        if let entered {
          return try await CallScope.$current.withValue(.init(scope: entered, arguments: arguments), operation: operation)
        }
        return try await operation()
      }
    }
  }

  /// The common ids stay in W7/W9. B8 retains the actual discovery owner and its native Fence.
  private nonisolated static func discovery(_ definition: BackendDeckToolsDefinition,
    call: BackendMCPCallContext, arguments: NativeRPCValue, access: BackendDeckToolsAppAccess,
    scope: (@Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> BackendArrivalB10Scope)?,
    entered: BackendArrivalB10Scope?,
    read: @escaping @Sendable (String, NativeRPCContext) async throws -> NativeRPCValue) async throws -> BackendMCPToolReply {
    guard let scope, let entered else { throw ArrivalFailure.unavailable }
    func check() async throws {
      try Task.checkCancellation()
      guard !call.cancellation.isCancelled else { throw CancellationError() }
      try entered.requireSame(try await scope(call, arguments))
    }
    guard BackendMCPToolNames.permits(definition.id, granted: call.allowedTools)
      || BackendMCPToolNames.permits(definition.wireName, granted: call.allowedTools),
      call.allowedTiers.contains(.read) else { throw ArrivalFailure.unavailable }
    // The discovery read takes no filter. Refuse one the way every arrival tool refuses bad arguments, rather than
    // answer an unfiltered roster to a filtered question.
    if let fields = arguments.fields, !fields.isEmpty {
      throw NativeRPCError.invalidArguments("This read takes no filter; it lists everything within your access.")
    }
    try BackendDeckCoreCatalogueSchema.check(tool: definition.spec, arguments: arguments)
    try await check()
    _ = try await access.caller(call)
    try await access.authorize(call, definition.id, arguments, .read, definition.title, false)
    try await check()
    let rpc = try await access.rpc(call)
    let expected = entered.rpc
    guard rpc.requestID == expected.requestID, rpc.caller == expected.caller,
      rpc.ownerID == expected.ownerID, rpc.origin == expected.origin,
      rpc.capabilities == expected.capabilities else { throw ArrivalFailure.unavailable }
    try await check()
    let value = try await withCall(call) { try await read(definition.id, rpc) }
    try await check()
    try await access.record(call, definition.id, arguments, .object([.init("operation", .string(definition.id))]))
    try await check()
    return .value(value)
  }

  private nonisolated static func codeFact(_ status: BackendArrivalCode.Status) -> NativeRPCValue {
    .object([.init("project", .string(status.key.projectId)), .init("phase", .string(status.phase.rawValue)),
      .init("direction", .string(status.direction.rawValue)),
      .init("reason", status.reason.map { .string($0.rawValue) } ?? .null),
      .init("provider", status.providerId.map(NativeRPCValue.string) ?? .null)])
  }

  private func resolveQuery(_ args: NativeRPCValue) async throws -> ArrivalPageQuery {
    try await check()
    var device = args["device"].string
    if let asked = device {
      let labels = try await ports.presentation(deviceId).labels.devices
      if asked != deviceId, labels[asked] == nil {
        let matches = labels.filter { $0.value.caseInsensitiveCompare(asked) == .orderedSame }
        guard matches.count == 1 else { throw ArrivalFailure.unavailable }
        device = matches.first?.key
      }
    }
    try await check()
    return ArrivalPageQuery(deviceId: device,
      generation: try args["generation"].string.map { try ArrivalCounter(decimal: $0) })
  }

  private func requireAccountScope(_ scope: BackendArrivalB10Scope) throws {
    guard scope.subject == subject else { throw ArrivalFailure.identityMismatch }
    try scope.requireUnrestricted()
  }

  private nonisolated static func withCall<T: Sendable>(_ call: BackendMCPCallContext,
    operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let task = Task { try await operation() }
    let observation = call.cancellation.observe { task.cancel() }
    defer { call.cancellation.removeObserver(observation) }
    let value = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    if call.cancellation.isCancelled { throw CancellationError() }
    try Task.checkCancellation()
    return value
  }

  private func validateActionTarget(_ query: ArrivalPageQuery) async throws {
    try await check()
    guard query.deviceId == nil || query.deviceId == deviceId else { throw ArrivalFailure.unavailable }
  }

  public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try await check()
    guard index.isForAccount(subject), index.projectId == nil else { throw ArrivalFailure.identityMismatch }
    // Before placement there is no new physical evidence. Incomplete scans cannot
    // manufacture a zero report or overwrite an already verified report.
    guard let result else { return }
    guard index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
    let rows = try BackendArrivalTransferEvidence.physicalRows(inventory: index.inventory,
      entries: index.entries, result: result)
    try await report(generation: index.generation, rows: rows)
  }

  /// Only receiver-issued account evidence can bind the measured projection. A caller
  /// cannot turn public inventory counters into a verified index or choose its account.
  func transferEvidence(generation: ArrivalCounter, index: ArrivalVerifiedIndex,
    result: ArrivalReceiveResult?) async throws -> BackendArrivalTransferEvidence {
    try await check()
    guard index.isForAccount(subject), index.projectId == nil, index.generation == generation,
      let publication = index.publication, publication.generation == generation,
      publication.inventory == index.inventory else { throw ArrivalFailure.identityMismatch }
    guard index.scanComplete, index.inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
    let rows = try BackendArrivalTransferEvidence.physicalRows(inventory: index.inventory,
      entries: index.entries, result: result)
    return try await transferEvidence(generation: generation, inventory: index.inventory,
      entries: index.entries, members: index.members, rows: rows)
  }

  /// Protected waiting does not prevent an independently authenticated ordinary cut
  /// from reporting physical evidence. The receiver remains the sole cut constructor.
  func transferEvidence(generation: ArrivalCounter, cut: ArrivalCatalogClassCut,
    result: ArrivalReceiveResult?) async throws -> BackendArrivalTransferEvidence {
    try await check()
    let publication = cut.publication
    guard generation == publication.generation, publication.inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
    // G71 carries the authenticated publication, not a publicly constructible index.
    // Its publisher key alone is not an account assertion: verify the signed request.
    guard generation.value > 0, let key = publication.publisherSignPublicJwk else { throw ArrivalFailure.invalidSignature }
    let request = ArrivalPublishIndexRequest(requestId: publication.requestId, scope: "account", projectId: nil,
      parentGeneration: try .init(generation.value - 1), descriptorHash: publication.descriptorHash,
      indexBundleIds: publication.indexBundleIds, inventory: publication.inventory,
      signature: publication.signature, members: publication.members, deleteIntent: publication.deleteIntent)
    try CloudSecretsCrypto.verify(publication.signature,
      bytes: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request), key: key)
    let protected = Set(cut.protectedPartitions.map { BackendArrivalTransferEvidence.Partition($0.kind, $0.projectId) })
    let ordinary = cut.ordinaryEntries
    guard ordinary.allSatisfy({ $0.storageClass == .brain && !protected.contains(.init($0.kind, $0.projectId)) }) else {
      throw ArrivalReceiveFailure.invalidIndex
    }
    let all = publication.inventory.leaves ?? publication.inventory.kinds.map {
      ArrivalInventoryPartition(kind: $0.kind, projectId: nil, items: $0.items, bytes: $0.bytes, root: $0.root)
    }
    guard cut.protectedPartitions.allSatisfy({ all.contains($0) }) else { throw ArrivalReceiveFailure.invalidIndex }
    let rows = try BackendArrivalTransferEvidence.physicalRows(inventory: publication.inventory,
      entries: ordinary, result: result, unavailable: protected)
    // Do not open protected metadata to measure an ordinary transfer. Its complete
    // signed denominators remain waiting; they never disappear from the account.
    let ids = Set(ordinary.flatMap(\.slices).map(\.bundleId))
    let members = publication.members?.filter { ids.contains($0.bundleId) }
    return try await transferEvidence(generation: generation, inventory: publication.inventory,
      entries: ordinary, members: members, rows: rows)
  }

  private func transferEvidence(generation: ArrivalCounter, inventory: ArrivalInventory, entries: [ArrivalEntry],
    members: [ArrivalIndexMember]?, rows: [ArrivalProgressRow]) async throws -> BackendArrivalTransferEvidence {
    var parts: [ArrivalPartIdentity: BackendArrivalTransferEvidence.Part] = [:]
    if members?.isEmpty == false, ports.descriptor == nil { throw ArrivalFailure.unavailable }
    if members == nil, entries.contains(where: { !$0.slices.isEmpty }) { throw ArrivalFailure.unavailable }
    if let members, let descriptor = ports.descriptor {
      guard Set(members.map(\.bundleId)).count == members.count else { throw ArrivalReceiveFailure.invalidIndex }
      for member in members {
        try await check()
        let answer: ArrivalDescriptorAnswer
        if let saved = transferDescriptors[member.bundleId] { answer = saved }
        else { answer = try await descriptor(member.bundleId) }
        try await check()
        try answer.validate()
        guard answer.descriptor.bundleId == member.bundleId, answer.descriptorHash == member.descriptorHash else {
          throw ArrivalFailure.checksumMismatch
        }
        try CloudArrivalBundle.verifyDescriptor(answer.descriptor, subject: subject, authorKey: answer.authorSignPublicJwk)
        transferDescriptors[member.bundleId] = answer
        let value = answer.descriptor
        let partition = BackendArrivalTransferEvidence.Partition(value.kind, inventory.leaves == nil ? nil : value.projectId)
        guard rows.contains(where: { $0.kind == partition.kind && $0.projectId == partition.projectId }) else {
          throw ArrivalReceiveFailure.invalidIndex
        }
        for part in value.parts {
          parts[.init(bundleId: value.bundleId, partNumber: part.n)] = .init(partition: partition, bytes: part.bytes.value)
        }
      }
    }
    return .init(generation: generation, root: inventory.root, rows: rows, parts: parts)
  }

  func transferTime() async throws -> Int64 { try await check(); return ports.now() }

  private struct PartitionKey: Hashable {
    let kind: String
    let projectId: String?
  }
  private struct ReceiptKey: Hashable {
    let recordId: String
    let versionId: String
  }

  /// Pure evidence projection, also used by synthetic tests without constructing an
  /// unverified ArrivalVerifiedIndex. Partition roots remain the signed catalog roots.
  public static func rows(inventory: ArrivalInventory, entries: [ArrivalEntry], scanComplete: Bool,
    receipts: [ArrivalPlacementReceipt], absences: [(ArrivalEntry, ArrivalLocalDisposition)],
    retained: [ArrivalRetainedItem] = []) throws -> [ArrivalProgressRow] {
    guard scanComplete, inventory.complete else { throw ArrivalReceiveFailure.incompleteScan }
    let partitions = inventory.leaves ?? inventory.kinds.map {
      ArrivalInventoryPartition(kind: $0.kind, projectId: nil, items: $0.items, bytes: $0.bytes, root: $0.root)
    }
    // Large real catalogs must not compare every receipt with every entry.
    let groupedEntries = Dictionary(grouping: entries) {
      PartitionKey(kind: $0.kind, projectId: inventory.leaves == nil ? nil : $0.projectId)
    }
    let groupedReceipts = Dictionary(grouping: receipts) { ReceiptKey(recordId: $0.recordId, versionId: $0.versionId) }
    let groupedAbsences = Dictionary(grouping: absences) { ReceiptKey(recordId: $0.0.recordId, versionId: $0.0.versionId) }
    return try partitions.map { partition in
      let members = groupedEntries[PartitionKey(kind: partition.kind, projectId: partition.projectId)] ?? []
      let proof = try ArrivalWholeSetProof.records(members)
      guard proof.count == partition.items.value, proof.bytes == partition.bytes.value, proof.root == partition.root else {
        throw ArrivalReceiveFailure.invalidIndex
      }
      var arrivedItems: Int64 = 0, arrivedBytes: Int64 = 0, absentItems: Int64 = 0, absentBytes: Int64 = 0
      var absenceReasons = Set<String>()
      for entry in members {
        let key = ReceiptKey(recordId: entry.recordId, versionId: entry.versionId)
        let absent = (groupedAbsences[key] ?? []).filter { $0.0 == entry }
        let placed = (groupedReceipts[key] ?? []).filter {
          $0.rawSha256 == entry.rawSha256 && $0.normalizedSha256 == entry.normalizedSha256 }
        guard absent.count <= 1, placed.count <= 1, absent.isEmpty || placed.isEmpty else { throw ArrivalFailure.invalidLayout }
        if let reason = absent.first?.1 {
          guard reason == .notOnThisDevice || reason == .syncOff else { throw ArrivalFailure.invalidLayout }
          absenceReasons.insert(reason.rawValue)
          absentItems += 1
          absentBytes += entry.rawBytes.value
        } else if !placed.isEmpty {
          arrivedItems += 1
          arrivedBytes += entry.rawBytes.value
        }
      }
      guard absenceReasons.count <= 1 else { throw ArrivalFailure.invalidLayout }
      let waitingItems = partition.items.value - arrivedItems - absentItems
      let waitingBytes = partition.bytes.value - arrivedBytes - absentBytes
      let satisfied = waitingItems == 0 && waitingBytes == 0
      let memberIds = Set(members.map(\.recordId))
      let blocked = retained.filter { memberIds.contains($0.recordId) }
      let reason = blocked.contains { $0.reason == "disk_space" } ? "space"
        : blocked.contains { $0.reason == "unsupported" } ? "unsupported" : "checking"
      let needed = try blocked.compactMap(\.neededBytes).max().map(ArrivalCounter.init)
      let absence = try absenceReasons.first.map { reason in
        try ArrivalLocalAbsence(items: ArrivalCounter(absentItems), bytes: ArrivalCounter(absentBytes),
          reason: reason, verified: satisfied)
      }
      return try ArrivalProgressRow(kind: partition.kind, projectId: partition.projectId, targetRoot: partition.root,
        verifiedRoot: satisfied && absence == nil ? partition.root : nil,
        arrivedItems: ArrivalCounter(arrivedItems), arrivedBytes: ArrivalCounter(arrivedBytes),
        arrivingItems: .zero, arrivingBytes: .zero,
        waitingItems: ArrivalCounter(waitingItems), waitingBytes: ArrivalCounter(waitingBytes),
        transferBytesDone: .zero, transferBytesTotal: .zero,
        reason: absence?.reason ?? (satisfied ? nil : reason), neededBytes: needed, localAbsence: absence)
    }
  }

  /// Save the next signed batch before delivery. Retries replay exactly that batch;
  /// there is one sequence owner and no second content transfer pump.
  public func report(generation: ArrivalCounter, rows: [ArrivalProgressRow]) async throws {
    // The wire requires a sample even for final placement facts. Zero active time
    // supplies no rate evidence; only E8's successful active transfers may use measuredReport.
    let sample = ArrivalProgressSample(at: ports.now(), transferredBytes: .zero, activeMilliseconds: 0)
    try await enqueue(generation: generation, rows: rows, direction: "download", sample: sample)
  }

  /// E8's boundary: the common sender/receiver supplies successful ACTIVE byte/time facts.
  /// This adapter does not observe transfers, infer an ETA or run another pump.
  public func measuredReport(generation: ArrivalCounter, rows: [ArrivalProgressRow], direction: String,
    sample: ArrivalProgressSample) async throws {
    try await check()
    guard ["upload", "download"].contains(direction), sample.transferredBytes.value > 0,
      sample.activeMilliseconds > 0, sample.at >= 0 else { throw ArrivalFailure.invalidWire }
    try await enqueue(generation: generation, rows: rows, direction: direction, sample: sample)
  }

  private func enqueue(generation: ArrivalCounter, rows: [ArrivalProgressRow], direction: String,
    sample: ArrivalProgressSample) async throws {
    try await check()
    guard !sending else { throw ArrivalReceiveFailure.ownerBusy }
    sending = true
    defer { sending = false }
    if journal == nil {
      journal = try ports.load().map { try CloudArrivalWire.decode(Journal.self, from: $0) } ?? Journal()
    }
    // A newer verified catalog supersedes an undelivered old-generation report.
    // Its sequence is retained; stale evidence must never block current evidence.
    if var saved = journal, let pending = saved.pending.first, pending.generation != generation {
      guard pending.generation < generation else { throw ArrivalFailure.invalidWire }
      saved.pending.removeAll()
      try persist(saved)
    }
    try await flush()
    let offsets = rows.isEmpty ? [0] : Array(stride(from: 0, to: rows.count, by: 200))
    for offset in offsets {
      try await check()
      guard var next = journal, next.sequence.value < Int64.max else { throw ArrivalFailure.invalidWire }
      next.sequence = try ArrivalCounter(next.sequence.value + 1)
      // One measured event is counted once even when its row set needs several wire pages.
      let batchSample = offset == 0 ? sample
        : ArrivalProgressSample(at: sample.at, transferredBytes: .zero, activeMilliseconds: 0)
      let unsigned = ArrivalProgressReport(requestId: UUID().uuidString.lowercased(), generation: generation,
        reportSeq: next.sequence, mode: "full", direction: direction, rows: Array(rows[offset..<min(offset + 200, rows.count)]),
        sample: batchSample, signature: "")
      let signature = try await ports.sign(Self.signingBytes(subject: subject, report: unsigned))
      try await check()
      let report = try CloudArrivalProgress.report(requestId: unsigned.requestId, generation: generation,
        reportSeq: next.sequence, mode: "full", direction: direction, rows: unsigned.rows, sample: batchSample, signature: signature)
      next.pending = [report]
      try persist(next)
      try await flush()
    }
  }

  public static func signingBytes(subject: String, report: ArrivalProgressReport) throws -> Data {
    let value = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(report)).removing("signature")
    let body = NativeRPCValue.object([.init("sub", .string(subject)), .init("report", value)])
    return Data("TD-ARRIVAL-PROGRESS-2\n".utf8) + (try CloudSyncCanonical.encode(CloudValue(body)))
  }

  private func persist(_ next: Journal) throws {
    let data = try CloudArrivalWire.encode(next)
    // The actual journal writer holds the same account lease through atomic save.
    try lifetime.withMutation {
      try attachment.withMutation {
        if let entered = CallScope.current {
          try entered.scope.withCurrentGrant { try ports.save(data) }
        } else { try ports.save(data) }
      }
    }
    journal = next
  }

  private func flush() async throws {
    while let report = journal?.pending.first {
      try await check()
      let ports = ports
      let earliest = lastSubmission?.advanced(by: .seconds(1))
      let task = Task {
        // Event-driven throttling, never a polling loop. Stop cancels the wait.
        if let earliest { try await ContinuousClock().sleep(until: earliest) }
        try Task.checkCancellation()
        try await self.check()
        self.lastSubmission = ContinuousClock().now
        return try await ports.submit(report)
      }
      submission = task
      let answer: ArrivalProgressAccepted
      do {
        answer = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
        submission = nil
      } catch {
        submission = nil
        throw error
      }
      try await check()
      guard answer.accepted, answer.requestId == report.requestId, answer.reportSeq >= report.reportSeq,
        var next = journal else { throw ArrivalFailure.invalidWire }
      next.sequence = max(next.sequence, answer.reportSeq)
      next.pending.removeFirst()
      if answer.reportSeq > report.reportSeq {
        // A server high-water answer acknowledges the sequence, not these rows.
        // Re-sign above it rather than pretending ignored evidence was accepted.
        guard next.sequence.value < Int64.max else { throw ArrivalFailure.invalidWire }
        next.sequence = try ArrivalCounter(next.sequence.value + 1)
        let unsigned = ArrivalProgressReport(requestId: UUID().uuidString.lowercased(), generation: report.generation,
          reportSeq: next.sequence, mode: report.mode, direction: report.direction, rows: report.rows,
          sample: report.sample, signature: "", readiness: report.readiness)
        let signature = try await ports.sign(Self.signingBytes(subject: subject, report: unsigned))
        try await check()
        next.pending = [try CloudArrivalProgress.report(requestId: unsigned.requestId, generation: report.generation,
          reportSeq: next.sequence, mode: report.mode, direction: report.direction, rows: report.rows,
          sample: report.sample, signature: signature, readiness: report.readiness)]
      }
      try persist(next)
    }
  }

  public func stop() {
    stopped = true
    attachment.invalidate()
    submission?.cancel()
    for task in reads.values { task.cancel() }
    code.removeAll()
    transferDescriptors.removeAll()
  }

  /// Account composition awaits the cancelled owners; the original cancellation API remains available.
  public func stopAndDrain() async {
    stop()
    let sending = submission
    let pending = Array(reads.values)
    if let sending { _ = await sending.result }
    for task in pending { _ = await task.result }
    submission = nil
    reads.removeAll()
  }
}
