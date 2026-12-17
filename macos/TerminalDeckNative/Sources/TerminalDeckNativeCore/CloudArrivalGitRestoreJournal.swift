import Foundation
import CryptoKit
import Darwin

/// One journal per account-owned scratch directory. Its paths and contents never travel to Cloud.
/// The composing owner supplies this directory, outside all source and destination repositories.
public struct CloudArrivalGitRestoreJournal: Sendable {
  public enum Phase: String, Codable, Sendable { case planned, initialized, imported, restored, verified, publishing, published }
  public struct Tree: Codable, Equatable, Sendable {
    public let worktreeId: String
    public let staging: URL
    public let destination: URL
    public var published: Bool
  }
  public struct Placement: Codable, Equatable, Sendable {
    public let worktreeId: String
    public let recordId: String
    public let original: [String]
    public let relative: [String]
  }
  public struct State: Codable, Equatable, Sendable {
    public let identity: String
    public let manifestHash: String
    public let transaction: String
    public var phase: Phase
    public var trees: [Tree]
    public var imported: Set<String>
    public var refs: [CloudArrivalRepositoryFacts.Reference]
    public var conflicts: [ArrivalGitRestoreConflict]
    public var placements: [Placement]
    public let isBare: Bool
  }
  public let directory: URL
  public init(directory: URL) { self.directory = directory }

  public func identity(account: String, repoId: String, snapshotId: String, destination: URL) -> String {
    Self.hash(Data([account, repoId, snapshotId, destination.path].joined(separator: "\0").utf8))
  }
  /// Held across suspension and atomic rename. Prevents two callers resuming the same journal concurrently.
  public func acquire(_ identity: String) throws -> Lease {
    try key(identity)
    let folder = try ArrivalNativeSystemPath.directory(directory.path)
    let fd = openat(folder.fd, identity + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw ArrivalGitRestoreFailure.waiting(.busy) }
    return Lease(fd: fd)
  }
  public final class Lease: @unchecked Sendable {
    private let fd: Int32
    fileprivate init(fd: Int32) { self.fd = fd }
    deinit { flock(fd, LOCK_UN); close(fd) }
  }
  public func load(_ identity: String) throws -> State? {
    try key(identity)
    let folder = try ArrivalNativeSystemPath.directory(directory.path)
    guard try folder.infoIfPresent(identity + ".json") != nil else { return nil }
    let fd = try folder.file(identity + ".json")
    defer { close(fd) }
    let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    let state = try JSONDecoder().decode(State.self, from: data)
    guard state.identity == identity else { throw ArrivalGitRestoreFailure.invalidManifest }
    return state
  }
  public func save(_ state: State) throws {
    try key(state.identity)
    let folder = try ArrivalNativeSystemPath.directory(directory.path)
    let temporary = state.identity + "-" + UUID().uuidString + ".tmp"
    try folder.writeNew(temporary, bytes: JSONEncoder().encode(state))
    defer { unlinkat(folder.fd, temporary, 0) }
    guard renameat(folder.fd, temporary, folder.fd, state.identity + ".json") == 0,
      fsync(folder.fd) == 0 else { throw ArrivalGitRestoreFailure.waiting(.disk) }
  }
  private func key(_ value: String) throws {
    guard value.count == 64, value.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
      throw ArrivalGitRestoreFailure.invalidManifest
    }
  }
  static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
