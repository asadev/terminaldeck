import Foundation
import Darwin
import TerminalDeckNativeCore

/// I26 still sends ordinary file parts. Its private copy can also hold a link's portable
/// original, which is projected to a real link at the destination, never to a stand-in file.
enum BackendCloudProjectNodes {
  static func paths(_ roots: CloudFolderRoots) throws -> BackendArrivalPaths {
    try .init(anchors: roots.all.sorted { $0.key < $1.key }.map {
      try .init(identity: PortablePath(anchor: .project, projectId: $0.key, rootId: "primary"), localPath: $0.value.path)
    })
  }
  static func target(_ roots: CloudFolderRoots, root: URL, relative: String) throws -> PortablePath {
    let file = root.appendingPathComponent(relative)
    let raw = try BackendArrivalProjects.Disk.local.link(file)
    let absolute = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : file.deletingLastPathComponent().appendingPathComponent(raw)
    let portable = try paths(roots).export(absolute.standardizedFileURL.path)
    guard let key = portable.projectId,
      (portable.segments.isEmpty || CloudProjectFoldersRules.refusal(key + "/" + portable.segments.joined(separator: "/")) == nil) else { throw CloudFailure.unsafeConfiguration }
    return portable
  }
  static func original(_ roots: CloudFolderRoots, root: URL, relative: String) throws -> Data {
    try CloudWire.canonical(target(roots, root: root, relative: relative))
  }
  static func read(_ roots: CloudFolderRoots, path: String, root: URL, relative: String) -> CloudFolderDisk.Read {
    guard CloudProjectFoldersRules.linkOriginal(path) != nil else { return CloudFolderDisk.read(root, relative) }
    guard CloudFolderDisk.parents(root, relative, make: false) == .ready else {
      return CloudFolderDisk.read(root, relative)
    }
    let url = root.appendingPathComponent(relative)
    do {
      let node = try BackendArrivalProjects.Disk.local.node(url)
      if node.type == .symlink { return .file(try original(roots, root: root, relative: relative)) }
      return .blocked
    } catch {
      var info = stat()
      return lstat(url.path, &info) != 0 && errno == ENOENT ? .absent : .blocked
    }
  }
  static func stamp(_ roots: CloudFolderRoots, path: String, root: URL, relative: String) -> CloudFolderDisk.Stamp? {
    let url = root.appendingPathComponent(relative)
    guard let node = try? BackendArrivalProjects.Disk.local.node(url) else { return nil }
    if node.type == .symlink {
      guard let bytes = try? original(roots, root: root, relative: relative) else { return nil }
      return .init(bytes: Int64(bytes.count), modified: node.modifiedAt)
    }
    guard node.type == .file else { return nil }
    return CloudProjectFoldersRules.linkOriginal(path) == nil ? .init(bytes: node.bytes, modified: node.modifiedAt) : nil
  }
  static func write(_ roots: CloudFolderRoots, path: String, root: URL, relative: String, bytes: Data, expecting: String?, cloneFrom: URL?) throws {
    guard CloudProjectFoldersRules.linkOriginal(path) != nil else {
      try CloudFolderDisk.write(root, relative, bytes: bytes, expecting: expecting, cloneFrom: cloneFrom)
      return
    }
    let target = try CloudWire.decode(PortablePath.self, from: bytes)
    let mapping = try paths(roots)
    let source = try mapping.export(root.appendingPathComponent(relative).path)
    let link: String
    if source.projectId == target.projectId {
      guard case .ready(let projected) = try mapping.relativeLink(from: source, to: target) else { throw CloudFailure.unsafeConfiguration }
      link = projected
    } else { link = try mapping.project(target) }

    guard CloudFolderDisk.parents(root, relative, make: true) == .ready else { throw CloudFailure.unsafeConfiguration }
    let parts = relative.split(separator: "/").map(String.init)
    guard let name = parts.last, let top = BackendCloudBootFilesDisk.openRoot(root) else { throw CloudFailure.unavailable }
    defer { close(top) }
    guard let parent = try BackendCloudBootFilesDisk.descend(top, Array(parts.dropLast()), create: false) else { throw CloudFailure.unavailable }
    defer { close(parent) }
    guard !CloudFolderDisk.caseClash(root, relative) else { throw CloudFailure.versionChanged }
    let current = read(roots, path: path, root: root, relative: relative)
    switch current {
    case .absent: guard expecting == nil else { throw CloudFailure.versionChanged }
    case .file(let previous): guard previousHash(previous) == expecting else { throw CloudFailure.versionChanged }
    case .blocked: throw CloudFailure.unsafeConfiguration
    }
    let staged = ".td-cloud-" + UUID().uuidString.lowercased()
    let stageRelative = (parts.dropLast() + [staged]).joined(separator: "/")
    var removeStage = true
    defer { if removeStage { unlinkat(parent, staged, 0) } }
    guard symlinkat(link, parent, staged) == 0 else { throw CloudFailure.unavailable }
    if expecting == nil {
      guard renameatx_np(parent, staged, parent, name, UInt32(RENAME_EXCL)) == 0 else { throw CloudFailure.versionChanged }
    } else {
      guard renameatx_np(parent, staged, parent, name, UInt32(RENAME_SWAP)) == 0 else { throw CloudFailure.versionChanged }
      guard case .file(let displaced) = read(roots, path: path, root: root, relative: stageRelative), previousHash(displaced) == expecting else {
        if renameatx_np(parent, staged, parent, name, UInt32(RENAME_SWAP)) != 0 { removeStage = false }
        throw CloudFailure.versionChanged
      }
    }
    fsync(parent)
    guard case .file(let back) = read(roots, path: path, root: root, relative: relative), back == bytes else { throw CloudFailure.checksumMismatch }
  }
  static func previousHash(_ bytes: Data) -> String { BackendCloudBrainMemoryHash.bytes(bytes) }
  static func remove(_ roots: CloudFolderRoots, path: String, root: URL, relative: String, expecting: String) throws {
    guard CloudProjectFoldersRules.linkOriginal(path) != nil else {
      try CloudFolderDisk.remove(root, relative, expecting: expecting)
      return
    }
    guard CloudFolderDisk.parents(root, relative, make: false) == .ready,
      case .file(let bytes) = read(roots, path: path, root: root, relative: relative), previousHash(bytes) == expecting else { throw CloudFailure.versionChanged }
    guard let top = BackendCloudBootFilesDisk.openRoot(root) else { throw CloudFailure.unavailable }
    defer { close(top) }
    let parts = relative.split(separator: "/").map(String.init)
    guard let name = parts.last, let parent = try BackendCloudBootFilesDisk.descend(top, Array(parts.dropLast()), create: false) else { throw CloudFailure.unavailable }
    defer { close(parent) }
    let staged = ".td-cloud-" + UUID().uuidString.lowercased()
    let stageRelative = (parts.dropLast() + [staged]).joined(separator: "/")
    guard renameatx_np(parent, name, parent, staged, UInt32(RENAME_EXCL)) == 0 else { throw CloudFailure.versionChanged }
    guard case .file(let displaced) = read(roots, path: path, root: root, relative: stageRelative), previousHash(displaced) == expecting else {
      // Restore only into the now-empty name. A racing new file and the displaced node both survive.
      _ = renameatx_np(parent, staged, parent, name, UInt32(RENAME_EXCL))
      throw CloudFailure.versionChanged
    }
    guard unlinkat(parent, staged, 0) == 0 else { throw CloudFailure.unavailable }
    fsync(parent)
  }
}
