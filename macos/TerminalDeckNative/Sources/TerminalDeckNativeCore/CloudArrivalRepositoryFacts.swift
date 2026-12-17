import Foundation

/// Sealed code-index payload. Local discovery URLs never cross this wire seam.
public struct CloudArrivalRepositoryFacts: Codable, Equatable, Sendable {
  public struct Remote: Codable, Equatable, Sendable {
    public let name: String
    public let url: String
    public let credentialRef: String?
    public let reachableAtCapture: Bool
  }
  public struct Reference: Codable, Equatable, Sendable {
    public let name: String
    public let oid: String
    public let symbolicTarget: String?
  }
  public struct Head: Codable, Equatable, Sendable {
    public let ref: String?
    public let oid: String?
    public init(ref: String?, oid: String?) { self.ref = ref; self.oid = oid }
  }
  public struct Stash: Codable, Equatable, Sendable {
    public let ordinal: Int
    public let oid: String
    public let message: String
    public let baseOid: String
    public let indexOid: String
    public let untrackedOid: String?
    public let at: Int64
  }
  public struct IndexEntry: Codable, Equatable, Sendable {
    public let path: String
    public let mode: String
    public let oid: String
    public let stage: Int
    /// Raw Git cache-entry flags, including extended flags (skip-worktree/intent-to-add).
    public let flags: UInt32
  }
  public struct WorkingFile: Codable, Equatable, Sendable {
    public let recordId: String
    public let path: PortablePath
    public let sha256: String
    public let bytes: Int64
    public let mode: UInt32
    public let modifiedNanoseconds: Int64
    public let symlinkTarget: String?
    public let tracked: Bool
    public let staged: Bool
    /// Raw content/mode differs from the index; source clean filters are never executed.
    public let unstaged: Bool
  }
  public struct Worktree: Codable, Equatable, Sendable {
    public let worktreeId: String
    public let path: PortablePath
    public let head: Head
    public let branch: String?
    public let localRefs: [Reference]
    public let indexEntries: [IndexEntry]
    public let workingFiles: [String]
    public let deletedPaths: [PortablePath]
    public let files: [WorkingFile]
    /// Captures index extensions/flags too, rather than treating ls-files alone as an exact index stamp.
    public let indexSha256: String?
  }
  public struct Submodule: Codable, Equatable, Sendable {
    public let path: PortablePath
    public let repoId: String
    public let oid: String
  }
  public struct LFS: Codable, Equatable, Sendable {
    public let oid: String
    public let size: Int64
    public let recordId: String
    public init(oid: String, size: Int64, recordId: String) { self.oid = oid; self.size = size; self.recordId = recordId }
  }
  public struct HistoryObject: Codable, Equatable, Sendable {
    public let bundleId: String
    public let prerequisites: [String]
    public let sha256: String
    public let full: Bool
    public init(bundleId: String, prerequisites: [String], sha256: String, full: Bool) {
      self.bundleId = bundleId; self.prerequisites = prerequisites; self.sha256 = sha256; self.full = full
    }
  }
  public let repoId: String
  public let projectId: String
  public let rootId: String
  public let path: PortablePath
  public let objectFormat: String
  public let remotes: [Remote]
  public let refs: [Reference]
  public let head: Head
  public let stashes: [Stash]
  public let worktrees: [Worktree]
  public let submodules: [Submodule]
  public let lfs: [LFS]
  public let historyObjects: [HistoryObject]
  /// L3b must include these roots even when no named ref reaches them (index blobs, detached heads, old stashes).
  public let requiredObjectIds: [String]
  public let snapshotId: String
  public let parents: [String]
  public let sourceStable: Bool

  /// L3b attaches verified sealed history without reconstructing or weakening discovery facts.
  public func withHistoryObjects(_ objects: [HistoryObject]) -> Self {
    .init(repoId: repoId, projectId: projectId, rootId: rootId, path: path, objectFormat: objectFormat,
          remotes: remotes, refs: refs, head: head, stashes: stashes, worktrees: worktrees, submodules: submodules,
          lfs: lfs, historyObjects: objects, requiredObjectIds: requiredObjectIds, snapshotId: snapshotId,
          parents: parents, sourceStable: sourceStable)
  }
}

public enum ArrivalRepositoryFailure: Error, Equatable, Sendable {
  case invalidMetadata, unavailable, changingSource, unsafePath
}

public struct ArrivalRepositoryCommandResult: Sendable {
  public let status: Int32
  public let bytes: Data
  public init(status: Int32, bytes: Data) { self.status = status; self.bytes = bytes }
}

/// All outside calls are injectable. Implementations must be read-only; no remote probes run implicitly.
public protocol ArrivalRepositoryGitPort: Sendable {
  func run(at root: URL, arguments: [String]) async throws -> ArrivalRepositoryCommandResult
}

public struct ArrivalRepositoryFileFact: Equatable, Sendable {
  public let sha256: String
  public let blobSHA1: String
  public let blobSHA256: String
  public let bytes: Int64
  public let mode: UInt32
  public let modifiedNanoseconds: Int64
  public let symlinkTarget: String?
  public init(sha256: String, blobSHA1: String, blobSHA256: String, bytes: Int64, mode: UInt32, modifiedNanoseconds: Int64, symlinkTarget: String? = nil) {
    self.sha256 = sha256; self.blobSHA1 = blobSHA1; self.blobSHA256 = blobSHA256
    self.bytes = bytes; self.mode = mode
    self.modifiedNanoseconds = modifiedNanoseconds; self.symlinkTarget = symlinkTarget
  }
}

public protocol ArrivalRepositoryFilePort: Sendable {
  /// Repository candidate roots, including nested repositories; must not descend into .git or follow symlinks.
  func repositoryCandidates(in root: URL) async throws -> [URL]
  /// nil means absent, errors mean unreadable; these must never be conflated.
  func fact(at path: URL) async throws -> ArrivalRepositoryFileFact?
  /// All locally held LFS payloads, including ones no longer named by the current index.
  func lfsObjects(in commonGitDirectory: URL) async throws -> [CloudArrivalRepositoryFacts.LFS]
}

public struct ArrivalRepositoryPorts: Sendable {
  public let git: any ArrivalRepositoryGitPort
  public let files: any ArrivalRepositoryFilePort
  public let exportPath: @Sendable (URL) async throws -> PortablePath
  /// Folder owner supplies persistent identities and aliases repository roots/common dirs/submodules; never derive them from a source user name.
  public let identity: @Sendable (URL) async throws -> String
  /// Receives the exact credential-bearing URL for lossless sealed storage; returns a shelf reference. Never log its argument.
  public let credentialRef: @Sendable (String) async throws -> String
  /// Injected evidence only. Discovery itself never contacts a remote or runs its credential helper.
  public let remoteReachable: @Sendable (String, String) async throws -> Bool
  public init(git: any ArrivalRepositoryGitPort, files: any ArrivalRepositoryFilePort,
              exportPath: @escaping @Sendable (URL) async throws -> PortablePath,
              identity: @escaping @Sendable (URL) async throws -> String,
              credentialRef: @escaping @Sendable (String) async throws -> String,
              remoteReachable: @escaping @Sendable (String, String) async throws -> Bool = { _, _ in false }) {
    self.git = git; self.files = files; self.exportPath = exportPath; self.identity = identity
    self.credentialRef = credentialRef; self.remoteReachable = remoteReachable
  }
}

/// Local-only handle; intentionally not Codable and never placed in an index.
public struct ArrivalRepositoryDiscovery: Sendable {
  public let commonGitDirectory: URL
  public let worktrees: [URL]
  public init(commonGitDirectory: URL, worktrees: [URL]) { self.commonGitDirectory = commonGitDirectory; self.worktrees = worktrees }
}

// Byte counters share the v2 decimal codec; raw filesystem stamps retain nanosecond precision as text.
extension CloudArrivalRepositoryFacts.WorkingFile {
  private enum CodingKeys: String, CodingKey {
    case recordId, path, sha256, bytes, mode, modifiedNanoseconds, symlinkTarget, tracked, staged, unstaged
  }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let stamp = try c.decode(String.self, forKey: .modifiedNanoseconds)
    guard let nanoseconds = Int64(stamp), String(nanoseconds) == stamp else { throw ArrivalRepositoryFailure.invalidMetadata }
    self.init(recordId: try c.decode(String.self, forKey: .recordId), path: try c.decode(PortablePath.self, forKey: .path),
              sha256: try c.decode(String.self, forKey: .sha256), bytes: try c.decode(ArrivalCounter.self, forKey: .bytes).value,
              mode: try c.decode(UInt32.self, forKey: .mode), modifiedNanoseconds: nanoseconds,
              symlinkTarget: try c.decodeIfPresent(String.self, forKey: .symlinkTarget), tracked: try c.decode(Bool.self, forKey: .tracked),
              staged: try c.decode(Bool.self, forKey: .staged), unstaged: try c.decode(Bool.self, forKey: .unstaged))
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(recordId, forKey: .recordId); try c.encode(path, forKey: .path); try c.encode(sha256, forKey: .sha256)
    try c.encode(ArrivalCounter(bytes), forKey: .bytes); try c.encode(mode, forKey: .mode)
    try c.encode(String(modifiedNanoseconds), forKey: .modifiedNanoseconds)
    try c.encodeIfPresent(symlinkTarget, forKey: .symlinkTarget); try c.encode(tracked, forKey: .tracked)
    try c.encode(staged, forKey: .staged); try c.encode(unstaged, forKey: .unstaged)
  }
}

extension CloudArrivalRepositoryFacts.LFS {
  private enum CodingKeys: String, CodingKey { case oid, size, recordId }
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init(oid: try c.decode(String.self, forKey: .oid), size: try c.decode(ArrivalCounter.self, forKey: .size).value,
              recordId: try c.decode(String.self, forKey: .recordId))
  }
  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(oid, forKey: .oid); try c.encode(ArrivalCounter(size), forKey: .size); try c.encode(recordId, forKey: .recordId)
  }
}
