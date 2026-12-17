import CryptoKit
import Darwin
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// A logical structured-clone graph. References preserve cycles, shared objects and array holes;
/// JSON's number/null coercions never stand in for IndexedDB keys or structured values.
enum NativeArrivalB7SiteValues {
  struct Handle: Codable, Equatable, Hashable, Sendable {
    let id: UUID
    let bytes: Int64
    let sha256: String
    func validate() throws {
      guard bytes >= 0, sha256.utf8.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
        throw BackendArrivalB7Failure.invalidContent
      }
    }
  }
  indirect enum Key: Codable, Equatable, Sendable {
    case number(Double), date(Double), string(String), binary(Handle), array([Key])
    case stringUTF16([UInt16])
    private enum CodingKeys: String, CodingKey { case type, bits, text, handle, keys, units }
    init(from decoder: any Decoder) throws {
      let fields = try decoder.container(keyedBy: CodingKeys.self)
      switch try fields.decode(String.self, forKey: .type) {
      case "number", "date":
        let tag = try fields.decode(String.self, forKey: .type)
        let text = try fields.decode(String.self, forKey: .bits)
        guard let bits = UInt64(text, radix: 16), text.count == 16 else { throw BackendArrivalB7Failure.invalidContent }
        self = tag == "number" ? .number(Double(bitPattern: bits)) : .date(Double(bitPattern: bits))
      case "string": self = .string(try fields.decode(String.self, forKey: .text))
      case "stringUTF16": self = .stringUTF16(try fields.decode([UInt16].self, forKey: .units))
      case "binary": self = .binary(try fields.decode(Handle.self, forKey: .handle))
      case "array": self = .array(try fields.decode([Key].self, forKey: .keys))
      default: throw BackendArrivalB7Failure.invalidContent
      }
    }
    func encode(to encoder: any Encoder) throws {
      var fields = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .number(let value), .date(let value):
        if case .number = self { try fields.encode("number", forKey: .type) }
        else { try fields.encode("date", forKey: .type) }
        try fields.encode(String(format: "%016llx", value.bitPattern), forKey: .bits)
      case .string(let value): try fields.encode("string", forKey: .type)
      try fields.encode(value, forKey: .text)
      case .stringUTF16(let units): try fields.encode("stringUTF16", forKey: .type)
      try fields.encode(units, forKey: .units)
      case .binary(let value): try fields.encode("binary", forKey: .type)
      try fields.encode(value, forKey: .handle)
      case .array(let value): try fields.encode("array", forKey: .type)
      try fields.encode(value, forKey: .keys)
      }
    }
    func identity() throws -> NativeRPCValue {
      switch self {
      case .number(let value): return .object([.init("number", .string(String(format: "%016llx", value == 0 ? 0 : value.bitPattern)))])
      case .date(let value): return .object([.init("date", .string(String(format: "%016llx", value == 0 ? 0 : value.bitPattern)))])
      case .string(let value): return Self.textIdentity(Array(value.utf16))
      case .stringUTF16(let units): return Self.textIdentity(units)
      case .binary(let value): return .object([.init("binary", .string(value.sha256)), .init("bytes", .string(String(value.bytes)))])
      case .array(let values): return .object([.init("array", .array(try values.map { try $0.identity() }))])
      }
    }
    private static func textIdentity(_ units: [UInt16]) -> NativeRPCValue {
      .object([.init("stringUTF16", .array(units.map { .number(Double($0)) }))])
    }
    func validate() throws {
      var pending = [self]
      while let key = pending.popLast() {
        switch key {
        case .number(let value):
          guard !value.isNaN else { throw BackendArrivalB7Failure.invalidContent }
        case .date(let value):
          guard value.isFinite, abs(value) <= 8_640_000_000_000_000, value.rounded() == value else {
            throw BackendArrivalB7Failure.invalidContent
          }
        case .binary(let handle): try handle.validate()
        case .array(let keys): pending.append(contentsOf: keys.reversed())
        case .string, .stringUTF16: break
        }
      }
    }
  }
  // Binary encodings avoid JSON's nonfinite-number refusal and retain typed date keys.
  enum Atom: Codable, Equatable, Sendable {
    case undefined, null, bool(Bool), string(String), number(String), bigint(String), reference(Int)
    case stringUTF16([UInt16])
  }
  enum Node: Codable, Equatable, Sendable {
    case object([Property]), array(length: Int, elements: [Element]), map([Pair]), set([Atom])
    case objectUTF16([UTF16Property])
    case arrayProperties(length: Int, elements: [Element], properties: [UTF16Property])
    case date(String), regexp(source: String, flags: String), buffer(Handle)
    case view(kind: String, buffer: Int, offset: Int, length: Int)
    case blob(Handle, mime: String), file(Handle, mime: String, name: String, modifiedAt: Int64)
    case fileUTF16(Handle, mime: String, name: [UInt16], modifiedAt: Int64)
    case regexpUTF16(source: [UInt16], flags: String)
    case imageData(width: Int, height: Int, colorSpace: String, pixelFormat: String, data: Int)
  }
  struct UTF16Property: Codable, Equatable, Sendable {
    let name: [UInt16]
    let value: Atom
  }
  struct Property: Codable, Equatable, Sendable { let name: String
  let value: Atom }
  struct Element: Codable, Equatable, Sendable { let index: Int
  let value: Atom }
  struct Pair: Codable, Equatable, Sendable { let key: Atom
  let value: Atom }
  struct Value: Codable, Equatable, Sendable {
    let root: Atom
    let nodes: [Node]
    func validate() throws {
      func atom(_ value: Atom) throws {
        switch value {
        case .reference(let index):
          guard nodes.indices.contains(index) else { throw BackendArrivalB7Failure.invalidContent }
        case .number(let text):
          guard ["NaN", "Infinity", "-Infinity", "-0"].contains(text) || Double(text)?.isFinite == true else {
            throw BackendArrivalB7Failure.invalidContent
          }
        case .bigint(let text):
          guard text.range(of: #"^-?(0|[1-9][0-9]*)$"#, options: .regularExpression) != nil else {
            throw BackendArrivalB7Failure.invalidContent
          }
        case .undefined, .null, .bool, .string, .stringUTF16: break
        }
      }
      try atom(root)
      for node in nodes {
        switch node {
        case .object(let properties):
          guard Set(properties.map { Data($0.name.utf8) }).count == properties.count else { throw BackendArrivalB7Failure.invalidContent }
          for property in properties { try atom(property.value) }
        case .objectUTF16(let properties):
          guard Set(properties.map(\.name)).count == properties.count else { throw BackendArrivalB7Failure.invalidContent }
          for property in properties { try atom(property.value) }
        case .arrayProperties(let length, let elements, let properties):
          guard length >= 0, length <= 4_294_967_295,
            Set(elements.map(\.index)).count == elements.count,
            elements.allSatisfy({ $0.index >= 0 && $0.index < length }) else { throw BackendArrivalB7Failure.invalidContent }
          guard Set(properties.map(\.name)).count == properties.count else { throw BackendArrivalB7Failure.invalidContent }
          for property in properties {
            let name = String(decoding: property.name, as: UTF16.self)
            // Array indices and length are represented once, in their dedicated fields.
            guard name != "length", UInt32(name).map({ String($0) != name || $0 == UInt32.max }) ?? true else {
              throw BackendArrivalB7Failure.invalidContent
            }
            try atom(property.value)
          }
          for element in elements { try atom(element.value) }
        case .array(let length, let elements):
          guard length >= 0, length <= 4_294_967_295, Set(elements.map(\.index)).count == elements.count,
            elements.allSatisfy({ $0.index >= 0 && $0.index < length }) else { throw BackendArrivalB7Failure.invalidContent }
          for element in elements { try atom(element.value) }
        case .map(let pairs): for pair in pairs { try atom(pair.key)
        try atom(pair.value) }
        case .set(let values): for value in values { try atom(value) }
        case .buffer(let handle), .blob(let handle, _), .file(let handle, _, _, _), .fileUTF16(let handle, _, _, _): try handle.validate()
        case .view(let kind, let buffer, let offset, let length):
          guard ["DataView", "Int8Array", "Uint8Array", "Uint8ClampedArray", "Int16Array", "Uint16Array",
            "Int32Array", "Uint32Array", "Float16Array", "Float32Array", "Float64Array", "BigInt64Array", "BigUint64Array"].contains(kind),
            nodes.indices.contains(buffer), offset >= 0, length >= 0 else { throw BackendArrivalB7Failure.invalidContent }
          guard case .buffer(let handle) = nodes[buffer] else { throw BackendArrivalB7Failure.invalidContent }
          let width = Self.viewWidth(kind)
          let bytes = length.multipliedReportingOverflow(by: width)
          guard !bytes.overflow, offset % width == 0, Int64(offset) <= handle.bytes,
            Int64(bytes.partialValue) <= handle.bytes - Int64(offset) else { throw BackendArrivalB7Failure.invalidContent }
        case .date(let value):
          if value != "NaN" {
            guard let date = Double(value), date.isFinite, abs(date) <= 8_640_000_000_000_000,
              date.rounded() == date else { throw BackendArrivalB7Failure.invalidContent }
          }
        case .imageData(let width, let height, let colorSpace, let pixelFormat, let data):
          let pixels = width.multipliedReportingOverflow(by: height)
          let elements = pixels.partialValue.multipliedReportingOverflow(by: 4)
          guard width > 0, height > 0, !pixels.overflow, !elements.overflow,
            ["srgb", "display-p3"].contains(colorSpace), nodes.indices.contains(data),
            case .view(let kind, _, _, let length) = nodes[data], length == elements.partialValue,
            (pixelFormat == "rgba-unorm8" && kind == "Uint8ClampedArray") ||
              (pixelFormat == "rgba-float16" && kind == "Float16Array") else { throw BackendArrivalB7Failure.invalidContent }
        case .regexp(_, let flags), .regexpUTF16(_, let flags):
          guard Set(flags).count == flags.count, flags.allSatisfy({ "dgimsuvy".contains($0) }),
            !(flags.contains("u") && flags.contains("v")) else {
            throw BackendArrivalB7Failure.invalidContent
          }
        }
      }
    }
  }
  enum KeyPath: Codable, Equatable, Sendable {
    case none, string(String), compound([String])
    case stringUTF16([UInt16]), compoundUTF16([[UInt16]])
  }
  struct Index: Codable, Equatable, Sendable { let name: String
  let keyPath: KeyPath
  let unique: Bool
  let multiEntry: Bool }
  struct Row: Codable, Equatable, Sendable { let key: Key
  let value: Value }
  struct Store: Codable, Equatable, Sendable {
    let name: String
    let keyPath: KeyPath
    let autoIncrement: Bool
    /// IDB's hidden generator is not derivable from the greatest currently retained key.
    /// Without an exact generator read/import capability this store is explicitly unsupported.
    let nextGeneratedKey: Double?
    let indexes: [Index]
    let rows: [Row]
  }
  struct Database: Codable, Equatable, Sendable { let name: String
  let version: UInt64
  let stores: [Store] }
  struct Local: Codable, Equatable, Sendable { let key: String
  let value: String }
  struct Origin: Codable, Equatable, Sendable {
    let origin: String
    let localStorage: [Local]
    let databases: [Database]
  }
  struct Snapshot: Codable, Equatable, Sendable {
    let profileID: String
    let revision: String
    let origins: [Origin]
    let complete: Bool
    let unsupported: [String]
    func sameLogicalContents(as other: Snapshot) throws -> Bool {
      try NativeArrivalB7SiteValues.logicalIdentity(self) == NativeArrivalB7SiteValues.logicalIdentity(other)
    }
    func validate() throws {
      guard BackendBrowserProfiles.validID(profileID), !revision.isEmpty, complete, unsupported.isEmpty,
        Set(origins.map(\.origin)).count == origins.count else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      for origin in origins {
        guard BackendBrowserPasswords.origin(origin.origin) == origin.origin,
          Set(origin.localStorage.map { Data($0.key.utf8) }).count == origin.localStorage.count,
          Set(origin.databases.map { Data($0.name.utf8) }).count == origin.databases.count else { throw BackendArrivalB7Failure.invalidContent }
        for database in origin.databases {
          guard database.version > 0,
            Set(database.stores.map { Data($0.name.utf8) }).count == database.stores.count else { throw BackendArrivalB7Failure.invalidContent }
          for store in database.stores {
            guard Set(store.indexes.map { Data($0.name.utf8) }).count == store.indexes.count else { throw BackendArrivalB7Failure.invalidContent }
            try NativeArrivalB7SiteValues.validateStore(path: store.keyPath, auto: store.autoIncrement, next: store.nextGeneratedKey)
            for index in store.indexes {
              try NativeArrivalB7SiteValues.validateIndex(path: index.keyPath, multi: index.multiEntry)
            }
            var keys: Set<Data> = []
            for row in store.rows {
              try row.key.validate()
              try row.value.validate()
              guard keys.insert(try NativeArrivalB7SiteValues.keyIdentity(row.key)).inserted else { throw BackendArrivalB7Failure.invalidContent }
            }
          }
        }
      }
    }
  }

  /// Required capability of the real partition/navigation owner. No production implementation is
  /// manufactured from a WKWebsiteDataRecord.displayName, a live tab or a copied WebKit database.
  @MainActor
  protocol Owner: AnyObject {
    func capture(profileID: String) async throws -> Snapshot
    func stage(_ snapshot: Snapshot, expectedRevision: String) async throws -> UUID
    func write(_ stage: UUID, authority: BackendArrivalW5Browser.Authority,
      admission: BackendArrivalB7ProfileAdmission) async throws
    func readback(_ stage: UUID) async throws -> Snapshot
    func finish(_ stage: UUID, authority: BackendArrivalW5Browser.Authority,
      admission: BackendArrivalB7ProfileAdmission) throws
    func complete(_ stage: UUID) async throws
    func abandon(_ stage: UUID) async throws
  }

  /// One adapter for native owners and fixtures. A failed independent readback rolls back through
  /// that same owner; a receipt is impossible until its final synchronous guarded finish.
  @MainActor
  static func place(_ snapshot: Snapshot, owner: any Owner, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority) async throws {
    try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
      try await transaction(snapshot, owner: owner, profiles: profiles, authority: authority)
    }
  }
  @MainActor
  private static func transaction(_ snapshot: Snapshot, owner: any Owner, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority) async throws {
    try snapshot.validate()
    try await authority.check()
    let admission = try await profiles.arrivalB7Admit(snapshot.profileID)
    do {
      let prior = try await owner.capture(profileID: snapshot.profileID)
      try prior.validate()
      guard prior.profileID == snapshot.profileID else { throw CodecFailure.invalidBinding }
      if prior.revision == snapshot.revision {
        guard try prior.sameLogicalContents(as: snapshot) else { throw BackendArrivalB7Failure.staleRevision }
      }
      try await authority.check()
      try admission.lifetime.check()
      let stage = try await owner.stage(snapshot, expectedRevision: prior.revision)
      do {
        try await authority.check()
        try admission.lifetime.check()
        try await owner.write(stage, authority: authority, admission: admission)
        let actual = try await owner.readback(stage)
        try actual.validate()
        guard try await verify(snapshot, actual, owner: owner, stage: stage, committed: false) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        try await authority.check()
        try admission.lifetime.check()
        try owner.finish(stage, authority: authority, admission: admission)
        let committed = try await owner.capture(profileID: snapshot.profileID)
        try committed.validate()
        guard try await verify(snapshot, committed, owner: owner, stage: stage, committed: true) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        try await authority.check()
        try admission.lifetime.check()
        try await owner.complete(stage)
      } catch {
        // Rollback failure is a failure too; neither path returns a successful receipt.
        do { try await owner.abandon(stage) }
        catch { throw BackendArrivalB7Failure.unavailable("siteValues.rollback") }
        throw error
      }
      await profiles.arrivalB7Release(admission)
    } catch {
      await profiles.arrivalB7Release(admission)
      throw error
    }
  }
}

/// Safe native envelope IO, only called by the already-retained owner with its explicit file URL.
/// Fsync plus independent readback precede a receipt. It has no path resolver or autonomous store.
enum NativeArrivalB7OwnerFile {
  static func directory(_ root: URL) throws -> Int32 {
    guard root.isFileURL, root.path.hasPrefix("/"), !root.path.contains("\0") else { throw BackendArrivalB7Failure.damagedOwner }
    var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    do {
      for part in ArrivalNativeSystemPath.path(root.path).split(separator: "/").map(String.init) {
        guard part != ".", part != ".." else { throw BackendArrivalB7Failure.damagedOwner }
        let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
        Darwin.close(fd)
        fd = next
      }
      return fd
    } catch { Darwin.close(fd)
    throw error }
  }
  static func read(_ file: URL) throws -> Data? {
    let parent = try directory(file.deletingLastPathComponent())
    defer { Darwin.close(parent) }
    let fd = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_size >= 0, info.st_size <= 64 * 1024 * 1024 else { throw BackendArrivalB7Failure.damagedOwner }
    let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: Int(info.st_size) + 1) ?? Data()
    guard data.count == info.st_size else { throw BackendArrivalB7Failure.damagedOwner }
    return data
  }
  static func write(_ bytes: Data, to file: URL) throws {
    guard bytes.count <= 64 * 1024 * 1024 else { throw BackendArrivalB7Failure.unavailable("browser.largeOwnerEnvelope") }
    let parent = try directory(file.deletingLastPathComponent())
    defer { Darwin.close(parent) }
    let temporary = ".b7-" + UUID().uuidString
    let fd = openat(parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    defer { Darwin.close(fd)
    _ = unlinkat(parent, temporary, 0) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try handle.write(contentsOf: bytes)
    guard fsync(fd) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
    try handle.seek(toOffset: 0)
    guard try handle.read(upToCount: bytes.count + 1) == bytes,
      renameat(parent, temporary, parent, file.lastPathComponent) == 0 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    guard fsync(parent) == 0, try read(file) == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
  }
}

/// Bounded transfer staging owned by the browser attachment. Handles name immutable logical
/// bytes, never a caller-supplied path. No file survives abandon/stop and no live database is read.
actor NativeArrivalB7SiteContent {
  typealias Handle = NativeArrivalB7SiteValues.Handle
  private struct Stamp: Equatable {
    let modified: Int64
    let modifiedNanos: Int64
    let changed: Int64
    let changedNanos: Int64
    init(_ info: stat) {
      modified = Int64(info.st_mtimespec.tv_sec)
      modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
      changed = Int64(info.st_ctimespec.tv_sec)
      changedNanos = Int64(info.st_ctimespec.tv_nsec)
    }
  }
  private struct Stage {
    let handle: Handle
    let fd: Int32
    let directory: Int32
    let name: String
    var offset: Int64 = 0
    var finished = false
    var stamp: Stamp?
  }
  private let root: URL
  private var stages: [UUID: Stage] = [:]
  private var stopped = false
  init(root: URL) { self.root = root }

  private func directory() throws -> Int32 {
    guard root.isFileURL, root.path.hasPrefix("/"), root.path != "/", !root.path.contains("\0") else {
      throw BackendArrivalB7Failure.invalidContent
    }
    var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
    do {
      let parts = ArrivalNativeSystemPath.path(root.path).split(separator: "/").map(String.init)
      for (index, part) in parts.enumerated() {
        guard part != ".", part != ".." else { throw BackendArrivalB7Failure.invalidContent }
        var next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if next < 0, errno == ENOENT, index == parts.count - 1 {
          guard mkdirat(fd, part, 0o700) == 0 || errno == EEXIST else { throw BackendArrivalB7Failure.damagedOwner }
          next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard next >= 0 else { throw BackendArrivalB7Failure.damagedOwner }
        Darwin.close(fd)
        fd = next
      }
      return fd
    } catch { Darwin.close(fd)
    throw error }
  }
  func stage(_ handle: Handle, authority: BackendArrivalW5Browser.Authority) throws {
    try handle.validate()
    guard !stopped, stages[handle.id] == nil else { throw BackendArrivalB7Failure.retired }
    try authority.withMutation {
      let parent = try directory()
      let name = handle.id.uuidString.lowercased()
      let fd = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { Darwin.close(parent)
      throw BackendArrivalB7Failure.damagedOwner }
      stages[handle.id] = Stage(handle: handle, fd: fd, directory: parent, name: name)
    }
  }
  func write(_ handle: Handle, offset: Int64, bytes: Data, authority: BackendArrivalW5Browser.Authority) throws {
    guard !stopped, var stage = stages[handle.id], stage.handle == handle, !stage.finished,
      offset == stage.offset, !bytes.isEmpty, bytes.count <= CloudArrivalBundle.readBufferBytes,
      Int64(bytes.count) <= handle.bytes - offset else { throw BackendArrivalB7Failure.invalidContent }
    try authority.withMutation {
      try FileHandle(fileDescriptor: stage.fd, closeOnDealloc: false).write(contentsOf: bytes)
      stage.offset += Int64(bytes.count)
      stages[handle.id] = stage
    }
  }
  func finish(_ handle: Handle, authority: BackendArrivalW5Browser.Authority) throws {
    guard !stopped, var stage = stages[handle.id], stage.handle == handle,
      stage.offset == handle.bytes else { throw BackendArrivalB7Failure.invalidContent }
    try authority.withMutation {
      guard fsync(stage.fd) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
    }
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < handle.bytes {
      try authority.withMutation {}
      let bytes = try read(stage, offset: offset, maximum: CloudArrivalBundle.readBufferBytes)
      guard !bytes.isEmpty else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      hash.update(data: bytes)
      offset += Int64(bytes.count)
    }
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard digest == handle.sha256 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    try authority.withMutation {
      guard fsync(stage.directory) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
      var info = stat()
      guard fstat(stage.fd, &info) == 0 else { throw BackendArrivalB7Failure.damagedOwner }
      stage.stamp = Stamp(info)
      stage.finished = true
      stages[handle.id] = stage
    }
  }
  func read(_ handle: Handle, offset: Int64, maximum: Int) throws -> Data {
    guard !stopped, let stage = stages[handle.id], stage.handle == handle, stage.finished else {
      throw BackendArrivalB7Failure.invalidContent
    }
    return try read(stage, offset: offset, maximum: maximum)
  }
  private func read(_ stage: Stage, offset: Int64, maximum: Int) throws -> Data {
    guard maximum > 0, offset >= 0, offset <= stage.handle.bytes else { throw BackendArrivalB7Failure.invalidContent }
    var info = stat(), named = stat()
    guard fstat(stage.fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == stage.offset,
      fstatat(stage.directory, stage.name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      named.st_ino == info.st_ino, named.st_dev == info.st_dev else { throw BackendArrivalB7Failure.staleRevision }
    if let stamp = stage.stamp, stamp != Stamp(info) { throw BackendArrivalB7Failure.staleRevision }
    let count = Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), stage.handle.bytes - offset))
    var bytes = [UInt8](repeating: 0, count: count)
    var filled = 0
    while filled < count {
      let got = bytes.withUnsafeMutableBytes { buffer in
        guard let base = buffer.baseAddress else { return -1 }
        return pread(stage.fd, base.advanced(by: filled), count - filled, off_t(offset + Int64(filled)))
      }
      if got < 0, errno == EINTR { continue }
      guard got > 0 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
      filled += got
    }
    return Data(bytes)
  }
  func abandon(_ handle: Handle) throws {
    guard let stage = stages[handle.id] else { return }
    guard stage.handle == handle else { throw BackendArrivalB7Failure.invalidContent }
    stages[handle.id] = nil
    defer { Darwin.close(stage.fd)
    Darwin.close(stage.directory) }
    var held = stat(), named = stat()
    guard fstat(stage.fd, &held) == 0, fstatat(stage.directory, stage.name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      held.st_ino == named.st_ino, held.st_dev == named.st_dev,
      unlinkat(stage.directory, stage.name, 0) == 0, fsync(stage.directory) == 0 else {
      throw BackendArrivalB7Failure.staleRevision
    }
  }
  func stop() throws {
    stopped = true
    var failure: (any Error)?
    for handle in stages.values.map(\.handle) {
      do { try abandon(handle) } catch { if failure == nil { failure = error } }
    }
    if let failure { throw failure }
  }
}

extension NativeArrivalB7SiteValues {
  /// These are content failures, not a guessed empty site. Only fixed diagnostic codes travel;
  /// provider exception text can contain credentials or values and must stay out of progress.
  enum NotCarriedReason: String, Codable, Sendable, CaseIterable {
    case blob, file, cryptoKey, structuredClone, originInventory, keyGenerator
    case nativeRead, nativeWrite, independentReadback, websiteDataType

    var explanation: String {
      switch self {
      case .blob: return "WebKit could not carry this site's Blob data."
      case .file: return "WebKit could not carry this site's File data."
      case .cryptoKey: return "WebKit could not carry this site's stored CryptoKey."
      case .structuredClone: return "This site contains a structured value WebKit could not carry."
      case .originInventory: return "WebKit could not confirm every origin for this site."
      case .keyGenerator: return "WebKit could not preserve this site's IndexedDB key generator."
      case .nativeRead: return "WebKit could not read all of this site's data."
      case .nativeWrite: return "WebKit could not restore all of this site's data."
      case .independentReadback: return "This site's restored data did not pass independent readback."
      case .websiteDataType: return "This site has website data the supported API could not carry."
      }
    }
  }

  enum Frame: Equatable, Sendable {
    case origin(String)
    case localStorage(origin: String, key: String, value: String)
    case database(origin: String, name: String, version: UInt64)
    case store(origin: String, database: String, name: String, keyPath: KeyPath,
      autoIncrement: Bool, nextGeneratedKey: Double?)
    case index(origin: String, database: String, store: String, value: Index)
    case row(origin: String, database: String, store: String, value: Row)
    case endOrigin(String)
    case complete
    // A Swift String cannot contain an unpaired surrogate. These additive forms carry the
    // original JavaScript code units, including database/store/index names and key paths.
    case utf16(UTF16Frame)
    case notCarried(origin: String, reason: NotCarriedReason)
    case incomplete
    case content(handle: Handle, offset: Int64, bytes: Data)
    case endContent(Handle)
    case unavailableSite(name: String, reason: NotCarriedReason)
  }
  enum UTF16Frame: Equatable, Sendable {
    case localStorage(origin: String, key: [UInt16], value: [UInt16])
    case database(origin: String, name: [UInt16], version: UInt64)
    case store(origin: String, database: [UInt16], name: [UInt16], keyPath: KeyPath,
      autoIncrement: Bool, nextGeneratedKey: Double?)
    case index(origin: String, database: [UInt16], store: [UInt16], name: [UInt16],
      keyPath: KeyPath, unique: Bool, multiEntry: Bool)
    case row(origin: String, database: [UInt16], store: [UInt16], value: Row)
  }
  struct Stream: Sendable {
    let profileID: String
    let revision: String
    let frames: AsyncThrowingStream<Frame, Error>
    init(profileID: String, revision: String, frames: AsyncThrowingStream<Frame, Error>) {
      self.profileID = profileID
      self.revision = revision
      self.frames = frames
    }
  }
  enum Payload: Sendable {
    case logical(Stream)
    // Compatibility with G63/Q2. There is deliberately no archive constructor or selection
    // fallback: the 26 Nov probe ruling orders logical transfer with named incomplete sites.
    case sealedProfileArchive(profileID: String, revision: String, original: ArrivalPinnedRangeStage.Original)
  }
  enum CodecFailure: Error, Equatable, Sendable {
    case invalidBinding, invalidOrder, duplicateIdentity, invalidValue, truncated, trailingBytes
    case unknownFormat, incompleteInventory, invalidRange
  }
  struct SiteStatus: Equatable, Sendable {
    let origin: String
    let notCarried: [NotCarriedReason]
    /// Source representation coverage only; placement still requires the real owner receipt.
    var fullyRepresented: Bool { notCarried.isEmpty }
  }

  struct UnavailableSite: Equatable, Sendable {
    let name: String
    let reason: NotCarriedReason
  }

  /// One validator shared by producer, decoder and progress intake. Store frames are contiguous;
  /// an index follows its store and precedes its rows. Zero requires an explicit terminal frame.
  struct FrameValidator {
    private struct Content {
      let handle: Handle
      var offset: Int64 = 0
      var hash = SHA256()
      var finished = false
    }
    private var origins: Set<String> = []
    private var current: String?
    private var locals: Set<[UInt16]> = []
    private var databases: Set<[UInt16]> = []
    private var database: [UInt16]?
    private var stores: Set<[UInt16]> = []
    private var store: [UInt16]?
    private var indexes: Set<[UInt16]> = []
    private var keys: Set<Data> = []
    private var rowsStarted = false
    private var handles: [UUID: Content] = [:]
    private var originHandles: Set<UUID> = []
    private var issues: [NotCarriedReason] = []
    private var hasFailures = false
    private var unavailableNames: Set<[UInt16]> = []
    private(set) var sites: [SiteStatus] = []
    private(set) var unavailableSites: [UnavailableSite] = []
    private(set) var ended = false

    mutating func accept(_ frame: Frame) throws {
      guard !ended else { throw CodecFailure.trailingBytes }
      switch frame {
      case .origin(let origin):
        guard current == nil, BackendBrowserPasswords.origin(origin) == origin else { throw CodecFailure.invalidOrder }
        guard origins.insert(origin).inserted else { throw CodecFailure.duplicateIdentity }
        current = origin
        locals = []; databases = []; database = nil; stores = []; store = nil; issues = []; originHandles = []
      case .localStorage(let origin, let key, _):
        try local(origin, Array(key.utf16))
      case .database(let origin, let name, let version):
        try beginDatabase(origin, Array(name.utf16), version)
      case .store(let origin, let database, let name, let path, let auto, let next):
        try beginStore(origin, Array(database.utf16), Array(name.utf16), path, auto, next)
      case .index(let origin, let database, let store, let value):
        try index(origin, Array(database.utf16), Array(store.utf16), Array(value.name.utf16), value.keyPath, value.multiEntry)
      case .row(let origin, let database, let store, let value):
        try row(origin, Array(database.utf16), Array(store.utf16), value)
      case .utf16(let raw):
        switch raw {
        case .localStorage(let origin, let key, _): try local(origin, key)
        case .database(let origin, let name, let version): try beginDatabase(origin, name, version)
        case .store(let origin, let database, let name, let path, let auto, let next):
          try beginStore(origin, database, name, path, auto, next)
        case .index(let origin, let database, let store, let name, let path, _, let multi):
          try index(origin, database, store, name, path, multi)
        case .row(let origin, let database, let store, let value): try row(origin, database, store, value)
        }
      case .notCarried(let origin, let reason):
        try requireOrigin(origin)
        guard !issues.contains(reason) else { throw CodecFailure.duplicateIdentity }
        issues.append(reason)
        hasFailures = true
      case .unavailableSite(let name, let reason):
        // WKWebsiteDataRecord names a domain, not an exact origin. Preserve that failure
        // label separately; manufacturing an https origin would invent a partition.
        guard current == nil, !name.isEmpty else { throw CodecFailure.invalidOrder }
        guard unavailableNames.insert(Array(name.utf16)).inserted else { throw CodecFailure.duplicateIdentity }
        unavailableSites.append(.init(name: name, reason: reason))
        hasFailures = true
      case .content(let handle, let offset, let bytes):
        guard current != nil, originHandles.contains(handle.id), var content = handles[handle.id],
          content.handle == handle, !content.finished, offset == content.offset,
          !bytes.isEmpty, bytes.count <= CloudArrivalBundle.readBufferBytes,
          Int64(bytes.count) <= handle.bytes - content.offset else { throw CodecFailure.invalidRange }
        content.hash.update(data: bytes)
        content.offset += Int64(bytes.count)
        handles[handle.id] = content
      case .endContent(let handle):
        guard current != nil, originHandles.contains(handle.id), var content = handles[handle.id],
          content.handle == handle, !content.finished, content.offset == handle.bytes else { throw CodecFailure.invalidRange }
        guard content.hash.finalize().map({ String(format: "%02x", $0) }).joined() == handle.sha256 else {
          throw CodecFailure.invalidValue
        }
        content.finished = true
        handles[handle.id] = content
      case .endOrigin(let origin):
        try requireOrigin(origin)
        guard originHandles.allSatisfy({ handles[$0]?.finished == true }) else { throw CodecFailure.incompleteInventory }
        sites.append(.init(origin: origin, notCarried: issues))
        current = nil
      case .complete:
        guard current == nil, !hasFailures else { throw CodecFailure.incompleteInventory }
        ended = true
      case .incomplete:
        guard current == nil, hasFailures else { throw CodecFailure.invalidOrder }
        ended = true
      }
    }
    func finish() throws {
      guard ended, current == nil else { throw CodecFailure.truncated }
    }
    private func requireOrigin(_ origin: String) throws {
      guard current == origin else { throw CodecFailure.invalidOrder }
    }
    private mutating func local(_ origin: String, _ key: [UInt16]) throws {
      try requireOrigin(origin)
      guard database == nil else { throw CodecFailure.invalidOrder }
      guard locals.insert(key).inserted else { throw CodecFailure.duplicateIdentity }
    }
    private mutating func beginDatabase(_ origin: String, _ name: [UInt16], _ version: UInt64) throws {
      try requireOrigin(origin)
      guard version > 0 else { throw CodecFailure.invalidValue }
      guard databases.insert(name).inserted else { throw CodecFailure.duplicateIdentity }
      database = name; stores = []; store = nil
    }
    private mutating func beginStore(_ origin: String, _ database: [UInt16], _ name: [UInt16],
      _ path: KeyPath, _ auto: Bool, _ next: Double?) throws {
      try requireOrigin(origin)
      guard self.database == database else { throw CodecFailure.invalidOrder }
      try NativeArrivalB7SiteValues.validateStore(path: path, auto: auto, next: next)
      guard stores.insert(name).inserted else { throw CodecFailure.duplicateIdentity }
      store = name; indexes = []; keys = []; rowsStarted = false
    }
    private mutating func index(_ origin: String, _ database: [UInt16], _ store: [UInt16],
      _ name: [UInt16], _ path: KeyPath, _ multi: Bool) throws {
      try target(origin, database, store)
      guard !rowsStarted else { throw CodecFailure.invalidOrder }
      try NativeArrivalB7SiteValues.validateIndex(path: path, multi: multi)
      guard indexes.insert(name).inserted else { throw CodecFailure.duplicateIdentity }
    }
    private mutating func row(_ origin: String, _ database: [UInt16], _ store: [UInt16], _ row: Row) throws {
      try target(origin, database, store)
      try row.key.validate()
      try row.value.validate()
      for handle in NativeArrivalB7SiteValues.handles(in: row) {
        if let prior = handles[handle.id] {
          guard prior.handle == handle else { throw CodecFailure.duplicateIdentity }
        } else { handles[handle.id] = Content(handle: handle) }
        originHandles.insert(handle.id)
      }
      guard keys.insert(try NativeArrivalB7SiteValues.keyIdentity(row.key)).inserted else { throw CodecFailure.duplicateIdentity }
      rowsStarted = true
    }
    private func target(_ origin: String, _ database: [UInt16], _ store: [UInt16]) throws {
      try requireOrigin(origin)
      guard self.database == database, self.store == store else { throw CodecFailure.invalidOrder }
    }
  }

  static func validateStore(path: KeyPath, auto: Bool, next: Double?) throws {
    if auto {
      guard let next, next >= 1, next <= 9_007_199_254_740_992,
        next.isFinite, next.rounded() == next else { throw BackendArrivalB7Failure.unavailable("indexedDB.keyGenerator") }
      switch path {
      case .compound, .compoundUTF16: throw CodecFailure.invalidValue
      case .string(let name) where name.isEmpty: throw CodecFailure.invalidValue
      case .stringUTF16(let units) where units.isEmpty: throw CodecFailure.invalidValue
      case .none, .string, .stringUTF16: break
      }
    } else if next != nil { throw CodecFailure.invalidValue }
  }
  static func validateIndex(path: KeyPath, multi: Bool) throws {
    switch path {
    case .none: throw CodecFailure.invalidValue
    case .compound, .compoundUTF16: if multi { throw CodecFailure.invalidValue }
    case .string, .stringUTF16: break
    }
  }

  /// Wire v1 uses tagged fields and UTF-16 code units, not JSON number/string coercions.
  /// IO chunks are bounded; neither a profile, a frame nor a string has a content-size cap.
  /// A Row necessarily owns its graph because G63 exposes it as one value. No producer Task
  /// prefetches rows; the unfolding decoder reads only when its caller requests the next frame.
  static func encode(_ stream: Stream, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
    guard BackendBrowserProfiles.validID(stream.profileID), !stream.revision.isEmpty else { throw CodecFailure.invalidBinding }
    var writer = WireWriter(emit: emit)
    try await writer.raw(Data([0x54, 0x44, 0x53, 0x56, 1]))
    try await writer.text(stream.profileID)
    try await writer.text(stream.revision)
    var validator = FrameValidator()
    var terminal: Frame?
    for try await frame in stream.frames {
      try Task.checkCancellation()
      try validator.accept(frame)
      if validator.ended { terminal = frame } else { try await writer.frame(frame) }
    }
    try validator.finish()
    guard let terminal else { throw CodecFailure.truncated }
    try await writer.frame(terminal)
    try await writer.flush()
  }
  static func decode(profileID: String, revision: String,
    read: @escaping @Sendable (Int64, Int) async throws -> Data) -> AsyncThrowingStream<Frame, Error> {
    let reader = WireReader(profileID: profileID, revision: revision, read: read)
    return AsyncThrowingStream(unfolding: { try await reader.next() })
  }

  private struct WireWriter {
    let emit: @Sendable (Data) async throws -> Void
    private var buffer = Data()
    init(emit: @escaping @Sendable (Data) async throws -> Void) { self.emit = emit }
    mutating func flush() async throws {
      guard !buffer.isEmpty else { return }
      try Task.checkCancellation()
      let chunk = buffer
      buffer = Data()
      try await emit(chunk)
    }
    mutating func raw(_ bytes: Data) async throws {
      var offset = 0
      while offset < bytes.count {
        let count = min(CloudArrivalBundle.readBufferBytes - buffer.count, bytes.count - offset)
        let start = bytes.index(bytes.startIndex, offsetBy: offset)
        buffer.append(bytes[start..<bytes.index(start, offsetBy: count)])
        offset += count
        if buffer.count == CloudArrivalBundle.readBufferBytes { try await flush() }
      }
    }
    mutating func byte(_ value: UInt8) async throws { try await raw(Data([value])) }
    mutating func uint(_ value: UInt64) async throws {
      var value = value.bigEndian
      try await raw(withUnsafeBytes(of: &value) { Data($0) })
    }
    mutating func int(_ value: Int) async throws {
      guard value >= 0 else { throw CodecFailure.invalidValue }
      try await uint(UInt64(value))
    }
    mutating func bool(_ value: Bool) async throws { try await byte(value ? 1 : 0) }
    mutating func text(_ value: String) async throws { try await units(Array(value.utf16)) }
    mutating func units(_ value: [UInt16]) async throws {
      try await int(value.count)
      var offset = 0
      while offset < value.count {
        let end = offset + min(CloudArrivalBundle.readBufferBytes / 2, value.count - offset)
        var bytes = Data()
        for unit in value[offset..<end] {
          bytes.append(UInt8(unit >> 8)); bytes.append(UInt8(unit & 255))
        }
        try await raw(bytes)
        offset = end
      }
    }
    mutating func handle(_ value: Handle) async throws {
      try value.validate()
      try await text(value.id.uuidString.lowercased())
      try await uint(UInt64(value.bytes))
      try await text(value.sha256)
    }
    mutating func key(_ value: Key) async throws {
      switch value {
      case .number(let number): try await byte(0); try await uint(number.bitPattern)
      case .date(let number): try await byte(1); try await uint(number.bitPattern)
      case .string(let string): try await byte(2); try await text(string)
      case .stringUTF16(let value): try await byte(2); try await units(value)
      case .binary(let value): try await byte(3); try await handle(value)
      case .array(let values):
        try await byte(4); try await int(values.count)
        for value in values { try await key(value) }
      }
    }
    mutating func path(_ value: KeyPath) async throws {
      switch value {
      case .none: try await byte(0)
      case .string(let string): try await byte(1); try await text(string)
      case .stringUTF16(let units): try await byte(1); try await self.units(units)
      case .compound(let paths):
        try await byte(2); try await int(paths.count)
        for path in paths { try await text(path) }
      case .compoundUTF16(let paths):
        try await byte(2); try await int(paths.count)
        for path in paths { try await units(path) }
      }
    }
    mutating func atom(_ value: Atom) async throws {
      switch value {
      case .undefined: try await byte(0)
      case .null: try await byte(1)
      case .bool(let value): try await byte(2); try await bool(value)
      case .string(let value): try await byte(3); try await text(value)
      case .stringUTF16(let value): try await byte(3); try await units(value)
      case .number(let value): try await byte(4); try await text(value)
      case .bigint(let value): try await byte(5); try await text(value)
      case .reference(let value): try await byte(6); try await int(value)
      }
    }
    mutating func properties(_ values: [UTF16Property]) async throws {
      try await int(values.count)
      for value in values { try await units(value.name); try await atom(value.value) }
    }
    mutating func elements(_ values: [Element]) async throws {
      try await int(values.count)
      for value in values { try await int(value.index); try await atom(value.value) }
    }
    mutating func node(_ value: Node) async throws {
      switch value {
      case .object(let values):
        try await byte(0); try await properties(values.map { .init(name: Array($0.name.utf16), value: $0.value) })
      case .objectUTF16(let values): try await byte(0); try await properties(values)
      case .array(let length, let values):
        try await byte(1); try await int(length); try await elements(values); try await properties([])
      case .arrayProperties(let length, let values, let props):
        try await byte(1); try await int(length); try await elements(values); try await properties(props)
      case .map(let pairs):
        try await byte(2); try await int(pairs.count)
        for pair in pairs { try await atom(pair.key); try await atom(pair.value) }
      case .set(let values):
        try await byte(3); try await int(values.count)
        for value in values { try await atom(value) }
      case .date(let value): try await byte(4); try await text(value)
      case .regexp(let source, let flags): try await byte(5); try await text(source); try await text(flags)
      case .regexpUTF16(let source, let flags): try await byte(5); try await units(source); try await text(flags)
      case .buffer(let value): try await byte(6); try await handle(value)
      case .view(let kind, let buffer, let offset, let length):
        try await byte(7); try await text(kind); try await int(buffer); try await int(offset); try await int(length)
      case .blob(let value, let mime): try await byte(8); try await handle(value); try await text(mime)
      case .file(let value, let mime, let name, let modified):
        try await byte(9); try await handle(value); try await text(mime); try await text(name)
        try await uint(UInt64(bitPattern: modified))
      case .fileUTF16(let value, let mime, let name, let modified):
        try await byte(9); try await handle(value); try await text(mime); try await units(name)
        try await uint(UInt64(bitPattern: modified))
      case .imageData(let width, let height, let color, let format, let data):
        try await byte(10); try await int(width); try await int(height); try await text(color)
        try await text(format); try await int(data)
      }
    }
    mutating func row(_ value: Row) async throws {
      try await key(value.key)
      try await atom(value.value.root)
      try await int(value.value.nodes.count)
      for node in value.value.nodes { try await self.node(node) }
    }
    mutating func generator(_ next: Double?) async throws {
      try await bool(next != nil)
      if let next { try await uint(next.bitPattern) }
    }
    mutating func frame(_ frame: Frame) async throws {
      switch frame {
      case .origin(let origin): try await byte(0); try await text(origin)
      case .localStorage(let origin, let key, let value):
        try await self.frame(.utf16(.localStorage(origin: origin, key: Array(key.utf16), value: Array(value.utf16))))
      case .database(let origin, let name, let version):
        try await self.frame(.utf16(.database(origin: origin, name: Array(name.utf16), version: version)))
      case .store(let origin, let database, let name, let path, let auto, let next):
        try await self.frame(.utf16(.store(origin: origin, database: Array(database.utf16), name: Array(name.utf16),
          keyPath: path, autoIncrement: auto, nextGeneratedKey: next)))
      case .index(let origin, let database, let store, let value):
        try await self.frame(.utf16(.index(origin: origin, database: Array(database.utf16), store: Array(store.utf16),
          name: Array(value.name.utf16), keyPath: value.keyPath, unique: value.unique, multiEntry: value.multiEntry)))
      case .row(let origin, let database, let store, let value):
        try await self.frame(.utf16(.row(origin: origin, database: Array(database.utf16), store: Array(store.utf16), value: value)))
      case .utf16(let raw):
        switch raw {
        case .localStorage(let origin, let key, let value):
          try await byte(1); try await text(origin); try await units(key); try await units(value)
        case .database(let origin, let name, let version):
          try await byte(2); try await text(origin); try await units(name); try await uint(version)
        case .store(let origin, let database, let name, let path, let auto, let next):
          try await byte(3); try await text(origin); try await units(database); try await units(name)
          try await self.path(path); try await bool(auto); try await generator(next)
        case .index(let origin, let database, let store, let name, let path, let unique, let multi):
          try await byte(4); try await text(origin); try await units(database); try await units(store)
          try await units(name); try await self.path(path); try await bool(unique); try await bool(multi)
        case .row(let origin, let database, let store, let value):
          try await byte(5); try await text(origin); try await units(database); try await units(store); try await row(value)
        }
      case .endOrigin(let origin): try await byte(6); try await text(origin)
      case .complete: try await byte(7)
      case .notCarried(let origin, let reason): try await byte(8); try await text(origin); try await text(reason.rawValue)
      case .incomplete: try await byte(9)
      case .content(let handle, let offset, let bytes):
        try await byte(10); try await self.handle(handle); try await uint(UInt64(offset))
        try await int(bytes.count); try await raw(bytes)
      case .endContent(let handle): try await byte(11); try await self.handle(handle)
      case .unavailableSite(let name, let reason): try await byte(12); try await text(name); try await text(reason.rawValue)
      }
    }
  }

  private actor WireReader {
    let profileID: String
    let revision: String
    let read: @Sendable (Int64, Int) async throws -> Data
    private var offset: Int64 = 0
    private var buffer = Data()
    private var cursor = 0
    private var started = false
    private var stopped = false
    private var reading = false
    private var validator = FrameValidator()

    init(profileID: String, revision: String, read: @escaping @Sendable (Int64, Int) async throws -> Data) {
      self.profileID = profileID; self.revision = revision; self.read = read
    }
    func next() async throws -> Frame? {
      guard !stopped else { return nil }
      guard !reading else { throw CodecFailure.invalidOrder }
      reading = true
      defer { reading = false }
      do {
        try Task.checkCancellation()
        if !started {
          guard BackendBrowserProfiles.validID(profileID), !revision.isEmpty else { throw CodecFailure.invalidBinding }
          guard try await raw(5) == Data([0x54, 0x44, 0x53, 0x56, 1]) else { throw CodecFailure.unknownFormat }
          let boundProfile = try await text(), boundRevision = try await text()
          guard boundProfile == profileID, Array(boundRevision.utf16) == Array(revision.utf16) else {
            throw CodecFailure.invalidBinding
          }
          started = true
        }
        let frame = try await frame()
        try validator.accept(frame)
        if validator.ended {
          // A terminal marker is withheld until an independent end-of-range observation. A
          // truncated/trailing package can therefore never yield a successful complete frame.
          guard try await optionalByte() == nil else { throw CodecFailure.trailingBytes }
          try validator.finish()
          stopped = true
        }
        return frame
      } catch {
        stopped = true
        buffer = Data()
        throw error
      }
    }
    private func fill() async throws -> Bool {
      try Task.checkCancellation()
      if cursor < buffer.count { return true }
      buffer = Data(); cursor = 0
      let bytes = try await read(offset, CloudArrivalBundle.readBufferBytes)
      try Task.checkCancellation()
      guard bytes.count <= CloudArrivalBundle.readBufferBytes else { throw CodecFailure.invalidRange }
      guard !bytes.isEmpty else { return false }
      let next = offset.addingReportingOverflow(Int64(bytes.count))
      guard !next.overflow else { throw CodecFailure.invalidRange }
      offset = next.partialValue
      buffer = Data(bytes)
      return true
    }
    private func optionalByte() async throws -> UInt8? {
      guard try await fill() else { return nil }
      let value = buffer[cursor]; cursor += 1
      return value
    }
    private func byte() async throws -> UInt8 {
      guard let value = try await optionalByte() else { throw CodecFailure.truncated }
      return value
    }
    private func raw(_ count: Int) async throws -> Data {
      guard count >= 0 else { throw CodecFailure.invalidRange }
      var result = Data()
      while result.count < count {
        guard try await fill() else { throw CodecFailure.truncated }
        let amount = min(count - result.count, buffer.count - cursor)
        result.append(buffer[cursor..<(cursor + amount)])
        cursor += amount
      }
      return result
    }
    private func uint() async throws -> UInt64 {
      let bytes = try await raw(8)
      return bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
    private func int() async throws -> Int {
      guard let value = Int(exactly: try await uint()) else { throw CodecFailure.invalidValue }
      return value
    }
    private func bool() async throws -> Bool {
      switch try await byte() {
      case 0: return false
      case 1: return true
      default: throw CodecFailure.invalidValue
      }
    }
    private func units() async throws -> [UInt16] {
      let count = try await int()
      var result: [UInt16] = []
      while result.count < count {
        let amount = min(count - result.count, CloudArrivalBundle.readBufferBytes / 2)
        let bytes = try await raw(amount * 2)
        for index in stride(from: 0, to: bytes.count, by: 2) {
          result.append(UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]))
        }
      }
      return result
    }
    private func text() async throws -> String {
      let units = try await units()
      guard let value = Self.lossless(units) else { throw CodecFailure.invalidValue }
      return value
    }
    private static func lossless(_ units: [UInt16]) -> String? {
      let value = String(decoding: units, as: UTF16.self)
      return Array(value.utf16) == units ? value : nil
    }
    private func handle() async throws -> Handle {
      let identifier = try await text()
      let bytes = try await uint()
      let hash = try await text()
      guard let id = UUID(uuidString: identifier), let length = Int64(exactly: bytes) else { throw CodecFailure.invalidValue }
      let value = Handle(id: id, bytes: length, sha256: hash)
      try value.validate()
      return value
    }
    private func key() async throws -> Key {
      switch try await byte() {
      case 0: return .number(Double(bitPattern: try await uint()))
      case 1: return .date(Double(bitPattern: try await uint()))
      case 2:
        let units = try await units()
        if let value = Self.lossless(units) { return .string(value) }
        return .stringUTF16(units)
      case 3: return .binary(try await handle())
      case 4:
        let count = try await int()
        var result: [Key] = []
        for _ in 0..<count { result.append(try await key()) }
        return .array(result)
      default: throw CodecFailure.unknownFormat
      }
    }
    private func path() async throws -> KeyPath {
      switch try await byte() {
      case 0: return .none
      case 1:
        let units = try await units()
        if let value = Self.lossless(units) { return .string(value) }
        return .stringUTF16(units)
      case 2:
        let count = try await int()
        var result: [[UInt16]] = []
        for _ in 0..<count { result.append(try await units()) }
        let strings = result.compactMap(Self.lossless)
        return strings.count == result.count ? .compound(strings) : .compoundUTF16(result)
      default: throw CodecFailure.unknownFormat
      }
    }
    private func atom() async throws -> Atom {
      switch try await byte() {
      case 0: return .undefined
      case 1: return .null
      case 2: return .bool(try await bool())
      case 3:
        let units = try await units()
        if let value = Self.lossless(units) { return .string(value) }
        return .stringUTF16(units)
      case 4: return .number(try await text())
      case 5: return .bigint(try await text())
      case 6: return .reference(try await int())
      default: throw CodecFailure.unknownFormat
      }
    }
    private func properties() async throws -> [UTF16Property] {
      let count = try await int()
      var result: [UTF16Property] = []
      for _ in 0..<count {
        let name = try await units(), value = try await atom()
        result.append(.init(name: name, value: value))
      }
      return result
    }
    private func elements() async throws -> [Element] {
      let count = try await int()
      var result: [Element] = []
      for _ in 0..<count {
        let index = try await int(), value = try await atom()
        result.append(.init(index: index, value: value))
      }
      return result
    }
    private func node() async throws -> Node {
      switch try await byte() {
      case 0:
        let properties = try await properties()
        let regular = properties.compactMap { property -> Property? in
          guard let name = Self.lossless(property.name) else { return nil }
          return .init(name: name, value: property.value)
        }
        return regular.count == properties.count ? .object(regular) : .objectUTF16(properties)
      case 1:
        let length = try await int(), elements = try await elements(), properties = try await properties()
        return properties.isEmpty ? .array(length: length, elements: elements) : .arrayProperties(length: length, elements: elements, properties: properties)
      case 2:
        let count = try await int()
        var pairs: [Pair] = []
        for _ in 0..<count {
          let key = try await atom(), value = try await atom()
          pairs.append(.init(key: key, value: value))
        }
        return .map(pairs)
      case 3:
        let count = try await int()
        var values: [Atom] = []
        for _ in 0..<count { values.append(try await atom()) }
        return .set(values)
      case 4: return .date(try await text())
      case 5:
        let source = try await units(), flags = try await text()
        if let value = Self.lossless(source) { return .regexp(source: value, flags: flags) }
        return .regexpUTF16(source: source, flags: flags)
      case 6: return .buffer(try await handle())
      case 7:
        let kind = try await text(), buffer = try await int(), offset = try await int(), length = try await int()
        return .view(kind: kind, buffer: buffer, offset: offset, length: length)
      case 8:
        let handle = try await handle(), mime = try await text()
        return .blob(handle, mime: mime)
      case 9:
        let handle = try await handle(), mime = try await text(), name = try await units()
        let modified = Int64(bitPattern: try await uint())
        if let text = Self.lossless(name) { return .file(handle, mime: mime, name: text, modifiedAt: modified) }
        return .fileUTF16(handle, mime: mime, name: name, modifiedAt: modified)
      case 10:
        let width = try await int(), height = try await int(), color = try await text()
        let format = try await text(), data = try await int()
        return .imageData(width: width, height: height, colorSpace: color, pixelFormat: format, data: data)
      default: throw CodecFailure.unknownFormat
      }
    }
    private func row() async throws -> Row {
      let key = try await key(), root = try await atom(), count = try await int()
      var nodes: [Node] = []
      for _ in 0..<count { nodes.append(try await node()) }
      return .init(key: key, value: .init(root: root, nodes: nodes))
    }
    private func frame() async throws -> Frame {
      switch try await byte() {
      case 0: return .origin(try await text())
      case 1:
        let origin = try await text(), key = try await units(), value = try await units()
        if let key = Self.lossless(key), let value = Self.lossless(value) {
          return .localStorage(origin: origin, key: key, value: value)
        }
        return .utf16(.localStorage(origin: origin, key: key, value: value))
      case 2:
        let origin = try await text(), name = try await units(), version = try await uint()
        if let name = Self.lossless(name) { return .database(origin: origin, name: name, version: version) }
        return .utf16(.database(origin: origin, name: name, version: version))
      case 3:
        let origin = try await text(), database = try await units(), name = try await units(), path = try await path()
        let auto = try await bool(), present = try await bool()
        let next: Double? = present ? Double(bitPattern: try await uint()) : nil
        if let database = Self.lossless(database), let name = Self.lossless(name) {
          return .store(origin: origin, database: database, name: name, keyPath: path, autoIncrement: auto, nextGeneratedKey: next)
        }
        return .utf16(.store(origin: origin, database: database, name: name, keyPath: path, autoIncrement: auto, nextGeneratedKey: next))
      case 4:
        let origin = try await text(), database = try await units(), store = try await units(), name = try await units()
        let path = try await path(), unique = try await bool(), multi = try await bool()
        if let database = Self.lossless(database), let store = Self.lossless(store), let name = Self.lossless(name) {
          return .index(origin: origin, database: database, store: store,
            value: .init(name: name, keyPath: path, unique: unique, multiEntry: multi))
        }
        return .utf16(.index(origin: origin, database: database, store: store, name: name, keyPath: path, unique: unique, multiEntry: multi))
      case 5:
        let origin = try await text(), database = try await units(), store = try await units(), row = try await row()
        if let database = Self.lossless(database), let store = Self.lossless(store) {
          return .row(origin: origin, database: database, store: store, value: row)
        }
        return .utf16(.row(origin: origin, database: database, store: store, value: row))
      case 6: return .endOrigin(try await text())
      case 7: return .complete
      case 8:
        let origin = try await text(), code = try await text()
        guard let reason = NotCarriedReason(rawValue: code) else { throw CodecFailure.unknownFormat }
        return .notCarried(origin: origin, reason: reason)
      case 9: return .incomplete
      case 10:
        let handle = try await handle(), offset = try await uint(), count = try await int()
        guard let offset = Int64(exactly: offset), count > 0, count <= CloudArrivalBundle.readBufferBytes else {
          throw CodecFailure.invalidRange
        }
        return .content(handle: handle, offset: offset, bytes: try await raw(count))
      case 11: return .endContent(try await handle())
      case 12:
        let name = try await text(), code = try await text()
        guard let reason = NotCarriedReason(rawValue: code) else { throw CodecFailure.unknownFormat }
        return .unavailableSite(name: name, reason: reason)
      default: throw CodecFailure.unknownFormat
      }
    }
  }
}

extension NativeArrivalB7SiteValues.Value {
  static func viewWidth(_ kind: String) -> Int {
    switch kind {
    case "Int16Array", "Uint16Array", "Float16Array": return 2
    case "Int32Array", "Uint32Array", "Float32Array": return 4
    case "Float64Array", "BigInt64Array", "BigUint64Array": return 8
    default: return 1
    }
  }

  /// Canonical graph traversal ignores allocation indices but retains aliasing, cycles,
  /// property/Map/Set order, holes, typed views and raw code units. A recreated object which
  /// merely looks equal cannot substitute for a shared reference.
  func canonicalContents() throws -> Data {
    try validate()
    typealias Site = NativeArrivalB7SiteValues
    var order: [Int] = []
    var references: [Int: Int] = [:]
    func atom(_ atom: Site.Atom) -> Site.Atom {
      switch atom {
      case .reference(let old):
        if let index = references[old] { return .reference(index) }
        let index = order.count
        references[old] = index
        order.append(old)
        return .reference(index)
      case .string(let value): return .stringUTF16(Array(value.utf16))
      case .number(let value):
        if let number = Double(value), number.isFinite { return .number(String(number)) }
        return .number(value)
      case .bigint(let value): return .bigint(value == "-0" ? "0" : value)
      case .undefined, .null, .bool, .stringUTF16: return atom
      }
    }
    func handle(_ handle: Site.Handle) -> Site.Handle {
      .init(id: UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)),
        bytes: handle.bytes, sha256: handle.sha256)
    }
    func properties(_ properties: [Site.UTF16Property]) -> [Site.UTF16Property] {
      properties.map { .init(name: $0.name, value: atom($0.value)) }
    }
    func elements(_ elements: [Site.Element]) -> [Site.Element] {
      elements.sorted { $0.index < $1.index }.map { .init(index: $0.index, value: atom($0.value)) }
    }
    func reference(_ old: Int) -> Int {
      if case .reference(let new) = atom(.reference(old)) { return new }
      return old
    }
    let canonicalRoot = atom(self.root)
    var result: [Site.Node] = []
    var cursor = 0
    while cursor < order.count {
      let node = nodes[order[cursor]]
      switch node {
      case .object(let values):
        result.append(.objectUTF16(properties(values.map { .init(name: Array($0.name.utf16), value: $0.value) })))
      case .objectUTF16(let values): result.append(.objectUTF16(properties(values)))
      case .array(let length, let values): result.append(.arrayProperties(length: length, elements: elements(values), properties: []))
      case .arrayProperties(let length, let values, let props):
        result.append(.arrayProperties(length: length, elements: elements(values), properties: properties(props)))
      case .map(let values): result.append(.map(values.map { .init(key: atom($0.key), value: atom($0.value)) }))
      case .set(let values): result.append(.set(values.map(atom)))
      case .date(let value): result.append(.date(Double(value).map { String($0) } ?? value))
      case .regexp(let source, let flags): result.append(.regexpUTF16(source: Array(source.utf16), flags: String(flags.sorted())))
      case .regexpUTF16(let source, let flags): result.append(.regexpUTF16(source: source, flags: String(flags.sorted())))
      case .buffer(let value): result.append(.buffer(handle(value)))
      case .view(let kind, let buffer, let offset, let length):
        result.append(.view(kind: kind, buffer: reference(buffer), offset: offset, length: length))
      case .blob(let value, let mime): result.append(.blob(handle(value), mime: mime))
      case .file(let value, let mime, let name, let modified):
        result.append(.fileUTF16(handle(value), mime: mime, name: Array(name.utf16), modifiedAt: modified))
      case .fileUTF16(let value, let mime, let name, let modified):
        result.append(.fileUTF16(handle(value), mime: mime, name: name, modifiedAt: modified))
      case .imageData(let width, let height, let color, let format, let data):
        result.append(.imageData(width: width, height: height, colorSpace: color, pixelFormat: format, data: reference(data)))
      }
      cursor += 1
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(Site.Value(root: canonicalRoot, nodes: result))
  }
}

extension NativeArrivalB7SiteValues {
  private static func textIdentity(_ units: [UInt16]) -> NativeRPCValue {
    .array(units.map { .number(Double($0)) })
  }
  private static func textIdentity(_ value: String) -> NativeRPCValue { textIdentity(Array(value.utf16)) }
  private static func pathIdentity(_ path: KeyPath) -> NativeRPCValue {
    switch path {
    case .none: return .null
    case .string(let value): return .object([.init("string", textIdentity(value))])
    case .stringUTF16(let units): return .object([.init("string", textIdentity(units))])
    case .compound(let values): return .object([.init("compound", .array(values.map(textIdentity)))])
    case .compoundUTF16(let values): return .object([.init("compound", .array(values.map(textIdentity)))])
    }
  }
  private static func unordered(_ values: [NativeRPCValue]) throws -> NativeRPCValue {
    let encoded = try values.map { (try $0.encodedJSON(), $0) }
    return .array(encoded.sorted { $0.0.lexicographicallyPrecedes($1.0) }.map(\.1))
  }
  static func logicalIdentity(_ snapshot: Snapshot) throws -> Data {
    try snapshot.validate()
    let origins = try snapshot.origins.map { origin -> NativeRPCValue in
      let locals = origin.localStorage.map { NativeRPCValue.array([textIdentity($0.key), textIdentity($0.value)]) }
      let databases = try origin.databases.map { database -> NativeRPCValue in
        let stores = try database.stores.map { store -> NativeRPCValue in
          let indexes = store.indexes.map { index in
            NativeRPCValue.array([textIdentity(index.name), pathIdentity(index.keyPath), .bool(index.unique), .bool(index.multiEntry)])
          }
          let rows = try store.rows.map { row in
            NativeRPCValue.array([.string(try keyIdentity(row.key).base64EncodedString()), .string(try row.value.canonicalContents().base64EncodedString())])
          }
          return .array([textIdentity(store.name), pathIdentity(store.keyPath), .bool(store.autoIncrement),
            store.nextGeneratedKey.map { .string(String(format: "%016llx", $0.bitPattern)) } ?? .null,
            try unordered(indexes), try unordered(rows)])
        }
        return .array([textIdentity(database.name), .string(String(database.version)), try unordered(stores)])
      }
      return .array([.string(origin.origin), try unordered(locals), try unordered(databases)])
    }
    return try NativeRPCValue.array([.string(snapshot.profileID), try unordered(origins)]).encodedJSON()
  }

  static func contentHandles(_ snapshot: Snapshot) throws -> [Handle] {
    var found: [UUID: Handle] = [:]
    func remember(_ handle: Handle) throws {
      try handle.validate()
      if let prior = found[handle.id], prior != handle { throw CodecFailure.invalidValue }
      found[handle.id] = handle
    }
    for origin in snapshot.origins {
      for database in origin.databases {
        for store in database.stores {
          for row in store.rows { for handle in handles(in: row) { try remember(handle) } }
        }
      }
    }
    return found.values.sorted { $0.id.uuidString < $1.id.uuidString }
  }

  private static func handles(in row: Row) -> [Handle] {
    var handles: [Handle] = [], keys = [row.key]
    while let key = keys.popLast() {
      switch key {
      case .binary(let handle): handles.append(handle)
      case .array(let values): keys.append(contentsOf: values)
      case .number, .date, .string, .stringUTF16: break
      }
    }
    for node in row.value.nodes {
      switch node {
      case .buffer(let handle), .blob(let handle, _), .file(let handle, _, _, _), .fileUTF16(let handle, _, _, _): handles.append(handle)
      case .object, .objectUTF16, .array, .arrayProperties, .map, .set, .date, .regexp, .regexpUTF16, .view, .imageData: break
      }
    }
    return handles
  }

  typealias ContentReader = @Sendable (Handle, Int64, Int) async throws -> Data

  /// Descriptors alone are not readback. Both readers must reopen their OWN material, and an
  /// actual handle may differ from its source handle. Compare bytes and independently recompute
  /// BOTH digests, including the empty blob; a forged equal size/hash never produces a receipt.
  static func verifyReadback(_ expected: Snapshot, _ actual: Snapshot,
    expectedContent: @escaping ContentReader, actualContent: @escaping ContentReader) async throws -> Bool {
    try Task.checkCancellation()
    guard try expected.sameLogicalContents(as: actual) else { return false }
    let source = try contentHandles(expected), observed = try contentHandles(actual)
    for target in observed {
      guard let original = source.first(where: { $0.bytes == target.bytes && $0.sha256 == target.sha256 }) else { return false }
      var expectedHash = SHA256(), actualHash = SHA256()
      var offset: Int64 = 0
      while offset < target.bytes {
        try Task.checkCancellation()
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), target.bytes - offset))
        let left = try await exactContent(original, offset, maximum, expectedContent)
        let right = try await exactContent(target, offset, maximum, actualContent)
        guard left == right else { return false }
        expectedHash.update(data: left); actualHash.update(data: right)
        offset += Int64(maximum)
      }
      let sourceEnd = try await expectedContent(original, offset, 1)
      let targetEnd = try await actualContent(target, offset, 1)
      try Task.checkCancellation()
      guard sourceEnd.isEmpty, targetEnd.isEmpty,
        expectedHash.finalize().map({ String(format: "%02x", $0) }).joined() == original.sha256,
        actualHash.finalize().map({ String(format: "%02x", $0) }).joined() == target.sha256 else { return false }
    }
    return true
  }
  private static func exactContent(_ handle: Handle, _ offset: Int64, _ maximum: Int,
    _ read: ContentReader) async throws -> Data {
    var bytes = Data()
    while bytes.count < maximum {
      try Task.checkCancellation()
      let chunk = try await read(handle, offset + Int64(bytes.count), maximum - bytes.count)
      guard !chunk.isEmpty, chunk.count <= maximum - bytes.count else { throw CodecFailure.invalidRange }
      bytes.append(chunk)
    }
    return bytes
  }

  @MainActor
  protocol ContentOwner: Owner, Sendable {
    func readOriginalContent(_ handle: Handle, offset: Int64, maximum: Int) async throws -> Data
    func readRestoredContent(_ stage: UUID, handle: Handle, committed: Bool,
      offset: Int64, maximum: Int) async throws -> Data
  }
  @MainActor
  private static func verify(_ expected: Snapshot, _ actual: Snapshot, owner: any Owner,
    stage: UUID, committed: Bool) async throws -> Bool {
    guard try expected.sameLogicalContents(as: actual) else { return false }
    guard try !contentHandles(expected).isEmpty else { return true }
    guard let reader = owner as? any ContentOwner else { throw BackendArrivalB7Failure.unavailable("siteValues.contentReadback") }
    return try await verifyReadback(expected, actual,
      expectedContent: { try await reader.readOriginalContent($0, offset: $1, maximum: $2) },
      actualContent: { try await reader.readRestoredContent(stage, handle: $0, committed: committed, offset: $1, maximum: $2) })
  }

  /// The actual browser owns exclusion. This overload consumes G28 rather than creating a
  /// parallel lock or trusting a TaskLocal to stop page/script/navigation writes across awaits.
  @MainActor
  static func place(_ snapshot: Snapshot, owner: any Owner, profiles: BackendBrowserProfiles,
    authority: BackendArrivalW5Browser.Authority, browser: NativeCompositionBrowser) async throws {
    let confined = IsolatedOwner(owner)
    try await browser.arrivalWithProfileTransaction(profileID: snapshot.profileID, lifetime: authority.lifetime) {
      try await place(snapshot, owner: confined.value, profiles: profiles, authority: authority)
    }
  }

  // Retaining a legacy Owner existential does not itself promise Sendable. This capture keeps
  // it confined to its declared main actor inside G28's Sendable operation; it owns no state.
  @MainActor
  private final class IsolatedOwner {
    let value: any Owner
    init(_ value: any Owner) { self.value = value }
  }
}

extension NativeArrivalB7SiteValues {
  /// IndexedDB string identity is code-unit identity, not Swift's canonically equivalent
  /// String equality. Binary handles have content identity; their UUID is transfer custody.
  /// Iterative encoding avoids the legacy NativeRPCValue JSON nesting limit for compound keys.
  static func keyIdentity(_ key: Key) throws -> Data {
    try key.validate()
    var result = Data(), pending = [key]
    func uint(_ number: UInt64) {
      var value = number.bigEndian
      withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
    }
    func text(_ units: [UInt16]) {
      uint(UInt64(units.count))
      for unit in units { result.append(UInt8(unit >> 8)); result.append(UInt8(unit & 255)) }
    }
    while let value = pending.popLast() {
      switch value {
      case .number(let value): result.append(0); uint(value == 0 ? 0 : value.bitPattern)
      case .date(let value): result.append(1); uint(value == 0 ? 0 : value.bitPattern)
      case .string(let value): result.append(2); text(Array(value.utf16))
      case .stringUTF16(let value): result.append(2); text(value)
      case .binary(let handle): result.append(3); uint(UInt64(handle.bytes)); text(Array(handle.sha256.utf16))
      case .array(let values): result.append(4); uint(UInt64(values.count)); pending.append(contentsOf: values.reversed())
      }
    }
    return result
  }
}
