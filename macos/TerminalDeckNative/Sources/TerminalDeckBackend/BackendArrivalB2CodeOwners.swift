import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Adapters borrow the Code page's retained ledger/account/runner. No independent repository,
/// credential, mark, keeper, revision or watcher store is constructed by this binding.
public enum BackendArrivalB2CodeOwners {
  public enum Unavailable: Error, Equatable, Sendable {
    case retainedCodeOwner, incompleteInventory, fileMarks, originalVersions, conflictKeeper
    case codeDeleteTransactions, repositoryEvents, verifiedSubmodule, originClock, safeTransport
    case partialRequiredReceipt
  }

  public struct Retained: Sendable {
    public let ledger: BackendCodeBackupLedger
    public let projects: BackendCodeBackupProjects
    public let account: any BackendCodeBackupAccount
    public let git: any BackendCodeBackupGitRunning
    public let host: String
    public init(ledger: BackendCodeBackupLedger, projects: BackendCodeBackupProjects,
      account: any BackendCodeBackupAccount, git: any BackendCodeBackupGitRunning, host: String) {
      self.ledger = ledger; self.projects = projects; self.account = account; self.git = git; self.host = host
    }
  }

  public struct OwnershipCut: Sendable {
    public let roots: [PortablePath]
    public let repositories: [PortablePath]
    public let commonDirectories: [PortablePath]
    public let revision: String
    public let current: @Sendable () throws -> String
    private let validate: @Sendable (PortablePath, BackendArrivalProjects.Node) throws -> Void
    public init(roots: [PortablePath], repositories: [PortablePath], commonDirectories: [PortablePath],
      revision: String, current: @escaping @Sendable () throws -> String,
      validate: @escaping @Sendable (PortablePath, BackendArrivalProjects.Node) throws -> Void = { _, _ in }) {
      self.roots = roots; self.repositories = repositories; self.commonDirectories = commonDirectories
      self.revision = revision; self.current = current; self.validate = validate
    }
    public func owns(_ path: PortablePath, node: BackendArrivalProjects.Node) throws -> Bool {
      try path.validate()
      guard try current() == revision else { throw CloudFailure.versionChanged }
      guard path.anchor == .project else { return false }
      guard roots.contains(where: { Self.contains($0, path) }) else { throw ArrivalPathFailure.unknownRoot }
      // Unknown/incomplete scans never produce a cut. Ordinary content outside a repository
      // is left to W1; symlinks are classified lexically without following their target.
      try validate(path, node)
      return (repositories + commonDirectories).contains { Self.contains($0, path) }
    }
    private static func contains(_ root: PortablePath, _ path: PortablePath) -> Bool {
      root.anchor == path.anchor && root.projectId == path.projectId && root.rootId == path.rootId
        && path.segments.starts(with: root.segments)
    }
  }

  /// Resource ids select a durable random alias. Only the current registered inventory may
  /// supply paths; new folders outside it cannot be admitted through this helper.
  public static func admit(_ discoveries: [ArrivalRepositoryDiscovery], paths: BackendArrivalPaths,
    ledger: BackendCodeBackupLedger, lifetime: CloudArrivalWriteLifetime) throws {
    for discovery in discoveries {
      try lifetime.check()
      let common = try paths.export(discovery.commonGitDirectory.path)
      guard common.anchor == .project else { throw ArrivalRepositoryFailure.unsafePath }
      let commonNode = try directoryIdentity(discovery.commonGitDirectory)
      if try transactionMarker(discovery.commonGitDirectory) != nil,
        !(try ledger.arrivalAliases()).contains(where: { $0.aliases.contains { $0.kind == .commonDirectory && $0.node == commonNode } }) {
        // A crash before the alias write cannot turn a verified imported id into a new local id.
        throw Unavailable.incompleteInventory
      }
      let receipt = try lifetime.withMutation {
        try ledger.arrivalAdmit(.init(kind: .commonDirectory, path: common, node: commonNode))
      }
      for tree in discovery.worktrees {
        let path = try paths.export(tree.path)
        guard path.anchor == .project else { throw ArrivalRepositoryFailure.unsafePath }
        let node = try directoryIdentity(tree)
        _ = try lifetime.withMutation {
          try ledger.arrivalAdmit(.init(kind: .worktree, path: path, node: node), repositoryId: receipt.repositoryId)
        }
        let moduleMetadata = common.segments.indices.contains { index in
          common.segments[index] == ".git" && common.segments.indices.contains(index + 1) && common.segments[index + 1] == "modules"
        }
        if moduleMetadata {
          _ = try lifetime.withMutation {
            try ledger.arrivalAdmit(.init(kind: .submodule, path: path, node: node), repositoryId: receipt.repositoryId,
              original: receipt)
          }
        }
      }
    }
  }

  public static func identity(_ url: URL, ledger: BackendCodeBackupLedger) throws -> String {
    let node = try directoryIdentity(url)
    let candidates = try ledger.arrivalAliases().filter { $0.aliases.contains { $0.node == node } }
    // A bare repository's worktree and common directory are the same node; the repository id wins.
    let common = candidates.filter { $0.aliases.contains { $0.node == node && $0.kind == .commonDirectory } }
    guard common.count <= 1 else { throw ArrivalRepositoryFailure.invalidMetadata }
    if let receipt = common.first { return receipt.repositoryId }
    let trees = candidates.filter { $0.aliases.contains { $0.node == node && $0.kind == .worktree } }
    if trees.isEmpty, let moved = try ledger.arrivalMovedRepository(resourceIdentity: node) { return moved }
    guard trees.count == 1, let receipt = trees.first else { throw Unavailable.incompleteInventory }
    return receipt.identity
  }

  public static func directoryIdentity(_ url: URL) throws -> String {
    guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else { throw ArrivalRepositoryFailure.unsafePath }
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    defer { close(fd) }
    for part in ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init) {
      guard part != ".", part != ".." else { throw ArrivalRepositoryFailure.unsafePath }
      let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { throw ArrivalRepositoryFailure.unsafePath }
      close(fd); fd = next
    }
    var info = stat()
    guard fstat(fd, &info) == 0 else { throw ArrivalRepositoryFailure.unavailable }
    return "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
  }

  public static func validateOwnership(_ path: PortablePath, node: BackendArrivalProjects.Node,
    anchors: [BackendArrivalPaths.Anchor], repositories: [URL], commonNodes: [String: String]) throws {
    guard let anchor = anchors.first(where: { $0.identity.projectId == path.projectId && $0.identity.rootId == path.rootId }) else {
      throw ArrivalPathFailure.unknownRoot
    }
    for (common, expected) in commonNodes {
      guard try directoryIdentity(URL(fileURLWithPath: common)) == expected else { throw CloudFailure.versionChanged }
    }
    let known = Set(repositories.map(\.path)).union(commonNodes.keys)
    let components = node.type == .directory ? path.segments : Array(path.segments.dropLast())
    var directory = URL(fileURLWithPath: anchor.localPath)
    for index in 0...components.count {
      let fd = try openDirectory(directory)
      defer { close(fd) }
      func present(_ name: String) throws -> Bool {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
          guard info.st_mode & S_IFMT != S_IFLNK else { throw ArrivalRepositoryFailure.unsafePath }
          return true
        }
        guard errno == ENOENT else { throw ArrivalRepositoryFailure.unavailable }
        return false
      }
      let hasGit = try present(".git")
      let bare = try present("HEAD") && present("objects") && present("refs")
      if (hasGit || bare) && !known.contains(directory.path) { throw CloudFailure.versionChanged }
      if index < components.count { directory.appendPathComponent(components[index]) }
    }
  }

  static func openDirectory(_ url: URL) throws -> Int32 {
    guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else { throw ArrivalRepositoryFailure.unsafePath }
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
    do {
      for part in ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init) {
        guard part != ".", part != ".." else { throw ArrivalRepositoryFailure.unsafePath }
        let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw ArrivalRepositoryFailure.unsafePath }
        close(fd); fd = next
      }
      return fd
    } catch { close(fd); throw error }
  }

  private static func transactionMarker(_ common: URL) throws -> String? {
    let directory = try openDirectory(common)
    defer { close(directory) }
    let file = openat(directory, "td-arrival-owner", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if file < 0 {
      if errno == ENOENT { return nil }
      throw ArrivalRepositoryFailure.unsafePath
    }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 64 else { throw ArrivalRepositoryFailure.invalidMetadata }
    let data = try FileHandle(fileDescriptor: file, closeOnDealloc: false).read(upToCount: 65) ?? Data()
    guard let value = String(data: data, encoding: .utf8), UUID(uuidString: value) != nil else { throw ArrivalRepositoryFailure.invalidMetadata }
    return value
  }

  /// This evidence can be constructed only by the authenticated probe below (fixtures use
  /// an injected runner/account). It is not a projection of refs/remotes on disk.
  public struct RemoteEvidence: Sendable {
    public let name: String
    public let url: String
    public let advertised: Set<String>
    fileprivate init(name: String, url: String, advertised: Set<String>) {
      self.name = name; self.url = url; self.advertised = advertised
    }
  }

  public static func probe(name: String, url: String, retained: Retained, scratch: URL,
    check: @Sendable () async throws -> Void) async throws -> RemoteEvidence? {
    try await check()
    guard let transport = try await retained.account.arrivalTransport(url: url, host: retained.host) else { return nil }
    let answer = try await retained.git.run(cwd: scratch.path,
      arguments: ["ls-remote", "--refs", "--", transport.url],
      environment: BackendCodeBackupGitWriter.arrivalEnvironment(transport, scratch: scratch),
      timeoutMilliseconds: 30_000, maximumBytes: 32 * 1024 * 1024)
    try await check()
    guard answer.ok, !answer.timedOut else { return nil }
    var ids: Set<String> = []
    for row in answer.stdout.split(separator: "\n") {
      let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
      guard fields.count == 2, validOID(String(fields[0])), fields[1].hasPrefix("refs/") else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
      ids.insert(String(fields[0]))
    }
    return .init(name: name, url: url, advertised: ids)
  }

  public static func incrementalBase(_ facts: CloudArrivalRepositoryFacts,
    evidence: [RemoteEvidence]) -> ArrivalGitCaptureBase? {
    for remote in facts.remotes where remote.reachableAtCapture {
      guard let proof = evidence.first(where: { $0.name == remote.name && $0.url == remote.url }) else { continue }
      let prerequisites = Set(facts.requiredObjectIds).intersection(proof.advertised).sorted()
      if !prerequisites.isEmpty { return .init(remoteName: remote.name, prerequisites: prerequisites) }
    }
    return nil
  }

  /// Fetch only objects into the already isolated staging repo. No checkout, submodule command,
  /// source config, remote-tracking ref, FETCH_HEAD, push or user credential helper is imported.
  public static func cloneObjects(_ remote: CloudArrivalRepositoryFacts.Remote, destination: URL,
    format: String, retained: Retained, scratch: URL,
    check: @Sendable () async throws -> Void) async throws {
    try await check()
    guard ["sha1", "sha256"].contains(format), try directoryIdentity(destination) != directoryIdentity(scratch) else {
      throw ArrivalGitRestoreFailure.unsafePath
    }
    guard destination.lastPathComponent.hasPrefix(".td-arrival-") else { throw ArrivalGitRestoreFailure.unsafePath }
    let common = destination.appendingPathComponent(".git")
    // Bare staging has its marker at the root; ordinary staging has it in .git.
    let marker: String?
    if FileManager.default.fileExists(atPath: common.path) { marker = try transactionMarker(common) }
    else { marker = try transactionMarker(destination) }
    guard marker != nil else { throw ArrivalGitRestoreFailure.unsafePath }
    let clean = try CloudArrivalRepository.sanitizeRemote(remote.url)
    guard clean.secret == nil else { throw ArrivalGitRestoreFailure.invalidManifest }
    guard let transport = try await retained.account.arrivalTransport(url: remote.url, host: retained.host) else {
      // An unknown SSH/static transport is unavailable, not a claim that every provider needs sign-in.
      throw Unavailable.safeTransport
    }
    let environment = BackendCodeBackupGitWriter.arrivalEnvironment(transport, scratch: scratch)
    let before = try await retained.git.run(cwd: destination.path, arguments: ["rev-parse", "--show-object-format"],
      environment: environment, timeoutMilliseconds: 5_000, maximumBytes: 4096)
    guard before.ok, before.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == format else { throw ArrivalGitRestoreFailure.verification }
    try await check()
    let answer = try await retained.git.run(cwd: destination.path,
      arguments: ["fetch", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance", "--", transport.url],
      environment: environment, timeoutMilliseconds: 600_000, maximumBytes: 65_536)
    try await check()
    guard answer.ok, !answer.timedOut else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    let verified = try await retained.git.run(cwd: destination.path, arguments: ["fsck", "--strict", "--full"],
      environment: environment, timeoutMilliseconds: 600_000, maximumBytes: 65_536)
    try await check()
    guard verified.ok, !verified.timedOut else { throw ArrivalGitRestoreFailure.verification }
  }

  private static func validOID(_ id: String) -> Bool {
    [40, 64].contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

extension BackendArrivalB2CodeOwners {
  public enum OriginalFailure: Error, Equatable, Sendable {
    case excluded(ArrivalLocalDisposition), unregisteredMember, missingFile, changingFile, wrongOriginal, stopped
  }

  /// A member resolved from the current registered repository inventory, after applying the
  /// original caller's project/folder/provider scope. Construction itself performs no IO.
  public struct OriginalMember: Sendable {
    public let sourceId: String
    public let repositoryId: String
    public let relativePath: String
    public let root: URL
    public let rootIdentity: String
    public let path: PortablePath
    public let provider: String
    public init(sourceId: String, repositoryId: String, relativePath: String, root: URL,
      rootIdentity: String, path: PortablePath, provider: String) {
      self.sourceId = sourceId; self.repositoryId = repositoryId; self.relativePath = relativePath
      self.root = root; self.rootIdentity = rootIdentity; self.path = path; self.provider = provider
    }
  }

  /// All callbacks borrow the real registered root/mark/clock owners. In particular `absent`
  /// must persist Not-on-this-device in that keeper; it is never a sourceChanged notification.
  public struct OriginalPolicy: Sendable {
    public let subject: String
    public let deviceId: String
    public let account: CloudArrivalWriteLifetime
    public let attachment: CloudArrivalWriteLifetime
    public let authority: BackendArrivalB1FileAuthority
    public let resolve: @Sendable (String, String, BackendArrivalB10Scope?) throws -> OriginalMember
    public let disposition: @Sendable (OriginalMember) throws -> ArrivalLocalDisposition
    public let absent: @Sendable (OriginalMember) throws -> Void
    /// Source mtime and result are UTC milliseconds; the author device's clock owner normalizes once.
    public let normalizedTime: @Sendable (Int64, String) throws -> Int64
    /// Current account/root/choice validity only; this callback must not enter the ledger or keeper.
    public let current: @Sendable () throws -> Void
    public let callerScope: @Sendable () throws -> BackendArrivalB10Scope?
    public init(subject: String, deviceId: String, account: CloudArrivalWriteLifetime,
      attachment: CloudArrivalWriteLifetime, authority: BackendArrivalB1FileAuthority,
      resolve: @escaping @Sendable (String, String, BackendArrivalB10Scope?) throws -> OriginalMember,
      disposition: @escaping @Sendable (OriginalMember) throws -> ArrivalLocalDisposition,
      absent: @escaping @Sendable (OriginalMember) throws -> Void,
      normalizedTime: @escaping @Sendable (Int64, String) throws -> Int64,
      current: @escaping @Sendable () throws -> Void,
      callerScope: @escaping @Sendable () throws -> BackendArrivalB10Scope?) {
      self.subject = subject; self.deviceId = deviceId; self.account = account; self.attachment = attachment
      self.authority = authority; self.resolve = resolve; self.disposition = disposition; self.absent = absent
      self.normalizedTime = normalizedTime; self.current = current; self.callerScope = callerScope
    }
  }

  /// One adapter in the retained Code graph. It owns neither a raw store nor a mark database.
  /// The native composition supplies the SAME G05 instance and keeper to retainOriginal.
  public final class OriginalSource: Sendable {
    private let ledger: BackendCodeBackupLedger
    private let policy: OriginalPolicy
    private let generation = CloudArrivalWriteLifetime()
    private let retentions = OriginalRetentions()
    private let bindingId = UUID()
    @TaskLocal private static var heldGrant: BackendArrivalB10Scope?
    public init(ledger: BackendCodeBackupLedger, policy: OriginalPolicy) {
      self.ledger = ledger; self.policy = policy
    }

    /// Installed by the enabled native assembly after it has the retained registered owners.
    /// The exact G11 ledger method then reaches this same adapter, including caller attribution.
    public func activate() throws {
      try BackendArrivalB1FileAuthority.withMutation(account: policy.account, attachment: policy.attachment) {
        try BackendArrivalB1FileAuthority.withMutation(account: generation) {
          try check(nil)
          ledger.arrivalBindOriginalSource(id: bindingId) { [weak self] repository, path, fingerprint in
            guard let self else { throw Unavailable.originalVersions }
            let scope = try self.caller(nil)
            if scope == nil {
              // This tag selects account-lifecycle work. withMember acquires the actual gates.
              guard CloudArrivalWriteLifetime.current === self.policy.account ||
                CloudArrivalWriteLifetime.current === self.policy.attachment else { throw ArrivalRepositoryFailure.unavailable }
            }
            return try self.original(repositoryId: repository, relativePath: path, fingerprint: fingerprint, scope: scope)
          }
        }
      }
    }

    private func caller(_ scope: BackendArrivalB10Scope?) throws -> BackendArrivalB10Scope? {
      try check(nil)
      return try scope ?? policy.callerScope()
    }

    private func check(_ scope: BackendArrivalB10Scope?) throws {
      try Task.checkCancellation()
      try BackendArrivalB1FileAuthority.withMutation(account: policy.account, attachment: policy.attachment) {
        try BackendArrivalB1FileAuthority.withMutation(account: generation) {
          try policy.current()
          if let scope {
            guard scope.subject == policy.subject else { throw ArrivalFailure.identityMismatch }
            if let held = Self.heldGrant { try scope.requireSame(held) }
            else { try scope.withCurrentGrant {} }
          }
        }
      }
    }

    private func withMember<T>(repositoryId: String, relativePath: String, scope: BackendArrivalB10Scope?,
      _ operation: (OriginalMember) throws -> T) throws -> T {
      _ = try BackendCodeBackupLedger.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
      try check(scope)
      // resolve must scope its real owner inventory BEFORE reading it. We never enumerate a
      // whole account and filter afterward, nor reinterpret a provider-only grant as a project.
      let member = try policy.resolve(repositoryId, relativePath, scope)
      guard member.repositoryId == repositoryId, member.relativePath == relativePath,
        !member.sourceId.isEmpty, member.root.isFileURL, member.root.path.hasPrefix("/"),
        member.root.path != "/", !member.root.path.contains("\0"), member.path.anchor == .project else {
        throw OriginalFailure.unregisteredMember
      }
      try member.path.validate()
      if let projects = scope?.projects, member.path.projectId.map(projects.contains) != true {
        throw OriginalFailure.unregisteredMember
      }
      if let providers = scope?.providers, !providers.contains(member.provider) { throw OriginalFailure.unregisteredMember }
      if let folders = scope?.folders {
        let local = member.root.appendingPathComponent(relativePath).standardizedFileURL.path
        guard folders.contains(where: { local == $0 || local.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else {
          throw OriginalFailure.unregisteredMember
        }
      }
      var result: Result<T, Error>?
      try policy.authority.withCapture(sourceId: member.sourceId) {
        try BackendArrivalB1FileAuthority.withMutation(account: policy.account, attachment: policy.attachment) {
          try BackendArrivalB1FileAuthority.withMutation(account: generation) {
            func commit() throws {
              try check(scope)
              guard try Self.directoryIdentity(member.root) == member.rootIdentity,
                try ledger.arrivalAliases().contains(where: { receipt in
                  receipt.repositoryId == repositoryId && receipt.aliases.contains(where: {
                    $0.node == member.rootIdentity && $0.path.projectId == member.path.projectId &&
                      $0.path.rootId == member.path.rootId &&
                      $0.path.segments + relativePath.split(separator: "/").map(String.init) == member.path.segments
                  })
                }) else { throw OriginalFailure.unregisteredMember }
              result = .success(try operation(member))
            }
            if let scope { try scope.withCurrentGrant { try Self.$heldGrant.withValue(scope) { try commit() } } }
            else { try commit() }
          }
        }
      }
      guard let result else { throw ArrivalRepositoryFailure.unavailable }
      return try result.get()
    }

    private static func directoryIdentity(_ url: URL) throws -> String {
      try BackendArrivalB2CodeOwners.directoryIdentity(url)
    }

    private func requireRead(_ member: OriginalMember) throws {
      try BackendArrivalB1FileAuthority.withMutation(account: generation) {
        try policy.current()
        let disposition = try policy.disposition(member)
        guard disposition == .required else { throw OriginalFailure.excluded(disposition) }
      }
    }

    /// No extension/name exclusions: ignored project-owned logs use the identical read policy.
    /// The caller's scanner still owns exhaustive membership and delegation of keys/chats.
    public func original(repositoryId: String, relativePath: String, fingerprint: String,
      scope: BackendArrivalB10Scope? = nil) throws -> BackendArrivalProjects.Version {
      let scope = try caller(scope)
      return try withMember(repositoryId: repositoryId, relativePath: relativePath, scope: scope) { member in
        try requireRead(member)
        return try withNode(member) { read, info, verify in
          var hash = SHA256()
          var count: Int64 = 0
          while true {
            try requireRead(member)
            let bytes = try read(count, CloudArrivalBundle.readBufferBytes)
            if bytes.isEmpty { break }
            hash.update(data: bytes)
            count += Int64(bytes.count)
          }
          guard count == info.st_size else { throw OriginalFailure.changingFile }
          let observed = hash.finalize().map { String(format: "%02x", $0) }.joined()
          guard observed == fingerprint else { throw CloudFailure.checksumMismatch }
          let stamp = try Self.milliseconds(info)
          let normalized = try policy.normalizedTime(stamp, policy.deviceId)
          try verify()
          let access = BackendCodeBackupLedger.ArrivalOriginalAccess(ledger: ledger, subject: policy.subject,
            repositoryId: repositoryId, relativePath: relativePath, resourceIdentity: member.rootIdentity,
            fingerprint: observed, deviceId: policy.deviceId, modifiedAt: normalized,
            check: { try self.check(scope) })
          return try BackendCodeBackupLedger.$arrivalOriginalAccess.withValue(access) {
            try ledger.arrivalOriginal(repositoryId: repositoryId, relativePath: relativePath, fingerprint: observed)
          }
        }
      }
    }

    /// Every requested range reacquires the true source reservation and checks marks before
    /// opening and reading. Only a bounded range is allocated; no live FileHandle crosses await.
    public func read(repositoryId: String, relativePath: String, fingerprint: String,
      offset: Int64, maximumBytes: Int, scope: BackendArrivalB10Scope? = nil) throws -> Data {
      guard offset >= 0, maximumBytes > 0, maximumBytes <= CloudArrivalBundle.readBufferBytes else {
        throw ArrivalFailure.invalidLayout
      }
      let scope = try caller(scope)
      return try withMember(repositoryId: repositoryId, relativePath: relativePath, scope: scope) { member in
        try requireRead(member)
        guard try ledger.arrivalKnowsFingerprint(subject: policy.subject, repositoryId: repositoryId,
          relativePath: relativePath, fingerprint: fingerprint) else { throw OriginalFailure.wrongOriginal }
        return try withNode(member) { read, info, _ in
          guard offset <= info.st_size else { throw ArrivalFailure.invalidLayout }
          try requireRead(member)
          let bytes = try read(offset, maximumBytes)
          guard Int64(bytes.count) == min(Int64(maximumBytes), info.st_size - offset) else {
            throw OriginalFailure.changingFile
          }
          // G05 independently hashes the complete stream against the immutable Entry before
          // retention/publish. A range alone can never authenticate a whole-file hash.
          return bytes
        }
      }
    }

    /// G05 pins and independently verifies bytes before the keeper or ledger can adopt the
    /// original. Caller supplies its same G12 keeper, never a newly constructed history owner.
    public func retainOriginal(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      content: BackendArrivalOriginalContent, scope: BackendArrivalB10Scope? = nil,
      read: @escaping @Sendable (Int64, Int) async throws -> Data,
      retain: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) async throws {
      try await retainOriginal(repositoryId: repositoryId, relativePath: relativePath, entry: entry,
        scope: scope, read: read, pin: { entry, read in try await content.retain(entry: entry, read: read) }, retain: retain)
    }

    public func captureOriginal(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      content: BackendArrivalOriginalContent, scope: BackendArrivalB10Scope? = nil,
      retain: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) async throws {
      guard entry.removed == nil else { throw OriginalFailure.wrongOriginal }
      let scope = try caller(scope)
      try validateCapture(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      let observed = try original(repositoryId: repositoryId, relativePath: relativePath,
        fingerprint: entry.rawSha256, scope: scope)
      guard observed.id == entry.versionId, observed.parents == entry.parents,
        observed.deviceId == entry.originDeviceId, observed.modifiedAt == entry.modifiedAt else { throw OriginalFailure.wrongOriginal }
      try await retainOriginal(repositoryId: repositoryId, relativePath: relativePath, entry: entry,
        content: content, scope: scope, read: { [self] offset, maximum in
          try self.read(repositoryId: repositoryId, relativePath: relativePath, fingerprint: entry.rawSha256,
            offset: offset, maximumBytes: maximum, scope: scope)
        }, retain: retain)
    }

    // The production overload binds G05 directly. Synthetic ports exercise this same adapter
    // with scratch content, without constructing an alternate production content supplier.
    func retainOriginal<Material: Sendable>(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      scope: BackendArrivalB10Scope? = nil,
      read: @escaping @Sendable (Int64, Int) async throws -> Data,
      pin: @escaping @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> Material,
      retain: @escaping @Sendable (ArrivalEntry, Material) async throws -> Void) async throws {
      // Bin is refused before source, keeper or range access, even for an otherwise valid grant.
      guard entry.removed == nil else { throw OriginalFailure.wrongOriginal }
      let scope = try caller(scope)
      try entry.validate()
      guard entry.kind == "code", entry.storageClass == .secrets else { throw OriginalFailure.wrongOriginal }
      try validateEntry(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      try await retentions.run { [self] in
        try check(scope)
        let pinned = try await pin(entry, { offset, maximum in
          try self.check(scope)
          return try await read(offset, maximum)
        })
        try check(scope)
        try await retain(entry, pinned)
        try check(scope)
        try rememberRetained(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      }
    }

    /// Restored/authored material rejoins the existing source route; sourceChanged alone does
    /// not prove that a Put back's bytes remain restorable after the old computer is off.
    public func registerAuthored(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      original: ArrivalPinnedRangeStage.Original, content: BackendArrivalOriginalContent,
      scope: BackendArrivalB10Scope? = nil) async throws {
      guard entry.removed == nil else { throw OriginalFailure.wrongOriginal }
      let scope = try caller(scope)
      try entry.validate()
      try validateEntry(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      try await retentions.run { [self] in
        try check(scope)
        try await content.registerAuthored(entry: entry, original: original)
        try check(scope)
        try rememberRetained(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      }
    }

    private func rememberRetained(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      scope: BackendArrivalB10Scope?) throws {
      try withMember(repositoryId: repositoryId, relativePath: relativePath, scope: scope) { member in
        guard entry.path == member.path, entry.projectId == member.path.projectId,
          entry.rootId == member.path.rootId else { throw OriginalFailure.wrongOriginal }
        let access = BackendCodeBackupLedger.ArrivalOriginalAccess(ledger: ledger, subject: policy.subject,
          repositoryId: repositoryId, relativePath: relativePath, resourceIdentity: member.rootIdentity,
          fingerprint: entry.rawSha256, deviceId: policy.deviceId, modifiedAt: entry.modifiedAt,
          check: { try self.check(scope) })
        try BackendCodeBackupLedger.$arrivalOriginalAccess.withValue(access) {
          try ledger.arrivalRememberOriginal(repositoryId: repositoryId, relativePath: relativePath, entry: entry)
        }
      }
    }

    func validateCapture(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      scope: BackendArrivalB10Scope?) throws {
      guard entry.removed == nil else { throw OriginalFailure.wrongOriginal }
      try entry.validate()
      try validateEntry(repositoryId: repositoryId, relativePath: relativePath, entry: entry, scope: scope)
      try withMember(repositoryId: repositoryId, relativePath: relativePath, scope: scope) { _ in
        let originals = try ledger.arrivalProvenance(subject: policy.subject,
          repositoryId: repositoryId, relativePath: relativePath)
        guard originals.contains(where: { $0.id == entry.versionId && $0.fingerprint == entry.rawSha256 &&
          $0.parents == entry.parents && $0.deviceId == entry.originDeviceId && $0.modifiedAt == entry.modifiedAt }) else {
          throw OriginalFailure.wrongOriginal
        }
      }
    }

    private func validateEntry(repositoryId: String, relativePath: String, entry: ArrivalEntry,
      scope: BackendArrivalB10Scope?) throws {
      try withMember(repositoryId: repositoryId, relativePath: relativePath, scope: scope) { member in
        guard entry.kind == "code", entry.storageClass == .secrets, entry.removed == nil,
          entry.path == member.path, entry.projectId == member.path.projectId, entry.rootId == member.path.rootId else {
          throw OriginalFailure.wrongOriginal
        }
      }
    }

    public func evidence(_ facts: [BackendArrivalDelegatedEvidence.Fact], expectedSourceIds: Set<String>) throws
      -> [BackendArrivalDelegatedEvidence.Fact] {
      try check(nil)
      try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: expectedSourceIds)
      try check(nil)
      return facts
    }

    public func stop() async {
      generation.invalidate()
      ledger.arrivalUnbindOriginalSource(id: bindingId)
      await retentions.stop()
    }

    private func withNode<T>(_ member: OriginalMember,
      _ operation: ((Int64, Int) throws -> Data, stat, () throws -> Void) throws -> T) throws -> T {
      let parts = member.relativePath.split(separator: "/").map(String.init)
      guard let name = parts.last else { throw ArrivalRepositoryFailure.unsafePath }
      var directory = try BackendArrivalB2CodeOwners.openDirectory(member.root)
      defer { close(directory) }
      for part in parts.dropLast() {
        let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { try missing(member, error: errno); throw OriginalFailure.missingFile }
        close(directory); directory = next
      }
      try requireRead(member)
      var info = stat()
      guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        try missing(member, error: errno); throw OriginalFailure.missingFile
      }
      guard info.st_size >= 0 else { throw ArrivalRepositoryFailure.invalidMetadata }
      func verifyPath() throws {
        var after = stat()
        guard fstatat(directory, name, &after, AT_SYMLINK_NOFOLLOW) == 0, Self.unchanged(info, after) else {
          throw OriginalFailure.changingFile
        }
      }
      let result: T
      if info.st_mode & S_IFMT == S_IFLNK {
        // Read the link text itself, including an escaping target. Never open its destination.
        guard info.st_size < Int.max else { throw ArrivalRepositoryFailure.invalidMetadata }
        var capacity = max(1, Int(info.st_size) + 1)
        var bytes: Data
        while true {
          try requireRead(member)
          var buffer = [UInt8](repeating: 0, count: capacity)
          let count = buffer.withUnsafeMutableBytes { readlinkat(directory, name, $0.baseAddress?.assumingMemoryBound(to: CChar.self), capacity) }
          guard count >= 0 else { throw ArrivalRepositoryFailure.unavailable }
          if count < capacity { bytes = Data(buffer.prefix(count)); break }
          guard capacity <= Int.max / 2 else { throw ArrivalRepositoryFailure.invalidMetadata }
          capacity *= 2
        }
        guard bytes.count == info.st_size else { throw OriginalFailure.changingFile }
        let link = bytes
        result = try operation({ offset, maximum in
          try self.requireRead(member)
          guard offset >= 0, offset <= Int64(link.count), maximum > 0 else { throw ArrivalFailure.invalidLayout }
          let start = Int(offset)
          return link.subdata(in: start..<(start + min(maximum, link.count - start)))
        }, info, verifyPath)
      } else {
        guard info.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ArrivalRepositoryFailure.unavailable }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, Self.unchanged(info, opened) else { throw OriginalFailure.changingFile }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        func verify() throws {
          var after = stat()
          guard fstat(fd, &after) == 0, Self.unchanged(info, after) else { throw OriginalFailure.changingFile }
          try verifyPath()
        }
        result = try operation({ offset, maximum in
          try self.requireRead(member)
          guard offset >= 0, offset <= info.st_size, maximum > 0 else { throw ArrivalFailure.invalidLayout }
          try handle.seek(toOffset: UInt64(offset))
          return try handle.read(upToCount: maximum) ?? Data()
        }, info, verify)
        try verify()
      }
      try verifyPath()
      return result
    }

    private func missing(_ member: OriginalMember, error: Int32) throws {
      guard error == ENOENT else { throw ArrivalRepositoryFailure.unavailable }
      // Root verification happened under the same source reservation. A missing whole root
      // never reaches this method. A first failed scan never invents a hand-delete marker.
      if try ledger.arrivalHasOriginal(subject: policy.subject, repositoryId: member.repositoryId,
        relativePath: member.relativePath) {
        try policy.absent(member)
        guard try policy.disposition(member) == .notOnThisDevice else { throw Unavailable.fileMarks }
        throw OriginalFailure.excluded(.notOnThisDevice)
      }
    }

    private static func milliseconds(_ info: stat) throws -> Int64 {
      let seconds = Int64(info.st_mtimespec.tv_sec)
      guard seconds >= 0, seconds <= (Int64.max - 999) / 1000 else { throw OriginalFailure.changingFile }
      return seconds * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000
    }

    private static func unchanged(_ lhs: stat, _ rhs: stat) -> Bool {
      lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size &&
        lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
        lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }
  }

  private actor OriginalRetentions {
    private var tasks: [UUID: Task<Void, Error>] = [:]
    private var stopped = false
    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
      guard !stopped else { throw CancellationError() }
      let id = UUID()
      let task = Task { try await operation() }
      tasks[id] = task
      defer { tasks[id] = nil }
      try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    func stop() async {
      stopped = true
      let owned = tasks.values.map { $0 }
      for task in owned { task.cancel() }
      for task in owned { _ = await task.result }
    }
  }
}

extension BackendCodeBackupActions {
  public func arrivalB2RetainedOwners() -> BackendArrivalB2CodeOwners.Retained {
    .init(ledger: ledger, projects: projects, account: account, git: git, host: host)
  }
}
