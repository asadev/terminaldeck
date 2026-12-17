import Foundation

/// 13 Dec (MacBook): a database this Mac keeps for one Cloud kind is damaged (SQLite "malformed" or "not a database"),
/// most often cut short when the Mac went off while it was being written. Before, every SQLite error read
/// "unavailable", and instruction files stopped for 19 days with no name in the log. The kind's owner sets its state
/// folder aside (never deleted) and starts fresh once; the log names the file.
public struct CloudStateDamaged: Error, Sendable, Equatable, CustomStringConvertible {
  /// The damaged file's path on this Mac. Only its last two names are ever written to the log.
  public let path: String
  /// SQLite's result code (11 damaged, 26 not a database).
  public let code: Int32
  public init(path: String, code: Int32) { self.path = path; self.code = code }
  /// `boot-files/boot.db`, `engine/state.db`.
  public var shortName: String {
    let parts = path.split(separator: "/", omittingEmptySubsequences: true).suffix(2)
    return parts.joined(separator: "/")
  }
  /// What the log says: `damaged file boot-files/boot.db (sqlite 11)`.
  public var description: String { "damaged file " + shortName + " (sqlite \(code))" }
}
