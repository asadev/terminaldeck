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
    /// Checkouts of which only the files are in this copy, not the commits, branches and stashes.
    public var withoutHistory: Int { excluded.filter { $0.hasSuffix(historyMark) }.count }
    /// What could not be copied safely, by kind (`LeftOut.rawValue`); kinds without any are not in it.
    public var leftOut: [String: Int] {
      var found: [String: Int] = [:]
      for line in excluded { if let kind = LeftOut.allCases.first(where: { line.hasSuffix($0.mark) }) { found[kind.rawValue, default: 0] += 1 } }
      return found
    }
  }
  private static let historyMark = ":partial-history"
  /// The one line about them, for the page and the tools: "1 folder saved without its history"; nil when there is none.
  public static func historyLine(_ folders: Int) -> String? {
    guard folders > 0 else { return nil }
    return folders == 1 ? "1 folder saved without its history" : "\(folders) folders saved without their history"
  }
  /// 1 Jan 2027: what cannot be copied safely. It is left out and counted; before, one such item stopped the copy of the
  /// whole project (two log files with the time in their name). Nothing of it is read or written.
  public enum LeftOut: String, CaseIterable, Sendable {
    /// A name the copy cannot hold on every computer (a colon, a backslash, a control character, too long).
    case name
    /// A folder with such a name, and everything in it.
    case folder
    /// A file this Mac may not open. A whole folder it may not open ends the copy, as before: one that is closed for a while
    /// would be missing in a copy that counts as whole, and a new Mac takes the newest.
    case closed
    /// A link whose text cannot be kept as written.
    case link
    var mark: String { ":left-out-" + rawValue }
    public func words(_ count: Int) -> String {
      switch self {
      case .name: "\(count) with a name the copy cannot hold"
      case .folder: "\(count) whole folders with such a name"
      case .closed: "\(count) this Mac may not open"
      case .link: "\(count) links it cannot keep"
      }
    }
  }
  /// The one line about them, by kind: "2 files and 1 whole folder left out" (a link counts as a file); nil when there is none.
  public static func leftOutLine(_ kinds: [String: Int]) -> String? {
    let folders = kinds[LeftOut.folder.rawValue] ?? 0, files = kinds.values.reduce(0, +) - folders
    let parts = [files > 0 ? "\(files) file" + (files == 1 ? "" : "s") : nil, folders > 0 ? "\(folders) whole folder" + (folders == 1 ? "" : "s") : nil].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " and ") + " left out"
  }
  /// In `Description.excluded`: "<worktree>:unchanged-worktree-files:<commit>:<branch, empty without one>:<its repository>".
  private static let worktreeMark = ":unchanged-worktree-files:"
  private static let rebuildable: Set<String> = ["node_modules", ".build", "DerivedData", ".next", ".nuxt", ".turbo", ".cache", "__pycache__", ".venv", "venv", "build-cache"]
  /// The last look's content hash per file, keyed by relative path: "stat stamp" + " " + sha256. A file whose
  /// stamp (device, inode, size, change and modify times) is unchanged is not read again; an empty cache hashes all.
  public typealias FileHashes = [String: String]

  /// 31 Dec (row 31): what a folder with more files than one copy can hold leaves out of its copy, because it is saved
  /// another way: files the project-folders owner carries itself (`carried`, asked with the path in this folder), and
  /// the unchanged files of linked worktrees whose repository lies in this same folder. That repository's copy holds
  /// their commits, branches and staged files; their changed and untracked files travel as plain files.
  public struct Leaving: Sendable {
    let carried: @Sendable (String) -> Bool
    /// What git tracks when the folder is a checkout itself: never carried by the project folders, so never left out.
    let tracked: Set<String>
    /// By their path in the folder; `main` is the path of the repository they belong to.
    let linked: [String: Linked]
    /// Checkouts without a whole history on this Mac (a shallow or partial clone, a worktree whose repository is gone): their files
    /// are copied, their history is not. One such folder must not stop the whole project.
    let plain: Set<String>
    struct Linked: Equatable, Sendable {
      let main: String
      let work: CloudCodeBackupGit.Worktree
    }
    public var worktrees: Int { linked.count }
    public var withoutHistory: Int { plain.count }
    func leaves(_ path: String, nested: Bool) -> Bool { !nested && !tracked.contains(path) && carried(path) }
    func sameWork(as other: Leaving) -> Bool { tracked == other.tracked && linked == other.linked && plain == other.plain }
  }
  public static func leaving(source: URL, scratch: URL, carried: @escaping @Sendable (String) -> Bool) async throws -> Leaving {
    let root = try CloudBackupDirectory(path: source.path)
    var own = Set<String>(), pointers: [String] = [], plain = Set<String>(), rootIsCheckout = false
    func partial(_ common: CloudBackupDirectory) -> Bool {
      let marked = ["shallow", "objects/info/alternates"].contains { path in
        guard let (folder, name) = try? common.parent(of: path) else { return false }
        return (try? folder.infoIfPresent(name)) != nil
      }
      if marked { return true }
      // A clone made with `--filter` fetches old file contents only when asked for; git marks its packs.
      guard let packs = try? common.parent(of: "objects/pack/pack").0, let names = try? packs.names() else { return false }
      return names.contains { $0.hasSuffix(".promisor") }
    }
    func visit(_ folder: CloudBackupDirectory, prefix: String, depth: Int) throws {
      guard depth < 128 else { throw CloudBackupError.limitExceeded }
      for name in try folder.names() {
        try Task.checkCancellation()
        guard let info = try folder.infoIfPresent(name) else { continue }
        let kind = info.st_mode & S_IFMT
        if name == ".git" {
          if prefix.isEmpty { rootIsCheckout = true }
          if kind == S_IFREG { pointers.append(prefix) }
          else if kind == S_IFDIR { if try partial(folder.directory(name)) { plain.insert(prefix) } else { own.insert(prefix) } }
        } else if kind == S_IFDIR, !isRebuildable(name, in: folder), try leftOut(folder, name, kind) == nil {
          try visit(folder.directory(name), prefix: prefix.isEmpty ? name : prefix + "/" + name, depth: depth + 1)
        }
      }
    }
    try visit(root, prefix: "", depth: 0)
    var tracked = Set<String>()
    if rootIsCheckout {
      let listed = try await ArrivalGitRestoreNativeGit(scratch: scratch).run(at: source, gitDirectory: nil, arguments: ["ls-files", "-z"], input: Data())
      guard listed.status == 0 else { throw CloudBackupError.incomplete }
      tracked = Set(listed.bytes.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
    }
    var linked: [String: Leaving.Linked] = [:]
    guard let real = realpath(source.path, nil) else { throw CloudBackupError.unavailable }
    let top = String(cString: real) + "/"
    free(real)
    for prefix in pointers where !prefix.isEmpty {
      let at = source.appendingPathComponent(prefix)
      let asked = try await ArrivalGitRestoreNativeGit(scratch: scratch).run(at: at, gitDirectory: nil,
        arguments: ["rev-parse", "--path-format=absolute", "--git-common-dir"], input: Data())
      let common = String(decoding: asked.bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
      guard asked.status == 0, let held = try? CloudBackupDirectory(path: common), !partial(held) else { plain.insert(prefix); continue }
      guard common.hasPrefix(top), common.hasSuffix("/.git") || common == top + ".git" else { continue }
      let main = String(common.dropFirst(top.count).dropLast(common == top + ".git" ? 4 : 5))
      guard own.contains(main), let work = try await CloudCodeBackupGit.worktree(source: at, scratch: scratch), work.common == common else { continue }
      linked[prefix] = .init(main: main, work: .init(common: common, head: work.head, branch: work.branch,
        files: work.files.filter { !madeAgain($0, at: at) }, objects: work.objects))
    }
    return .init(carried: carried, tracked: tracked, linked: linked, plain: plain)
  }
  /// The same rule as in the walk, for a path git named.
  private static func madeAgain(_ path: String, at root: URL) -> Bool {
    let parts = path.split(separator: "/").map(String.init)
    guard let last = parts.last else { return true }
    if isRuntime(last) || last == ".git" { return true }
    var folder = root.path
    for part in parts.dropLast() {
      if rebuildable.contains(part) || part.hasPrefix(".build-") { return true }
      if part == "target", ["Cargo.toml", "pom.xml"].contains(where: { FileManager.default.fileExists(atPath: folder + "/" + $0) }) { return true }
      folder += "/" + part
    }
    return false
  }

  /// Both walks hash the real working bytes. Git capture has its own before/after
  /// checks, so an editor or checkout racing the export cannot publish mixed work.
  /// `history`: this Mac's own folder for the history packs of this folder's earlier copies (fix11 D15), one folder
  /// per repository in it; a copy then sends only the history that is new.
  public static func capture(source: URL, package: URL, scratch: URL, preservingRepositories: [String] = [], history: URL? = nil,
    leaving: Leaving? = nil) async throws -> Description {
    let parent = try CloudBackupDirectory(path: package.deletingLastPathComponent().path)
    let root = try CloudBackupDirectory(path: source.path)
    guard try !parent.isWithin(root) else { throw CloudBackupError.unsafePath }
    let output = try parent.createDirectory(package.lastPathComponent)
    let work = try output.createDirectory("work")
    let (first, read) = try walk(root, target: work, leaving: leaving)
    let before = try await fingerprint(first, source: source, scratch: scratch)
    _ = try output.createDirectory("repositories")
    for relative in first.repositories {
      let repository = relative.isEmpty ? source : source.appendingPathComponent(relative)
      _ = try await CloudCodeBackupGit.capture(source: repository,
        package: package.appendingPathComponent("repositories/" + repositoryKey(relative)), scratch: scratch, allowedRoot: source,
        history: history?.appendingPathComponent(repositoryKey(relative), isDirectory: true),
        also: Array(Set((leaving?.linked ?? [:]).values.filter { $0.main == relative }.flatMap(\.work.objects))).sorted())
    }
    // A very large folder is not read twice: a file whose stamp is still the one it was read with did not change. What
    // git says about its worktrees is asked again, so a file changed meanwhile ends this copy as before.
    var now: Leaving?
    if let leaving {
      let again = try await Self.leaving(source: source, scratch: scratch, carried: leaving.carried)
      guard leaving.sameWork(as: again) else { throw CloudBackupError.changedDuringRead }
      now = again
    }
    let second = try walk(root, target: nil, known: leaving == nil ? [:] : read, leaving: now).walk
    let after = try await fingerprint(second, source: source, scratch: scratch)
    var pinned = stat(), current = stat()
    guard fstat(root.fd, &pinned) == 0, lstat(source.path, &current) == 0,
      pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino,
      first == second, before == after else { throw CloudBackupError.changedDuringRead }
    let description = Description(repositories: Array(Set(first.repositories + preservingRepositories)).sorted(), sourceDigest: before, excluded: first.excluded)
    try output.writeNew("code.json", bytes: readable(description))
    return description
  }
  /// `restore` reads this much of it: a longer one (many thousands of names left out) would be a copy nobody gets back.
  static func readable(_ description: Description) throws -> Data {
    let bytes = try CloudWire.canonical(description)
    guard bytes.count <= CloudWire.maximumPlainChunkBytes else { throw CloudBackupError.limitExceeded }
    return bytes
  }

  public static func fingerprint(source: URL, scratch: URL) async throws -> String {
    try await fingerprint(source: source, scratch: scratch, known: [:]).digest
  }
  /// The periodic look: only files whose stamp moved since `known` are read. Returns the hashes for the next look.
  public static func fingerprint(source: URL, scratch: URL, known: FileHashes, leaving: Leaving? = nil) async throws -> (digest: String, hashes: FileHashes) {
    let result = try walk(CloudBackupDirectory(path: source.path), target: nil, known: known, leaving: leaving)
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
    try await nameCommits(description, work: work, scratch: scratch)
    return work
  }
  /// A linked worktree comes back as plain files, its commits in its repository. Without a branch nothing there named them
  /// (and git clears away what nothing names), so such a commit gets a branch of its own. Never over a branch that is there,
  /// and never a reason to stop the restore.
  private static func nameCommits(_ description: Description, work: URL, scratch: URL) async throws {
    let git = ArrivalGitRestoreNativeGit(scratch: scratch)
    for line in description.excluded {
      guard let mark = line.range(of: worktreeMark, options: .backwards) else { continue }
      let fields = line[mark.upperBound...].split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
      guard fields.count == 3, fields[1].isEmpty, [40, 64].contains(fields[0].count),
        fields[0].allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }), description.repositories.contains(fields[2]) else { continue }
      let head = fields[0], worktree = String(line[..<mark.lowerBound])
      let repository = fields[2].isEmpty ? work : work.appendingPathComponent(fields[2])
      let named = try await git.run(at: repository, gitDirectory: nil, arguments: ["for-each-ref", "--count=1", "--format=%(refname)", "--contains", head], input: Data())
      if named.status == 0, !named.bytes.isEmpty { continue }
      let plain = String(worktree.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }.suffix(60))
      let branch = "worktree-" + plain + "-" + head.prefix(8)
      // The zeros: only when no such branch is there.
      let made = try await git.run(at: repository, gitDirectory: nil,
        arguments: ["update-ref", "refs/heads/" + branch, head, String(repeating: "0", count: head.count)], input: Data())
      CloudSyncDiagnostics.shared.info("code backup: the worktree " + worktree + " had no branch; its commit " + head
        + (made.status == 0 ? " is now the branch " + branch : " could not be given the branch " + branch))
    }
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
  public static func measure(source: URL, stopAfter limit: Int64, stopAfterItems most: Int = .max, leaving: Leaving? = nil) throws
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
    func visit(_ folder: CloudBackupDirectory, at url: URL, prefix: String, nested: Bool, depth: Int) throws {
      guard depth < 128 else { throw CloudBackupError.limitExceeded }
      let names = try folder.names()
      if let linked = leaving?.linked[prefix], names.contains(".git") {
        for path in linked.work.files {
          guard let (parent, name) = try? folder.parent(of: path), let info = try parent.infoIfPresent(name) else { continue }
          items += 1
          if info.st_mode & S_IFMT == S_IFREG { total += Int64(info.st_size) }
        }
        return
      }
      let nested = nested || (!prefix.isEmpty && names.contains(".git"))
      for name in names where total <= limit && items <= most {
        try Task.checkCancellation()
        let path = prefix.isEmpty ? name : prefix + "/" + name
        if name == ".git" { if leaving?.plain.contains(prefix) != true { history(url.appendingPathComponent(name)) }; continue }
        let info = try folder.info(name), kind = info.st_mode & S_IFMT
        if isRuntime(name) { continue }
        if kind == S_IFREG {
          if leaving?.leaves(path, nested: nested) == true { continue }
          items += 1
          total += Int64(info.st_size)
          if ["db", "sqlite", "sqlite3"].contains((name as NSString).pathExtension.lowercased()) { databases += Int64(info.st_size) }
        }
        else if kind == S_IFDIR, !isRebuildable(name, in: folder) {
          if try leftOut(folder, name, kind) != nil { continue }
          items += 1
          let before = items
          try visit(folder.directory(name), at: url.appendingPathComponent(name), prefix: path, nested: nested, depth: depth + 1)
          // A folder that holds only what is left out is no item of the copy.
          if leaving != nil, !nested, items == before { items -= 1 }
        } else if kind == S_IFLNK { items += 1 }
      }
    }
    try visit(CloudBackupDirectory(path: source.path), at: source, prefix: "", nested: false, depth: 0)
    return (total, packed, databases, items)
  }

  /// Why this one item cannot be copied safely; nil: it can. Only what will be so again at the next look: an item that
  /// went away or changed meanwhile ends the copy as before. A link is never followed, here as everywhere.
  private static func leftOut(_ folder: CloudBackupDirectory, _ name: String, _ kind: mode_t) throws -> LeftOut? {
    guard (try? CloudBackupPaths.components(name)) != nil else { return kind == S_IFDIR ? .folder : .name }
    switch kind {
    case S_IFREG:
      errno = 0
      return faccessat(folder.fd, name, R_OK, AT_SYMLINK_NOFOLLOW) != 0 && [EACCES, EPERM].contains(errno) ? .closed : nil
    case S_IFLNK:
      var buffer = [UInt8](repeating: 0, count: 1025)
      let length = readlinkat(folder.fd, name, &buffer, buffer.count)
      guard length >= 0 else { return nil }
      return length == 0 || length >= 1024 || String(bytes: buffer.prefix(length), encoding: .utf8) == nil ? .link : nil
    default: return nil
    }
  }

  private struct Walk: Equatable {
    let digest: String
    let repositories: [String]
    let excluded: [String]
  }
  /// A copy (`target`) always reads every byte; only the target-less look uses `known`.
  /// The copy of a very large folder trusts it in its second walk too, with the hashes its first walk just read.
  private static func walk(_ root: CloudBackupDirectory, target: CloudBackupDirectory?, known: FileHashes = [:], leaving: Leaving? = nil) throws -> (walk: Walk, hashes: FileHashes) {
    var digest = SHA256(), repositories: [String] = [], excluded: [String] = [], hashes: FileHashes = [:]
    // A file changed within the last two seconds may change again inside the same clock tick: never trusted from, or kept in, the cache.
    let settled = Int(time(nil)) - 2
    func add(_ text: String) { digest.update(data: Data((text + "\0").utf8)) }
    /// One file or link, its own name in `folder`; `path` is its path in the whole folder.
    func take(_ folder: CloudBackupDirectory, _ name: String, _ info: stat, path: String, target: CloudBackupDirectory?) throws {
      let kind = info.st_mode & S_IFMT
      if kind == S_IFREG {
        let stamp = CloudBackupDirectory.fingerprint(info)
        let fresh = max(Int(info.st_mtimespec.tv_sec), Int(info.st_ctimespec.tv_sec)) < settled
        if target == nil, fresh, let entry = known[path], entry.hasPrefix(stamp + " ") {
          hashes[path] = entry
          digest.update(data: Data(entry.dropFirst(stamp.count + 1).utf8))
          return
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
    /// true: something in this folder was left out (`leaving`), so an empty copy of the folder says nothing.
    func visit(_ folder: CloudBackupDirectory, target: CloudBackupDirectory?, prefix: String, nested: Bool, depth: Int) throws -> Bool {
      guard depth < 128 else { throw CloudBackupError.limitExceeded }
      let names = try folder.names()
      if let work = leaving?.linked[prefix]?.work, names.contains(".git") {
        excluded.append(prefix + worktreeMark + work.head + ":" + work.branch + ":" + (leaving?.linked[prefix]?.main ?? ""))
        add(prefix + ":worktree:" + work.head + ":" + work.branch)
        for relative in work.files {
          try Task.checkCancellation()
          let path = prefix + "/" + relative
          guard (try? CloudBackupPaths.components(path)) != nil else { excluded.append(path + LeftOut.name.mark); continue }
          // Git also names a file he deleted.
          guard let (parent, name) = try? folder.parent(of: relative), let info = try parent.infoIfPresent(name) else { add(path + ":gone"); continue }
          if let why = try leftOut(parent, name, info.st_mode & S_IFMT) { excluded.append(path + why.mark); continue }
          add(path + ":" + String(info.st_mode & S_IFMT) + ":" + String(info.st_mode & 0o777))
          try take(parent, name, info, path: path, target: target?.parent(of: relative, create: true).0)
        }
        return true
      }
      let nested = nested || (!prefix.isEmpty && names.contains(".git"))
      var left = false
      for name in names {
        try Task.checkCancellation()
        let path = prefix.isEmpty ? name : prefix + "/" + name
        let info = try folder.info(name), kind = info.st_mode & S_IFMT
        if name == ".git" {
          guard kind == S_IFDIR || kind == S_IFREG else { throw CloudBackupError.unsafePath }
          if leaving?.plain.contains(prefix) == true { excluded.append(path + historyMark); continue }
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
        if kind == S_IFREG, leaving?.leaves(path, nested: nested) == true { left = true; continue }
        if let why = (try? CloudBackupPaths.components(path)) == nil ? (kind == S_IFDIR ? .folder : .name) : try leftOut(folder, name, kind) {
          excluded.append(path + why.mark); left = true; continue
        }
        // Outside a checkout a folder is told by what it holds: folders of files that are left out come and go.
        if leaving == nil || nested || kind != S_IFDIR { add(path + ":" + String(kind) + ":" + String(info.st_mode & 0o777)) }
        if kind == S_IFDIR {
          let child = try folder.directory(name)
          let copy = try target?.createDirectory(name)
          if try visit(child, target: copy, prefix: path, nested: nested, depth: depth + 1) {
            left = true
            // Only an empty one goes.
            if let target { _ = unlinkat(target.fd, name, AT_REMOVEDIR) }
          }
        } else { try take(folder, name, info, path: path, target: target) }
      }
      return left
    }
    _ = try visit(root, target: target, prefix: "", nested: false, depth: 0)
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
