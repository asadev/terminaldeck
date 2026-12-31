import Foundation

public extension CloudSyncStore {
  /// Has everything the Cloud held for one saved-password source, at this Mac's last look, been read AND placed here?
  /// Saved passwords have their own position in the feed (`secretsSeq`): a Mac can be level with the ordinary work
  /// while they are hours behind or stand still on an error. A false answer is always the careful one ("something may
  /// still come"); a record in conflict (same id, other content) can never be placed, so nothing waits for it.
  /// All of it is one look (one transaction): a pack that moves from one list to another meanwhile is always seen.
  func savedPasswordsArrived(source: String, domain: String) throws -> Bool {
    try transaction { try arrived(source: source, domain: domain) }
  }
  /// Were packs of saved passwords passed over because a newer key replaced theirs? Nothing can open them any more, so what
  /// was in them comes only when another Mac sends it again. Not known counts as yes (the careful answer).
  func savedPasswordsUnderReplacedKey() -> Bool {
    (try? rows("SELECT 1 FROM superseded_packs UNION ALL SELECT 1 FROM parked_packs WHERE \(Self.noKeyOpens) LIMIT 1", Self.noKeyOpensValues).isEmpty) != true
  }
  /// 31 Dec: the service lists a pack of a replaced key as locked and does not say which key it had, so it is parked like
  /// one this Mac may open in a moment (its approval is still under way). Locked at every try for an hour while this Mac
  /// holds the current key, it counts like a pack under a replaced key. The service locks a pack for two more reasons (this
  /// Mac is not approved, or the plan has no AI sign-ins), so what is shown never says that no device can open it. It stays
  /// parked and is tried on as before; a try that finds it readable gives it another reason, and it is waited for again.
  /// The words differ from those of 0.23.8.1 and older on purpose: their count of tries held launches too, so a pack they
  /// parked begins its hour anew at the first try here (`CloudSyncEngine.retryParkedPacks`).
  static let lockedPack = "The Cloud lists this saved-password pack as locked for this Mac."
  static let readablePack = "This saved-password pack can be read now and is not placed on this Mac yet."
  /// The waits before the sixth try that was due: 1, 2, 4, 8, 16 and 32 minutes (`CloudSyncEngine.parkedGap`).
  static let lockedTries = 6
  private static let noKeyOpens = "reason=? AND attempts>=CAST(? AS INTEGER)"
  private static var noKeyOpensValues: [Data] { [Data(lockedPack.utf8), Data(String(lockedTries).utf8)] }
  /// The parked packs: those that may still be opened here in a moment, and those locked for more than an hour.
  internal func parkedPackCounts() throws -> (waiting: Int, noKeyOpens: Int) {
    func count(_ rule: String, _ values: [Data]) throws -> Int {
      Int(String(decoding: try rows("SELECT count(*) FROM parked_packs" + rule, values)[0][0], as: UTF8.self)) ?? 0
    }
    let all = try count("", []), never = try count(" WHERE " + Self.noKeyOpens, Self.noKeyOpensValues)
    return (all - never, never)
  }
  private func arrived(source: String, domain: String) throws -> Bool {
    // The position is read first: a record that could not be placed is noted before the position moves past it.
    guard let pending: Bool = try value("secretsPending"), !pending,
      let head: CloudSequence = try value("headSeq"), let read: CloudSequence = try value("secretsSeq"), read >= head else { return false }
    // A record of this source that this Mac could not place yet.
    guard try rows("SELECT 1 FROM parked_ops WHERE conflict=0 AND sourceId=? LIMIT 1", [Data(source.utf8)]).isEmpty else { return false }
    // Packs passed over unread: what is in them is not known, so they may hold this source. One that no key opens never
    // comes: it is no reason to wait for good (`savedPasswordsUnderReplacedKey` tells of it).
    guard try rows("SELECT 1 FROM parked_packs WHERE NOT (\(Self.noKeyOpens)) LIMIT 1", Self.noKeyOpensValues).isEmpty,
      try rows("SELECT 1 FROM refused_packs WHERE class=? LIMIT 1", [Data(CloudStorageClass.secrets.rawValue.utf8)]).isEmpty,
      (try value("refusedBeyondList") ?? 0) == 0, try unlistedHeldFirst(.secrets) == nil,
      try !heldRows().contains(where: { $0.firstSecretsSeq != nil }) else { return false }
    // Packs that wait for a kind this Mac does not take now, with this source's kind in them.
    return try !kindWaitingKinds().contains { $0.domains.contains(domain) }
  }
}
