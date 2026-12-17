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
