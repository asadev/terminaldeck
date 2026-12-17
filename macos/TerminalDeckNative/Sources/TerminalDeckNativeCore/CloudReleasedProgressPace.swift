import Foundation

/// 15 Dec 2026 (MacBook, 0.23.6.9; notes/review-20261212/final2/SYNC-CPU.md): the line at the bottom asks every owner "what
/// is on this Mac" every two seconds while anything is still sending. An owner answers by reading its own store or its
/// files, so with a long queue that question alone kept a processor core busy for hours.
///
/// One owner's answer is given again until ten seconds passed AND twenty times what it took to get it passed: the
/// question never takes more than about a twentieth of one core. A read that fails is not kept: the next question asks
/// again. Two questions at once share one read.
public actor CloudReleasedProgressPace {
  public static let shortest: UInt64 = 10_000_000_000
  public static let share: UInt64 = 20
  private let read: CloudReleasedProgress.Read
  private let clock: @Sendable () -> UInt64
  private var held: (rows: [CloudReleasedProgress.Measurement], until: UInt64)?
  private var running: Task<[CloudReleasedProgress.Measurement], any Error>?

  /// `clock`: nanoseconds that only move forward.
  public init(_ read: @escaping CloudReleasedProgress.Read, clock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
    self.read = read; self.clock = clock
  }
  public func rows() async throws -> [CloudReleasedProgress.Measurement] {
    if let held, clock() < held.until { return held.rows }
    if let running { return try await running.value }
    let started = clock(), ask = self.read
    let task = Task { try await ask() }
    running = task
    defer { running = nil }
    let rows = try await task.value
    let ended = clock()
    held = (rows, ended + max(Self.shortest, (ended - min(started, ended)) * Self.share))
    return rows
  }
}
