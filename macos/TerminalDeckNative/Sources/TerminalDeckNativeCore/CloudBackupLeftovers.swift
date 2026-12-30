import Darwin
import Foundation
import SQLite3

/// d24 (24 Dec): a code copy the send queue refused stayed on this Mac for good (47 copies of one project, 1.8 GB each).
/// The engine now removes its own working folder however a copy ends; this clears what earlier versions, or a crash, left.
///
/// A folder goes only when ALL of this holds: it is a copy's working folder (a folder named by an id), neither the
/// index nor any other ledger beside it names it, no row of the send queue names it or a part in it, and it is not
/// being made now. When any of these cannot be read, nothing at all is removed. Nothing in the Cloud is touched.
public enum CloudBackupLeftovers {
  public struct Cleared: Equatable, Sendable {
    public let folders: Int
    public let bytes: Int64
  }
  /// `ledgers`: the files that name copies (the index first); each must exist and be readable. Every `.json` file in
  /// `snapshots` is read as a ledger too. `queue`: the send queue's own database file.
  public static func clear(snapshots: URL, ledgers: [URL], queue: URL) throws -> Cleared {
    var info = stat()
    guard lstat(snapshots.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return .init(folders: 0, bytes: 0) }
    let names = try FileManager.default.contentsOfDirectory(atPath: snapshots.path)
    var left = Set(names.filter { name in
      var info = stat()
      return UUID(uuidString: name)?.uuidString.lowercased() == name
        && lstat(snapshots.appendingPathComponent(name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    })
    guard !left.isEmpty else { return .init(folders: 0, bytes: 0) }
    for file in ledgers + names.filter({ $0.hasSuffix(".json") }).map({ snapshots.appendingPathComponent($0) }) {
      let data = try Data(contentsOf: file)
      // A file that is not whole names nothing it can be trusted for.
      _ = try JSONSerialization.jsonObject(with: data)
      left = left.filter { data.range(of: Data($0.utf8)) == nil }
    }
    var parts: [String: [String]] = [:]
    for name in left { parts[name] = try FileManager.default.contentsOfDirectory(atPath: snapshots.appendingPathComponent(name).path) }
    let waiting = try queued(queue, copies: left)
    var folders = 0, bytes: Int64 = 0
    for name in left.sorted() where !waiting.copies.contains(name) && waiting.parts.isDisjoint(with: parts[name] ?? []) {
      guard !CloudBackupEngine.isBeingMade(name) else { continue }
      let folder = snapshots.appendingPathComponent(name)
      var held: Int64 = 0
      for part in parts[name] ?? [] {
        var info = stat()
        if lstat(folder.appendingPathComponent(part).path, &info) == 0 { held += Int64(info.st_blocks) * 512 }
      }
      do { try FileManager.default.removeItem(at: folder) } catch { continue }
      folders += 1; bytes += held
    }
    return .init(folders: folders, bytes: bytes)
  }

  /// Which of `copies` the send queue names, and every part any of its rows names. Read only.
  private static func queued(_ file: URL, copies: Set<String>) throws -> (copies: Set<String>, parts: Set<String>) {
    var opened: OpaquePointer?
    guard sqlite3_open_v2(file.path, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db = opened else {
      sqlite3_close(opened)
      throw CloudBackupError.unavailable
    }
    defer { sqlite3_close(db) }
    sqlite3_busy_timeout(db, 5_000)
    func rows(_ sql: String, _ id: String? = nil) throws -> [String] {
      var made: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &made, nil) == SQLITE_OK, let statement = made else { throw CloudBackupError.unavailable }
      defer { sqlite3_finalize(statement) }
      if let id {
        // The queue keeps its ids as bytes; an id kept as text counts too.
        let keep = unsafeBitCast(-1, to: sqlite3_destructor_type.self), bytes = Array(id.utf8)
        guard sqlite3_bind_blob(statement, 1, bytes, Int32(bytes.count), keep) == SQLITE_OK,
          sqlite3_bind_text(statement, 2, id, -1, keep) == SQLITE_OK else { throw CloudBackupError.unavailable }
      }
      var out: [String] = []
      while true {
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
          if let bytes = sqlite3_column_blob(statement, 0) {
            out.append(String(decoding: UnsafeRawBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, 0))), as: UTF8.self))
          }
        case SQLITE_DONE: return out
        default: throw CloudBackupError.unavailable
        }
      }
    }
    var named = Set<String>()
    for id in copies {
      for table in ["outbox", "outbox_files", "records"] {
        let found = try rows("SELECT opId FROM \(table) WHERE opId IN (?,?) LIMIT 1", id)
        if !found.isEmpty { named.insert(id) }
      }
    }
    var parts = Set<String>()
    for table in ["outbox_files", "snapshot_files", "retained_files"] { parts.formUnion(try rows("SELECT blobId FROM \(table)")) }
    return (named, parts)
  }
}
