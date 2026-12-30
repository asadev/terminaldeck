import Darwin
import Foundation
import TerminalDeckNativeCore

extension BackendCodeBackupTakeCode {
  /// Full sealed fallback for first arrival, including non-provider repositories.
  /// The same get-code publication keeps existing files and places Git last.
  public static func recoverSealed(package: URL, folder: URL, scratch: URL,
    current: @escaping @Sendable () throws -> Void) async throws -> [String] {
    try await BackendCodeBackupCloudRecovery.place(package: package, folder: folder, scratch: scratch, current: current)
  }
}

/// The released get-code publication rule, also used for sealed full recoveries.
/// The complete verified export is prepared before the first project file moves.
enum BackendCodeBackupCloudRecovery {
  static func place(package: URL, folder: URL, scratch: URL,
    current: @escaping @Sendable () throws -> Void) async throws -> [String] {
    try current()
    let work = try await CloudCodeBackupPackage.restore(package: package, scratch: scratch)
    let description = try JSONDecoder().decode(CloudCodeBackupPackage.Description.self,
      from: Data(contentsOf: package.appendingPathComponent("code.json")))
    let markers = description.repositories.map { $0.isEmpty ? ".git" : $0 + "/.git" }
    // This path is first arrival only. A person's repository, including a nested
    // repository that appeared during download, is never updated by recovery.
    for marker in markers {
      var info = stat()
      guard lstat(folder.appendingPathComponent(marker).path, &info) != 0, errno == ENOENT else { throw CloudBackupError.destinationChanged }
    }
    return try CloudArrivalWriteLifetime.withCurrentMutation {
      try current()
      var kept: [String] = []
      try BackendCodeBackupGetCode.merge(from: work.path, into: folder.path, relative: "", kept: &kept, gitDirectories: Set(markers))
      for marker in markers.sorted(by: { $0.count > $1.count }) {
        try current()
        let destination = folder.appendingPathComponent(marker)
        // Prove every parent is a real directory, so a kept local link cannot route
        // a nested repository outside this registered project.
        var parent = folder
        for part in marker.split(separator: "/").dropLast() {
          parent.appendPathComponent(String(part))
          var info = stat()
          guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CloudBackupError.unsafePath }
        }
        guard renamex_np(work.appendingPathComponent(marker).path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw CloudBackupError.destinationChanged }
      }
      return kept.sorted()
    }
  }
}
