import CryptoKit
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Attachment-scoped orchestration over the existing browser and protected engine ranges.
/// No browser, raw store, original ledger, publisher or key owner is constructed here.
@MainActor
enum NativeArrivalWebKitTransaction {
  typealias Site = NativeArrivalB7SiteValues

  enum Failure: Error, Equatable, Sendable {
    case wrongBinding, wrongOriginal, invalidReceipt, incomplete, archiveUnsupported
    case originalEntryHandoffUnavailable, importOwnerHandoffUnavailable
  }

  struct NotCarried: Equatable, Sendable {
    /// A domain may be unresolved; never turn a WebKit display name into an origin.
    let profileID: String
    let site: String?
    let reason: String
  }

  @MainActor final class Binding {
    let context: NativeArrivalWaveContext
    weak var browser: NativeCompositionBrowser?
    let authority: BackendArrivalW5Browser.Authority
    let content: BackendArrivalOriginalContent
    let stage: ArrivalPinnedRangeStage
    let work = Work()
    var notCarried: [String: [NotCarried]] = [:]

    init(context: NativeArrivalWaveContext, browser: NativeCompositionBrowser,
      authority: BackendArrivalW5Browser.Authority, content: BackendArrivalOriginalContent,
      stage: ArrivalPinnedRangeStage) {
      self.context = context
      self.browser = browser
      self.authority = authority
      self.content = content
      self.stage = stage
    }

    func check(bridge: NativeBrowserDataBridge, profileID: String,
      lifetime: CloudArrivalWriteLifetime) async throws {
      guard lifetime === authority.lifetime, lifetime === context.shared.lifetime,
        bridge.arrivalSiteBinding === self, let browser, browser.dataBridge === bridge,
        browser.started else { throw Failure.wrongBinding }
      try bridge.arrivalRequireSiteProfile(profileID, lifetime: lifetime)
      try await context.shared.check()
      try await authority.check()
      try await browser.profiles.requireProfile(profileID)
      // Each await can retire a profile or replace an attachment.
      guard bridge.arrivalSiteBinding === self, browser.started else { throw CancellationError() }
      try bridge.arrivalRequireSiteProfile(profileID, lifetime: lifetime)
      try authority.withMutation { try work.check(profileID: profileID) }
    }

    func perform<T: Sendable>(bridge: NativeBrowserDataBridge, profileID: String,
      lifetime: CloudArrivalWriteLifetime,
      operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
      try await check(bridge: bridge, profileID: profileID, lifetime: lifetime)
      return try await work.perform(profileID: profileID) { [self] in
        try await check(bridge: bridge, profileID: profileID, lifetime: lifetime)
        return try await BackendArrivalW5Browser.$mutationAuthority.withValue(self.authority) {
          let result = try await operation()
          try await self.check(bridge: bridge, profileID: profileID, lifetime: lifetime)
          return result
        }
      }
    }

    func record(_ error: any Error, profileID: String) {
      if let error = error as? NativeArrivalWebKitExport.Incomplete {
        notCarried[profileID] = error.sites.map {
          .init(profileID: profileID, site: $0.site, reason: $0.reason.rawValue)
        }
      } else if let error = error as? NativeArrivalWebKitImport.NotCarried {
        notCarried[profileID] = [.init(profileID: profileID, site: error.site, reason: error.reason.rawValue)]
      } else {
        // A fixed code conveys failure without exposing native errors, rows or credentials.
        notCarried[profileID] = [.init(profileID: profileID, site: nil, reason: "siteTransactionUnavailable")]
      }
    }
  }

  /// Tracks only adapter calls. G28 is the real writer/page/navigation reservation; this
  /// registry neither substitutes for it nor invalidates the shared W5/account authority.
  @MainActor final class Work {
    private struct Pending {
      let profileID: String
      let cancel: @MainActor () -> Void
      let drain: @MainActor () async -> Void
    }
    private var pending: [UUID: Pending] = [:]
    private var retired: Set<String> = []
    private var stopped = false

    var count: Int { pending.count }

    func check(profileID: String) throws {
      try Task.checkCancellation()
      guard !stopped, !retired.contains(profileID) else { throw CancellationError() }
    }

    func perform<T: Sendable>(profileID: String,
      operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
      try check(profileID: profileID)
      let id = UUID()
      let task = Task { @MainActor [self] in
        try check(profileID: profileID)
        let value = try await operation()
        try check(profileID: profileID)
        return value
      }
      pending[id] = .init(profileID: profileID, cancel: { task.cancel() },
        drain: { _ = await task.result })
      defer { pending[id] = nil }
      return try await withTaskCancellationHandler {
        try await task.value
      } onCancel: { task.cancel() }
    }

    func cancel(profileID: String) async {
      retired.insert(profileID)
      let accepted = pending.filter { $0.value.profileID == profileID }
      for item in accepted.values { item.cancel() }
      for (id, item) in accepted {
        await item.drain()
        pending[id] = nil
      }
    }

    func stop() async {
      stopped = true
      let accepted = pending
      for item in accepted.values { item.cancel() }
      for (id, item) in accepted {
        await item.drain()
        pending[id] = nil
      }
    }
  }

  static func siteRecord(_ entry: ArrivalEntry) throws -> BackendArrivalBrowser.Record {
    let record = try BackendArrivalBrowser.record(entry)
    guard record.recordType == .siteData, entry.removed == nil,
      entry.storageClass == .secrets, entry.normalizedSha256 == nil else {
      throw ArrivalBrowserHistoryFailure.invalidRecord
    }
    return record
  }

  private static func binding(_ bridge: NativeBrowserDataBridge,
    lifetime: CloudArrivalWriteLifetime, unavailable: String) throws -> Binding {
    try lifetime.check()
    guard let binding = bridge.arrivalSiteBinding else {
      // Preserve the old, explicit unsupported result for callers outside the enabled graph.
      throw BackendArrivalB7Failure.unavailable(unavailable)
    }
    guard binding.authority.lifetime === lifetime else { throw Failure.wrongBinding }
    return binding
  }

  static func capture(profileID: String, bridge: NativeBrowserDataBridge,
    lifetime: CloudArrivalWriteLifetime) async throws -> [ArrivalEntry] {
    let binding = try binding(bridge, lifetime: lifetime,
      unavailable: "WebKit.logicalOriginSchemaValuesAndKeyGenerator")
    do {
      return try await binding.perform(bridge: bridge, profileID: profileID, lifetime: lifetime) {
        if NativeArrivalWebKitExport.binding == nil {
          guard let browser = binding.browser else { throw Failure.wrongBinding }
          return try await browser.arrivalWithProfileTransaction(profileID: profileID, lifetime: lifetime) {
            let inventory = try await NativeArrivalWebKitExport.nativeInventory(browser.tabs.store(for: profileID))
            guard inventory.exhaustive else {
              throw NativeArrivalWebKitExport.Incomplete(sites: inventory.unresolvedSites.map {
                .init(site: $0, reason: .exactOriginInventoryUnavailable, values: nil)
              })
            }
            // No original is authored for absent values. WebKit supplied the exhaustive zero.
            return []
          }
        }
        let payload = try await NativeArrivalWebKitExport.capture(profileID: profileID,
          bridge: bridge, content: binding.content, lifetime: lifetime)
        let stream = try logical(payload)
        guard stream.profileID == profileID else { throw Failure.wrongOriginal }
        // G64 owns G28 while reading WebKit and returns protected replayable content. Do not
        // recursively acquire G28 around G64/G65; an async reservation is not a recursive lock.
        _ = try await digest(stream)
        // G63/G64 hand back profile + revision + frames, not the original Entry, parents,
        // author, stamp or pinned Original. G05 has no lookup by stream. Inventing those facts
        // here would reauthor imported data. This missing handoff remains a reported failure.
        throw Failure.originalEntryHandoffUnavailable
      }
    } catch {
      binding.record(error, profileID: profileID)
      throw error
    }
  }

  static func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int,
    bridge: NativeBrowserDataBridge, lifetime: CloudArrivalWriteLifetime) async throws -> Data {
    _ = try siteRecord(entry)
    let binding = try binding(bridge, lifetime: lifetime, unavailable: "browser.siteOriginalRangeDescriptorHandoff")
    try await binding.check(bridge: bridge, profileID: BackendArrivalBrowser.record(entry).profileId, lifetime: lifetime)
    guard let original = try await binding.content.original(for: entry) else { throw Failure.wrongOriginal }
    try validate(original, entry: entry)
    return try await binding.content.read(original, offset: offset.value, maximumBytes: maximum)
  }

  static func place(_ entry: ArrivalEntry, bridge: NativeBrowserDataBridge,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
    let record = try siteRecord(entry)
    let binding = try binding(bridge, lifetime: lifetime,
      unavailable: "WebKit.atomicLogicalPartitionImportAndReadback")
    do {
      return try await binding.perform(bridge: bridge, profileID: record.profileId, lifetime: lifetime) {
        // G65's actual retained-owner binding is a dependency handoff only. Its Owner must
        // retain previous bytes, journal prepare/commit, independently reopen and roll back.
        // Neither the bridge nor a TaskLocal is that owner or an acquisition of its lease.
        guard let imported = NativeArrivalWebKitImport.binding else { throw Failure.importOwnerHandoffUnavailable }
        guard imported.bridge === bridge, imported.authority === binding.authority,
          imported.entry == entry else { throw Failure.wrongOriginal }
        try validate(imported.original, entry: entry)
        let original = imported.original
        let content = binding.content
        let payload = Site.Payload.logical(.init(profileID: record.profileId, revision: entry.versionId,
          frames: Site.decode(profileID: record.profileId, revision: entry.versionId) { offset, maximum in
            try lifetime.check()
            return try await content.read(original, offset: offset, maximumBytes: maximum)
          }))
        let receipt = try await BackendArrivalW5Browser.$importedEntry.withValue(entry) {
          try await NativeArrivalWebKitImport.place(payload, profileID: record.profileId,
            bridge: bridge, stage: binding.stage, authority: binding.authority)
        }
        try validate(receipt, entry: entry)
        return receipt
      }
    } catch {
      binding.record(error, profileID: record.profileId)
      throw error
    }
  }

  static func verify(_ entry: ArrivalEntry, bridge: NativeBrowserDataBridge,
    lifetime: CloudArrivalWriteLifetime) async throws -> Bool {
    let record = try siteRecord(entry)
    let binding = try binding(bridge, lifetime: lifetime,
      unavailable: "WebKit.independentLogicalPartitionReadback")
    do {
      return try await binding.perform(bridge: bridge, profileID: record.profileId, lifetime: lifetime) {
        let payload = try await NativeArrivalWebKitExport.capture(profileID: record.profileId,
          bridge: bridge, content: binding.content, lifetime: lifetime)
        let stream = try logical(payload)
        guard let browser = binding.browser, let source = NativeArrivalWebKitExport.binding,
          source.bridge === bridge, source.authority === binding.authority,
          source.profileID == record.profileId else { throw Failure.wrongBinding }
        // The native recapture has ended and its stream is immutable. This separate final cut
        // checks the real source revision again under G28. An edit between recapture and
        // this cut must not make an old immutable stream look like current native readback.
        return try await browser.arrivalWithProfileTransaction(profileID: record.profileId,
          lifetime: lifetime) {
          guard try source.currentRevision() == stream.revision else { throw Failure.wrongOriginal }
          let same = try await matches(stream, entry: entry)
          return try binding.authority.withMutation {
            guard try source.currentRevision() == stream.revision else { throw Failure.wrongOriginal }
            return same
          }
        }
      }
    } catch {
      binding.record(error, profileID: record.profileId)
      throw error
    }
  }

  /// The final probe ruling explicitly declines the unworkable archive fallback. Keeping
  /// the representation in G63 preserves compatibility; it does not authorize partial restore.
  static func logical(_ payload: Site.Payload) throws -> Site.Stream {
    switch payload {
    case .logical(let stream): return stream
    case .sealedProfileArchive: throw Failure.archiveUnsupported
    }
  }

  struct Digest: Equatable, Sendable {
    let bytes: Int64
    let sha256: String
  }

  private actor Hasher {
    private var hash = SHA256()
    private var bytes: Int64 = 0
    func append(_ value: Data) throws {
      try Task.checkCancellation()
      guard Int64(value.count) <= Int64.max - bytes else { throw Failure.incomplete }
      bytes += Int64(value.count)
      hash.update(data: value)
    }
    func finish() -> Digest {
      .init(bytes: bytes, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
  }

  /// G63 validates exact closure, schema/keys/generators/clones and binary frames. Hash only
  /// emitted bounded bytes: no whole-profile Data or array of rows is assembled by this adapter.
  static func digest(_ stream: Site.Stream) async throws -> Digest {
    let hash = Hasher()
    let checked = CheckedFrames(stream.frames)
    let bounded = Site.Stream(profileID: stream.profileID, revision: stream.revision,
      frames: AsyncThrowingStream(unfolding: { try await checked.next() }))
    try await Site.encode(bounded) { bytes in try await hash.append(bytes) }
    guard await checked.isComplete else { throw Failure.incomplete }
    return await hash.finish()
  }

  /// The codec may preserve an explicitly incomplete transfer for progress. This adapter
  /// additionally requires a complete terminal frame before matching an original or receipt.
  private actor CheckedFrames {
    private var iterator: AsyncThrowingStream<Site.Frame, Error>.Iterator
    private var reading = false
    private var ended = false
    private var completed = false
    var isComplete: Bool { ended && completed }
    init(_ frames: AsyncThrowingStream<Site.Frame, Error>) { iterator = frames.makeAsyncIterator() }
    func next() async throws -> Site.Frame? {
      try Task.checkCancellation()
      guard !reading, !ended else {
        if ended { return nil }
        throw Failure.incomplete
      }
      reading = true
      defer { reading = false }
      var cursor = iterator
      let frame = try await cursor.next(isolation: self)
      iterator = cursor
      guard let frame else { ended = true; return nil }
      guard !completed else { throw Failure.incomplete }
      if case .complete = frame { completed = true }
      return frame
    }
  }

  static func matches(_ stream: Site.Stream, entry: ArrivalEntry) async throws -> Bool {
    let record = try siteRecord(entry)
    guard stream.profileID == record.profileId, stream.revision == entry.versionId else {
      throw Failure.wrongOriginal
    }
    let actual = try await digest(stream)
    return actual.bytes == entry.rawBytes.value && actual.sha256 == entry.rawSha256
  }

  static func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
    _ = try siteRecord(entry)
    guard !original.sourceId.isEmpty, original.originalId == entry.versionId,
      original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else {
      throw Failure.wrongOriginal
    }
  }

  static func validate(_ receipt: ArrivalPlacementReceipt, entry: ArrivalEntry) throws {
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw Failure.invalidReceipt
    }
  }
}

extension NativeBrowserDataBridge {
  func arrivalBindSiteOwners(_ context: NativeArrivalWaveContext,
    browser: NativeCompositionBrowser, authority: BackendArrivalW5Browser.Authority) async throws {
    guard browser.dataBridge === self, browser.started,
      context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      authority.lifetime === context.shared.lifetime else {
      throw NativeArrivalWebKitTransaction.Failure.wrongBinding
    }
    if let held = arrivalSiteBinding {
      guard held.context.shared.subject == context.shared.subject,
        held.context.shared.engine === context.shared.engine, held.browser === browser,
        held.authority === authority else { throw BackendArrivalW5Browser.Failure.busy }
      try await context.shared.check()
      try await authority.check()
      guard arrivalSiteBinding === held else { throw CancellationError() }
      return
    }
    let token = try arrivalBeginSiteBinding()
    defer { arrivalEndSiteBinding(token) }
    try await context.shared.check()
    try await authority.check()
    // G73 owns construction/activation. Never attach or construct a second cache or stage.
    let content = try await context.shared.engine.arrivalContent()
    let stage = try await context.shared.engine.arrivalReceiveStage()
    try await context.shared.check()
    try await authority.check()
    guard browser.started else { throw NativeArrivalWebKitTransaction.Failure.wrongBinding }
    let made = NativeArrivalWebKitTransaction.Binding(context: context, browser: browser,
      authority: authority, content: content, stage: stage)
    try arrivalInstallSiteBinding(made, token: token)
  }

  func arrivalUnbindSiteOwners(lifetime: CloudArrivalWriteLifetime) async {
    guard let held = arrivalSiteBinding, held.authority.lifetime === lifetime else { return }
    guard await Self.arrivalMayUnbindSiteAuthority(held.authority, lifetime: lifetime,
      caller: BackendArrivalW5Browser.mutationAuthority), arrivalSiteBinding === held else { return }
    // Keep the old binding installed while draining so a new account cannot race its writers.
    await held.work.stop()
    if arrivalSiteBinding === held { arrivalSiteBinding = nil }
  }

  /// W5 stop revokes its authority before calling the supplier's stop. A lifetime alone
  /// cannot identify an attachment when an old stop races a new binding in the same account.
  static func arrivalMayUnbindSiteAuthority(_ authority: BackendArrivalW5Browser.Authority,
    lifetime: CloudArrivalWriteLifetime, caller: BackendArrivalW5Browser.Authority?) async -> Bool {
    guard authority.lifetime === lifetime else { return false }
    if let caller { return caller === authority }
    // An old stop is often cancelled. Inspect revocation in a fresh, awaited task so the
    // caller's cancellation is never mistaken for revocation of a newer live attachment.
    let revoked = Task { @MainActor in
      // Inspect this W5 authority, not an old W3 scope inherited from the stopping caller.
      BackendArrivalW3Keys.$mutationAuthority.withValue(nil) {
        do {
          try authority.withMutation {}
          return false
        } catch { return true }
      }
    }
    return await revoked.value
  }

  func arrivalSiteNotCarried(lifetime: CloudArrivalWriteLifetime) throws
    -> [NativeArrivalWebKitTransaction.NotCarried] {
    try lifetime.check()
    guard let held = arrivalSiteBinding, held.authority.lifetime === lifetime else {
      throw NativeArrivalWebKitTransaction.Failure.wrongBinding
    }
    return held.notCarried.keys.sorted().flatMap { held.notCarried[$0] ?? [] }
  }
}
