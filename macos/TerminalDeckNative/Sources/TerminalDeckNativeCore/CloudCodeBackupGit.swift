import CryptoKit
import Darwin
import Foundation

/// A Git-owned export inside an ordinary sealed backup. No config, hooks, filters or
/// credential helper from the source is installed on the receiving Mac.
public enum CloudCodeBackupGit {
  public struct Facts: Codable, Equatable, Sendable {
    public let format: String
    public let head: String?
    public let branch: String?
    public let refs: Data
    public let index: Data
    public let stashes: Data
    public let remotes: [String: String]
    public let packHash: String
    public let lfs: [String: String]
    /// fix11 D15: the later history packs, `history-1.pack` on, oldest first (their hashes). Each holds only what the
    /// packs before it do not; absent when `history.pack` holds the whole history (every copy before this version).
    public let layers: [String]?
  }

  /// Linked worktrees keep their index/refs outside the working folder. Include
  /// those real Git facts in change detection instead of watching just .git's pointer.
  public static func fingerprint(source: URL, scratch: URL) async throws -> String {
    let git = ArrivalGitRestoreNativeGit(scratch: scratch)
    var digest = SHA256()
    for arguments in [["rev-parse", "--verify", "HEAD"], ["symbolic-ref", "-q", "HEAD"],
      ["for-each-ref", "--format=%(objectname) %(refname) %(symref)"], ["ls-files", "--stage", "-z"],
      ["reflog", "show", "--all", "--format=%H"], ["config", "--local", "--null", "--get-regexp", "^remote\\..*\\.url$"]] {
      let result = try await git.run(at: source, gitDirectory: nil, arguments: arguments, input: Data())
      let optional = arguments.first == "symbolic-ref" || arguments.first == "reflog" || arguments.first == "config" || arguments == ["rev-parse", "--verify", "HEAD"]
      guard result.status == 0 || optional && [1, 128].contains(result.status) else { throw CloudBackupError.incomplete }
      digest.update(data: Data(arguments.joined(separator: "\0").utf8))
      digest.update(data: result.bytes)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// 31 Dec (row 31): what a linked worktree holds that its repository does not. `common`: the repository's own `.git`.
  /// `files`: changed, staged and untracked files, ignored ones too (git's own look, by its file stamps). `objects`: its commit
  /// and everything in its index, so nothing staged is lost when the repository's copy packs them. nil: its files cannot
  /// be told from its repository (a merge under way, a repository inside it, no commit yet, a file git must not look at), so
  /// it is copied whole.
  struct Worktree: Equatable, Sendable {
    let common: String
    let head: String
    let branch: String
    let files: [String]
    let objects: [String]
  }
  static func worktree(source: URL, scratch: URL) async throws -> Worktree? {
    let git = ArrivalGitRestoreNativeGit(scratch: scratch)
    func command(_ arguments: [String]) async throws -> Data? {
      let result = try await git.run(at: source, gitDirectory: nil, arguments: arguments, input: Data())
      return result.status == 0 ? result.bytes : nil
    }
    func line(_ arguments: [String]) async throws -> String? {
      try await command(arguments).map { String(decoding: $0, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }
    guard let common = try await line(["rev-parse", "--path-format=absolute", "--git-common-dir"]),
      let head = try await line(["rev-parse", "--verify", "HEAD"]), let index = try await command(["ls-files", "--stage", "-z"]),
      let marks = try await command(["ls-files", "-v", "-z"]) else { return nil }
    // A file git was told not to look at (`S`: skip-worktree, a small letter: assume-unchanged) is never named as changed.
    guard !marks.split(separator: 0).contains(where: { row in
      row.first.map { $0 == UInt8(ascii: "S") || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) } ?? false
    }) else { return nil }
    var objects: Set<String> = [head]
    for row in index.split(separator: 0) {
      let fields = String(decoding: row, as: UTF8.self).split(maxSplits: 3, whereSeparator: { $0 == " " || $0 == "\t" })
      guard fields.count == 4, fields[0] != "160000", fields[2] == "0" else { return nil }
      objects.insert(String(fields[1]))
    }
    // A file only announced to git (`add --intent-to-add`) is listed with the empty content, which need not be stored.
    objects.subtract(["e69de29bb2d1d6434b8b29ae775ad8c2e48c5391", "473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813"])
    guard let listed = try await command(["ls-files", "-z", "--modified", "--others"]),
      let staged = try await command(["diff-index", "--cached", "--name-only", "--no-renames", "-z", head]) else { return nil }
    var files = Set<Data>()
    for row in listed.split(separator: 0) + staged.split(separator: 0) {
      // "folder/": a repository of its own inside it.
      if row.last == UInt8(ascii: "/") { return nil }
      files.insert(Data(row))
    }
    let paths = files.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { String(data: $0, encoding: .utf8) }
    guard paths.count == files.count else { return nil }
    return .init(common: common, head: head, branch: try await line(["symbolic-ref", "-q", "HEAD"]) ?? "", files: paths, objects: objects.sorted())
  }

  /// `history`: this Mac's own folder for the packs of this repository's earlier copies (fix11 D15). With it, a copy
  /// carries those packs unchanged and packs only what is new since them; without it, the whole history is packed.
  /// `also`: objects its linked worktrees hold (`Worktree.objects`), packed with it.
  public static func capture(source: URL, package: URL, scratch: URL, allowedRoot: URL? = nil, history: URL? = nil, also: [String] = []) async throws -> Facts {
    let parent = try CloudBackupDirectory(path: package.deletingLastPathComponent().path)
    let output = try parent.createDirectory(package.lastPathComponent)
    let sourceDirectory = try CloudBackupDirectory(path: source.path)
    guard try !parent.isWithin(sourceDirectory) else { throw CloudBackupError.unsafePath }
    if let history {
      try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      guard try !CloudBackupDirectory(path: history.path).isWithin(sourceDirectory) else { throw CloudBackupError.unsafePath }
    }
    let git = ArrivalGitRestoreNativeGit(scratch: scratch)
    func command(_ arguments: [String], absent: Set<Int32> = []) async throws -> Data {
      let result = try await git.run(at: source, gitDirectory: nil, arguments: arguments, input: Data())
      guard result.status == 0 || absent.contains(result.status) else { throw CloudBackupError.incomplete }
      return result.status == 0 ? result.bytes : Data()
    }
    func line(_ arguments: [String], absent: Set<Int32> = []) async throws -> String {
      String(decoding: try await command(arguments, absent: absent), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let common = try await line(["rev-parse", "--path-format=absolute", "--git-common-dir"])
    let commonDirectory = try CloudBackupDirectory(path: common)
    let boundary = try CloudBackupDirectory(path: (allowedRoot ?? source).path)
    if try !commonDirectory.isWithin(boundary) {
      // A gitfile is not an ownership grant. The real common repository must
      // independently list this registered folder as one of its worktrees.
      let membership = try await ArrivalRepositoryNativeGit(scratch: scratch).run(at: source,
        arguments: ["worktree", "list", "--porcelain", "-z"])
      guard membership.status == 0, membership.bytes.split(separator: 0).contains(where: {
        String(decoding: $0, as: UTF8.self) == "worktree " + source.path
      }) else { throw CloudBackupError.unsafePath }
    }
    // A partial clone would let a read fetch missing objects. A full local fallback must
    // actually hold its objects, independently of any provider or old Mac.
    for path in ["shallow", "objects/info/alternates"] {
      if let (folder, name) = try? commonDirectory.parent(of: path), try folder.infoIfPresent(name) != nil {
        throw CloudBackupError.incomplete
      }
    }
    let format = try await line(["rev-parse", "--show-object-format"])
    guard ["sha1", "sha256"].contains(format) else { throw CloudBackupError.invalidManifest }
    let rawHead = try await line(["rev-parse", "--verify", "HEAD"], absent: [128])
    let rawBranch = try await line(["symbolic-ref", "-q", "HEAD"], absent: [1])
    let refs = try await command(["for-each-ref", "--format=%(objectname) %(refname) %(symref)"])
    let index = try await command(["ls-files", "--stage", "-z"])
    let stashes = try await command(["reflog", "show", "--format=%H", "refs/stash"], absent: [1, 128])
    let reflogs = try await command(["reflog", "show", "--all", "--format=%H"], absent: [1, 128])
    var roots = Set(also)
    if !rawHead.isEmpty { roots.insert(rawHead) }
    for row in String(decoding: refs, as: UTF8.self).split(separator: "\n") {
      if let oid = row.split(separator: " ").first { roots.insert(String(oid)) }
    }
    for row in String(decoding: reflogs, as: UTF8.self).split(separator: "\n") { roots.insert(String(row)) }
    // Every stash entry is restored, so every one is packed (not only those a reflog walk reports).
    for row in String(decoding: stashes, as: UTF8.self).split(separator: "\n") { roots.insert(String(row)) }
    for row in index.split(separator: 0) {
      let fields = String(decoding: row, as: UTF8.self).split(maxSplits: 3, whereSeparator: { $0 == " " || $0 == "\t" })
      guard fields.count == 4 else { throw CloudBackupError.invalidManifest }
      if fields[0] != "160000", !fields[1].allSatisfy({ $0 == "0" }) { roots.insert(String(fields[1])) }
    }
    guard roots.allSatisfy({ oid($0, format: format) }) else { throw CloudBackupError.invalidManifest }
    let pack = package.appendingPathComponent("history.pack")
    let capture = ArrivalGitCaptureNativeGit(scratch: scratch)
    let packHash: String, layers: [String]?
    if let history {
      // fix11 D15: the same packs, byte for byte, as the copies before (the Cloud already holds their parts), plus
      // one of only what is new. Before, every copy packed the whole history anew and sent all of it again.
      let kept = try await layered(capture, source: source, roots: roots, history: history, present: { ids in
        guard !ids.isEmpty else { return [] }
        let result = try await git.run(at: source, gitDirectory: nil, arguments: ["cat-file", "--batch-check"], input: Data(ids.map { $0 + "\n" }.joined().utf8))
        guard result.status == 0 else { throw CloudBackupError.incomplete }
        // "<id> <type> <size>" for an object it holds, "<id> missing" for one it does not.
        return String(decoding: result.bytes, as: UTF8.self).split(separator: "\n").compactMap { row in
          let fields = row.split(separator: " ")
          return fields.count == 3 ? String(fields[0]) : nil
        }
      })
      for (index, item) in kept.enumerated() {
        try place(history.appendingPathComponent(item.file), at: index == 0 ? pack : package.appendingPathComponent("history-\(index).pack"))
      }
      packHash = kept[0].hash
      layers = kept.count > 1 ? kept.dropFirst().map(\.hash) : nil
    } else {
      try await capture.pack(at: source, roots: roots.sorted(), prerequisites: [], output: pack)
      packHash = try hash(pack); layers = nil
    }
    // Reuse the V2 historical-pointer reader, including index-only blobs. A missing
    // payload is a real failure, never a pointer presented as the restored large file.
    let pointers = try await capture.lfsPointers(at: source, roots: roots.sorted())
    let held = try await ArrivalRepositoryNativeFiles().lfsObjects(in: URL(fileURLWithPath: common))
    var lfs: [String: String] = [:]
    if !pointers.isEmpty || !held.isEmpty {
      let files = try output.createDirectory("lfs")
      for pointer in Dictionary(grouping: pointers + held, by: \.oid).values {
        guard let item = pointer.first, pointer.allSatisfy({ $0.size == item.size }), item.oid.count == 64 else {
          throw CloudBackupError.invalidManifest
        }
        let relative = "lfs/objects/" + item.oid.prefix(2) + "/" + item.oid.dropFirst(2).prefix(2) + "/" + item.oid
        let (folder, name) = try commonDirectory.parent(of: relative)
        try copy(folder, name: name, to: files, as: item.oid)
        guard try hash(package.appendingPathComponent("lfs/" + item.oid)) == item.oid else { throw CloudBackupError.readbackFailed }
        lfs[item.oid] = String(item.size)
      }
    }
    let remoteData = try await command(["config", "--local", "--null", "--get-regexp", "^remote\\..*\\.url$"], absent: [1])
    var remotes: [String: String] = [:]
    for row in remoteData.split(separator: 0) {
      let text = String(decoding: row, as: UTF8.self)
      guard let split = text.firstIndex(of: "\n") else { throw CloudBackupError.invalidManifest }
      let key = String(text[..<split])
      guard key.hasPrefix("remote."), key.hasSuffix(".url") else { throw CloudBackupError.invalidManifest }
      let remote = try CloudArrivalRepository.sanitizeRemote(String(text[text.index(after: split)...]))
      remotes[String(key.dropFirst(7).dropLast(4))] = remote.url
    }
    guard try await command(["for-each-ref", "--format=%(objectname) %(refname) %(symref)"]) == refs,
      try await command(["ls-files", "--stage", "-z"]) == index,
      try await command(["reflog", "show", "--format=%H", "refs/stash"], absent: [1, 128]) == stashes,
      try await line(["rev-parse", "--verify", "HEAD"], absent: [128]) == rawHead else { throw CloudBackupError.changedDuringRead }
    let facts = Facts(format: format, head: rawHead.isEmpty ? nil : rawHead, branch: rawBranch.isEmpty ? nil : rawBranch,
      refs: refs, index: index, stashes: stashes, remotes: remotes, packHash: packHash, lfs: lfs, layers: layers)
    try output.writeNew("facts.json", bytes: CloudWire.canonical(facts))
    return facts
  }

  /// fix11 D15: the history packs this Mac put into the copies of one repository, oldest first, kept on this Mac
  /// (never in the project folder) so the next copy carries them unchanged. `roots` is what all of them together hold
  /// (with everything those reach); `baseRoots` what the first one alone holds.
  struct Layers: Codable, Equatable {
    struct Pack: Codable, Equatable {
      let file: String
      let hash: String
      /// Device, file number, size and modify time: a pack that is not exactly the one written is never trusted.
      let stamp: String
      let bytes: Int64
    }
    var packs: [Pack] = []
    var roots: [String] = []
    var baseRoots: [String] = []
  }
  /// More later packs than this are folded into one, made from the first pack's roots. Later packs larger than the
  /// first one together start over with one whole pack (one full send, only after the history has doubled).
  static let maximumLayers = 24

  static func layerStamp(_ url: URL) -> String? {
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return "\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec)"
  }
  /// The number of objects a pack says it holds (its header: "PACK", version, count).
  static func objectCount(_ url: URL) throws -> UInt32 {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let head = try handle.read(upToCount: 12) ?? Data()
    guard head.count == 12, head.prefix(4) == Data("PACK".utf8) else { throw CloudBackupError.readbackFailed }
    return head.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
  }

  /// The packs of this copy, oldest first: the kept ones, and one of what is new since them when there is anything.
  /// `present`: which of the given objects the repository still holds, in the same order.
  static func layered(_ capture: ArrivalGitCaptureNativeGit, source: URL, roots: Set<String>, history: URL,
                      present: ([String]) async throws -> [String]) async throws -> [Layers.Pack] {
    let index = history.appendingPathComponent("layers.json")
    var layers = (try? JSONDecoder().decode(Layers.self, from: Data(contentsOf: index))) ?? Layers()
    // A kept pack that changed or went away starts over with one whole pack.
    if !layers.packs.allSatisfy({ layerStamp(history.appendingPathComponent($0.file)) == $0.stamp }) { layers = Layers() }
    let known = Set(layers.roots)
    if !layers.packs.isEmpty, roots.isSubset(of: known) { return layers.packs }
    func write(_ positive: [String], _ negative: [String]) async throws -> Layers.Pack? {
      let name = UUID().uuidString.lowercased() + ".pack", file = history.appendingPathComponent(name)
      do { try await capture.pack(at: source, roots: positive, prerequisites: negative, output: file) }
      catch { try? FileManager.default.removeItem(at: file); throw error }
      if !negative.isEmpty, try objectCount(file) == 0 { try? FileManager.default.removeItem(at: file); return nil }
      guard let stamp = layerStamp(file) else { throw CloudBackupError.readbackFailed }
      var info = stat()
      guard lstat(file.path, &info) == 0 else { throw CloudBackupError.readbackFailed }
      return .init(file: name, hash: try hash(file), stamp: stamp, bytes: Int64(info.st_size))
    }
    func whole() async throws -> Layers {
      guard let base = try await write(roots.sorted(), []) else { throw CloudBackupError.readbackFailed }
      return Layers(packs: [base], roots: roots.sorted(), baseRoots: roots.sorted())
    }
    var next: Layers
    if layers.packs.isEmpty { next = try await whole() }
    else {
      do {
        next = layers
        if layers.packs.count > maximumLayers {
          // Fold the later packs into one; the first stays byte for byte. Roots Git has cleaned away since are not needed.
          let base = try await present(layers.baseRoots)
          let later = try await present(known.union(roots).subtracting(layers.baseRoots).sorted())
          let folded = try await write(later, base)
          next.packs = [layers.packs[0]] + (folded.map { [$0] } ?? [])
          next.roots = Set(layers.baseRoots).union(later).sorted()
        } else {
          // Only what the kept packs do not hold. An earlier root Git has cleaned away is not left out by name.
          let negative = try await present(layers.roots)
          if let added = try await write(roots.subtracting(known).sorted(), negative) { next.packs.append(added) }
          next.roots = known.union(roots).sorted()
        }
        if next.packs.dropFirst().reduce(Int64(0), { $0 + $1.bytes }) > next.packs[0].bytes { next = try await whole() }
      } catch is CancellationError { throw CancellationError() }
      // Git could not leave out what an earlier root holds (part of it was cleaned away): start over with one whole pack.
      catch { next = try await whole() }
    }
    try CloudWire.canonical(next).write(to: index, options: .atomic)
    // Only the packs listed stay (a crash may leave one that never got listed).
    let listed = Set(next.packs.map(\.file))
    for name in (try? FileManager.default.contentsOfDirectory(atPath: history.path)) ?? [] where name.hasSuffix(".pack") && !listed.contains(name) {
      try? FileManager.default.removeItem(at: history.appendingPathComponent(name))
    }
    return next.packs
  }
  /// A kept pack into a copy: a clone on the same disk (no room taken, nothing written), else a plain copy.
  static func place(_ kept: URL, at target: URL) throws {
    if clonefile(kept.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
    try FileManager.default.copyItem(at: kept, to: target)
  }

  public static func restore(package: URL, destination: URL, scratch: URL) async throws {
    let input = try CloudBackupDirectory(path: package.path)
    let fd = try input.file("facts.json")
    defer { close(fd) }
    let facts = try CloudWire.decode(Facts.self, from: CloudBackupDirectory.readChunk(fd, maximum: CloudWire.maximumPlainChunkBytes), maximumBytes: CloudWire.maximumPlainChunkBytes)
    guard ["sha1", "sha256"].contains(facts.format), facts.head.map({ oid($0, format: facts.format) }) ?? true,
      try hash(package.appendingPathComponent("history.pack")) == facts.packHash else { throw CloudBackupError.readbackFailed }
    let later = facts.layers ?? []
    guard later.count <= maximumLayers + 1, later.allSatisfy({ oid($0, format: "sha256") }) else { throw CloudBackupError.invalidManifest }
    for (index, expected) in later.enumerated() {
      guard try hash(package.appendingPathComponent("history-\(index + 1).pack")) == expected else { throw CloudBackupError.readbackFailed }
    }
    let root = try CloudBackupDirectory(path: destination.path)
    guard try root.infoIfPresent(".git") == nil else { throw CloudBackupError.alreadyExists }
    let git = ArrivalGitRestoreNativeGit(scratch: scratch)
    func command(_ arguments: [String], input: Data = Data()) async throws -> Data {
      let result = try await git.run(at: destination, gitDirectory: nil, arguments: arguments, input: input)
      guard result.status == 0 else { throw CloudBackupError.readbackFailed }
      return result.bytes
    }
    // init's template is an empty folder controlled by this job. Nothing imported can run.
    let template = scratch.appendingPathComponent("template-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: template, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: template) }
    _ = try await command(["init", "--template=" + template.path, "--object-format=" + facts.format])
    _ = try await command(["config", "--local", "core.hooksPath", "/dev/null"])
    try await git.importPack(at: destination, pack: package.appendingPathComponent("history.pack"))
    // fix11 D15: the later packs in their order; each one's links are in the packs before it.
    for index in later.indices { try await git.importPack(at: destination, pack: package.appendingPathComponent("history-\(index + 1).pack")) }
    var symbolic: [(String, String)] = []
    for row in String(decoding: facts.refs, as: UTF8.self).split(separator: "\n") {
      let fields = row.split(separator: " ", maxSplits: 2).map(String.init)
      guard fields.count >= 2, oid(fields[0], format: facts.format), validRef(fields[1]) else { throw CloudBackupError.invalidManifest }
      if fields.count == 3 { guard validRef(fields[2]) else { throw CloudBackupError.invalidManifest }; symbolic.append((fields[1], fields[2])) }
      else { _ = try await command(["update-ref", fields[1], fields[0]]) }
    }
    for (name, target) in symbolic { _ = try await command(["symbolic-ref", name, target]) }
    if let branch = facts.branch {
      guard validRef(branch) else { throw CloudBackupError.invalidManifest }
      _ = try await command(["symbolic-ref", "HEAD", branch])
    } else if let head = facts.head { _ = try await command(["update-ref", "--no-deref", "HEAD", head]) }
    _ = try CloudBackupGit.run(destination, ["update-index", "-z", "--index-info"], input: facts.index, control: scratch)
    // Rebuild the stash reflog oldest first; all its objects are in the full pack.
    let stashIds = String(decoding: facts.stashes, as: UTF8.self).split(separator: "\n").map(String.init)
    if !stashIds.isEmpty {
      _ = try await command(["update-ref", "-d", "refs/stash"])
      for id in stashIds.reversed() {
        guard oid(id, format: facts.format) else { throw CloudBackupError.invalidManifest }
        _ = try await command(["update-ref", "--create-reflog", "-m", "Recovered code backup", "refs/stash", id])
      }
    }
    let gitDirectory = try root.directory(".git")
    for (id, size) in facts.lfs {
      guard id.count == 64, oid(id, format: "sha256"), let size = Int64(size), size >= 0 else { throw CloudBackupError.invalidManifest }
      let source = try input.directory("lfs")
      let relative = "lfs/objects/" + id.prefix(2) + "/" + id.dropFirst(2).prefix(2) + "/" + id
      let (folder, name) = try gitDirectory.parent(of: relative, create: true)
      try copy(source, name: id, to: folder, as: name)
      guard try hash(destination.appendingPathComponent(".git/" + relative)) == id else { throw CloudBackupError.readbackFailed }
    }
    for (name, url) in facts.remotes {
      guard !name.isEmpty, !name.hasPrefix("-"), !name.contains("\n"), try CloudArrivalRepository.sanitizeRemote(url).url == url else { throw CloudBackupError.invalidManifest }
      _ = try await command(["config", "--local", "remote." + name + ".url", url])
      _ = try await command(["config", "--local", "remote." + name + ".fetch", "+refs/heads/*:refs/remotes/" + name + "/*"])
    }
    guard try await command(["ls-files", "--stage", "-z"]) == facts.index,
      try await command(["for-each-ref", "--format=%(objectname) %(refname) %(symref)"]) == facts.refs else { throw CloudBackupError.readbackFailed }
    _ = try await command(["fsck", "--strict", "--no-reflogs"])
  }

  static func copy(_ source: CloudBackupDirectory, name: String, to target: CloudBackupDirectory, as targetName: String) throws {
    let fd = try source.file(name)
    defer { close(fd) }
    var before = stat()
    guard fstat(fd, &before) == 0 else { throw CloudBackupError.unavailable }
    let mode: mode_t = before.st_mode & 0o111 == 0 ? 0o600 : 0o700
    // fix11 D15: on the same disk a copy is a clone (no room taken, nothing written), so a large project folder
    // costs no second copy of itself at each look; the same checks prove the source did not move meanwhile.
    // A locked file (Finder "Locked", chflags uchg) is never cloned: the clone keeps the lock, so it could be neither
    // set to its mode nor removed, and the whole project's copy stopped. It takes the plain copy below, as before.
    let locked = before.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) != 0
    if !locked, fclonefileat(fd, target.fd, targetName, 0) == 0 {
      var after = stat()
      guard fchmodat(target.fd, targetName, mode, 0) == 0, fstat(fd, &after) == 0,
        CloudBackupDirectory.fingerprint(before) == CloudBackupDirectory.fingerprint(after),
        try CloudBackupDirectory.fingerprint(source.info(name)) == CloudBackupDirectory.fingerprint(before) else {
        unlinkat(target.fd, targetName, 0)
        throw CloudBackupError.changedDuringRead
      }
      return
    } else if !locked, errno != EEXIST {
      // Another disk (or no clones there): nothing half made stays behind the plain copy below.
      unlinkat(target.fd, targetName, 0)
    }
    let output = openat(target.fd, targetName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard output >= 0 else { throw CloudBackupError.alreadyExists }
    defer { close(output) }
    while true {
      try Task.checkCancellation()
      let bytes = try CloudBackupDirectory.readChunk(fd, maximum: 262_144)
      if bytes.isEmpty { break }
      try CloudBackupDirectory.writeAll(output, bytes)
    }
    var after = stat()
    var times = [before.st_atimespec, before.st_mtimespec]
    guard fstat(fd, &after) == 0, CloudBackupDirectory.fingerprint(before) == CloudBackupDirectory.fingerprint(after),
      try CloudBackupDirectory.fingerprint(source.info(name)) == CloudBackupDirectory.fingerprint(before),
      futimens(output, &times) == 0, fsync(output) == 0 else { throw CloudBackupError.changedDuringRead }
  }
  public static func hash(_ url: URL) throws -> String {
    let parent = try CloudBackupDirectory(path: url.deletingLastPathComponent().path)
    let fd = try parent.file(url.lastPathComponent)
    defer { close(fd) }
    var digest = SHA256()
    while true {
      let bytes = try CloudBackupDirectory.readChunk(fd, maximum: 262_144)
      if bytes.isEmpty { break }
      digest.update(data: bytes)
    }
    return digest.finalize().map { String(format: "%02x", $0) }.joined()
  }
  private static func oid(_ value: String, format: String) -> Bool {
    value.count == (format == "sha256" ? 64 : 40) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private static func validRef(_ value: String) -> Bool {
    value.hasPrefix("refs/") && !value.contains("..") && !value.contains("@{") && !value.hasSuffix(".lock") &&
      !value.unicodeScalars.contains { $0.value <= 32 || $0.value == 127 || "~^:?*[\\".unicodeScalars.contains($0) }
  }
}
