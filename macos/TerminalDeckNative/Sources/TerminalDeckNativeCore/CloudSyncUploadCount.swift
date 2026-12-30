import Foundation

/// s31 (26 Dec 2026, measured: a service that stores packs beside each other takes 0.56 s per pack one after another and
/// 0.15 s with four at a time; one that takes one at a time gains nothing after two). How many uploads are under way
/// follows what helps, from the time the answers take anyway: no timer and no request of its own.
///
/// Two at the start. One more is tried, and kept only while each answer stays about as fast. When it only makes every
/// answer slower (an older service, a slow line, another device waiting, this Mac's own pace per minute), it goes back at
/// once and is tried again after more and more answers.
struct CloudSyncUploadCount {
  /// The most uploads under way.
  static let most = 4
  static let start = 2
  /// Answers looked at before each decision; the middle one counts, so a single slow answer decides nothing.
  static let round = 8
  static let firstRest = 32, longestRest = 512

  private(set) var allowed: Int
  private let fixed: Bool
  private var answers: [Double] = []
  /// The time an answer usually takes with this many under way, as last seen.
  private var usual: [Int: Double] = [:]
  private var rest = 0
  private var nextRest = CloudSyncUploadCount.firstRest

  /// `fixed`: always this many (tests).
  init(fixed: Int? = nil) { allowed = max(1, fixed ?? Self.start); self.fixed = fixed != nil }

  /// An upload was answered after `seconds`; `underWay` were under way when it was sent, itself included.
  mutating func answered(after seconds: Double, underWay: Int) {
    // Sent while fewer (or, just after a step back, more) were under way: says nothing about this many.
    guard !fixed, underWay == allowed else { return }
    answers.append(seconds)
    guard answers.count >= Self.round else { return }
    let now = answers.sorted()[Self.round / 2]
    answers = []
    usual[allowed] = now
    // No gain at all: every answer takes allowed / (allowed - 1) times as long. One more has to bring half of what it could.
    if allowed > Self.start, let fewer = usual[allowed - 1], now > fewer * (1 + 0.5 / Double(allowed - 1)) {
      allowed -= 1
      rest = nextRest
      nextRest = min(nextRest * 2, Self.longestRest)
      return
    }
    rest -= Self.round
    guard allowed < Self.most else { nextRest = Self.firstRest; return }
    guard rest <= 0 else { return }
    allowed += 1
  }
  /// An upload got no answer, or the service said "later": from the start again.
  mutating func failed() { if !fixed { self = .init() } }
}
