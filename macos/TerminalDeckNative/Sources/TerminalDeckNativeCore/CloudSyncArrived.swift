import Foundation

public extension CloudSyncStore {
  /// Has everything the Cloud held for one saved-password source, at this Mac's last look, been read AND placed here?
  /// Saved passwords have their own position in the feed (`secretsSeq`): a Mac can be level with the ordinary work
  /// while they are hours behind or stand still on an error. A false answer is always the careful one ("something may
  /// still come"); a record in conflict (same id, other content) can never be placed, so nothing waits for it.
  func savedPasswordsArrived(source: String, domain: String) throws -> Bool {
    // The position is read first: a record that could not be placed is noted before the position moves past it.
    guard let pending: Bool = try value("secretsPending"), !pending,
      let head: CloudSequence = try value("headSeq"), let read: CloudSequence = try value("secretsSeq"), read >= head else { return false }
    // A record of this source that this Mac could not place yet.
    guard try rows("SELECT 1 FROM parked_ops WHERE conflict=0 AND sourceId=? LIMIT 1", [Data(source.utf8)]).isEmpty else { return false }
    // Packs passed over unread: what is in them is not known, so they may hold this source.
    guard try rows("SELECT 1 FROM parked_packs LIMIT 1").isEmpty,
      try rows("SELECT 1 FROM refused_packs WHERE class=? LIMIT 1", [Data(CloudStorageClass.secrets.rawValue.utf8)]).isEmpty,
      (try value("refusedBeyondList") ?? 0) == 0, try unlistedHeldFirst(.secrets) == nil,
      try !heldRows().contains(where: { $0.firstSecretsSeq != nil }) else { return false }
    // Packs that wait for a kind this Mac does not take now, with this source's kind in them.
    return try !kindWaitingKinds().contains { $0.domains.contains(domain) }
  }
}
