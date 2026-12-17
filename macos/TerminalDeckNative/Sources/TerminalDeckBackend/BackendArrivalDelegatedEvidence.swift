import Foundation
import TerminalDeckNativeCore

/// Immutable observations of registered owners. A complete fact proves that owner's cut only;
/// neither it nor a failed fact is deletion authority, a placement receipt or a verified catalog.
public enum BackendArrivalDelegatedEvidence {
  public enum Coverage: Equatable, Sendable {
    case complete(items: Int64, bytes: Int64, root: String)
    case failed(code: String)
  }

  public struct Fact: Equatable, Sendable {
    public let sourceId: String
    public let kind: String
    public let projectId: String?
    public let coverage: Coverage
    public init(sourceId: String, kind: String, projectId: String?, coverage: Coverage) {
      self.sourceId = sourceId
      self.kind = kind
      self.projectId = projectId
      self.coverage = coverage
    }
    public var partition: Partition { .init(sourceId: sourceId, kind: kind, projectId: projectId) }
  }

  /// One source may contribute several kinds/projects. Two owners must not claim the same tuple.
  /// Source ids are opaque retained ids (including W1's slash-separated ids), never local paths.
  public struct Partition: Hashable, Sendable {
    public let sourceId: String
    public let kind: String
    public let projectId: String?
    public init(sourceId: String, kind: String, projectId: String?) {
      self.sourceId = sourceId
      self.kind = kind
      self.projectId = projectId
    }
  }

  public static func validate(_ facts: [Fact], expectedSourceIds: Set<String>) throws {
    for id in expectedSourceIds { try sourceId(id) }
    var partitions = Set<Partition>()
    var items: Int64 = 0, bytes: Int64 = 0
    for fact in facts {
      try sourceId(fact.sourceId)
      try CloudArrivalWire.stableId(fact.kind)
      if let project = fact.projectId { try CloudArrivalWire.stableId(project) }
      guard BackendArrivalCatalogRuntime.contentKinds.contains(fact.kind),
        expectedSourceIds.contains(fact.sourceId), partitions.insert(fact.partition).inserted else {
        throw ArrivalFailure.invalidWire
      }
      switch fact.coverage {
      case .complete(let count, let length, let root):
        try CloudArrivalWire.hash(root)
        guard count >= 0, length >= 0, count != 0 || length == 0,
          items <= Int64.max - count, bytes <= Int64.max - length else { throw ArrivalFailure.invalidLayout }
        items += count
        bytes += length
      case .failed(let code):
        // Only stable reason codes may cross this seam, never underlying errors, paths or values.
        guard !code.isEmpty, code.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0)
          || $0 == 95 || $0 == 45 }) else { throw ArrivalFailure.invalidWire }
      }
    }
    guard Set(facts.map(\.sourceId)) == expectedSourceIds else { throw ArrivalFailure.unavailable }
  }

  /// Use the stronger overload when the registry also knows every kind/project partition. The
  /// source-id-only contract cannot detect a missing second partition from an otherwise present owner.
  public static func validate(_ facts: [Fact], expectedPartitions: Set<Partition>) throws {
    try validate(facts, expectedSourceIds: Set(expectedPartitions.map(\.sourceId)))
    let actual = Set(facts.map(\.partition))
    guard actual.isSubset(of: expectedPartitions) else { throw ArrivalFailure.invalidWire }
    guard actual == expectedPartitions else { throw ArrivalFailure.unavailable }
  }

  /// The actual classifier's handover for one W1 delegated path. Targets reference already measured
  /// partitions; they are not counted again when several paths reach the same raw/code owner.
  public struct Delegation: Sendable {
    public let sourceId: String
    public let path: PortablePath
    public let targets: Set<Partition>
    public init(sourceId: String, path: PortablePath, targets: Set<Partition>) {
      self.sourceId = sourceId
      self.path = path
      self.targets = targets
    }
  }

  /// Adapts a whole immutable W1 inventory/result cut, including the actual delegation closure.
  /// Callers supply target facts from those real owners and zero facts from explicit rootless
  /// registry coverage. This helper does no IO, stores no replacement inventory and makes no ids.
  /// It must run under the capture owner's current account/root reservation before acknowledgement.
  public static func projectFacts(inventory: BackendArrivalW1Projects.Inventory,
    results: [BackendArrivalProjects.Result], delegations: [Delegation],
    ownerFacts: [Fact], emptyFacts: [Fact] = []) throws -> [Fact] {
    guard Set(results.map(\.sourceId)).count == results.count,
      Set(results.map(\.sourceId)) == Set(inventory.roots.map(\.sourceId)) else {
      throw ArrivalFailure.unavailable
    }
    var facts: [Fact] = [], entries: [ArrivalEntry] = []
    var paths: [String: Set<PortablePath>] = [:]
    var capturedPaths: [CapturedPath: String] = [:]
    for root in inventory.roots {
      guard let result = results.first(where: { $0.sourceId == root.sourceId }),
        !result.declaredKinds.isEmpty, Set(result.declaredKinds).count == result.declaredKinds.count,
        result.declaredKinds.contains(root.kind) else { throw ArrivalFailure.invalidWire }
      let delegated = Set(result.delegated)
      guard delegated.count == result.delegated.count else { throw ArrivalFailure.invalidWire }
      for path in delegated {
        try path.validate()
        guard contains(root.path, path), path != root.path,
          !delegated.contains(where: { $0 != path && contains($0, path) }) else { throw ArrivalFailure.invalidWire }
      }
      paths[root.sourceId] = delegated
      for file in result.files {
        try file.entry.validate()
        guard let path = file.entry.path, contains(root.path, path), file.entry.projectId == root.path.projectId,
          result.declaredKinds.contains(file.entry.kind), file.entry.removed == nil,
          !delegated.contains(where: { contains($0, path) }) else { throw ArrivalFailure.invalidWire }
        let key = CapturedPath(kind: file.entry.kind, path: path)
        // Embedded secret fields can share a document path within one source. Two roots
        // cannot claim that same path/kind under different source-derived record ids.
        if let source = capturedPaths[key], source != root.sourceId { throw ArrivalFailure.invalidWire }
        capturedPaths[key] = root.sourceId
        entries.append(file.entry)
      }
      for kind in result.declaredKinds {
        let coverage: Coverage
        if result.complete && result.failures.isEmpty {
          let proof = try ArrivalWholeSetProof.records(result.files.filter { $0.entry.kind == kind }.map(\.entry))
          coverage = .complete(items: proof.count, bytes: proof.bytes, root: proof.root)
        } else { coverage = .failed(code: "scan_incomplete") }
        facts.append(.init(sourceId: root.sourceId, kind: kind, projectId: root.path.projectId, coverage: coverage))
      }
    }
    // This also rejects an original counted by two roots, independently of source-id spelling.
    _ = try ArrivalWholeSetProof.records(entries)
    let empty = try ArrivalWholeSetProof.records([])
    for fact in emptyFacts {
      guard fact.coverage == .complete(items: 0, bytes: 0, root: empty.root),
        inventory.coverage.contains(.init(projectId: fact.projectId, kind: fact.kind)),
        !facts.contains(where: { $0.kind == fact.kind && $0.projectId == fact.projectId }) else {
        throw ArrivalFailure.invalidWire
      }
    }
    facts += emptyFacts + ownerFacts
    try validate(facts, expectedSourceIds: Set(inventory.roots.map(\.sourceId))
      .union(emptyFacts.map(\.sourceId)).union(ownerFacts.map(\.sourceId)))
    let available = Set(facts.map(\.partition))
    var referenced = Set<Partition>()
    var edges: [String: Set<String>] = [:]
    for delegation in delegations {
      guard var remaining = paths[delegation.sourceId], remaining.remove(delegation.path) != nil,
        !delegation.targets.isEmpty, delegation.targets.isSubset(of: available),
        delegation.targets.allSatisfy({ $0.projectId == delegation.path.projectId
          && $0.sourceId != delegation.sourceId }) else { throw ArrivalFailure.invalidWire }
      for target in delegation.targets {
        if let root = inventory.roots.first(where: { $0.sourceId == target.sourceId }),
          !contains(root.path, delegation.path) { throw ArrivalFailure.invalidWire }
      }
      edges[delegation.sourceId, default: []].formUnion(delegation.targets.map(\.sourceId))
      paths[delegation.sourceId] = remaining
      referenced.formUnion(delegation.targets)
    }
    guard paths.values.allSatisfy(\.isEmpty), Set(ownerFacts.map(\.partition)).isSubset(of: referenced) else {
      throw ArrivalFailure.unavailable
    }
    try acyclic(edges)
    for partition in inventory.coverage {
      guard facts.contains(where: { $0.kind == partition.kind && $0.projectId == partition.projectId }) else {
        throw ArrivalFailure.unavailable
      }
    }
    return facts.sorted {
      [$0.sourceId, $0.kind, $0.projectId ?? ""].lexicographicallyPrecedes([$1.sourceId, $1.kind, $1.projectId ?? ""]) {
        $0.utf16.lexicographicallyPrecedes($1.utf16)
      }
    }
  }

  private struct CapturedPath: Hashable {
    let kind: String
    let path: PortablePath
  }

  /// A cyclic handover cannot close an inventory. Iterate rather than recurse so an actual
  /// deeply nested registered tree cannot exhaust the process stack.
  private static func acyclic(_ edges: [String: Set<String>]) throws {
    var incoming: [String: Int] = [:]
    for (source, targets) in edges {
      if incoming[source] == nil { incoming[source] = 0 }
      for target in targets { incoming[target, default: 0] += 1 }
    }
    var ready = incoming.filter { $0.value == 0 }.map(\.key)
    var completed = 0
    while let source = ready.popLast() {
      completed += 1
      for target in edges[source] ?? [] {
        guard let count = incoming[target], count > 0 else { throw ArrivalFailure.invalidWire }
        incoming[target] = count - 1
        if count == 1 { ready.append(target) }
      }
    }
    guard completed == incoming.count else { throw ArrivalFailure.invalidWire }
  }

  private static func contains(_ root: PortablePath, _ path: PortablePath) -> Bool {
    root.anchor == path.anchor && root.projectId == path.projectId && root.rootId == path.rootId
      && path.segments.starts(with: root.segments)
  }

  private static func sourceId(_ value: String) throws {
    guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
      throw ArrivalFailure.invalidWire
    }
  }
}

extension BackendArrivalComposition.Attachment {
  public var arrivalEvidence: (@Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact])? { arrivalEvidenceReader }

  /// Value copying preserves every existing/future port, including progress, manual and tool authority.
  public func withArrivalEvidence(_ read: @escaping @Sendable () async throws -> [BackendArrivalDelegatedEvidence.Fact])
    -> BackendArrivalComposition.Attachment {
    var result = self
    result.arrivalEvidenceReader = read
    return result
  }
}
