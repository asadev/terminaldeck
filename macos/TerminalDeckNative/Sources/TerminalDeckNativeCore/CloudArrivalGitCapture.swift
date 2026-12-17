import Foundation
import CryptoKit
import Darwin

public enum ArrivalGitCaptureFailure: Error, Equatable, Sendable {
  case invalidFacts, missingLFS, changingSource, invalidSeal
}

/// Evidence comes from the authenticated history owner, never a remote-tracking ref alone.
public struct ArrivalGitCaptureBase: Sendable {
  public let remoteName: String
  public let prerequisites: [String]
  public init(remoteName: String, prerequisites: [String]) {
    self.remoteName = remoteName
    self.prerequisites = prerequisites
  }
}

public protocol ArrivalGitCaptureGitPort: Sendable {
  /// Roots include detached heads, all stash reflog entries and index-only blobs.
  func pack(at root: URL, roots: [String], prerequisites: [String], output: URL) async throws
  /// Every historical/index LFS pointer, not just the currently smudged worktree.
  func lfsPointers(at root: URL, roots: [String]) async throws -> [CloudArrivalRepositoryFacts.LFS]
}

public struct ArrivalGitCaptureFile: Codable, Equatable, Sendable {
  public enum Role: String, Codable, Sendable { case history, workingFile, lfs }
  public let entryId: String
  public let versionId: String
  public let role: Role
  public let bytes: ArrivalCounter
  public let sha256: String
  public let prerequisites: [String]
  public let full: Bool
  public let storageClass: CloudStorageClass
  /// Ordered by logical file offset. Each slice is independently sealed by the existing bundle codec.
  public let slices: [ArrivalSlice]
  /// Present for working files admitted by the retained original owner. Old manifests keep their
  /// existing wire shape; absence is legacy/unknown provenance, never reconstructed ancestry.
  public let original: ArrivalRepositoryCaptureAuthority.Original?

  public init(entryId: String, versionId: String, role: Role, bytes: ArrivalCounter, sha256: String,
    prerequisites: [String], full: Bool, storageClass: CloudStorageClass, slices: [ArrivalSlice],
    original: ArrivalRepositoryCaptureAuthority.Original? = nil) {
    self.entryId = entryId
    self.versionId = versionId
    self.role = role
    self.bytes = bytes
    self.sha256 = sha256
    self.prerequisites = prerequisites
    self.full = full
    self.storageClass = storageClass
    self.slices = slices
    self.original = original
  }
}

extension ArrivalGitCaptureFile {
  private enum CodingKeys: String, CodingKey {
    case entryId, versionId, role, bytes, sha256, prerequisites, full, storageClass, slices, original
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let original = try c.decodeIfPresent(ArrivalRepositoryCaptureAuthority.Original.self, forKey: .original)
    let entryId = try c.decode(String.self, forKey: .entryId)
    let versionId = try c.decode(String.self, forKey: .versionId)
    let role = try c.decode(Role.self, forKey: .role)
    if let original {
      try original.validate()
      guard role == .workingFile, original.recordId == entryId, original.versionId == versionId else {
        throw ArrivalGitCaptureFailure.invalidFacts
      }
    }
    self.init(entryId: entryId, versionId: versionId, role: role,
      bytes: try c.decode(ArrivalCounter.self, forKey: .bytes), sha256: try c.decode(String.self, forKey: .sha256),
      prerequisites: try c.decode([String].self, forKey: .prerequisites), full: try c.decode(Bool.self, forKey: .full),
      storageClass: try c.decode(CloudStorageClass.self, forKey: .storageClass),
      slices: try c.decode([ArrivalSlice].self, forKey: .slices), original: original)
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(entryId, forKey: .entryId)
    try c.encode(versionId, forKey: .versionId)
    try c.encode(role, forKey: .role)
    try c.encode(bytes, forKey: .bytes)
    try c.encode(sha256, forKey: .sha256)
    try c.encode(prerequisites, forKey: .prerequisites)
    try c.encode(full, forKey: .full)
    try c.encode(storageClass, forKey: .storageClass)
    try c.encode(slices, forKey: .slices)
    try c.encodeIfPresent(original, forKey: .original)
  }
}

public struct ArrivalGitCaptureResult: Codable, Equatable, Sendable {
  public let facts: CloudArrivalRepositoryFacts
  /// Authoritative reconstruction manifest: concatenate each file's ordered slices, verify its hash,
  /// then import the assembled pack. facts.historyObjects is membership, not one pack per slice.
  /// The code-index owner publishes both fields together, only after capture succeeds.
  public let files: [ArrivalGitCaptureFile]
}

public struct ArrivalGitCapturePorts: Sendable {
  public typealias Seal = @Sendable (_ entryId: String, _ versionId: String, _ bytes: ArrivalCounter,
    _ read: CloudArrivalBundle.Read) async throws -> [ArrivalSlice]
  public let authority: ArrivalRepositoryCaptureAuthority?
  public let repository: ArrivalRepositoryPorts
  public let git: any ArrivalGitCaptureGitPort
  /// Must seal as .secrets and durably journal/send before returning. No plaintext URL crosses this port.
  public let seal: Seal
  public let incrementalBase: @Sendable (CloudArrivalRepositoryFacts) async throws -> ArrivalGitCaptureBase?
  public init(repository: ArrivalRepositoryPorts, git: any ArrivalGitCaptureGitPort, seal: @escaping Seal,
    incrementalBase: @escaping @Sendable (CloudArrivalRepositoryFacts) async throws -> ArrivalGitCaptureBase? = { _ in nil },
    authority: ArrivalRepositoryCaptureAuthority? = nil) {
    self.authority = authority
    self.repository = repository
    self.git = git
    self.seal = seal
    self.incrementalBase = incrementalBase
  }
}

public enum CloudArrivalGitCapture {
  /// No IO, remote probe, key access or source mutation until explicitly called by the composing owner.
  /// Only an actually changing source is retried. Failed attempts never return a publishable index.
  public static func capture(_ discovery: ArrivalRepositoryDiscovery, projectId: String, rootId: String,
    snapshotId: String, parents: [String] = [], package: URL, maximumAttempts: Int = 3,
    ports: ArrivalGitCapturePorts) async throws -> ArrivalGitCaptureResult {
    guard maximumAttempts > 0, package.isFileURL, discovery.commonGitDirectory.isFileURL,
      !discovery.worktrees.isEmpty, discovery.worktrees.allSatisfy(\.isFileURL) else {
      throw ArrivalGitCaptureFailure.invalidFacts
    }
    guard let authority = ports.authority ?? ArrivalRepositoryCaptureAuthority.current else {
      throw ArrivalRepositoryFailure.unavailable
    }
    try authority.check()
    let root = discovery.commonGitDirectory
    try completeHistory(at: root)
    let parent = try ArrivalNativeSystemPath.directory(package.deletingLastPathComponent().path)
    for url in discovery.worktrees + [discovery.commonGitDirectory] {
      let source = try ArrivalNativeSystemPath.directory(url.path)
      guard try !parent.isWithin(source) else { throw CloudBackupError.unsafePath }
    }
    _ = try parent.createDirectory(package.lastPathComponent)
    for attempt in 0..<maximumAttempts {
      try Task.checkCancellation()
      do {
        return try await ArrivalRepositoryScanTask.withOwnedScope(authority: authority) {
          let output = try ArrivalNativeSystemPath.directory(package.path)
          let before = try await CloudArrivalRepository.captureFacts(discovery, projectId: projectId, rootId: rootId,
            snapshotId: snapshotId, parents: parents, ports: ports.repository, authority: authority)
          guard before.sourceStable else { throw ArrivalGitCaptureFailure.invalidFacts }
          let roots = try objectRoots(before)
          var files: [ArrivalGitCaptureFile] = []
          // A remote can disappear tomorrow. Always retain a self-contained sealed full pack as well.
          // Incremental packs are an acceleration hint, never the only copy of a remote's prerequisites.
          if let base = try await ports.incrementalBase(before), !base.prerequisites.isEmpty,
            before.remotes.contains(where: { $0.name == base.remoteName && $0.reachableAtCapture && durableRemote($0.url) }) {
            let prerequisites = Array(Set(base.prerequisites)).sorted()
            guard prerequisites.allSatisfy({ oid($0, before.objectFormat) }) else { throw ArrivalGitCaptureFailure.invalidFacts }
            do {
              let file = try await history(root: root, roots: roots, prerequisites: prerequisites, full: false,
                id: before.repoId, version: snapshotId, output: output, package: package, ports: ports)
              files.append(file)
            } catch CloudBackupError.incomplete {
              // A stale/missing local prerequisite is not a reason to strand a full recovery capture.
            }
          }
          files.append(try await history(root: root, roots: roots, prerequisites: [], full: true,
            id: before.repoId, version: snapshotId, output: output, package: package, ports: ports))
          var lfs = Dictionary(grouping: before.lfs, by: \.oid)
          for pointer in try await ports.git.lfsPointers(at: root, roots: roots) { lfs[pointer.oid, default: []].append(pointer) }
          for id in lfs.keys.sorted() {
            guard let records = lfs[id], let first = records.first, records.allSatisfy({ $0.size == first.size }),
              id.count == 64, oid(id, "sha256"), first.size >= 0 else { throw ArrivalGitCaptureFailure.invalidFacts }
            let path = discovery.commonGitDirectory.appendingPathComponent("lfs/objects/" + String(id.prefix(2)) + "/" + String(id.dropFirst(2).prefix(2)) + "/" + id)
            guard let fact = try await ports.repository.files.fact(at: path) else { throw ArrivalGitCaptureFailure.missingLFS }
            guard fact.sha256 == id, fact.bytes == first.size, fact.symlinkTarget == nil else { throw ArrivalGitCaptureFailure.missingLFS }
            files.append(try await emit(path: path, entryId: first.recordId, role: .lfs, expectedBytes: first.size,
              expectedHash: id, prerequisites: [], full: true, version: snapshotId, ports: ports))
          }
          for tree in before.worktrees {
            var localRoot: URL?
            for candidate in discovery.worktrees {
              if try await ports.repository.exportPath(candidate) == tree.path { localRoot = candidate; break }
            }
            guard let localRoot else { throw ArrivalGitCaptureFailure.changingSource }
            for file in tree.files {
              let relative = try suffix(file.path, under: tree.path)
              let path = relative.reduce(localRoot) { $0.appendingPathComponent($1) }
              let member = ArrivalRepositoryCaptureAuthority.Member(repositoryId: before.repoId,
                worktreeId: tree.worktreeId, path: file.path, relativePath: relative.joined(separator: "/"), localURL: path)
              let expected: ArrivalRepositoryCaptureAuthority.Original?
              switch try authority.selection(member) {
              case .required(let value): expected = value
              case .excluded, .madeHere: throw CloudBackupError.changedDuringRead
              }
              let access = try authority.access(member: member, original: expected, fingerprint: file.sha256)
              let observed = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(access) {
                try await ports.repository.files.fact(at: path)
              }
              guard let fact = observed, fact.sha256 == file.sha256, fact.bytes == file.bytes,
                fact.mode == file.mode, fact.modifiedNanoseconds == file.modifiedNanoseconds,
                fact.symlinkTarget == file.symlinkTarget else { throw CloudBackupError.changedDuringRead }
              let original = try authority.original(member, fact)
              guard original.recordId == file.recordId else { throw CloudBackupError.changedDuringRead }
              let admitted = try authority.access(member: member, original: original, fingerprint: file.sha256)
              try admitted.withRead {}
              if let target = file.symlinkTarget {
                // Keep even escaping links as inert bytes; no source symlink is followed.
                let data = Data(target.utf8)
                guard Int64(data.count) == file.bytes, hash(data) == file.sha256 else { throw ArrivalGitCaptureFailure.changingSource }
                files.append(try await emitBytes(data, path: path, original: original, access: admitted, ports: ports))
              } else {
                files.append(try await emit(path: path, entryId: original.recordId, role: .workingFile,
                  expectedBytes: file.bytes, expectedHash: file.sha256, prerequisites: [], full: true,
                  version: original.versionId, original: original, access: admitted, ports: ports))
              }
            }
          }
          try completeHistory(at: root)
          let after = try await CloudArrivalRepository.captureFacts(discovery, projectId: projectId, rootId: rootId,
            snapshotId: snapshotId, parents: parents, ports: ports.repository, authority: authority)
          guard before == after else { throw ArrivalGitCaptureFailure.changingSource }
          let historyObjects = files.filter { $0.role == .history }.flatMap { file in
            file.slices.map { CloudArrivalRepositoryFacts.HistoryObject(bundleId: $0.bundleId,
              prerequisites: file.prerequisites, sha256: file.sha256, full: file.full) }
          }
          // Historical pointers are added to the explicit inventory, including ones absent from the index.
          let attached = before.withHistoryObjects(historyObjects)
          let complete = CloudArrivalRepositoryFacts(repoId: attached.repoId, projectId: attached.projectId, rootId: attached.rootId,
            path: attached.path, objectFormat: attached.objectFormat, remotes: attached.remotes, refs: attached.refs, head: attached.head,
            stashes: attached.stashes, worktrees: attached.worktrees, submodules: attached.submodules,
            lfs: lfs.keys.sorted().compactMap { lfs[$0]?.first }, historyObjects: attached.historyObjects,
            requiredObjectIds: attached.requiredObjectIds, snapshotId: attached.snapshotId, parents: attached.parents, sourceStable: true)
          // A mark or original can change while a later file seals. Recheck every admitted member
          // under that same owner's reservation before returning a publishable manifest.
          for tree in before.worktrees {
            let root = try await localRoot(for: tree.path, in: discovery, ports: ports.repository)
            for file in tree.files {
              guard let payload = files.first(where: { $0.role == .workingFile && $0.entryId == file.recordId }),
                let original = payload.original, original.versionId == payload.versionId else {
                throw ArrivalGitCaptureFailure.invalidFacts
              }
              let relative = try suffix(file.path, under: tree.path)
              let member = ArrivalRepositoryCaptureAuthority.Member(repositoryId: before.repoId,
                worktreeId: tree.worktreeId, path: file.path, relativePath: relative.joined(separator: "/"),
                localURL: relative.reduce(root) { $0.appendingPathComponent($1) })
              try authority.access(member: member, original: original, fingerprint: file.sha256).withRead {}
            }
          }
          try authority.check()
          guard fsync(output.fd) == 0 else { throw CloudBackupError.unavailable }
          try authority.check()
          return .init(facts: complete, files: files)
        }
      } catch ArrivalGitCaptureFailure.changingSource {
        if attempt + 1 == maximumAttempts { throw ArrivalGitCaptureFailure.changingSource }
      } catch ArrivalRepositoryFailure.changingSource {
        if attempt + 1 == maximumAttempts { throw ArrivalGitCaptureFailure.changingSource }
      } catch CloudBackupError.changedDuringRead {
        if attempt + 1 == maximumAttempts { throw ArrivalGitCaptureFailure.changingSource }
      }
    }
    throw ArrivalGitCaptureFailure.changingSource
  }

  private static func localRoot(for portable: PortablePath, in discovery: ArrivalRepositoryDiscovery,
    ports: ArrivalRepositoryPorts) async throws -> URL {
    for root in discovery.worktrees {
      if try await ports.exportPath(root) == portable { return root }
    }
    throw ArrivalGitCaptureFailure.changingSource
  }

  private static func completeHistory(at common: URL) throws {
    let directory = try ArrivalNativeSystemPath.directory(common.path)
    // A shallow boundary or graft can truncate traversal while Git still exits successfully.
    // Until those metadata have a restore representation, leave this snapshot Waiting, never full.
    guard try directory.infoIfPresent("shallow") == nil else { throw CloudBackupError.incomplete }
    if try directory.infoIfPresent("info") != nil {
      guard try directory.directory("info").infoIfPresent("grafts") == nil else { throw CloudBackupError.incomplete }
    }
  }

  private static func history(root: URL, roots: [String], prerequisites: [String], full: Bool, id: String, version: String,
    output: CloudBackupDirectory, package: URL, ports: ArrivalGitCapturePorts) async throws -> ArrivalGitCaptureFile {
    let name = UUID().uuidString + ".pack"
    let path = package.appendingPathComponent(name)
    defer { unlinkat(output.fd, name, 0) }
    try await ports.git.pack(at: root, roots: roots, prerequisites: prerequisites, output: path)
    let fact = try await ArrivalRepositoryNativeFiles().fact(at: path)
    guard let fact, fact.symlinkTarget == nil else { throw CloudBackupError.incomplete }
    return try await emit(path: path, entryId: "git-history-" + id + (full ? "-full" : "-increment"), role: .history,
      expectedBytes: fact.bytes, expectedHash: fact.sha256, prerequisites: prerequisites, full: full, version: version, ports: ports)
  }

  private static func emit(path: URL, entryId: String, role: ArrivalGitCaptureFile.Role, expectedBytes: Int64,
    expectedHash: String, prerequisites: [String], full: Bool, version: String,
    original: ArrivalRepositoryCaptureAuthority.Original? = nil,
    access: ArrivalRepositoryCaptureAuthority.Access? = nil, ports: ArrivalGitCapturePorts) async throws -> ArrivalGitCaptureFile {
    try CloudArrivalWire.uuid(version)
    let reader = try CaptureReader(path: path, expectedBytes: expectedBytes, expectedHash: expectedHash, access: access)
    try access?.withRead {}
    let bytes = try ArrivalCounter(expectedBytes)
    let slices = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(access) {
      try await ports.seal(entryId, version, bytes, { try await reader.read(offset: $0, maximum: $1) })
    }
    try await reader.finish()
    try validate(slices, length: expectedBytes)
    return .init(entryId: entryId, versionId: version, role: role, bytes: bytes, sha256: expectedHash,
      prerequisites: prerequisites, full: full, storageClass: .secrets, slices: slices, original: original)
  }

  private static func emitBytes(_ data: Data, path: URL, original: ArrivalRepositoryCaptureAuthority.Original,
    access: ArrivalRepositoryCaptureAuthority.Access, ports: ArrivalGitCapturePorts) async throws -> ArrivalGitCaptureFile {
    let bytes = try ArrivalCounter(Int64(data.count))
    try access.checkSource(path)
    try access.withRead { try validateLink(path, target: data) }
    let slices = try await ArrivalRepositoryCaptureAuthority.Access.$current.withValue(access) {
      try await ports.seal(original.recordId, original.versionId, bytes, { offset, maximum in
        try access.withRead {
          guard offset >= 0, offset <= Int64(data.count), maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes else {
            throw ArrivalGitCaptureFailure.invalidSeal
          }
          try validateLink(path, target: data)
          let start = Int(offset)
          return data.subdata(in: start..<start + min(maximum, data.count - start))
        }
      })
    }
    try access.withRead { try validateLink(path, target: data) }
    try validate(slices, length: Int64(data.count))
    return .init(entryId: original.recordId, versionId: original.versionId, role: .workingFile, bytes: bytes,
      sha256: hash(data), prerequisites: [], full: true, storageClass: .secrets, slices: slices, original: original)
  }

  private static func validateLink(_ path: URL, target: Data) throws {
    let parent = try ArrivalNativeSystemPath.directory(path.deletingLastPathComponent().path)
    let info = try parent.info(path.lastPathComponent)
    guard info.st_mode & S_IFMT == S_IFLNK else { throw CloudBackupError.changedDuringRead }
    var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
    let count = readlinkat(parent.fd, path.lastPathComponent, &buffer, buffer.count)
    guard count >= 0, count < buffer.count, Data(buffer.prefix(count)) == target else { throw CloudBackupError.changedDuringRead }
  }

  private static func validate(_ slices: [ArrivalSlice], length: Int64) throws {
    var count: Int64 = 0
    for slice in slices {
      try CloudArrivalWire.uuid(slice.bundleId)
      guard slice.partNumber > 0, slice.offset.value == 0, slice.length.value > 0,
        slice.length.value <= Int64(CloudArrivalBundle.maximumFileSliceBytes),
        count <= length - slice.length.value, oid(slice.sha256, "sha256") else { throw ArrivalGitCaptureFailure.invalidSeal }
      count += slice.length.value
    }
    guard count == length else { throw ArrivalGitCaptureFailure.invalidSeal }
  }

  private static func objectRoots(_ facts: CloudArrivalRepositoryFacts) throws -> [String] {
    var ids = Set(facts.requiredObjectIds)
    ids.formUnion(facts.refs.map(\.oid))
    if let head = facts.head.oid { ids.insert(head) }
    for stash in facts.stashes {
      ids.formUnion([stash.oid, stash.baseOid, stash.indexOid])
      if let untracked = stash.untrackedOid { ids.insert(untracked) }
    }
    for tree in facts.worktrees {
      if let head = tree.head.oid { ids.insert(head) }
      ids.formUnion(tree.localRefs.map(\.oid))
      for entry in tree.indexEntries where entry.mode != "160000" && !entry.oid.allSatisfy({ $0 == "0" }) { ids.insert(entry.oid) }
    }
    guard ids.allSatisfy({ oid($0, facts.objectFormat) }) else { throw ArrivalGitCaptureFailure.invalidFacts }
    return ids.sorted()
  }
  private static func suffix(_ child: PortablePath, under root: PortablePath) throws -> [String] {
    guard child.anchor == root.anchor, child.projectId == root.projectId, child.rootId == root.rootId,
      child.segments.starts(with: root.segments), child.segments.count > root.segments.count else { throw CloudBackupError.unsafePath }
    let parts = Array(child.segments.dropFirst(root.segments.count))
    for part in parts { _ = try CloudBackupPaths.components(part); guard !part.contains("/") else { throw CloudBackupError.unsafePath } }
    return parts
  }
  private static func durableRemote(_ value: String) -> Bool {
    // file://, relative/absolute disk paths and LAN PC hosts never become prerequisites.
    let host: String?
    if value.contains("://") {
      guard let url = URLComponents(string: value), ["https", "ssh"].contains(url.scheme?.lowercased() ?? "") else { return false }
      host = url.host
    } else if let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/") {
      host = value[..<colon].split(separator: "@").last.map(String.init)
    } else { return false }
    guard let host = host?.lowercased(), host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
      !host.hasSuffix(".lan"), !host.hasSuffix(".internal"), !host.contains(":"),
      !host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return false }
    return true
  }
  fileprivate static func oid(_ value: String, _ format: String) -> Bool {
    value.count == (format == "sha256" ? 64 : 40) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

/// Pins the file descriptor and checks both its identity and bytes. A sealer cannot skip a prefix,
/// reread mutable plaintext or ask for an unbounded allocation.
private actor CaptureReader {
  private let fd: Int32
  private let parent: CloudBackupDirectory
  private let name: String
  private let before: String
  private let expectedBytes: Int64
  private let expectedHash: String
  private let access: ArrivalRepositoryCaptureAuthority.Access?
  private var offset: Int64 = 0
  private var digest = SHA256()

  init(path: URL, expectedBytes: Int64, expectedHash: String,
    access: ArrivalRepositoryCaptureAuthority.Access?) throws {
    try access?.checkSource(path)
    let parent = try ArrivalNativeSystemPath.directory(path.deletingLastPathComponent().path)
    let name = path.lastPathComponent
    var opened: Int32 = -1
    do {
      try Self.authorized(access) { opened = try parent.file(name) }
    } catch {
      if opened >= 0 { close(opened) }
      throw error
    }
    do {
      var info = stat()
      guard fstat(opened, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        Int64(info.st_size) == expectedBytes else { throw CloudBackupError.changedDuringRead }
      fd = opened
      self.parent = parent
      self.name = name
      before = CloudBackupDirectory.fingerprint(info)
      self.expectedBytes = expectedBytes
      self.expectedHash = expectedHash
      self.access = access
    } catch { close(opened); throw error }
  }
  deinit { close(fd) }

  private static func authorized<T>(_ access: ArrivalRepositoryCaptureAuthority.Access?,
    _ operation: () throws -> T) throws -> T {
    if let access { return try access.withRead(operation) }
    try Task.checkCancellation()
    return try operation()
  }

  private func unchanged() throws {
    var info = stat()
    guard fstat(fd, &info) == 0, CloudBackupDirectory.fingerprint(info) == before,
      try CloudBackupDirectory.fingerprint(parent.info(name)) == before else { throw CloudBackupError.changedDuringRead }
  }

  func read(offset requested: Int64, maximum: Int) throws -> Data {
    guard requested == offset, maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes else { throw ArrivalGitCaptureFailure.invalidSeal }
    let bytes = try Self.authorized(access) {
      try unchanged()
      let bytes = try CloudBackupDirectory.readChunk(fd, maximum: min(maximum, Int(expectedBytes - offset)))
      guard !bytes.isEmpty || offset == expectedBytes else { throw CloudBackupError.changedDuringRead }
      try unchanged()
      return bytes
    }
    digest.update(data: bytes)
    offset += Int64(bytes.count)
    return bytes
  }

  func finish() throws {
    try Self.authorized(access) {
      guard offset == expectedBytes else { throw ArrivalGitCaptureFailure.invalidSeal }
      try unchanged()
      guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expectedHash else { throw CloudBackupError.changedDuringRead }
    }
  }
}

/// Native streaming Git, using the same descriptor-relative filesystem and isolated process primitives
/// as legacy capture. No source configs, refs, index or remotes are written and no network is allowed.
public struct ArrivalGitCaptureNativeGit: ArrivalGitCaptureGitPort {
  private let scratch: URL
  public init(scratch: URL) { self.scratch = scratch }
  public func pack(at root: URL, roots: [String], prerequisites: [String], output: URL) async throws {
    guard (roots + prerequisites).allSatisfy({ CloudArrivalGitCapture.oid($0, $0.count == 64 ? "sha256" : "sha1") }) else { throw ArrivalGitCaptureFailure.invalidFacts }
    let input = Data((roots.map { $0 + "\n" } + prerequisites.map { "^" + $0 + "\n" }).joined().utf8)
    try await CloudBackupGit.stream(ArrivalNativeSystemPath.url(root), ["pack-objects", "--stdout", "--revs", "--no-reuse-delta", "--no-reuse-object",
      "--no-use-bitmap-index", "--compression=1"], input: input, output: ArrivalNativeSystemPath.url(output), control: ArrivalNativeSystemPath.url(scratch))
  }
  public func lfsPointers(at root: URL, roots: [String]) async throws -> [CloudArrivalRepositoryFacts.LFS] {
    guard roots.allSatisfy({ CloudArrivalGitCapture.oid($0, $0.count == 64 ? "sha256" : "sha1") }) else { throw ArrivalGitCaptureFailure.invalidFacts }
    let folder = try ArrivalNativeSystemPath.directory(scratch.path)
    let name = UUID().uuidString
    let path = scratch.appendingPathComponent(name)
    defer { unlinkat(folder.fd, name, 0) }
    try await CloudBackupGit.stream(ArrivalNativeSystemPath.url(root), ["rev-list", "--objects", "--no-object-names", "--stdin"],
      input: Data(roots.map { $0 + "\n" }.joined().utf8), output: ArrivalNativeSystemPath.url(path), control: ArrivalNativeSystemPath.url(scratch))
    // Batch-check consumes a file rather than building argv or collecting history bytes in memory.
    let checked = name + ".checked"
    defer { unlinkat(folder.fd, checked, 0) }
    try await batchCheck(root: root, input: path, output: scratch.appendingPathComponent(checked))
    let smallName = name + ".small"
    defer { unlinkat(folder.fd, smallName, 0) }
    let smallFD = openat(folder.fd, smallName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard smallFD >= 0 else { throw CloudBackupError.unavailable }
    defer { close(smallFD) }
    let fd = try folder.file(checked)
    defer { close(fd) }
    let metadata = GitCaptureMetadataReader(fd: fd)
    while let line = try metadata.line() {
      try Task.checkCancellation()
      let fields = String(decoding: line, as: UTF8.self).split(separator: " ").map(String.init)
      guard fields.count == 3, let size = Int64(fields[2]), size >= 0,
        CloudArrivalGitCapture.oid(fields[0], fields[0].count == 64 ? "sha256" : "sha1") else { throw ArrivalGitCaptureFailure.invalidFacts }
      if fields[1] == "blob", size <= 1024 { try CloudBackupDirectory.writeAll(smallFD, Data((fields[0] + "\n").utf8)) }
    }
    guard fsync(smallFD) == 0 else { throw CloudBackupError.unavailable }
    let bodiesName = name + ".bodies"
    defer { unlinkat(folder.fd, bodiesName, 0) }
    // Git's batch body stream avoids one process per small blob and never buffers the whole history.
    try await CloudBackupGit.stream(ArrivalNativeSystemPath.url(root), ["cat-file", "--batch"], inputFile: ArrivalNativeSystemPath.url(scratch.appendingPathComponent(smallName)),
      output: ArrivalNativeSystemPath.url(scratch.appendingPathComponent(bodiesName)), control: ArrivalNativeSystemPath.url(scratch))
    let bodiesFD = try folder.file(bodiesName)
    defer { close(bodiesFD) }
    let bodies = GitCaptureMetadataReader(fd: bodiesFD)
    var pointers: [CloudArrivalRepositoryFacts.LFS] = []
    while let line = try bodies.line() {
      try Task.checkCancellation()
      let fields = String(decoding: line, as: UTF8.self).split(separator: " ").map(String.init)
      guard fields.count == 3, fields[1] == "blob", let size = Int(fields[2]), (0...1024).contains(size) else { throw ArrivalGitCaptureFailure.invalidFacts }
      let body = try bodies.take(size)
      guard try bodies.take(1) == Data([10]) else { throw ArrivalGitCaptureFailure.invalidFacts }
      if let pointer = try Self.pointer(body) { pointers.append(pointer) }
    }
    return pointers
  }
  private func batchCheck(root: URL, input: URL, output: URL) async throws {
    try await CloudBackupGit.stream(ArrivalNativeSystemPath.url(root), ["cat-file", "--batch-check=%(objectname) %(objecttype) %(objectsize)"],
      inputFile: ArrivalNativeSystemPath.url(input), output: ArrivalNativeSystemPath.url(output), control: ArrivalNativeSystemPath.url(scratch))
  }
  private static func pointer(_ data: Data) throws -> CloudArrivalRepositoryFacts.LFS? {
    guard let raw = String(data: data, encoding: .utf8) else { return nil }
    let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
    guard text.hasPrefix("version https://git-lfs.github.com/spec/v1\n") else { return nil }
    let lines = text.split(separator: "\n").map(String.init)
    guard let oidLine = lines.first(where: { $0.hasPrefix("oid sha256:") }), let sizeLine = lines.first(where: { $0.hasPrefix("size ") }) else { throw ArrivalGitCaptureFailure.missingLFS }
    let id = String(oidLine.dropFirst(11))
    guard CloudArrivalGitCapture.oid(id, "sha256"), let size = Int64(sizeLine.dropFirst(5)), size >= 0 else { throw ArrivalGitCaptureFailure.missingLFS }
    return .init(oid: id, size: size, recordId: "git-lfs-" + id)
  }
}

/// Bounded parser for Git's own metadata/batch grammar; object bodies selected above are at most 1 KiB.
private final class GitCaptureMetadataReader {
  private let fd: Int32
  private var buffer = Data()
  private var position = 0
  init(fd: Int32) { self.fd = fd }
  private func available() throws -> Bool {
    if position < buffer.count { return true }
    buffer = try CloudBackupDirectory.readChunk(fd, maximum: CloudArrivalBundle.readBufferBytes)
    position = 0
    return !buffer.isEmpty
  }
  func line() throws -> Data? {
    var result = Data()
    while try available() {
      let end = buffer[position...].firstIndex(of: 10) ?? buffer.endIndex
      result.append(buffer[position..<end])
      guard result.count <= 1024 else { throw ArrivalGitCaptureFailure.invalidFacts }
      position = end
      if position < buffer.endIndex { position += 1; return result }
    }
    guard result.isEmpty else { throw ArrivalGitCaptureFailure.invalidFacts }
    return nil
  }
  func take(_ count: Int) throws -> Data {
    var result = Data()
    while result.count < count {
      guard try available() else { throw ArrivalGitCaptureFailure.invalidFacts }
      let length = min(count - result.count, buffer.count - position)
      result.append(buffer[position..<position + length])
      position += length
    }
    return result
  }
}

/// Production adapter reuses the accepted §2 codec, ciphertext journal and sender. Keys are supplied
/// by the existing account owner; this adapter never opens a key store or invents an epoch/root.
public struct ArrivalGitCaptureBundleSealer: Sendable {
  private let context: ArrivalBundleContext
  private let rootKey: Data
  private let signer: CloudSyncSigner
  private let journal: CloudArrivalJournal
  private let sender: any ArrivalSenderPort
  public init(context: ArrivalBundleContext, rootKey: Data, signer: @escaping CloudSyncSigner,
    journal: CloudArrivalJournal, sender: any ArrivalSenderPort) throws {
    guard context.storageClass == .secrets, context.kind == "code", context.format == CloudArrivalWire.bundleFormat else { throw ArrivalGitCaptureFailure.invalidSeal }
    self.context = context
    self.rootKey = rootKey
    self.signer = signer
    self.journal = journal
    self.sender = sender
  }
  public func seal(entryId: String, versionId: String, bytes: ArrivalCounter, read: CloudArrivalBundle.Read) async throws -> [ArrivalSlice] {
    let result = GitCaptureSlices()
    let access = ArrivalRepositoryCaptureAuthority.Access.current
    if let access {
      guard access.expectedOriginal?.recordId == entryId, access.expectedOriginal?.versionId == versionId else {
        throw ArrivalGitCaptureFailure.invalidSeal
      }
      try access.withRead {}
    }
    try await CloudArrivalBundle.sealFile(entryId: entryId, versionId: versionId, length: bytes,
      context: { context }, rootKey: rootKey, signer: signer, read: read) { bundle, slice in
      guard let part = bundle.descriptor.parts.first, bundle.descriptor.parts.count == 1 else { throw ArrivalGitCaptureFailure.invalidSeal }
      try await journal.stageCapture(bundleId: bundle.descriptor.bundleId, part: part,
        ciphertext: bundle.ciphertext, access: access)
      try access?.withRead {}
      let receipt = try await sender.send(descriptor: bundle.descriptor, priority: .code)
      guard receipt.bundleId == bundle.descriptor.bundleId,
        receipt.descriptorHash == (try CloudArrivalWire.descriptorHash(bundle.descriptor)),
        receipt.cipherBytes == bundle.descriptor.cipherBytes,
        receipt.partsRoot == (try CloudArrivalWire.partsRoot(bundle.descriptor)) else {
        throw ArrivalGitCaptureFailure.invalidSeal
      }
      try access?.withRead {}
      await result.append(.init(bundleId: bundle.descriptor.bundleId, partNumber: part.n,
        offset: slice.partOffset, length: slice.length, sha256: slice.sha256))
    }
    try access?.withRead {}
    return await result.values()
  }
}

extension CloudArrivalJournal {
  /// Enter the real journal actor first, then the file owner's synchronous reservation. Checking
  /// outside this actor turn would leave a suspension between the policy check and durable stage.
  fileprivate func stageCapture(bundleId: String, part: ArrivalPart, ciphertext: Data,
    access: ArrivalRepositoryCaptureAuthority.Access?) throws {
    if let access {
      try access.withRead { try stage(bundleId: bundleId, part: part, ciphertext: ciphertext) }
    } else {
      try Task.checkCancellation()
      try ArrivalRepositoryCaptureAuthority.current?.check()
      try stage(bundleId: bundleId, part: part, ciphertext: ciphertext)
    }
  }
}

private actor GitCaptureSlices {
  private var slices: [ArrivalSlice] = []
  func append(_ slice: ArrivalSlice) { slices.append(slice) }
  func values() -> [ArrivalSlice] { slices }
}
