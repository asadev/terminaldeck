import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Descriptor-relative private files owned by the native signing feature. The handle map is
/// transient cleanup ownership, not a file authority, revision store or durable writer lease.
final class BackendArrivalB4SigningDisk: @unchecked Sendable {
  typealias Failure = BackendNativeSigningOwner.Failure
  private struct Held {
    let parent: Int32
    let name: String
    let path: String
    let portable: PortablePath
    let device: dev_t
    let inode: ino_t
  }
  private let paths: BackendArrivalPaths
  private let staging: String
  private let signing: String
  private let lock = NSLock()
  private var held: [String: Held] = [:]
  private let beforeStageAdoption: @Sendable () throws -> Void

  init(paths: BackendArrivalPaths, beforeStageAdoption: @escaping @Sendable () throws -> Void = {}) throws {
    self.paths = paths
    self.beforeStageAdoption = beforeStageAdoption
    guard let anchor = paths.anchors.first(where: { $0.identity.anchor == .deck }) else { throw Failure.unsafePath }
    guard anchor.localPath.hasPrefix("/") else { throw Failure.unsafePath }
    signing = "/" + (anchor.localPath.split(separator: "/").map(String.init) + ["Signing"]).joined(separator: "/")
    staging = signing + "/Staging"
  }

  final class Reservation: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?
    init(_ descriptor: Int32) { self.descriptor = descriptor }
    func release() {
      lock.withLock {
        if let descriptor { _ = flock(descriptor, LOCK_UN); close(descriptor); self.descriptor = nil }
      }
    }
    deinit { release() }
  }

  func reserve() throws -> Reservation {
    let parent = try directory(signing, create: true, privateRoot: signing)
    defer { close(parent) }
    let fd = openat(parent, ".writer-lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.unsafePath }
    var adopted = false
    defer { if !adopted { close(fd) } }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
      info.st_uid == geteuid(), fchmod(fd, 0o600) == 0 else { throw Failure.unsafePath }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ArrivalReceiveFailure.ownerBusy }
    var named = stat()
    guard fstatat(parent, ".writer-lock", &named, AT_SYMLINK_NOFOLLOW) == 0,
      named.st_dev == info.st_dev, named.st_ino == info.st_ino else { throw Failure.changed }
    adopted = true
    return Reservation(fd)
  }

  private func components(_ path: String) throws -> [String] {
    guard path.hasPrefix("/"), !path.contains("\0"), path != "/" else { throw Failure.unsafePath }
    let parts = path.split(separator: "/").map(String.init)
    guard parts.allSatisfy(PortablePath.validSegment) else { throw Failure.unsafePath }
    return parts
  }

  private func directory(_ path: String, create: Bool = false, privateRoot: String? = nil) throws -> Int32 {
    let parts = try components(ArrivalNativeSystemPath.path(path))
    let boundary = privateRoot.map(ArrivalNativeSystemPath.path)
    var descriptor = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw Failure.io }
    var traversed = ""
    do {
      for part in parts {
        traversed += "/" + part
        var made = false
        if create, mkdirat(descriptor, part, 0o700) == 0 { made = true }
        else if create, errno != EEXIST { throw Failure.io }
        if made, fsync(descriptor) != 0 { throw Failure.io }
        let next = openat(descriptor, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard next >= 0 else { throw Failure.unsafePath }
        close(descriptor)
        descriptor = next
        // Never chmod home, Library, a project root or another owner's ancestors.
        if made || boundary.map({ traversed == $0 || traversed.hasPrefix($0 + "/") }) == true {
          var info = stat()
          guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), fchmod(descriptor, 0o700) == 0,
            fsync(descriptor) == 0 else { throw Failure.unsafePath }
        }
      }
      return descriptor
    } catch { close(descriptor); throw error }
  }

  private func parent(_ path: String, create: Bool = false, privateRoot: String? = nil) throws -> (Int32, String) {
    let parts = try components(path)
    guard let name = parts.last else { throw Failure.unsafePath }
    let prefix = "/" + parts.dropLast().joined(separator: "/")
    if prefix == "/" {
      let fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.io }
      return (fd, name)
    }
    return (try directory(prefix, create: create, privateRoot: privateRoot), name)
  }

  final class PinnedRead: @unchecked Sendable {
    let parent: Int32
    let descriptor: Int32
    let name: String
    let original: stat
    var byteCount: Int64 { Int64(original.st_size) }
    init(parent: Int32, descriptor: Int32, name: String, original: stat) {
      self.parent = parent; self.descriptor = descriptor; self.name = name; self.original = original
    }
    deinit { close(descriptor); close(parent) }
    func verify() throws {
      var current = stat()
      var named = stat()
      guard fstat(descriptor, &current) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
        named.st_dev == original.st_dev, named.st_ino == original.st_ino,
        current.st_nlink == 1, current.st_size == original.st_size,
        current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec, current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
        current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec, current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw Failure.changed }
    }
    func read(offset: Int64, maximum: Int) throws -> Data {
      try verify()
      guard offset >= 0, offset <= byteCount, maximum >= 0, maximum <= CloudWire.maximumPlainChunkBytes else { throw Failure.verification }
      let count = Int(min(Int64(maximum), byteCount - offset))
      var data = Data(count: count)
      var readBytes = 0
      while readBytes < count {
        let result = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress?.advanced(by: readBytes), count - readBytes, off_t(offset + Int64(readBytes))) }
        if result < 0, errno == EINTR { continue }
        guard result > 0 else { throw Failure.io }
        readBytes += result
      }
      try verify()
      return data
    }
  }
  func pin(_ path: String) throws -> PinnedRead {
    let (parent, name) = try self.parent(path)
    let descriptor = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { close(parent); throw Failure.unsafePath }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid(), info.st_size >= 0 else {
      close(descriptor); close(parent); throw Failure.unsafePath
    }
    let pinned = PinnedRead(parent: parent, descriptor: descriptor, name: name, original: info)
    try pinned.verify()
    return pinned
  }

  func validateParent(of path: String) throws {
    let (fd, _) = try parent(path)
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else { throw Failure.unsafePath }
  }

  func exists(_ path: String) throws -> Bool {
    let (fd, name) = try parent(path)
    defer { close(fd) }
    var info = stat()
    if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
      if errno == ENOENT { return false }
      throw Failure.io
    }
    guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else { throw Failure.unsafePath }
    return true
  }

  func secure(_ path: String, permissions: UInt16) throws {
    if permissions == 0o700 {
      guard path == signing || path == staging else { throw Failure.unsafePath }
      let fd = try directory(path, create: true, privateRoot: signing)
      defer { close(fd) }
      return
    }
    guard permissions == 0o600 else { throw Failure.unsafePath }
    let (fd, name) = try parent(path)
    defer { close(fd) }
    let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard file >= 0 else { throw Failure.unsafePath }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      info.st_nlink == 1, info.st_uid == geteuid(), fchmod(file, 0o600) == 0, fsync(file) == 0 else { throw Failure.unsafePath }
    var named = stat()
    guard fstatat(fd, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      named.st_ino == info.st_ino, named.st_dev == info.st_dev else { throw Failure.changed }
  }

  private func write(_ bytes: Data, descriptor: Int32) throws {
    var offset = 0
    while offset < bytes.count {
      let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw Failure.io }
      offset += count
    }
    guard fsync(descriptor) == 0 else { throw Failure.io }
  }

  private func read(parent: Int32, name: String, expected: Held? = nil) throws -> Data {
    let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.unsafePath }
    defer { close(fd) }
    var before = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
      before.st_nlink == 1, before.st_uid == geteuid(), before.st_size >= 0,
      before.st_size <= Int.max else { throw Failure.unsafePath }
    if let expected {
      guard before.st_dev == expected.device, before.st_ino == expected.inode,
        before.st_mode & 0o777 == 0o600 else { throw Failure.changed }
    }
    var data = Data(count: Int(before.st_size))
    var offset = 0
    while offset < data.count {
      let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw Failure.io }
      offset += count
    }
    var after = stat()
    var named = stat()
    guard fstat(fd, &after) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
      before.st_dev == named.st_dev, before.st_ino == named.st_ino,
      after.st_nlink == 1, before.st_size == after.st_size,
      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
      before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
      before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
      before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw Failure.changed }
    return data
  }

  func stage(_ bytes: Data) throws -> BackendArrivalSigning.StagedFile {
    let parent = try directory(staging, create: true, privateRoot: signing)
    let name = UUID().uuidString.lowercased() + ".material"
    let file = openat(parent, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { close(parent); throw Failure.io }
    var adopted = false
    defer { close(file); if !adopted { close(parent) } }
    do {
      guard fchmod(file, 0o600) == 0 else { throw Failure.io }
      try write(bytes, descriptor: file)
      var info = stat()
      guard fstat(file, &info) == 0, info.st_nlink == 1 else { throw Failure.unsafePath }
      let path = staging + "/" + name
      let portable = try paths.export(path)
      let handle = UUID().uuidString.lowercased()
      let value = Held(parent: parent, name: name, path: path, portable: portable, device: info.st_dev, inode: info.st_ino)
      guard try read(parent: parent, name: name, expected: value) == bytes, fsync(parent) == 0 else { throw Failure.verification }
      try beforeStageAdoption()
      lock.withLock { held[handle] = value }
      adopted = true
      return .init(file: portable, handle: handle)
    } catch {
      // The open descriptor, rather than an arriving path or a reused temporary name, owns
      // partial cleanup. A replaced name is left alone and cleanup failure stays observable.
      var original = stat()
      var named = stat()
      guard fstat(file, &original) == 0 else { throw Failure.cleanupIncomplete }
      if fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 {
        guard original.st_dev == named.st_dev, original.st_ino == named.st_ino,
          named.st_mode & S_IFMT == S_IFREG else { throw Failure.cleanupIncomplete }
        guard unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else { throw Failure.cleanupIncomplete }
      } else {
        guard errno == ENOENT, original.st_nlink == 0 else { throw Failure.cleanupIncomplete }
      }
      throw error
    }
  }

  func stagedBytes(at path: String) throws -> Data {
    try lock.withLock {
      let matches = held.values.filter { $0.path == path }
      guard matches.count == 1, let item = matches.first else { throw Failure.unsafePath }
      return try read(parent: item.parent, name: item.name, expected: item)
    }
  }

  func discard(_ staged: BackendArrivalSigning.StagedFile) throws {
    try lock.withLock {
      guard let item = held[staged.handle], staged.file == item.portable else { throw Failure.unsafePath }
      var info = stat()
      if fstatat(item.parent, item.name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
        guard errno == ENOENT else { throw Failure.io }
      } else {
        guard info.st_dev == item.device, info.st_ino == item.inode,
          info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Failure.changed }
        guard unlinkat(item.parent, item.name, 0) == 0 else { throw Failure.io }
      }
      guard fsync(item.parent) == 0 else { throw Failure.io }
      held.removeValue(forKey: staged.handle)
      close(item.parent)
    }
  }

  /// Exact bytes and additive no-clobber commit. The actual keeper has already retained both
  /// originals and selected the winning revision inside its writer callback before this runs.
  func commit(_ bytes: Data, to destination: String, expected: BackendArrivalKeys.Sealed) throws -> BackendArrivalKeys.Outcome {
    guard Int64(bytes.count) == expected.rawBytes, BackendArrivalSigning.hash(bytes) == expected.rawSha256 else { throw Failure.verification }
    let root = URL(fileURLWithPath: destination).deletingLastPathComponent().path
    let (parent, name) = try self.parent(destination, create: true, privateRoot: root)
    defer { close(parent) }
    var info = stat()
    if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
      let current = try read(parent: parent, name: name)
      guard current == bytes else { return .keptVersion }
      try secure(destination, permissions: 0o600)
      return .alreadyPresent
    }
    guard errno == ENOENT else { throw Failure.io }
    let temporary = ".arrival-profile-" + UUID().uuidString.lowercased()
    let fd = openat(parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.io }
    defer { close(fd); _ = unlinkat(parent, temporary, 0) }
    guard fchmod(fd, 0o600) == 0 else { throw Failure.io }
    try write(bytes, descriptor: fd)
    if linkat(parent, temporary, parent, name, 0) != 0 {
      guard errno == EEXIST else { throw Failure.io }
      return try read(parent: parent, name: name) == bytes ? .alreadyPresent : .keptVersion
    }
    guard unlinkat(parent, temporary, 0) == 0, fsync(parent) == 0,
      try read(parent: parent, name: name) == bytes else { throw Failure.verification }
    return .applied
  }

  func removeExact(_ bytes: Data, at path: String) throws {
    let (parent, name) = try self.parent(path)
    defer { close(parent) }
    var info = stat()
    if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
      guard errno == ENOENT else { throw Failure.io }
      return
    }
    guard try read(parent: parent, name: name) == bytes else { throw Failure.changed }
    var after = stat()
    guard fstatat(parent, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
      info.st_dev == after.st_dev, info.st_ino == after.st_ino, info.st_size == after.st_size,
      info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
      info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
      info.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
      info.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
      after.st_nlink == 1, after.st_mode & S_IFMT == S_IFREG else { throw Failure.changed }
    guard unlinkat(parent, name, 0) == 0, fsync(parent) == 0 else { throw Failure.io }
  }

  func replaceExact(_ bytes: Data, at path: String, expecting existing: Data) throws -> BackendArrivalKeys.Outcome {
    let (parent, name) = try self.parent(path)
    defer { close(parent) }
    guard try read(parent: parent, name: name) == existing else { throw Failure.changed }
    let temporary = ".arrival-profile-" + UUID().uuidString.lowercased()
    let fd = openat(parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.io }
    defer { close(fd); _ = unlinkat(parent, temporary, 0) }
    guard fchmod(fd, 0o600) == 0 else { throw Failure.io }
    try write(bytes, descriptor: fd)
    guard try read(parent: parent, name: name) == existing,
      renameat(parent, temporary, parent, name) == 0, fsync(parent) == 0,
      try read(parent: parent, name: name) == bytes else { throw Failure.changed }
    return .applied
  }

  deinit {
    // Normal completion uses throwing discard. Last-resort cleanup never follows another name
    // or unlinks an object whose inode changed, even during a failed account attachment.
    for item in held.values {
      var info = stat()
      if fstatat(item.parent, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
        info.st_dev == item.device, info.st_ino == item.inode, info.st_nlink == 1 {
        _ = unlinkat(item.parent, item.name, 0)
      }
      close(item.parent)
    }
  }
}

extension BackendNativeSigningOwner {
  public func signingPorts() -> BackendArrivalW3Keys.SigningOwner {
    .init(capture: .init(discover: { try await self.discover() },
      disposition: { try await self.requireCustody(.localDisposition).admission($0) },
      export: { try await self.export($0) }, seal: { try await self.sealCaptured($0) },
      identity: { try await self.requireCustody(.originalRevisionCustody).original(candidate: $0, material: $1) },
      captured: { try await self.requireCustody(.encryptedKeeper).retain(.signing($0)) }),
      place: .init(paths: paths,
        disposition: { try await self.requireCustody(.localDisposition).disposition(.signing($0)) },
        retain: { try await self.requireCustody(.encryptedKeeper).retain(.signing($0)) },
        withWriter: { try await self.withReservation($0) }, exists: { try await self.exists($0) },
        managedPassword: { create in try await self.managedPassword(create) },
        createIsolated: { try await self.createIsolated($0, reference: $1) },
        open: access.open,
        materializePassword: { try await self.requireCustody(.managedPasswordCustody).materializePassword($0) },
        secure: { try await self.secure($0, permissions: $1) },
        stage: { try await self.stage($0) }, discard: { try await self.discard($0) },
        security: { try await self.security($0) }))
  }

  func exists(_ path: String) throws -> Bool {
    // A fresh destination may not have its feature directory yet. No parent is created by a read.
    guard path == (try paths.project(Signing.managedKeychain())) else { throw Failure.unsafePath }
    if try Keys.Disk.node(path) == .missing { return false }
    return try disk.exists(path)
  }
  func managedPassword(_ create: Bool) async throws -> String {
    let custody = try requireCustody(.managedPasswordCustody)
    return try await custody.managedPassword(createIfMissing: create, generate: operations.randomPassword)
  }
  func secure(_ path: String, permissions: UInt16) throws {
    let custody = try requireCustody(.encryptedKeeper)
    if permissions == 0o600 {
      guard path == (try paths.project(Signing.managedKeychain())) else { throw Failure.unsafePath }
    }
    try custody.withMutation(value: nil) {
      try disk.secure(path, permissions: permissions)
    }
  }
  func stage(_ bytes: Data) throws -> Signing.StagedFile {
    let custody = try requireCustody(.encryptedKeeper)
    var result: Signing.StagedFile?
    try custody.withMutation(value: nil) {
      result = try disk.stage(bytes)
    }
    guard let result else { throw Failure.verification }
    return result
  }
  func discard(_ staged: Signing.StagedFile) throws { try disk.discard(staged) }

  public func provisioningPorts() -> BackendArrivalW3Keys.ProvisioningOwner {
    .init(capture: .init(discover: { try await self.discoverProvisioning() }, keys: .init(
      disposition: { try await self.requireCustody(.localDisposition).admission($0) },
      seal: { try await self.sealProfile($0) },
      identity: { try await self.requireCustody(.originalRevisionCustody).original(file: $0.file, material: $1) }),
      captured: { try await self.requireCustody(.encryptedKeeper).retain(.provisioning($0)) }),
      place: .init(paths: paths,
        disposition: { try await self.requireCustody(.localDisposition).disposition(.provisioning($0)) },
        withWriter: { try await self.withReservation($0) },
        retain: { try await self.requireCustody(.encryptedKeeper).retain(.provisioning($0)) },
        open: access.open, commit: { try await self.commitProfile($0, bytes: $1, destination: $2) }))
  }

  public func discoverProvisioning() async throws -> Profiles.Discovery {
    let roots = try await arrivalConfiguredRoots()
    guard roots.complete else { throw Failure.unavailable(.configuredRoots) }
    try await access.check()
    return try BackendArrivalW3Keys.provisioningDiscovery(paths: paths, configured: roots.provisioning,
      excluded: BackendArrivalKeys.excludedAuthentication)
  }

  func sealProfile(_ location: Keys.Location) async throws -> Keys.Sealed {
    guard location.category == .profile, location.format == .bytes else { throw Failure.verification }
    let path = try paths.project(location.file)
    if let custody = custody as? BackendArrivalB4SigningCustody, custody.arrivalHasContent {
      return try await custody.arrivalCaptureProfile(location, capture: access.capture)
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    if let size = attributes[.size] as? NSNumber, size.int64Value > 8 * 1024 * 1024 {
      // The inherited small-config reader is not a bulk/range capture API. Preserve known
      // entries as unavailable rather than disguising an unbounded Data read as streaming.
      throw Failure.unavailable(.bulkProvisioningCapture)
    }
    let box = ProfileBox()
    try access.capture { box.bytes = try Keys.Disk.read(path) }
    guard let bytes = box.bytes else { throw Failure.verification }
    if let custody, let original = try await custody.profileMaterial(file: location.file, bytes: bytes) { return original }
    let material = try await access.seal(bytes)
    try await access.check()
    guard material.rawBytes == Int64(bytes.count), material.rawSha256 == Signing.hash(bytes) else { throw Failure.verification }
    return material
  }
  private final class ProfileBox: @unchecked Sendable { var bytes: Data? }

  public func commitProfile(_ record: Profiles.Record, bytes: Data, destination: String) async throws -> Keys.Outcome {
    try record.validate()
    guard destination == (try paths.project(record.key.location.file)),
      bytes.count == record.key.sealed.rawBytes, Signing.hash(bytes) == record.key.sealed.rawSha256 else { throw Failure.verification }
    let managedDestination = try paths.project(BackendArrivalB4SigningCustody.arrivalManagedPath(.provisioning(record)))
    let custody = try requireCustody(.encryptedKeeper)
    let existing: Data?
    if try Keys.Disk.node(managedDestination) == .missing { existing = nil }
    else {
      let current = try Keys.Disk.read(managedDestination)
      if current != bytes {
        guard try await custody.replacement(record, existing: current) else { return .keptVersion }
        existing = current
      } else { existing = nil }
    }
    let disk = disk
    return try await custody.commitPlacement(.provisioning(record)) {
      if let existing { return try disk.replaceExact(bytes, at: managedDestination, expecting: existing) }
      return try disk.commit(bytes, to: managedDestination, expected: record.key.sealed)
    }
  }

  func arrivalPresenceCheck(_ value: BackendArrivalW3Keys.Value) throws -> @Sendable () throws -> Bool? {
    guard case .provisioning = value else { return try presenceCheck(value) }
    let destination = try paths.project(BackendArrivalB4SigningCustody.arrivalManagedPath(value))
    return {
      switch try Keys.Disk.node(destination) {
      case .file: return true
      case .missing:
        return try Keys.Disk.node(URL(fileURLWithPath: destination).deletingLastPathComponent().path) == .directory ? false : nil
      case .directory, .symbolicLink, .other: throw Failure.unsafePath
      }
    }
  }
  func arrivalVerification(_ value: BackendArrivalW3Keys.Value) async throws -> @Sendable () throws -> Void {
    guard case .provisioning(let record) = value else { return try await verification(value) }
    let destination = try paths.project(BackendArrivalB4SigningCustody.arrivalManagedPath(value))
    let bytes = try await access.open(record.key.sealed)
    return { guard try Keys.Disk.read(destination) == bytes else { throw Failure.verification } }
  }

  public func manualAccess() throws -> BackendArrivalComposition.ManualAccess {
    try requireCustody(.encryptedKeeper).manual
  }
}

/// The new signing feature's one keeper. All names, original revisions, password references,
/// local marks and transactions are sealed by B3's retained raw owner. Its only local pointer
/// lives in the existing protected-item owner; this creates no database, root key or sync graph.
public final class BackendArrivalB4SigningCustody: BackendNativeSigningOwner.Custody,
  BackendArrivalW8DeleteWriter, BackendArrivalW8DeleteRouting, @unchecked Sendable {
  public typealias Owner = BackendNativeSigningOwner
  public typealias Value = BackendArrivalW3Keys.Value
  public typealias Keys = BackendArrivalKeys
  typealias Failure = BackendNativeSigningOwner.Failure
  @TaskLocal public static var currentDeleteLease: BackendArrivalW8Delete.Lease?
  @TaskLocal private static var activating: String?
  public struct Pointer: Sendable {
    let read: @Sendable () throws -> Data?
    let write: @Sendable (Data) throws -> Void
    public init(read: @escaping @Sendable () throws -> Data?, write: @escaping @Sendable (Data) throws -> Void) {
      self.read = read
      self.write = write
    }
    public static func protectedItem(appName: String, account: String) -> Self {
      let item = BackendCloudSecretsKeychainItem(service: appName + " Signing", account: account)
      return .init(read: { try item.read() }, write: { try item.write($0) })
    }
  }
  /// Acquires actual source/destination exclusion and the account fence. If S15 authority is
  /// installed, it also acquires that exact attachment before invoking the synchronous callback.
  public typealias Writer = @Sendable (ArrivalEntry?, URL?, (() throws -> Void)) throws -> Void
  /// These ports bind existing account owners once at enabled activation. The internal
  /// initializer is for synthetic boundary tests; production never supplies a substitute store.
  public struct ArrivalIntegration: Sendable {
    let subject: String
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let authorName: @Sendable (String) async throws -> String?
    let sealMaterial: @Sendable (Int64, @escaping @Sendable (Int64, Int) throws -> Data) async throws -> Keys.Sealed
    let readMaterial: @Sendable (Keys.Sealed, Int64, Int) async throws -> Data
    let retain: @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original
    let register: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    let recover: @Sendable (ArrivalEntry, ArrivalVerifiedIndex) async throws -> ArrivalPinnedRangeStage.Original
    let retainedParent: @Sendable (ArrivalEntry) async throws -> (ArrivalEntry, ArrivalVerifiedIndex)
    let historical: @Sendable (ArrivalEntry) async throws -> ArrivalVerifiedIndex
    let verified: @Sendable (ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex
    let accepted: @Sendable (String) async throws -> ArrivalIndexPublished?
    let acknowledge: @Sendable (String, String) async throws -> Void
    let release: @Sendable (Set<String>) async throws -> Void

    public init(context: BackendArrivalComposition.AttachmentContext,
      attachment: CloudArrivalWriteLifetime, secrets: BackendArrivalB3SecretAccess,
      rawCustody: BackendCloudSecretsConflicts,
      authorName: @escaping @Sendable (String) async throws -> String?) async throws {
      guard context.capabilities.enabled, context.capabilities.storageEntitled else { throw ArrivalFailure.unavailable }
      try await context.check()
      let content = try await context.engine.arrivalContent()
      // Obtain the same receive owner too; construction must not make an independent cache.
      _ = try await context.engine.arrivalReceiveStage()
      guard let runtime = await context.engine.publicationRuntime else { throw ArrivalFailure.unavailable }
      let publisher = await runtime.publisher
      let receiver = await context.engine.receiver
      let transport = context.transport
      let lifetime = context.lifetime
      let subject = context.subject
      let current = context.current
      let check: @Sendable () async throws -> Void = {
        try lifetime.check()
        try attachment.check()
        guard try await current() else { throw CancellationError() }
        try lifetime.check()
        try attachment.check()
      }
      self.subject = context.subject
      account = context.lifetime
      self.attachment = attachment
      self.authorName = { device in
        try await check()
        let name = try await authorName(device)
        try await check()
        return name
      }
      sealMaterial = { [weak secrets] count, read in
        guard let secrets else { throw ArrivalFailure.unavailable }
        try await check()
        return try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: lifetime, attachment: attachment)) {
          try await secrets.seal(byteCount: count, read: read)
        }
      }
      readMaterial = { [weak secrets] material, offset, maximum in
        guard let secrets else { throw ArrivalFailure.unavailable }
        try await check()
        return try await secrets.read(material, offset: offset, maximumBytes: maximum)
      }
      retain = { [weak content] entry, read in
        guard let content else { throw ArrivalFailure.unavailable }
        try await check()
        return try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: lifetime, attachment: attachment)) {
          try await content.retain(entry: entry, read: read)
        }
      }
      register = { [weak content] entry, original in
        guard let content else { throw ArrivalFailure.unavailable }
        try await check()
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: lifetime, attachment: attachment)) {
          try await content.registerAuthored(entry: entry, original: original)
        }
      }
      recover = { _, _ in throw ArrivalFailure.unavailable }
      retainedParent = { [weak receiver] removal in
        guard let receiver else { throw ArrivalFailure.unavailable }
        try await check()
        var answer = try await transport.readIndex(scope: "account")
        while true {
          let index = try await receiver.readAccountCatalog(answer)
          let parents = index.entries.filter { $0.kind == removal.kind && $0.recordId == removal.recordId
            && $0.removed == nil && removal.parents.contains($0.versionId) }
          if parents.count == 1, let entry = parents.first { return (entry, index) }
          guard parents.isEmpty, answer.generation.value > 1 else { throw ArrivalFailure.unavailable }
          answer = try await transport.readIndex(scope: "account", generation: ArrivalCounter(answer.generation.value - 1))
          try await check()
        }
      }
      historical = { [weak receiver] entry in
        guard let receiver else { throw ArrivalFailure.unavailable }
        try await check()
        var answer = try await transport.readIndex(scope: "account")
        while true {
          let index = try await receiver.readAccountCatalog(answer)
          if index.entries.contains(entry), entry.removed == nil || index.publication?.deleteIntent?.group == entry.removed?.group { return index }
          guard answer.generation.value > 1 else { throw ArrivalFailure.unavailable }
          answer = try await transport.readIndex(scope: "account", generation: ArrivalCounter(answer.generation.value - 1))
          try await check()
        }
      }
      verified = { [weak receiver] receipt in
        guard let receiver else { throw ArrivalFailure.unavailable }
        try await check()
        let answer = try await transport.readIndex(scope: "account", generation: receipt.generation)
        return try await receiver.readAccountCatalog(answer)
      }
      accepted = { [weak publisher] requestId in
        guard let publisher else { throw ArrivalFailure.unavailable }
        try await check()
        return try await publisher.acceptedPublication(requestId: requestId)
      }
      acknowledge = { [weak publisher] requestId, ownerId in
        guard let publisher else { throw ArrivalFailure.unavailable }
        try await check()
        try await publisher.acknowledgePublication(requestId: requestId, ownerId: ownerId)
      }
      release = { _ in throw ArrivalFailure.unavailable }
    }

    init(subject: String, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
      authorName: @escaping @Sendable (String) async throws -> String?,
      sealMaterial: @escaping @Sendable (Int64, @escaping @Sendable (Int64, Int) throws -> Data) async throws -> Keys.Sealed,
      readMaterial: @escaping @Sendable (Keys.Sealed, Int64, Int) async throws -> Data,
      retain: @escaping @Sendable (ArrivalEntry, @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original,
      register: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void,
      recover: @escaping @Sendable (ArrivalEntry, ArrivalVerifiedIndex) async throws -> ArrivalPinnedRangeStage.Original,
      retainedParent: @escaping @Sendable (ArrivalEntry) async throws -> (ArrivalEntry, ArrivalVerifiedIndex),
      historical: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalVerifiedIndex,
      verified: @escaping @Sendable (ArrivalIndexPublished) async throws -> ArrivalVerifiedIndex,
      accepted: @escaping @Sendable (String) async throws -> ArrivalIndexPublished?,
      acknowledge: @escaping @Sendable (String, String) async throws -> Void,
      release: @escaping @Sendable (Set<String>) async throws -> Void) {
      self.subject = subject; self.account = account; self.attachment = attachment
      self.authorName = authorName; self.sealMaterial = sealMaterial; self.readMaterial = readMaterial; self.retain = retain
      self.register = register; self.recover = recover; self.retainedParent = retainedParent; self.historical = historical; self.verified = verified; self.accepted = accepted
      self.acknowledge = acknowledge; self.release = release
    }
  }
  public struct Environment: Sendable {
    let device: String
    let deviceName: String
    let arrival: ArrivalIntegration?
    let originalLabel: @Sendable (Value) async throws -> String?
    let paths: BackendArrivalPaths
    let pointer: Pointer
    let seal: @Sendable (Data) async throws -> Keys.Sealed
    let open: @Sendable (Keys.Sealed) async throws -> Data
    let check: @Sendable () async throws -> Void
    let enabled: @Sendable () throws -> Bool
    let writer: Writer
    let configuredRoots: @Sendable () async throws -> Owner.Roots
    let serviceTime: @Sendable () async throws -> Int64
    let changed: @Sendable () async -> Void
    public init(device: String, deviceName: String, paths: BackendArrivalPaths, pointer: Pointer,
      seal: @escaping @Sendable (Data) async throws -> Keys.Sealed,
      open: @escaping @Sendable (Keys.Sealed) async throws -> Data,
      check: @escaping @Sendable () async throws -> Void,
      enabled: @escaping @Sendable () throws -> Bool,
      writer: @escaping Writer,
      configuredRoots: @escaping @Sendable () async throws -> Owner.Roots,
      serviceTime: @escaping @Sendable () async throws -> Int64,
      changed: @escaping @Sendable () async -> Void = {},
      arrival: ArrivalIntegration? = nil,
      originalLabel: @escaping @Sendable (Value) async throws -> String? = { _ in nil }) {
      self.arrival = arrival
      self.originalLabel = originalLabel
      self.device = device
      self.deviceName = deviceName
      self.paths = paths
      self.pointer = pointer
      self.seal = seal
      self.open = open
      self.check = check
      self.enabled = enabled
      self.writer = writer
      self.configuredRoots = configuredRoots
      self.serviceTime = serviceTime
      self.changed = changed
    }
  }
  private struct Binned: Codable, Sendable {
    let value: Value
    let entry: ArrivalEntry
    let intent: CloudDeleteIntent
    let name: String
    var committedAt: Int64?
    let removal: ArrivalEntry?
    let previousMark: CloudDeleteMark?
  }
  private struct Original: Codable, Sendable {
    let materialHash: String
    let identity: Keys.Identity
  }
  private struct Received: Codable, Equatable, Sendable {
    let entry: ArrivalEntry
    let intent: CloudDeleteIntent
    let generation: ArrivalCounter
    let committedAt: Int64
  }
  private struct Catalog: Codable, Equatable, Sendable {
    let publication: ArrivalIndexAnswer
    let entries: [ArrivalEntry]
  }
  private struct Presentation: Codable, Equatable, Sendable {
    var label: String?
    var author: String?
  }
  private struct Acceptance: Codable, Equatable, Sendable {
    let pending: BackendArrivalW8Delete.PendingPublication
    let receipt: ArrivalIndexPublished
    var originals: [Value]
    let originalEntries: [ArrivalEntry]
    var published: Bool
    var acknowledged: Bool
  }
  private struct Superseded: Codable, Equatable, Sendable {
    let pending: BackendArrivalW8Delete.PendingPublication
    let heads: [String: String]
  }
  private struct PlacementWrite: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case prepared, writing, written, neverWritten, superseded }
    let id: String
    let value: Value
    let expectedHead: String?
    var phase: Phase
  }
  private struct ArrivalState: Codable, Sendable {
    var subject: String?
    var catalogs: [String: Catalog] = [:]
    var removals: [String: Received] = [:]
    var presentation: [String: Presentation] = [:]
    var accepted: [String: Acceptance] = [:]
    var superseded: [String: Superseded] = [:]
    var placements: [String: PlacementWrite] = [:]
    var authored: [String: ArrivalPinnedRangeStage.Original] = [:]
    var authoredPending: Set<String> = []
    var releases: Set<String> = []
  }
  private struct State: Codable, Sendable {
    var format = 1
    var arrival: ArrivalState?
    var originals: [String: Original] = [:]
    var values: [String: Value] = [:]
    var entries: [String: ArrivalEntry] = [:]
    var heads: [String: String] = [:]
    var marks: [String: CloudDeleteMark] = [:]
    var managedReference: String?
    var passwords: [String: Keys.Sealed] = [:]
    var bins: [String: Binned] = [:]
    var pending: [String: BackendArrivalW8Delete.PendingPublication] = [:]
    var receipts: [String: ArrivalIndexPublished] = [:]
    var unsettled: Set<String> = []
    var replacedAt: [String: Int64] = [:]
    var received: [String: Received] = [:]
    var placed: [String: Value] = [:]
    var preparedPlacements: [String: Value] = [:]
  }
  private struct Snapshot: Sendable {
    let pointer: Data?
    let state: State
  }
  private let environment: Environment
  private let lock = NSLock()
  private var cached: Snapshot?
  private var retainedIndexes: [String: ArrivalVerifiedIndex] = [:]
  private weak var owner: BackendNativeSigningOwner?

  public init(environment: Environment) { self.environment = environment }

  /// One-way weak linking is not used for ownership: the ports retain the owner and this
  /// keeper, while the keeper's operation closures supplied below never capture that owner.
  /// Native removal has a platform boundary; profile actions use the exact file writer.
  public func bindNativeOwner(_ owner: BackendNativeSigningOwner) throws {
    try lock.withLock {
      guard self.owner == nil else { throw Failure.changed }
      self.owner = owner
    }
  }

  private func load() async throws -> Snapshot {
    try Task.checkCancellation()
    try environment.arrival?.account.check()
    try environment.arrival?.attachment.check()
    try await environment.check()
    if let lease = Self.currentDeleteLease { try lease.check() }
    let pointer = try environment.pointer.read()
    let state: State
    if let pointer {
      let sealed = try JSONDecoder().decode(Keys.Sealed.self, from: pointer)
      let bytes = try await environment.open(sealed)
      guard Int64(bytes.count) == sealed.rawBytes, BackendArrivalSigning.hash(bytes) == sealed.rawSha256 else { throw Failure.verification }
      state = try JSONDecoder().decode(State.self, from: bytes)
      guard state.format == 1 else { throw Failure.verification }
      if let subject = state.arrival?.subject {
        guard subject == environment.arrival?.subject else { throw Failure.verification }
      }
    } else { state = State() }
    try await environment.check()
    if let lease = Self.currentDeleteLease { try lease.check() }
    try environment.arrival?.account.check()
    try environment.arrival?.attachment.check()
    let snapshot = Snapshot(pointer: pointer, state: state)
    lock.withLock { cached = snapshot }
    return snapshot
  }

  private func save(_ state: State, expecting snapshot: Snapshot,
    entry: ArrivalEntry? = nil, destination: URL? = nil,
    lease: BackendArrivalW8Delete.Lease? = nil, authorizing entries: [ArrivalEntry] = [], mutation: (() throws -> Void)? = nil) async throws {
    var state = state
    if let arrival = environment.arrival {
      var extra = state.arrival ?? ArrivalState()
      if let subject = extra.subject, subject != arrival.subject { throw Failure.verification }
      extra.subject = arrival.subject
      state.arrival = extra
    }
    let committedState = state
    let bytes = try CloudWire.canonical(committedState)
    let sealed = try await environment.seal(bytes)
    guard sealed.rawBytes == Int64(bytes.count), sealed.rawSha256 == BackendArrivalSigning.hash(bytes),
      try await environment.open(sealed) == bytes else { throw Failure.verification }
    let pointer = try CloudWire.canonical(sealed)
    try await environment.check()
    let writerAuthority = BackendArrivalW3Keys.mutationAuthority
    try Self.$currentDeleteLease.withValue(lease ?? Self.currentDeleteLease) {
      try environment.writer(entry, destination) {
        try self.lock.withLock {
          guard try self.environment.pointer.read() == snapshot.pointer else { throw Failure.changed }
          try self.withFinalAuthority(entries + (entry.map { [$0] } ?? []), writerAuthority: writerAuthority) {
            try mutation?()
            try self.environment.pointer.write(pointer)
            guard try self.environment.pointer.read() == pointer else { throw Failure.verification }
            self.cached = Snapshot(pointer: pointer, state: committedState)
          }
        }
      }
    }
  }

  private func withFinalAuthority<T>(_ entries: [ArrivalEntry], writerAuthority: BackendArrivalW3Keys.MutationAuthority?,
    _ operation: () throws -> T) throws -> T {
    try Task.checkCancellation()
    if let lease = Self.currentDeleteLease {
      if let arrival = environment.arrival, lease.account !== arrival.account { throw CancellationError() }
      try lease.require(entries)
    }
    // The Writer contract requires real owner exclusion and its account fence before this
    // callback. The existing combined helper acquires only the still-unheld attachment.
    if let arrival = environment.arrival {
      if let writerAuthority {
        guard writerAuthority.account === arrival.account, writerAuthority.attachment === arrival.attachment else { throw CancellationError() }
        // The actual Writer acquired this pair; Native's transitive writer clears the public
        // TaskLocal inside its callback. Re-acquiring the attachment here would lock it twice.
        return try operation()
      }
      return try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: arrival.account, attachment: arrival.attachment)) {
        try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount(operation)
      }
    }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
  }

  public static let arrivalOwnerId = "arrival-native-signing"

  private func integration() throws -> ArrivalIntegration {
    guard let arrival = environment.arrival else { throw Failure.unavailable(.publicationContext) }
    return arrival
  }
  private static func scope(_ project: String?) -> String { project.map { "+" + $0 } ?? "-" }
  private static func entryKey(_ entry: ArrivalEntry) -> String { entry.recordId + ":" + entry.versionId }

  private static func catalogValue(_ entry: ArrivalEntry) throws -> Value? {
    guard entry.kind == "keys", entry.payloadType == "td-arrival-keys-1", entry.removed == nil else { return nil }
    let value: Value
    if entry.payload.raw["logicalValue"]["certificateSha256"].string != nil {
      value = .signing(try BackendArrivalSigning.Record.decode(entry.payload))
    } else if entry.payload.raw["category"].string == Keys.Category.profile.rawValue {
      value = .provisioning(try BackendArrivalProvisioning.Record.decode(entry.payload))
    } else { return nil }
    try value.validate()
    guard entry.storageClass == .secrets, entry.keyEpoch == value.epoch,
      entry.recordId == value.identity.recordId, entry.versionId == value.identity.versionId,
      entry.parents == value.identity.parents, entry.originDeviceId == value.identity.originDeviceId,
      entry.modifiedAt == value.identity.modifiedAt, entry.path == value.file,
      entry.projectId == value.file.projectId, entry.rootId == value.file.rootId,
      entry.payload == (try value.metadata()), entry.normalizedSha256 == nil else { throw Failure.verification }
    return value
  }

  /// Adopt exact receiver-authenticated Entries before placement. Absence never authors intent.
  public func arrivalAdoptCatalog(_ index: ArrivalVerifiedIndex) async throws {
    let arrival = try integration()
    guard index.isForAccount(arrival.subject), index.scanComplete, index.inventory.complete,
      let publication = index.publication, publication.generation == index.generation,
      publication.inventory == index.inventory, publication.members == index.members,
      let committedAt = publication.committedAt, committedAt > 0 else { throw Failure.verification }
    let catalog = Catalog(publication: publication, entries: index.entries)
    let snapshot = try await load()
    var state = snapshot.state
    var extra = state.arrival ?? ArrivalState()
    let partition = Self.scope(index.projectId)
    if let prior = extra.catalogs[partition] {
      guard prior.publication.generation <= index.generation else { throw Failure.changed }
      if prior.publication.generation == index.generation {
        guard prior == catalog else { throw Failure.changed }
      }
    }
    var verifiedOriginals: [String: ArrivalVerifiedIndex] = [:]
    for entry in index.entries {
      try entry.validate()
      if entry.removed != nil, entry.kind == "keys", entry.payloadType == "td-arrival-keys-1" {
        // Resolve original routing while the receiver is still outside its placement pass.
        // A later removal callback consumes this capability and never re-enters that receiver.
        let intent = try BackendArrivalW8Delete.intent(entry)
        let deletion = publication.deleteIntent?.group == intent.group ? index : try await arrival.historical(entry)
        guard deletion.isForAccount(arrival.subject), deletion.entries.contains(entry),
          let accepted = deletion.publication, let captured = accepted.deleteIntent,
          captured.group == intent.group, captured.scope == intent.scope.rawValue, captured.by == intent.by.rawValue,
          captured.mac == intent.mac, captured.at == intent.at, captured.session == intent.session,
          captured.agent == intent.agent, accepted.createdBy == intent.mac,
          captured.removals.contains(where: { $0.kind == entry.kind && $0.projectId == entry.projectId && $0.items.value > 0 }),
          let at = accepted.committedAt, at > 0 else { throw Failure.verification }
        let received = Received(entry: entry, intent: intent, generation: deletion.generation, committedAt: at)
        if let old = extra.removals[Self.entryKey(entry)], old != received { throw Failure.changed }
        extra.removals[Self.entryKey(entry)] = received
        let (original, historical) = try await arrival.retainedParent(entry)
        guard historical.isForAccount(arrival.subject), historical.entries.contains(original), original.removed == nil,
          original.kind == entry.kind, original.recordId == entry.recordId, original.projectId == entry.projectId,
          original.rootId == entry.rootId, entry.parents.contains(original.versionId) else { throw Failure.verification }
        guard let value = try Self.catalogValue(original) else { continue }
        let key = Self.key(value)
        if let old = state.values[key], old != value { throw Failure.changed }
        if let old = state.entries[key], !Self.sameLogicalEntry(old, original) { throw Failure.changed }
        state.values[key] = value
        state.entries[key] = original
        if state.heads[entry.recordId] == nil { state.heads[entry.recordId] = key }
        var display = extra.presentation[key] ?? Presentation()
        if display.label == nil, let label = try await environment.originalLabel(value), !label.isEmpty { display.label = label }
        if display.author == nil, let author = try await arrival.authorName(original.originDeviceId), !author.isEmpty { display.author = author }
        extra.presentation[key] = display
        verifiedOriginals[key] = historical
        continue
      }
      guard let value = try Self.catalogValue(entry) else { continue }
      verifiedOriginals[Self.key(value)] = index
      let key = Self.key(value)
      if let old = state.values[key], old != value { throw Failure.changed }
      if let old = state.entries[key], !Self.sameLogicalEntry(old, entry) { throw Failure.changed }
      state.values[key] = value
      state.entries[key] = entry
      let author = try await arrival.authorName(entry.originDeviceId)
      var display = extra.presentation[key] ?? Presentation()
      if display.author == nil, let author, !author.isEmpty { display.author = author }
      if display.label == nil, let label = try await environment.originalLabel(value), !label.isEmpty { display.label = label }
      extra.presentation[key] = display
      if let head = state.heads[entry.recordId], state.values[head] != nil, head != key {
        guard let previous = state.entries[head] else { throw Failure.changed }
        if try BackendArrivalB9KeeperTransactions.preferred(entry, over: previous,
          known: Array(state.entries.values)) {
          state.replacedAt[head] = committedAt
          state.heads[entry.recordId] = key
        } else {
          state.replacedAt[key] = state.replacedAt[key] ?? committedAt
        }
      } else { state.heads[entry.recordId] = key }
    }
    for head in state.heads.values {
      guard let value = state.values[head] else { throw Failure.changed }
      let originalKey: String
      switch value {
      case .signing(let record): originalKey = Self.originalKey(record.candidate)
      case .provisioning: originalKey = try Self.fileKey(value.file)
      case .file, .logical: throw Failure.verification
      }
      state.originals[originalKey] = Original(materialHash: value.materials.first?.rawSha256 ?? "", identity: value.identity)
    }
    extra.catalogs[partition] = catalog
    state.arrival = extra
    Self.supersedeChangedHeads(&state)
    try await save(state, expecting: snapshot)
    lock.withLock { for (key, verified) in verifiedOriginals { retainedIndexes[key] = verified } }
  }

  private static func supersedeChangedHeads(_ state: inout State) {
    var extra = state.arrival ?? ArrivalState()
    for (group, pending) in state.pending {
      let rows = state.bins.values.filter { $0.intent.group == group }
      guard rows.contains(where: { state.heads[$0.value.identity.recordId] != key($0.value) }) else { continue }
      extra.superseded[group] = Superseded(pending: pending, heads: state.heads.filter { id, _ in
        rows.contains { $0.value.identity.recordId == id }
      })
      state.pending.removeValue(forKey: group)
      state.unsettled.remove(group)
      if var accepted = extra.accepted[group] {
        accepted.published = true
        extra.accepted[group] = accepted
        state.receipts[group] = accepted.receipt
        for row in rows { state.replacedAt[key(row.value)] = state.replacedAt[key(row.value)] ?? accepted.receipt.committedAt }
      }
      for row in rows {
        let id = row.value.identity.recordId
        let own = CloudDeleteMark(place: id, mark: row.intent.scope == .cloud ? .onlyOnThisMac : .notOnThisMac, at: row.intent.at)
        if state.marks[id] == own {
          if let previous = row.previousMark { state.marks[id] = previous }
          else { state.marks.removeValue(forKey: id) }
        }
      }
      state.bins = state.bins.filter { $0.value.intent.group != group }
    }
    for (id, var write) in extra.placements where write.expectedHead != state.heads[id] && write.phase == .prepared {
      write.phase = .superseded
      extra.placements[id] = write
      state.preparedPlacements.removeValue(forKey: id)
    }
    state.arrival = extra
  }

  /// G09 acknowledgement follows exact owner retention, never a service-return preflight.
  public func arrivalRecordPublication(_ receipt: ArrivalIndexPublished, requestId: String) async throws {
    let arrival = try integration()
    guard receipt.requestId == requestId else { throw Failure.verification }
    let snapshot = try await load()
    if let saved = snapshot.state.arrival?.accepted.values.first(where: { $0.receipt.requestId == requestId }) {
      guard saved.receipt == receipt else { throw Failure.changed }
      if saved.published { try await acknowledge(saved.pending, receipt: receipt); return }
    }
    guard try await arrival.accepted(requestId) == receipt else { throw Failure.verification }
    let index = try await arrival.verified(receipt)
    guard index.isForAccount(arrival.subject), let intent = index.publication?.deleteIntent,
      let pending = snapshot.state.pending[intent.group] ?? snapshot.state.arrival?.superseded[intent.group]?.pending else { throw Failure.changed }
    try Self.requirePublication(index, pending: pending, receipt: receipt, subject: arrival.subject)
    try await recordPublication(pending, receipt: receipt)
    try await finishPublication(pending, receipt: receipt, verified: index)
  }

  private static func requirePublication(_ index: ArrivalVerifiedIndex,
    pending: BackendArrivalW8Delete.PendingPublication, receipt: ArrivalIndexPublished, subject: String) throws {
    guard index.isForAccount(subject) else { throw Failure.verification }
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
    }
  }

  private func recordPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished) async throws {
    _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: receipt)
    let arrival = try integration()
    // A lookup is durable evidence from the one common publication journal. The historical
    // verified Entry/intent check also prevents an unrelated accepted request being substituted.
    guard try await arrival.accepted(receipt.requestId) == receipt else { throw Failure.verification }
    let index = try await arrival.verified(receipt)
    try Self.requirePublication(index, pending: pending, receipt: receipt, subject: arrival.subject)
    let snapshot = try await load()
    var state = snapshot.state
    var extra = state.arrival ?? ArrivalState()
    if let saved = extra.accepted[pending.intent.group] {
      guard saved.pending == pending, saved.receipt == receipt else { throw Failure.changed }
      return
    }
    let terminal = extra.superseded[pending.intent.group]?.pending == pending
    guard state.pending[pending.intent.group] == pending || terminal else { throw Failure.changed }
    let originals = state.values.values.filter { value in
      pending.entries.contains { $0.recordId == value.identity.recordId && $0.parents.contains(value.identity.versionId) }
    }
    let originalEntries = try originals.map { value -> ArrivalEntry in
      guard let entry = state.entries[Self.key(value)] else { throw Failure.changed }
      return entry
    }
    guard !originalEntries.isEmpty else { throw Failure.changed }
    extra.accepted[pending.intent.group] = Acceptance(pending: pending, receipt: receipt,
      originals: originals, originalEntries: originalEntries, published: terminal, acknowledged: false)
    state.arrival = extra
    try await save(state, expecting: snapshot, authorizing: pending.entries)
  }

  private func finishPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished, verified index: ArrivalVerifiedIndex) async throws {
    let arrival = try integration()
    try Self.requirePublication(index, pending: pending, receipt: receipt, subject: arrival.subject)
    try await finishRemoval(group: pending.intent.group, acceptedAt: receipt.committedAt)
    let snapshot = try await load()
    guard var accepted = snapshot.state.arrival?.accepted[pending.intent.group],
      accepted.pending == pending, accepted.receipt == receipt else { throw Failure.changed }
    if !accepted.published {
      guard snapshot.state.pending[pending.intent.group] == pending else { throw Failure.changed }
      var state = snapshot.state
      for (key, var row) in state.bins where row.intent.group == pending.intent.group {
        row.committedAt = receipt.committedAt
        state.bins[key] = row
      }
      accepted.published = true
      state.arrival?.accepted[pending.intent.group] = accepted
      state.receipts[pending.intent.group] = receipt
      state.pending.removeValue(forKey: pending.intent.group)
      try await save(state, expecting: snapshot, authorizing: pending.entries)
    }
    try await acknowledge(pending, receipt: receipt)
  }

  private func acknowledge(_ pending: BackendArrivalW8Delete.PendingPublication,
    receipt: ArrivalIndexPublished) async throws {
    let arrival = try integration()
    var snapshot = try await load()
    guard let saved = snapshot.state.arrival?.accepted[pending.intent.group], saved.published,
      saved.pending == pending, saved.receipt == receipt else { throw Failure.changed }
    guard !saved.acknowledged else { return }
    try await arrival.acknowledge(receipt.requestId, Self.arrivalOwnerId)
    snapshot = try await load()
    guard var current = snapshot.state.arrival?.accepted[pending.intent.group], current.published,
      current.pending == pending, current.receipt == receipt else { throw Failure.changed }
    current.acknowledged = true
    var state = snapshot.state
    state.arrival?.accepted[pending.intent.group] = current
    try await save(state, expecting: snapshot)
  }

  private func ensureOriginal(_ entry: ArrivalEntry, index: ArrivalVerifiedIndex) async throws -> Value {
    let arrival = try integration()
    _ = try await load()
    guard index.isForAccount(arrival.subject), index.scanComplete, index.entries.contains(entry),
      let value = try Self.catalogValue(entry) else { throw Failure.verification }
    // The helper authenticates the historical Package and re-admits original class/epoch raw
    // material into the same secret owner. It cannot install or reach this keeper's private state.
    let original = try await arrival.recover(entry, index)
    guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw Failure.verification }
    let ranges = try BackendArrivalB4PackageRanges(value: value, read: arrival.readMaterial)
    guard Self.sameLogicalEntry(try await ranges.entry(), entry) else { throw Failure.verification }
    let snapshot = try await load()
    var state = snapshot.state
    if let previous = state.entries[Self.key(value)], !Self.sameLogicalEntry(previous, entry) { throw Failure.changed }
    state.values[Self.key(value)] = value
    state.entries[Self.key(value)] = entry
    var extra = state.arrival ?? ArrivalState()
    extra.authored[Self.key(value)] = original
    var display = extra.presentation[Self.key(value)] ?? Presentation()
    if display.label == nil, let label = try await environment.originalLabel(value), !label.isEmpty { display.label = label }
    if display.author == nil, let author = try await arrival.authorName(value.identity.originDeviceId), !author.isEmpty { display.author = author }
    extra.presentation[Self.key(value)] = display
    state.arrival = extra
    try await save(state, expecting: snapshot, entry: entry)
    return value
  }

  /// W8's person-only retained history supplies the receiver capability for never-local items.
  /// This handoff deliberately exports no tool or account-inventory read.
  public func arrivalRetainHistorical(_ entry: ArrivalEntry, index: ArrivalVerifiedIndex) async throws {
    _ = try await ensureOriginal(entry, index: index)
    lock.withLock { retainedIndexes[Self.entryKey(entry)] = index }
  }

  private func registerAuthored(_ value: Value, entry: ArrivalEntry) async throws {
    let arrival = try integration()
    let snapshot = try await load()
    guard snapshot.state.values[Self.key(value)] == value,
      snapshot.state.entries[Self.key(value)] == entry else { throw Failure.changed }
    let ranges = try BackendArrivalB4PackageRanges(value: value, read: arrival.readMaterial)
    let original: ArrivalPinnedRangeStage.Original
    if let retained = snapshot.state.arrival?.authored[Self.key(value)] { original = retained }
    else {
      original = try await arrival.retain(entry) { try await ranges.read(offset: $0, maximumBytes: $1) }
      guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
        original.storageClass == .secrets, original.keyEpoch == entry.keyEpoch else { throw Failure.verification }
      var state = snapshot.state
      var extra = state.arrival ?? ArrivalState()
      extra.authored[Self.key(value)] = original
      state.arrival = extra
      try await save(state, expecting: snapshot, entry: entry)
    }
    try await arrival.register(entry, original)
    let current = try await load()
    guard current.state.values[Self.key(value)] == value,
      current.state.entries[Self.key(value)] == entry else { throw Failure.changed }
    if current.state.arrival?.authoredPending.contains(Self.key(value)) == true {
      var state = current.state
      state.arrival?.authoredPending.remove(Self.key(value))
      try await save(state, expecting: current, entry: entry)
    }
  }

  public func roots() async throws -> Owner.Roots { try await environment.configuredRoots() }
  public func prepareWriter() async throws { _ = try await load() }
  public func reserveWriter(_ operation: () throws -> Void) throws {
    let snapshot = try lock.withLock { () throws -> Snapshot in
      guard let cached else { throw Failure.unavailable(.encryptedKeeper) }
      return cached
    }
    let writerAuthority = BackendArrivalW3Keys.mutationAuthority
    try environment.writer(nil, nil) {
      guard try self.environment.pointer.read() == snapshot.pointer,
        try self.environment.enabled() || Self.activating != nil else { throw Failure.changed }
      try self.withFinalAuthority([], writerAuthority: writerAuthority, operation)
    }
  }
  public static func arrivalManagedPath(_ value: Value) throws -> PortablePath {
    switch value {
    case .signing: return try BackendArrivalSigning.managedKeychain()
    case .provisioning:
      guard let name = value.file.segments.last else { throw Failure.unsafePath }
      return try PortablePath(anchor: .deck, segments: ["Signing", "Provisioning",
        BackendArrivalSigning.hash(Data(value.identity.recordId.utf8)), name])
    case .file, .logical: throw Failure.verification
    }
  }
  private static func key(_ value: Value) -> String { value.identity.recordId + ":" + value.identity.versionId }
  private static func sameLogicalEntry(_ stored: ArrivalEntry, _ wire: ArrivalEntry) -> Bool {
    let logical = ArrivalEntry(v: wire.v, kind: wire.kind, recordId: wire.recordId, projectId: wire.projectId,
      rootId: wire.rootId, versionId: wire.versionId, parents: wire.parents, originDeviceId: wire.originDeviceId,
      modifiedAt: wire.modifiedAt, storageClass: wire.storageClass, keyEpoch: wire.keyEpoch,
      platforms: wire.platforms, path: wire.path, payloadType: wire.payloadType, payload: wire.payload,
      rawBytes: wire.rawBytes, rawSha256: wire.rawSha256, normalizedSha256: wire.normalizedSha256,
      slices: [], removed: wire.removed)
    if stored.slices.isEmpty { return stored == logical }
    return sameLogicalEntry(logical, stored)
  }
  private static func originalKey(_ candidate: BackendArrivalSigning.Candidate) -> String {
    "identity:" + candidate.kind.rawValue + ":" + candidate.certificateSha256
  }
  private static func fileKey(_ file: PortablePath) throws -> String {
    "profile:" + BackendArrivalSigning.hash(try CloudWire.canonical(file))
  }
  public func admission(_ candidate: BackendArrivalSigning.Candidate) async throws -> Keys.Admission {
    let snapshot = try await load()
    let original = snapshot.state.originals[Self.originalKey(candidate)]
    let state = try await detectHandDeletion(original?.identity.recordId, snapshot: snapshot)
    return try admission(original?.identity.recordId, state: state)
  }
  public func admission(_ file: PortablePath) async throws -> Keys.Admission {
    let snapshot = try await load()
    let id = snapshot.state.originals[try Self.fileKey(file)]?.identity.recordId
    let state = try await detectHandDeletion(id, snapshot: snapshot)
    return try admission(id, state: state)
  }
  private func admission(_ id: String?, state: State) throws -> Keys.Admission {
    guard try environment.enabled() else { return .keepPublished }
    guard let id else { return .active }
    if state.marks[id] != nil { return .keepPublished }
    if state.bins.values.contains(where: { $0.value.identity.recordId == id }) { return .withheld }
    return .active
  }

  public func original(candidate: BackendArrivalSigning.Candidate, material: Keys.Sealed) async throws -> Keys.Identity {
    return try await original(key: Self.originalKey(candidate), file: candidate.file, material: material, candidate: candidate)
  }
  public func original(file: PortablePath, material: Keys.Sealed) async throws -> Keys.Identity {
    try await original(key: Self.fileKey(file), file: file, material: material, candidate: nil)
  }
  private func original(key: String, file: PortablePath, material: Keys.Sealed,
    candidate: BackendArrivalSigning.Candidate?) async throws -> Keys.Identity {
    let snapshot = try await load()
    if let original = snapshot.state.originals[key], candidate != nil || original.materialHash == material.rawSha256 { return original.identity }
    let path = try environment.paths.project(file)
    // First admission has one durable random identity; neither a path nor a clock makes an id.
    // The actual source timestamp is retained once. Imported originals are installed by retain.
    let attributes = try FileManager.default.attributesOfItem(atPath: path)
    guard let modified = attributes[.modificationDate] as? Date else { throw Failure.verification }
    let stamp = modified.timeIntervalSince1970 * 1000
    guard stamp.isFinite, stamp >= 0, let modifiedAt = Int64(exactly: stamp.rounded(.down)) else { throw Failure.verification }
    let old = snapshot.state.originals[key]?.identity
    let verifySource: @Sendable () throws -> Void
    if let candidate {
      guard let owner = lock.withLock({ self.owner }) else { throw Failure.unavailable(.originalRevisionCustody) }
      verifySource = try await owner.captureCheck(candidate)
    } else {
      let disk = try BackendArrivalB4SigningDisk(paths: environment.paths)
      verifySource = {
        let pinned = try disk.pin(path)
        guard pinned.byteCount == material.rawBytes else { throw Failure.changed }
        var digest = SHA256()
        var offset: Int64 = 0
        while offset < pinned.byteCount {
          let bytes = try pinned.read(offset: offset, maximum: CloudArrivalBundle.readBufferBytes)
          guard !bytes.isEmpty else { throw Failure.changed }
          digest.update(data: bytes)
          offset += Int64(bytes.count)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == material.rawSha256 else { throw Failure.changed }
      }
    }
    let identity = Keys.Identity(recordId: old?.recordId ?? UUID().uuidString.lowercased(),
      versionId: UUID().uuidString.lowercased(), parents: old.map { [$0.versionId] } ?? [],
      originDeviceId: environment.device, modifiedAt: modifiedAt)
    var next = snapshot.state
    next.originals[key] = Original(materialHash: material.rawSha256, identity: identity)
    try await save(next, expecting: snapshot, mutation: {
      try verifySource()
      let current = try FileManager.default.attributesOfItem(atPath: path)
      guard let currentDate = current[.modificationDate] as? Date, currentDate == modified else { throw Failure.changed }
    })
    return identity
  }

  public func disposition(_ value: Value) async throws -> Keys.LocalState {
    let snapshot = try await load()
    let state = try await detectHandDeletion(value.identity.recordId, snapshot: snapshot)
    return try disposition(value, state: state)
  }
  private func disposition(_ value: Value, state: State) throws -> Keys.LocalState {
    if Self.activating == Self.key(value) { return .required }
    guard try environment.enabled() else { return .syncOff }
    if let mark = state.marks[value.identity.recordId] {
      return mark.mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice
    }
    if state.bins.values.contains(where: { $0.value.identity.recordId == value.identity.recordId }) { return .notOnThisDevice }
    return .required
  }
  private func entry(_ value: Value) async throws -> ArrivalEntry {
    if let arrival = environment.arrival {
      let ranges = try BackendArrivalB4PackageRanges(value: value, read: arrival.readMaterial)
      return try await ranges.entry()
    }
    var materials: [BackendArrivalW3Keys.Material] = []
    for sealed in value.materials {
      let bytes = try await environment.open(sealed)
      materials.append(.init(sealed: sealed, bytes: bytes))
    }
    let package = BackendArrivalW3Keys.Package(value: value, materials: materials)
    let bytes = try CloudWire.canonical(package)
    return try BackendArrivalW3Keys.Session.entry(package, body: bytes)
  }
  public func retain(_ value: Value) async throws {
    try value.validate()
    switch value {
    case .signing, .provisioning: break
    case .file, .logical: throw Failure.verification
    }
    let entry = try await entry(value)
    let snapshot = try await load()
    var state = snapshot.state
    let key = Self.key(value)
    if let old = state.values[key] {
      guard old == value, let stored = state.entries[key], Self.sameLogicalEntry(stored, entry) else { throw Failure.changed }
      return
    }
    state.values[key] = value
    state.entries[key] = entry
    var extra = state.arrival ?? ArrivalState()
    let label = try await environment.originalLabel(value)
    let author = try await environment.arrival?.authorName(value.identity.originDeviceId)
    extra.presentation[key] = Presentation(label: label, author: author)
    state.arrival = extra
    let originalKey: String
    switch value {
    case .signing(let record): originalKey = Self.originalKey(record.candidate)
    case .provisioning: originalKey = try Self.fileKey(value.file)
    case .file, .logical: throw Failure.verification
    }
    // Adopt the imported id/parents/author/stamp verbatim, before any receiving mutation.
    var selected = false
    if let head = state.heads[value.identity.recordId], state.values[head] != nil {
      guard let previous = state.entries[head] else { throw Failure.changed }
      let newer = try BackendArrivalB9KeeperTransactions.preferred(entry, over: previous, known: Array(state.entries.values))
      if newer {
        let now = try await environment.serviceTime()
        guard now > 0 else { throw Failure.unavailable(.publicationContext) }
        state.replacedAt[head] = now
        state.heads[value.identity.recordId] = key
        selected = true
      } else {
        let now = try await environment.serviceTime()
        guard now > 0 else { throw Failure.unavailable(.publicationContext) }
        state.replacedAt[key] = now
      }
    } else { state.heads[value.identity.recordId] = key; selected = true }
    if selected { state.originals[originalKey] = Original(materialHash: value.materials.first?.rawSha256 ?? "", identity: value.identity) }
    Self.supersedeChangedHeads(&state)
    try await save(state, expecting: snapshot, entry: entry)
  }

  public func managedPassword(createIfMissing: Bool, generate: @Sendable () throws -> Data) async throws -> String {
    let snapshot = try await load()
    if let reference = snapshot.state.managedReference {
      _ = try await password(reference: reference)
      return reference
    }
    guard createIfMissing else { throw Failure.unavailable(.managedPasswordCustody) }
    let bytes = try generate()
    guard !bytes.isEmpty else { throw Failure.invalidReference }
    let material = try await environment.seal(bytes)
    guard try await environment.open(material) == bytes else { throw Failure.verification }
    let reference = UUID().uuidString.lowercased()
    var state = snapshot.state
    state.managedReference = reference
    state.passwords[reference] = material
    try await save(state, expecting: snapshot)
    return reference
  }
  public func materializePassword(_ material: Keys.Sealed) async throws -> String {
    let bytes = try await environment.open(material)
    guard material.rawBytes == Int64(bytes.count), BackendArrivalSigning.hash(bytes) == material.rawSha256 else { throw Failure.verification }
    let snapshot = try await load()
    if let found = snapshot.state.passwords.first(where: { $0.value == material }) { return found.key }
    let reference = UUID().uuidString.lowercased()
    var state = snapshot.state
    state.passwords[reference] = material
    try await save(state, expecting: snapshot)
    return reference
  }
  public func password(reference: String) async throws -> Data {
    let snapshot = try await load()
    guard let material = snapshot.state.passwords[reference] else { throw Failure.invalidReference }
    let bytes = try await environment.open(material)
    guard material.rawBytes == Int64(bytes.count), BackendArrivalSigning.hash(bytes) == material.rawSha256 else { throw Failure.verification }
    if snapshot.state.managedReference == reference, bytes.isEmpty { throw Failure.invalidReference }
    return bytes
  }

  public func withMutation(value: Value?, operation: () throws -> Void) throws {
    let value = value ?? BackendArrivalSigning.currentPlacement.map(Value.signing)
      ?? BackendArrivalProvisioning.currentPlacement.map(Value.provisioning)
    let snapshot = try lock.withLock { () throws -> Snapshot in
      guard let cached else { throw Failure.unavailable(.encryptedKeeper) }
      return cached
    }
    let entry = value.flatMap { snapshot.state.entries[Self.key($0)] }
    let destination = try value.map { value in
      let portable: PortablePath
      portable = try Self.arrivalManagedPath(value)
      return URL(fileURLWithPath: try environment.paths.project(portable))
    }
    let writerAuthority = BackendArrivalW3Keys.mutationAuthority
    try environment.writer(entry, destination) {
      try self.lock.withLock {
        guard try self.environment.pointer.read() == snapshot.pointer else { throw Failure.changed }
        guard try self.environment.enabled() || Self.activating != nil else { throw ArrivalReceiveFailure.ownerBusy }
        if let value {
          guard try self.disposition(value, state: snapshot.state) == .required,
            snapshot.state.values[Self.key(value)] == value,
            Self.activating == Self.key(value) || snapshot.state.heads[value.identity.recordId] == Self.key(value) else { throw Failure.changed }
        }
        try self.withFinalAuthority(entry.map { [$0] } ?? [], writerAuthority: writerAuthority, operation)
      }
    }
  }

  public var manual: BackendArrivalComposition.ManualAccess {
    .init(owners: { [self] in ["arrival-native-signing": self] }, contents: { [self] in try await self.contents() },
      open: { [self] in try await self.openItem($0, version: $1) },
      useVersion: { [self] in try await self.useVersion($0, version: $1) })
  }

  public func replacement(_ record: BackendArrivalProvisioning.Record, existing: Data) async throws -> Bool {
    let snapshot = try await load()
    // A loser is replaceable only when its exact original raw material is already retained.
    // Unknown bytes remain in place, never acquired by echoing the incoming checksum.
    for value in snapshot.state.values.values {
      guard case .provisioning(let prior) = value, prior.key.location.file == record.key.location.file,
        prior.key.sealed.rawBytes == Int64(existing.count),
        prior.key.sealed.rawSha256 == BackendArrivalSigning.hash(existing),
        try await environment.open(prior.key.sealed) == existing else { continue }
      return true
    }
    return false
  }

  var arrivalHasContent: Bool { environment.arrival != nil }
  func arrivalCaptureProfile(_ location: Keys.Location,
    capture: @Sendable (@Sendable () throws -> Void) throws -> Void) async throws -> Keys.Sealed {
    let arrival = try integration()
    let path = try environment.paths.project(location.file)
    let disk = try BackendArrivalB4SigningDisk(paths: environment.paths)
    let holder = PinnedBox()
    try capture { holder.value = try disk.pin(path) }
    guard let pinned = holder.value else { throw Failure.verification }
    let material = try await arrival.sealMaterial(pinned.byteCount) { try pinned.read(offset: $0, maximum: $1) }
    try capture { try pinned.verify() }
    guard material.rawBytes == pinned.byteCount else { throw Failure.verification }
    // Reuse immutable originals by independently read material identity, never export salt.
    let state = try await load().state
    if let prior = state.values.values.first(where: { value in
      if case .provisioning(let record) = value {
        return record.key.location.file == location.file && record.key.sealed.rawBytes == material.rawBytes
          && record.key.sealed.rawSha256 == material.rawSha256
      }
      return false
    })?.materials.first { return prior }
    return material
  }
  private final class PinnedBox: @unchecked Sendable { var value: BackendArrivalB4SigningDisk.PinnedRead? }

  public func profileMaterial(file: PortablePath, bytes: Data) async throws -> Keys.Sealed? {
    let state = try await load().state
    for value in state.values.values {
      guard case .provisioning(let record) = value, record.key.location.file == file,
        record.key.sealed.rawBytes == Int64(bytes.count), record.key.sealed.rawSha256 == BackendArrivalSigning.hash(bytes) else { continue }
      guard try await environment.open(record.key.sealed) == bytes else { throw Failure.verification }
      return record.key.sealed
    }
    return nil
  }

  public func knownSigning(_ candidate: BackendArrivalSigning.Candidate) async throws -> BackendArrivalSigning.Record? {
    let state = try await load().state
    guard let identity = state.originals[Self.originalKey(candidate)]?.identity,
      let value = state.values[identity.recordId + ":" + identity.versionId],
      case .signing(let record) = value else { return nil }
    return record
  }
  public func canonicalCandidate(_ candidate: BackendArrivalSigning.Candidate) async throws -> BackendArrivalSigning.Candidate {
    if let record = try await knownSigning(candidate) { return record.candidate }
    return candidate
  }
  public func material(bytes: Data) async throws -> Keys.Sealed? {
    let state = try await load().state
    let digest = BackendArrivalSigning.hash(bytes)
    for material in state.values.values.flatMap(\.materials) + Array(state.passwords.values) {
      guard material.rawBytes == Int64(bytes.count), material.rawSha256 == digest else { continue }
      guard try await environment.open(material) == bytes else { throw Failure.verification }
      return material
    }
    return nil
  }

  private func detectHandDeletion(_ id: String?, snapshot: Snapshot) async throws -> State {
    if let id, Self.activating == nil, snapshot.state.preparedPlacements[id] != nil {
      if let write = snapshot.state.arrival?.placements[id], write.phase == .prepared {
        // The writing fence is durably recorded before invoking the final native callback.
        // A prepared-only transaction therefore proves that callback was never entered.
        try await arrivalSettleWrite(attemptId: write.id, value: write.value, written: false, verifyNativeReceipt: {})
        return try await detectHandDeletion(id, snapshot: try await load())
      }
      guard let owner = lock.withLock({ self.owner }) else { throw Failure.unavailable(.placementSettlement) }
      try await owner.arrivalRecoverWrites()
      let recovered = try await load()
      guard recovered.state.preparedPlacements[id] == nil else { throw Failure.unavailable(.placementSettlement) }
      return try await detectHandDeletion(id, snapshot: recovered)
    }
    guard let id, let placed = snapshot.state.placed[id], Self.activating == nil,
      snapshot.state.marks[id] == nil, try environment.enabled(),
      !snapshot.state.bins.values.contains(where: { $0.value.identity.recordId == id }) else { return snapshot.state }
    guard let owner = lock.withLock({ self.owner }) else { throw Failure.unavailable(.localDisposition) }
    let check = try await owner.arrivalPresenceCheck(placed)
    guard let present = try check() else { throw Failure.unavailable(.localDisposition) }
    guard !present else { return snapshot.state }
    let at = try await environment.serviceTime()
    guard at > 0 else { throw Failure.unavailable(.localDisposition) }
    var state = snapshot.state
    state.marks[id] = .init(place: id, mark: .notOnThisMac, at: at)
    try await save(state, expecting: snapshot, mutation: {
      guard try check() == false else { throw Failure.changed }
    })
    return state
  }

  /// Native G44 recovery calls this with its exact durable final-write evidence. Neither
  /// presence nor absence is a receipt: the proof runs inside this real owner's final writer.
  /// This is an internal owner handoff, never a person/tool API.
  func arrivalSettleWrite(attemptId: String, value: Value, written: Bool,
    verifyNativeReceipt: @escaping @Sendable () throws -> Void) async throws {
    let snapshot = try await load()
    let id = value.identity.recordId
    guard var write = snapshot.state.arrival?.placements[id], write.id == attemptId,
      write.value == value, snapshot.state.preparedPlacements[id] == value else { throw Failure.changed }
    guard write.phase == .writing || (!written && write.phase == .prepared) else { throw Failure.changed }
    var state = snapshot.state
    write.phase = write.expectedHead == state.heads[id] ? (written ? .written : .neverWritten) : .superseded
    state.arrival?.placements[id] = write
    state.preparedPlacements.removeValue(forKey: id)
    if written { state.placed[id] = value }
    try await save(state, expecting: snapshot, entry: state.entries[Self.key(value)], mutation: verifyNativeReceipt)
  }

  func arrivalPendingWrites() async throws -> [(id: String, value: Value)] {
    let state = try await load().state
    return state.arrival?.placements.values.filter { $0.phase == .writing }.map { ($0.id, $0.value) } ?? []
  }

  public func commitPlacement(_ value: Value,
    operation: @escaping @Sendable () throws -> Keys.Outcome) async throws -> Keys.Outcome {
    let before = try await load()
    let id = value.identity.recordId
    guard before.state.values[Self.key(value)] == value,
      before.state.preparedPlacements[id] == nil,
      try disposition(value, state: before.state) == .required,
      Self.activating == Self.key(value) || before.state.heads[id] == Self.key(value) else { throw Failure.changed }
    var prepared = before.state
    prepared.preparedPlacements[id] = value
    var extra = prepared.arrival ?? ArrivalState()
    let write = PlacementWrite(id: UUID().uuidString.lowercased(), value: value,
      expectedHead: before.state.heads[id], phase: .prepared)
    extra.placements[id] = write
    prepared.arrival = extra
    try await save(prepared, expecting: before)
    let ready = try await load()
    guard ready.state.arrival?.placements[id] == write, ready.state.heads[id] == write.expectedHead else { throw Failure.changed }
    var writing = ready.state
    var entered = write
    entered.phase = .writing
    writing.arrival?.placements[id] = entered
    try await save(writing, expecting: ready)
    let writingReceipt = entered
    let snapshot = try await load()
    guard let entry = snapshot.state.entries[Self.key(value)] else { throw Failure.changed }
    let path: PortablePath
    path = try Self.arrivalManagedPath(value)
    let destination = URL(fileURLWithPath: try environment.paths.project(path))
    var state = snapshot.state
    state.placed[id] = value
    state.preparedPlacements.removeValue(forKey: id)
    var completed = entered
    completed.phase = .written
    state.arrival?.placements[id] = completed
    let outcome = OutcomeBox()
    try await save(state, expecting: snapshot, entry: entry, destination: destination, mutation: {
      guard try self.disposition(value, state: snapshot.state) == .required,
        snapshot.state.values[Self.key(value)] == value,
        snapshot.state.heads[id] == write.expectedHead,
        snapshot.state.arrival?.placements[id] == writingReceipt else { throw Failure.changed }
      let result = try operation()
      guard result == .applied || result == .alreadyPresent else { throw Failure.changed }
      outcome.value = result
    })
    guard let value = outcome.value else { throw Failure.verification }
    return value
  }
  private final class OutcomeBox: @unchecked Sendable { var value: Keys.Outcome? }
  private func contents() async throws -> [BackendCloudContents.Item] {
    let snapshot = try await load()
    let now = try await environment.serviceTime()
    return try snapshot.state.heads.values.compactMap { key in
      guard let value = snapshot.state.values[key] else { return nil }
      if let removed = snapshot.state.bins.values.first(where: { $0.value.identity.recordId == value.identity.recordId }),
        let at = removed.committedAt, at <= now, now - at >= CloudBinGroup.retentionMilliseconds { return nil }
      var item = BackendCloudContents.Item(id: value.identity.recordId, kind: .passwords,
        name: Self.label(value, state: snapshot.state), place: nil,
        changedBy: author(value, state: snapshot.state),
        changedAt: value.identity.modifiedAt,
        presence: [], onDevices: [], history: [], bytes: value.materials.first?.rawBytes,
        entries: nil, note: nil, isText: false)
      item.canOpen = true
      item.canRemove = true
      item.deleteItems = [Self.item(value, state: snapshot.state)]
      item.localMark = snapshot.state.marks[value.identity.recordId]?.mark
      if let removed = snapshot.state.bins.values.first(where: { $0.value.identity.recordId == value.identity.recordId }),
        !snapshot.state.unsettled.contains(removed.intent.group) {
        item.state = .inBin(removedAt: removed.intent.at)
        item.canPutBack = removed.committedAt != nil
        item.canRemove = false
      }
      item.versions = try snapshot.state.values.filter { pair in
        guard pair.value.identity.recordId == value.identity.recordId, pair.key != key,
          let at = snapshot.state.replacedAt[pair.key], at <= now else { return false }
        return now - at < CloudBinGroup.retentionMilliseconds
      }.map { pair in
        guard let at = snapshot.state.replacedAt[pair.key] else { throw Failure.changed }
        var version = BackendCloudContents.Version(id: pair.value.identity.versionId, at: pair.value.identity.modifiedAt,
          device: author(pair.value, state: snapshot.state),
          bytes: pair.value.materials.first?.rawBytes, keptUntil: try Self.retentionEnd(at))
        version.title = snapshot.state.arrival?.presentation[pair.key]?.label
        return version
      }
      return item
    }
  }
  private func openItem(_ id: String, version: String?) async throws -> Data? {
    let snapshot = try await load()
    let key = version.map { id + ":" + $0 } ?? snapshot.state.heads[id]
    guard let key, let value = snapshot.state.values[key], let material = value.materials.first else { return nil }
    if let row = snapshot.state.bins.values.first(where: { Self.key($0.value) == key }), let at = row.committedAt {
      let now = try await environment.serviceTime()
      guard at <= now, now - at < CloudBinGroup.retentionMilliseconds else { throw BackendArrivalW8Delete.Failure.expired }
    }
    if snapshot.state.heads[id] != key, let at = snapshot.state.replacedAt[key] {
      let now = try await environment.serviceTime()
      guard at <= now, now - at < CloudBinGroup.retentionMilliseconds else { throw BackendArrivalW8Delete.Failure.expired }
    }
    return try await environment.open(material)
  }
  private func useVersion(_ id: String, version: String) async throws {
    let snapshot = try await load()
    guard let value = snapshot.state.values[id + ":" + version] else { throw Failure.changed }
    try await requireRetained(value, state: snapshot.state)
    try await activate(value, expecting: snapshot, deliberate: true)
  }

  private static func retentionEnd(_ at: Int64) throws -> Int64 {
    let result = at.addingReportingOverflow(CloudBinGroup.retentionMilliseconds)
    guard at > 0, !result.overflow else { throw Failure.verification }
    return result.partialValue
  }
  private func requireRetained(_ value: Value, state: State) async throws {
    let key = Self.key(value)
    let at: Int64?
    if let bin = state.bins.values.first(where: { Self.key($0.value) == key }) {
      guard let accepted = bin.committedAt else { throw Failure.unavailable(.publicationContext) }
      at = accepted
    } else { at = state.replacedAt[key] }
    if let at {
      let now = try await environment.serviceTime()
      guard now >= at, now < (try Self.retentionEnd(at)) else { throw BackendArrivalW8Delete.Failure.expired }
    } else if state.heads[value.identity.recordId] != key { throw Failure.unavailable(.encryptedKeeper) }
  }

  public func arrivalDisplay(_ entry: ArrivalEntry) async throws -> (label: String?, author: String?) {
    let state = try await load().state
    guard entry.removed == nil, let original = state.entries[Self.entryKey(entry)],
      Self.sameLogicalEntry(original, entry) else { throw Failure.changed }
    let display = state.arrival?.presentation[Self.entryKey(entry)]
    return (display?.label, display?.author)
  }
  private static func label(_ value: Value, state: State) -> String {
    state.arrival?.presentation[key(value)]?.label ?? value.file.segments.last ?? "Signing identity"
  }
  private func author(_ value: Value, state: State) -> String {
    state.arrival?.presentation[Self.key(value)]?.author
      ?? (value.identity.originDeviceId == environment.device ? environment.deviceName : "Unknown author")
  }
  private static func item(_ value: Value, state: State) -> CloudDeleteItem {
    .init(id: value.identity.recordId, kind: "arrival-native-signing", name: label(value, state: state))
  }
  public func arrivalW8Item(_ entry: ArrivalEntry) async throws -> CloudDeleteItem? {
    guard entry.kind == "keys", entry.payloadType == "td-arrival-keys-1" else { return nil }
    let snapshot = try await load()
    if entry.removed != nil {
      guard let key = snapshot.state.heads[entry.recordId], let value = snapshot.state.values[key],
        entry.parents.contains(value.identity.versionId) else { return nil }
      return Self.item(value, state: snapshot.state)
    }
    guard let decoded = try Self.catalogValue(entry) else { return nil }
    if let value = snapshot.state.values[Self.key(decoded)] {
      guard value == decoded, let stored = snapshot.state.entries[Self.key(value)], Self.sameLogicalEntry(stored, entry) else { return nil }
      return Self.item(value, state: snapshot.state)
    }
    return Self.item(decoded, state: snapshot.state)
  }
  public func arrivalW8Mark(_ entry: ArrivalEntry, lease: BackendArrivalW8Delete.Lease) async throws -> CloudDeleteMark? {
    try lease.check()
    let snapshot = try await load()
    var mark: CloudDeleteMark?
    try Self.$currentDeleteLease.withValue(lease) {
      try environment.writer(nil, nil) {
        guard try self.environment.pointer.read() == snapshot.pointer else { throw Failure.changed }
        mark = snapshot.state.marks[entry.recordId]
      }
    }
    return mark
  }
  public func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    try lease.check()
    return try await Self.$currentDeleteLease.withValue(lease) {
      let result = try await perform(action, lease: lease)
      try lease.check()
      return result
    }
  }
  private func perform(_ action: BackendArrivalW8Delete.OwnerAction,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    switch action {
    case .catalog(let entries):
      let snapshot = try await load()
      guard entries.allSatisfy({ entry in
        snapshot.state.arrival?.catalogs.values.contains(where: { $0.entries.contains(entry) }) == true
      }) else { throw Failure.unavailable(.publicationContext) }
      // G47 has already adopted exact receiver capabilities; this W8 subset is only a replay.
      for entry in entries {
        guard let value = try Self.catalogValue(entry), snapshot.state.entries[Self.key(value)] == entry else { throw Failure.changed }
      }
      return .done
    case .recordPublication(let pending, let receipt):
      try await recordPublication(pending, receipt: receipt)
      return .done
    case .notHere: return .marks(try await notHere())
    case .binGroups: return .groups(try await binGroups())
    case .pending:
      try await recoverPrepared()
      let accepted = try await load().state.arrival?.accepted.values.filter { $0.published && !$0.acknowledged } ?? []
      for row in accepted { try await acknowledge(row.pending, receipt: row.receipt) }
      let state = try await load().state
      return .pending(state.pending.map { group, pending in
        .init(entries: pending.entries, intent: pending.intent, publicationReceipt: state.arrival?.accepted[group]?.receipt)
      })
    case .published(let pending, let receipt):
      guard let index = BackendArrivalB9KeeperTransactions.acceptedIndex else { throw Failure.unavailable(.publicationContext) }
      try await finishPublication(pending, receipt: receipt, verified: index)
      return .done
    case .remove:
      throw Failure.unavailable(.publicationContext)
    case .removeVerified(let entry, let intent, let generation, let committedAt):
      guard committedAt > 0, generation.value > 0,
        try BackendArrivalW8Delete.intent(entry) == intent else { throw Failure.verification }
      return try await removeVerified(entry, intent: intent, generation: generation, committedAt: committedAt, lease: lease)
    case .delete(let items, let entries, let scope, let actor):
      return .group(try await delete(items, entries: entries, scope: scope, actor: actor))
    case .bringBack(let items, let destination): return .items(try await bringBack(items, to: destination))
    case .putBack(let group): return .items(try await putBackGroup(group))
    case .purge(let items): try await deleteForGood(items); return .done
    case .useVersion(let id, let version): try await useVersion(id, version: version); return .done
    case .restore(let kept, let current, let group):
      // W8 checked allowBin before history/owner access. Fresh current entries determine whether
      // the original is still removed; never recover over an intervening live head.
      guard !kept.isEmpty, current.filter({ row in kept.contains { $0.recordId == row.recordId } })
        .allSatisfy({ $0.removed?.group == group }) else { throw Failure.changed }
      let arrival = try integration()
      for entry in kept {
        let before = try await load()
        if before.state.values[Self.entryKey(entry)] == nil || before.state.entries[Self.entryKey(entry)] != entry {
          let index = try await arrival.historical(entry)
          _ = try await ensureOriginal(entry, index: index)
        }
      }
      let snapshot = try await load()
      let currentKeys = Set(current.map { $0.recordId + ":" + $0.versionId })
      var selected: [String: ArrivalEntry] = [:]
      for entry in kept {
        if let prior = selected[entry.recordId] {
          if try BackendArrivalB9KeeperTransactions.preferred(entry, over: prior, known: Array(snapshot.state.entries.values)) {
            selected[entry.recordId] = entry
          }
        } else { selected[entry.recordId] = entry }
      }
      var restored: [ArrivalEntry] = []
      for entry in selected.values.sorted(by: { $0.recordId < $1.recordId }) {
        let key = entry.recordId + ":" + entry.versionId
        guard let value = snapshot.state.values[key], let stored = snapshot.state.entries[key], Self.sameLogicalEntry(stored, entry),
          !currentKeys.contains(key), let removal = current.first(where: { $0.recordId == entry.recordId && $0.removed?.group == group }),
          removal.parents.contains(entry.versionId) else { throw Failure.changed }
        if !snapshot.state.bins.values.contains(where: { $0.intent.group == group && Self.key($0.value) == key }) {
          let verified = try await arrival.historical(removal)
          guard let publication = verified.publication, publication.deleteIntent?.group == group,
            let at = publication.committedAt else { throw Failure.unavailable(.publicationContext) }
          let intent = try BackendArrivalW8Delete.intent(removal)
          let latest = try await load()
          var state = latest.state
          if let head = state.heads[entry.recordId], head != key { throw Failure.changed }
          state.heads[entry.recordId] = key
          state.bins[group + ":" + key] = Binned(value: value, entry: entry, intent: intent,
            name: try await arrival.authorName(intent.mac) ?? "Unknown author", committedAt: at,
            removal: removal, previousMark: state.marks[entry.recordId])
          try await save(state, expecting: latest, entry: entry)
        }
        try await requireRetained(value, state: try await load().state)
        let selected = try await activate(value, expecting: try await load(), deliberate: true, respectPreviousMark: true)
        restored.append(try await self.entry(selected))
      }
      return .entries(restored)
    }
  }
  private func removeVerified(_ entry: ArrivalEntry, intent: CloudDeleteIntent, generation: ArrivalCounter, committedAt: Int64,
    lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
    var snapshot = try await load()
    let received = Received(entry: entry, intent: intent, generation: generation, committedAt: committedAt)
    guard snapshot.state.arrival?.removals[Self.entryKey(entry)] == received else { throw Failure.verification }
    let receipt = ArrivalPlacementReceipt(recordId: entry.recordId, versionId: entry.versionId,
      rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    if let prior = snapshot.state.received[intent.group + ":" + entry.recordId] {
      guard prior == received else { throw Failure.changed }
      try await finishRemoval(group: intent.group)
      return .receipt(receipt)
    }
    guard snapshot.state.heads[entry.recordId] != nil else { throw Failure.unavailable(.publicationContext) }
    if let head = snapshot.state.heads[entry.recordId], let original = snapshot.state.entries[head],
      snapshot.state.arrival?.authored[head] == nil {
      guard let verified = lock.withLock({ retainedIndexes[head] }) else { throw Failure.unavailable(.publicationContext) }
      _ = try await ensureOriginal(original, index: verified)
      snapshot = try await load()
    }
    guard intent.place == (try BackendArrivalW8Delete.deletionPlace(entry)),
      let key = snapshot.state.heads[entry.recordId], let value = snapshot.state.values[key],
      let original = snapshot.state.entries[key] else { throw Failure.changed }
    // The removal must name this exact retained original, not a newer local edit.
    guard entry.parents.contains(value.identity.versionId) || entry.versionId == value.identity.versionId else { throw Failure.changed }
    try await prepareRemoval([(value, original, intent)], pending: nil, committedAt: committedAt,
      name: try await environment.arrival?.authorName(intent.mac) ?? "Unknown author", expecting: snapshot, received: received)
    try await finishRemoval(group: intent.group)
    return .receipt(receipt)
  }
  public func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) async throws -> CloudBinGroup {
    let snapshot = try await load()
    let entries = try items.map { item -> ArrivalEntry in
      guard let key = snapshot.state.heads[item.id], let entry = snapshot.state.entries[key] else { throw Failure.changed }
      return entry
    }
    return try await delete(items, entries: entries, scope: scope, actor: actor)
  }
  public func bringBack(_ items: [CloudDeleteItem], to destination: CloudBringBackDestination) async throws -> [CloudDeleteItem] {
    var done: [CloudDeleteItem] = []
    for item in items {
      var snapshot = try await load()
      if destination == .cloud, snapshot.state.heads[item.id].flatMap({ snapshot.state.values[$0] }) == nil,
        let kept = snapshot.state.placed[item.id] {
        // Cloud-only purge releases Cloud history, never an app-owned local copy. Re-admit
        // its exact retained identity before authoring a new causal restore revision.
        let originalEntry = try await entry(kept)
        var state = snapshot.state
        state.values[Self.key(kept)] = kept
        state.entries[Self.key(kept)] = originalEntry
        state.heads[item.id] = Self.key(kept)
        try await save(state, expecting: snapshot, entry: originalEntry)
        snapshot = try await load()
      }
      let removed = snapshot.state.bins.values.filter { $0.value.identity.recordId == item.id }
      guard removed.isEmpty || (destination == .cloud && removed.allSatisfy { $0.intent.scope == .cloud }),
        let key = snapshot.state.heads[item.id], let value = snapshot.state.values[key], Self.item(value, state: snapshot.state) == item else { throw Failure.changed }
      _ = try await activate(value, expecting: snapshot, deliberate: destination == .cloud)
      done.append(item)
    }
    return done
  }
  public func notHere() async throws -> [CloudNotHereItem] {
    let state = try await load().state
    return state.marks.values.compactMap { mark in
      let retained = state.heads[mark.place].flatMap { state.values[$0] } ?? state.placed[mark.place]
      guard let value = retained else { return nil }
      return .init(item: Self.item(value, state: state), mark: mark.mark, at: mark.at)
    }
  }
  public func binGroups() async throws -> [CloudBinGroup] {
    let state = try await load().state
    let now = try await environment.serviceTime()
    let rows = state.bins.values.filter { row in
      guard let at = row.committedAt, at <= now else { return false }
      return now - at < CloudBinGroup.retentionMilliseconds
    }
    return Dictionary(grouping: rows, by: { $0.intent.group }).values.compactMap { group in
      guard let first = group.first else { return nil }
      return .init(id: first.intent.group, by: first.intent.by, macName: first.name,
        session: first.intent.session, agent: first.intent.agent, at: first.intent.at,
        items: group.map { Self.item($0.value, state: state) })
    }
  }
  public func putBackGroup(_ group: String) async throws -> [CloudDeleteItem] {
    let snapshot = try await load()
    let now = try await environment.serviceTime()
    let rows = snapshot.state.bins.values.filter { $0.intent.group == group }
    guard !rows.isEmpty, rows.allSatisfy({ row in
      guard let at = row.committedAt, at <= now else { return false }
      return now - at < CloudBinGroup.retentionMilliseconds
    }) else { throw Failure.changed }
    var items: [CloudDeleteItem] = []
    for row in rows {
      _ = try await activate(row.value, expecting: try await load(), deliberate: true, respectPreviousMark: true)
      items.append(Self.item(row.value, state: snapshot.state))
    }
    return items
  }
  public func deleteForGood(_ items: [CloudDeleteItem]) async throws {
    _ = try integration()
    let snapshot = try await load()
    let ids = Set(items.map(\.id))
    guard items.allSatisfy({ $0.kind == "arrival-native-signing" }), ids.count == items.count else { throw Failure.verification }
    var state = snapshot.state
    let candidates = Set(state.bins.values.filter { ids.contains($0.value.identity.recordId) }.flatMap { $0.value.materials.map(\.reference) })
    let keys = state.bins.filter { ids.contains($0.value.value.identity.recordId) }.map(\.key)
    guard !keys.isEmpty else { throw Failure.changed }
    for key in keys {
      guard let row = state.bins.removeValue(forKey: key) else { throw Failure.changed }
      let keptLocal = row.intent.scope == .cloud && state.placed[row.value.identity.recordId].map(Self.key) == Self.key(row.value)
      if !keptLocal {
        state.values.removeValue(forKey: Self.key(row.value))
        state.entries.removeValue(forKey: Self.key(row.value))
      }
      if row.intent.scope == .everywhere, state.placed[row.value.identity.recordId].map(Self.key) == Self.key(row.value) {
        state.placed.removeValue(forKey: row.value.identity.recordId)
      }
      if state.preparedPlacements[row.value.identity.recordId].map(Self.key) == Self.key(row.value) { state.preparedPlacements.removeValue(forKey: row.value.identity.recordId) }
    }
    let used = Set(state.values.values.flatMap(\.materials).map(\.reference) + state.placed.values.flatMap(\.materials).map(\.reference))
    state.passwords = state.passwords.filter { $0.key == state.managedReference || used.contains($0.value.reference) }
    if var extra = state.arrival {
      for (group, var accepted) in extra.accepted where accepted.acknowledged && state.pending[group] == nil {
        accepted.originals.removeAll { ids.contains($0.identity.recordId) }
        extra.accepted[group] = accepted
      }
      state.arrival = extra
    }
    let protected = try Self.referencedRaw(state)
    var extra = state.arrival ?? ArrivalState()
    extra.releases.formUnion(candidates.subtracting(protected))
    state.arrival = extra
    try await save(state, expecting: snapshot)
    try await collectReleased()
  }
  private static func referencedRaw(_ state: State) throws -> Set<String> {
    let values = Array(state.values.values) + Array(state.placed.values) + Array(state.preparedPlacements.values)
      + state.bins.values.map(\.value)
    var references = Set(values.flatMap(\.materials).map(\.reference) + state.passwords.values.map(\.reference))
    for accepted in state.arrival?.accepted.values ?? Dictionary<String, Acceptance>().values {
      references.formUnion(accepted.originals.flatMap(\.materials).map(\.reference))
    }
    for catalog in state.arrival?.catalogs.values ?? Dictionary<String, Catalog>().values {
      for entry in catalog.entries where entry.removed == nil {
        if let value = try Self.catalogValue(entry) { references.formUnion(value.materials.map(\.reference)) }
      }
    }
    return references
  }
  private func collectReleased() async throws {
    let snapshot = try await load()
    guard let queued = snapshot.state.arrival?.releases, !queued.isEmpty else { return }
    let arrival = try integration()
    let releasing = queued.subtracting(try Self.referencedRaw(snapshot.state))
    if !releasing.isEmpty { try await arrival.release(releasing) }
    let current = try await load()
    var state = current.state
    state.arrival?.releases.subtract(queued)
    try await save(state, expecting: current)
  }

  public func canDeleteEverywhere() async -> Bool {
    do {
      _ = try await load()
      return true
    } catch { return false }
  }

  private func delete(_ items: [CloudDeleteItem], entries: [ArrivalEntry], scope: CloudDeleteScope,
    actor: CloudDeleteActor) async throws -> CloudBinGroup {
    _ = try integration()
    guard actor.at > 0, actor.mac.lowercased() == environment.device.lowercased(), UUID(uuidString: actor.group) != nil,
      actor.by != .ai || actor.session?.isEmpty == false,
      entries.count == items.count, !items.isEmpty else { throw Failure.verification }
    let snapshot = try await load()
    var removals: [(Value, ArrivalEntry, CloudDeleteIntent)] = []
    for (item, entry) in zip(items, entries) {
      let key = entry.recordId + ":" + entry.versionId
      guard let value = snapshot.state.values[key], Self.item(value, state: snapshot.state) == item,
        snapshot.state.heads[item.id] == key, let stored = snapshot.state.entries[key],
        Self.sameLogicalEntry(stored, entry) else { throw Failure.changed }
      removals.append((value, entry, actor.intent(place: try BackendArrivalW8Delete.deletionPlace(entry), scope: scope)))
    }
    let intent = actor.intent(place: removals[0].2.place, scope: scope)
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: intent)
    try pending.validate()
    try await prepareRemoval(removals, pending: pending, committedAt: nil, name: actor.macName, expecting: snapshot)
    return .init(id: actor.group, by: actor.by, macName: actor.macName,
      session: actor.session, agent: actor.agent, at: actor.at, items: items)
  }

  private func prepareRemoval(_ removals: [(Value, ArrivalEntry, CloudDeleteIntent)],
    pending: BackendArrivalW8Delete.PendingPublication?, committedAt: Int64?, name: String,
    expecting snapshot: Snapshot, received: Received? = nil) async throws {
    guard let group = removals.first?.2.group, removals.allSatisfy({ $0.2.group == group }) else { throw Failure.verification }
    var state = snapshot.state
    for (value, entry, intent) in removals {
      state.bins[group + ":" + Self.key(value)] = Binned(value: value, entry: entry,
        intent: intent, name: name, committedAt: committedAt,
        removal: pending?.entries.first(where: { $0.recordId == entry.recordId })
          ?? (received?.entry.recordId == entry.recordId ? received?.entry : nil),
        previousMark: state.marks[value.identity.recordId])
    }
    if let pending { state.pending[group] = pending }
    if let received { state.received[group + ":" + received.entry.recordId] = received }
    state.unsettled.insert(group)
    try await save(state, expecting: snapshot, authorizing: removals.map { $0.1 })
  }

  private func finishRemoval(group: String, acceptedAt: Int64? = nil) async throws {
    let snapshot = try await load()
    guard snapshot.state.unsettled.contains(group) else { return }
    let rows = snapshot.state.bins.values.filter { $0.intent.group == group }
    let acceptance = acceptedAt ?? snapshot.state.arrival?.accepted[group]?.receipt.committedAt
    guard rows.allSatisfy({ $0.committedAt != nil || acceptance != nil }) else { throw Failure.unavailable(.publicationContext) }
    guard !rows.isEmpty else { throw Failure.changed }
    if rows.contains(where: { snapshot.state.heads[$0.value.identity.recordId] != Self.key($0.value) }) {
      var state = snapshot.state
      Self.supersedeChangedHeads(&state)
      guard state.arrival?.superseded[group] != nil else { throw Failure.changed }
      try await save(state, expecting: snapshot)
      return
    }
    var bytes: [String: Data] = [:]
    var signing: [String: @Sendable () throws -> Void] = [:]
    for row in rows where row.intent.scope == .everywhere && snapshot.state.placed[row.value.identity.recordId] != nil {
      switch row.value {
      case .provisioning(let record): bytes[Self.key(row.value)] = try await environment.open(record.key.sealed)
      case .signing(let record):
        guard let owner = lock.withLock({ self.owner }) else { throw Failure.unavailable(.encryptedKeeper) }
        signing[Self.key(row.value)] = try await owner.removal(record)
      case .file, .logical: throw Failure.verification
      }
    }
    var state = snapshot.state
    if let acceptance {
      for (key, var row) in state.bins where row.intent.group == group {
        row.committedAt = acceptance
        state.bins[key] = row
      }
    }
    for row in rows {
      if let previous = row.previousMark, previous.mark == .notOnThisMac { state.marks[row.value.identity.recordId] = previous }
      else {
        state.marks[row.value.identity.recordId] = .init(place: row.value.identity.recordId,
          mark: row.intent.scope == .cloud ? .onlyOnThisMac : .notOnThisMac, at: row.intent.at)
      }
    }
    state.unsettled.remove(group)
    let paths = environment.paths
    let disk = try BackendArrivalB4SigningDisk(paths: paths)
    let material = bytes
    let nativeRemovals = signing
    try await save(state, expecting: snapshot, authorizing: rows.map(\.entry), mutation: {
      for row in rows where row.intent.scope == .everywhere && snapshot.state.placed[row.value.identity.recordId] != nil {
        guard snapshot.state.heads[row.value.identity.recordId] == Self.key(row.value) else { throw Failure.changed }
        if let remove = nativeRemovals[Self.key(row.value)] { try remove() }
        else if let bytes = material[Self.key(row.value)] { try disk.removeExact(bytes, at: paths.project(Self.arrivalManagedPath(row.value))) }
        else { throw Failure.verification }
      }
    })
    await environment.changed()
  }
  private func recoverPrepared() async throws {
    let snapshot = try await load()
    for group in snapshot.state.unsettled.sorted() {
      let rows = snapshot.state.bins.values.filter { $0.intent.group == group }
      if rows.allSatisfy({ $0.committedAt != nil }) || snapshot.state.arrival?.accepted[group] != nil {
        try await finishRemoval(group: group)
      }
    }
    for key in (try await load().state.arrival?.authoredPending.sorted() ?? []) {
      let current = try await load()
      if let value = current.state.values[key], let entry = current.state.entries[key], current.state.heads[value.identity.recordId] == key {
        try await registerAuthored(value, entry: entry)
      }
    }
    try await collectReleased()
  }

  @discardableResult
  private func activate(_ value: Value, expecting snapshot: Snapshot, deliberate: Bool,
    respectPreviousMark: Bool = false) async throws -> Value {
    if deliberate { _ = try integration() }
    guard let owner = lock.withLock({ self.owner }) else { throw Failure.unavailable(.encryptedKeeper) }
    guard snapshot.state.values[Self.key(value)] == value else { throw Failure.changed }
    if respectPreviousMark, snapshot.state.heads[value.identity.recordId] != Self.key(value) { throw Failure.changed }
    let removed = snapshot.state.bins.values.filter { $0.value.identity.recordId == value.identity.recordId }
    var previousMark = respectPreviousMark ? removed.compactMap(\.previousMark).first(where: { $0.mark == .notOnThisMac }) : nil
    if respectPreviousMark, previousMark == nil, snapshot.state.placed[value.identity.recordId] != nil,
      removed.contains(where: { $0.intent.scope == .cloud }) {
      let check = try await owner.arrivalPresenceCheck(value)
      guard let present = try check() else { throw Failure.unavailable(.localDisposition) }
      if !present {
        let at = try await environment.serviceTime()
        guard at > 0 else { throw Failure.unavailable(.localDisposition) }
        previousMark = .init(place: value.identity.recordId, mark: .notOnThisMac, at: at)
      }
    }
    let enabled = try environment.enabled()
    let suppressLocal = respectPreviousMark && (previousMark != nil || !enabled)
    if !suppressLocal {
      let result = try await Self.$activating.withValue(Self.key(value)) { () async throws -> BackendArrivalSigning.Placement in
      switch value {
      case .signing(let record): return await BackendArrivalSigning.importIdentity(record, ports: await owner.signingPorts().place)
      case .provisioning(let record):
        let results = await BackendArrivalProvisioning.place([record], ports: await owner.provisioningPorts().place)
        guard let placed = results.first else { throw Failure.verification }
        return placed
      case .file, .logical: throw Failure.verification
      }
      }
      guard result.outcome == .applied || result.outcome == .alreadyPresent else { throw Failure.verification }
    }
    let current = try await load()
    guard current.state.heads[value.identity.recordId] == snapshot.state.heads[value.identity.recordId],
      current.state.marks[value.identity.recordId] == snapshot.state.marks[value.identity.recordId] else { throw Failure.changed }
    var state = current.state
    let selected: Value
    if deliberate {
      let at = try await environment.serviceTime()
      guard at > 0 else { throw Failure.unavailable(.publicationContext) }
      var parents = [value.identity.versionId]
      if let head = state.heads[value.identity.recordId], let previous = state.values[head] { parents.append(previous.identity.versionId) }
      parents += state.bins.values.filter { $0.value.identity.recordId == value.identity.recordId }.compactMap { $0.removal?.versionId }
      let identity = Keys.Identity(recordId: value.identity.recordId, versionId: UUID().uuidString.lowercased(),
        parents: Array(Set(parents)).sorted(), originDeviceId: environment.device, modifiedAt: at)
      selected = try Self.revision(value, identity: identity)
      let key = Self.key(selected)
      state.values[key] = selected
      state.entries[key] = try await entry(selected)
      var extra = state.arrival ?? ArrivalState()
      var display = extra.presentation[Self.key(value)] ?? Presentation()
      display.author = try await environment.arrival?.authorName(environment.device) ?? environment.deviceName
      extra.presentation[key] = display
      extra.authoredPending.insert(key)
      state.arrival = extra
      state.replacedAt[Self.key(value)] = at
      if let previous = state.heads[value.identity.recordId] { state.replacedAt[previous] = at }
    } else { selected = value }
    state.heads[value.identity.recordId] = Self.key(selected)
    if !suppressLocal { state.placed[value.identity.recordId] = selected }
    let originalKey: String
    if case .signing(let record) = selected { originalKey = Self.originalKey(record.candidate) }
    else { originalKey = try Self.fileKey(selected.file) }
    state.originals[originalKey] = Original(materialHash: selected.materials.first?.rawSha256 ?? "", identity: selected.identity)
    if let previousMark { state.marks[value.identity.recordId] = previousMark }
    else { state.marks.removeValue(forKey: value.identity.recordId) }
    state.bins = state.bins.filter { $0.value.value.identity.recordId != value.identity.recordId }
    if suppressLocal { try await save(state, expecting: current) }
    else {
      let verify = try await owner.arrivalVerification(value)
      try await save(state, expecting: current, mutation: verify)
    }
    if deliberate, let authored = state.entries[Self.key(selected)] {
      try await registerAuthored(selected, entry: authored)
    }
    await environment.changed()
    return selected
  }

  private static func revision(_ value: Value, identity: Keys.Identity) throws -> Value {
    switch value {
    case .signing(let record):
      return .signing(.init(identity: identity, file: record.file, kind: record.kind, sealed: record.sealed,
        password: record.password, certificateSha256: record.certificateSha256,
        certificateSha1: record.certificateSha1, keyEpoch: record.keyEpoch))
    case .provisioning(let record):
      return .provisioning(.init(key: .init(identity: identity, location: record.key.location,
        sealed: record.key.sealed, keyEpoch: record.key.keyEpoch)))
    case .file, .logical: throw Failure.verification
    }
  }
}

/// A bounded view of W3's existing canonical Package, not another content format or raw store.
/// Base64 ranges align to three raw bytes so arbitrary retries reproduce the same JSON bytes.
struct BackendArrivalB4PackageRanges: Sendable {
  typealias Value = BackendArrivalW3Keys.Value
  typealias Material = BackendArrivalKeys.Sealed
  enum Segment: Sendable {
    case literal(Data)
    case material(Material, Int64)
    var count: Int64 {
      switch self {
      case .literal(let bytes): Int64(bytes.count)
      case .material(_, let count): count
      }
    }
  }
  let value: Value
  let segments: [Segment]
  let count: Int64
  let materialRead: @Sendable (Material, Int64, Int) async throws -> Data

  init(value: Value, read: @escaping @Sendable (Material, Int64, Int) async throws -> Data) throws {
    try value.validate()
    self.value = value
    materialRead = read
    var segments: [Segment] = [.literal(Data("{\"materials\":[".utf8))]
    for (offset, material) in value.materials.enumerated() {
      try BackendArrivalSigning.validateSealed(material)
      if offset > 0 { segments.append(.literal(Data([44]))) }
      segments.append(.literal(Data("{\"bytes\":\"".utf8)))
      let groups = material.rawBytes / 3
      let encoded = groups.multipliedReportingOverflow(by: 4)
      let tail: Int64 = material.rawBytes % 3 == 0 ? 0 : material.rawBytes % 3 + 1
      let total = encoded.partialValue.addingReportingOverflow(tail)
      guard !encoded.overflow, !total.overflow else { throw ArrivalFailure.invalidLayout }
      segments.append(.material(material, total.partialValue))
      segments.append(.literal(Data("\",\"sealed\":".utf8) + (try CloudWire.canonical(material)) + Data([125])))
    }
    segments.append(.literal(Data("],\"value\":".utf8) + (try CloudWire.canonical(value)) + Data([125])))
    var count: Int64 = 0
    for segment in segments {
      let sum = count.addingReportingOverflow(segment.count)
      guard !sum.overflow else { throw ArrivalFailure.invalidLayout }
      count = sum.partialValue
    }
    self.segments = segments
    self.count = count
  }

  func read(offset: Int64, maximumBytes: Int) async throws -> Data {
    guard offset >= 0, offset <= count, maximumBytes > 0,
      maximumBytes <= CloudArrivalBundle.readBufferBytes else { throw ArrivalFailure.invalidLayout }
    var result = Data()
    var start: Int64 = 0
    for segment in segments {
      defer { start += segment.count }
      if start + segment.count <= offset + Int64(result.count) { continue }
      let position = offset + Int64(result.count) - start
      guard position >= 0 else { throw ArrivalFailure.invalidLayout }
      let wanted = Int(min(Int64(maximumBytes - result.count), segment.count - position))
      guard wanted > 0 else { continue }
      switch segment {
      case .literal(let bytes): result.append(bytes.subdata(in: Int(position)..<(Int(position) + wanted)))
      case .material(let material, _):
        let rawStart = position / 4 * 3
        let characterOffset = Int(position % 4)
        let rawCount = Int(min(material.rawBytes - rawStart, Int64((characterOffset + wanted + 3) / 4) * 3))
        let raw = try await materialRead(material, rawStart, rawCount)
        guard raw.count == rawCount else { throw ArrivalFailure.checksumMismatch }
        let encoded = Data(CloudSecretsCrypto.encode(raw).utf8)
        guard encoded.count >= characterOffset + wanted else { throw ArrivalFailure.checksumMismatch }
        result.append(encoded.subdata(in: characterOffset..<(characterOffset + wanted)))
      }
      if result.count == maximumBytes { break }
    }
    return result
  }

  func entry() async throws -> ArrivalEntry {
    // Independently hash every raw material before adopting its descriptor. A matching Package
    // digest alone is insufficient if an injected range reader substituted different raw bytes.
    for material in value.materials {
      var digest = SHA256()
      var offset: Int64 = 0
      while offset < material.rawBytes {
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), material.rawBytes - offset))
        let bytes = try await materialRead(material, offset, maximum)
        guard bytes.count == maximum else { throw ArrivalFailure.checksumMismatch }
        digest.update(data: bytes)
        offset += Int64(bytes.count)
      }
      guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == material.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    }
    var digest = SHA256()
    var offset: Int64 = 0
    while offset < count {
      let bytes = try await read(offset: offset, maximumBytes: CloudArrivalBundle.readBufferBytes)
      guard !bytes.isEmpty else { throw ArrivalFailure.invalidLayout }
      digest.update(data: bytes)
      offset += Int64(bytes.count)
    }
    let identity = value.identity
    let entry = ArrivalEntry(kind: "keys", recordId: identity.recordId,
      projectId: value.file.projectId, rootId: value.file.rootId, versionId: identity.versionId,
      parents: identity.parents, originDeviceId: identity.originDeviceId, modifiedAt: identity.modifiedAt,
      storageClass: .secrets, keyEpoch: value.epoch, platforms: [.macos, .windows, .ios, .android, .web],
      path: value.file, payloadType: "td-arrival-keys-1", payload: try value.metadata(),
      rawBytes: try ArrivalCounter(count), rawSha256: digest.finalize().map { String(format: "%02x", $0) }.joined(), slices: [])
    try entry.validate()
    return entry
  }
}
