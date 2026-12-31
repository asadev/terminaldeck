import Foundation

/// The service's time as best this Mac knows it: this Mac's clock plus an offset learned only from authenticated
/// service answers (the `committedAt` the service states in the authenticated body of a pack commit receipt;
/// never an HTTP Date header a proxy could change). The offset is persisted in sync.sqlite. A jump of more than a
/// day against the last known offset is adopted only when a second answer agrees with it. Never blocks.
enum CloudSyncServiceClock {
  static let implausibleJump: Int64 = 86_400_000
  static let agreement: Int64 = 60_000
  /// One authenticated observation: the service said `serverTime` for a request sent at `sentAt` and answered at
  /// `receivedAt` (this Mac's clock). The midpoint is the best local estimate of that instant.
  static func observe(_ store: CloudSyncStore, serverTime: Int64, sentAt: Int64, receivedAt: Int64) throws {
    guard serverTime > 0, receivedAt >= sentAt, receivedAt - sentAt < 120_000 else { return }
    let sample = serverTime - (sentAt + (receivedAt - sentAt) / 2)
    try store.clockMemory.learn { try store.transaction { () throws -> Int64? in
      guard let current: Int64 = try store.value("serviceClockOffset") else {
        try store.set("serviceClockOffset", sample)
        return sample
      }
      if abs(sample - current) <= implausibleJump {
        try store.set("serviceClockOffset", sample)
        try store.execute("DELETE FROM metadata WHERE key=?", [Data("serviceClockCandidate".utf8)])
        return sample
      }
      if let candidate: Int64 = try store.value("serviceClockCandidate"), abs(sample - candidate) <= agreement {
        try store.set("serviceClockOffset", sample)
        try store.execute("DELETE FROM metadata WHERE key=?", [Data("serviceClockCandidate".utf8)])
        return sample
      }
      try store.set("serviceClockCandidate", sample)
      return current
    } }
  }
  static func serviceTime(_ store: CloudSyncStore, now: Int64 = CloudSyncBytes.now()) -> Int64? {
    store.clockMemory.offset.map { now + $0 }
  }
}

extension CloudSyncStore {
  /// The time his Macs agree on: the service's as this Mac knows it, else (before the first answer) this Mac's own clock.
  /// "The newer change wins" is judged between Macs whose own clocks can differ. Reads memory only, never waits.
  public func agreedNow() -> Int64 { CloudSyncServiceClock.serviceTime(self) ?? CloudSyncBytes.now() }
}

/// The offset last committed to one `sync.sqlite`, shared by every store of this process that has the file open (the
/// sync's own and the device door's). Read under its own lock, held for one assignment only, so the time never waits
/// behind the store (s64, 27 Dec: the memory tools and the delete rule waited minutes for it).
final class CloudSyncServiceClockMemory: @unchecked Sendable {
  private static let table = NSLock()
  nonisolated(unsafe) private static var open: [String: CloudSyncServiceClockMemory] = [:]
  static func at(_ root: URL) -> CloudSyncServiceClockMemory {
    let path = root.standardizedFileURL.path
    return table.withLock {
      if let known = open[path] { return known }
      let new = CloudSyncServiceClockMemory(); open[path] = new; return new
    }
  }
  private let learning = NSLock(), lock = NSLock()
  private var current: Int64?
  var offset: Int64? { lock.withLock { current } }
  /// One learner at a time, so memory and file agree on the last one; a failed commit throws and changes nothing here.
  /// Never called inside a transaction of the store.
  func learn(_ read: () throws -> Int64?) rethrows {
    try learning.withLock {
      let value = try read()
      lock.withLock { current = value }
    }
  }
}
