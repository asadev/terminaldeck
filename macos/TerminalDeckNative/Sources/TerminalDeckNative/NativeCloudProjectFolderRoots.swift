import Foundation
import TerminalDeckBackend

@MainActor
enum NativeCloudProjectFolderRoots {
  private static var owners: [String: BackendCloudProjectFolderRoots] = [:]
  static func owner(file: URL) -> BackendCloudProjectFolderRoots? {
    if let owner = owners[file.path] { return owner }
    guard let registry = BackendPROJRegistry.installed else { return nil }
    let owner = BackendCloudProjectFolderRoots(registry: registry, folders: BackendProjectFolders.installed, file: file,
      preferred: { NativeCloudBootPlaces.read(file.deletingLastPathComponent().appendingPathComponent("boot-folders.json")) },
      protected: [file.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path])
    owners[file.path] = owner
    return owner
  }
}
