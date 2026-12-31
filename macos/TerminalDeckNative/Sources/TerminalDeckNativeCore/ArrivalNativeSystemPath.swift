import Darwin
import Foundation

/// Expand only the sealed system volume's conventional aliases. Resolving an entire source
/// path would also follow project-controlled symlinks and defeat descriptor-relative checks.
public enum ArrivalNativeSystemPath {
  static func url(_ value: URL) -> URL {
    URL(fileURLWithPath: path(value.path), isDirectory: value.hasDirectoryPath)
  }

  static func directory(_ path: String) throws -> CloudBackupDirectory {
    try CloudBackupDirectory(path: self.path(path))
  }

  /// 31 Dec: a folder that is reached through a link (his home or this app's data on another disk) under the name the disk
  /// itself has for it: SQLite's "no links" open refuses a link anywhere in the path. Only the folders are resolved, a link
  /// at the last name is refused as before. The same text comes back where there is no such link.
  public static func throughLinks(folder: String) -> String {
    guard let real = realpath(folder, nil) else { return folder }
    defer { free(real) }
    let found = String(cString: real)
    return found == path(folder) ? folder : found
  }
  /// Where a path really is on the disk, also when its last folders do not exist yet. Nil when a link on the way leads nowhere
  /// (a disk that is not connected): nothing may be made in its place.
  public static func real(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
    var head = path as NSString, tail: [String] = []
    while head != "/" {
      if let found = realpath(head as String, nil) {
        defer { free(found) }
        return tail.reversed().reduce(String(cString: found) as NSString) { $0.appendingPathComponent($1) as NSString } as String
      }
      var info = stat()
      guard errno == ENOENT, lstat(head as String, &info) != 0 else { return nil }
      tail.append(head.lastPathComponent)
      head = head.deletingLastPathComponent as NSString
    }
    return path
  }
  /// The app's data folder, resolved ONCE at the start: a person may keep it, or the home folder around it, behind a link.
  /// The same text comes back where there is no link of theirs on the way.
  public static func dataFolder(_ folder: URL) -> URL {
    guard let found = real(folder.path),
      found.caseInsensitiveCompare(path(folder.path)) != .orderedSame else { return folder }
    return URL(fileURLWithPath: found, isDirectory: true)
  }
  /// The app's own data folder and the home folder may themselves lie behind a folder link (31 Dec): only a path that starts
  /// with exactly that folder's name gets its real place written in. The caller still checks every component below it.
  public static func behindOwnFolder(_ target: String, home: String) -> String {
    guard home.hasPrefix("/"), home != "/" else { return target }
    for own in [home + "/Library/Application Support/terminaldeck", home] where target == own || target.hasPrefix(own + "/") {
      return dataFolder(URL(fileURLWithPath: own, isDirectory: true)).path + String(target.dropFirst(own.count))
    }
    return target
  }
  /// `item` lies inside `root` and nothing below `root` is a link; `root` itself may be reached through one.
  public static func plain(_ item: String, below root: String) -> Bool {
    guard !item.split(separator: "/").contains(".."), let root = real(root), let found = real(item) else { return false }
    var head = item as NSString, tail: [String] = []
    while head != "/", !head.isEqual(to: "") {
      tail.append(head.lastPathComponent)
      head = head.deletingLastPathComponent as NSString
      if real(head as String) == root {
        return tail.reversed().reduce(root as NSString) { $0.appendingPathComponent($1) as NSString } as String == found
      }
    }
    return false
  }
  public static func database(_ file: String) -> String {
    let name = (file as NSString).lastPathComponent, folder = (file as NSString).deletingLastPathComponent
    guard file.hasPrefix("/"), !name.isEmpty, let real = realpath(folder, nil) else { return file }
    defer { free(real) }
    return (String(cString: real) as NSString).appendingPathComponent(name)
  }

  public static func path(_ path: String) -> String {
    for name in ["var", "tmp", "etc"] {
      let alias = "/" + name
      guard path == alias || path.hasPrefix(alias + "/") else { continue }
      guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: alias),
        target == "private/" + name || target == "/private/" + name else { return path }
      return "/private/" + name + String(path.dropFirst(alias.count))
    }
    return path
  }
}
