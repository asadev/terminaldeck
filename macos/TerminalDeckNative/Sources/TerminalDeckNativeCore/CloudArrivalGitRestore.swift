import Foundation
import CryptoKit
import Darwin

public enum ArrivalGitRestoreWait: String, Codable, Sendable { case authentication, objects, disk, busy, submodule }
public enum ArrivalGitRestoreFailure: Error, Equatable, Sendable {
  case invalidManifest, unsafePath, verification, waiting(ArrivalGitRestoreWait)
}
/// The existing credential owner supplies a provider id for its existing sign-in row, never credentials or diagnostics.
public struct ArrivalGitRestoreAuthentication: Error, Equatable, Sendable {
  public let providerId: String
  public let remoteName: String
  public init(providerId: String, remoteName: String) { self.providerId = providerId; self.remoteName = remoteName }
}
public struct ArrivalGitRestoreConflict: Codable, Equatable, Sendable {
  public let reference: String
  public let displayName: String
  public let oid: String
}
public struct ArrivalGitRestoreWorkingVersion: Codable, Equatable, Sendable {
  public let modifiedNanoseconds: Int64
  public let originDeviceId: String
  public let versionId: String
  public init(modifiedNanoseconds: Int64, originDeviceId: String, versionId: String) {
    self.modifiedNanoseconds = modifiedNanoseconds; self.originDeviceId = originDeviceId; self.versionId = versionId
  }
  /// Causal version selection is the owning file store's job. This rule resolves only concurrent versions.
  public func winsConcurrent(over other: Self) -> Bool {
    if modifiedNanoseconds != other.modifiedNanoseconds { return modifiedNanoseconds > other.modifiedNanoseconds }
    if originDeviceId != other.originDeviceId { return originDeviceId.utf8.lexicographicallyPrecedes(other.originDeviceId.utf8) == false }
    return other.versionId.utf8.lexicographicallyPrecedes(versionId.utf8)
  }
}
public struct ArrivalGitRestoreWorkingConflict: Sendable {
  public let path: PortablePath
  public let existing: URL
  public let arriving: URL
  public let local: ArrivalGitRestoreWorkingVersion
  public let incoming: ArrivalGitRestoreWorkingVersion
  public var incomingWins: Bool { incoming.winsConcurrent(over: local) }
}
public struct ArrivalGitRestoreRetainedFile: Sendable {
  public let path: PortablePath
  public let destination: URL
  public let reason: String
}
/// The actual multi-root writer supplies this while its reservation is held. `commit` checks
/// the expected owner revision and both lifetimes inside the final synchronous write. It must
/// not reacquire its reservation or the task-local lifetime recursively.
public struct ArrivalGitRestoreAuthority: Sendable {
  public let disposition: @Sendable (PortablePath) throws -> ArrivalLocalDisposition
  public let commit: @Sendable (() throws -> Void) throws -> Void
  public let published: @Sendable (CloudArrivalRepositoryFacts, [URL]) throws -> Void
  public init(disposition: @escaping @Sendable (PortablePath) throws -> ArrivalLocalDisposition,
    commit: @escaping @Sendable (() throws -> Void) throws -> Void,
    published: @escaping @Sendable (CloudArrivalRepositoryFacts, [URL]) throws -> Void = { _, _ in }) {
    self.disposition = disposition
    self.commit = commit
    self.published = published
  }
  @TaskLocal public static var current: ArrivalGitRestoreAuthority?

  public static func withMutation(_ operation: () throws -> Void) throws {
    try Task.checkCancellation()
    if let current { try current.commit(operation) }
    else { try CloudArrivalWriteLifetime.withCurrentMutation(operation) }
  }
  public static func localDisposition(_ path: PortablePath) throws -> ArrivalLocalDisposition {
    try current?.disposition(path) ?? .required
  }
}

public struct ArrivalGitRestoreFileReceipt: Equatable, Sendable {
  public let path: PortablePath
  public let disposition: ArrivalLocalDisposition
  public let arrivedBytes: Int64
  public let excludedBytes: Int64
  public init(path: PortablePath, disposition: ArrivalLocalDisposition, bytes: Int64) {
    self.path = path
    self.disposition = disposition
    arrivedBytes = disposition == .required ? bytes : 0
    excludedBytes = disposition == .required ? 0 : bytes
  }
}

public struct ArrivalGitRestoreResult: Sendable {
  public let snapshotId: String
  public let destinations: [URL]
  public let conflicts: [ArrivalGitRestoreConflict]
  /// Escaping symlinks are retained as ordinary target-byte files, never followed or executed.
  public let inertLinks: [PortablePath]
  public let usedSibling: Bool
  public let retainedFiles: [ArrivalGitRestoreRetainedFile]
  public let workingConflicts: [ArrivalGitRestoreWorkingConflict]
  public let fileReceipts: [ArrivalGitRestoreFileReceipt]
  public let excludedSubmodules: [PortablePath]
  public init(snapshotId: String, destinations: [URL], conflicts: [ArrivalGitRestoreConflict],
    inertLinks: [PortablePath], usedSibling: Bool, retainedFiles: [ArrivalGitRestoreRetainedFile],
    workingConflicts: [ArrivalGitRestoreWorkingConflict]) {
    self.init(snapshotId: snapshotId, destinations: destinations, conflicts: conflicts, inertLinks: inertLinks,
      usedSibling: usedSibling, retainedFiles: retainedFiles, workingConflicts: workingConflicts,
      fileReceipts: [], excludedSubmodules: [])
  }
  public init(snapshotId: String, destinations: [URL], conflicts: [ArrivalGitRestoreConflict],
    inertLinks: [PortablePath], usedSibling: Bool, retainedFiles: [ArrivalGitRestoreRetainedFile],
    workingConflicts: [ArrivalGitRestoreWorkingConflict], fileReceipts: [ArrivalGitRestoreFileReceipt],
    excludedSubmodules: [PortablePath] = []) {
    self.snapshotId = snapshotId
    self.destinations = destinations
    self.conflicts = conflicts
    self.inertLinks = inertLinks
    self.usedSibling = usedSibling
    self.retainedFiles = retainedFiles
    self.workingConflicts = workingConflicts
    self.fileReceipts = fileReceipts
    self.excludedSubmodules = excludedSubmodules
  }
}

public protocol ArrivalGitRestoreGitPort: Sendable {
  func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult
  func importPack(at root: URL, pack: URL) async throws
  func exportObjects(at root: URL, roots: [String], output: URL) async throws
}

/// The parent supplies both the reserved physical tree and its eventual published location.
/// These paths are never a source of repository identity or child material.
public struct ArrivalGitRestoreTreeLocation: Sendable {
  public let path: PortablePath
  public let original: URL
  public let current: URL
  public let published: URL
  public init(path: PortablePath, original: URL, current: URL, published: URL) {
    self.path = path; self.original = original; self.current = current; self.published = published
  }
}

/// An admin directory is computed from signed child worktree membership, never read from a gitfile.
public struct ArrivalGitRestoreChildReadback: Sendable {
  public let admin: URL
  public let gitFile: Data?
  public init(admin: URL, gitFile: Data? = nil) { self.admin = admin; self.gitFile = gitFile }
}

public struct ArrivalGitRestoreNestedRequest: Sendable {
  public let child: CloudArrivalRepositoryFacts.Submodule
  public let destination: URL
  public let originalParent: URL
  public let parentPath: PortablePath
  public let locations: [ArrivalGitRestoreTreeLocation]
  public let currentParent: URL
  public let publishedParent: URL
  public init(child: CloudArrivalRepositoryFacts.Submodule, destination: URL,
    originalParent: URL, currentParent: URL, publishedParent: URL, parentPath: PortablePath, locations: [ArrivalGitRestoreTreeLocation] = []) {
    self.child = child
    self.destination = destination
    self.originalParent = originalParent
    self.parentPath = parentPath
    self.locations = locations
    self.currentParent = currentParent
    self.publishedParent = publishedParent
  }
}

public struct ArrivalGitRestorePorts: Sendable {
  /// Returns bounded raw bytes from authenticated/decrypted L2c slices. Restore checks slice and file hashes again.
  public let read: @Sendable (ArrivalGitCaptureFile, Int64, Int) async throws -> Data
  /// The existing folder owner projects declared roots; no source absolute path or folder question.
  public let project: @Sendable (PortablePath) async throws -> URL
  public let git: any ArrivalGitRestoreGitPort
  /// Automatically use travelled safe SSH/static/GitHub credentials. Clone in an isolated config/template/hooks
  /// context, importing ONLY objects into this initialized repository. Never copy remote config or check out.
  /// Throw ArrivalGitRestoreAuthentication only for an actual provider-bound sign-in. A full fallback bypasses that wait.
  public let cloneObjects: @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void
  /// Materialize a separately verified child snapshot here, without invoking .gitmodules commands/URLs.
  public let submodule: @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void
  /// The existing clock owner normalizes the incoming stamp; raw disk dates stay unchanged.
  public let verifiedSubmodule: (@Sendable (ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreResult)?
  /// Nested journals keep their identity and linked-worktree pointers across the parent's rename.
  public let verifiedSubmoduleReadback: (@Sendable (ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreChildReadback)?
  public let primaryWorktreeId: String?
  public let exactPaths: Set<PortablePath>
  public let ancestorLocations: [ArrivalGitRestoreTreeLocation]
  public let publicationLocation: @Sendable (URL) throws -> URL
  public let relocateSavedLocation: @Sendable (URL) throws -> URL
  public let existingProject: (@Sendable (PortablePath) async throws -> URL)?
  public let requireExactDestination: Bool
  public let deferOffer: Bool
  public let normalizedTime: @Sendable (Int64, String) async throws -> Int64
  /// The existing version owner settles ancestry first and returns only a concurrent competitor, or nil.
  public let localVersion: @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion?
  /// The retained original owner supplies per-file author/stamp. An envelope publisher is not
  /// evidence of the author of an imported file. Nested comparisons refuse missing provenance.
  public let incomingVersion: (@Sendable (CloudArrivalRepositoryFacts, CloudArrivalRepositoryFacts.WorkingFile, ArrivalGitCaptureFile) async throws -> ArrivalGitRestoreWorkingVersion)?
  /// Durably retain the losing concurrent version for the existing 30-day version owner. Idempotent by versionId.
  /// This must never rewrite a session's live tree; offer receives the winner and its safe sibling location.
  public let retainConflict: @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void
  /// Idempotent by snapshotId/destinations: a crash can happen after the owner received the offer.
  public let offer: @Sendable (ArrivalGitRestoreResult) async throws -> Void
  /// Injection seam for crash testing. Every checkpoint follows a durable journal write.
  public let checkpoint: @Sendable (CloudArrivalGitRestoreJournal.Phase) async throws -> Void
  public init(git: any ArrivalGitRestoreGitPort,
    read: @escaping @Sendable (ArrivalGitCaptureFile, Int64, Int) async throws -> Data,
    project: @escaping @Sendable (PortablePath) async throws -> URL,
    cloneObjects: @escaping @Sendable (CloudArrivalRepositoryFacts.Remote, URL, String) async throws -> Void,
    submodule: @escaping @Sendable (CloudArrivalRepositoryFacts.Submodule, URL) async throws -> Void = { _, _ in throw ArrivalGitRestoreFailure.waiting(.submodule) },
    normalizedTime: @escaping @Sendable (Int64, String) async throws -> Int64,
    localVersion: @escaping @Sendable (PortablePath) async throws -> ArrivalGitRestoreWorkingVersion?,
    retainConflict: @escaping @Sendable (ArrivalGitRestoreWorkingConflict) async throws -> Void,
    offer: @escaping @Sendable (ArrivalGitRestoreResult) async throws -> Void,
    checkpoint: @escaping @Sendable (CloudArrivalGitRestoreJournal.Phase) async throws -> Void = { _ in },
    verifiedSubmodule: (@Sendable (ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreResult)? = nil,
    publicationLocation: @escaping @Sendable (URL) throws -> URL = { $0 },
    relocateSavedLocation: @escaping @Sendable (URL) throws -> URL = { $0 },
    existingProject: (@Sendable (PortablePath) async throws -> URL)? = nil,
    requireExactDestination: Bool = false, deferOffer: Bool = false,
    primaryWorktreeId: String? = nil, exactPaths: Set<PortablePath> = [],
    ancestorLocations: [ArrivalGitRestoreTreeLocation] = [],
    verifiedSubmoduleReadback: (@Sendable (ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreChildReadback)? = nil,
    incomingVersion: (@Sendable (CloudArrivalRepositoryFacts, CloudArrivalRepositoryFacts.WorkingFile, ArrivalGitCaptureFile) async throws -> ArrivalGitRestoreWorkingVersion)? = nil) {
    self.git = git; self.read = read; self.project = project; self.cloneObjects = cloneObjects
    self.verifiedSubmodule = verifiedSubmodule
    self.verifiedSubmoduleReadback = verifiedSubmoduleReadback
    self.primaryWorktreeId = primaryWorktreeId
    self.exactPaths = exactPaths
    self.ancestorLocations = ancestorLocations
    self.publicationLocation = publicationLocation
    self.relocateSavedLocation = relocateSavedLocation
    self.existingProject = existingProject
    self.requireExactDestination = requireExactDestination
    self.deferOffer = deferOffer
    self.incomingVersion = incomingVersion
    self.submodule = submodule; self.normalizedTime = normalizedTime; self.localVersion = localVersion; self.retainConflict = retainConflict; self.offer = offer; self.checkpoint = checkpoint
  }
}

/// Inert until composed by BackendArrivalCode.restoreReady. No reset, clean, checkout, merge or push path exists.
public enum CloudArrivalGitRestore {
  /// Additive entry point: old callers keep their signature; Arrival supplies the real writer.
  @concurrent public static func restore(_ capture: ArrivalGitCaptureResult, account: String,
    deviceId: String, deviceName: String, journal: CloudArrivalGitRestoreJournal,
    ports: ArrivalGitRestorePorts, authority: ArrivalGitRestoreAuthority) async throws -> ArrivalGitRestoreResult {
    try await ArrivalGitRestoreAuthority.$current.withValue(authority) {
      try await restore(capture, account: account, deviceId: deviceId, deviceName: deviceName,
        journal: journal, ports: ports)
    }
  }

  @concurrent public static func restore(_ capture: ArrivalGitCaptureResult, account: String, deviceId: String, deviceName: String,
    journal: CloudArrivalGitRestoreJournal, ports: ArrivalGitRestorePorts) async throws -> ArrivalGitRestoreResult {
    do {
      return try await restoreSnapshot(capture, account: account, deviceId: deviceId, deviceName: deviceName, journal: journal, ports: ports)
    } catch CloudBackupError.unavailable { throw ArrivalGitRestoreFailure.waiting(.disk) }
    catch let error as NSError where (error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT))) ||
      (error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError) {
      throw ArrivalGitRestoreFailure.waiting(.disk)
    }
  }

  private static func restoreSnapshot(_ capture: ArrivalGitCaptureResult, account: String, deviceId: String, deviceName: String,
    journal: CloudArrivalGitRestoreJournal, ports: ArrivalGitRestorePorts) async throws -> ArrivalGitRestoreResult {
    try validate(capture)
    let facts = capture.facts
    let trees = try restoreTrees(facts, primary: ports.primaryWorktreeId)
    let choices = try trees.flatMap(\.files).map { file in
      ArrivalGitRestoreFileReceipt(path: file.path,
        disposition: try ArrivalGitRestoreAuthority.localDisposition(file.path), bytes: file.bytes)
    }
    let moduleChoices = try facts.submodules.map { child in
      (child.path, try ArrivalGitRestoreAuthority.localDisposition(child.path))
    }
    let mapped = try await ports.project(trees[0].path)
    try ArrivalGitRestoreAuthority.withMutation { try safeLocation(mapped, createParents: true) }
    let journalFolder = try ArrivalNativeSystemPath.directory(journal.directory.path)
    for tree in trees {
      let projected = try await ports.project(tree.path)
      try ArrivalGitRestoreAuthority.withMutation { try safeLocation(projected, createParents: true) }
      let parent = try ArrivalNativeSystemPath.directory(projected.deletingLastPathComponent().path)
      if let entry = try parent.infoIfPresent(projected.lastPathComponent), entry.st_mode & S_IFMT == S_IFDIR {
        guard try !journalFolder.isWithin(parent.directory(projected.lastPathComponent)) else { throw ArrivalGitRestoreFailure.unsafePath }
      }
    }
    let identity = journal.identity(account: account, repoId: facts.repoId, snapshotId: facts.snapshotId, destination: try ports.publicationLocation(mapped))
    var acquired: CloudArrivalGitRestoreJournal.Lease?
    try ArrivalGitRestoreAuthority.withMutation { acquired = try journal.acquire(identity) }
    guard let lease = acquired else { throw ArrivalGitRestoreFailure.verification }
    defer { withExtendedLifetime(lease) {} }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let fingerprint = hash(try encoder.encode(capture))
    var state: CloudArrivalGitRestoreJournal.State
    var originalTreeLocations: [URL]?
    if let saved = try journal.load(identity) {
      guard saved.manifestHash == fingerprint else { throw ArrivalGitRestoreFailure.invalidManifest }
      state = saved
      originalTreeLocations = saved.trees.map(\.staging)
      state.trees = try saved.trees.map { tree in
        .init(worktreeId: tree.worktreeId, staging: try ports.relocateSavedLocation(tree.staging),
          destination: try ports.relocateSavedLocation(tree.destination), published: tree.published)
      }
    } else {
      var slots: [CloudArrivalGitRestoreJournal.Tree] = []
      let transaction = UUID().uuidString.lowercased()
      for (n, tree) in trees.enumerated() {
        let destination = try await ports.project(tree.path)
        try safeLocation(destination)
        let parent = try ArrivalNativeSystemPath.directory(destination.deletingLastPathComponent().path)
        let exists = try parent.infoIfPresent(destination.lastPathComponent) != nil
        if exists && ((ports.requireExactDestination && n == 0) || ports.exactPaths.contains(tree.path)) { throw ArrivalGitRestoreFailure.waiting(.busy) }
        let published = exists ? destination.deletingLastPathComponent().appendingPathComponent(
          destination.lastPathComponent + "-from-" + slug(deviceName) + "-" + String(identity.prefix(12))) : destination
        guard try parent.infoIfPresent(published.lastPathComponent) == nil else { throw ArrivalGitRestoreFailure.waiting(.busy) }
        slots.append(.init(worktreeId: tree.worktreeId,
          staging: destination.deletingLastPathComponent().appendingPathComponent(".td-arrival-" + transaction + "-" + String(n)),
          destination: published, published: false))
      }
      // Nested/same destinations cannot be published independently without overwriting another tree.
      for a in slots.indices {
        for b in slots.indices where a != b {
          guard !slots[a].destination.path.hasPrefix(slots[b].destination.path + "/"),
            slots[a].destination != slots[b].destination else { throw ArrivalGitRestoreFailure.unsafePath }
        }
      }
      state = .init(identity: identity, manifestHash: fingerprint, transaction: transaction, phase: .planned,
        trees: slots, imported: [], refs: [], conflicts: [], placements: [], isBare: facts.worktrees.isEmpty)
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }
    }
    guard state.trees.count == trees.count, state.isBare == facts.worktrees.isEmpty else { throw ArrivalGitRestoreFailure.invalidManifest }
    try CloudArrivalWire.uuid(state.transaction)
    for (n, tree) in state.trees.enumerated() {
      let projected = try await ports.project(trees[n].path)
      let sibling = projected.deletingLastPathComponent().appendingPathComponent(projected.lastPathComponent + "-from-" + slug(deviceName) + "-" + String(identity.prefix(12)))
      let staging = projected.deletingLastPathComponent().appendingPathComponent(".td-arrival-" + state.transaction + "-" + String(n))
      guard tree.worktreeId == trees[n].worktreeId, sameLocation(tree.staging, staging),
        sameLocation(tree.destination, projected) || sameLocation(tree.destination, sibling) else { throw ArrivalGitRestoreFailure.invalidManifest }
      try safeLocation(tree.destination); try safeLocation(tree.staging)
    }
    for ref in state.refs {
      guard validRef(ref.name), oid(ref.oid, facts.objectFormat), ref.symbolicTarget.map(validRef) ?? true else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    if state.phase != .planned { try owned(location: try currentLocation(state.trees[0]), transaction: state.transaction, resolve: ports.relocateSavedLocation) }
    let root: URL
    if state.phase == .planned { root = state.trees[0].staging }
    else { root = try currentLocation(state.trees[0]) }
    if state.phase == .planned {
      for tree in state.trees {
        try ArrivalGitRestoreAuthority.withMutation { try makeOwnedDirectory(tree.staging, token: state.transaction) }
      }
      _ = try await command(root, ["init", "--quiet", "--template=", "--object-format=" + facts.objectFormat] + (state.isBare ? ["--bare"] : []), ports)
      _ = try await command(root, ["config", "--local", "core.hooksPath", "/dev/null"], ports)
      // Mark the git dir as well: resume after a rename proves this is our transaction, not a coincidental path.
      try replace(commonDirectory(state).appendingPathComponent("td-arrival-owner"), Data(state.transaction.utf8))
      try removePlanningMarker(root)
      state.phase = .initialized
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }; try await ports.checkpoint(.initialized)
    }
    if state.phase == .initialized {
      let full = capture.files.filter { $0.role == .history && $0.full && $0.prerequisites.isEmpty }
      var authWait = false
      var authentication: ArrivalGitRestoreAuthentication?
      let configBefore = try readSmall(commonDirectory(state).appendingPathComponent("config"))
      for remote in facts.remotes where networkRemote(remote.url) {
        do {
          try await ports.cloneObjects(remote, root, facts.objectFormat)
          guard try readSmall(commonDirectory(state).appendingPathComponent("config")) == configBefore else { throw ArrivalGitRestoreFailure.unsafePath }
          break
        } catch let required as ArrivalGitRestoreAuthentication {
          authentication = required
          authWait = true
        } catch let failure as ArrivalGitRestoreFailure {
          if failure == .waiting(.authentication) { authWait = true }
          else if failure == .unsafePath || failure == .invalidManifest { throw failure }
        } catch is CancellationError { throw CancellationError() }
        catch { /* A sealed full fallback survives remote outage, loss or a local-only PC. */ }
      }
      guard try readSmall(commonDirectory(state).appendingPathComponent("config")) == configBefore else { throw ArrivalGitRestoreFailure.unsafePath }
      try refuseGitLinks(commonDirectory(state))
      let histories = full.isEmpty ? capture.files.filter { $0.role == .history } : full
      guard !histories.isEmpty else {
        if let authentication { throw authentication }
        throw ArrivalGitRestoreFailure.waiting(authWait ? .authentication : .objects)
      }
      for file in histories where !state.imported.contains(file.entryId) {
        for prerequisite in file.prerequisites {
          guard try await exists(prerequisite, root, ports) else {
            if let authentication { throw authentication }
            throw ArrivalGitRestoreFailure.waiting(authWait ? .authentication : .objects)
          }
        }
        let pack = try await assemble(file, directory: journal.directory, ports: ports)
        try await ports.git.importPack(at: root, pack: pack)
        state.imported.insert(file.entryId)
        try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }
      }
      for id in objectIds(facts) {
        guard try await exists(id, root, ports) else { throw ArrivalGitRestoreFailure.waiting(.objects) }
      }
      // Read local refs/objects only. Even an inactive existing tree is preserved in place.
      var references = facts.refs.filter { !localRef($0.name) && $0.name != "refs/stash" }
      let existingRoot = try await ports.existingProject?(facts.path) ?? mapped
      // A fresh nested tree has no published parent until the outer tree is renamed.
      let localParent = try absent(URL(fileURLWithPath: "/"), relative: String(ArrivalNativeSystemPath.path(existingRoot.path).dropFirst()))
        ? nil : ArrivalNativeSystemPath.directory(existingRoot.deletingLastPathComponent().path)
      if let localParent, let existing = try localParent.infoIfPresent(existingRoot.lastPathComponent), existing.st_mode & S_IFMT == S_IFDIR,
        try isRepository(localParent.directory(existingRoot.lastPathComponent)) {
        let listing = try await command(existingRoot, ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"], ports)
        let locals = try parseRefs(listing, format: facts.objectFormat).filter { !localRef($0.name) }
        let roots = Set(locals.map(\.oid)).sorted()
        if !roots.isEmpty {
          let localPack = journal.directory.appendingPathComponent(UUID().uuidString + ".pack")
          try await ports.git.exportObjects(at: existingRoot, roots: roots, output: localPack)
          try await ports.git.importPack(at: root, pack: localPack)
        }
        for local in locals {
          guard let i = references.firstIndex(where: { $0.name == local.name }) else {
            if local.name != "refs/stash" { references.append(local) }
            continue
          }
          let arriving = references[i]
          if arriving.oid == local.oid { continue }
          if local.name.hasPrefix("refs/heads/"), try await ancestor(local.oid, arriving.oid, root, ports) { continue }
          if local.name.hasPrefix("refs/heads/"), try await ancestor(arriving.oid, local.oid, root, ports) {
            references[i] = local
            continue
          }
          // Tags and other divergent valid refs are kept too. Only branches get a friendly branch label.
          let isBranch = local.name.hasPrefix("refs/heads/")
          let branch = isBranch ? String(local.name.dropFirst(11)) : String(local.name.dropFirst(5))
          let namespace = isBranch ? "refs/heads/td-arrival/" : "refs/td-arrival/"
          let retained = namespace + slug(deviceId) + "/" + branch + "/" + String(identity.prefix(12))
          references[i] = local
          references.append(.init(name: retained, oid: arriving.oid, symbolicTarget: nil))
          state.conflicts.append(.init(reference: retained, displayName: branch + " (from " + deviceName + ")", oid: arriving.oid))
        }
      }
      state.refs = try resolveSymbolicRefs(references).sorted { $0.name < $1.name }
      state.phase = .imported
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }; try await ports.checkpoint(.imported)
    }
    if state.phase == .imported {
      for reference in state.refs where reference.symbolicTarget == nil {
        _ = try await command(root, ["update-ref", reference.name, reference.oid], ports)
      }
      for reference in state.refs {
        if let target = reference.symbolicTarget { _ = try await command(root, ["symbolic-ref", reference.name, target], ports) }
      }
      for remote in facts.remotes {
        _ = try await command(root, ["config", "--local", "remote." + remote.name + ".url", remote.url], ports)
        _ = try await command(root, ["config", "--local", "remote." + remote.name + ".fetch", "+refs/heads/*:refs/remotes/" + remote.name + "/*"], ports)
      }
      try await restoreStashes(facts, root, common: commonDirectory(state), ports)
      for (n, tree) in trees.enumerated() {
        let slot = state.trees[n]
        var admin: URL = slot.staging
        try ArrivalGitRestoreAuthority.withMutation { admin = try adminDirectory(n, state, create: true) }
        if n > 0 {
          try replace(admin.appendingPathComponent("commondir"), Data("../..\n".utf8))
          try replace(admin.appendingPathComponent("gitdir"), Data((try ports.publicationLocation(slot.destination).appendingPathComponent(".git").path + "\n").utf8))
          try replace(slot.staging.appendingPathComponent(".git"), Data(("gitdir: " + (try ports.publicationLocation(state.trees[0].destination)).appendingPathComponent(".git/worktrees/td-" + String(n)).path + "\n").utf8))
        }
        // A branch may resolve to a different local tip; keep the arriving tree attached to its retained ref,
        // or detached at its own exact head when the local branch is a causal descendant.
        try replace(admin.appendingPathComponent("td-arrival-owner"), Data(state.transaction.utf8))
        try removePlanningMarker(slot.staging)
        let wanted = tree.head
        let retained = state.conflicts.first { conflict in conflict.oid == wanted.oid && wanted.ref != nil && conflict.displayName.hasPrefix(String((wanted.ref ?? "").dropFirst(11)) + " (from ") }
        let effectiveRef: String?
        if let ref = wanted.ref, state.refs.first(where: { $0.name == ref })?.oid == wanted.oid { effectiveRef = ref }
        else { effectiveRef = retained?.reference }
        let head = effectiveRef.map { "ref: " + $0 + "\n" } ?? wanted.oid.map { $0 + "\n" }
          ?? wanted.ref.map { "ref: " + $0 + "\n" }
        guard let head else { throw ArrivalGitRestoreFailure.invalidManifest }
        try replace(admin.appendingPathComponent("HEAD"), Data(head.utf8))
        for ref in tree.localRefs {
          if let target = ref.symbolicTarget { _ = try await command(slot.staging, ["symbolic-ref", ref.name, target], ports, admin: admin) }
          else { _ = try await command(slot.staging, ["update-ref", ref.name, ref.oid], ports, admin: admin) }
        }
        if !state.isBare { try replace(admin.appendingPathComponent("index"), try indexBytes(tree.indexEntries, format: facts.objectFormat)) }
        for file in tree.files where !state.placements.contains(where: { $0.worktreeId == tree.worktreeId && $0.recordId == file.recordId }) {
          let original = try suffix(file.path, tree.path)
          var projected = original
          if try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required {
            try ArrivalGitRestoreAuthority.withMutation {
              guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { throw ArrivalGitRestoreFailure.verification }
              projected = try placement(original, treeId: tree.worktreeId, recordId: file.recordId, root: slot.staging, previous: state.placements)
            }
          }
          state.placements.append(.init(worktreeId: tree.worktreeId, recordId: file.recordId, original: original, relative: projected))
        }
        try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }
        for file in tree.files {
          guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { continue }
          let relative = try placed(file.recordId, treeId: tree.worktreeId, state: state)
          let payload = try captureFile(file.recordId, role: .workingFile, in: capture)
          let raw = try await assemble(payload, directory: journal.directory, ports: ports)
          let directory = try ArrivalNativeSystemPath.directory(slot.staging.path)
          var location: (CloudBackupDirectory, String)?
          try ArrivalGitRestoreAuthority.withMutation {
            guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { throw ArrivalGitRestoreFailure.verification }
            location = try directory.parent(of: relative.joined(separator: "/"), create: true)
          }
          guard let (parent, name) = location else { throw ArrivalGitRestoreFailure.verification }
          try ArrivalGitRestoreAuthority.withMutation {
            guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { throw ArrivalGitRestoreFailure.verification }
            if let target = file.symlinkTarget, safeLink(target, relative: relative), !hasCollision(tree.worktreeId, state) {
              if let existing = try parent.infoIfPresent(name) {
                if try existing.st_mode & S_IFMT != S_IFLNK || parent.link(name) != target {
                  guard unlinkat(parent.fd, name, 0) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
                }
              }
              if try parent.infoIfPresent(name) == nil {
                guard symlinkat(target, parent.fd, name) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
              }
            }
          }
          if file.symlinkTarget == nil || !safeLink(file.symlinkTarget ?? "", relative: relative) || hasCollision(tree.worktreeId, state) {
            try copyVerified(raw, parent: parent, name: name, mode: file.symlinkTarget == nil ? mode_t(file.mode & 0o777) : 0o600,
              requiredPath: file.path)
          }
          try ArrivalGitRestoreAuthority.withMutation {
            guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { throw ArrivalGitRestoreFailure.verification }
            if file.symlinkTarget == nil {
              var times = [timespec(tv_sec: Int(file.modifiedNanoseconds / 1_000_000_000), tv_nsec: Int(file.modifiedNanoseconds % 1_000_000_000)),
                timespec(tv_sec: Int(file.modifiedNanoseconds / 1_000_000_000), tv_nsec: Int(file.modifiedNanoseconds % 1_000_000_000))]
              guard utimensat(parent.fd, name, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
            }
            guard fsync(parent.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
          }
        }

      }
      for lfs in facts.lfs {
        let file = try captureFile(lfs.recordId, role: .lfs, in: capture)
        let raw = try await assemble(file, directory: journal.directory, ports: ports)
        let common = try ArrivalNativeSystemPath.directory(commonDirectory(state).path)
        var location: (CloudBackupDirectory, String)?
        try ArrivalGitRestoreAuthority.withMutation {
          location = try common.parent(of: "lfs/objects/" + String(lfs.oid.prefix(2)) + "/" + String(lfs.oid.dropFirst(2).prefix(2)) + "/" + lfs.oid, create: true)
        }
        guard let (parent, name) = location else { throw ArrivalGitRestoreFailure.verification }
        try copyVerified(raw, parent: parent, name: name, mode: 0o600)
      }
    }
    func ownerLocations() throws -> [URL] {
      if facts.worktrees.isEmpty { return try state.trees.map { try currentLocation($0) } }
      return try facts.worktrees.map { tree in
        guard let slot = state.trees.first(where: { $0.worktreeId == tree.worktreeId }) else { throw ArrivalGitRestoreFailure.verification }
        return try currentLocation(slot)
      }
    }
    var nestedResults: [ArrivalGitRestoreResult] = []
    for (n, tree) in trees.enumerated() {
      let slot = state.trees[n]
      let current = try currentLocation(slot)
      for child in facts.submodules where (try? suffix(child.path, tree.path)) != nil {
        guard try ArrivalGitRestoreAuthority.localDisposition(child.path) == .required else { continue }
        let relative = try suffix(child.path, tree.path).joined(separator: "/")
        if let restore = ports.verifiedSubmodule {
          // No placeholder child directory: the child publishes its own exclusive verified rename.
          try ArrivalGitRestoreAuthority.withMutation {
            let folder = try ArrivalNativeSystemPath.directory(current.path)
            _ = try folder.parent(of: relative, create: true)
          }
          let request = ArrivalGitRestoreNestedRequest(child: child,
            destination: current.appendingPathComponent(relative), originalParent: originalTreeLocations?[n] ?? slot.staging,
            currentParent: current, publishedParent: try ports.publicationLocation(slot.destination), parentPath: tree.path,
            locations: try nestedLocations(trees: trees, state: state, ports: ports))
          let childResult = try await restore(request)
          guard childResult.destinations.first == (try ports.publicationLocation(slot.destination)).appendingPathComponent(relative) else {
            throw ArrivalGitRestoreFailure.verification
          }
          nestedResults.append(childResult)
        } else if state.phase == .imported {
          // Preserve the old explicit callback for non-Arrival clients. W2 always uses verifiedSubmodule.
          let folder = try ArrivalNativeSystemPath.directory(current.path)
          try ArrivalGitRestoreAuthority.withMutation {
            let (parent, name) = try folder.parent(of: relative, create: true)
            if try parent.infoIfPresent(name) == nil { _ = try parent.createDirectory(name) }
          }
          try await ports.submodule(child, current.appendingPathComponent(relative))
        }
      }
    }
    if state.phase == .imported {
      for tree in state.trees { try syncTree(try currentLocation(tree)) }
      state.phase = .restored
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }; try await ports.checkpoint(.restored)
    }
    // The keeper must have the loser while both physical versions still exist and before any
    // parent publication. The same owner settles ancestry; this core compares concurrent versions only.
    var workingConflicts: [ArrivalGitRestoreWorkingConflict] = []
    for (n, tree) in trees.enumerated() {
      for file in tree.files {
        guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required,
          let local = try await ports.localVersion(file.path) else { continue }
        let payload = try captureFile(file.recordId, role: .workingFile, in: capture)
        let incoming: ArrivalGitRestoreWorkingVersion
        if let original = ports.incomingVersion {
          incoming = try await original(facts, file, payload)
          guard incoming.versionId == payload.versionId, incoming.modifiedNanoseconds >= 0 else { throw ArrivalGitRestoreFailure.verification }
          try CloudArrivalWire.uuid(incoming.originDeviceId)
        } else {
          guard !ports.requireExactDestination else { throw ArrivalGitRestoreFailure.verification }
          let stamp = try await ports.normalizedTime(file.modifiedNanoseconds, deviceId)
          guard stamp >= 0 else { throw ArrivalGitRestoreFailure.invalidManifest }
          incoming = .init(modifiedNanoseconds: stamp, originDeviceId: deviceId, versionId: payload.versionId)
        }
        if local == incoming { continue }
        let relative = try placed(file.recordId, treeId: tree.worktreeId, state: state).joined(separator: "/")
        let existing = try await (ports.existingProject ?? ports.project)(file.path)
        let conflict = ArrivalGitRestoreWorkingConflict(path: file.path, existing: existing,
          arriving: try currentLocation(state.trees[n]).appendingPathComponent(relative), local: local, incoming: incoming)
        try await ports.retainConflict(conflict)
        workingConflicts.append(.init(path: file.path, existing: existing,
          arriving: try ports.publicationLocation(state.trees[n].destination).appendingPathComponent(relative), local: local, incoming: incoming))
      }
    }
    var uniqueChoices: [PortablePath: ArrivalGitRestoreFileReceipt] = [:]
    for choice in choices + nestedResults.flatMap(\.fileReceipts) {
      if let prior = uniqueChoices[choice.path], prior != choice { throw ArrivalGitRestoreFailure.verification }
      uniqueChoices[choice.path] = choice
    }
    let allChoices = uniqueChoices.values.sorted { $0.path.template < $1.path.template }
    func checkChoices() throws {
      for choice in allChoices {
        guard try ArrivalGitRestoreAuthority.localDisposition(choice.path) == choice.disposition else { throw ArrivalGitRestoreFailure.verification }
      }
      for (path, disposition) in moduleChoices {
        guard try ArrivalGitRestoreAuthority.localDisposition(path) == disposition else { throw ArrivalGitRestoreFailure.verification }
      }
      for path in nestedResults.flatMap(\.excludedSubmodules) {
        guard try ArrivalGitRestoreAuthority.localDisposition(path) != .required else { throw ArrivalGitRestoreFailure.verification }
      }
    }
    var verifiedThisRun = false
    if state.phase == .restored || state.phase == .verified {
      try await verify(capture, state: state, ports: ports)
      verifiedThisRun = true
      state.phase = .verified
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }; try await ports.checkpoint(.verified)
      state.phase = .publishing
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }
    }
    if state.phase == .publishing {
      if !verifiedThisRun {
        try await verify(capture, state: state, ports: ports)
        verifiedThisRun = true
      }
      for n in state.trees.indices {
        let slot = state.trees[n]
        let parent = try ArrivalNativeSystemPath.directory(slot.destination.deletingLastPathComponent().path)
        if !slot.published {
          if try parent.infoIfPresent(slot.staging.lastPathComponent) != nil {
            try ArrivalGitRestoreAuthority.withMutation {
              try checkChoices()
              guard renameatx_np(parent.fd, slot.staging.lastPathComponent, parent.fd, slot.destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                throw ArrivalGitRestoreFailure.waiting(errno == EEXIST || errno == ENOTEMPTY ? .busy : .disk)
              }
              guard fsync(parent.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
              let locations = try ownerLocations()
              try ArrivalGitRestoreAuthority.current?.published(facts, locations)
            }
          }
          try owned(location: slot.destination, transaction: state.transaction, resolve: ports.relocateSavedLocation)
          state.trees[n].published = true
          try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }; try await ports.checkpoint(.publishing)
        }
      }
      state.phase = .published
      try ArrivalGitRestoreAuthority.withMutation { try saveJournal(state, journal: journal, ports: ports) }
    }
    if !verifiedThisRun { try await verify(capture, state: state, ports: ports) }
    try ArrivalGitRestoreAuthority.withMutation {
      try ArrivalGitRestoreAuthority.current?.published(facts, ownerLocations())
    }
    var inert: [PortablePath] = []
    for tree in trees {
      for file in tree.files {
        guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required,
          let target = file.symlinkTarget else { continue }
        let relative = try suffix(file.path, tree.path)
        if !safeLink(target, relative: relative) || hasCollision(tree.worktreeId, state) { inert.append(file.path) }
      }
    }
    var retained: [ArrivalGitRestoreRetainedFile] = []
    for (n, tree) in trees.enumerated() {
      for file in tree.files {
        guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else { continue }
        let actual = try placed(file.recordId, treeId: tree.worktreeId, state: state)
        if !sameSpelling(actual, try suffix(file.path, tree.path)) {
          retained.append(.init(path: file.path, destination: try ports.publicationLocation(state.trees[n].destination).appendingPathComponent(actual.joined(separator: "/")),
            reason: "Name already used on this computer"))
        }
      }
    }
    let destinations = try state.trees.map { try ports.publicationLocation($0.destination) } + nestedResults.flatMap(\.destinations)
    var uniqueDestinations: [URL] = []
    for destination in destinations where !uniqueDestinations.contains(destination) { uniqueDestinations.append(destination) }
    let result = ArrivalGitRestoreResult(snapshotId: facts.snapshotId, destinations: uniqueDestinations,
      conflicts: state.conflicts + nestedResults.flatMap(\.conflicts), inertLinks: inert + nestedResults.flatMap(\.inertLinks), usedSibling: !sameLocation(state.trees[0].destination, mapped) || nestedResults.contains(where: \.usedSibling), retainedFiles: retained + nestedResults.flatMap(\.retainedFiles), workingConflicts: workingConflicts + nestedResults.flatMap(\.workingConflicts), fileReceipts: allChoices,
      excludedSubmodules: moduleChoices.filter { $0.1 != .required }.map { $0.0 } + nestedResults.flatMap(\.excludedSubmodules))
    try ArrivalGitRestoreAuthority.withMutation { try checkChoices() }
    if !ports.deferOffer { try await ports.offer(result) }
    try ArrivalGitRestoreAuthority.withMutation {}
    return result
  }

  private static func nestedLocations(trees: [CloudArrivalRepositoryFacts.Worktree],
    state: CloudArrivalGitRestoreJournal.State, ports: ArrivalGitRestorePorts) throws -> [ArrivalGitRestoreTreeLocation] {
    try trees.enumerated().map { n, tree in
      .init(path: tree.path, original: state.trees[n].staging, current: try currentLocation(state.trees[n]),
        published: try ports.publicationLocation(state.trees[n].destination))
    } + ports.ancestorLocations
  }

  private static func saveJournal(_ state: CloudArrivalGitRestoreJournal.State,
    journal: CloudArrivalGitRestoreJournal, ports: ArrivalGitRestorePorts) throws {
    var durable = state
    durable.trees = try state.trees.map { tree in
      .init(worktreeId: tree.worktreeId, staging: try ports.publicationLocation(tree.staging),
        destination: try ports.publicationLocation(tree.destination), published: tree.published)
    }
    try journal.save(durable)
  }

  /// Verifies the reconstructed snapshot independently of journal phase. Used again on every resumed publish.
  @concurrent public static func verify(_ capture: ArrivalGitCaptureResult, state: CloudArrivalGitRestoreJournal.State,
    ports: ArrivalGitRestorePorts) async throws {
    try validate(capture)
    let facts = capture.facts
    let trees = try restoreTrees(facts, primary: ports.primaryWorktreeId)
    guard state.trees.count == trees.count, state.isBare == facts.worktrees.isEmpty, !state.trees.isEmpty else { throw ArrivalGitRestoreFailure.invalidManifest }
    guard state.placements.count == trees.reduce(0, { $0 + $1.files.count }) else { throw ArrivalGitRestoreFailure.verification }
    for tree in trees {
      for file in tree.files {
        guard let item = state.placements.first(where: { $0.worktreeId == tree.worktreeId && $0.recordId == file.recordId }),
          sameSpelling(item.original, try suffix(file.path, tree.path)) else { throw ArrivalGitRestoreFailure.verification }
      }
    }
    let root = try currentLocation(state.trees[0])
    try owned(location: root, transaction: state.transaction, resolve: ports.relocateSavedLocation)
    _ = try await command(root, ["fsck", "--strict", "--full"], ports)
    for id in objectIds(facts) {
      guard try await exists(id, root, ports) else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    }
    let refs = try parseRefs(try await command(root, ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"], ports), format: facts.objectFormat)
    var expected = state.refs
    expected += trees[0].localRefs
    if let newest = facts.stashes.first { expected.append(.init(name: "refs/stash", oid: newest.oid, symbolicTarget: nil)) }
    guard Set(refs.map(refKey)) == Set(expected.map(refKey)) else { throw ArrivalGitRestoreFailure.verification }
    if !facts.stashes.isEmpty {
      let log = try await command(root, ["reflog", "show", "--format=%H%x00%gs", "-z", "refs/stash"], ports)
      let fields = try strings(log, separator: 0)
      guard fields.count == facts.stashes.count * 2 else { throw ArrivalGitRestoreFailure.verification }
      for (n, stash) in facts.stashes.enumerated() {
        guard fields[n * 2] == stash.oid, fields[n * 2 + 1] == stash.message else { throw ArrivalGitRestoreFailure.verification }
        let row = try await command(root, ["rev-list", "--parents", "-n", "1", stash.oid], ports)
        let parents = try text(row).split(whereSeparator: \.isWhitespace).map(String.init)
        guard parents == [stash.oid, stash.baseOid, stash.indexOid] + (stash.untrackedOid.map { [$0] } ?? []) else {
          throw ArrivalGitRestoreFailure.verification
        }
      }
    }
    for (n, tree) in trees.enumerated() {
      let slot = state.trees[n]
      let path = try currentLocation(slot)
      let admin = try adminDirectory(n, state, create: false)
      if !state.isBare {
        let actualIndex = try await command(path, ["ls-files", "--stage", "--debug", "-z"], ports, admin: admin)
        guard try parseIndex(actualIndex).sorted() == tree.indexEntries.map(indexKey).sorted() else { throw ArrivalGitRestoreFailure.verification }
      }
      let head = try await ports.git.run(at: path, gitDirectory: admin, arguments: ["rev-parse", "--verify", "--quiet", "HEAD"], input: Data())
      if let id = tree.head.oid {
        guard head.status == 0, try text(head.bytes).trimmingCharacters(in: .newlines) == id else { throw ArrivalGitRestoreFailure.verification }
      } else if head.status == 0 { throw ArrivalGitRestoreFailure.verification }
      for entry in tree.indexEntries where entry.mode != "160000" && !entry.oid.allSatisfy({ $0 == "0" }) {
        let type = try await command(root, ["cat-file", "-t", entry.oid], ports)
        guard try text(type).trimmingCharacters(in: .newlines) == "blob" else { throw ArrivalGitRestoreFailure.verification }
      }
      for file in tree.files {
        let relative = try placed(file.recordId, treeId: tree.worktreeId, state: state)
        let url = relative.reduce(path) { $0.appendingPathComponent($1) }
        guard try ArrivalGitRestoreAuthority.localDisposition(file.path) == .required else {
          guard try absent(path, relative: relative.joined(separator: "/")) else { throw ArrivalGitRestoreFailure.verification }
          continue
        }
        guard let actual = try await ArrivalRepositoryNativeFiles().fact(at: url), actual.sha256 == file.sha256,
          actual.bytes == file.bytes else { throw ArrivalGitRestoreFailure.verification }
        if let target = file.symlinkTarget {
          guard (safeLink(target, relative: relative) && !hasCollision(tree.worktreeId, state)) ? actual.symlinkTarget == target : actual.symlinkTarget == nil else { throw ArrivalGitRestoreFailure.verification }
        } else {
          guard actual.symlinkTarget == nil, actual.mode & 0o777 == file.mode & 0o777,
            actual.modifiedNanoseconds == file.modifiedNanoseconds else { throw ArrivalGitRestoreFailure.verification }
        }
      }
      for deleted in tree.deletedPaths {
        let relative = try suffix(deleted, tree.path).joined(separator: "/")
        guard try absent(path, relative: relative) else { throw ArrivalGitRestoreFailure.verification }
      }
      if n > 0 {
        let expectedLink = "gitdir: " + (try ports.publicationLocation(state.trees[0].destination)).appendingPathComponent(".git/worktrees/td-" + String(n)).path + "\n"
        guard try readSmall(path.appendingPathComponent(".git")) == Data(expectedLink.utf8),
          try readSmall(admin.appendingPathComponent("commondir")) == Data("../..\n".utf8),
          try readSmall(admin.appendingPathComponent("gitdir")) == Data((try ports.publicationLocation(slot.destination).appendingPathComponent(".git").path + "\n").utf8) else { throw ArrivalGitRestoreFailure.verification }
      }
      for child in facts.submodules where (try? suffix(child.path, tree.path)) != nil {
        let childRelative = try suffix(child.path, tree.path).joined(separator: "/")
        guard try ArrivalGitRestoreAuthority.localDisposition(child.path) == .required else {
          guard try absent(path, relative: childRelative) else { throw ArrivalGitRestoreFailure.verification }
          continue
        }
        let sub = path.appendingPathComponent(childRelative)
        let admin: URL?
        if let readback = ports.verifiedSubmoduleReadback {
          let request = ArrivalGitRestoreNestedRequest(child: child, destination: sub, originalParent: slot.staging,
            currentParent: path, publishedParent: try ports.publicationLocation(slot.destination), parentPath: tree.path,
            locations: try nestedLocations(trees: trees, state: state, ports: ports))
          let verified = try await readback(request)
          _ = try ArrivalNativeSystemPath.directory(verified.admin.path)
          if let expected = verified.gitFile {
            guard try readSmall(sub.appendingPathComponent(".git")) == expected else { throw ArrivalGitRestoreFailure.verification }
          } else { _ = try ArrivalNativeSystemPath.directory(sub.appendingPathComponent(".git").path) }
          admin = verified.admin
        } else {
          _ = try ArrivalNativeSystemPath.directory(sub.appendingPathComponent(".git").path)
          admin = nil
        }
        let id = try await command(sub, ["rev-parse", "--verify", "HEAD"], ports, admin: admin)
        guard try text(id).trimmingCharacters(in: .newlines) == child.oid else { throw ArrivalGitRestoreFailure.waiting(.submodule) }
        _ = try await command(sub, ["fsck", "--strict", "--full"], ports, admin: admin)
      }
    }
    for lfs in facts.lfs {
      let url = try commonDirectory(state).appendingPathComponent("lfs/objects/" + String(lfs.oid.prefix(2)) + "/" + String(lfs.oid.dropFirst(2).prefix(2)) + "/" + lfs.oid)
      guard let file = try await ArrivalRepositoryNativeFiles().fact(at: url), file.sha256 == lfs.oid,
        file.bytes == lfs.size, file.symlinkTarget == nil else { throw ArrivalGitRestoreFailure.verification }
    }
  }

  /// Shape the already signed outer metadata as a range reader input. This is not a history
  /// pack or a new original; all identity, epoch, lengths and slice hashes come from that Entry.
  public static func metadataFile(_ entry: ArrivalEntry) throws -> ArrivalGitCaptureFile {
    try entry.validate()
    guard entry.kind == "code", entry.payloadType == "td-arrival-code-1", entry.storageClass == .secrets,
      entry.removed == nil else { throw ArrivalGitRestoreFailure.invalidManifest }
    return .init(entryId: entry.recordId, versionId: entry.versionId, role: .history, bytes: entry.rawBytes,
      sha256: entry.rawSha256, prerequisites: [], full: true, storageClass: entry.storageClass, slices: entry.slices)
  }

  /// Structural validation is also used before the true writer reserves transitive child roots.
  public static func validateSnapshot(_ capture: ArrivalGitCaptureResult) throws { try validate(capture) }

  private static func validate(_ capture: ArrivalGitCaptureResult) throws {
    let f = capture.facts
    guard !f.repoId.isEmpty, !f.snapshotId.isEmpty, !f.repoId.contains("\0"), !f.snapshotId.contains("\0"), f.sourceStable, ["sha1", "sha256"].contains(f.objectFormat),
      f.worktrees.isEmpty || (f.worktrees[0].path == f.path && f.worktrees[0].head == f.head), Set(f.worktrees.map(\.worktreeId)).count == f.worktrees.count,
      Set(capture.files.map(\.entryId)).count == capture.files.count else { throw ArrivalGitRestoreFailure.invalidManifest }
    try f.path.validate()
    for id in objectIds(f) { guard oid(id, f.objectFormat) else { throw ArrivalGitRestoreFailure.invalidManifest } }
    guard Set(f.refs.map(\.name)).count == f.refs.count else { throw ArrivalGitRestoreFailure.invalidManifest }
    for ref in f.refs + f.worktrees.flatMap(\.localRefs) {
      guard validRef(ref.name), oid(ref.oid, f.objectFormat), ref.symbolicTarget.map(validRef) ?? true else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    guard f.refs.first(where: { $0.name == "refs/stash" })?.oid == f.stashes.first?.oid else { throw ArrivalGitRestoreFailure.invalidManifest }
    for (n, stash) in f.stashes.enumerated() {
      guard stash.ordinal == n, stash.at >= 0, !stash.message.contains(where: { "\0\r\n".contains($0) }) else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    for tree in f.worktrees {
      try tree.path.validate()
      if let ref = tree.head.ref { guard validRef(ref) else { throw ArrivalGitRestoreFailure.invalidManifest } }
      let paths = Set(tree.files.map { hash(Data($0.path.template.utf8)) })
      guard paths.count == tree.files.count, Set(tree.workingFiles) == Set(tree.files.map(\.recordId)) else { throw ArrivalGitRestoreFailure.invalidManifest }
      for entry in tree.indexEntries {
        _ = try relative(entry.path)
        guard ["100644", "100755", "120000", "160000"].contains(entry.mode), (0...3).contains(entry.stage),
          oid(entry.oid, f.objectFormat), entry.flags & 0x9fff0000 == 0 else { throw ArrivalGitRestoreFailure.invalidManifest }
      }
      for file in tree.files {
        _ = try suffix(file.path, tree.path)
        let payload = try captureFile(file.recordId, role: .workingFile, in: capture)
        guard file.bytes >= 0, file.modifiedNanoseconds >= 0, oid(file.sha256, "sha256"), payload.bytes.value == file.bytes,
          payload.sha256 == file.sha256 else { throw ArrivalGitRestoreFailure.invalidManifest }
        if let target = file.symlinkTarget {
          guard !target.contains("\0"), hash(Data(target.utf8)) == file.sha256, Int64(target.utf8.count) == file.bytes else { throw ArrivalGitRestoreFailure.invalidManifest }
        }
      }
      for deleted in tree.deletedPaths { _ = try suffix(deleted, tree.path); guard !paths.contains(hash(Data(deleted.template.utf8))) else { throw ArrivalGitRestoreFailure.invalidManifest } }
    }
    for file in capture.files {
      guard file.storageClass == .secrets, oid(file.sha256, "sha256"), file.bytes.value >= 0,
        !file.full || file.prerequisites.isEmpty else { throw ArrivalGitRestoreFailure.invalidManifest }
      var length: Int64 = 0
      for slice in file.slices {
        guard slice.length.value > 0, slice.length.value <= Int64(CloudArrivalBundle.maximumFileSliceBytes),
          slice.offset.value == 0, slice.partNumber > 0, oid(slice.sha256, "sha256"),
          length <= file.bytes.value - slice.length.value else { throw ArrivalGitRestoreFailure.invalidManifest }
        try CloudArrivalWire.uuid(slice.bundleId)
        length += slice.length.value
      }
      guard length == file.bytes.value, file.prerequisites.allSatisfy({ oid($0, f.objectFormat) }) else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    for lfs in f.lfs {
      let payload = try captureFile(lfs.recordId, role: .lfs, in: capture)
      guard oid(lfs.oid, "sha256"), payload.sha256 == lfs.oid, payload.bytes.value == lfs.size else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    for remote in f.remotes {
      let sanitized = try CloudArrivalRepository.sanitizeRemote(remote.url)
      guard sanitized.secret == nil, validRemoteName(remote.name) else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
    for child in f.submodules {
      try child.path.validate()
      guard oid(child.oid, f.objectFormat), f.worktrees.contains(where: { (try? suffix(child.path, $0.path)) != nil }) else { throw ArrivalGitRestoreFailure.invalidManifest }
    }
  }

  private static func assemble(_ file: ArrivalGitCaptureFile, directory: URL, ports: ArrivalGitRestorePorts) async throws -> URL {
    let folder = try ArrivalNativeSystemPath.directory(directory.path)
    let name = "raw-" + hash(Data((file.entryId + "\0" + file.versionId).utf8))
    let url = directory.appendingPathComponent(name)
    if try folder.infoIfPresent(name) != nil {
      guard let fact = try await ArrivalRepositoryNativeFiles().fact(at: url), fact.sha256 == file.sha256,
        fact.bytes == file.bytes.value, fact.symlinkTarget == nil else { throw ArrivalGitRestoreFailure.verification }
      return url
    }
    let temporary = name + "-" + UUID().uuidString
    let fd = openat(folder.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    defer { close(fd); unlinkat(folder.fd, temporary, 0) }
    var digest = SHA256()
    var offset: Int64 = 0
    for slice in file.slices {
      var sliceDigest = SHA256()
      var remaining = slice.length.value
      while remaining > 0 {
        try Task.checkCancellation()
        let maximum = Int(min(remaining, Int64(CloudArrivalBundle.readBufferBytes)))
        let bytes = try await ports.read(file, offset, maximum)
        guard !bytes.isEmpty, bytes.count <= maximum else { throw ArrivalGitRestoreFailure.waiting(.objects) }
        try CloudBackupDirectory.writeAll(fd, bytes)
        digest.update(data: bytes); sliceDigest.update(data: bytes)
        offset += Int64(bytes.count); remaining -= Int64(bytes.count)
      }
      guard hex(sliceDigest.finalize()) == slice.sha256 else { throw ArrivalGitRestoreFailure.verification }
    }
    guard offset == file.bytes.value, hex(digest.finalize()) == file.sha256 else { throw ArrivalGitRestoreFailure.verification }
    try ArrivalGitRestoreAuthority.withMutation {
      guard fsync(fd) == 0, renameat(folder.fd, temporary, folder.fd, name) == 0, fsync(folder.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    }
    return url
  }

  private static func restoreStashes(_ f: CloudArrivalRepositoryFacts, _ root: URL, common: URL, _ ports: ArrivalGitRestorePorts) async throws {
    guard let newest = f.stashes.first else { return }
    _ = try await command(root, ["update-ref", "refs/stash", newest.oid], ports)
    var previous = String(repeating: "0", count: f.objectFormat == "sha256" ? 64 : 40)
    var log = ""
    for stash in f.stashes.reversed() {
      log += previous + " " + stash.oid + " Arrival <arrival@invalid> " + String(stash.at / 1000) + " +0000\t" + stash.message + "\n"
      previous = stash.oid
    }
    try replace(common.appendingPathComponent("logs/refs/stash"), Data(log.utf8))
  }

  /// A fresh semantic index deliberately invalidates stat caches. Capture carries no raw index bytes, so its
  /// source indexSha256 is audit-only, never falsely reported equal to a reconstructed index's checksum.
  private static func indexBytes(_ entries: [CloudArrivalRepositoryFacts.IndexEntry], format: String) throws -> Data {
    guard entries.count <= Int(UInt32.max) else { throw ArrivalGitRestoreFailure.invalidManifest }
    let ordered = entries.sorted { a, b in a.path == b.path ? a.stage < b.stage : a.path.utf8.lexicographicallyPrecedes(b.path.utf8) }
    guard Set(ordered.map { $0.path + "\0" + String($0.stage) }).count == ordered.count else { throw ArrivalGitRestoreFailure.invalidManifest }
    var output = Data("DIRC".utf8)
    func be(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    output.append(be(3)); output.append(be(UInt32(ordered.count)))
    for e in ordered {
      let start = output.count
      for _ in 0..<6 { output.append(be(0)) }
      guard let mode = UInt32(e.mode, radix: 8) else { throw ArrivalGitRestoreFailure.invalidManifest }
      output.append(be(mode))
      for _ in 0..<3 { output.append(be(0)) }
      output.append(try unhex(e.oid))
      let extended = UInt16((e.flags >> 16) & 0x6000)
      let flags = UInt16(e.flags & 0x8000) | UInt16(e.stage << 12) | UInt16(min(4095, e.path.utf8.count)) | (extended == 0 ? 0 : 0x4000)
      output.append(UInt8(flags >> 8)); output.append(UInt8(flags & 255))
      if extended != 0 { output.append(UInt8(extended >> 8)); output.append(UInt8(extended & 255)) }
      output.append(Data(e.path.utf8)); output.append(0)
      while (output.count - start) % 8 != 0 { output.append(0) }
    }
    if format == "sha256" { output.append(Data(SHA256.hash(data: output))) }
    else { output.append(Data(Insecure.SHA1.hash(data: output))) }
    return output
  }
  private static func indexKey(_ e: CloudArrivalRepositoryFacts.IndexEntry) -> String {
    [e.path, e.mode, e.oid, String(e.stage), String(e.flags & 0x60008000)].joined(separator: "\0")
  }
  private static func parseIndex(_ data: Data) throws -> [String] {
    var remaining = data[...]
    var result: [String] = []
    while !remaining.isEmpty {
      guard let zero = remaining.firstIndex(of: 0), let row = String(data: Data(remaining[..<zero]), encoding: .utf8),
        let tab = row.firstIndex(of: "\t") else { throw ArrivalGitRestoreFailure.verification }
      let fields = row[..<tab].split(separator: " ").map(String.init)
      remaining = remaining[remaining.index(after: zero)...]
      var debug = Data()
      for _ in 0..<5 {
        guard let end = remaining.firstIndex(of: 10) else { throw ArrivalGitRestoreFailure.verification }
        debug.append(contentsOf: remaining[...end]); remaining = remaining[remaining.index(after: end)...]
      }
      let details = try text(debug)
      guard fields.count == 3, let stage = Int(fields[2]), let range = details.range(of: "flags: "),
        let flags = UInt32(details[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines), radix: 16) else { throw ArrivalGitRestoreFailure.verification }
      result.append(indexKey(.init(path: String(row[row.index(after: tab)...]), mode: fields[0], oid: fields[1], stage: stage, flags: flags)))
    }
    return result
  }

  private static func resolveSymbolicRefs(_ references: [CloudArrivalRepositoryFacts.Reference]) throws -> [CloudArrivalRepositoryFacts.Reference] {
    guard Set(references.map(\.name)).count == references.count else { throw ArrivalGitRestoreFailure.invalidManifest }
    let byName = Dictionary(uniqueKeysWithValues: references.map { ($0.name, $0) })
    return try references.map { ref in
      var tip = ref
      var visited = Set<String>()
      while let target = tip.symbolicTarget {
        guard visited.insert(tip.name).inserted, let next = byName[target] else { throw ArrivalGitRestoreFailure.invalidManifest }
        tip = next
      }
      return .init(name: ref.name, oid: tip.oid, symbolicTarget: ref.symbolicTarget)
    }
  }
  private static func isRepository(_ directory: CloudBackupDirectory) throws -> Bool {
    if let marker = try directory.infoIfPresent(".git") {
      guard marker.st_mode & S_IFMT != S_IFLNK else { throw ArrivalGitRestoreFailure.unsafePath }
      return true
    }
    return try directory.infoIfPresent("HEAD") != nil && directory.infoIfPresent("objects") != nil
  }
  private static func restoreTrees(_ f: CloudArrivalRepositoryFacts, primary: String?) throws -> [CloudArrivalRepositoryFacts.Worktree] {
    if !f.worktrees.isEmpty {
      guard let primary else { return f.worktrees }
      guard let tree = f.worktrees.first(where: { $0.worktreeId == primary }) else { throw ArrivalGitRestoreFailure.invalidManifest }
      return [tree] + f.worktrees.filter { $0.worktreeId != primary }
    }
    guard primary == nil else { throw ArrivalGitRestoreFailure.invalidManifest }
    return [.init(worktreeId: f.repoId, path: f.path, head: f.head, branch: f.head.ref, localRefs: [],
      indexEntries: [], workingFiles: [], deletedPaths: [], files: [], indexSha256: nil)]
  }
  private static func commonDirectory(_ state: CloudArrivalGitRestoreJournal.State) throws -> URL {
    let root = try currentLocation(state.trees[0])
    return state.isBare ? root : root.appendingPathComponent(".git")
  }
  private static func sameSpelling(_ a: [String], _ b: [String]) -> Bool {
    Array(a.joined(separator: "/").utf8) == Array(b.joined(separator: "/").utf8)
  }
  private static func hasCollision(_ treeId: String, _ state: CloudArrivalGitRestoreJournal.State) -> Bool {
    state.placements.contains { $0.worktreeId == treeId && !sameSpelling($0.original, $0.relative) }
  }
  private static func placed(_ id: String, treeId: String, state: CloudArrivalGitRestoreJournal.State) throws -> [String] {
    guard let item = state.placements.first(where: { $0.worktreeId == treeId && $0.recordId == id }) else { throw ArrivalGitRestoreFailure.verification }
    _ = try relative(item.relative.joined(separator: "/"))
    return item.relative
  }
  private static func placement(_ original: [String], treeId: String, recordId: String, root: URL,
    previous: [CloudArrivalGitRestoreJournal.Placement]) throws -> [String] {
    var folder = try ArrivalNativeSystemPath.directory(root.path)
    var projected: [String] = []
    for (n, name) in original.enumerated() {
      var chosen = name
      let names = try folder.names()
      let alias = try folder.infoIfPresent(name) != nil && !names.contains { Array($0.utf8) == Array(name.utf8) }
      let occupied = previous.contains { item in
        item.worktreeId == treeId && item.relative.count > n && sameSpelling(Array(item.relative.prefix(n + 1)), projected + [name])
          && !sameSpelling(Array(item.original.prefix(n + 1)), Array(original.prefix(n + 1)))
      }
      if alias || occupied {
        let base = "td-arrival-" + String(hash(Data(original.prefix(n + 1).joined(separator: "/").utf8)).prefix(24))
        chosen = base
        var ordinal = 0
        while previous.contains(where: { item in
          item.worktreeId == treeId && item.relative.count > n && sameSpelling(Array(item.relative.prefix(n + 1)), projected + [chosen])
            && !sameSpelling(Array(item.original.prefix(n + 1)), Array(original.prefix(n + 1)))
        }) {
          ordinal += 1
          chosen = base + "-" + String(ordinal)
        }
      }
      projected.append(chosen)
      if n < original.count - 1 {
        if try folder.infoIfPresent(chosen) == nil { _ = try folder.createDirectory(chosen) }
        folder = try folder.directory(chosen)
      } else if try folder.infoIfPresent(chosen) == nil {
        // Reserve the name before the next file is planned; the filesystem itself decides case/Unicode aliasing.
        try folder.writeNew(chosen, bytes: Data())
      }
    }
    return projected
  }
  private static func absent(_ root: URL, relative: String) throws -> Bool {
    let parts = try self.relative(relative)
    var directory = try ArrivalNativeSystemPath.directory(root.path)
    for (n, part) in parts.enumerated() {
      guard try directory.infoIfPresent(part) != nil else { return true }
      if n == parts.count - 1 { return false }
      directory = try directory.directory(part)
    }
    return false
  }

  private static func adminDirectory(_ n: Int, _ state: CloudArrivalGitRestoreJournal.State, create: Bool) throws -> URL {
    let common = try commonDirectory(state)
    if n == 0 { return common }
    let relative = "worktrees/td-" + String(n)
    let directory = try ArrivalNativeSystemPath.directory(common.path)
    let (parent, name) = try directory.parent(of: relative, create: create)
    if create, try parent.infoIfPresent(name) == nil { _ = try parent.createDirectory(name) }
    _ = try parent.directory(name)
    return common.appendingPathComponent(relative)
  }
  private static func currentLocation(_ tree: CloudArrivalGitRestoreJournal.Tree) throws -> URL {
    let parent = try ArrivalNativeSystemPath.directory(tree.staging.deletingLastPathComponent().path)
    return try parent.infoIfPresent(tree.staging.lastPathComponent) != nil ? tree.staging : tree.destination
  }
  private static func sameLocation(_ a: URL, _ b: URL) -> Bool {
    // Foundation adds a directory hint after creation. The journal binds the exact path bytes,
    // independent of that hint, without folding case/Unicode or resolving a symlink.
    a.isFileURL && b.isFileURL && a.path.utf8.elementsEqual(b.path.utf8)
  }
  private static func safeLocation(_ url: URL, createParents: Bool = false) throws {
    let components = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
    // Standardization rewrites /private/var to /var only once the destination exists.
    // Check lexical traversal here; descriptor-relative O_NOFOLLOW checks every parent below.
    guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/",
      !url.lastPathComponent.contains(where: { "\0\n\r".contains($0) }),
      components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw ArrivalGitRestoreFailure.unsafePath }
    if createParents {
      let filesystem = try ArrivalNativeSystemPath.directory("/")
      _ = try filesystem.parent(of: String(ArrivalNativeSystemPath.path(url.path).dropFirst()), create: true)
    } else { _ = try ArrivalNativeSystemPath.directory(url.deletingLastPathComponent().path) }
  }
  private static func makeOwnedDirectory(_ url: URL, token: String) throws {
    let parent = try ArrivalNativeSystemPath.directory(url.deletingLastPathComponent().path)
    if try parent.infoIfPresent(url.lastPathComponent) == nil {
      let directory = try parent.createDirectory(url.lastPathComponent)
      try directory.writeNew(".td-arrival-owner", bytes: Data(token.utf8))
      guard fsync(parent.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    } else {
      if (try? readSmall(url.appendingPathComponent(".td-arrival-owner"))) != Data(token.utf8) {
        try owned(location: url, transaction: token)
      }
    }
  }
  private static func owned(location: URL, transaction: String, resolve: (URL) throws -> URL = { $0 }) throws {
    let folder = try ArrivalNativeSystemPath.directory(location.path)
    guard let info = try folder.infoIfPresent(".git") else {
      guard try readSmall(location.appendingPathComponent("td-arrival-owner")) == Data(transaction.utf8) else { throw ArrivalGitRestoreFailure.unsafePath }
      return
    }
    let marker: URL
    if info.st_mode & S_IFMT == S_IFDIR { marker = location.appendingPathComponent(".git/td-arrival-owner") }
    else {
      let value = try text(readSmall(location.appendingPathComponent(".git")))
      guard value.hasPrefix("gitdir: /"), value.hasSuffix("\n") else { throw ArrivalGitRestoreFailure.unsafePath }
      marker = URL(fileURLWithPath: String(value.dropFirst(8).dropLast())).appendingPathComponent("td-arrival-owner")
    }
    guard try readSmall(resolve(marker)) == Data(transaction.utf8) else { throw ArrivalGitRestoreFailure.unsafePath }
  }
  private static func removePlanningMarker(_ root: URL) throws {
    let folder = try ArrivalNativeSystemPath.directory(root.path)
    if try folder.infoIfPresent(".td-arrival-owner") != nil {
      try ArrivalGitRestoreAuthority.withMutation {
        guard unlinkat(folder.fd, ".td-arrival-owner", 0) == 0, fsync(folder.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
      }
    }
  }
  private static func refuseGitLinks(_ url: URL) throws {
    let folder = try ArrivalNativeSystemPath.directory(url.path)
    for name in try folder.names() {
      let info = try folder.info(name)
      guard info.st_mode & S_IFMT != S_IFLNK else { throw ArrivalGitRestoreFailure.unsafePath }
      if info.st_mode & S_IFMT == S_IFDIR { try refuseGitLinks(url.appendingPathComponent(name)) }
    }
  }
  private static func syncTree(_ url: URL) throws {
    try Task.checkCancellation()
    let folder = try ArrivalNativeSystemPath.directory(url.path)
    for name in try folder.names() {
      try Task.checkCancellation()
      let info = try folder.info(name)
      if info.st_mode & S_IFMT == S_IFDIR { try syncTree(url.appendingPathComponent(name)) }
      else if info.st_mode & S_IFMT == S_IFREG {
        let fd = try folder.file(name)
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
      }
    }
    guard fsync(folder.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
  }
  private static func replace(_ path: URL, _ bytes: Data) throws {
    try ArrivalGitRestoreAuthority.withMutation {
      let root = try ArrivalNativeSystemPath.directory("/")
      let (parent, name) = try root.parent(of: String(ArrivalNativeSystemPath.path(path.path).dropFirst()), create: true)
      let temp = ".arrival-" + UUID().uuidString
      try parent.writeNew(temp, bytes: bytes)
      defer { unlinkat(parent.fd, temp, 0) }
      guard renameat(parent.fd, temp, parent.fd, name) == 0, fsync(parent.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    }
  }
  private static func readSmall(_ url: URL) throws -> Data {
    let parent = try ArrivalNativeSystemPath.directory(url.deletingLastPathComponent().path)
    let fd = try parent.file(url.lastPathComponent)
    defer { close(fd) }
    let data = try CloudBackupDirectory.readChunk(fd, maximum: 1_048_577)
    guard data.count <= 1_048_576 else { throw ArrivalGitRestoreFailure.invalidManifest }
    return data
  }
  private static func copyVerified(_ raw: URL, parent: CloudBackupDirectory, name: String, mode: mode_t, requiredPath: PortablePath? = nil) throws {
    let source = try ArrivalNativeSystemPath.directory(raw.deletingLastPathComponent().path)
    let input = try source.file(raw.lastPathComponent)
    defer { close(input) }
    let temporary = ".arrival-" + UUID().uuidString
    let fd = openat(parent.fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    defer { close(fd); unlinkat(parent.fd, temporary, 0) }
    while true {
      try Task.checkCancellation()
      let data = try CloudBackupDirectory.readChunk(input, maximum: CloudArrivalBundle.readBufferBytes)
      if data.isEmpty { break }
      try CloudBackupDirectory.writeAll(fd, data)
    }
    try ArrivalGitRestoreAuthority.withMutation {
      if let requiredPath {
        guard try ArrivalGitRestoreAuthority.localDisposition(requiredPath) == .required else { throw ArrivalGitRestoreFailure.verification }
      }
      guard fchmod(fd, mode) == 0, fsync(fd) == 0,
        renameat(parent.fd, temporary, parent.fd, name) == 0, fsync(parent.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    }
  }
  private static func captureFile(_ id: String, role: ArrivalGitCaptureFile.Role, in c: ArrivalGitCaptureResult) throws -> ArrivalGitCaptureFile {
    guard let file = c.files.first(where: { $0.entryId == id && $0.role == role }) else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    return file
  }
  private static func suffix(_ child: PortablePath, _ root: PortablePath) throws -> [String] {
    try child.validate(); try root.validate()
    guard child.anchor == root.anchor, child.projectId == root.projectId, child.rootId == root.rootId,
      child.segments.starts(with: root.segments), child.segments.count > root.segments.count else { throw ArrivalGitRestoreFailure.unsafePath }
    return try relative(child.segments.dropFirst(root.segments.count).joined(separator: "/"))
  }
  private static func relative(_ path: String) throws -> [String] {
    let parts = try CloudBackupPaths.components(path)
    guard parts.allSatisfy({ $0.lowercased() != ".git" && !$0.contains("\0") }) else { throw ArrivalGitRestoreFailure.unsafePath }
    return parts
  }
  private static func safeLink(_ target: String, relative: [String]) -> Bool {
    guard !target.isEmpty, !target.hasPrefix("/"), !target.contains("\\"), !target.contains("\0") else { return false }
    var path = Array(relative.dropLast())
    for part in target.split(separator: "/") {
      if part == "." { continue }
      if part == ".." { if path.isEmpty { return false }; path.removeLast() }
      else { if part.lowercased() == ".git" { return false }; path.append(String(part)) }
    }
    return !path.isEmpty
  }
  private static func localRef(_ name: String) -> Bool {
    name.hasPrefix("refs/worktree/") || name.hasPrefix("refs/bisect/") || name.hasPrefix("refs/rewritten/")
  }
  private static func validRef(_ name: String) -> Bool {
    guard name.hasPrefix("refs/"), !name.contains(".."), !name.contains("@{"), !name.contains("//"),
      !name.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 || "~^:?*[\\".unicodeScalars.contains($0) }) else { return false }
    return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".") && !$0.hasSuffix(".lock") }
  }
  private static func validRemoteName(_ name: String) -> Bool { validRef("refs/remotes/" + name + "/head") }
  private static func networkRemote(_ value: String) -> Bool {
    let host: String?
    if value.contains("://") {
      guard let url = URLComponents(string: value), ["https", "ssh"].contains(url.scheme?.lowercased() ?? "") else { return false }
      host = url.host
    } else if let colon = value.firstIndex(of: ":"), !value[..<colon].contains("/"), !value.hasPrefix("-") {
      host = value[..<colon].split(separator: "@").last.map(String.init)
    } else { return false }
    guard let host = host?.lowercased(), host.contains("."), !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
      !host.hasSuffix(".lan"), !host.hasSuffix(".internal"), !host.contains(":"),
      !host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) else { return false }
    return true
  }
  private static func slug(_ value: String) -> String {
    let result = value.lowercased().unicodeScalars.map { scalar -> String in
      (97...122).contains(scalar.value) || (48...57).contains(scalar.value) || scalar == "-" ? String(scalar) : "-"
    }.joined()
    return "device-" + String(result.prefix(48)) + "-" + String(hash(Data(value.utf8)).prefix(8))
  }
  private static func objectIds(_ f: CloudArrivalRepositoryFacts) -> Set<String> {
    var ids = Set(f.requiredObjectIds + f.refs.map(\.oid) + f.worktrees.flatMap { $0.localRefs.map(\.oid) })
    if let head = f.head.oid { ids.insert(head) }
    for tree in f.worktrees {
      if let head = tree.head.oid { ids.insert(head) }
      ids.formUnion(tree.indexEntries.filter { $0.mode != "160000" && !$0.oid.allSatisfy({ $0 == "0" }) }.map(\.oid))
    }
    for stash in f.stashes { ids.formUnion([stash.oid, stash.baseOid, stash.indexOid]); if let id = stash.untrackedOid { ids.insert(id) } }
    return ids
  }
  private static func oid(_ value: String, _ format: String) -> Bool {
    value.count == (format == "sha256" ? 64 : 40) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private static func refKey(_ r: CloudArrivalRepositoryFacts.Reference) -> String { [r.name, r.oid, r.symbolicTarget ?? ""].joined(separator: "\0") }
  private static func parseRefs(_ data: Data, format: String) throws -> [CloudArrivalRepositoryFacts.Reference] {
    try strings(data, separator: 10).map { row in
      let fields = row.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
      guard fields.count == 3, validRef(fields[0]), oid(fields[1], format), fields[2].isEmpty || validRef(fields[2]) else { throw ArrivalGitRestoreFailure.verification }
      return .init(name: fields[0], oid: fields[1], symbolicTarget: fields[2].isEmpty ? nil : fields[2])
    }
  }
  private static func text(_ data: Data) throws -> String {
    guard let text = String(data: data, encoding: .utf8) else { throw ArrivalGitRestoreFailure.invalidManifest }
    return text
  }
  private static func strings(_ data: Data, separator: UInt8) throws -> [String] {
    if data.isEmpty { return [] }
    var fields = data.split(separator: separator, omittingEmptySubsequences: false)
    if data.last == separator { fields.removeLast() }
    return try fields.map { try text(Data($0)) }
  }
  private static func hash(_ data: Data) -> String { CloudArrivalGitRestoreJournal.hash(data) }
  private static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
  private static func unhex(_ value: String) throws -> Data {
    let bytes = Array(value.utf8)
    guard bytes.count % 2 == 0 else { throw ArrivalGitRestoreFailure.invalidManifest }
    var data = Data()
    for n in stride(from: 0, to: bytes.count, by: 2) {
      guard let byte = UInt8(String(decoding: bytes[n..<n + 2], as: UTF8.self), radix: 16) else { throw ArrivalGitRestoreFailure.invalidManifest }
      data.append(byte)
    }
    return data
  }
  private static func exists(_ oid: String, _ root: URL, _ ports: ArrivalGitRestorePorts) async throws -> Bool {
    let answer = try await ports.git.run(at: root, gitDirectory: nil, arguments: ["cat-file", "-e", oid], input: Data())
    guard [0, 1, 128].contains(answer.status) else { throw ArrivalGitRestoreFailure.verification }
    return answer.status == 0
  }
  private static func ancestor(_ a: String, _ b: String, _ root: URL, _ ports: ArrivalGitRestorePorts) async throws -> Bool {
    let result = try await ports.git.run(at: root, gitDirectory: nil, arguments: ["merge-base", "--is-ancestor", a, b], input: Data())
    guard [0, 1].contains(result.status) else { throw ArrivalGitRestoreFailure.verification }
    return result.status == 0
  }
  @discardableResult private static func command(_ root: URL, _ args: [String], _ ports: ArrivalGitRestorePorts,
    admin: URL? = nil) async throws -> Data {
    try Task.checkCancellation()
    let result = try await ports.git.run(at: root, gitDirectory: admin, arguments: args, input: Data())
    guard result.status == 0 else { throw ArrivalGitRestoreFailure.waiting(.objects) }
    return result.bytes
  }
}

/// Local-only native implementation. Network/authentication remains the existing credential owner's injected
/// cloneObjects port. Source hooks, aliases, filters, templates and credential helpers are never imported.
public struct ArrivalGitRestoreNativeGit: ArrivalGitRestoreGitPort {
  public let scratch: URL
  public init(scratch: URL) { self.scratch = scratch }
  public func exportObjects(at root: URL, roots: [String], output: URL) async throws {
    try await ArrivalGitCaptureNativeGit(scratch: scratch).pack(at: root, roots: roots, prerequisites: [], output: output)
  }
  public func importPack(at root: URL, pack: URL) async throws {
    let output = scratch.appendingPathComponent(UUID().uuidString + ".out")
    defer { unlink(output.path) }
    do {
      try await CloudBackupGit.stream(ArrivalNativeSystemPath.url(root), ["index-pack", "--strict", "--stdin"],
        inputFile: ArrivalNativeSystemPath.url(pack), output: ArrivalNativeSystemPath.url(output), control: ArrivalNativeSystemPath.url(scratch))
    } catch CloudBackupError.incomplete { throw ArrivalGitRestoreFailure.waiting(.objects) }
  }
  public func run(at root: URL, gitDirectory: URL?, arguments: [String], input: Data) async throws -> ArrivalRepositoryCommandResult {
    guard ["init", "config", "update-ref", "symbolic-ref", "for-each-ref", "cat-file", "merge-base", "fsck", "reflog", "rev-list", "rev-parse", "ls-files", "diff-index"].contains(arguments.first ?? ""),
      !arguments.contains(where: { $0.contains("\0") }) else { throw ArrivalGitRestoreFailure.invalidManifest }
    let running = RestoreGitProcess()
    let task = Task.detached(priority: .utility) { [scratch] in
      _ = try ArrivalNativeSystemPath.directory(root.path)
      let folder = try ArrivalNativeSystemPath.directory(scratch.path)
      let name = UUID().uuidString
      let output = openat(folder.fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
      defer { close(output); unlinkat(folder.fd, name, 0) }
      try folder.writeNew(name + ".in", bytes: input)
      let source = try folder.file(name + ".in")
      defer { close(source); unlinkat(folder.fd, name + ".in", 0) }
      let process = running.process
      process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
      process.currentDirectoryURL = root
      let directoryArgs = gitDirectory.map { ["--git-dir=" + $0.path, "--work-tree=" + root.path] } ?? []
      process.arguments = ["-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", "-c", "gc.auto=0",
        "-c", "maintenance.auto=false", "-c", "protocol.allow=never", "-c", "core.logAllRefUpdates=false"] + directoryArgs + arguments
      process.environment = ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1", "GIT_NO_LAZY_FETCH": "1",
        "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": "", "GIT_ATTR_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "Arrival",
        "GIT_AUTHOR_EMAIL": "arrival@invalid", "GIT_COMMITTER_NAME": "Arrival", "GIT_COMMITTER_EMAIL": "arrival@invalid"]
      process.standardInput = FileHandle(fileDescriptor: source, closeOnDealloc: false)
      process.standardOutput = FileHandle(fileDescriptor: output, closeOnDealloc: false)
      process.standardError = FileHandle.nullDevice
      try running.start()
      process.waitUntilExit()
      try running.check()
      guard lseek(output, 0, SEEK_SET) == 0 else { throw ArrivalGitRestoreFailure.verification }
      let bytes = try FileHandle(fileDescriptor: output, closeOnDealloc: false).readToEnd() ?? Data()
      return ArrivalRepositoryCommandResult(status: process.terminationStatus, bytes: bytes)
    }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { running.cancel(); task.cancel() }
  }
}

private final class RestoreGitProcess: @unchecked Sendable {
  let process = Process()
  private let lock = NSLock()
  private var cancelled = false
  func start() throws {
    lock.lock(); defer { lock.unlock() }
    guard !cancelled else { throw CancellationError() }
    try process.run()
  }
  func check() throws {
    lock.lock(); defer { lock.unlock() }
    if cancelled { throw CancellationError() }
  }
  func cancel() {
    lock.lock(); defer { lock.unlock() }
    cancelled = true
    if process.isRunning { process.terminate() }
  }
}
