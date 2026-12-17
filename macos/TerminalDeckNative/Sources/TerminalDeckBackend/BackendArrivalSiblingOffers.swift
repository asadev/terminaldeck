import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// G15 borrows the retained session graph. It cannot launch, resume, send, or access the Bin.
public enum BackendArrivalSiblingOffers {
  public static func offer(_ result: ArrivalGitRestoreResult,
    sessions: BackendCompositionSessions, lifetime: CloudArrivalWriteLifetime) async throws {
    try await sessions.arrivalOfferSibling(result, lifetime: lifetime)
  }

  public enum Failure: Error, Equatable, Sendable {
    case unavailable, unverifiedSnapshot, changedDestination, corruptReceipt, busy, persistence
  }

  /// Local folder recovery evidence only. Session names, types, order and service aliases stay
  /// with their existing session ledger/projection; this receipt cannot start or list sessions.
  public struct Receipt: Codable, Equatable, Sendable {
    public let subject: String
    public let snapshotId: String
    public let destination: URL
    public let repositoryId: String
    public let destinationNode: String
  }

  /// Pure binding to existing owners. Construction does no IO. Composition retains this with
  /// its ordinary sessions and drops only the matching attachment's binding on detach.
  public struct Binding: Sendable {
    public let id: UUID
    public let subject: String
    public let directory: URL
    public let lifetime: CloudArrivalWriteLifetime
    public let code: BackendCodeBackupLedger
    public let authority: BackendArrivalW4AI.Authority
    public init(id: UUID, subject: String, directory: URL,
      lifetime: CloudArrivalWriteLifetime, code: BackendCodeBackupLedger, authority: BackendArrivalW4AI.Authority) {
      self.id = id
      self.subject = subject
      self.directory = directory
      self.lifetime = lifetime
      self.code = code
      self.authority = authority
    }
  }

  /// The receipt portion of the one session owner. All state is either durable receipt bytes
  /// or this attachment's revocable capability; no session/process/source store is duplicated.
  final class Owner: Sendable {
    let binding: Binding
    private let active = CloudArrivalWriteLifetime()
    init(binding: Binding) { self.binding = binding }
    func stop() { active.invalidate() }

    func offer(_ result: ArrivalGitRestoreResult, lifetime: CloudArrivalWriteLifetime) throws {
      guard binding.lifetime === lifetime, CloudArrivalWriteLifetime.current === lifetime,
        let restore = ArrivalGitRestoreAuthority.current else { throw BackendArrivalB6Unavailable.siblingOfferOwner }
      guard binding.authority.subject == binding.subject, binding.authority.lifetime === lifetime else {
        throw BackendArrivalB6Unavailable.siblingOfferOwner
      }
      try active.check()
      try binding.authority.checkSynchronous()
      guard !result.destinations.isEmpty,
        Set(result.destinations.map(\.path)).count == result.destinations.count else { throw ArrivalGitRestoreFailure.invalidManifest }
      // Session rows remain exclusively in their existing ledger/projection. An exact-key
      // folder offer must not copy an account's session names into a second list.
      // Refuse a revoked original caller before touching even the local code owner.
      try restore.commit {}
      let verified = try result.destinations.map { try BackendArrivalSiblingOffers.verify(result, destination: $0, code: binding.code) }
      guard Set(verified.map(\.repository)).count == 1 else { throw ArrivalGitRestoreFailure.verification }
      let ledger = BackendArrivalSiblingOfferLedger(directory: binding.directory, subject: binding.subject)
      for (destination, proof) in zip(result.destinations, verified) {
        let receipt = Receipt(subject: binding.subject, snapshotId: result.snapshotId, destination: destination,
          repositoryId: proof.repository, destinationNode: proof.node)
        _ = try ledger.retain(receipt) { write in
          // This invokes the real repository writer's reserved account/attachment/original/
          // caller fence. TaskLocal presence alone is not acquisition of that authority.
          try restore.commit {
            try binding.authority.withAttachmentMutation(under: lifetime) {
              try active.withMutation {
                let current = try BackendArrivalSiblingOffers.verify(result, destination: destination, code: binding.code)
                guard current.repository == proof.repository, current.node == proof.node else { throw ArrivalGitRestoreFailure.verification }
                try write()
              }
            }
          }
        }
      }
    }

    func read(snapshot: String, destination: URL, lifetime: CloudArrivalWriteLifetime) throws -> Receipt? {
      guard binding.lifetime === lifetime, binding.authority.lifetime === lifetime,
        binding.authority.subject == binding.subject else { throw BackendArrivalB6Unavailable.siblingOfferOwner }
      return try binding.authority.withMutation {
        try active.withMutation {
          try BackendArrivalSiblingOfferLedger(directory: binding.directory, subject: binding.subject)
            .read(snapshot: snapshot, destination: destination)
        }
      }
    }
  }

  /// Only the restore owner's persisted alias receipt can witness an imported original.
  /// A matching path or a successful callback alone is insufficient. The actual W2 reservation
  /// must remain held by the caller through this check and the final receipt commit.
  static func verify(_ result: ArrivalGitRestoreResult, destination: URL,
    code: BackendCodeBackupLedger) throws -> (repository: String, node: String) {
    try CloudArrivalWire.stableId(result.snapshotId)
    guard destination.isFileURL, destination.path.hasPrefix("/"), !destination.path.contains("\0"),
      destination.standardizedFileURL.path == destination.path else { throw Failure.changedDestination }
    let node = try BackendArrivalB2CodeOwners.directoryIdentity(URL(fileURLWithPath: ArrivalNativeSystemPath.path(destination.path)))
    let matches = try code.arrivalAliases().filter { receipt in
      receipt.revision == result.snapshotId && receipt.aliases.contains { $0.node == node }
    }
    guard !matches.isEmpty, Set(matches.map(\.repositoryId)).count == 1 else { throw Failure.unverifiedSnapshot }
    for receipt in matches {
      guard let original = try code.arrivalOriginalAlias(identity: receipt.identity, revision: result.snapshotId),
        original.repositoryId == receipt.repositoryId,
        original.aliases.contains(where: { $0.node == node }) else { throw Failure.unverifiedSnapshot }
    }
    guard let repository = matches.first?.repositoryId else { throw Failure.unverifiedSnapshot }
    return (repository, node)
  }
}

/// This is the session owner's offer-receipt portion of its local ledger, not a source/archive,
/// registry or session creator. Each exact snapshot/destination is independently reopened.
/// An OS file lease serializes reconstruction too; no process-local idempotence cache is used.
struct BackendArrivalSiblingOfferLedger: Sendable {
  let directory: URL
  let subject: String

  private func key(snapshot: String, destination: URL) throws -> String {
    try CloudArrivalWire.stableId(snapshot)
    guard !subject.isEmpty, !subject.contains("\0"), destination.isFileURL,
      destination.path.hasPrefix("/"), !destination.path.contains("\0"),
      destination.standardizedFileURL.path == destination.path else { throw BackendArrivalSiblingOffers.Failure.corruptReceipt }
    let bytes = try JSONEncoder().encode([subject, snapshot, destination.path])
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }

  func read(snapshot: String, destination: URL) throws -> BackendArrivalSiblingOffers.Receipt? {
    let name = try key(snapshot: snapshot, destination: destination)
    let folder = try openDirectory(create: false)
    guard let folder else { return nil }
    defer { close(folder) }
    return try read(name: name, folder: folder, snapshot: snapshot, destination: destination)
  }

  func retain(_ receipt: BackendArrivalSiblingOffers.Receipt,
    commit: (() throws -> Void) throws -> Void) throws -> BackendArrivalSiblingOffers.Receipt {
    let name = try key(snapshot: receipt.snapshotId, destination: receipt.destination)
    guard receipt.subject == subject else { throw BackendArrivalSiblingOffers.Failure.corruptReceipt }
    var directoryFD: Int32 = -1
    var lease: Int32 = -1
    defer {
      if lease >= 0 { close(lease) }
      if directoryFD >= 0 { close(directoryFD) }
    }
    // Preparing private receipt storage is fenced too. Acquire its OS lease before the final
    // authority commit, so account revocation never waits behind another receipt writer.
    try commit {
      guard let opened = try openDirectory(create: true) else { throw BackendArrivalSiblingOffers.Failure.persistence }
      directoryFD = opened
      lease = openat(opened, name + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    }
    guard directoryFD >= 0, lease >= 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
    let folder = directoryFD
    guard flock(lease, LOCK_EX | LOCK_NB) == 0 else { throw BackendArrivalSiblingOffers.Failure.busy }
    defer { flock(lease, LOCK_UN) }
    var answer: BackendArrivalSiblingOffers.Receipt?
    try commit {
      if let kept = try read(name: name, folder: folder, snapshot: receipt.snapshotId, destination: receipt.destination) {
        guard kept.repositoryId == receipt.repositoryId, kept.destinationNode == receipt.destinationNode else {
          throw BackendArrivalSiblingOffers.Failure.changedDestination
        }
        answer = kept
        return
      }
      let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
      let bytes = try encoder.encode(receipt)
      let temporary = ".offer-" + UUID().uuidString.lowercased()
      let output = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
      defer { close(output); unlinkat(folder, temporary, 0) }
      try FileHandle(fileDescriptor: output, closeOnDealloc: false).write(contentsOf: bytes)
      guard fsync(output) == 0,
        renameat(folder, temporary, folder, name + ".json") == 0,
        fsync(folder) == 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
      // Open a different descriptor after the rename; an input hash/encode echo is not readback.
      guard let reopened = try read(name: name, folder: folder, snapshot: receipt.snapshotId, destination: receipt.destination),
        reopened == receipt else { throw BackendArrivalSiblingOffers.Failure.corruptReceipt }
      answer = reopened
    }
    guard let answer else { throw BackendArrivalSiblingOffers.Failure.persistence }
    return answer
  }

  private func read(name: String, folder: Int32, snapshot: String, destination: URL) throws
    -> BackendArrivalSiblingOffers.Receipt? {
    let input = openat(folder, name + ".json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    if input < 0 {
      if errno == ENOENT { return nil }
      throw BackendArrivalSiblingOffers.Failure.corruptReceipt
    }
    defer { close(input) }
    var info = stat()
    guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw BackendArrivalSiblingOffers.Failure.corruptReceipt }
    let bytes = try FileHandle(fileDescriptor: input, closeOnDealloc: false).readToEnd() ?? Data()
    let receipt = try JSONDecoder().decode(BackendArrivalSiblingOffers.Receipt.self, from: bytes)
    guard receipt.subject == subject, receipt.snapshotId == snapshot, receipt.destination == destination,
      !receipt.repositoryId.isEmpty, !receipt.destinationNode.isEmpty else { throw BackendArrivalSiblingOffers.Failure.corruptReceipt }
    return receipt
  }

  private func openDirectory(create: Bool) throws -> Int32? {
    guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0"),
      directory.standardizedFileURL.path == directory.path else { throw BackendArrivalSiblingOffers.Failure.persistence }
    let path = ArrivalNativeSystemPath.path(directory.path)
    var parent = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard parent >= 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
    do {
      for component in URL(fileURLWithPath: path).pathComponents where component != "/" {
        var child = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if child < 0, errno == ENOENT {
          if !create { close(parent); return nil }
          guard mkdirat(parent, component, 0o700) == 0 || errno == EEXIST else { throw BackendArrivalSiblingOffers.Failure.persistence }
          guard fsync(parent) == 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
          child = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard child >= 0 else { throw BackendArrivalSiblingOffers.Failure.persistence }
        close(parent); parent = child
      }
      return parent
    } catch { close(parent); throw error }
  }
}
