import Darwin
import Foundation

/// What git tracks in one LINKED worktree (its `.git` is a file naming `<repository>/.git/worktrees/<name>`), read from
/// that worktree's index without running git. Anything not understood is "not known": nothing is then left out for it.
struct BackendGitWorktreeIndex {
  private struct Entry { let modified: UInt32, size: UInt32 }
  /// The repository's main checkout: the folder that holds its `.git`.
  let main: String
  private let root: String
  private let entries: [String: Entry]

  /// `among`: the paths asked about, below the worktree; no other is kept.
  init?(worktree: String, among wanted: Set<String>) {
    guard let pointer = try? String(contentsOfFile: worktree + "/.git", encoding: .utf8), pointer.hasPrefix("gitdir: ") else { return nil }
    let named = pointer.dropFirst(8).trimmingCharacters(in: .whitespacesAndNewlines)
    let place = URL(fileURLWithPath: named, relativeTo: URL(fileURLWithPath: worktree, isDirectory: true)).standardizedFileURL
    // A submodule's `.git` is a file too (…/.git/modules/…): that is an ordinary checkout.
    let common = place.deletingLastPathComponent().deletingLastPathComponent()
    // A bare repository ("app.git") has no main checkout: no other copy of a file is known.
    guard place.deletingLastPathComponent().lastPathComponent == "worktrees", common.lastPathComponent == ".git",
      let bytes = try? Data(contentsOf: place.appendingPathComponent("index"), options: .mappedIfSafe),
      let entries = Self.read(bytes, wanted) else { return nil }
    self.main = common.deletingLastPathComponent().path; self.root = worktree; self.entries = entries
  }

  /// The file is tracked there and has the size and time git gave it.
  func holdsUnchanged(_ path: String) -> Bool {
    guard path.hasPrefix(root + "/"), let entry = entries[String(path.dropFirst(root.count + 1))] else { return false }
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
    return UInt32(truncatingIfNeeded: info.st_size) == entry.size && UInt32(truncatingIfNeeded: info.st_mtimespec.tv_sec) == entry.modified
  }

  /// Index versions 2 and 3 with SHA-1 names (git's own default); version 4 shortens its paths and is not read.
  private static func read(_ data: Data, _ wanted: Set<String>) -> [String: Entry]? {
    let bytes = [UInt8](data)
    func number(_ at: Int) -> UInt32 { bytes[at..<(at + 4)].reduce(0) { $0 << 8 | UInt32($1) } }
    guard bytes.count >= 12, Array(bytes[0..<4]) == Array("DIRC".utf8), [2, 3].contains(number(4)) else { return nil }
    let lengths = Set(wanted.map(\.utf8.count))
    var found: [String: Entry] = [:], at = 12
    for _ in 0..<number(8) {
      guard at + 62 < bytes.count else { return nil }
      let extended = bytes[at + 60] & 0x40 != 0, start = at + (extended ? 64 : 62)
      // The low twelve bits are the path's length; all of them set: it is longer, and ends at its zero byte.
      let length = Int(number(at + 58) & 0xfff)
      guard let end = length < 0xfff ? start + length : bytes[start...].firstIndex(of: 0), end < bytes.count, bytes[end] == 0 else { return nil }
      if lengths.contains(end - start), let path = String(bytes: bytes[start..<end], encoding: .utf8), wanted.contains(path) {
        found[path] = Entry(modified: number(at + 8), size: number(at + 36))
      }
      at += (end - at + 8) / 8 * 8   // one to eight zero bytes after the path
    }
    return found
  }
}
