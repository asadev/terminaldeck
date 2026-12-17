import Foundation
import Darwin

public enum ArrivalPriority: Int, Codable, Comparable, Sendable {
  case firstUse = 0, smallFiles, code, archive
  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct ArrivalJournalPart: Codable, Equatable, Sendable {
  public let n: Int
  public let cipherHash: String
  public let localSealedPath: String
  public var receipt: ArrivalStoredPart?
}

public struct ArrivalJournalRecord: Codable, Equatable, Sendable {
  public let bundleId: String
  public let descriptor: ArrivalDescriptor
  public let descriptorHash: String
  public let account: String
  public let epoch: Int
  public let priority: ArrivalPriority
  public var uploadId: String?
  public var startRequestId: String
  public var finishRequestId: String
  public var parts: [ArrivalJournalPart]
  public var state: String
  public var receipt: ArrivalBundleReceipt?
}

public protocol ArrivalJournalPort: Sendable {
  func save(account: String, descriptor: ArrivalDescriptor, priority: ArrivalPriority) async throws -> ArrivalJournalRecord
  func recover(account: String) async throws -> [ArrivalJournalRecord]
  func record(bundleId: String, account: String) async throws -> ArrivalJournalRecord
  func update(_ record: ArrivalJournalRecord) async throws
  func beginAttempt(bundleId: String, account: String) async throws -> ArrivalJournalRecord
  func accept(bundleId: String, account: String, uploadId: String, receipt: ArrivalStoredPart) async throws
  func read(bundleId: String, part: ArrivalPart) async throws -> Data
  func retire(bundleId: String, account: String) async throws
}

/// The caller supplies an app-owned directory. Construction performs no IO and never opens a key store.
public actor CloudArrivalJournal: ArrivalJournalPort {
  private let root: URL
  public init(directory: URL) { root = directory.standardizedFileURL }

  /// Bind this directly to CloudArrivalBundle.ObjectPartSink; a retry never seals again.
  public func stage(bundleId: String, part: ArrivalPart, ciphertext: Data) throws {
    try part.validate()
    guard ciphertext.count == part.bytes.value, CloudSecretsCrypto.hash(ciphertext) == part.sha256 else {
      throw ArrivalFailure.checksumMismatch
    }
    let directory = try objectDirectory(bundleId, create: true)
    let target = directory.appendingPathComponent("part-\(part.n).sealed")
    if FileManager.default.fileExists(atPath: target.path) {
      guard try boundedRead(target, maximum: ciphertext.count) == ciphertext else { throw ArrivalFailure.checksumMismatch }
      return
    }
    try atomic(ciphertext, to: target)
  }

  public func save(account: String, descriptor: ArrivalDescriptor, priority: ArrivalPriority) throws -> ArrivalJournalRecord {
    try CloudArrivalWire.uuid(account)
    try descriptor.validate()
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let directory = try objectDirectory(descriptor.bundleId, create: true)
    if FileManager.default.fileExists(atPath: directory.appendingPathComponent("journal.json").path) {
      let existing = try record(bundleId: descriptor.bundleId, account: account)
      guard existing.descriptorHash == hash else { throw ArrivalFailure.checksumMismatch }
      return existing
    }
    // All exact sealed bytes become durable before any start request is allowed.
    for part in descriptor.parts { _ = try read(bundleId: descriptor.bundleId, part: part) }
    let value = ArrivalJournalRecord(bundleId: descriptor.bundleId, descriptor: descriptor, descriptorHash: hash,
      account: account, epoch: descriptor.keyEpoch, priority: priority, uploadId: nil,
      startRequestId: freshId(), finishRequestId: freshId(), parts: descriptor.parts.map {
        .init(n: $0.n, cipherHash: $0.sha256, localSealedPath: "part-\($0.n).sealed", receipt: nil)
      }, state: "queued", receipt: nil)
    try update(value)
    return value
  }

  public func recover(account: String) throws -> [ArrivalJournalRecord] {
    try CloudArrivalWire.uuid(account)
    guard FileManager.default.fileExists(atPath: root.path) else { return [] }
    try safeDirectory(root, create: false)
    var values = [ArrivalJournalRecord]()
    for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
      guard UUID(uuidString: url.lastPathComponent) != nil else { continue }
      let directory = try objectDirectory(url.lastPathComponent, create: false)
      let path = directory.appendingPathComponent("journal.json")
      guard FileManager.default.fileExists(atPath: path.path) else { continue }
      let value = try decode(path)
      if value.account == account {
        try validate(value)
        values.append(value)
      }
    }
    return values.sorted { $0.priority == $1.priority ? $0.bundleId < $1.bundleId : $0.priority < $1.priority }
  }

  public func record(bundleId: String, account: String) throws -> ArrivalJournalRecord {
    let directory = try objectDirectory(bundleId, create: false)
    let value = try decode(directory.appendingPathComponent("journal.json"))
    guard value.account == account, value.bundleId == bundleId else { throw ArrivalFailure.identityMismatch }
    try validate(value)
    return value
  }

  public func update(_ record: ArrivalJournalRecord) throws {
    try validate(record)
    let directory = try objectDirectory(record.bundleId, create: true)
    let target = directory.appendingPathComponent("journal.json")
    if FileManager.default.fileExists(atPath: target.path) {
      let previous = try decode(target)
      let newAttempt = record.state == "queued" && record.uploadId == nil &&
        record.startRequestId != previous.startRequestId && record.parts.allSatisfy { $0.receipt == nil }
      guard previous.account == record.account, previous.descriptor == record.descriptor,
        previous.priority == record.priority, previous.finishRequestId == record.finishRequestId || newAttempt,
        previous.receipt == nil || previous == record else { throw ArrivalFailure.identityMismatch }
    }
    try atomic(JSONEncoder().encode(record), to: target)
  }

  /// Count and reserve in one actor turn, including starts whose acknowledgement was lost.
  public func beginAttempt(bundleId: String, account: String) throws -> ArrivalJournalRecord {
    var value = try record(bundleId: bundleId, account: account)
    guard value.uploadId == nil, ["queued", "starting"].contains(value.state) else { throw ArrivalFailure.invalidLayout }
    let reserved = try recover(account: account).filter { ["starting", "open", "finishing"].contains($0.state) }
    guard value.state == "starting" || reserved.count < 16 else { throw ArrivalFailure.transferLimit }
    value.state = "starting"
    try update(value)
    return value
  }

  public func accept(bundleId: String, account: String, uploadId: String, receipt: ArrivalStoredPart) throws {
    var value = try record(bundleId: bundleId, account: account)
    guard value.uploadId == uploadId, let index = value.parts.firstIndex(where: { $0.n == receipt.n }) else {
      throw ArrivalFailure.identityMismatch
    }
    let part = value.descriptor.parts[index]
    guard receipt.bytes == part.bytes, receipt.sha256 == part.sha256, !receipt.etag.isEmpty,
      receipt.storedAt >= 0 else { throw ArrivalFailure.checksumMismatch }
    if let old = value.parts[index].receipt, old != receipt { throw ArrivalFailure.checksumMismatch }
    value.parts[index].receipt = receipt
    try update(value)
  }

  public func read(bundleId: String, part: ArrivalPart) throws -> Data {
    try part.validate()
    let directory = try objectDirectory(bundleId, create: false)
    let bytes = try boundedRead(directory.appendingPathComponent("part-\(part.n).sealed"), maximum: Int(part.bytes.value))
    guard bytes.count == part.bytes.value, CloudSecretsCrypto.hash(bytes) == part.sha256 else {
      throw ArrivalFailure.checksumMismatch
    }
    return bytes
  }

  /// Receiver caches use a separate account-owned journal directory from the upload outbox.
  public func cached(bundleId: String, part: ArrivalPart) throws -> Data? {
    try CloudArrivalWire.uuid(bundleId)
    try part.validate()
    let path = root.appendingPathComponent(bundleId).appendingPathComponent("part-\(part.n).sealed")
    var attributes = stat()
    if lstat(path.path, &attributes) != 0 {
      guard errno == ENOENT else { throw ArrivalFailure.unavailable }
      return nil
    }
    return try read(bundleId: bundleId, part: part)
  }

  public func discardCached(bundleId: String, partNumber: Int) throws {
    guard (1...CloudArrivalWire.maximumParts).contains(partNumber) else { throw ArrivalFailure.invalidWire }
    let directory = try objectDirectory(bundleId, create: false)
    let path = directory.appendingPathComponent("part-\(partNumber).sealed")
    guard Darwin.unlink(path.path) == 0 || errno == ENOENT else { throw ArrivalFailure.unavailable }
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw ArrivalFailure.unavailable }
    defer { Darwin.close(descriptor) }
    guard fsync(descriptor) == 0 else { throw ArrivalFailure.unavailable }
  }

  /// Only redundant staged ciphertext is reclaimed, after the commit receipt is durable.
  public func retire(bundleId: String, account: String) throws {
    let record = try record(bundleId: bundleId, account: account)
    guard record.state == "committed", record.receipt != nil else { throw ArrivalFailure.invalidLayout }
    let directory = try objectDirectory(bundleId, create: false)
    for part in record.parts {
      let path = directory.appendingPathComponent(part.localSealedPath).path
      // unlink cannot recursively remove a directory or follow a symlink into somebody's files.
      if Darwin.unlink(path) != 0 && errno != ENOENT { throw ArrivalFailure.unavailable }
    }
    let descriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw ArrivalFailure.unavailable }
    defer { Darwin.close(descriptor) }
    guard fsync(descriptor) == 0 else { throw ArrivalFailure.unavailable }
  }

  private func validate(_ value: ArrivalJournalRecord) throws {
    try value.descriptor.validate()
    try CloudArrivalWire.uuid(value.account)
    try CloudArrivalWire.uuid(value.startRequestId)
    try CloudArrivalWire.uuid(value.finishRequestId)
    if let upload = value.uploadId { try CloudArrivalWire.uuid(upload) }
    guard value.bundleId == value.descriptor.bundleId, value.epoch == value.descriptor.keyEpoch,
      value.descriptorHash == (try CloudArrivalWire.descriptorHash(value.descriptor)),
      ["queued", "starting", "open", "finishing", "committed"].contains(value.state),
      value.parts.count == value.descriptor.parts.count else { throw ArrivalFailure.invalidLayout }
    for (local, part) in zip(value.parts, value.descriptor.parts) {
      guard local.n == part.n, local.cipherHash == part.sha256,
        local.localSealedPath == "part-\(part.n).sealed" else { throw ArrivalFailure.invalidLayout }
      if let receipt = local.receipt {
        guard receipt.n == part.n, receipt.bytes == part.bytes, receipt.sha256 == part.sha256,
          !receipt.etag.isEmpty, receipt.storedAt >= 0 else { throw ArrivalFailure.checksumMismatch }
      }
    }
    if let receipt = value.receipt {
      guard value.state == "committed", receipt.bundleId == value.bundleId,
        receipt.descriptorHash == value.descriptorHash, receipt.cipherBytes == value.descriptor.cipherBytes,
        receipt.partsRoot == (try CloudArrivalWire.partsRoot(value.descriptor)) else { throw ArrivalFailure.checksumMismatch }
    } else if value.state == "committed" { throw ArrivalFailure.invalidLayout }
  }

  private func decode(_ url: URL) throws -> ArrivalJournalRecord {
    // A 10,000-part journal can exceed the network's control-body limit.
    try JSONDecoder().decode(ArrivalJournalRecord.self, from: boundedRead(url, maximum: 32 * 1_048_576))
  }
  private func objectDirectory(_ id: String, create: Bool) throws -> URL {
    try CloudArrivalWire.uuid(id)
    try safeDirectory(root, create: create)
    let directory = root.appendingPathComponent(id, isDirectory: true)
    try safeDirectory(directory, create: create)
    return directory
  }
  private func safeDirectory(_ url: URL, create: Bool) throws {
    if create && !FileManager.default.fileExists(atPath: url.path) {
      try safeDirectory(url.deletingLastPathComponent(), create: true)
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let parent = Darwin.open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
      guard parent >= 0 else { throw ArrivalFailure.unavailable }
      defer { Darwin.close(parent) }
      guard fsync(parent) == 0 else { throw ArrivalFailure.unavailable }
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory,
      url.resolvingSymlinksInPath().path == url.path else { throw ArrivalFailure.invalidLayout }
  }
  private func boundedRead(_ url: URL, maximum: Int) throws -> Data {
    let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
    guard descriptor >= 0 else { throw ArrivalFailure.unavailable }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: maximum + 1) ?? Data()
    guard data.count <= maximum else { throw ArrivalFailure.invalidLayout }
    return data
  }
  private func atomic(_ data: Data, to target: URL) throws {
    let temporary = target.deletingLastPathComponent().appendingPathComponent(".\(freshId()).tmp")
    let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw ArrivalFailure.unavailable }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer {
      try? handle.close()
      // Only our uncommitted temporary file is removed.
      if FileManager.default.fileExists(atPath: temporary.path) { try? FileManager.default.removeItem(at: temporary) }
    }
    try handle.write(contentsOf: data)
    guard fsync(descriptor) == 0, Darwin.rename(temporary.path, target.path) == 0 else { throw ArrivalFailure.unavailable }
    let parent = Darwin.open(target.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard parent >= 0 else { throw ArrivalFailure.unavailable }
    defer { Darwin.close(parent) }
    guard fsync(parent) == 0 else { throw ArrivalFailure.unavailable }
  }
  private func freshId() -> String { UUID().uuidString.lowercased() }
}
