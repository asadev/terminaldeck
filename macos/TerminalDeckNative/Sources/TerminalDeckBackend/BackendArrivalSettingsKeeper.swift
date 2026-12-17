import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// The AGS owner supplies this handoff from the file that owns its encrypted
/// state and account binding. There is no global lookup or fallback store.
public protocol BackendArrivalSettingsCustodyProviding: Actor {
  func arrivalSettingsCustody(lifetime: CloudArrivalWriteLifetime) throws -> BackendArrivalSettingsKeeper.Access
  /// Persist the real pending/original intent before invoking write. Supply the
  /// real encrypted retention callback, settle metadata/readback before return,
  /// and recover an interrupted physical write on reopen. Every metadata commit
  /// rechecks authority and the original grant. There is no no-op default.
  func arrivalAssetTransaction(_ placement: BackendArrivalAISettings.AssetPlacement,
    original: BackendArrivalAISettings.OwnedOriginal, authority: BackendArrivalW4AI.Authority,
    grant: BackendArrivalB10Scope?,
    write: @escaping @Sendable (BackendArrivalSettingsKeeper.AssetRetention) async throws -> BackendArrivalAISettings.AssetReadBack
  ) async throws -> BackendArrivalAISettings.AssetReadBack
}

public enum BackendArrivalSettingsKeeper {
  public enum Failure: Error, Equatable, Sendable {
    case ownerUnavailable, wrongOwner, incompleteInventory, changed, invalidOriginal, manualVersionUnavailable
  }

  public struct Current: Sendable {
    public let original: BackendArrivalAISettings.OwnedOriginal
    public let pinned: ArrivalPinnedRangeStage.Original
    public let name: String
    public let place: String?
    public let publication: ArrivalVerifiedIndex?
    public init(original: BackendArrivalAISettings.OwnedOriginal, pinned: ArrivalPinnedRangeStage.Original,
      name: String, place: String? = nil, publication: ArrivalVerifiedIndex? = nil) {
      self.original = original; self.pinned = pinned; self.name = name; self.place = place; self.publication = publication
    }
  }

  public struct Inventory: Sendable {
    public let current: [Current]
    public let complete: Bool
    public init(current: [Current], complete: Bool) { self.current = current; self.complete = complete }
  }

  public struct AssetRetention: Sendable {
    private let operation: @Sendable () async throws -> Void
    public init(_ operation: @escaping @Sendable () async throws -> Void) { self.operation = operation }
    public func retain() async throws { try await operation() }
  }

  /// Retained ports of the SAME activated AGS owner. The encrypted owner supplies
  /// its durable current map; neither this adapter nor a file scan invents one.
  public struct Access: Sendable {
    let settings: BackendAGSStore
    let subject: String
    let lifetime: CloudArrivalWriteLifetime
    let authority: BackendArrivalW4AI.Authority
    let content: BackendArrivalOriginalContent?
    let inventory: @Sendable () async throws -> Inventory
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data

    public init(settings: BackendAGSStore, subject: String, content: BackendArrivalOriginalContent,
      lifetime: CloudArrivalWriteLifetime, authority: BackendArrivalW4AI.Authority,
      inventory: @escaping @Sendable () async throws -> Inventory) throws {
      try CloudArrivalWire.uuid(subject)
      guard authority.subject == subject, authority.lifetime === lifetime else { throw Failure.wrongOwner }
      self.settings = settings; self.subject = subject; self.content = content
      self.lifetime = lifetime; self.authority = authority; self.inventory = inventory
      self.read = { original, offset, count in try await content.read(original, offset: offset, maximumBytes: count) }
    }

    // Tests inject ranges from a real scratch stage, without creating an Engine
    // or registering a substitute production content supplier.
    init(settings: BackendAGSStore, subject: String, lifetime: CloudArrivalWriteLifetime, authority: BackendArrivalW4AI.Authority,
      inventory: @escaping @Sendable () async throws -> Inventory,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data) throws {
      try CloudArrivalWire.uuid(subject)
      guard authority.subject == subject, authority.lifetime === lifetime else { throw Failure.wrongOwner }
      self.settings = settings; self.subject = subject; self.content = nil
      self.lifetime = lifetime; self.authority = authority; self.inventory = inventory; self.read = read
    }

    func check() throws { try authority.checkSynchronous() }
  }

  public static func manual(settings: BackendAGSStore, content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalComposition.ManualAccess {
    let access = try await access(settings: settings, lifetime: lifetime)
    guard access.content === content else { throw Failure.wrongOwner }
    _ = try await settings.currentRevision()
    try access.check()
    return manual(access)
  }

  static func access(settings: BackendAGSStore, lifetime: CloudArrivalWriteLifetime) async throws -> Access {
    try lifetime.check()
    guard let owner = settings as? any BackendArrivalSettingsCustodyProviding else { throw Failure.ownerUnavailable }
    let access = try await owner.arrivalSettingsCustody(lifetime: lifetime)
    guard access.settings === settings, access.lifetime === lifetime else { throw Failure.wrongOwner }
    try access.check()
    return access
  }

  static func manual(_ access: Access) -> BackendArrivalComposition.ManualAccess {
    .init(owners: {
      try access.check()
      // Settings have no shipped delete button. Do not create a new Bin owner
      // or expose retained settings versions through a newly added tool.
      return [:]
    }, contents: {
      let current = try await checkedInventory(access)
      let rows = try current.map { item in
        guard let name = BackendCloudContentsWords.plain(item.name),
          item.place == nil || BackendCloudContentsWords.plain(item.place) != nil else { throw Failure.invalidOriginal }
        let record = item.original.record, entry = item.original.entry
        var row = BackendCloudContents.Item(id: manualID(record.recordId), kind: .settings, name: name,
          place: item.place, changedBy: BackendCloudContentsWords.unknownDevice, changedAt: entry.modifiedAt,
          presence: [], onDevices: [], history: [], bytes: record.rawBytes, entries: nil, note: nil,
          isText: record.format != .asset)
        row.canOpen = record.format != .asset
        // First admission is durable locally before the service has accepted it.
        // Only the receiver's authenticated membership can claim Cloud presence.
        row.standing = item.publication == nil ? .notSent : .inCloud
        return row
      }
      try access.check()
      return rows
    }, open: { id, version in
      // Reject versions before inventory or range access, including an empty id.
      guard version == nil else { throw Failure.manualVersionUnavailable }
      let current = try await checkedInventory(access)
      guard let item = current.first(where: { manualID($0.original.record.recordId) == id }) else { return nil }
      guard item.original.record.format != .asset else { return nil }
      let bytes = try await readCurrent(item, access: access)
      let record = try CloudWire.decode(BackendArrivalAISettings.Record.self, from: bytes, maximumBytes: bytes.count)
      guard record == item.original.record else { throw Failure.invalidOriginal }
      // Raw originals and static credentials remain in protected custody. The
      // existing ordinary file-manager port opens only the portable projection.
      try access.check()
      return record.document
    }, useVersion: { _, _ in throw Failure.manualVersionUnavailable })
  }

  private static func manualID(_ recordID: String) -> String { "arrival-ai-settings|" + recordID }

  private static func checkedInventory(_ access: Access) async throws -> [Current] {
    try access.check()
    let inventory = try await access.inventory()
    try access.check()
    guard inventory.complete else { throw Failure.incompleteInventory }
    let ids = inventory.current.map { $0.original.record.recordId }
    guard Set(ids).count == ids.count else { throw Failure.invalidOriginal }
    for current in inventory.current {
      try validate(current)
      if let published = current.publication {
        guard published.isForAccount(access.subject), published.scanComplete,
          published.entries.contains(current.original.entry), let publication = published.publication,
          let committedAt = publication.committedAt, committedAt > 0 else { throw Failure.invalidOriginal }
      }
      let retained = try await access.settings.arrivalOriginal(subject: access.subject, recordID: current.original.record.recordId)
      try access.check()
      guard retained == current.original else { throw Failure.changed }
    }
    return inventory.current
  }

  private static func validate(_ current: Current) throws {
    let original = current.original, entry = original.entry, pinned = current.pinned
    try BackendArrivalAISettings.validate(original.record)
    try entry.validate()
    guard entry.kind == "ai-settings", entry.removed == nil,
      entry.recordId == original.record.recordId,
      original.contentOriginal == pinned,
      pinned.rawBytes == entry.rawBytes.value, pinned.rawSha256 == entry.rawSha256,
      pinned.storageClass == entry.storageClass, pinned.keyEpoch == entry.keyEpoch else { throw Failure.invalidOriginal }
    let payload = try CloudWire.canonical(original.record)
    guard payload.count == entry.rawBytes.value, CloudSecretsCrypto.hash(payload) == entry.rawSha256 else {
      throw Failure.invalidOriginal
    }
  }

  private static func readCurrent(_ current: Current, access: Access) async throws -> Data {
    var bytes = Data(), offset: Int64 = 0, hash = SHA256()
    let total = current.pinned.rawBytes
    while offset < total {
      try access.check()
      let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), total - offset))
      let part = try await access.read(current.pinned, offset, count)
      try access.check()
      guard !part.isEmpty, part.count <= count else { throw Failure.invalidOriginal }
      bytes.append(part); hash.update(data: part); offset += Int64(part.count)
    }
    guard digest(hash) == current.pinned.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    // An await while reading must not expose an old selection as current.
    let retained = try await access.settings.arrivalOriginal(subject: access.subject, recordID: current.original.record.recordId)
    try access.check()
    guard retained == current.original else { throw Failure.changed }
    return bytes
  }

  /// Only a pinned range is read; descriptor values are never a readback result.
  /// The real file owner reserves before staging, and retains the replaced
  /// original through its existing encrypted custody before the final rename.
  public static func placeAsset(_ placement: BackendArrivalAISettings.AssetPlacement,
    owned: BackendArrivalAISettings.OwnedOriginal,
    settings: BackendAGSStore, content: BackendArrivalOriginalContent, secrets: BackendArrivalB3SecretAccess,
    files: BackendArrivalB1FileAuthority,
    sourceId: String, authority: BackendArrivalW4AI.Authority, paths: BackendArrivalPaths,
    grant: BackendArrivalB10Scope? = nil
  ) async throws -> BackendArrivalAISettings.AssetReadBack {
    try await authority.check()
    if let grant {
      guard grant.subject == authority.subject else { throw Failure.wrongOwner }
      try grant.withCurrentGrant {}
    }
    if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== authority.lifetime { throw Failure.wrongOwner }
    guard let owner = settings as? any BackendArrivalSettingsCustodyProviding else { throw Failure.ownerUnavailable }
    guard owned.record == placement.record, let asset = owned.assetOriginal,
      asset.reference == placement.secretRef else { throw Failure.invalidOriginal }
    let material = try await secrets.material(reference: asset.reference)
    guard material.reference == asset.reference, material.rawBytes == asset.pinned.rawBytes,
      material.rawSha256 == asset.pinned.rawSha256 else { throw Failure.invalidOriginal }
    try await authority.check()
    if let grant { try grant.withCurrentGrant {} }
    return try await owner.arrivalAssetTransaction(placement, original: owned, authority: authority, grant: grant) { retention in
      try await placeAsset(placement, entry: owned.entry, original: asset.pinned, files: files, sourceId: sourceId,
        authority: authority, paths: paths, grant: grant, retainReplaced: { try await retention.retain() },
        read: { original, offset, count in try await content.read(original, offset: offset, maximumBytes: count) })
    }
  }

  static func placeAsset(_ placement: BackendArrivalAISettings.AssetPlacement,
    entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    files: BackendArrivalB1FileAuthority, sourceId: String, authority: BackendArrivalW4AI.Authority,
    paths: BackendArrivalPaths, grant: BackendArrivalB10Scope? = nil,
    retainReplaced: @escaping @Sendable () async throws -> Void,
    read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
  ) async throws -> BackendArrivalAISettings.AssetReadBack {
    try await authority.check()
    if let grant {
      guard grant.subject == authority.subject else { throw Failure.wrongOwner }
      try grant.withCurrentGrant {}
    }
    if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== authority.lifetime { throw Failure.wrongOwner }
    try BackendArrivalAISettings.validate(placement.record)
    try entry.validate()
    guard placement.record.format == .asset, entry.kind == "ai-settings", entry.removed == nil,
      entry.recordId == placement.record.recordId, let file = placement.record.files.first,
      entry.path == file,
      try paths.project(file) == placement.destination,
      original.rawBytes == placement.record.rawBytes, original.rawSha256 == placement.record.rawSha256,
      placement.mode == (placement.record.executable ? 0o700 : 0o600),
      original.storageClass == .secrets, original.keyEpoch > 0 else { throw Failure.invalidOriginal }
    let destination = URL(fileURLWithPath: placement.destination)
    let expected = placement.expectedRevision
    return try await withAssetReservation(files: files, sourceId: sourceId, entry: entry,
      destination: destination, expected: expected, authority: authority, grant: grant) { final in
      // Do not read retention/history or source material before the real file
      // owner and original caller have checked the current target.
      try final {}
      if expected != nil { try await retainReplaced() }
      let temporary = destination.deletingLastPathComponent().appendingPathComponent(".arrival-settings-" + UUID().uuidString)
      var fd: Int32 = -1
      try final {
        guard try paths.project(file) == destination.path else { throw Failure.wrongOwner }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        fd = Darwin.open(temporary.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
      }
      defer { if fd >= 0 { Darwin.close(fd) }; Darwin.unlink(temporary.path) }
      var offset: Int64 = 0
      while offset < original.rawBytes {
        if let grant { try grant.withCurrentGrant { try authority.checkSynchronous() } }
        else { try authority.checkSynchronous() }
        let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), original.rawBytes - offset))
        let part = try await read(original, offset, count)
        if let grant { try grant.withCurrentGrant { try authority.checkSynchronous() } }
        else { try authority.checkSynchronous() }
        guard !part.isEmpty, part.count <= count else { throw Failure.invalidOriginal }
        try write(part, descriptor: fd)
        offset += Int64(part.count)
      }
      guard fsync(fd) == 0 else { throw ArrivalReceiveFailure.diskIO }
      let staged = try inspectAsset(temporary)
      guard staged.rawBytes == original.rawBytes, staged.rawSha256 == original.rawSha256 else {
        throw ArrivalFailure.checksumMismatch
      }
      try final {
        guard try paths.project(file) == destination.path else { throw Failure.wrongOwner }
        guard fchmod(fd, mode_t(placement.mode)) == 0, fsync(fd) == 0,
          rename(temporary.path, destination.path) == 0 else { throw ArrivalReceiveFailure.diskIO }
        let parent = Darwin.open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw ArrivalReceiveFailure.diskIO }
        defer { Darwin.close(parent) }
        guard fsync(parent) == 0 else { throw ArrivalReceiveFailure.diskIO }
      }
      let back = try inspectAsset(destination)
      guard back.rawBytes == original.rawBytes, back.rawSha256 == original.rawSha256, back.mode == placement.mode else {
        throw ArrivalFailure.checksumMismatch
      }
      return back
    }
  }

  private typealias Final = (() throws -> Void) throws -> Void
  private static func withAssetReservation<T: Sendable>(files: BackendArrivalB1FileAuthority,
    sourceId: String, entry: ArrivalEntry, destination: URL, expected: String?,
    authority: BackendArrivalW4AI.Authority, grant: BackendArrivalB10Scope?,
    operation: (Final) async throws -> T) async throws -> T {
    try await authority.check()
    guard grant == nil || grant?.subject == authority.subject else { throw Failure.wrongOwner }
    if let grant { try grant.withCurrentGrant {} }
    let keys = BackendArrivalW3Keys.mutationAuthority
    if let keys, keys.account !== authority.lifetime { throw Failure.wrongOwner }
    let reservation = try await files.reserveArrivalOwner(sourceId: sourceId, entry: entry, lifetime: authority.lifetime)
    do {
      let final: Final = { work in
        try reservation.withCommit {
          try BackendArrivalAISettings.withFileAttachments(authority: authority, keys: keys, grant: grant) {
            guard try assetRevision(destination) == expected else { throw Failure.changed }
            try work()
          }
        }
      }
      let result = try await operation(final)
      if let grant { try grant.withCurrentGrant { try authority.checkSynchronous() } }
      else { try authority.checkSynchronous() }
      await reservation.release()
      return result
    } catch {
      await reservation.release()
      throw error
    }
  }

  public static func readAsset(_ placement: BackendArrivalAISettings.AssetPlacement,
    paths: BackendArrivalPaths, withCapture: @Sendable (String, () throws -> Void) throws -> Void
  ) throws -> BackendArrivalAISettings.AssetReadBack {
    var result: BackendArrivalAISettings.AssetReadBack?
    try withCapture(placement.record.recordId) {
      guard let file = placement.record.files.first, try paths.project(file) == placement.destination else { throw Failure.wrongOwner }
      result = try inspectAsset(URL(fileURLWithPath: placement.destination))
    }
    guard let result else { throw Failure.ownerUnavailable }
    return result
  }

  private static func assetRevision(_ file: URL) throws -> String? {
    var info = stat()
    if lstat(file.path, &info) != 0 {
      if errno == ENOENT { return nil }
      throw ArrivalReceiveFailure.diskIO
    }
    return try inspectAsset(file).rawSha256
  }

  static func inspectAsset(_ file: URL) throws -> BackendArrivalAISettings.AssetReadBack {
    let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
    defer { Darwin.close(fd) }
    var before = stat()
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else {
      throw ArrivalReceiveFailure.unsafePath
    }
    var hash = SHA256(), total: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: CloudArrivalBundle.readBufferBytes)
    while true {
      try Task.checkCancellation()
      let count = Darwin.read(fd, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalReceiveFailure.diskIO }
      if count == 0 { break }
      let sum = total.addingReportingOverflow(Int64(count))
      guard !sum.overflow else { throw Failure.invalidOriginal }
      total = sum.partialValue; hash.update(data: Data(buffer.prefix(count)))
    }
    var after = stat()
    guard fstat(fd, &after) == 0, total == before.st_size,
      before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
      before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
      throw Failure.changed
    }
    return .init(rawBytes: total, rawSha256: digest(hash), mode: UInt16(after.st_mode & 0o777))
  }

  private static func write(_ bytes: Data, descriptor: Int32) throws {
    try bytes.withUnsafeBytes { raw in
      var offset = 0
      while offset < raw.count {
        let count = Darwin.write(descriptor, raw.baseAddress?.advanced(by: offset), raw.count - offset)
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw ArrivalReceiveFailure.diskIO }
        offset += count
      }
    }
  }

  private static func digest(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}
