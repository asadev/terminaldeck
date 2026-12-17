import Darwin
import Foundation
import TerminalDeckNativeCore

/// Only names are reused. The projection still checks its authority and every path component on each call.
final class BackendArrivalDirectoryNames: @unchecked Sendable {
  private struct Stamp: Equatable {
    let inode: UInt64
    let device: Int32
    let modified: Int
    let modifiedNS: Int
    let changed: Int
    let changedNS: Int
    static func read(_ path: String) -> Self? {
      var value = stat()
      guard stat(ArrivalNativeSystemPath.path(path), &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { return nil }
      return .init(inode: value.st_ino, device: value.st_dev,
        modified: Int(value.st_mtimespec.tv_sec), modifiedNS: Int(value.st_mtimespec.tv_nsec),
        changed: Int(value.st_ctimespec.tv_sec), changedNS: Int(value.st_ctimespec.tv_nsec))
    }
  }
  private let lock = NSLock()
  private var held: [String: (Stamp, [String: [String]])] = [:]
  func conflicts(_ folder: String, name: String, read: (String) throws -> [String]) throws -> Bool {
    try lock.withLock {
      let before = Stamp.read(folder)
      let index: [String: [String]]
      if let before, let kept = held[folder], kept.0 == before { index = kept.1 }
      else {
        index = try Dictionary(grouping: read(folder), by: { $0.lowercased() })
        if let before, Stamp.read(folder) == before { held[folder] = (before, index) }
        else { held[folder] = nil }
      }
      return index[name.lowercased()]?.contains { Array($0.utf8) != Array(name.utf8) } ?? false
    }
  }
}
