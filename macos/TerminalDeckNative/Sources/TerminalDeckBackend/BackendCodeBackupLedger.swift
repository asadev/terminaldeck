import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// L5 slice 2: how each project's code is backed up (owner, 13-14 Nov: "the code is the person's choice per project").
public enum BackendCodeBackupMode: String, Codable, Sendable, CaseIterable, Equatable {
    case automatic, manual, off
    public var word: String { switch self { case .automatic: "Automatic"; case .manual: "Manual"; case .off: "Off" } }
}

/// What one backup of uncommitted work covered: the working state it was taken from (`fingerprint`), the set-aside
/// changes (stash commits) it carried, when, and the files it left out on purpose.
public struct BackendCodeBackupCoverage: Codable, Sendable, Equatable {
    public struct LeftOut: Codable, Sendable, Equatable {
        public let name: String
        public let reason: String
        public init(name: String, reason: String) { self.name = name; self.reason = reason }
    }
    public var fingerprint: String
    public var stashes: [String]
    public var at: Int64
    public var leftOut: [LeftOut]
    /// Correction 14 Nov: his branches as last kept in the private backup references (branch -> commit), so his
    /// commits there count as backed up even though they are not on his real GitHub branches.
    public var heads: [String: String]?
    public init(fingerprint: String, stashes: [String], at: Int64, leftOut: [LeftOut], heads: [String: String]? = nil) {
        self.fingerprint = fingerprint; self.stashes = stashes; self.at = at; self.leftOut = leftOut; self.heads = heads
    }

    /// The working state of a repository as `status` sees it, plus each listed file's size and modification time, so
    /// an edit to a file that was already changed is a new state. Nothing is written; one `lstat` per listed file.
    public static func fingerprint(head: String, status: String, top: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data((head + "\n").utf8))
        hasher.update(data: Data(status.utf8))
        for name in BackendCodeBackupGitReader.statusNames(status) {
            var info = stat()
            let mark = lstat(top + "/" + name, &info) == 0 ? "\(info.st_size).\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)" : "-"
            hasher.update(data: Data(("\0" + name + "\0" + mark).utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A "Get the code" that started and has not finished: where the download waits beside the project's folder.
public struct BackendCodeBackupGetting: Codable, Sendable, Equatable {
    public var home: String
    public var folder: String
    public var temporary: String
    public var startedAt: Int64
    public init(home: String, folder: String, temporary: String, startedAt: Int64) {
        self.home = home; self.folder = folder; self.temporary = temporary; self.startedAt = startedAt
    }
}

/// This Mac's own record for the Code page's actions (`<dataRoot>/code-backup.json`): the mode chosen per project,
/// each project's GitHub home as this Mac knows it, what the last backup of uncommitted work covered (per repository),
/// "Get the code" runs still open, and the files a "Get the code" kept because his own differed. Never sent anywhere.
public final class BackendCodeBackupLedger: @unchecked Sendable {
    public static let fileName = "code-backup.json"
    struct Saved: Codable, Equatable {
        var arrivalFiles: [String: [String: ArrivalFileHistory]] = [:]
        var arrivalMoves: [String: ArrivalMove] = [:]
        var arrivalAliases: [String: ArrivalAliasReceipt] = [:]
        var arrivalAliasReceipts: [String: ArrivalAliasReceipt] = [:]
        var modes: [String: BackendCodeBackupMode] = [:]
        var homes: [String: String] = [:]
        var covered: [String: BackendCodeBackupCoverage] = [:]
        var getting: [String: BackendCodeBackupGetting] = [:]
        var kept: [String: [String]] = [:]
        /// Homes ("owner/name", lower case) that Terminal Deck itself made: real branch and tag names may be used there.
        var made: [String] = []
        /// Made homes that later showed a workflow, a webhook, a deploy key, Pages or an app with access to every
        /// repository: from then on they are treated like his other homes (private references only), for good.
        var loud: [String] = []
        /// 14 Nov (lead): a "Back up now" finished successfully on this Mac. Until then every project is Manual here.
        var firstBackupDone = false
        /// A random id for this Mac's backup area, only when the hardware id cannot be read.
        var spareID: String?
        /// Mac tidy (15 Nov): when this Mac last sent a backup of each project (ms), for "from which Mac".
        var sent: [String: Int64] = [:]
        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            arrivalFiles = try c.decodeIfPresent([String: [String: ArrivalFileHistory]].self, forKey: .arrivalFiles) ?? [:]
            arrivalMoves = try c.decodeIfPresent([String: ArrivalMove].self, forKey: .arrivalMoves) ?? [:]
            arrivalAliasReceipts = try c.decodeIfPresent([String: ArrivalAliasReceipt].self, forKey: .arrivalAliasReceipts) ?? [:]
            arrivalAliases = try c.decodeIfPresent([String: ArrivalAliasReceipt].self, forKey: .arrivalAliases) ?? [:]
            modes = try c.decodeIfPresent([String: BackendCodeBackupMode].self, forKey: .modes) ?? [:]
            homes = try c.decodeIfPresent([String: String].self, forKey: .homes) ?? [:]
            covered = try c.decodeIfPresent([String: BackendCodeBackupCoverage].self, forKey: .covered) ?? [:]
            getting = try c.decodeIfPresent([String: BackendCodeBackupGetting].self, forKey: .getting) ?? [:]
            kept = try c.decodeIfPresent([String: [String]].self, forKey: .kept) ?? [:]
            made = try c.decodeIfPresent([String].self, forKey: .made) ?? []
            loud = try c.decodeIfPresent([String].self, forKey: .loud) ?? []
            firstBackupDone = try c.decodeIfPresent(Bool.self, forKey: .firstBackupDone) ?? false
            spareID = try c.decodeIfPresent(String.self, forKey: .spareID)
            sent = try c.decodeIfPresent([String: Int64].self, forKey: .sent) ?? [:]
        }
    }
    private let file: URL?
    private let lock = NSLock()
    private var saved: Saved
    private var arrivalLoadFailed = false
    private var arrivalOriginalSource: (id: UUID, read: @Sendable (String, String, String) throws -> BackendArrivalProjects.Version)?

    /// `file` nil keeps everything in memory (tests, previews).
    public init(file: URL?) {
        self.file = file
        if let file, let data = try? Data(contentsOf: file), let value = try? JSONDecoder().decode(Saved.self, from: data) { saved = value }
        else {
            saved = Saved()
            if let file, FileManager.default.fileExists(atPath: file.path) { arrivalLoadFailed = true }
        }
    }

    private func change(_ edit: (inout Saved) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { edit(&saved); return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try arrivalChangeLocked { edit(&$0) }
        } catch {
            // Preserve the legacy in-memory choice, but refuse every Arrival revision until the
            // durable record can be reloaded. A stale UI writer must never overwrite alias receipts.
            arrivalLoadFailed = true
            edit(&saved)
        }
    }

    /// The folder this record lives in (nil for an in-memory record).
    public var folder: URL? { file?.deletingLastPathComponent() }
    public func mode(_ projectID: String) -> BackendCodeBackupMode? { lock.withLock { saved.modes[projectID] } }
    public func setMode(_ projectID: String, _ mode: BackendCodeBackupMode) { change { $0.modes[projectID] = mode } }
    public func home(_ projectID: String) -> String? { lock.withLock { saved.homes[projectID] } }
    public func setHome(_ projectID: String, _ home: String) { change { $0.homes[projectID] = home } }
    public func coverage(_ gitDir: String) -> BackendCodeBackupCoverage? { lock.withLock { saved.covered[gitDir] } }
    public func setCoverage(_ gitDir: String, _ coverage: BackendCodeBackupCoverage) { change { $0.covered[gitDir] = coverage } }
    public func getting(_ projectID: String) -> BackendCodeBackupGetting? { lock.withLock { saved.getting[projectID] } }
    public var allGetting: [String: BackendCodeBackupGetting] { lock.withLock { saved.getting } }
    public func setGetting(_ projectID: String, _ value: BackendCodeBackupGetting?) { change { $0.getting[projectID] = value } }
    /// Correction 14 Nov: which kind of home this is. Real branch and tag names only for a home Terminal Deck made that
    /// has never shown anything that reacts to a push.
    public func usesRealNames(_ home: String) -> Bool {
        let key = home.lowercased()
        return lock.withLock { saved.made.contains(key) && !saved.loud.contains(key) }
    }
    public func isMade(_ home: String) -> Bool { lock.withLock { saved.made.contains(home.lowercased()) } }
    public func madeHome(_ home: String) { change { if !$0.made.contains(home.lowercased()) { $0.made.append(home.lowercased()) } } }
    public func markLoud(_ home: String) { change { if !$0.loud.contains(home.lowercased()) { $0.loud.append(home.lowercased()) } } }
    public var firstBackupDone: Bool { lock.withLock { saved.firstBackupDone } }
    public func sentAt(_ projectID: String) -> Int64? { lock.withLock { saved.sent[projectID] } }
    public func setSent(_ projectID: String, at: Int64) { change { $0.sent[projectID] = at } }
    public func setFirstBackupDone() { if !firstBackupDone { change { $0.firstBackupDone = true } } }
    /// This Mac's spare id (made once, kept): used only when the hardware id cannot be read.
    public func spareID() -> String {
        if let kept = lock.withLock({ saved.spareID }) { return kept }
        let made = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        change { if $0.spareID == nil { $0.spareID = made } }
        return lock.withLock { saved.spareID } ?? made
    }
    public func kept(_ projectID: String) -> [String] { lock.withLock { saved.kept[projectID] ?? [] } }
    public func setKept(_ projectID: String, _ names: [String]) { change { $0.kept[projectID] = names.isEmpty ? nil : names } }

    public enum ArrivalAliasKind: String, Codable, Sendable { case commonDirectory, worktree, submodule }
    public struct ArrivalAlias: Codable, Equatable, Sendable {
        public let kind: ArrivalAliasKind
        public let path: PortablePath
        /// Filesystem resource identity is local evidence only, never a travelling repo id.
        public let node: String
        public init(kind: ArrivalAliasKind, path: PortablePath, node: String) throws {
            try path.validate()
            guard path.anchor == .project, !node.isEmpty, !node.contains("\0") else { throw ArrivalRepositoryFailure.invalidMetadata }
            self.kind = kind; self.path = path; self.node = node
        }
    }
    public struct ArrivalAliasReceipt: Codable, Equatable, Sendable {
        public let repositoryId: String
        public let identity: String
        public let revision: String
        public let parents: [String]
        public let aliases: [ArrivalAlias]
        public init(repositoryId: String, identity: String, revision: String, parents: [String], aliases: [ArrivalAlias]) {
            self.repositoryId = repositoryId; self.identity = identity; self.revision = revision
            self.parents = parents; self.aliases = aliases
        }
    }

  struct ArrivalMove: Codable, Equatable {
    let repositoryId: String
    let receipt: String
    let resourceIdentity: String
  }

  /// Metadata stays in the retained Code ledger. Bytes belong to the shared range/keeper owners.
  struct ArrivalFileOriginal: Codable, Equatable, Sendable {
    let fingerprint: String
    let id: String
    let parents: [String]
    let deviceId: String
    let modifiedAt: Int64
    var published: ArrivalEntry?
    var retained: Bool
    var version: BackendArrivalProjects.Version {
      .init(id: id, parents: parents, deviceId: deviceId, modifiedAt: modifiedAt, published: published)
    }
  }
  struct ArrivalFileHistory: Codable, Equatable {
    var head: String
    var originals: [String: ArrivalFileOriginal]
  }

  /// Installed only inside the registered source owner's synchronous reservation. The tag carries
  /// observations, never authority: that owner holds the real file/account/grant gates throughout.
  struct ArrivalOriginalAccess: Sendable {
    let ledger: BackendCodeBackupLedger
    let subject: String
    let repositoryId: String
    let relativePath: String
    let resourceIdentity: String
    let fingerprint: String
    let deviceId: String
    let modifiedAt: Int64
    let check: @Sendable () throws -> Void
  }
  @TaskLocal static var arrivalOriginalAccess: ArrivalOriginalAccess?

  static func arrivalMemberKey(repositoryId: String, relativePath: String) throws -> String {
    try CloudArrivalWire.stableId(repositoryId)
    let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
    guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
      !relativePath.contains("\0"), !relativePath.contains("\\"), !relativePath.hasPrefix("/") else {
      throw ArrivalRepositoryFailure.unsafePath
    }
    // This is an address inside a registered repository, not the identity of a revision.
    return repositoryId + "\n" + relativePath
  }

  private static func arrivalAccess(repositoryId: String, relativePath: String) throws -> ArrivalOriginalAccess {
    _ = try arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    guard let access = arrivalOriginalAccess, access.repositoryId == repositoryId,
      access.relativePath == relativePath, !access.subject.isEmpty else { throw ArrivalRepositoryFailure.unavailable }
    try access.check()
    try CloudArrivalWire.uuid(access.deviceId)
    try CloudArrivalWire.integer(access.modifiedAt)
    return access
  }

  private static func arrivalRequireRepository(_ next: Saved, _ access: ArrivalOriginalAccess) throws {
    guard next.arrivalAliases.values.contains(where: { $0.repositoryId == access.repositoryId &&
      $0.aliases.contains(where: { $0.node == access.resourceIdentity }) }) else {
      throw ArrivalRepositoryFailure.invalidMetadata
    }
  }

  func arrivalBindOriginalSource(id: UUID,
    read: @escaping @Sendable (String, String, String) throws -> BackendArrivalProjects.Version) {
    lock.withLock { arrivalOriginalSource = (id, read) }
  }

  func arrivalUnbindOriginalSource(id: UUID) {
    lock.withLock { if arrivalOriginalSource?.id == id { arrivalOriginalSource = nil } }
  }

  public func arrivalOriginal(repositoryId: String, relativePath: String,
    fingerprint: String) throws -> BackendArrivalProjects.Version {
    if Self.arrivalOriginalAccess == nil {
      guard let read = lock.withLock({ arrivalOriginalSource?.read }) else { throw ArrivalRepositoryFailure.unavailable }
      return try read(repositoryId, relativePath, fingerprint)
    }
    let access = try Self.arrivalAccess(repositoryId: repositoryId, relativePath: relativePath)
    guard access.ledger === self else { throw ArrivalFailure.identityMismatch }
    try CloudArrivalWire.hash(fingerprint)
    guard fingerprint == access.fingerprint else { throw CloudFailure.checksumMismatch }
    let key = try Self.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    return try arrivalChange { next in
      try access.check()
      try Self.arrivalRequireRepository(next, access)
      var account = next.arrivalFiles[access.subject] ?? [:]
      var history = account[key]
      if let history {
        guard let head = history.originals[history.head] else { throw ArrivalRepositoryFailure.invalidMetadata }
        if head.fingerprint == fingerprint { return head.version }
        let matches = history.originals.values.filter { $0.fingerprint == fingerprint }
        // Equal bytes cannot choose between two authentic, independently authored originals.
        guard matches.count <= 1 else { throw CloudFailure.versionChanged }
        if let original = matches.first { return original.version }
        // An external edit can race first capture. Keep the observed original's authentic
        // metadata with retained=false; current bytes cannot recreate its lost material (D09).
      }
      let original = ArrivalFileOriginal(fingerprint: fingerprint, id: UUID().uuidString.lowercased(),
        parents: history.map { [$0.head] } ?? [], deviceId: access.deviceId,
        modifiedAt: access.modifiedAt, published: nil, retained: false)
      if history == nil { history = .init(head: original.id, originals: [:]) }
      history?.originals[original.id] = original
      history?.head = original.id
      account[key] = history
      next.arrivalFiles[access.subject] = account
      return original.version
    }
  }

  /// Called after G05 independently pinned the exact Entry bytes, and the same keeper retained
  /// its reference. Imported ids/parents/author/stamp are admitted intact, including competitors.
  func arrivalRememberOriginal(repositoryId: String, relativePath: String, entry: ArrivalEntry) throws {
    let access = try Self.arrivalAccess(repositoryId: repositoryId, relativePath: relativePath)
    guard access.ledger === self else { throw ArrivalFailure.identityMismatch }
    try entry.validate()
    guard entry.removed == nil, entry.kind == "code", entry.rawSha256 == access.fingerprint else {
      throw ArrivalRepositoryFailure.invalidMetadata
    }
    let key = try Self.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    try arrivalChange { next in
      try access.check()
      try Self.arrivalRequireRepository(next, access)
      var account = next.arrivalFiles[access.subject] ?? [:]
      var history = account[key] ?? .init(head: entry.versionId, originals: [:])
      let incoming = ArrivalFileOriginal(fingerprint: entry.rawSha256, id: entry.versionId,
        parents: entry.parents, deviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt,
        published: entry, retained: true)
      if let old = history.originals[entry.versionId] {
        guard old.fingerprint == incoming.fingerprint, old.id == incoming.id,
          old.parents == incoming.parents, old.deviceId == incoming.deviceId, old.modifiedAt == incoming.modifiedAt,
          old.published == nil || old.published == entry else { throw CloudFailure.versionChanged }
      }
      guard !entry.parents.contains(entry.versionId), Set(entry.parents).count == entry.parents.count else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
      history.originals[entry.versionId] = incoming
      // Parents may precede their bodies, but a newly supplied edge must never close a cycle.
      guard !entry.parents.contains(where: { Self.arrivalAncestor(entry.versionId, of: $0, in: history) }) else {
        throw ArrivalRepositoryFailure.invalidMetadata
      }
      if let head = history.originals[history.head], head.id != incoming.id {
        let incomingDescends = Self.arrivalAncestor(head.id, of: incoming.id, in: history)
        let headDescends = Self.arrivalAncestor(incoming.id, of: head.id, in: history)
        if incomingDescends || (!headDescends && Self.arrivalLater(incoming, than: head)) { history.head = incoming.id }
      } else { history.head = incoming.id }
      account[key] = history
      next.arrivalFiles[access.subject] = account
    }
  }

  private static func arrivalAncestor(_ ancestor: String, of descendant: String, in history: ArrivalFileHistory) -> Bool {
    var pending = history.originals[descendant]?.parents ?? []
    var seen: Set<String> = []
    while let id = pending.popLast() {
      if id == ancestor { return true }
      if seen.insert(id).inserted { pending += history.originals[id]?.parents ?? [] }
    }
    return false
  }

  private static func arrivalLater(_ lhs: ArrivalFileOriginal, than rhs: ArrivalFileOriginal) -> Bool {
    if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
    let incoming = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 0, originDeviceId: lhs.deviceId, versionId: lhs.id)
    let current = ArrivalGitRestoreWorkingVersion(modifiedNanoseconds: 0, originDeviceId: rhs.deviceId, versionId: rhs.id)
    return incoming.winsConcurrent(over: current)
  }

  func arrivalHasOriginal(subject: String, repositoryId: String, relativePath: String) throws -> Bool {
    let key = try Self.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    return try arrivalRead { $0.arrivalFiles[subject]?[key] != nil }
  }

  /// Actual keeper callers can distinguish a retained body from a pre-retention observation.
  /// No current-value reconstruction or empty body stands in for an unavailable original.
  func arrivalProvenance(subject: String, repositoryId: String, relativePath: String) throws -> [ArrivalFileOriginal] {
    let key = try Self.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    return try arrivalRead { next in
      guard let history = next.arrivalFiles[subject]?[key] else { return [] }
      return history.originals.values.sorted { $0.id < $1.id }
    }
  }

  func arrivalKnowsFingerprint(subject: String, repositoryId: String, relativePath: String, fingerprint: String) throws -> Bool {
    try CloudArrivalWire.hash(fingerprint)
    let key = try Self.arrivalMemberKey(repositoryId: repositoryId, relativePath: relativePath)
    return try arrivalRead { next in
      next.arrivalFiles[subject]?[key]?.originals.values.contains(where: { $0.fingerprint == fingerprint }) == true
    }
  }

  func arrivalMovedRepository(resourceIdentity: String) throws -> String? {
    try arrivalRead { next in
      guard let move = next.arrivalMoves[resourceIdentity],
        next.arrivalAliases[move.repositoryId]?.repositoryId == move.repositoryId else { return nil }
      return move.repositoryId
    }
  }

  public func arrivalAdoptMove(repositoryId: String, registryReceipt: String,
    resourceIdentity: String, registry: BackendPROJRegistry) throws {
    // The registry rereads its private durable move record under its own validity gate. Neither
    // a caller's path, a device number nor a receipt-shaped string establishes this relationship.
    try arrivalAdoptMove(repositoryId: repositoryId, registryReceipt: registryReceipt, resourceIdentity: resourceIdentity) {
      try registry.arrivalVerifyMoveReceipt(registryReceipt, repositoryId: repositoryId, resourceIdentity: resourceIdentity)
    }
  }

  // Test adapters inject a scratch durable verifier here; the production door above always
  // invokes the actual G01 registry. There is no production success/default verifier.
  func arrivalAdoptMove(repositoryId: String, registryReceipt: String, resourceIdentity: String,
    verify: () throws -> Void) throws {
    try CloudArrivalWire.stableId(repositoryId)
    guard !registryReceipt.isEmpty, !registryReceipt.contains("\0"), !resourceIdentity.isEmpty,
      !resourceIdentity.contains("\0") else { throw ArrivalRepositoryFailure.invalidMetadata }
    try arrivalChange { next in
      try verify()
      guard next.arrivalAliases[repositoryId]?.repositoryId == repositoryId,
        !next.arrivalAliases.values.contains(where: { $0.repositoryId != repositoryId &&
          $0.aliases.contains(where: { $0.node == resourceIdentity }) }) else { throw CloudFailure.versionChanged }
      let move = ArrivalMove(repositoryId: repositoryId, receipt: registryReceipt, resourceIdentity: resourceIdentity)
      if let old = next.arrivalMoves[resourceIdentity], old != move { throw CloudFailure.versionChanged }
      next.arrivalMoves[resourceIdentity] = move
    }
  }

    public func arrivalAliasRevision() throws -> String {
        try lock.withLock {
            guard !arrivalLoadFailed else { throw ArrivalRepositoryFailure.unavailable }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return CloudSecretsCrypto.hash(try encoder.encode(saved.arrivalAliases))
        }
    }

    public func arrivalAliases() throws -> [ArrivalAliasReceipt] {
        if file != nil { return try arrivalRead { $0.arrivalAliases.values.sorted { $0.identity < $1.identity } } }
        return try lock.withLock {
            guard !arrivalLoadFailed else { throw ArrivalRepositoryFailure.unavailable }
            return saved.arrivalAliases.values.sorted { $0.identity < $1.identity }
        }
    }

    /// First admission is random and durable once. A rename reuses the same node, while an
    /// import/explicit move supplies the accepted original receipt; a path never makes identity.
    public func arrivalAdmit(_ alias: ArrivalAlias, repositoryId: String? = nil,
        original: ArrivalAliasReceipt? = nil, expectedRevision: String? = nil) throws -> ArrivalAliasReceipt {
        try arrivalChange { next in
            let matching = next.arrivalAliases.values.filter { receipt in
                receipt.aliases.contains { $0.kind == alias.kind && $0.node == alias.node }
            }
            guard matching.count <= 1 else { throw ArrivalRepositoryFailure.invalidMetadata }
            let move = alias.kind == .commonDirectory ? next.arrivalMoves[alias.node] : nil
            let moved = move.flatMap { next.arrivalAliases[$0.repositoryId] }
            let registered = alias.kind == .commonDirectory ? (repositoryId ?? original?.repositoryId).flatMap { next.arrivalAliases[$0] } : nil
            let old = matching.first ?? moved ?? original.flatMap { next.arrivalAliases[$0.identity] } ?? registered
            if alias.kind == .commonDirectory, let base = old ?? original,
                !base.aliases.contains(where: { $0.kind == .commonDirectory && $0.node == alias.node }) {
                guard move?.repositoryId == base.repositoryId else { throw CloudFailure.versionChanged }
            }
            if let expectedRevision, old?.revision != expectedRevision { throw CloudFailure.versionChanged }
            if let original {
                try CloudArrivalWire.stableId(original.repositoryId)
                try CloudArrivalWire.stableId(original.identity)
                guard !original.revision.isEmpty, !original.aliases.isEmpty else { throw ArrivalRepositoryFailure.invalidMetadata }
                if let old, old.identity != original.identity || old.repositoryId != original.repositoryId {
                    throw ArrivalRepositoryFailure.invalidMetadata
                }
            }
            let repo = repositoryId ?? old?.repositoryId ?? original?.repositoryId ?? UUID().uuidString.lowercased()
            try CloudArrivalWire.stableId(repo)
            guard old == nil || old?.repositoryId == repo, original == nil || original?.repositoryId == repo else {
                throw ArrivalRepositoryFailure.invalidMetadata
            }
            let base = old ?? original
            if let old, old.aliases.contains(alias) { return old }
            var aliases = base?.aliases ?? []
            // A reused path with a different node is not proof that it is the same repository.
            guard !next.arrivalAliases.values.contains(where: { other in
                other.identity != base?.identity && other.aliases.contains { $0.kind == alias.kind && $0.path == alias.path }
            }) else { throw ArrivalRepositoryFailure.invalidMetadata }
            aliases.append(alias)
            let receipt = ArrivalAliasReceipt(repositoryId: repo,
                identity: base?.identity ?? (alias.kind == .commonDirectory ? repo : UUID().uuidString.lowercased()),
                revision: UUID().uuidString.lowercased(), parents: base.map { [$0.revision] } ?? [], aliases: aliases)
            if let base { next.arrivalAliasReceipts[base.identity + ":" + base.revision] = base }
            next.arrivalAliasReceipts[receipt.identity + ":" + receipt.revision] = receipt
            next.arrivalAliases[receipt.identity] = receipt
            return receipt
        }
    }

    /// An import adopts immutable identities/parents intact before adding this device's alias.
    public func arrivalImport(_ receipt: ArrivalAliasReceipt) throws {
        _ = try arrivalChange { next in
            try CloudArrivalWire.stableId(receipt.repositoryId)
            try CloudArrivalWire.stableId(receipt.identity)
            guard !receipt.aliases.isEmpty, !receipt.revision.isEmpty else { throw ArrivalRepositoryFailure.invalidMetadata }
            for alias in receipt.aliases {
                _ = try ArrivalAlias(kind: alias.kind, path: alias.path, node: alias.node)
            }
            if let original = next.arrivalAliasReceipts[receipt.identity + ":" + receipt.revision], original != receipt {
                throw CloudFailure.versionChanged
            }
            guard !next.arrivalAliases.values.contains(where: { other in
                other.identity != receipt.identity && other.aliases.contains { alias in
                    receipt.aliases.contains { $0.kind == alias.kind && $0.node == alias.node }
                }
            }) else { throw CloudFailure.versionChanged }
            next.arrivalAliasReceipts[receipt.identity + ":" + receipt.revision] = receipt
            if let old = next.arrivalAliases[receipt.identity] {
                guard old == receipt else { throw CloudFailure.versionChanged }
            } else { next.arrivalAliases[receipt.identity] = receipt }
            return receipt
        }
    }

    public func arrivalOriginalAlias(identity: String, revision: String) throws -> ArrivalAliasReceipt? {
        try lock.withLock {
            guard !arrivalLoadFailed else { throw ArrivalRepositoryFailure.unavailable }
            return saved.arrivalAliasReceipts[identity + ":" + revision]
        }
    }

    /// Called inside the final restore writer callback, after verified exclusive renames. Imported
    /// repository/worktree ids and snapshot parents survive intact; local nodes are measured here.
    public func arrivalRememberRestore(_ facts: CloudArrivalRepositoryFacts, destinations: [URL]) throws {
        guard destinations.count == max(1, facts.worktrees.count) else { throw ArrivalRepositoryFailure.invalidMetadata }
        var receipts: [ArrivalAliasReceipt] = []
        var commonIndex = 0
        if !facts.worktrees.isEmpty {
            var candidates: [Int] = []
            for index in destinations.indices {
                let directory = try BackendArrivalB2CodeOwners.openDirectory(destinations[index])
                defer { close(directory) }
                var info = stat()
                guard fstatat(directory, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0,
                    info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFREG else {
                    throw ArrivalRepositoryFailure.invalidMetadata
                }
                if info.st_mode & S_IFMT == S_IFDIR { candidates.append(index) }
            }
            guard candidates.count == 1, let selected = candidates.first else { throw ArrivalRepositoryFailure.invalidMetadata }
            commonIndex = selected
        }
        let common = facts.worktrees.isEmpty ? destinations[0] : destinations[commonIndex].appendingPathComponent(".git")
        let path = facts.worktrees.isEmpty ? facts.path : facts.worktrees[commonIndex].path
        let commonPath = facts.worktrees.isEmpty ? path : try PortablePath(anchor: path.anchor,
            projectId: path.projectId, rootId: path.rootId, segments: path.segments + [".git"])
        receipts.append(.init(repositoryId: facts.repoId, identity: facts.repoId, revision: facts.snapshotId,
            parents: facts.parents, aliases: [try .init(kind: .commonDirectory, path: commonPath,
                node: BackendArrivalB2CodeOwners.directoryIdentity(common))]))
        for (index, tree) in facts.worktrees.enumerated() {
            receipts.append(.init(repositoryId: facts.repoId, identity: tree.worktreeId, revision: facts.snapshotId,
                parents: facts.parents, aliases: [try .init(kind: .worktree, path: tree.path,
                    node: BackendArrivalB2CodeOwners.directoryIdentity(destinations[index]))]))
        }
        try arrivalChange { next in
            for receipt in receipts {
                try CloudArrivalWire.stableId(receipt.identity)
                try CloudArrivalWire.stableId(receipt.repositoryId)
                guard !next.arrivalAliases.values.contains(where: { other in
                    other.repositoryId != receipt.repositoryId && other.aliases.contains { alias in
                        receipt.aliases.contains { $0.kind == alias.kind && $0.node == alias.node }
                    }
                }) else { throw CloudFailure.versionChanged }
                let key = receipt.identity + ":" + receipt.revision
                if let original = next.arrivalAliasReceipts[key] {
                    guard original == receipt else { throw CloudFailure.versionChanged }
                    continue
                }
                if let prior = next.arrivalAliases[receipt.identity] {
                    guard prior.repositoryId == receipt.repositoryId else { throw CloudFailure.versionChanged }
                    next.arrivalAliasReceipts[prior.identity + ":" + prior.revision] = prior
                }
                next.arrivalAliasReceipts[key] = receipt
                let previous = next.arrivalAliases[receipt.identity]?.aliases ?? []
                let aliases = previous + receipt.aliases.filter { !previous.contains($0) }
                next.arrivalAliases[receipt.identity] = ArrivalAliasReceipt(repositoryId: receipt.repositoryId,
                    identity: receipt.identity, revision: receipt.revision, parents: receipt.parents, aliases: aliases)
            }
        }
    }

    private func arrivalChange<T>(_ edit: (inout Saved) throws -> T) throws -> T {
        try lock.withLock { try arrivalChangeLocked(edit) }
    }

    private func arrivalRead<T>(_ read: (Saved) throws -> T) throws -> T {
        try lock.withLock { try arrivalChangeLocked(write: false) { try read($0) } }
    }

    private func arrivalChangeLocked<T>(write: Bool = true, _ edit: (inout Saved) throws -> T) throws -> T {
        guard !arrivalLoadFailed, let file else { throw ArrivalRepositoryFailure.unavailable }
        // The ledger's owner lock is held through write, fsync and readback. No await here.
        let parent = file.deletingLastPathComponent()
        var directory = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw ArrivalRepositoryFailure.unavailable }
        defer { close(directory) }
        for part in ArrivalNativeSystemPath.path(parent.path).split(separator: "/").map(String.init) {
            let child = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { throw ArrivalRepositoryFailure.unsafePath }
            close(directory); directory = child
        }
        let lease = openat(directory, file.lastPathComponent + ".arrival-lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lease >= 0 else { throw ArrivalRepositoryFailure.unavailable }
        defer { close(lease) }
        guard flock(lease, LOCK_EX) == 0 else { throw ArrivalRepositoryFailure.unavailable }
        defer { flock(lease, LOCK_UN) }
        var next = saved
        let existing = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if existing >= 0 {
            defer { close(existing) }
            var info = stat()
            guard fstat(existing, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArrivalRepositoryFailure.unsafePath }
            let bytes = try FileHandle(fileDescriptor: existing, closeOnDealloc: false).readToEnd() ?? Data()
            next = try JSONDecoder().decode(Saved.self, from: bytes)
        } else if errno != ENOENT { throw ArrivalRepositoryFailure.unavailable }
        else if saved != Saved() { throw ArrivalRepositoryFailure.unavailable }
        let result = try edit(&next)
        if !write { saved = next; return result }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let bytes = try encoder.encode(next)
        let temporary = ".code-alias-" + UUID().uuidString.lowercased()
        let output = openat(directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw ArrivalRepositoryFailure.unavailable }
        defer { close(output); unlinkat(directory, temporary, 0) }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: false)
        try handle.write(contentsOf: bytes)
        guard fsync(output) == 0, lseek(output, 0, SEEK_SET) == 0,
            try handle.readToEnd() == bytes,
            renameat(directory, temporary, directory, file.lastPathComponent) == 0 else { throw ArrivalRepositoryFailure.unavailable }
        guard fsync(directory) == 0 else {
            arrivalLoadFailed = true
            throw ArrivalRepositoryFailure.unavailable
        }
        let committed = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard committed >= 0 else {
            arrivalLoadFailed = true
            throw ArrivalRepositoryFailure.unavailable
        }
        defer { close(committed) }
        do {
            var info = stat()
            guard fstat(committed, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                try FileHandle(fileDescriptor: committed, closeOnDealloc: false).readToEnd() == bytes else {
                throw ArrivalRepositoryFailure.unavailable
            }
        } catch {
            arrivalLoadFailed = true
            throw error
        }
        saved = next
        return result
    }

}
