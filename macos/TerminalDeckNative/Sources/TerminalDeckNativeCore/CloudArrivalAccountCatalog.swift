import Foundation
import CryptoKit

/// Account catalogues include nullable-project records and authenticated removal markers. Bin
/// markers remain signed metadata; they are never counted as active Cloud content or disk bytes.
public enum CloudArrivalAccountCatalog {
  public static func ordered(_ entries: [ArrivalEntry]) -> [ArrivalEntry] {
    entries.sorted { lhs, rhs in
      let left = [lhs.kind, lhs.projectId ?? "", lhs.recordId, lhs.versionId]
      let right = [rhs.kind, rhs.projectId ?? "", rhs.recordId, rhs.versionId]
      return left.lexicographicallyPrecedes(right) { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    }
  }

  public static func inventory(_ entries: [ArrivalEntry], expectedKinds: Set<String>, complete: Bool) throws -> ArrivalInventory {
    // Validate and de-duplicate the full sealed metadata, including markers, before measuring active bytes.
    _ = try ArrivalWholeSetProof.records(entries)
    let active = entries.filter { $0.removed == nil }
    let kinds = expectedKinds.union(entries.map(\.kind)).sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
    var roots: [ArrivalInventoryLeaf] = [], partitions: [ArrivalInventoryPartition] = []
    for kind in kinds {
      try CloudArrivalWire.stableId(kind)
      let records = active.filter { $0.kind == kind }
      roots.append(.init(id: kind, summary: try ArrivalWholeSetProof.records(records)))
      let projects = Set(records.map(\.projectId))
      if projects.isEmpty {
        let zero = try ArrivalWholeSetProof.records([])
        partitions.append(.init(kind: kind, projectId: nil, items: .zero, bytes: .zero, root: zero.root))
      } else {
        for project in projects.sorted(by: { ($0 ?? "").utf16.lexicographicallyPrecedes(($1 ?? "").utf16) }) {
          let root = try ArrivalWholeSetProof.records(records.filter { $0.projectId == project })
          partitions.append(.init(kind: kind, projectId: project, items: try .init(root.count), bytes: try .init(root.bytes), root: root.root))
        }
      }
    }
    let whole = try ArrivalWholeSetProof.branches(roots)
    let inventory = ArrivalInventory(complete: complete, items: try .init(whole.count), bytes: try .init(whole.bytes), root: whole.root,
      kinds: try roots.map { .init(kind: $0.id, items: try .init($0.summary.count), bytes: try .init($0.summary.bytes), root: $0.summary.root) },
      leaves: partitions)
    try inventory.validate()
    return inventory
  }

  public static func observationHash(_ entries: [ArrivalEntry]) throws -> String {
    var digest = SHA256()
    digest.update(data: Data("td-arrival-observation-2\n".utf8))
    for entry in ordered(entries) {
      digest.update(data: try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes))
      digest.update(data: Data([10]))
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func recordKey(_ entry: ArrivalEntry) throws -> String {
    CloudSecretsCrypto.hash(try CloudArrivalWire.encode(CloudValue(.array([
      .string(entry.kind), entry.projectId.map(NativeRPCValue.string) ?? .null, .string(entry.recordId)
    ]))))
  }

  /// Only supplied, attributed marker rows can shrink the known set. A scan, missing root or
  /// opt-out merely preserves its known rows. Removal counts refer to the exact prior partitions.
  public static func union(known: [ArrivalEntry], observed: [ArrivalEntry], intent: ArrivalDeleteIntent?,
    deviceId: String) throws -> [ArrivalEntry] {
    let markers = observed.filter { $0.removed != nil && !known.contains($0) }
    guard markers.isEmpty == (intent == nil) else { throw ArrivalFailure.invalidWire }
    guard let intent else {
      let all = try CloudArrivalCompatibility.retainingCatalog(known: known, observed: observed)
      var markers: [String: [ArrivalEntry]] = [:]
      for entry in known where entry.removed != nil { markers[try recordKey(entry), default: []].append(entry) }
      func descends(_ entry: ArrivalEntry, from version: String) -> Bool {
        var pending = entry.parents, seen = Set<String>()
        while let parent = pending.popLast() {
          if parent == version { return true }
          guard seen.insert(parent).inserted else { continue }
          pending += all.first { $0.kind == entry.kind && $0.projectId == entry.projectId
            && $0.recordId == entry.recordId && $0.versionId == parent }?.parents ?? []
        }
        return false
      }
      let permitted = try all.filter { entry in
        guard entry.removed == nil else { return true }
        if known.contains(entry) { return true }
        return (markers[try recordKey(entry)] ?? []).allSatisfy { marker in
          entry.versionId != marker.versionId && !descends(marker, from: entry.versionId)
        }
      }
      return ordered(permitted.filter { entry in
        guard entry.removed != nil else { return true }
        return !permitted.contains { candidate in candidate.removed == nil && candidate.kind == entry.kind
          && candidate.projectId == entry.projectId && candidate.recordId == entry.recordId
          && descends(candidate, from: entry.versionId) }
      })
    }
    try intent.validate()
    guard intent.mac == deviceId else { throw ArrivalFailure.identityMismatch }
    var keys = Set<String>()
    for entry in markers {
      guard let removed = entry.removed, removed.intentId == intent.group,
        removed.group == intent.group, removed.scope == intent.scope, removed.by == intent.by,
        removed.mac == intent.mac, removed.at == intent.at, removed.session == intent.session,
        removed.agent == intent.agent, removed.place != nil else { throw ArrivalFailure.invalidWire }
      if ["tasks", "seats", "agents"].contains(entry.kind), intent.scope != "everywhere" { throw ArrivalFailure.invalidWire }
      keys.insert(try recordKey(entry))
    }
    let removed = try known.filter { entry in
      guard entry.removed == nil else { return false }
      return keys.contains(try recordKey(entry))
    }
    var counts: [String: Int64] = [:]
    func partition(_ kind: String, _ project: String?) throws -> String {
      CloudSecretsCrypto.hash(try CloudArrivalWire.encode(CloudValue(.array([.string(kind), project.map(NativeRPCValue.string) ?? .null]))))
    }
    for entry in removed { counts[try partition(entry.kind, entry.projectId), default: 0] += 1 }
    guard counts.count == intent.removals.count else { throw ArrivalFailure.invalidWire }
    for removal in intent.removals {
      guard counts[try partition(removal.kind, removal.projectId)] == removal.items.value else { throw ArrivalFailure.invalidWire }
    }
    let kept = try known.filter { !keys.contains(try recordKey($0)) }
    return ordered(try CloudArrivalCompatibility.retainingCatalog(known: kept, observed: observed))
  }
}
