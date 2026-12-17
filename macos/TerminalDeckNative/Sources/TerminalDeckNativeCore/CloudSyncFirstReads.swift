import Foundation

/// 15 Dec 2026 (MacBook; notes/review-20261212/final2/SYNC-WRITES.md, part 10). An owner reads the Cloud once before it sends
/// anything of its own. It asked for that read at setup, and a sync core that was busy refused it: code backup, project
/// folders, routines and dev processes stood still for days while the queue was long. Now the owner WAITS for a fetch the
/// scheduler makes anyway. It never holds the core and makes no fetch of its own, so it takes no turn from a send.
///
/// Through = a fetch that began after the owner asked read everything the Cloud held then, and no older pack of its kinds
/// waits any more; where very many wait (26,000 project-folder packs), as many were taken as the old refused read took
/// in one go (`kindWaitingPerPull`), or every one was tried.
struct CloudSyncFirstReads {
  struct Wait {
    let owner: String
    let domains: Set<String>
    let since: Int64
    /// What the catch-up of the older packs had done when the owner asked.
    let taken: Int, rounds: Int
    /// The end of the Cloud's list as the first fetch after the ask saw it.
    var target: CloudSequence?
    var long = false
    var watch: Task<Void, Never>?
    let done: CheckedContinuation<Void, any Error>
  }
  var waits: [UUID: Wait] = [:]
  /// Older packs (they waited for their kind) tried since the start, and how often the catch-up came to their end.
  var taken = 0, rounds = 0

  mutating func sawEnd(_ ids: Set<UUID>, at head: CloudSequence) {
    for id in ids where waits[id]?.target == nil { waits[id]?.target = head }
  }
  /// `stillWaiting`: an older pack of one of these kinds waits.
  static func isThrough(target: CloudSequence?, position: CloudSequence, takenSince: Int, roundsSince: Int, perPull: Int,
                        stillWaiting: () throws -> Bool) rethrows -> Bool {
    guard let target, position >= target else { return false }
    // Two ends of the catch-up since the ask: every older pack was tried once at least (the first may have begun before).
    if takenSince >= perPull || roundsSince >= 2 { return true }
    return try !stillWaiting()
  }
}
