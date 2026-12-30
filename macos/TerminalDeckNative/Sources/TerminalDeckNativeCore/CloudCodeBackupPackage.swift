import CryptoKit
import Darwin
import Foundation

/// Private staging for the released backup owner. Paths in this description are
/// relative to one registered project root; they never select a destination Mac path.
public enum CloudCodeBackupPackage {
  public struct Description: Codable, Equatable, Sendable {
    public let repositories: [String]
    public let sourceDigest: String
    public let excluded: [String]
  }
  private static let rebuildable: Set<String> = ["node_modules", ".build", "DerivedData", ".next", ".nuxt", ".turbo", ".cache", "__pycache__", ".venv", "venv", "build-cache"]
  /// The last look's content hash per file, keyed by relative path: "stat stamp" + " " + sha256. A file whose
  /// stamp (device, inode, size, change and modify times) is unchanged is not read again; an empty cache hashes all.
  public typealias FileHashes = [String: String]

  /// Both walks hash the real working bytes. Git capture has its own before/after
  /// checks, so an editor or checkout racing the export cannot publish mixed work.
  /// `history`: this Mac's own folder for the history packs of this folder's earlier copies (fix11 D15), one folder
  /// per repository in it; a copy then sends only the history that is new.
  public static func capture(source: URL, package: URL, scratch: URL, preservingRepositories: [String] = [], history: URL? = nil) async throws -> Description {
    let parent = try CloudBackupDirectory(path: package.deletingLastPathComponent().path)
    let root = try CloudBackupDirectory(path: source.path)
    guard try !parent.isWithin(root) else { throw CloudBackupError.unsafePath }
    let output = try parent.createDirectory(package.lastPathComponent)
    let work = try output.createDirectory("work")
    let first = try walk(root, target: work).walk
    let before = try await fingerprint(first, source: source, scratch: scratch)
    _ = try output.createDirectory("repositories")
    for relative in first.repositories {
      let repository = relative.isEmpty ? source : source.appendingPathComponent(relative)
      _ = try await CloudCodeBackupGit.capture(source: repository,
        package: package.appendingPathComponent("repositories/" + repositoryKey(relative)), scratch: scratch, allowedRoot: source,
        history: history?.appendingPathComponent(repositoryKey(relative), isDirectory: true))
    }
    let second = try walk(root, target: nil).walk
    let after = try await fingerprint(second, source: source, scratch: scratch)
    var pinned = stat(), current = stat()
    guard fstat(root.fd, &pinned) == 0, lstat(source.path, &current) == 0,
      pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino,
      first == second, before == after else { throw CloudBackupError.changedDuringRead }
    let description = Description(repositories: Array(Set(first.repositories + preservingRepositories)).sorted(), sourceDigest: before, excluded: first.excluded)
    try output.writeNew("code.json", bytes: CloudWire.canonical(description))
    return description
  }

  public static func fingerprint(source: URL, scratch: URL) async throws -> String {
    try await fingerprint(source: source, scratch: scratch, known: [:]).digest
  }
  /// The periodic look: only files whose stamp moved since `known` are read. Returns the hashes for the next look.
  public static func fingerprint(source: URL, scratch: URL, known: FileHashes) async throws -> (digest: String, hashes: FileHashes) {
    let result = try walk(CloudBackupDirectory(path: source.path), target: nil, known: known)
    return (try await fingerprint(result.walk, source: source, scratch: scratch), result.hashes)
  }
  private static func fingerprint(_ walk: Walk, source: URL, scratch: URL) async throws -> String {
    var parts = [walk.digest]
    for path in walk.repositories {
      parts.append(try await CloudCodeBackupGit.fingerprint(source: path.isEmpty ? source : source.appendingPathComponent(path), scratch: scratch))
    }
    return try CloudBackupDigest.of(parts)
  }

  /// Reconstruct only inside a fresh private directory. The backend's existing
  /// get-code publisher merges into the project and moves Git's directory last.
  public static func restore(package: URL, scratch: URL) async throws -> URL {
    let root = try CloudBackupDirectory(path: package.path)
    let fd = try root.file("code.json")
    defer { close(fd) }
    let description = try CloudWire.decode(Description.self,
      from: CloudBackupDirectory.readChunk(fd, maximum: CloudWire.maximumPlainChunkBytes), maximumBytes: CloudWire.maximumPlainChunkBytes)
    guard Set(description.repositories).count == description.repositories.count else { throw CloudBackupError.invalidManifest }
    let work = package.appendingPathComponent("work")
    // A crafted pack whose top entry `work` is a link would route Git's restore and placement through it:
    // when present it must be a real folder (opened without following a link; a link throws).
    func realWork() throws { var info = stat(); if lstat(work.path, &info) == 0 { _ = try root.directory("work") } }
    try realWork()
    for relative in description.repositories {
      if !relative.isEmpty { _ = try CloudBackupPaths.components(relative) }
      let destination = relative.isEmpty ? work : work.appendingPathComponent(relative)
      try await CloudCodeBackupGit.restore(package: package.appendingPathComponent("repositories/" + repositoryKey(relative)), destination: destination, scratch: scratch)
    }
    try realWork()
    return work
  }

  public static func classification(path: String, sourceId: String) -> CloudSecretClassification {
    // History/index/stash data can contain credentials regardless of its filename.
    if path == "repositories" || path.hasPrefix("repositories/") { return .init(storageClass: .secrets, purpose: .backup, rule: "sealed-code-history") }
    return CloudSecretsPolicy.classify(relativePath: path.hasPrefix("work/") ? String(path.dropFirst(5)) : path, sourceId: sourceId)
  }
  private static func repositoryKey(_ relative: String) -> String { CloudBackupDigest.sha256(Data(relative.utf8)) }

  private static func isRebuildable(_ name: String, in folder: CloudBackupDirectory) -> Bool {
    rebuildable.contains(name) || name.hasPrefix(".build-")
      || (name == "target" && ((try? folder.info("Cargo.toml")) != nil || (try? folder.info("pom.xml")) != nil))
  }
  private static func isRuntime(_ name: String) -> Bool {
    ["SingletonLock", "SingletonSocket", "postmaster.pid", "mongod.lock", "hook-endpoint.conf"].contains(name) || name.hasSuffix(".sock")
  }
  /// 15 Dec 2026 (SYNC-WRITES.md, part 10): how much one copy of this folder holds, by file size only (no file is read): the
  /// files `walk` takes, and the whole history of each repository in it (a first copy packs all of it; since fix11 D15 a later
  /// copy packs only what is new, so this over-counts a later copy, which only an opt-in stricter limit reads). Counting ends
  /// once it is past `stopAfter`, so a very large folder is known to be too large after a moment.
  public static func size(source: URL, stopAfter limit: Int64) throws -> Int64 {
    try measure(source: source, stopAfter: limit).total
  }
  /// d24: `total` as `size` says it, and of that what a copy really writes on this Mac: the repositories' `history`
  /// (packed anew) and the `databases` (exported). Every other file is cloned and takes no room. `items`: the files,
  /// folders and links a copy lists; counting also ends once they are past `stopAfterItems`.
  public static func measure(source: URL, stopAfter limit: Int64, stopAfterItems most: Int = .max) throws
    -> (total: Int64, history: Int64, databases: Int64, items: Int) {
    var total: Int64 = 0, packed: Int64 = 0, databases: Int64 = 0, items = 0
    func history(_ git: URL) {
      var common = git, info = stat()
      // A worktree's `.git` is a file that names its own folder, and that folder names the shared one.
      if lstat(git.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
        func line(_ file: URL) -> String? {
          (try? String(contentsOf: file, encoding: .utf8))?.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) }
        }
        guard let named = line(git), named.hasPrefix("gitdir:") else { return }
        let path = named.dropFirst(7).trimmingCharacters(in: .whitespaces)
        let own = path.hasPrefix("/") ? URL(fileURLWithPath: path) : git.deletingLastPathComponent().appendingPathComponent(path)
        common = line(own.appendingPathComponent("commondir")).map { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : own.appendingPathComponent($0) } ?? own
      }
      for part in ["objects", "lfs"] {
        guard let walker = FileManager.default.enumerator(atPath: common.appendingPathComponent(part).path) else { continue }
        while total <= limit, walker.nextObject() != nil {
          guard let file = walker.fileAttributes, file[.type] as? FileAttributeType == .typeRegular else { continue }
          let bytes = (file[.size] as? NSNumber)?.int64Value ?? 0
          total += bytes; packed += bytes
        }
      }
    }
    func visit(_ folder: CloudBackupDirectory, at url: URL, depth: Int) throws {
      guard depth < 128 else { throw CloudBackupError.limitExceeded }
      for name in try folder.names() where total <= limit && items <= most {
        try Task.checkCancellation()
        if name == ".git" { history(url.appendingPathComponent(name)); continue }
        let info = try folder.info(name), kind = info.st_mode & S_IFMT
        if isRuntime(name) { continue }
        if kind == S_IFREG {
          items += 1
          total += Int64(info.st_size)
          if ["db", "sqlite", "sqlite3"].contains((name as NSString).pathExtension.lowercased()) { databases += Int64(info.st_size) }
        }
        else if kind == S_IFDIR, !isRebuildable(name, in: folder) {
          items += 1
          try visit(folder.directory(name), at: url.appendingPathComponent(name), depth: depth + 1)
        } else if kind == S_IFLNK { items += 1 }
      }
    }
    try visit(CloudBackupDirectory(path: source.path), at: source, depth: 0)
    return (total, packed, databases, items)
  }

  private struct Walk: Equatable {
    let digest: String
    let repositories: [String]
    let excluded: [String]
  }
  /// A copy (`target`) always reads every byte; only the target-less look uses `known`.
  private static func walk(_ root: CloudBackupDirectory, target: CloudBackupDirectory?, known: FileHashes = [:]) throws -> (walk: Walk, hashes: FileHashes) {
    var digest = SHA256(), repositories: [String] = [], excluded: [String] = [], hashes: FileHashes = [:]
    // A file changed within the last two seconds may change again inside the same clock tick: never trusted from, or kept in, the cache.
    let settled = Int(time(nil)) - 2
    func add(_ text: String) { digest.update(data: Data((text + "\0").utf8)) }
    func visit(_ folder: CloudBackupDirectory, target: CloudBackupDirectory?, prefix: String, depth: Int) throws {
      guard depth < 128 else { throw CloudBackupError.limitExceeded }
      for name in try folder.names() {
        try Task.checkCancellation()
        let path = prefix.isEmpty ? name : prefix + "/" + name
        _ = try CloudBackupPaths.components(path)
        let info = try folder.info(name), kind = info.st_mode & S_IFMT
        if name == ".git" {
          guard kind == S_IFDIR || kind == S_IFREG else { throw CloudBackupError.unsafePath }
          repositories.append(prefix)
          // Git metadata participates in change detection, but never in the work copy.
          add(path + ":" + CloudBackupDirectory.fingerprint(info))
          continue
        }
        if kind == S_IFDIR && isRebuildable(name, in: folder) {
          excluded.append(path + ":rebuildable-directory"); continue
        }
        if isRuntime(name) {
          excluded.append(path + ":runtime-lock-or-endpoint"); continue
        }
        add(path + ":" + String(kind) + ":" + String(info.st_mode & 0o777))
        if kind == S_IFDIR {
          let child = try folder.directory(name)
          let copy = try target?.createDirectory(name)
          try visit(child, target: copy, prefix: path, depth: depth + 1)
        } else if kind == S_IFREG {
          let stamp = CloudBackupDirectory.fingerprint(info)
          let fresh = max(Int(info.st_mtimespec.tv_sec), Int(info.st_ctimespec.tv_sec)) < settled
          if target == nil, fresh, let entry = known[path], entry.hasPrefix(stamp + " ") {
            hashes[path] = entry
            digest.update(data: Data(entry.dropFirst(stamp.count + 1).utf8))
            continue
          }
          let fd = try folder.file(name)
          defer { close(fd) }
          var before = stat()
          guard fstat(fd, &before) == 0 else { throw CloudBackupError.unavailable }
          var content = SHA256()
          while true {
            let bytes = try CloudBackupDirectory.readChunk(fd, maximum: 262_144)
            if bytes.isEmpty { break }
            content.update(data: bytes)
          }
          var after = stat()
          guard fstat(fd, &after) == 0, CloudBackupDirectory.fingerprint(before) == CloudBackupDirectory.fingerprint(after),
            try CloudBackupDirectory.fingerprint(folder.info(name)) == CloudBackupDirectory.fingerprint(before) else { throw CloudBackupError.changedDuringRead }
          let hash = content.finalize().map { String(format: "%02x", $0) }.joined()
          digest.update(data: Data(hash.utf8))
          if fresh { hashes[path] = CloudBackupDirectory.fingerprint(before) + " " + hash }
          if let target { try CloudCodeBackupGit.copy(folder, name: name, to: target, as: name) }
        } else if kind == S_IFLNK {
          let link = try folder.link(name)
          // Kept as written, never followed: a project's '../' or '/' link no longer stops its whole folder.
          try CloudBackupPaths.linkAsWritten(link, at: path)
          add(link)
          if let target { guard symlinkat(link, target.fd, name) == 0 else { throw CloudBackupError.unavailable } }
        } else { excluded.append(path + ":runtime-file") }
      }
    }
    try visit(root, target: target, prefix: "", depth: 0)
    return (.init(digest: digest.finalize().map { String(format: "%02x", $0) }.joined(), repositories: repositories, excluded: excluded), hashes)
  }
  private static func gitStamp(_ folder: CloudBackupDirectory, prefix: String, depth: Int, digest: inout SHA256) throws {
    guard depth < 128 else { throw CloudBackupError.limitExceeded }
    for name in try folder.names() where !name.hasSuffix(".lock") {
      let info = try folder.info(name), path = prefix + "/" + name
      // Objects are immutable; their stat identity is enough. Refs/index/config/reflogs
      // are small and their stamps include inode, size, ctime and nanosecond mtime.
      digest.update(data: Data((path + ":" + CloudBackupDirectory.fingerprint(info) + "\0").utf8))
      if info.st_mode & S_IFMT == S_IFDIR { try gitStamp(folder.directory(name), prefix: path, depth: depth + 1, digest: &digest) }
      else if info.st_mode & S_IFMT != S_IFREG { throw CloudBackupError.unsafePath }
    }
  }
}
