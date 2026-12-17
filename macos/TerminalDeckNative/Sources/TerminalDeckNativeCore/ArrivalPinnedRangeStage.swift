import Foundation
import CryptoKit
import SQLite3
import Darwin

/// Receive-only custody in the account's injected staging directory. This is neither an
/// original author nor a placement receipt: the real kind owner must still commit.
public actor ArrivalPinnedRangeStage {
  public struct Original: Codable, Equatable, Sendable {
    public let sourceId: String
    public let originalId: String
    public let rawBytes: Int64
    public let rawSha256: String
    public let storageClass: CloudStorageClass
    public let keyEpoch: Int
    public init(sourceId: String, originalId: String, rawBytes: Int64,
      rawSha256: String, storageClass: CloudStorageClass, keyEpoch: Int) {
      self.sourceId = sourceId; self.originalId = originalId; self.rawBytes = rawBytes
      self.rawSha256 = rawSha256; self.storageClass = storageClass; self.keyEpoch = keyEpoch
    }
  }

  private struct Manifest: Codable {
    let subject: String
    let stageId: String
    let original: Original
    var finished: Bool
    var abandoned: Bool
  }
  // Fixed-size encrypted blocks and coverage bits allow arbitrary order/overlap without
  // retaining a slice list, a whole package, or plaintext offsets on disk.
  private struct Block: Codable {
    let number: Int64
    var bytes: Data
    var covered: Data
    func contains(_ index: Int) -> Bool { covered[index / 8] & (1 << (index % 8)) != 0 }
    mutating func include(_ index: Int) { covered[index / 8] |= 1 << (index % 8) }
  }
  private static let blockBytes = 1_048_576
  private let directory: URL
  private let subject: String
  private let unlock: any ArrivalUnlockPort
  private let lifetime: CloudArrivalWriteLifetime
  private let attached = CloudArrivalWriteLifetime()
  private var keyTasks: [UUID: (stageId: String?, task: Task<Data, Error>)] = [:]
  private var stageOperations: [String: Int] = [:]
  private var abandoning = Set<String>()
  private var stageWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var operations = 0
  private var drainWaiters: [CheckedContinuation<Void, Never>] = []

  /// Construction validates inputs only. The enabled account engine supplies the existing
  /// root/unlock; resolver installation must not create files or request keys.
  public init(directory: URL, subject: String, unlock: any ArrivalUnlockPort,
    lifetime: CloudArrivalWriteLifetime) throws {
    try CloudArrivalWire.uuid(subject)
    guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0") else {
      throw ArrivalFailure.invalidLayout
    }
    self.directory = directory.standardizedFileURL
    self.subject = subject; self.unlock = unlock; self.lifetime = lifetime
  }

  public func begin(_ original: Original) async throws -> String {
    try validate(original)
    try enter(); defer { leave() }
    let key = try await key(original)
    return try store(create: true) { db in
      let lookup = try identity(original)
      if let row = try db.row("SELECT id, class, epoch, sealed FROM stages WHERE lookup = ?", [.text(lookup)]) {
        let manifest = try manifest(row, key: key)
        guard !manifest.abandoned, !abandoning.contains(manifest.stageId), manifest.original == original else { throw ArrivalFailure.identityMismatch }
        return manifest.stageId
      }
      let id = UUID().uuidString.lowercased()
      let value = Manifest(subject: subject, stageId: id, original: original, finished: false, abandoned: false)
      try db.run("INSERT INTO stages(id, lookup, class, epoch, sealed) VALUES(?, ?, ?, ?, ?)",
        [.text(id), .text(lookup), .text(original.storageClass.rawValue), .text(String(original.keyEpoch)),
         .blob(try seal(value, key: key, id: id, label: "manifest"))])
      return id
    }
  }

  public func accept(stageId: String, offset: Int64, bytes: Data) async throws {
    try enter(stageId); defer { leave(stageId) }
    let (expected, key) = try await open(stageId)
    try range(offset, count: Int64(bytes.count), original: expected)
    try store { db in
      let value = try current(db, stageId, key: key, expected: expected)
      var consumed = 0
      while consumed < bytes.count {
        try check()
        let position = offset + Int64(consumed), number = position / Int64(Self.blockBytes)
        let start = Int(position % Int64(Self.blockBytes))
        var block = try block(db, value, number: number, key: key, required: false)
        let length = min(bytes.count - consumed, block.bytes.count - start)
        var changed = false
        for index in 0..<length {
          let destination = start + index, byte = bytes[bytes.startIndex + consumed + index]
          if block.contains(destination) {
            guard block.bytes[destination] == byte else { throw ArrivalFailure.checksumMismatch }
          } else {
            guard !value.finished else { throw ArrivalFailure.invalidLayout }
            block.bytes[destination] = byte; block.include(destination); changed = true
          }
        }
        if changed {
          try db.run("INSERT OR REPLACE INTO blocks(stage, token, sealed) VALUES(?, ?, ?)",
            [.text(stageId), .text(try blockToken(number, key: key, id: stageId)),
             .blob(try seal(block, key: key, id: stageId, label: "block-\(number)"))])
        }
        consumed += length
      }
    }
  }

  public func finish(stageId: String) async throws -> Original {
    try enter(stageId); defer { leave(stageId) }
    let (expected, key) = try await open(stageId)
    return try store { db in
      var value = try current(db, stageId, key: key, expected: expected)
      var digest = SHA256(), offset: Int64 = 0
      while offset < expected.rawBytes {
        try check()
        let bytes = try block(db, value, number: offset / Int64(Self.blockBytes), key: key, required: true)
        guard (0..<bytes.bytes.count).allSatisfy({ bytes.contains($0) }) else { throw ArrivalFailure.invalidLayout }
        digest.update(data: bytes.bytes)
        offset += Int64(bytes.bytes.count)
      }
      let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
      guard hash == expected.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      value.finished = true
      try db.run("UPDATE stages SET sealed = ? WHERE id = ?", [
        .blob(try seal(value, key: key, id: stageId, label: "manifest")), .text(stageId)])
      return value.original
    }
  }

  /// At most one block is returned even when a caller asks for an entire original.
  /// A missing byte is incomplete custody, never an invented EOF/zero-filled result.
  public func read(stageId: String, offset: Int64, maximumBytes: Int) async throws -> Data {
    guard maximumBytes > 0 else { throw ArrivalFailure.invalidLayout }
    try enter(stageId); defer { leave(stageId) }
    let (expected, key) = try await open(stageId)
    try range(offset, count: 0, original: expected)
    return try store { db in
      let value = try current(db, stageId, key: key, expected: expected)
      if offset == expected.rawBytes { return Data() }
      let block = try block(db, value, number: offset / Int64(Self.blockBytes), key: key, required: true)
      let start = Int(offset % Int64(Self.blockBytes)), count = min(maximumBytes, block.bytes.count - start)
      guard (start..<(start + count)).allSatisfy({ block.contains($0) }) else { throw ArrivalFailure.invalidLayout }
      return block.bytes.subdata(in: start..<(start + count))
    }
  }

  public func abandon(stageId: String) async throws {
    try enter(); defer { leave() }
    try CloudArrivalWire.uuid(stageId)
    guard abandoning.insert(stageId).inserted else { throw ArrivalFailure.unavailable }
    defer { abandoning.remove(stageId) }
    let (expected, key) = try await open(stageId, allowAbandoned: true)
    try store { db in
      var value = try current(db, stageId, key: key, expected: expected, allowAbandoned: true)
      value.abandoned = true; value.finished = false
      try db.run("DELETE FROM blocks WHERE stage = ?", [.text(stageId)])
      // The encrypted tombstone fences a suspended old accept. A new transfer gets a
      // different random handle; it cannot make an abandoned handle live again.
      try db.run("UPDATE stages SET lookup = NULL, sealed = ? WHERE id = ?", [
        .blob(try seal(value, key: key, id: stageId, label: "manifest")), .text(stageId)])
    }
    for work in keyTasks.values where work.stageId == stageId { work.task.cancel() }
    if stageOperations[stageId, default: 0] > 0 {
      await withCheckedContinuation { stageWaiters[stageId, default: []].append($0) }
    }
  }

  /// Revoke this attachment, then wait for its suspended unlocks and synchronous writes.
  /// Accepted custody stays restartable; draining does not invalidate the account or a
  /// replacement staging actor, and never deletes another owner's cache.
  var isDraining: Bool { !attached.isActive }
  func isAbandoning(_ stageId: String) -> Bool { abandoning.contains(stageId) }

  public func drain() async {
    attached.invalidate()
    for work in keyTasks.values { work.task.cancel() }
    if operations > 0 { await withCheckedContinuation { drainWaiters.append($0) } }
  }

  private func enter(_ stageId: String? = nil) throws {
    try check()
    if let stageId {
      guard !abandoning.contains(stageId) else { throw CancellationError() }
      stageOperations[stageId, default: 0] += 1
    }
    operations += 1
  }
  private func leave(_ stageId: String? = nil) {
    if let stageId {
      let remaining = stageOperations[stageId, default: 0] - 1
      stageOperations[stageId] = remaining > 0 ? remaining : nil
      if remaining == 0 {
        let waiters = stageWaiters.removeValue(forKey: stageId) ?? []
        for waiter in waiters { waiter.resume() }
      }
    }
    operations -= 1
    if operations == 0 { let waiters = drainWaiters; drainWaiters.removeAll(); for waiter in waiters { waiter.resume() } }
  }
  private func check() throws { try lifetime.check(); try attached.check(); try Task.checkCancellation() }
  private func validate(_ original: Original) throws {
    guard !original.sourceId.isEmpty, !original.originalId.isEmpty,
      !original.sourceId.contains("\0"), !original.originalId.contains("\0"),
      original.rawBytes >= 0, original.keyEpoch > 0 else { throw ArrivalFailure.invalidLayout }
    try CloudArrivalWire.hash(original.rawSha256)
  }
  private func range(_ offset: Int64, count: Int64, original: Original) throws {
    guard offset >= 0, count >= 0, offset <= original.rawBytes, count <= original.rawBytes - offset else {
      throw ArrivalFailure.invalidLayout
    }
  }
  private func identity(_ original: Original) throws -> String {
    // This opaque equality locator is not an original id or a path identity. All original
    // metadata and block positions/coverage remain authenticated encrypted values.
    CloudSecretsCrypto.hash(try JSONEncoder().encode([subject, original.sourceId, original.originalId]))
  }
  private func key(_ original: Original) async throws -> Data {
    try check()
    let value = try await fetchKey(storageClass: original.storageClass, keyEpoch: original.keyEpoch)
    try check()
    guard value.count == 32 else { throw ArrivalFailure.unavailable }
    return value
  }
  private func fetchKey(storageClass: CloudStorageClass, keyEpoch: Int, stageId: String? = nil) async throws -> Data {
    try check()
    let id = UUID(), unlock = unlock
    let task = Task { try await unlock.rootKey(storageClass: storageClass, keyEpoch: keyEpoch) }
    keyTasks[id] = (stageId, task)
    defer { keyTasks[id] = nil }
    return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
  }
  private func open(_ id: String, allowAbandoned: Bool = false) async throws -> (Original, Data) {
    try CloudArrivalWire.uuid(id)
    let locator: (CloudStorageClass, Int) = try store { db in
      guard let row = try db.row("SELECT class, epoch FROM stages WHERE id = ?", [.text(id)]),
        let storage = CloudStorageClass(rawValue: try row.text(0)), let epoch = Int(try row.text(1)), epoch > 0 else {
        throw ArrivalFailure.unavailable
      }
      return (storage, epoch)
    }
    try check()
    let key = try await fetchKey(storageClass: locator.0, keyEpoch: locator.1, stageId: id)
    try check()
    guard key.count == 32 else { throw ArrivalFailure.unavailable }
    let original = try store { db in
      guard let row = try db.row("SELECT id, class, epoch, sealed FROM stages WHERE id = ?", [.text(id)]) else {
        throw ArrivalFailure.unavailable
      }
      let value = try manifest(row, key: key)
      guard allowAbandoned || (!value.abandoned && !abandoning.contains(id)) else { throw ArrivalFailure.unavailable }
      return value.original
    }
    return (original, key)
  }
  private func current(_ db: Store, _ id: String, key: Data, expected: Original,
    allowAbandoned: Bool = false) throws -> Manifest {
    guard let row = try db.row("SELECT id, class, epoch, sealed FROM stages WHERE id = ?", [.text(id)]) else {
      throw ArrivalFailure.unavailable
    }
    let value = try manifest(row, key: key)
    guard value.original == expected, allowAbandoned || (!value.abandoned && !abandoning.contains(id)) else { throw ArrivalFailure.identityMismatch }
    return value
  }
  private func manifest(_ row: Store.Row, key: Data) throws -> Manifest {
    let id = try row.text(0)
    let value: Manifest = try unseal(row.blob(3), key: key, id: id, label: "manifest")
    try validate(value.original)
    guard value.subject == subject, value.stageId == id,
      value.original.storageClass.rawValue == (try row.text(1)),
      String(value.original.keyEpoch) == (try row.text(2)) else { throw ArrivalFailure.identityMismatch }
    return value
  }
  private func block(_ db: Store, _ manifest: Manifest, number: Int64, key: Data, required: Bool) throws -> Block {
    let id = manifest.stageId, offset = number * Int64(Self.blockBytes)
    let count = Int(min(Int64(Self.blockBytes), manifest.original.rawBytes - offset))
    guard number >= 0, count > 0 else { throw ArrivalFailure.invalidLayout }
    let maskCount = (count + 7) / 8
    guard let row = try db.row("SELECT sealed FROM blocks WHERE stage = ? AND token = ?", [
      .text(id), .text(try blockToken(number, key: key, id: id))]) else {
      guard !required else { throw ArrivalFailure.invalidLayout }
      return Block(number: number, bytes: Data(count: count), covered: Data(count: maskCount))
    }
    let value: Block = try unseal(row.blob(0), key: key, id: id, label: "block-\(number)")
    guard value.number == number, value.bytes.count == count, value.covered.count == maskCount else {
      throw ArrivalFailure.invalidLayout
    }
    return value
  }
  private func derived(_ key: Data, id: String) throws -> SymmetricKey {
    SymmetricKey(data: CloudSecretsCrypto.derive(key, salt: try CloudSecretsCrypto.uuidBytes(id),
      info: "TD-ARRIVAL-RANGE-STAGE-1\n\(subject)"))
  }
  private func blockToken(_ number: Int64, key: Data, id: String) throws -> String {
    HMAC<SHA256>.authenticationCode(for: Data("block-\(number)".utf8), using: try derived(key, id: id))
      .map { String(format: "%02x", $0) }.joined()
  }
  private func aad(_ id: String, _ label: String) -> Data { Data("TD-ARRIVAL-RANGE-STAGE-1\n\(subject)\n\(id)\n\(label)".utf8) }
  private func seal<T: Encodable>(_ value: T, key: Data, id: String, label: String) throws -> Data {
    let box = try AES.GCM.seal(JSONEncoder().encode(value), using: derived(key, id: id), authenticating: aad(id, label))
    guard let combined = box.combined, combined.count <= 2 * Self.blockBytes else { throw ArrivalFailure.invalidLayout }
    return combined
  }
  private func unseal<T: Decodable>(_ bytes: Data, key: Data, id: String, label: String) throws -> T {
    do {
      let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: derived(key, id: id), authenticating: aad(id, label))
      return try JSONDecoder().decode(T.self, from: plain)
    } catch { throw ArrivalFailure.checksumMismatch }
  }
  private func store<T>(create: Bool = false, _ operation: (Store) throws -> T) throws -> T {
    try check()
    // SQLite's real writer reservation is acquired before the short synchronous authority
    // fence. No lock, connection or transaction crosses an unlock await.
    let db = try lifetime.withMutation {
      try attached.withMutation { try Store(directory: directory, create: create) }
    }
    return try db.transaction {
      try check()
      let owner = CloudSecretsCrypto.hash(Data(subject.utf8))
      if let row = try db.row("SELECT owner FROM account") {
        guard try row.text(0) == owner else { throw ArrivalFailure.identityMismatch }
      } else {
        guard create else { throw ArrivalFailure.unavailable }
        try db.run("INSERT INTO account(owner) VALUES(?)", [.text(owner)])
      }
      // The SQLite reservation excludes competing stage writers while hashing/merging.
      // Uncommitted rows can roll back on revocation; no lifetime lock encloses this work.
      let value = try operation(db)
      return try lifetime.withMutation {
        try attached.withMutation {
          try Task.checkCancellation()
          // FULL synchronous SQLite commit occurs while both authority fences are held.
          try db.commit()
          return value
        }
      }
    }
  }

  /// Private receive-stage tables only, in the retained cache root. Ciphertext is the only
  /// content SQLite (including its rollback journal) ever sees. The class/epoch fields are
  /// key locators; encrypted manifests bind them to the exact account/original/handle.
  private final class Store {
    enum Value { case text(String), blob(Data) }
    struct Row {
      let values: [Data]
      func text(_ index: Int) throws -> String {
        guard values.indices.contains(index), let text = String(data: values[index], encoding: .utf8) else { throw ArrivalFailure.invalidLayout }
        return text
      }
      func blob(_ index: Int) throws -> Data {
        guard values.indices.contains(index) else { throw ArrivalFailure.invalidLayout }
        return values[index]
      }
    }
    private var db: OpaquePointer?
    private var directoryFD: Int32 = -1
    private var committed = false
    init(directory: URL, create: Bool) throws {
      let path = directory.path
      // macOS owns these three aliases. Other symlink components are refused, including
      // an app-owned staging root redirected outside its injected account directory.
      let aliases = [("/var/", "/private/var/"), ("/tmp/", "/private/tmp/"), ("/etc/", "/private/etc/")]
      let resolved = aliases.first(where: { path.hasPrefix($0.0) }).map { $0.1 + path.dropFirst($0.0.count) } ?? path
      var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      guard fd >= 0 else { throw ArrivalFailure.unavailable }
      do {
        for component in resolved.split(separator: "/") {
          let name = String(component)
          if create, mkdirat(fd, name, 0o700) == 0 { guard fsync(fd) == 0 else { throw ArrivalFailure.unavailable } }
          let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard next >= 0 else { throw ArrivalFailure.invalidLayout }
          Darwin.close(fd); fd = next
        }
        let file = openat(fd, "arrival-range-stages.sqlite", O_RDWR | O_NOFOLLOW | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard file >= 0 else { throw ArrivalFailure.unavailable }
        defer { Darwin.close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == geteuid(), info.st_nlink == 1, fchmod(file, 0o600) == 0 else { throw ArrivalFailure.invalidLayout }
        var opened: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_NOFOLLOW | (create ? SQLITE_OPEN_CREATE : 0)
        let result = sqlite3_open_v2(resolved + "/arrival-range-stages.sqlite", &opened, flags, nil)
        guard result == SQLITE_OK, let opened else {
          if let opened { sqlite3_close(opened) }
          throw ArrivalFailure.unavailable
        }
        db = opened; directoryFD = fd
      } catch { Darwin.close(fd); throw error }
      do {
        sqlite3_busy_timeout(db, 0)
        try run("PRAGMA synchronous=FULL")
        try run("PRAGMA fullfsync=ON")
        try run("PRAGMA secure_delete=ON")
        if create {
          try run("CREATE TABLE IF NOT EXISTS account(owner TEXT NOT NULL)")
          try run("CREATE TABLE IF NOT EXISTS stages(id TEXT PRIMARY KEY, lookup TEXT UNIQUE, class TEXT NOT NULL, epoch TEXT NOT NULL, sealed BLOB NOT NULL)")
          try run("CREATE TABLE IF NOT EXISTS blocks(stage TEXT NOT NULL, token TEXT NOT NULL, sealed BLOB NOT NULL, PRIMARY KEY(stage, token))")
          guard fsync(directoryFD) == 0 else { throw ArrivalFailure.unavailable }
        }
      } catch {
        if let db { sqlite3_close(db) }; db = nil
        Darwin.close(directoryFD); directoryFD = -1
        throw error
      }
    }
    deinit {
      if let db { sqlite3_close(db) }
      if directoryFD >= 0 { Darwin.close(directoryFD) }
    }
    func transaction<T>(_ operation: () throws -> T) throws -> T {
      try run("BEGIN IMMEDIATE")
      defer { if !committed { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
      return try operation()
    }
    func commit() throws {
      try run("COMMIT")
      committed = true
      guard fsync(directoryFD) == 0 else { throw ArrivalFailure.unavailable }
    }
    func run(_ sql: String, _ values: [Value] = []) throws {
      let statement = try prepare(sql, values)
      defer { sqlite3_finalize(statement) }
      let result = sqlite3_step(statement)
      guard result == SQLITE_DONE || result == SQLITE_ROW else { throw ArrivalFailure.unavailable }
    }
    func row(_ sql: String, _ values: [Value] = []) throws -> Row? {
      let statement = try prepare(sql, values)
      defer { sqlite3_finalize(statement) }
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return nil }
      guard result == SQLITE_ROW else { throw ArrivalFailure.unavailable }
      var resultValues: [Data] = []
      for index in 0..<sqlite3_column_count(statement) {
        let count = Int(sqlite3_column_bytes(statement, index))
        // Corrupt/untrusted local rows cannot request an unbounded allocation. This is a
        // frame bound, never an original-size ceiling; originals span any number of rows.
        guard count >= 0, count <= 2 * ArrivalPinnedRangeStage.blockBytes else { throw ArrivalFailure.invalidLayout }
        if count == 0 { resultValues.append(Data()) }
        else {
          guard let bytes = sqlite3_column_blob(statement, index) else { throw ArrivalFailure.invalidLayout }
          resultValues.append(Data(bytes: bytes, count: count))
        }
      }
      return Row(values: resultValues)
    }
    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
        if let statement { sqlite3_finalize(statement) }
        throw ArrivalFailure.unavailable
      }
      do {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in values.enumerated() {
          let result: Int32
          switch value {
          case .text(let text): result = text.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient) }
          case .blob(let data): result = data.withUnsafeBytes { sqlite3_bind_blob(statement, Int32(index + 1), $0.baseAddress, Int32(data.count), transient) }
          }
          guard result == SQLITE_OK else { throw ArrivalFailure.unavailable }
        }
        return statement
      } catch { sqlite3_finalize(statement); throw error }
    }
  }
}
