import Foundation
import CryptoKit
import Darwin

public struct ArrivalPlacementDestination: Sendable {
  public let root: URL
  public let segments: [String]
  public let mode: UInt16
  public init(root: URL, segments: [String], mode: UInt16 = 0o600) {
    self.root = root
    self.segments = segments
    self.mode = mode
  }
}
/// Composition binds these operations to the shared portable path owner. They never infer paths by substitution.
public protocol ArrivalPlacementProjectionPort: Sendable {
  typealias Read = (_ offset: Int64, _ maximumBytes: Int) throws -> Data
  typealias Write = (_ offset: Int64, _ bytes: Data) throws -> Void
  func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination
  /// Write projected bytes to the provided private regular file. Original staging bytes are retained for audit/retry.
  func project(entry: ArrivalEntry, original: Read, write: Write) throws
  /// Hash the canonical portable representation, using the same field declarations on both sides of projection.
  func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String
}
/// The kind owner MUST hold its existing edit/session lease across operation and reject active/newer local work.
/// Verification runs under that same lease after rename, including crash recovery. There is no permissive default.
public protocol ArrivalPlacementOwnerPort: Sendable {
  func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
    operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt
  func verify(entry: ArrivalEntry, destination: URL) throws -> Bool
}
public enum ArrivalPlacementCheckpoint: Sendable { case journalDurable, renamed, receiptDurable }

/// Same-directory staging/journal/rename keeps placements atomic across filesystems. All path traversal uses
/// directory descriptors with O_NOFOLLOW, including the root, so a swapped parent cannot escape the chosen root.
public actor CloudArrivalPlacement: ArrivalPlacementPort, ArrivalPlacementRecoveryPort {
  public typealias FreeBytes = @Sendable (URL) throws -> Int64
  public typealias Checkpoint = @Sendable (ArrivalPlacementCheckpoint) throws -> Void
  private let subject: String
  private let projection: any ArrivalPlacementProjectionPort
  private let owner: any ArrivalPlacementOwnerPort
  private let freeBytes: FreeBytes
  private let checkpoint: Checkpoint

  public init(subject: String, projection: any ArrivalPlacementProjectionPort, owner: any ArrivalPlacementOwnerPort,
    freeBytes: @escaping FreeBytes = CloudArrivalPlacement.availableBytes,
    checkpoint: @escaping Checkpoint = { _ in }) {
    self.subject = subject
    self.projection = projection
    self.owner = owner
    self.freeBytes = freeBytes
    self.checkpoint = checkpoint
  }

  private struct Journal: Codable {
    let identity: String
    var state: String
    var projectedHash: String?
    var projectedBytes: Int64?
  }
  private struct Location {
    let parent: Int32
    let leaf: String
    let destination: URL
    let base: String
    let mode: UInt16
    var raw: String { base + ".raw" }
    var projected: String { base + ".projected" }
    var journal: String { base + ".journal" }
  }

  public func stage(entry: ArrivalEntry) async throws {
    try entry.validate()
    guard entry.removed == nil else { throw ArrivalReceiveFailure.unsupportedPlacement }
    let place = try location(entry)
    defer { close(place.parent) }
    if let journal = try load(place) {
      guard journal.identity == (try identity(entry)) else { throw ArrivalReceiveFailure.journalConflict }
      return
    }
    try room(entry.rawBytes.value, at: place.destination.deletingLastPathComponent())
    let fd = try regular(place.parent, place.raw, flags: O_RDWR | O_CREAT)
    defer { close(fd) }
    try sync(fd)
    try save(Journal(identity: try identity(entry), state: "staging"), at: place)
    try checkpoint(.journalDurable)
  }

  public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
    let place = try location(entry)
    defer { close(place.parent) }
    guard let journal = try load(place), journal.identity == (try identity(entry)) else { throw ArrivalReceiveFailure.journalConflict }
    // A recovered rename is verified from the destination; it must never be overwritten with a retry's staging file.
    guard journal.state == "staging" else { return }
    guard offset.value <= entry.rawBytes.value, Int64(bytes.count) <= entry.rawBytes.value - offset.value else {
      throw ArrivalFailure.invalidLayout
    }
    let fd = try regular(place.parent, place.raw, flags: O_RDWR)
    defer { close(fd) }
    try bytes.withUnsafeBytes { buffer in
      var done = 0
      while done < buffer.count {
        let count = pwrite(fd, buffer.baseAddress?.advanced(by: done), buffer.count - done, off_t(offset.value + Int64(done)))
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw diskError(needed: entry.rawBytes.value) }
        done += count
      }
    }
  }

  public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    let place = try location(entry)
    defer { close(place.parent) }
    guard var journal = try load(place), journal.identity == (try identity(entry)) else { throw ArrivalReceiveFailure.journalConflict }
    return try owner.withExclusivePlacement(entry: entry, destination: place.destination) {
      if journal.state == "staging" {
        let raw = try regular(place.parent, place.raw, flags: O_RDWR)
        defer { close(raw) }
        let original = try digest(raw)
        guard original.bytes == entry.rawBytes.value, original.hash == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
        try sync(raw)
        if let expected = entry.normalizedSha256 {
          guard try projection.normalizedHash(entry: entry, read: { try self.read(raw, offset: $0, maximum: $1) }) == expected else {
            throw ArrivalFailure.checksumMismatch
          }
          try room(entry.rawBytes.value, at: place.destination.deletingLastPathComponent())
          // An interrupted projection may leave its private file; only this journal's exact file is replaced.
          let target = try regular(place.parent, place.projected, flags: O_RDWR | O_CREAT)
          defer { close(target) }
          guard ftruncate(target, 0) == 0 else { throw diskError(needed: entry.rawBytes.value) }
          try projection.project(entry: entry, original: { try self.read(raw, offset: $0, maximum: $1) },
            write: { try self.write(target, offset: $0, bytes: $1) })
          guard try projection.normalizedHash(entry: entry, read: { try self.read(target, offset: $0, maximum: $1) }) == expected else {
            throw ArrivalFailure.checksumMismatch
          }
          let projected = try digest(target)
          journal.projectedHash = projected.hash
          journal.projectedBytes = projected.bytes
          guard fchmod(target, mode_t(place.mode)) == 0 else { throw ArrivalReceiveFailure.diskIO }
          try sync(target)
        } else {
          journal.projectedHash = original.hash
          journal.projectedBytes = original.bytes
          guard fchmod(raw, mode_t(place.mode)) == 0 else { throw ArrivalReceiveFailure.diskIO }
          try sync(raw)
        }
        journal.state = "prepared"
        try save(journal, at: place)
        try checkpoint(.journalDurable)
      }
      guard ["prepared", "placed"].contains(journal.state), let expectedHash = journal.projectedHash,
        let expectedBytes = journal.projectedBytes else { throw ArrivalReceiveFailure.journalConflict }
      // The prepared intent is durable before rename. A matching destination is the lost-receipt case.
      if try !matches(place.parent, place.leaf, hash: expectedHash, bytes: expectedBytes) {
        guard journal.state == "prepared" else { throw ArrivalReceiveFailure.ownerVerification }
        var existing = stat()
        if fstatat(place.parent, place.leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
          guard (existing.st_mode & S_IFMT) == S_IFREG else { throw ArrivalReceiveFailure.unsafePath }
        } else if errno != ENOENT { throw diskError(needed: expectedBytes) }
        let source = entry.normalizedSha256 == nil ? place.raw : place.projected
        guard try matches(place.parent, source, hash: expectedHash, bytes: expectedBytes) else { throw ArrivalFailure.checksumMismatch }
        guard renameat(place.parent, source, place.parent, place.leaf) == 0 else { throw diskError(needed: expectedBytes) }
        try sync(place.parent)
        try checkpoint(.renamed)
      }
      let final = try regular(place.parent, place.leaf, flags: O_RDONLY)
      defer { close(final) }
      guard fchmod(final, mode_t(place.mode)) == 0 else { throw ArrivalReceiveFailure.diskIO }
      try sync(final)
      try sync(place.parent)
      guard try matches(place.parent, place.leaf, hash: expectedHash, bytes: expectedBytes),
        try owner.verify(entry: entry, destination: place.destination) else { throw ArrivalReceiveFailure.ownerVerification }
      journal.state = "placed"
      try save(journal, at: place)
      try checkpoint(.receiptDurable)
      return ArrivalPlacementReceipt(recordId: entry.recordId, versionId: entry.versionId,
        rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
  }

  public func recover(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt? {
    let place = try location(entry)
    let journal: Journal?
    do { journal = try load(place) }
    catch {
      close(place.parent)
      throw error
    }
    close(place.parent)
    guard let journal else { return nil }
    guard journal.identity == (try identity(entry)) else { throw ArrivalReceiveFailure.journalConflict }
    if journal.state == "staging" { return nil }
    return try await verifyAndCommit(entry: entry)
  }

  /// Explicit abandonment removes only this account/version's private staging, never the destination.
  public func abandon(entry: ArrivalEntry) async throws {
    let place = try location(entry)
    defer { close(place.parent) }
    guard let journal = try load(place), journal.identity == (try identity(entry)) else { return }
    for name in [place.raw, place.projected, place.journal] {
      guard unlinkat(place.parent, name, 0) == 0 || errno == ENOENT else { throw ArrivalReceiveFailure.diskIO }
    }
    try sync(place.parent)
  }

  private func identity(_ entry: ArrivalEntry) throws -> String {
    try CloudArrivalWire.uuid(subject)
    return CloudSecretsCrypto.hash(Data(subject.utf8) + (try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes)))
  }
  private func location(_ entry: ArrivalEntry) throws -> Location {
    let entryIdentity = try identity(entry)
    let plan = try projection.destination(entry: entry)
    guard plan.root.isFileURL, plan.root.path.hasPrefix("/"), !plan.segments.isEmpty,
      plan.segments.allSatisfy(PortablePath.validSegment), plan.mode & ~0o777 == 0 else { throw ArrivalReceiveFailure.unsafePath }
    let rootParts = plan.root.path.split(separator: "/").map(String.init)
    guard rootParts.allSatisfy(PortablePath.validSegment), let leaf = plan.segments.last else { throw ArrivalReceiveFailure.unsafePath }
    var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
    do {
      for name in rootParts + plan.segments.dropLast() {
        var next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if next < 0, errno == ENOENT {
          guard mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw diskError(needed: entry.rawBytes.value) }
          try sync(fd)
          next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard next >= 0 else { throw ArrivalReceiveFailure.unsafePath }
        close(fd)
        fd = next
      }
      let destination = plan.segments.reduce(plan.root) { $0.appendingPathComponent($1) }
      let mode: UInt16 = entry.storageClass == .secrets ? 0o600 : plan.mode
      return Location(parent: fd, leaf: leaf, destination: destination, base: ".td-arrival-" + entryIdentity, mode: mode)
    } catch { close(fd)
    throw error }
  }
  private func regular(_ parent: Int32, _ name: String, flags: Int32) throws -> Int32 {
    let fd = openat(parent, name, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else {
      if errno == ELOOP { throw ArrivalReceiveFailure.unsafePath }
      throw diskError(needed: 0)
    }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
      close(fd)
      throw ArrivalReceiveFailure.unsafePath
    }
    return fd
  }
  private func load(_ place: Location) throws -> Journal? {
    var info = stat()
    guard fstatat(place.parent, place.journal, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw ArrivalReceiveFailure.diskIO
    }
    let fd = try regular(place.parent, place.journal, flags: O_RDONLY)
    defer { close(fd) }
    guard info.st_size >= 0, info.st_size <= 4096 else { throw ArrivalReceiveFailure.journalConflict }
    var bytes = Data(count: Int(info.st_size))
    let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
    guard count == bytes.count else { throw ArrivalReceiveFailure.diskIO }
    return try JSONDecoder().decode(Journal.self, from: bytes)
  }
  private func save(_ journal: Journal, at place: Location) throws {
    let temp = place.base + "." + UUID().uuidString.lowercased() + ".tmp"
    let fd = try regular(place.parent, temp, flags: O_WRONLY | O_CREAT | O_EXCL)
    defer { close(fd)
    unlinkat(place.parent, temp, 0) }
    let bytes = try JSONEncoder().encode(journal)
    try bytes.withUnsafeBytes { buffer in
      var done = 0
      while done < buffer.count {
        let count = Darwin.write(fd, buffer.baseAddress?.advanced(by: done), buffer.count - done)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw diskError(needed: Int64(bytes.count)) }
        done += count
      }
    }
    try sync(fd)
    guard renameat(place.parent, temp, place.parent, place.journal) == 0 else { throw diskError(needed: Int64(bytes.count)) }
    try sync(place.parent)
  }
  private func read(_ fd: Int32, offset: Int64, maximum: Int) throws -> Data {
    guard offset >= 0, maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes else { throw ArrivalFailure.invalidLayout }
    var data = Data(count: maximum)
    var count: Int
    repeat { count = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) } } while count < 0 && errno == EINTR
    guard count >= 0 else { throw diskError(needed: 0) }
    data.count = count
    return data
  }
  private func write(_ fd: Int32, offset: Int64, bytes: Data) throws {
    guard offset >= 0, offset <= Int64.max - Int64(bytes.count) else { throw ArrivalFailure.invalidLayout }
    try bytes.withUnsafeBytes { buffer in
      var done = 0
      while done < buffer.count {
        let count = pwrite(fd, buffer.baseAddress?.advanced(by: done), buffer.count - done, off_t(offset + Int64(done)))
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw diskError(needed: Int64(bytes.count - done)) }
        done += count
      }
    }
  }
  private func digest(_ fd: Int32) throws -> (bytes: Int64, hash: String) {
    guard lseek(fd, 0, SEEK_SET) >= 0 else { throw ArrivalReceiveFailure.diskIO }
    var digest = SHA256(), bytes: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: CloudArrivalBundle.readBufferBytes)
    while true {
      let count = Darwin.read(fd, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalReceiveFailure.diskIO }
      if count == 0 { break }
      digest.update(data: Data(buffer.prefix(count)))
      bytes += Int64(count)
    }
    return (bytes, digest.finalize().map { String(format: "%02x", $0) }.joined())
  }
  private func matches(_ parent: Int32, _ name: String, hash: String, bytes: Int64) throws -> Bool {
    var info = stat()
    guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return false }
      throw ArrivalReceiveFailure.diskIO
    }
    let fd = try regular(parent, name, flags: O_RDONLY)
    defer { close(fd) }
    let actual = try digest(fd)
    return actual.bytes == bytes && actual.hash == hash
  }
  private func sync(_ fd: Int32) throws {
    while fsync(fd) != 0 {
      if errno == EINTR { continue }
      throw diskError(needed: 0)
    }
  }
  private func room(_ needed: Int64, at url: URL) throws {
    let free = try freeBytes(url)
    guard free >= needed else { throw ArrivalReceiveFailure.diskShortage(neededBytes: needed - max(0, free)) }
  }
  private func diskError(needed: Int64) -> ArrivalReceiveFailure {
    errno == ENOSPC || errno == EDQUOT ? .diskShortage(neededBytes: max(1, needed)) : .diskIO
  }
  public static func availableBytes(_ url: URL) throws -> Int64 {
    var info = statfs()
    guard statfs(url.path, &info) == 0 else { throw ArrivalReceiveFailure.diskIO }
    let size = UInt64(info.f_bsize), blocks = UInt64(info.f_bavail)
    guard size > 0, blocks <= UInt64(Int64.max) / size else { return Int64.max }
    return Int64(blocks * size)
  }
}
