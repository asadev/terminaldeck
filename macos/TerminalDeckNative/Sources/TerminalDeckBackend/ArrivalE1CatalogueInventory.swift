import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// An explicit kind/project cut. Only the registered owner's exhausted stream can prove zero.
/// A failed owner leaves its authenticated Cloud partition in place, including its exact root.
public actor ArrivalE1CatalogueInventory {
  public struct Partition: Hashable, Sendable {
    public let kind: String
    public let projectId: String?
    public init(kind: String, projectId: String?) { self.kind = kind; self.projectId = projectId }
  }

  /// The expected closure comes from registration, independently of the facts returned by owners.
  public struct Evidence: Sendable {
    public let facts: [BackendArrivalDelegatedEvidence.Fact]
    public let expectedSourceIds: Set<String>
    public init(facts: [BackendArrivalDelegatedEvidence.Fact], expectedSourceIds: Set<String>) {
      self.facts = facts; self.expectedSourceIds = expectedSourceIds
    }
    public static func capture(_ attachments: [BackendArrivalComposition.Attachment],
      expectedSourceIds: Set<String>) async throws -> Evidence {
      var facts: [BackendArrivalDelegatedEvidence.Fact] = []
      guard Set(attachments.map(\.id)).count == attachments.count else { throw ArrivalFailure.invalidWire }
      for attachment in attachments {
        try Task.checkCancellation()
        if attachment.sourceKinds.isEmpty && attachment.arrivalEvidence == nil { continue }
        guard let read = attachment.arrivalEvidence else { throw ArrivalFailure.unavailable }
        facts += try await read()
      }
      try Task.checkCancellation()
      try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expectedSourceIds)
      return .init(facts: facts, expectedSourceIds: expectedSourceIds)
    }
  }

  public struct Cut: Sendable {
    public let projects: Set<String>
    public let coverage: Set<Partition>
    public let entries: [ArrivalEntry]
    public let inventory: ArrivalInventory
    public let failed: Set<Partition>
    public let evidence: Evidence?
    public var complete: Bool { failed.isEmpty }
  }
  public struct Ports: Sendable {
    public let check: @Sendable () async throws -> Void
    public let kinds: @Sendable () async throws -> Set<String>
    public let projects: @Sendable () async throws -> [String]?
    public let snapshot: @Sendable (String, String?) async throws -> ArrivalSourceSnapshot
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    public init(check: @escaping @Sendable () async throws -> Void,
      kinds: @escaping @Sendable () async throws -> Set<String>,
      projects: @escaping @Sendable () async throws -> [String]?,
      snapshot: @escaping @Sendable (String, String?) async throws -> ArrivalSourceSnapshot,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition) {
      self.check = check; self.kinds = kinds; self.projects = projects
      self.snapshot = snapshot; self.disposition = disposition
    }
  }
  private let ports: Ports
  private let requireEvidence: Bool
  private var evidence: (@Sendable () async throws -> Evidence)?
  private var cut: Cut?
  private var publicationProjects: Set<String>?
  private var scanning = false
  private var scanTask: Task<Bool, any Error>?
  private var stopped = false
  private var revision: UInt64 = 0
  private var drainers: [CheckedContinuation<Void, Never>] = []

  /// Old callers retain the full-stream API. Production explicitly requires the G07 closure.
  public init(ports: Ports, requireEvidence: Bool = false) {
    self.ports = ports; self.requireEvidence = requireEvidence
  }
  public func bindArrivalEvidence(_ read: @escaping @Sendable () async throws -> Evidence) throws {
    guard !stopped else { throw CancellationError() }
    revision += 1; evidence = read; cut = nil; publicationProjects = nil
  }
  public func stop() async {
    stopped = true; revision += 1; evidence = nil; cut = nil; publicationProjects = nil
    scanTask?.cancel()
    if scanning { await withCheckedContinuation { drainers.append($0) } }
  }
  private func check(_ token: UInt64) async throws {
    try Task.checkCancellation()
    try await ports.check()
    guard !stopped, revision == token else { throw CancellationError() }
    try Task.checkCancellation()
  }
  private func finishScan() {
    scanning = false; scanTask = nil
    let waiting = drainers; drainers.removeAll()
    for waiter in waiting { waiter.resume() }
  }

  private static func grouped(_ evidence: Evidence) throws -> [Partition: [BackendArrivalDelegatedEvidence.Fact]] {
    try BackendArrivalDelegatedEvidence.validate(evidence.facts, expectedSourceIds: evidence.expectedSourceIds)
    var result: [Partition: [BackendArrivalDelegatedEvidence.Fact]] = [:]
    for fact in evidence.facts {
      try CloudArrivalWire.stableId(fact.kind)
      if let project = fact.projectId { try CloudArrivalWire.stableId(project) }
      if case .complete(let items, let bytes, let root) = fact.coverage {
        guard items >= 0, bytes >= 0 else { throw ArrivalFailure.invalidWire }
        try CloudArrivalWire.hash(root)
      }
      result[.init(kind: fact.kind, projectId: fact.projectId), default: []].append(fact)
    }
    return result
  }
  private static func fingerprint(_ evidence: Evidence) throws -> String {
    let facts = try evidence.facts.map { fact -> String in
      let coverage: NativeRPCValue
      switch fact.coverage {
      case .complete(let items, let bytes, let root):
        coverage = .array([.string("complete"), .string(String(items)), .string(String(bytes)), .string(root)])
      case .failed(let code): coverage = .array([.string("failed"), .string(code)])
      }
      return String(decoding: try CloudArrivalWire.encode(CloudValue(.array([
        .string(fact.sourceId), .string(fact.kind), fact.projectId.map(NativeRPCValue.string) ?? .null, coverage
      ]))), as: UTF8.self)
    }.sorted()
    var digest = SHA256()
    digest.update(data: Data("td-arrival-owner-closure-1\n".utf8))
    for source in evidence.expectedSourceIds.sorted() {
      digest.update(data: try CloudArrivalWire.encode(source))
      digest.update(data: Data([10]))
    }
    digest.update(data: Data("facts\n".utf8))
    for fact in facts {
      digest.update(data: Data(fact.utf8))
      digest.update(data: Data([10]))
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
  private func readEvidence(_ token: UInt64) async throws -> Evidence? {
    try await check(token)
    guard let evidence else {
      if requireEvidence { throw ArrivalFailure.unavailable }
      return nil
    }
    let value = try await evidence()
    try await check(token)
    _ = try Self.grouped(value)
    return value
  }
  private static func scopes(_ projects: Set<String>) -> Set<Partition> {
    Set(BackendArrivalCatalogRuntime.contentKinds.flatMap { kind in
      ([nil] + projects.sorted().map(Optional.some)).map { Partition(kind: kind, projectId: $0) }
    })
  }
  private static func verify(_ fact: BackendArrivalDelegatedEvidence.Fact, entries: [ArrivalEntry]) throws {
    guard case .complete(let items, let bytes, let root) = fact.coverage else { throw ArrivalReceiveFailure.incompleteScan }
    let actual = try ArrivalWholeSetProof.records(entries.filter { $0.removed == nil })
    guard actual.count == items, actual.bytes == bytes, actual.root == root else { throw ArrivalFailure.checksumMismatch }
  }

  public func scan() async throws -> Bool {
    guard !stopped else { throw CancellationError() }
    guard !scanning else { throw ArrivalReceiveFailure.ownerBusy }
    scanning = true; revision += 1; cut = nil; publicationProjects = nil
    let token = revision
    let task = Task { try await self.performScan(token) }
    scanTask = task
    defer { finishScan() }
    return try await withTaskCancellationHandler(operation: {
      do {
        let complete = try await task.value
        try await check(token)
        return complete
      } catch { cut = nil; throw error }
    }, onCancel: { task.cancel() })
  }
  private func performScan(_ token: UInt64) async throws -> Bool {
    try await check(token)
    let kinds = try await ports.kinds()
    guard BackendArrivalCatalogRuntime.contentKinds.isSubset(of: kinds), let registered = try await ports.projects(),
      Set(registered).count == registered.count else { throw ArrivalReceiveFailure.incompleteScan }
    for id in registered { try CloudArrivalWire.stableId(id) }
    let projects = Set(registered), expected = Self.scopes(Set(registered))
    let capturedEvidence = try await readEvidence(token)
    let facts = try capturedEvidence.map(Self.grouped)
    if let facts {
      guard Set(facts.keys).isSubset(of: expected) else { throw ArrivalFailure.invalidWire }
    }
    var coverage = Set<Partition>(), failed = Set<Partition>(), entries: [ArrivalEntry] = []
    for partition in Self.ordered(expected) {
      try await check(token)
      if let facts {
        guard let owners = facts[partition], !owners.isEmpty else { failed.insert(partition); continue }
        if owners.contains(where: { if case .failed = $0.coverage { return true }; return false }) {
          failed.insert(partition); continue
        }
        // ArrivalSourcePort has no per-source entry identity. Several disjoint roots sharing
        // this partition need their owner's entry attribution; roots cannot be added as hashes.
        guard owners.count == 1 else { throw ArrivalFailure.unavailable }
      }
      do {
        let snapshot = try await ports.snapshot(partition.kind, partition.projectId)
        guard snapshot.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
        var rows: [ArrivalEntry] = []
        for try await entry in snapshot.entries {
          try await check(token)
          try entry.validate()
          guard entry.kind == partition.kind, entry.projectId == partition.projectId else { throw ArrivalFailure.invalidWire }
          guard try await ports.disposition(entry) == .required else { throw ArrivalReceiveFailure.incompleteScan }
          rows.append(entry)
        }
        if let fact = facts?[partition]?.first { try Self.verify(fact, entries: rows) }
        _ = try ArrivalWholeSetProof.records(rows)
        entries += rows; coverage.insert(partition)
      } catch is CancellationError { throw CancellationError() }
      catch {
        // The compatible full-stream path still reports its original error. The evidence path
        // keeps independent successful partitions but cannot use this cut for parent zero.
        guard capturedEvidence != nil else { throw error }
        failed.insert(partition)
      }
    }
    let finalKinds = try await ports.kinds(), finalProjects = try await ports.projects()
    try await check(token)
    guard finalKinds == kinds, let finalProjects, Set(finalProjects) == projects,
      finalProjects.count == projects.count else { throw ArrivalReceiveFailure.incompleteScan }
    if let capturedEvidence {
      guard let final = try await readEvidence(token),
        try Self.fingerprint(final) == Self.fingerprint(capturedEvidence) else { throw ArrivalReceiveFailure.incompleteScan }
      // Evidence callbacks may suspend in their actual owner. Re-read registration after that
      // last suspension as well; the pre-evidence registry read cannot close this cut.
      let closedKinds = try await ports.kinds(), closedProjects = try await ports.projects()
      guard closedKinds == kinds, let closedProjects, Set(closedProjects) == projects,
        closedProjects.count == projects.count else { throw ArrivalReceiveFailure.incompleteScan }
    }
    try await check(token)
    let complete = coverage == expected && failed.isEmpty
    let inventory = try Self.measured(entries, expectedKinds: BackendArrivalCatalogRuntime.contentKinds,
      coverage: coverage, complete: complete)
    cut = .init(projects: projects, coverage: coverage, entries: CloudArrivalAccountCatalog.ordered(entries),
      inventory: inventory, failed: failed.union(expected.subtracting(coverage)), evidence: capturedEvidence)
    return complete
  }

  private nonisolated static func ordered(_ coverage: Set<Partition>) -> [Partition] {
    coverage.sorted {
      [$0.kind, $0.projectId ?? ""].lexicographicallyPrecedes([$1.kind, $1.projectId ?? ""]) {
        $0.utf16.lexicographicallyPrecedes($1.utf16)
      }
    }
  }
  private nonisolated static func measured(_ entries: [ArrivalEntry], expectedKinds: Set<String>,
    coverage: Set<Partition>, complete: Bool) throws -> ArrivalInventory {
    let base = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: expectedKinds, complete: complete)
    let active = entries.filter { $0.removed == nil }
    let leaves = try Self.ordered(coverage).map { partition in
      let root = try ArrivalWholeSetProof.records(active.filter { $0.kind == partition.kind && $0.projectId == partition.projectId })
      return try ArrivalInventoryPartition(kind: partition.kind, projectId: partition.projectId,
        items: .init(root.count), bytes: .init(root.bytes), root: root.root)
    }
    let inventory = ArrivalInventory(complete: complete, items: base.items, bytes: base.bytes, root: base.root,
      kinds: base.kinds, leaves: leaves)
    try inventory.validate()
    return inventory
  }
  public nonisolated static func inventory(_ entries: [ArrivalEntry], expectedKinds: Set<String>, projects: Set<String>,
    preserving known: ArrivalInventory?) throws -> ArrivalInventory {
    var coverage = Set((known?.leaves ?? []).map { Partition(kind: $0.kind, projectId: $0.projectId) })
    for kind in expectedKinds.union(entries.map(\.kind)) {
      coverage.insert(.init(kind: kind, projectId: nil))
      for project in projects { coverage.insert(.init(kind: kind, projectId: project)) }
    }
    coverage.formUnion(entries.map { Partition(kind: $0.kind, projectId: $0.projectId) })
    return try measured(entries, expectedKinds: expectedKinds, coverage: coverage, complete: true)
  }

  public func publicationInventory(_ entries: [ArrivalEntry], expectedKinds: Set<String>,
    preserving known: ArrivalInventory?) async throws -> ArrivalInventory {
    let token = revision
    try await check(token)
    if let known {
      guard expectedKinds.isSubset(of: Set(known.kinds.map(\.kind))) else { throw ArrivalReceiveFailure.incompleteScan }
      guard let evidence = try await readEvidence(token) else {
        return try Self.inventory(entries, expectedKinds: expectedKinds, projects: [], preserving: known)
      }
      guard known.complete, let registered = try await ports.projects(), Set(registered).count == registered.count else {
        throw ArrivalReceiveFailure.incompleteScan
      }
      for project in registered { try CloudArrivalWire.stableId(project) }
      let facts = try Self.grouped(evidence)
      guard Set(facts.keys).isSubset(of: Self.scopes(Set(registered))) else { throw ArrivalFailure.invalidWire }
      guard let knownLeaves = known.leaves else { throw ArrivalFailure.unavailable }
      var coverage = Set(knownLeaves.map { Partition(kind: $0.kind, projectId: $0.projectId) })
      coverage.formUnion(entries.map { Partition(kind: $0.kind, projectId: $0.projectId) })
      for (partition, owners) in facts where owners.count == 1 {
        if case .complete(let items, let bytes, let root) = owners[0].coverage, items == 0 {
          let empty = try ArrivalWholeSetProof.records([])
          guard bytes == 0, root == empty.root else { throw ArrivalFailure.checksumMismatch }
          coverage.insert(partition)
        }
      }
      let inventory = try Self.measured(entries, expectedKinds: expectedKinds, coverage: coverage, complete: true)
      for leaf in knownLeaves {
        let partition = Partition(kind: leaf.kind, projectId: leaf.projectId)
        let owners = facts[partition] ?? []
        let unavailable = owners.isEmpty || owners.contains { if case .failed = $0.coverage { return true }; return false }
        if unavailable {
          guard inventory.leaves?.contains(leaf) == true else { throw ArrivalReceiveFailure.incompleteScan }
        }
      }
      try await check(token)
      return inventory
    }
    guard let publicationProjects, let registered = try await ports.projects(),
      Set(registered) == publicationProjects, registered.count == publicationProjects.count else { throw ArrivalReceiveFailure.incompleteScan }
    try await check(token)
    return try Self.inventory(entries, expectedKinds: expectedKinds, projects: publicationProjects, preserving: nil)
  }
  /// Partial evidence is inspectable without granting bootstrap or required-set completion.
  public func capturedIncludingFailures() async throws -> Cut {
    let token = revision
    try await check(token)
    guard let cut, !scanning else { throw ArrivalReceiveFailure.incompleteScan }
    return cut
  }
  public func captured() async throws -> Cut {
    let cut = try await capturedIncludingFailures()
    guard cut.complete else { throw ArrivalReceiveFailure.incompleteScan }
    return cut
  }
  public func bootstrap(_ observed: [ArrivalEntry], deviceId: String,
    pack: @Sendable ([ArrivalEntry]) async throws -> [ArrivalEntry]) async throws -> [ArrivalEntry] {
    let token = revision, captured = try await captured()
    cut = nil; publicationProjects = nil
    let entries = try CloudArrivalAccountCatalog.union(known: captured.entries, observed: observed, intent: nil, deviceId: deviceId)
    let packed = try await pack(entries)
    // A packer may change class epoch and sealed slices, never the captured original or value.
    guard try Set(entries.map(BackendArrivalBatcher.logicalHash)) == Set(packed.map(BackendArrivalBatcher.logicalHash)),
      packed.count == entries.count else { throw ArrivalFailure.checksumMismatch }
    try await check(token)
    publicationProjects = captured.projects
    return packed
  }
}

public enum ArrivalE1CatalogueIO {
  public static func batcher(_ context: BackendArrivalComposition.AttachmentContext,
    identity: BackendCloudAccountIdentity) async -> BackendArrivalBatcher {
    let routes = await context.engine.routes, sender = await context.engine.sender
    let journal = await context.engine.journal, unlock = await context.engine.unlock
    let cache = BackendArrivalPackedMap(directory: context.directory.appendingPathComponent("packed"), lifetime: context.lifetime)
    return BackendArrivalBatcher(subject: context.subject, deviceId: context.device.deviceId, ports: .init(
      check: { try await context.check() }, key: { try await unlock.rootKey(storageClass: $0, keyEpoch: $1) },
      sign: { bytes in
        try await context.check()
        let signature = try await identity.signDevicePayload(bytes, deviceId: context.device.deviceId)
        try await context.check(); return CloudSecretsCrypto.encode(signature)
      }, read: { try await routes.read(entry: $0, offset: $1, maximumBytes: $2) }, send: { bundle, priority in
        try await context.check()
        _ = try await sender.send(descriptor: bundle.descriptor, priority: priority)
      }, stage: { bundle, priority in
        try await context.check()
        guard bundle.descriptor.parts.count == 1, let part = bundle.descriptor.parts.first else { throw ArrivalFailure.invalidLayout }
        try await journal.stage(bundleId: bundle.descriptor.bundleId, part: part, ciphertext: bundle.ciphertext)
        _ = try await journal.save(account: context.subject, descriptor: bundle.descriptor, priority: priority)
      }, resume: { id in try await context.check(); _ = try await sender.resume(bundleId: id) },
      cached: { try await cache.read($0) }, save: { try await cache.save($0, $1) }))
  }
}
