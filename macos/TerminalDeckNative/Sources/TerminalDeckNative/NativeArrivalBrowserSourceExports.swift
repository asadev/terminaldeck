import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Pinned source exports for browser files (downloads, screenshots and sealed site archives).
///
/// The browser source never reads a live download/screenshot path for Arrival: the actual owner
/// first pins its completed file through G27/G05 (`BackendArrivalBrowserFileCustody.retain`), and
/// every later range read comes from that immutable retained original. A file changed, replaced or
/// removed after pinning is a stale source, never silently re-read. This is a binding of the ONE
/// account content adapter that g53 stores in the Engine (G73); it owns no store, cache or sender.
///
/// The original-ID index kept here is only a lookup of G05's durable custody facts. After a fresh
/// process it is empty and every read refuses until the real owner re-pins (G05 retain is bound
/// to the immutable entry identity, length and hash), so nothing here stands in for durable custody.
@MainActor
final class NativeArrivalBrowserSourceExports {
  enum Failure: Error, Equatable, Sendable {
    case unsupportedEntry, notPinned, originalMismatch, stopped, busy, incompleteRange
  }

  /// The G05 range port. Production binds the Engine's retained instance; tests inject a scratch
  /// range store. No default value exists, so a missing binding cannot become a pretend export.
  struct Port: Sendable {
    let retain: @Sendable (ArrivalEntry, URL, CloudArrivalWriteLifetime) async throws -> ArrivalPinnedRangeStage.Original
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
  }

  private struct Key: Hashable { let recordId: String; let versionId: String }

  private let port: Port
  private let lifetime: CloudArrivalWriteLifetime
  private let current: @Sendable () async throws -> Void
  private var pinned: [Key: (entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original)] = [:]
  private var pinning: Set<Key> = []
  private var stopped = false

  init(port: Port, lifetime: CloudArrivalWriteLifetime, current: @escaping @Sendable () async throws -> Void) {
    self.port = port
    self.lifetime = lifetime
    self.current = current
  }

  /// Binds the current account's single G05 adapter (G73). Off, free, legacy or unprepared
  /// accounts throw here: an absent owner is unavailable, never an empty complete export list.
  static func attach(_ context: NativeArrivalWaveContext) async throws -> NativeArrivalBrowserSourceExports {
    let shared = context.shared
    try await shared.check()
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled else {
      throw BackendArrivalB7Failure.unavailable("browser.pinnedSourceExport.accountNotEntitled")
    }
    let content = try await shared.engine.arrivalContent()
    try await shared.check()
    let port = Port(retain: { entry, source, lifetime in
      try await BackendArrivalBrowserFileCustody.retain(entry: entry, source: source,
        content: content, lifetime: lifetime)
    }, read: { original, offset, maximum in
      try await content.read(original, offset: offset, maximumBytes: maximum)
    })
    return .init(port: port, lifetime: shared.lifetime, current: { try await shared.check() })
  }

  private func check() async throws {
    guard !stopped else { throw Failure.stopped }
    try lifetime.check()
    try await current()
    guard !stopped else { throw Failure.stopped }
    try lifetime.check()
  }

  private static func fileRecord(_ entry: ArrivalEntry) throws -> BackendArrivalBrowser.Record {
    let record = try BackendArrivalBrowser.record(entry)
    guard entry.removed == nil, record.file != nil,
      [.download, .screenshot, .siteData].contains(record.recordType) else { throw Failure.unsupportedEntry }
    return record
  }

  /// Pins one original from the actual owner's completed file BEFORE it is offered for export.
  /// `source` is the owner's own landed file; this helper never chooses or derives it.
  func export(_ entry: ArrivalEntry, source: URL) async throws -> ArrivalPinnedRangeStage.Original {
    _ = try Self.fileRecord(entry)
    try await check()
    let key = Key(recordId: entry.recordId, versionId: entry.versionId)
    if let existing = pinned[key] {
      guard existing.entry == entry else { throw Failure.originalMismatch }
      return existing.original
    }
    guard pinning.insert(key).inserted else { throw Failure.busy }
    defer { pinning.remove(key) }
    let original = try await port.retain(entry, source, lifetime)
    try await check()
    guard original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch,
      !original.sourceId.isEmpty, !original.originalId.isEmpty else { throw Failure.originalMismatch }
    pinned[key] = (entry, original)
    return original
  }

  /// The source-port read for browser files. Reads only the pinned immutable original; an
  /// unpinned entry refuses instead of falling back to the live path or to destination staging.
  func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) async throws -> Data {
    _ = try Self.fileRecord(entry)
    try await check()
    guard let value = pinned[Key(recordId: entry.recordId, versionId: entry.versionId)],
      value.entry == entry else { throw Failure.notPinned }
    let length = value.original.rawBytes
    guard offset.value >= 0, offset.value <= length, maximum > 0 else { throw BackendArrivalBrowserFileCustody.Failure.invalidRange }
    let count = Int(min(Int64(min(maximum, CloudArrivalBundle.readBufferBytes)), length - offset.value))
    if count == 0 { return Data() }
    let bytes = try await port.read(value.original, offset.value, count)
    try await check()
    guard !bytes.isEmpty, bytes.count <= count else { throw Failure.incompleteRange }
    return bytes
  }

  /// Placement from an ACCEPTED G06 stage handle through the real owner's inert transaction.
  /// The owner supplies `prepare` (its own keeper/metadata transaction). Nothing here starts a
  /// download, opens the file or touches the network.
  func place(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original, destination: URL,
    files: BackendArrivalB1FileAuthority, stage: ArrivalPinnedRangeStage, stageId: String,
    content: BackendArrivalOriginalContent,
    prepare: @escaping BackendArrivalBrowserFileCustody.Prepare) async throws -> ArrivalPlacementReceipt {
    _ = try Self.fileRecord(entry)
    try await check()
    let lifetime = self.lifetime
    let receipt = try await BackendArrivalBrowserFileCustody.withReceived(entry: entry, original: original,
      destination: destination, files: files, stage: stage, lifetime: lifetime, stageId: stageId,
      content: content, prepare: prepare) {
      try await BackendArrivalBrowserFileCustody.place(entry: entry, original: original,
        destination: destination, files: files, stage: stage, lifetime: lifetime)
    }
    try await check()
    return receipt
  }

  var pinnedCount: Int { pinned.count }

  /// Drains only this attachment's lookups. G05 keeps the retained originals until their
  /// acknowledged owners release them; stop never deletes custody.
  func stop() {
    stopped = true
    pinned.removeAll()
  }
}
