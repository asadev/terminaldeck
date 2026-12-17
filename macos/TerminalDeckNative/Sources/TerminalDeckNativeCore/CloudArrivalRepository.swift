import Foundation
import CryptoKit
import Darwin

/// The retained file/ledger owner supplies these operations. This type holds no marks, originals,
/// grants or leases of its own. A path selects a registered member; it never supplies its identity.
public struct ArrivalRepositoryCaptureAuthority: Sendable {
  @TaskLocal public static var current: ArrivalRepositoryCaptureAuthority?

  public struct Member: Equatable, Sendable {
    public let repositoryId: String
    public let worktreeId: String
    public let path: PortablePath
    public let relativePath: String
    /// Local selector checked against the retained path owner, never encoded or used as an id.
    public let localURL: URL
    public init(repositoryId: String, worktreeId: String, path: PortablePath, relativePath: String, localURL: URL) {
      self.repositoryId = repositoryId
      self.worktreeId = worktreeId
      self.path = path
      self.relativePath = relativePath
      self.localURL = localURL
    }
  }

  /// Projected from the durable original owner (G11), including imported identity and ancestry.
  /// Fingerprints and capture/package ids must never be substituted for versionId.
  public struct Original: Codable, Equatable, Sendable {
    public let recordId: String
    public let versionId: String
    public let parents: [String]
    public init(recordId: String, versionId: String, parents: [String]) {
      self.recordId = recordId
      self.versionId = versionId
      self.parents = parents
    }
    func validate() throws {
      try CloudArrivalWire.recordId(recordId)
      try CloudArrivalWire.uuid(versionId)
      for parent in parents { try CloudArrivalWire.uuid(parent) }
      guard !parents.contains(versionId), Set(parents).count == parents.count else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
    }
  }

  public enum Selection: Sendable {
    /// nil is a genuinely first local member, before its observed fingerprint is admitted by G11.
    case required(Original?)
    case excluded(ArrivalLocalDisposition)
    /// Only an actual runtime/build/cache owner may give this answer; Git ignore is not ownership.
    case madeHere
  }

  public struct Access: Sendable {
    @TaskLocal public static var current: ArrivalRepositoryCaptureAuthority.Access?
    public let member: Member
    public let expectedOriginal: Original?
    public let fingerprint: String?
    private let authority: ArrivalRepositoryCaptureAuthority

    fileprivate init(member: Member, expectedOriginal: Original?, fingerprint: String?,
      authority: ArrivalRepositoryCaptureAuthority) {
      self.member = member
      self.expectedOriginal = expectedOriginal
      self.fingerprint = fingerprint
      self.authority = authority
    }

    func checkSource(_ url: URL) throws {
      guard url.isFileURL,
        ArrivalNativeSystemPath.path(url.path) == ArrivalNativeSystemPath.path(member.localURL.path) else {
        throw ArrivalRepositoryFailure.unsafePath
      }
    }

    /// The owner must acquire its real reservation and check same-account/attachment, current
    /// mark/choice and expected original/grant INSIDE it, then invoke this synchronous read once.
    /// No reservation is held across an await. Task-local transport alone grants no authority.
    public func withRead<T>(_ operation: () throws -> T) throws -> T {
      try Task.checkCancellation()
      try authority.check()
      var calls = 0
      var result: Result<T, Error>?
      try authority.read(self) {
        calls += 1
        guard calls == 1 else { throw ArrivalRepositoryFailure.unavailable }
        try Task.checkCancellation()
        try authority.check()
        let value = try operation()
        try Task.checkCancellation()
        try authority.check()
        result = .success(value)
      }
      guard calls == 1, let result else { throw ArrivalRepositoryFailure.unavailable }
      try authority.check()
      return try result.get()
    }
  }

  public let check: @Sendable () throws -> Void
  public let selection: @Sendable (Member) throws -> Selection
  /// Calls G11 with the observed bytes fingerprint. Admission must persist/read back before return.
  public let original: @Sendable (Member, ArrivalRepositoryFileFact) throws -> Original
  private let read: @Sendable (Access, () throws -> Void) throws -> Void

  public init(check: @escaping @Sendable () throws -> Void,
    selection: @escaping @Sendable (Member) throws -> Selection,
    original: @escaping @Sendable (Member, ArrivalRepositoryFileFact) throws -> Original,
    withRead: @escaping @Sendable (Access, () throws -> Void) throws -> Void) {
    self.check = check
    self.selection = selection
    self.original = original
    self.read = withRead
  }

  public func access(member: Member, original: Original?, fingerprint: String? = nil) throws -> Access {
    try check()
    try member.path.validate()
    try CloudArrivalWire.stableId(member.repositoryId)
    try CloudArrivalWire.stableId(member.worktreeId)
    let components = member.relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard member.path.anchor == .project, member.localURL.isFileURL, !member.relativePath.isEmpty,
      components.allSatisfy(PortablePath.validSegment), member.path.segments.suffix(components.count).elementsEqual(components) else {
      throw ArrivalRepositoryFailure.unsafePath
    }
    try original?.validate()
    if let fingerprint {
      guard fingerprint.utf8.count == 64,
        fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
    }
    return .init(member: member, expectedOriginal: original, fingerprint: fingerprint, authority: self)
  }
}

public enum CloudArrivalRepository {
  public static func discover(roots: [URL], ports: ArrivalRepositoryPorts) async throws -> [ArrivalRepositoryDiscovery] {
    var groups: [String: [URL]] = [:]
    for root in roots {
      guard root.isFileURL else { throw ArrivalRepositoryFailure.unsafePath }
      for candidate in try await ports.files.repositoryCandidates(in: root) {
        let common = try await line(candidate, ["rev-parse", "--path-format=absolute", "--git-common-dir"], ports)
        guard common.hasPrefix("/") else { throw ArrivalRepositoryFailure.invalidMetadata }
        let trees = try await worktreeURLs(candidate, ports)
        groups[common] = trees.isEmpty ? [candidate] : trees
      }
    }
    return groups.keys.sorted().map { common in
      .init(commonGitDirectory: URL(fileURLWithPath: common), worktrees: groups[common] ?? [])
    }
  }

  /// Two complete reads must agree, including file content hashes and raw index extensions.
  /// An unreadable source fails explicitly; only a source observed changing is retried.
  public static func captureFacts(_ discovery: ArrivalRepositoryDiscovery, projectId: String, rootId: String,
                                  snapshotId: String, parents: [String] = [], maximumAttempts: Int = 3,
                                  ports: ArrivalRepositoryPorts,
                                  authority: ArrivalRepositoryCaptureAuthority? = nil) async throws -> CloudArrivalRepositoryFacts {
    guard let authority = authority ?? ArrivalRepositoryCaptureAuthority.current else { throw ArrivalRepositoryFailure.unavailable }
    try authority.check()
    guard maximumAttempts > 0, let root = discovery.worktrees.first else { throw ArrivalRepositoryFailure.invalidMetadata }
    let portableRoot = try await ports.exportPath(root)
    guard portableRoot.anchor == .project, portableRoot.projectId == projectId,
      portableRoot.rootId == rootId else { throw ArrivalRepositoryFailure.unsafePath }
    let repoId = try await ports.identity(discovery.commonGitDirectory)
    try CloudArrivalWire.stableId(repoId)
    var previous: Scan?
    var stable: Scan?
    for _ in 0...maximumAttempts {
      try Task.checkCancellation()
      do {
        let next = try await ArrivalRepositoryScanTask.withOwnedScope(authority: authority) {
          try await scan(discovery, repositoryId: repoId, ports, authority: authority)
        }
        try authority.check()
        if previous == next { stable = next; break }
        previous = next
      } catch ArrivalRepositoryFailure.changingSource {
        previous = nil
      }
    }
    guard let next = stable else { throw ArrivalRepositoryFailure.changingSource }
    guard try await ports.identity(discovery.commonGitDirectory) == repoId else { throw ArrivalRepositoryFailure.changingSource }
    try authority.check()
    var remotes: [CloudArrivalRepositoryFacts.Remote] = []
    for remote in next.remotes {
      let sanitized = try sanitizeRemote(remote.url)
      let credential = try await sanitized.secret.mapAsync { try await ports.credentialRef($0) }
      remotes.append(.init(name: remote.name, url: sanitized.url, credentialRef: credential,
                           reachableAtCapture: try await ports.remoteReachable(remote.name, sanitized.url)))
    }
    guard try await ports.exportPath(root) == portableRoot else { throw ArrivalRepositoryFailure.changingSource }
    try authority.check()
    return .init(repoId: repoId, projectId: projectId, rootId: rootId, path: portableRoot,
                 objectFormat: next.format, remotes: remotes, refs: next.refs, head: next.head, stashes: next.stashes,
                 worktrees: next.trees, submodules: next.submodules, lfs: next.lfs, historyObjects: [],
                 requiredObjectIds: next.objectIds.sorted(), snapshotId: snapshotId, parents: parents, sourceStable: true)
  }

  public struct SanitizedRemote: Sendable, Equatable {
    public let url: String
    public let secret: String?
  }

  /// Preserve transport/path spelling. SSH's login name is routing, not a password.
  public static func sanitizeRemote(_ raw: String) throws -> SanitizedRemote {
    guard !raw.isEmpty, !raw.contains("\0"), !raw.contains("\n"), !raw.contains("\r") else { throw ArrivalRepositoryFailure.invalidMetadata }
    if !raw.contains("://") {
      // SCP and local paths have no URL user-info/query component; '?' may be a literal path character.
      return .init(url: raw, secret: nil)
    }
    guard var url = URLComponents(string: raw), let scheme = url.scheme?.lowercased() else { throw ArrivalRepositoryFailure.invalidMetadata }
    var removed: [String] = []
    if scheme != "ssh", let user = url.percentEncodedUser { removed.append("user=" + user); url.user = nil }
    if let password = url.percentEncodedPassword { removed.append("password=" + password); url.password = nil }
    if let query = url.queryItems {
      let publicNames: Set<String> = ["path", "ref", "branch", "service"]
      let secrets = query.filter { !publicNames.contains($0.name.lowercased()) }
      removed += secrets.map { $0.name + "=" + ($0.value ?? "") }
      let kept = query.filter { publicNames.contains($0.name.lowercased()) }
      url.queryItems = kept.isEmpty ? nil : kept
    }
    if let fragment = url.percentEncodedFragment { removed.append("fragment=" + fragment); url.fragment = nil }
    guard let clean = url.string else { throw ArrivalRepositoryFailure.invalidMetadata }
    return .init(url: clean, secret: removed.isEmpty ? nil : raw)
  }

  private struct RawRemote: Equatable { let name: String; let url: String }
  private struct Scan: Equatable {
    let format: String
    let refs: [CloudArrivalRepositoryFacts.Reference]
    let head: CloudArrivalRepositoryFacts.Head
    let stashes: [CloudArrivalRepositoryFacts.Stash]
    let trees: [CloudArrivalRepositoryFacts.Worktree]
    let remotes: [RawRemote]
    let submodules: [CloudArrivalRepositoryFacts.Submodule]
    let lfs: [CloudArrivalRepositoryFacts.LFS]
    let objectIds: Set<String>
    let metadata: [Data]
    let originals: [ArrivalRepositoryCaptureAuthority.Original]
  }

  private static func scan(_ discovery: ArrivalRepositoryDiscovery, repositoryId: String,
    _ ports: ArrivalRepositoryPorts, authority: ArrivalRepositoryCaptureAuthority) async throws -> Scan {
    try authority.check()
    guard let root = discovery.worktrees.first else { throw ArrivalRepositoryFailure.invalidMetadata }
    let common = try await line(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"], ports)
    guard common == discovery.commonGitDirectory.path else { throw ArrivalRepositoryFailure.changingSource }
    let currentTrees = try await worktreeURLs(root, ports)
    // Membership changes are part of the retry fingerprint, not silently ignored.
    let roots = currentTrees.isEmpty ? [root] : currentTrees
    let format = try await line(root, ["rev-parse", "--show-object-format"], ports)
    guard ["sha1", "sha256"].contains(format) else { throw ArrivalRepositoryFailure.invalidMetadata }
    let refData = try await command(root, ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"], ports)
    let refs = try references(refData, format)
    let stashData = try await command(root, ["reflog", "show", "--format=%H%x00%gs%x00%gD", "--date=raw", "-z", "refs/stash"], ports, absent: [1, 128])
    let stashFields = try nul(stashData)
    guard stashFields.count % 3 == 0 else { throw ArrivalRepositoryFailure.invalidMetadata }
    var stashes: [CloudArrivalRepositoryFacts.Stash] = []
    var objectIds = Set(refs.map(\.oid))
    var metadata = [refData, stashData]
    for i in stride(from: 0, to: stashFields.count, by: 3) {
      let id = stashFields[i]
      let parentData = try await command(root, ["rev-list", "--parents", "-n", "1", id], ports)
      metadata.append(parentData)
      let fields = try text(parentData).split(whereSeparator: \.isWhitespace).map(String.init)
      guard fields.count >= 3, fields.count <= 4, fields.allSatisfy({ oid($0, format) }), let at = stashTime(stashFields[i + 2]) else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
      stashes.append(.init(ordinal: i / 3, oid: id, message: stashFields[i + 1], baseOid: fields[1], indexOid: fields[2],
                           untrackedOid: fields.count == 4 ? fields[3] : nil, at: at))
      objectIds.formUnion(fields)
    }
    let remoteData = try await command(root, ["config", "--local", "--null", "--get-regexp", "^remote\\..*\\.url$"], ports, absent: [1])
    metadata.append(remoteData)
    let remotes = try nul(remoteData).map { row -> RawRemote in
      guard let newline = row.firstIndex(of: "\n") else { throw ArrivalRepositoryFailure.invalidMetadata }
      let key = String(row[..<newline])
      guard key.hasPrefix("remote."), key.hasSuffix(".url") else { throw ArrivalRepositoryFailure.invalidMetadata }
      return .init(name: String(key.dropFirst(7).dropLast(4)), url: String(row[row.index(after: newline)...]))
    }
    var originals: [ArrivalRepositoryCaptureAuthority.Original] = []
    var trees: [CloudArrivalRepositoryFacts.Worktree] = []
    var submodules: [CloudArrivalRepositoryFacts.Submodule] = []
    var lfs = try await ports.files.lfsObjects(in: discovery.commonGitDirectory)
    for tree in roots {
      let head = try await readHead(tree, format, ports)
      if let id = head.oid { objectIds.insert(id) }
      let bare = try await line(tree, ["rev-parse", "--is-bare-repository"], ports) == "true"
      if bare { continue }
      let worktreeRefs = try await command(tree, ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"], ports)
      let localRefs = try references(worktreeRefs, format).filter { $0.name.hasPrefix("refs/worktree/") || $0.name.hasPrefix("refs/bisect/") || $0.name.hasPrefix("refs/rewritten/") }
      metadata.append(worktreeRefs)
      objectIds.formUnion(localRefs.map(\.oid))
      let worktreeId = try await ports.identity(tree)
      let index = try await command(tree, ["ls-files", "--stage", "--debug", "-z"], ports)
      let entries = try indexEntries(index, format)
      objectIds.formUnion(entries.filter { $0.mode != "160000" }.map(\.oid).filter { !$0.allSatisfy({ $0 == "0" }) })
      let indexPath = try await line(tree, ["rev-parse", "--path-format=absolute", "--git-path", "index"], ports)
      let indexFact = try await ports.files.fact(at: URL(fileURLWithPath: indexPath))
      let fileList = try await command(tree, ["ls-files", "--cached", "--others", "--exclude-standard", "-z"], ports)
      // Ignore rules describe Git, not ownership. Project logs and other ignored work belong
      // to Code too; an actual made-here owner decides the disposable subset before any read.
      let ignoredList = try await command(tree, ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], ports)
      let nested = try await ports.files.repositoryCandidates(in: tree).filter { $0 != tree }.sorted { $0.path < $1.path }
      var nestedPrefixes: [String] = []
      var nestedIdentities: [String] = []
      for url in nested {
        let prefix = tree.path + "/"
        guard url.path.hasPrefix(prefix) else { throw ArrivalRepositoryFailure.unsafePath }
        // A newly discovered child is not a delegation receipt. It must already be admitted by
        // the real inventory/identity owner; otherwise preserve the known head as unavailable.
        let identity = try await ports.identity(url)
        try CloudArrivalWire.stableId(identity)
        let relative = String(url.path.dropFirst(prefix.count))
        nestedPrefixes.append(relative)
        nestedIdentities.append(identity + "\0" + relative)
      }
      let staged = try await command(tree, ["diff", "--cached", "--no-renames", "--name-only", "--no-ext-diff", "--no-textconv", "-z"], ports)
      metadata += [index, fileList, ignoredList, staged, Data(nestedIdentities.joined(separator: "\0").utf8)]
      let stagedSet = Set(try nul(staged))
      let tracked = Set(entries.map(\.path))
      let entriesByPath = Dictionary(grouping: entries, by: \.path)
      let subPaths = Set(entries.filter { $0.mode == "160000" }.map(\.path))
      var files: [CloudArrivalRepositoryFacts.WorkingFile] = []
      var deleted: [PortablePath] = []
      let ordinary = Set(try nul(fileList))
      let ignored = Set(try nul(ignoredList)).subtracting(ordinary)
      for path in ordinary.union(ignored).union(stagedSet).sorted() {
        try Task.checkCancellation()
        try authority.check()
        // A nested repository has its own discovery, reservation and original ledger members.
        if nestedPrefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { continue }
        let fileURL = try child(tree, path)
        let portable = try await ports.exportPath(fileURL)
        if subPaths.contains(path) { continue }
        guard !path.split(separator: "/").contains(".git") else { throw ArrivalRepositoryFailure.unsafePath }
        let member = ArrivalRepositoryCaptureAuthority.Member(repositoryId: repositoryId,
          worktreeId: worktreeId, path: portable, relativePath: path, localURL: fileURL)
        let expected: ArrivalRepositoryCaptureAuthority.Original?
        switch try authority.selection(member) {
        case .required(let original): expected = original
        case .excluded(let disposition):
          guard disposition != .required else { throw ArrivalRepositoryFailure.invalidMetadata }
          continue
        case .madeHere: continue
        }
        let access = try authority.access(member: member, original: expected)
        let indexed = entriesByPath[path] ?? []
        let observed = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(access) {
          try await ports.files.fact(at: fileURL)
        }
        guard let fact = observed else {
          if !tracked.contains(path), !stagedSet.contains(path) { throw ArrivalRepositoryFailure.changingSource }
          let sparse = indexed.allSatisfy { $0.flags & 0x40000000 != 0 }
          if !tracked.contains(path) || !sparse { deleted.append(portable) }
          continue
        }
        let blobOid = format == "sha256" ? fact.blobSHA256 : fact.blobSHA1
        guard oid(blobOid, format) else { throw ArrivalRepositoryFailure.invalidMetadata }
        let mode = fact.symlinkTarget != nil ? "120000" : (fact.mode & 0o111 != 0 ? "100755" : "100644")
        let rawDifference = tracked.contains(path) && (indexed.count != 1 || indexed.first?.stage != 0 || indexed.first?.oid != blobOid || indexed.first?.mode != mode)
        let original = try authority.original(member, fact)
        try original.validate()
        let admitted = try authority.access(member: member, original: original, fingerprint: fact.sha256)
        try admitted.withRead {}
        originals.append(original)
        let recordId = original.recordId
        files.append(.init(recordId: recordId, path: portable, sha256: fact.sha256, bytes: fact.bytes, mode: fact.mode,
                           modifiedNanoseconds: fact.modifiedNanoseconds, symlinkTarget: fact.symlinkTarget,
                           tracked: tracked.contains(path), staged: stagedSet.contains(path), unstaged: rawDifference))
      }
      for entry in entries where entry.mode == "160000" {
        let path = try child(tree, entry.path)
        let childCommon = try await line(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"], ports)
        guard childCommon.hasPrefix("/") else { throw ArrivalRepositoryFailure.invalidMetadata }
        submodules.append(.init(path: try await ports.exportPath(path),
          repoId: try await ports.identity(URL(fileURLWithPath: childCommon)), oid: entry.oid))
      }
      // Inspect index blobs directly: a smudged working file is not an LFS pointer.
      for id in Set(entries.filter { $0.mode == "100644" || $0.mode == "100755" }.map(\.oid)).sorted() where !id.allSatisfy({ $0 == "0" }) {
        let size = try await line(tree, ["cat-file", "-s", id], ports)
        guard let bytes = Int64(size), bytes >= 0 else { throw ArrivalRepositoryFailure.invalidMetadata }
        if bytes <= 1024 {
          let blob = try await command(tree, ["cat-file", "blob", id], ports)
          if let pointer = try lfsPointer(blob) { lfs.append(pointer) }
        }
      }
      trees.append(.init(worktreeId: worktreeId, path: try await ports.exportPath(tree), head: head, branch: head.ref,
                         localRefs: localRefs, indexEntries: entries, workingFiles: files.map(\.recordId), deletedPaths: deleted, files: files,
                         indexSha256: indexFact?.sha256))
    }
    for group in Dictionary(grouping: lfs, by: \.oid).values {
      guard Set(group.map(\.size)).count == 1 else { throw ArrivalRepositoryFailure.invalidMetadata }
    }
    let head = try await readHead(root, format, ports)
    if let id = head.oid { objectIds.insert(id) }
    try authority.check()
    return .init(format: format, refs: refs, head: head, stashes: stashes, trees: trees, remotes: remotes,
                 submodules: submodules, lfs: Array(Set(lfs.map(\.oid))).sorted().compactMap { id in lfs.first { $0.oid == id } },
                 objectIds: objectIds, metadata: metadata + [Data(roots.map(\.path).joined(separator: "\0").utf8)], originals: originals)
  }

  private static func readHead(_ root: URL, _ format: String, _ ports: ArrivalRepositoryPorts) async throws -> CloudArrivalRepositoryFacts.Head {
    let ref = try await command(root, ["symbolic-ref", "-q", "HEAD"], ports, absent: [1])
    let object = try await command(root, ["rev-parse", "--verify", "--quiet", "HEAD"], ports, absent: [1])
    let name = try text(ref).trimmingCharacters(in: .newlines)
    let id = try text(object).trimmingCharacters(in: .newlines)
    guard id.isEmpty || oid(id, format) else { throw ArrivalRepositoryFailure.invalidMetadata }
    return .init(ref: name.isEmpty ? nil : name, oid: id.isEmpty ? nil : id)
  }

  private static func worktreeURLs(_ root: URL, _ ports: ArrivalRepositoryPorts) async throws -> [URL] {
    let data = try await command(root, ["worktree", "list", "--porcelain", "-z"], ports)
    return try nul(data).filter { $0.hasPrefix("worktree ") }.map {
      let path = String($0.dropFirst(9))
      guard path.hasPrefix("/") else { throw ArrivalRepositoryFailure.invalidMetadata }
      return URL(fileURLWithPath: path)
    }
  }

  private static func references(_ data: Data, _ format: String) throws -> [CloudArrivalRepositoryFacts.Reference] {
    try text(data).split(separator: "\n").map { row in
      let fields = row.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
      guard fields.count == 3, oid(fields[1], format) else { throw ArrivalRepositoryFailure.invalidMetadata }
      return .init(name: fields[0], oid: fields[1], symbolicTarget: fields[2].isEmpty ? nil : fields[2])
    }
  }

  private static func indexEntries(_ data: Data, _ format: String) throws -> [CloudArrivalRepositoryFacts.IndexEntry] {
    var remaining = data[...]
    var result: [CloudArrivalRepositoryFacts.IndexEntry] = []
    while !remaining.isEmpty {
      guard let zero = remaining.firstIndex(of: 0) else { throw ArrivalRepositoryFailure.invalidMetadata }
      let header = try text(Data(remaining[..<zero]))
      guard let tab = header.firstIndex(of: "\t") else { throw ArrivalRepositoryFailure.invalidMetadata }
      let fields = header[..<tab].split(separator: " ").map(String.init)
      let path = String(header[header.index(after: tab)...])
      remaining = remaining[remaining.index(after: zero)...]
      // --debug emits exactly five newline-terminated stat rows after each NUL-terminated path.
      var debug = Data()
      for _ in 0..<5 {
        guard let newline = remaining.firstIndex(of: 10) else { throw ArrivalRepositoryFailure.invalidMetadata }
        debug.append(contentsOf: remaining[...newline]); remaining = remaining[remaining.index(after: newline)...]
      }
      let details = try text(debug)
      guard fields.count == 3, let stage = Int(fields[2]), (0...3).contains(stage), oid(fields[1], format),
            let range = details.range(of: "flags: "), let flags = UInt32(details[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines), radix: 16),
            ["100644", "100755", "120000", "160000"].contains(fields[0]) else { throw ArrivalRepositoryFailure.invalidMetadata }
      _ = try child(URL(fileURLWithPath: "/"), path)
      result.append(.init(path: path, mode: fields[0], oid: fields[1], stage: stage, flags: flags))
    }
    return result
  }

  private static func stashTime(_ selector: String) -> Int64? {
    guard let start = selector.range(of: "@{"), selector.hasSuffix("}") else { return nil }
    guard let seconds = Int64(selector[start.upperBound...].dropLast().split(separator: " ").first ?? "") else { return nil }
    let (milliseconds, overflow) = seconds.multipliedReportingOverflow(by: 1000)
    return overflow ? nil : milliseconds
  }

  private static func lfsPointer(_ data: Data) throws -> CloudArrivalRepositoryFacts.LFS? {
    guard let text = String(data: data, encoding: .utf8), text.hasPrefix("version https://git-lfs.github.com/spec/v1\n") else { return nil }
    let rows = text.split(separator: "\n").map(String.init)
    guard let hashRow = rows.first(where: { $0.hasPrefix("oid sha256:") }), let sizeRow = rows.first(where: { $0.hasPrefix("size ") }) else {
      throw ArrivalRepositoryFailure.invalidMetadata
    }
    let hash = String(hashRow.dropFirst(11))
    guard oid(hash, "sha256"), let size = Int64(sizeRow.dropFirst(5)), size >= 0 else { throw ArrivalRepositoryFailure.invalidMetadata }
    return .init(oid: hash, size: size, recordId: "git-lfs-" + hash)
  }

  private static func child(_ root: URL, _ path: String) throws -> URL {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }), !path.hasPrefix("/") else {
      throw ArrivalRepositoryFailure.unsafePath
    }
    return root.appendingPathComponent(path)
  }
  private static func oid(_ value: String, _ format: String) -> Bool {
    value.utf8.count == (format == "sha256" ? 64 : 40) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private static func text(_ bytes: Data) throws -> String {
    guard let value = String(data: bytes, encoding: .utf8) else { throw ArrivalRepositoryFailure.invalidMetadata }; return value
  }
  private static func nul(_ bytes: Data) throws -> [String] { try bytes.split(separator: 0).map { try text(Data($0)) } }
  private static func line(_ root: URL, _ args: [String], _ ports: ArrivalRepositoryPorts) async throws -> String {
    try await text(command(root, args, ports)).trimmingCharacters(in: .newlines)
  }
  private static func command(_ root: URL, _ args: [String], _ ports: ArrivalRepositoryPorts, absent: Set<Int32> = []) async throws -> Data {
    try Task.checkCancellation()
    try ArrivalRepositoryCaptureAuthority.current?.check()
    let result = try await ports.git.run(at: root, arguments: args)
    try Task.checkCancellation()
    try ArrivalRepositoryCaptureAuthority.current?.check()
    if result.status == 0 { return result.bytes }
    if absent.contains(result.status) {
      // An absent stash must be proven by the ref listing; a corrupt existing reflog is an error.
      if args.first == "reflog" {
        let check = try await ports.git.run(at: root, arguments: ["show-ref", "--verify", "--quiet", "refs/stash"])
        guard check.status == 1 else { throw ArrivalRepositoryFailure.unavailable }
      }
      return Data()
    }
    throw ArrivalRepositoryFailure.unavailable
  }
}

private extension Optional where Wrapped == String {
  func mapAsync(_ transform: (String) async throws -> String) async rethrows -> String? {
    if let value = self { return try await transform(value) }; return nil
  }
}

/// Opt-in native reader. No process or filesystem work happens until a port method is called.
private final class ArrivalRepositoryRunning: @unchecked Sendable {
  let process = Process()
  private let lock = NSLock()
  private var cancelled = false
  func start() throws {
    try lock.withLock {
      guard !cancelled else { throw CancellationError() }
      try process.run()
    }
  }
  func cancel() {
    lock.withLock {
      cancelled = true
      if process.isRunning { process.terminate() }
    }
  }
  func check() throws {
    try lock.withLock { if cancelled { throw CancellationError() } }
  }
}

/// Cancels the detached worker and awaits its settlement before returning to the account's stop.
/// The worker must check cancellation between bounded reads; no unrelated process is addressed.
public enum ArrivalRepositoryScanTask {
  @TaskLocal public static var current: Scope?

  public final class Scope: @unchecked Sendable {
    private struct Work: Sendable {
      let cancel: @Sendable () -> Void
      let drain: @Sendable () async -> Void
    }
    private let lock = NSLock()
    private var retired = false
    private var work: [UUID: Work] = [:]
    private var drain: Task<Void, Never>?
    public init() {}
    fileprivate func start<T: Sendable>(id: UUID, cancel: @escaping @Sendable () -> Void,
      operation: @escaping @Sendable () async throws -> T) throws -> Task<T, Error> {
      try lock.withLock {
        guard !retired else { throw CancellationError() }
        let task = Task.detached(priority: .utility, operation: operation)
        work[id] = Work(cancel: { cancel(); task.cancel() }, drain: { _ = await task.result })
        return task
      }
    }
    fileprivate func finish(_ id: UUID) { _ = lock.withLock { work.removeValue(forKey: id) } }
    public func cancelAndDrain() async {
      let draining = lock.withLock {
        if let drain { return drain }
        retired = true
        let pending = Array(work.values)
        let task = Task {
          for item in pending { item.cancel() }
          for item in pending { await item.drain() }
        }
        drain = task
        return task
      }
      await draining.value
    }
  }

  public static func withOwnedScope<T: Sendable>(authority: ArrivalRepositoryCaptureAuthority? = ArrivalRepositoryCaptureAuthority.current,
    _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let scope = Scope()
    let value: T
    do {
      value = try await $current.withValue(scope) {
        try await ArrivalRepositoryCaptureAuthority.$current.withValue(authority, operation: operation)
      }
    } catch {
      await scope.cancelAndDrain()
      throw error
    }
    await scope.cancelAndDrain()
    try Task.checkCancellation()
    return value
  }

  public static func run<T: Sendable>(cancel: @escaping @Sendable () -> Void = {},
    _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try Task.checkCancellation()
    let scope = current
    let authority = ArrivalRepositoryCaptureAuthority.current
    let access = ArrivalRepositoryCaptureAuthority.Access.current
    let id = UUID()
    let body: @Sendable () async throws -> T = {
      try await $current.withValue(scope) {
        try await ArrivalRepositoryCaptureAuthority.$current.withValue(authority) {
          try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(access) {
            try Task.checkCancellation()
            try authority?.check()
            let value = try await operation()
            try Task.checkCancellation()
            try authority?.check()
            return value
          }
        }
      }
    }
    let task: Task<T, Error>
    if let scope { task = try scope.start(id: id, cancel: cancel, operation: body) }
    else { task = Task.detached(priority: .utility, operation: body) }
    defer { scope?.finish(id) }
    return try await withTaskCancellationHandler {
      let value = try await task.value
      try Task.checkCancellation()
      return value
    } onCancel: { cancel(); task.cancel() }
  }
}

public struct ArrivalRepositoryNativeGit: ArrivalRepositoryGitPort {
  private let scratch: URL
  public init(scratch: URL) { self.scratch = scratch }
  public func run(at root: URL, arguments: [String]) async throws -> ArrivalRepositoryCommandResult {
    guard Self.readCommand(arguments), root.isFileURL, scratch.isFileURL,
          scratch.path != root.path, !scratch.path.hasPrefix(root.path + "/") else { throw ArrivalRepositoryFailure.unsafePath }
    let running = ArrivalRepositoryRunning()
    return try await ArrivalRepositoryScanTask.run(cancel: { running.cancel() }) { [scratch] in
      try Task.checkCancellation()
      let output = scratch.appendingPathComponent("git-read-" + UUID().uuidString)
      let fd = open(output.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
      defer { close(fd); unlink(output.path) }
      let process = running.process
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.currentDirectoryURL = root
      process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0",
                           "-c", "maintenance.auto=false", "-c", "protocol.allow=never"] + arguments
      process.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
                             "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1",
                             "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": ""]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      process.standardError = FileHandle.nullDevice
      try running.start()
      let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
      timer.schedule(deadline: .now() + 30)
      timer.setEventHandler { running.cancel() }
      timer.resume()
      defer { timer.cancel() }
      process.waitUntilExit()
      try running.check()
      try Task.checkCancellation()
      guard lseek(fd, 0, SEEK_SET) == 0 else { throw ArrivalRepositoryFailure.unavailable }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      return .init(status: process.terminationStatus, bytes: try handle.readToEnd() ?? Data())
    }
  }

  private static func readCommand(_ args: [String]) -> Bool {
    let fixed = [
      ["rev-parse", "--path-format=absolute", "--git-common-dir"], ["worktree", "list", "--porcelain", "-z"],
      ["rev-parse", "--show-object-format"], ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"],
      ["reflog", "show", "--format=%H%x00%gs%x00%gD", "--date=raw", "-z", "refs/stash"],
      ["config", "--local", "--null", "--get-regexp", "^remote\\..*\\.url$"], ["rev-parse", "--is-bare-repository"],
      ["ls-files", "--stage", "--debug", "-z"], ["rev-parse", "--path-format=absolute", "--git-path", "index"],
      ["ls-files", "--cached", "--others", "--exclude-standard", "-z"],
      ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"],
      ["diff", "--cached", "--no-renames", "--name-only", "--no-ext-diff", "--no-textconv", "-z"],
      ["symbolic-ref", "-q", "HEAD"],
      ["rev-parse", "--verify", "--quiet", "HEAD"], ["show-ref", "--verify", "--quiet", "refs/stash"]
    ]
    if fixed.contains(args) { return true }
    let id = args.last ?? ""
    guard [40, 64].contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
    return args == ["cat-file", "-s", id] || args == ["cat-file", "blob", id] || args == ["rev-list", "--parents", "-n", "1", id]
  }
}

public struct ArrivalRepositoryNativeFiles: ArrivalRepositoryFilePort {
  public init() {}
  private static func authorized<T>(_ access: ArrivalRepositoryCaptureAuthority.Access?,
    _ operation: () throws -> T) throws -> T {
    if let access { return try access.withRead(operation) }
    try Task.checkCancellation()
    try ArrivalRepositoryCaptureAuthority.current?.check()
    return try operation()
  }
  public func repositoryCandidates(in root: URL) async throws -> [URL] {
    try await ArrivalRepositoryScanTask.run {
      guard root.isFileURL else { throw ArrivalRepositoryFailure.unsafePath }
      var pending: [(CloudBackupDirectory, URL)] = [(try ArrivalNativeSystemPath.directory(root.path), root)]
      var result: [URL] = []
      while let (directory, location) = pending.popLast() {
        try Task.checkCancellation()
        let names = try directory.names()
        if names.contains(".git") {
          let marker = try directory.info(".git")
          guard marker.st_mode & S_IFMT == S_IFDIR || marker.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
          result.append(location)
        } else if names.contains("HEAD"), names.contains("objects"), names.contains("refs") {
          result.append(location)
          continue
        }
        for name in names where name != ".git" {
          try Task.checkCancellation()
          let info = try directory.info(name)
          if info.st_mode & S_IFMT == S_IFDIR {
            pending.append((try directory.directory(name), location.appendingPathComponent(name)))
          }
        }
      }
      return result.sorted { $0.path < $1.path }
    }
  }
  public func lfsObjects(in commonGitDirectory: URL) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    try await ArrivalRepositoryScanTask.run {
      let common = try ArrivalNativeSystemPath.directory(commonGitDirectory.path)
      guard try common.infoIfPresent("lfs") != nil else { return [] }
      let lfs = try common.directory("lfs")
      guard try lfs.infoIfPresent("objects") != nil else { return [] }
      let directory = try lfs.directory("objects")
      var pending: [(CloudBackupDirectory, URL)] = [(directory, commonGitDirectory.appendingPathComponent("lfs/objects"))]
      var objects: [CloudArrivalRepositoryFacts.LFS] = []
      while let (next, location) = pending.popLast() {
        try Task.checkCancellation()
        for name in try next.names() {
          try Task.checkCancellation()
          let info = try next.info(name)
          let child = location.appendingPathComponent(name)
          guard info.st_mode & S_IFMT != S_IFLNK else { throw ArrivalRepositoryFailure.unsafePath }
          if info.st_mode & S_IFMT == S_IFDIR { pending.append((try next.directory(name), child)); continue }
          guard name.utf8.count == 64, name.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
          guard let file = try await fact(at: child), file.sha256 == name else { throw ArrivalRepositoryFailure.invalidMetadata }
          objects.append(.init(oid: name, size: file.bytes, recordId: "git-lfs-" + name))
        }
      }
      return objects.sorted { $0.oid < $1.oid }
    }
  }

  public func fact(at path: URL) async throws -> ArrivalRepositoryFileFact? {
    let access = ArrivalRepositoryCaptureAuthority.Access.current
    try access?.checkSource(path)
    return try await ArrivalRepositoryScanTask.run {
      try Task.checkCancellation()
      guard path.isFileURL else { throw ArrivalRepositoryFailure.unsafePath }
      // O_NOFOLLOW on every parent prevents a working-tree symlink from reading outside the declared tree.
      var directory = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      guard directory >= 0 else { throw ArrivalRepositoryFailure.unavailable }
      defer { close(directory) }
      let components = ArrivalNativeSystemPath.path(path.path).split(separator: "/").map(String.init)
      guard let name = components.last else { throw ArrivalRepositoryFailure.unsafePath }
      for component in components.dropLast() {
        let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if next < 0 {
          if errno == ENOENT { return nil }
          throw ArrivalRepositoryFailure.unsafePath
        }
        close(directory); directory = next
      }
      var before = stat()
      if fstatat(directory, name, &before, AT_SYMLINK_NOFOLLOW) != 0 {
        if errno == ENOENT { return nil }; throw ArrivalRepositoryFailure.unavailable
      }
      let modified = Int64(before.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(before.st_mtimespec.tv_nsec)
      if before.st_mode & S_IFMT == S_IFLNK {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = try Self.authorized(access) {
          var current = stat()
          guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
            CloudBackupDirectory.fingerprint(current) == CloudBackupDirectory.fingerprint(before) else {
            throw ArrivalRepositoryFailure.changingSource
          }
          let count = readlinkat(directory, name, &buffer, buffer.count)
          guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
            CloudBackupDirectory.fingerprint(current) == CloudBackupDirectory.fingerprint(before) else {
            throw ArrivalRepositoryFailure.changingSource
          }
          return count
        }
        guard count >= 0, count < buffer.count else { throw ArrivalRepositoryFailure.unavailable }
        let data = Data(buffer.prefix(count))
        guard let target = String(data: data, encoding: .utf8) else { throw ArrivalRepositoryFailure.invalidMetadata }
        let blob = Data("blob \(count)\0".utf8) + data
        return .init(sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                     blobSHA1: Insecure.SHA1.hash(data: blob).map { String(format: "%02x", $0) }.joined(),
                     blobSHA256: SHA256.hash(data: blob).map { String(format: "%02x", $0) }.joined(), bytes: Int64(count),
                     mode: UInt32(before.st_mode), modifiedNanoseconds: modified, symlinkTarget: target)
      }
      guard before.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
      var fd: Int32 = -1
      do {
        try Self.authorized(access) { fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
      } catch {
        if fd >= 0 { close(fd) }
        throw error
      }
      guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
      defer { close(fd) }
      var opened = stat()
      guard fstat(fd, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.changingSource }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      var hash = SHA256(), blobSHA1 = Insecure.SHA1(), blobSHA256 = SHA256(), size: Int64 = 0
      let header = Data("blob \(before.st_size)\0".utf8)
      blobSHA1.update(data: header); blobSHA256.update(data: header)
      while true {
        let chunk = try Self.authorized(access) {
          try Task.checkCancellation()
          var current = stat()
          guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
            CloudBackupDirectory.fingerprint(current) == CloudBackupDirectory.fingerprint(before) else {
            throw ArrivalRepositoryFailure.changingSource
          }
          return try handle.read(upToCount: CloudArrivalBundle.readBufferBytes) ?? Data()
        }
        if chunk.isEmpty { break }
        hash.update(data: chunk); blobSHA1.update(data: chunk); blobSHA256.update(data: chunk); size += Int64(chunk.count)
      }
      var after = stat()
      guard fstat(fd, &after) == 0, before.st_ino == after.st_ino, before.st_dev == after.st_dev,
            before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec, size == Int64(after.st_size) else { throw ArrivalRepositoryFailure.changingSource }
      try Self.authorized(access) {
        var current = stat()
        guard fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
          CloudBackupDirectory.fingerprint(current) == CloudBackupDirectory.fingerprint(before) else {
          throw ArrivalRepositoryFailure.changingSource
        }
      }
      return .init(sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(),
                   blobSHA1: blobSHA1.finalize().map { String(format: "%02x", $0) }.joined(),
                   blobSHA256: blobSHA256.finalize().map { String(format: "%02x", $0) }.joined(), bytes: size,
                   mode: UInt32(before.st_mode), modifiedNanoseconds: modified)
    }
  }
}

extension CloudArrivalRepository {
  /// Keep the current known Cloud file material, never Bin material, when a local file disappears
  /// or is deliberately local-only. Callers supply the released file owner's exact dispositions.
  public static func preservingFiles(_ raw: ArrivalGitCaptureResult, known: ArrivalGitCaptureResult?,
    disposition: @Sendable (PortablePath) async throws -> ArrivalLocalDisposition) async throws -> ArrivalGitCaptureResult {
    if let known {
      guard known.facts.repoId == raw.facts.repoId,
        known.facts.projectId == raw.facts.projectId, known.facts.rootId == raw.facts.rootId,
        Set(known.facts.worktrees.map(\.worktreeId)).isSubset(of: Set(raw.facts.worktrees.map(\.worktreeId))) else {
        throw ArrivalRepositoryFailure.unavailable
      }
    }
    var payloads = raw.files.filter { $0.role != .workingFile }
    var trees: [CloudArrivalRepositoryFacts.Worktree] = []
    for tree in raw.facts.worktrees {
      try Task.checkCancellation()
      let old = known?.facts.worktrees.first { $0.worktreeId == tree.worktreeId }
      guard Set(tree.files.map(\.path)).count == tree.files.count,
        Set((old?.files ?? []).map(\.path)).count == (old?.files.count ?? 0) else { throw ArrivalRepositoryFailure.invalidMetadata }
      var files: [CloudArrivalRepositoryFacts.WorkingFile] = []
      let current = Dictionary(uniqueKeysWithValues: tree.files.map { ($0.path, $0) })
      let prior = Dictionary(uniqueKeysWithValues: (old?.files ?? []).map { ($0.path, $0) })
      for path in Set(current.keys).union(prior.keys).sorted(by: { $0.template < $1.template }) {
        let choice = try await disposition(path)
        let usePrior = choice != .required || current[path] == nil || (prior[path] != nil && prior[path] == current[path])
        let selected = usePrior ? prior[path] : current[path]
        guard let selected else { continue }
        let candidates = usePrior ? (known?.files ?? []) : raw.files
        guard let payload = candidates.first(where: { $0.entryId == selected.recordId && $0.role == .workingFile }),
          payload.sha256 == selected.sha256, payload.bytes.value == selected.bytes else { throw ArrivalRepositoryFailure.invalidMetadata }
        files.append(selected)
        if !payloads.contains(payload) { payloads.append(payload) }
      }
      let paths = Set(files.map(\.path))
      trees.append(.init(worktreeId: tree.worktreeId, path: tree.path, head: tree.head, branch: tree.branch,
        localRefs: tree.localRefs, indexEntries: tree.indexEntries, workingFiles: files.map(\.recordId),
        deletedPaths: tree.deletedPaths.filter { !paths.contains($0) }, files: files, indexSha256: tree.indexSha256))
    }
    let f = raw.facts
    let facts = CloudArrivalRepositoryFacts(repoId: f.repoId, projectId: f.projectId, rootId: f.rootId,
      path: f.path, objectFormat: f.objectFormat, remotes: f.remotes, refs: f.refs, head: f.head,
      stashes: f.stashes, worktrees: trees, submodules: f.submodules, lfs: f.lfs,
      historyObjects: f.historyObjects, requiredObjectIds: f.requiredObjectIds, snapshotId: f.snapshotId,
      parents: f.parents, sourceStable: f.sourceStable)
    return .init(facts: facts, files: payloads)
  }
}
