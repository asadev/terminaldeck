import Darwin
import Foundation
import TerminalDeckNativeCore

/// Range and file-boundary glue only. Originals, encrypted stages, metadata and reference
/// counts remain in the account engine and the actual browser file/keeper owners.
public enum BackendArrivalBrowserFileCustody {
  public enum Failure: Error, Equatable, Sendable {
    case unsupportedEntry, originalMismatch, staleSource, missingHandoff, handoffMismatch
    case invalidRange, incompleteRange, missingReadback, invalidReceipt, cleanupRequired
  }

  public typealias Read = @Sendable (Int64, Int) async throws -> Data

  /// The real owner stages through its protected custody and returns its final synchronous
  /// file/metadata/keeper transaction. No default supplier can create a pretend capability.
  public typealias Prepare = @Sendable (Read) async throws -> Prepared

  public struct Prepared: Sendable {
    /// Invoke readback after writing the inert file and before committing metadata/keeper refs.
    /// The owner retains replaced material FIRST and rolls back/replays on callback failure.
    /// Its journal must survive a crash between this commit and source registration/accept.
    public let commit: @Sendable (() throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt
    /// Settle this exact original's pending receipt after common source registration succeeds.
    /// Do not release shared, current, version, Bin or other pending material references.
    public let accept: @Sendable (ArrivalPlacementReceipt) throws -> Void
    /// Only uncommitted, private owner work. A possibly committed transaction is recovered
    /// by its actual owner; this adapter never discards the only replay material.
    public let abandon: @Sendable () async throws -> Void

    public init(commit: @escaping @Sendable (() throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt,
      accept: @escaping @Sendable (ArrivalPlacementReceipt) throws -> Void,
      abandon: @escaping @Sendable () async throws -> Void) {
      self.commit = commit
      self.accept = accept
      self.abandon = abandon
    }
  }

  private struct Handoff: Sendable {
    let entry: ArrivalEntry
    let original: ArrivalPinnedRangeStage.Original
    let destination: URL
    let files: BackendArrivalB1FileAuthority
    let stage: ArrivalPinnedRangeStage
    let lifetime: CloudArrivalWriteLifetime
    let stageId: String
    let content: BackendArrivalOriginalContent
    let prepare: Prepare
  }
  @TaskLocal private static var received: Handoff?

  /// G06 deliberately separates opaque transfer handles from original IDs. The receiver must
  /// hand over the ACTUAL accepted handle, never reconstruct one from a path or revision.
  /// TaskLocal carries data/dependencies only; G02 below acquires all write authority.
  public static func withReceived<T: Sendable>(entry: ArrivalEntry,
    original: ArrivalPinnedRangeStage.Original, destination: URL,
    files: BackendArrivalB1FileAuthority, stage: ArrivalPinnedRangeStage,
    lifetime: CloudArrivalWriteLifetime, stageId: String,
    content: BackendArrivalOriginalContent, prepare: @escaping Prepare,
    operation: @Sendable () async throws -> T) async throws -> T {
    try validate(entry)
    try validate(original, entry: entry)
    try lifetime.check()
    guard received == nil else { throw ArrivalReceiveFailure.ownerBusy }
    guard !stageId.isEmpty, !stageId.contains("\0") else { throw Failure.handoffMismatch }
    let handoff = Handoff(entry: entry, original: original, destination: try fileURL(destination),
      files: files, stage: stage, lifetime: lifetime, stageId: stageId, content: content, prepare: prepare)
    return try await $received.withValue(handoff, operation: operation)
  }

  public static func retain(entry: ArrivalEntry, source: URL,
    content: BackendArrivalOriginalContent,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original {
    try await retain(entry: entry, source: source, lifetime: lifetime) { read in
      try await content.retain(entry: entry, read: read)
    }
  }

  /// The injectable boundary is internal: tests substitute only the common range port, not
  /// a production source owner. Production always calls G05 on the retained account instance.
  static func retain(entry: ArrivalEntry, source: URL, lifetime: CloudArrivalWriteLifetime,
    pin: @Sendable (@escaping Read) async throws -> ArrivalPinnedRangeStage.Original) async throws
    -> ArrivalPinnedRangeStage.Original {
    try validate(entry)
    try lifetime.check()
    let pinned = try Source(source: fileURL(source), entry: entry, lifetime: lifetime)
    let original = try await pin { try pinned.read(offset: $0, maximumBytes: $1) }
    try lifetime.check()
    try pinned.recheck()
    try validate(original, entry: entry)
    return original
  }

  public static func place(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    destination: URL, files: BackendArrivalB1FileAuthority,
    stage: ArrivalPinnedRangeStage, lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
    try validate(entry)
    try validate(original, entry: entry)
    try lifetime.check()
    guard let handoff = received else { throw Failure.missingHandoff }
    guard handoff.entry == entry, handoff.original == original,
      handoff.destination == (try fileURL(destination)), handoff.files === files,
      handoff.stage === stage, handoff.lifetime === lifetime else { throw Failure.handoffMismatch }

    // The source ID comes from retained custody, not from a filename or a locally minted alias.
    let reservation = try await files.reserveArrivalOwner(sourceId: original.sourceId,
      entry: entry, lifetime: lifetime)
    do {
      let receipt = try await place(entry: entry, original: original, destination: destination,
        lifetime: lifetime,
        finish: { try await stage.finish(stageId: handoff.stageId) },
        read: { try await stage.read(stageId: handoff.stageId, offset: $0, maximumBytes: $1) },
        prepare: handoff.prepare,
        commit: { work in try reservation.withCommit(work) },
        register: { try await handoff.content.registerAuthored(entry: entry, original: original) })
      await reservation.release()
      return receipt
    } catch {
      await reservation.release()
      throw error
    }
  }

  /// One implementation for production G02/G05/G06 and injected scratch-owner tests. Neither
  /// a plaintext staging store nor a second download manager is introduced at this boundary.
  static func place(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    destination: URL, lifetime: CloudArrivalWriteLifetime,
    finish: @Sendable () async throws -> ArrivalPinnedRangeStage.Original,
    read: @escaping Read, prepare: Prepare,
    commit: (() throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt,
    register: @Sendable () async throws -> Void) async throws -> ArrivalPlacementReceipt {
    try validate(entry)
    try validate(original, entry: entry)
    let target = try fileURL(destination)
    try lifetime.check()
    guard try await finish() == original else { throw Failure.originalMismatch }
    try lifetime.check()
    let prepared = try await prepare { offset, maximum in
      try lifetime.check()
      let count = try range(offset: offset, maximum: maximum, length: original.rawBytes)
      if count == 0 { return Data() }
      let bytes = try await read(offset, count)
      try lifetime.check()
      guard !bytes.isEmpty, bytes.count <= count else { throw Failure.incompleteRange }
      return bytes
    }
    var commitStarted = false
    do {
      try lifetime.check()
      let receipt = try commit {
        commitStarted = true
        return try commitPrepared(prepared, entry: entry, destination: target)
      }
      try receiptMatches(receipt, entry: entry)
      try lifetime.check()
      // Persist restored source bytes through the SAME G05 route. A notification is not
      // restorable custody; registration failure keeps the owner's pending receipt/stage.
      try await register()
      try lifetime.check()
      return try commit {
        let reopened = try readback(entry: entry, destination: target)
        guard reopened == receipt else { throw Failure.invalidReceipt }
        try prepared.accept(receipt)
        return reopened
      }
    } catch {
      if !commitStarted {
        do { try await prepared.abandon() }
        catch { throw Failure.cleanupRequired }
      }
      throw error
    }
  }

  private static func commitPrepared(_ prepared: Prepared, entry: ArrivalEntry,
    destination: URL) throws -> ArrivalPlacementReceipt {
    var observed: ArrivalPlacementReceipt?
    let receipt = try prepared.commit {
      guard observed == nil else { throw Failure.invalidReceipt }
      let value = try readback(entry: entry, destination: destination)
      observed = value
      return value
    }
    guard let observed else { throw Failure.missingReadback }
    guard receipt == observed else { throw Failure.invalidReceipt }
    return observed
  }

  static func validate(_ entry: ArrivalEntry) throws {
    let record = try BackendArrivalBrowser.record(entry)
    guard entry.removed == nil, record.file != nil,
      [.download, .screenshot, .siteData].contains(record.recordType) else { throw Failure.unsupportedEntry }
  }

  static func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
    guard !original.sourceId.isEmpty, !original.originalId.isEmpty,
      !original.sourceId.contains("\0"), !original.originalId.contains("\0"),
      original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else {
      throw Failure.originalMismatch
    }
    // IDs are opaque real-owner facts. The accepted Handoff and G05 entry association bind
    // them; neither recordId nor versionId is guessed to be a transfer/source identifier.
  }

  static func range(offset: Int64, maximum: Int, length: Int64) throws -> Int {
    guard length >= 0, offset >= 0, offset <= length, maximum > 0 else { throw Failure.invalidRange }
    return Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), length - offset))
  }

  static func receiptMatches(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw Failure.invalidReceipt
    }
  }

  static func fileURL(_ url: URL) throws -> URL {
    guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
      url.query == nil, url.fragment == nil, url.path != "/",
      url.path.hasPrefix("/"), !url.path.contains("\0"),
      !url.path.split(separator: "/").contains("..") else { throw ArrivalReceiveFailure.unsafePath }
    return URL(fileURLWithPath: ArrivalNativeSystemPath.path(url.path))
  }

  /// Verification is from a newly opened inode and digest, never a receipt echo. Fsync the
  /// final file and directory before observing it again; the actual owner controls rollback.
  static func readback(entry: ArrivalEntry, destination: URL) throws -> ArrivalPlacementReceipt {
    let file = try BackendBrowserDownloadsStorage.readableFile(fileURL(destination)).receipt
    guard file.size == entry.rawBytes.value else { throw Failure.staleSource }
    let descriptor = try file.open()
    defer { Darwin.close(descriptor) }
    guard fsync(descriptor) == 0, fsync(file.parentFD) == 0 else { throw ArrivalReceiveFailure.diskIO }
    let digest = try file.digest()
    guard digest == "sha256:" + entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
    // Reopen through today's directory path as well as the retained parent descriptor. A
    // renamed/replaced parent must not leave a receipt for an unreachable old directory.
    let current = try BackendBrowserDownloadsStorage.readableFile(fileURL(destination)).receipt
    guard current.device == file.device, current.inode == file.inode,
      current.size == file.size else { throw Failure.staleSource }
    return .init(recordId: entry.recordId, versionId: entry.versionId,
      rawSha256: String(digest.dropFirst("sha256:".count)))
  }

  final class Source: Sendable {
    private let source: URL
    private let entry: ArrivalEntry
    private let lifetime: CloudArrivalWriteLifetime
    private let pinned: BackendBrowserDownloadsStorage.LandedFile

    init(source: URL, entry: ArrivalEntry, lifetime: CloudArrivalWriteLifetime) throws {
      self.source = source
      self.entry = entry
      self.lifetime = lifetime
      pinned = try BackendBrowserDownloadsStorage.readableFile(source).receipt
      guard pinned.size == entry.rawBytes.value else { throw Failure.staleSource }
    }

    func recheck() throws {
      try lifetime.check()
      let fd = try pinned.open()
      defer { Darwin.close(fd) }
      let current = try BackendBrowserDownloadsStorage.readableFile(source).receipt
      guard current.device == pinned.device, current.inode == pinned.inode,
        current.size == pinned.size else { throw Failure.staleSource }
    }

    func read(offset: Int64, maximumBytes: Int) throws -> Data {
      try recheck()
      let count = try range(offset: offset, maximum: maximumBytes, length: entry.rawBytes.value)
      if count == 0 { return Data() }
      let fd = try pinned.open()
      defer { Darwin.close(fd) }
      var bytes = Data(count: count)
      try bytes.withUnsafeMutableBytes { buffer in
        var done = 0
        while done < count {
          try lifetime.check()
          let result = pread(fd, buffer.baseAddress?.advanced(by: done), count - done, off_t(offset + Int64(done)))
          if result < 0, errno == EINTR { continue }
          guard result > 0 else { throw Failure.incompleteRange }
          done += result
        }
      }
      try recheck()
      return bytes
    }
  }
}
