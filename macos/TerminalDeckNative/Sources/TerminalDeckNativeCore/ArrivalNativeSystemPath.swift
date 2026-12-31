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
