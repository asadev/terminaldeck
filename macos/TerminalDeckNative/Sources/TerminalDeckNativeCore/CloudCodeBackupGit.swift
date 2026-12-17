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

  public static func capture(source: URL, package: URL, scratch: URL, allowedRoot: URL? = nil) async throws -> Facts {
    let parent = try CloudBackupDirectory(path: package.deletingLastPathComponent().path)
    let output = try parent.createDirectory(package.lastPathComponent)
    let sourceDirectory = try CloudBackupDirectory(path: source.path)
    guard try !parent.isWithin(sourceDirectory) else { throw CloudBackupError.unsafePath }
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
    var roots = Set<String>()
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
    try await capture.pack(at: source, roots: roots.sorted(), prerequisites: [], output: pack)
    let packHash = try hash(pack)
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
      refs: refs, index: index, stashes: stashes, remotes: remotes, packHash: packHash, lfs: lfs)
    try output.writeNew("facts.json", bytes: CloudWire.canonical(facts))
    return facts
  }

  public static func restore(package: URL, destination: URL, scratch: URL) async throws {
    let input = try CloudBackupDirectory(path: package.path)
    let fd = try input.file("facts.json")
    defer { close(fd) }
    let facts = try CloudWire.decode(Facts.self, from: CloudBackupDirectory.readChunk(fd, maximum: CloudWire.maximumPlainChunkBytes), maximumBytes: CloudWire.maximumPlainChunkBytes)
    guard ["sha1", "sha256"].contains(facts.format), facts.head.map({ oid($0, format: facts.format) }) ?? true,
      try hash(package.appendingPathComponent("history.pack")) == facts.packHash else { throw CloudBackupError.readbackFailed }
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
    let output = openat(target.fd, targetName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, before.st_mode & 0o111 == 0 ? 0o600 : 0o700)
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
