import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Source-only adapter tests. These do not certify WebKit, a signed persistent profile,
/// G28's page/script/navigation exclusion, or a native durable import owner.
@Suite(.serialized)
@MainActor
final class ArrivalG25Tests {
  private typealias Adapter = NativeArrivalWebKitTransaction
  private typealias Site = NativeArrivalB7SiteValues
  private let revision = "36996a90-77fb-4d0d-9324-b1826f357727"
  private let otherProfile = "a588430e-45b1-4ebd-8a70-86e2caef3902"
  private let origin = "https://site.g25.example.test:9443"

  private func bridge() -> NativeBrowserDataBridge {
    NativeBrowserDataBridge(tabs: NativeBrowserTabs(persist: false), authorizeFetch: { _, _, _ in
      Issue.record("A site-transaction test attempted a native network fetch")
      throw Adapter.Failure.wrongBinding
    })
  }
  private func frames(value: String = "saved value") -> [Site.Frame] {
    [.origin(origin), .localStorage(origin: origin, key: "key", value: value), .endOrigin(origin), .complete]
  }
  private func stream(profile: String = "default", revision: String? = nil,
    frames: [Site.Frame]? = nil) -> Site.Stream {
    let values = frames ?? self.frames()
    return .init(profileID: profile, revision: revision ?? self.revision,
      frames: AsyncThrowingStream { continuation in
        for frame in values { continuation.yield(frame) }
        continuation.finish()
      })
  }
  private func entry(profile: String = "default", type: BackendArrivalBrowser.RecordType = .siteData,
    digest: Adapter.Digest? = nil, removal: ArrivalRemoval? = nil) async throws -> ArrivalEntry {
    let actualDigest: Adapter.Digest
    if let digest { actualDigest = digest }
    else { actualDigest = try await Adapter.digest(stream(profile: profile)) }
    let path = type == .siteData ? try PortablePath(anchor: .deck, segments: ["browser", "fixture-site-values"]) : nil
    let record = BackendArrivalBrowser.Record(profileId: profile, recordType: type,
      identity: "fixture-site-values", fields: .init(.object([])), file: path)
    return try BackendArrivalBrowser.entry(record,
      revision: .init(id: revision, parents: [], deviceId: "661f81a2-a0ef-4282-b3be-98b8c7b15f50",
        modifiedAt: 1234, keyEpoch: 1),
      content: type == .siteData ? .init(bytes: actualDigest.bytes, sha256: actualDigest.sha256) : nil,
      removed: removal)
  }
  private func original(_ entry: ArrivalEntry, defect: String = "") -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: defect == "source" ? "" : "fixture-real-site-owner",
      originalId: defect == "version" ? "e8501bbb-e486-42d8-99bc-ff64a5062811" : entry.versionId,
      rawBytes: entry.rawBytes.value + (defect == "length" ? 1 : 0),
      rawSha256: defect == "hash" ? String(repeating: "f", count: 64) : entry.rawSha256,
      storageClass: defect == "class" ? .brain : .secrets,
      keyEpoch: entry.keyEpoch + (defect == "epoch" ? 1 : 0))
  }

  @Test(arguments: ["capture", "place", "verify"])
  func unboundBridgeKeepsExplicitUnavailableInsteadOfCompleteEmpty(_ operation: String) async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime(), entry = try await entry()
    let reason: String
    if operation == "capture" { reason = "WebKit.logicalOriginSchemaValuesAndKeyGenerator" }
    else if operation == "place" { reason = "WebKit.atomicLogicalPartitionImportAndReadback" }
    else { reason = "WebKit.independentLogicalPartitionReadback" }
    await #expect(throws: BackendArrivalB7Failure.unavailable(reason)) {
      switch operation {
      case "capture": _ = try await bridge.arrivalB7CaptureSiteValues(profileID: "default", lifetime: lifetime)
      case "place": _ = try await bridge.arrivalB7PlaceSiteValues(entry, lifetime: lifetime)
      default: _ = try await bridge.arrivalB7VerifySiteValues(entry, lifetime: lifetime)
      }
    }
  }

  @Test(arguments: ["capture", "place", "verify"])
  func accountRetirementRefusesAllBridgeEntryPoints(_ operation: String) async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime(), entry = try await entry()
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) {
      switch operation {
      case "capture": _ = try await bridge.arrivalB7CaptureSiteValues(profileID: "default", lifetime: lifetime)
      case "place": _ = try await bridge.arrivalB7PlaceSiteValues(entry, lifetime: lifetime)
      default: _ = try await bridge.arrivalB7VerifySiteValues(entry, lifetime: lifetime)
      }
    }
  }

  @Test(arguments: ["capture", "place", "verify"])
  func profileRetirementRefusesAllBridgeEntryPoints(_ operation: String) async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime(), entry = try await entry()
    await bridge.cancel(partition: BackendBrowserProfile.partition(for: "default"))
    await #expect(throws: BackendArrivalB7Failure.retired) {
      switch operation {
      case "capture": _ = try await bridge.arrivalB7CaptureSiteValues(profileID: "default", lifetime: lifetime)
      case "place": _ = try await bridge.arrivalB7PlaceSiteValues(entry, lifetime: lifetime)
      default: _ = try await bridge.arrivalB7VerifySiteValues(entry, lifetime: lifetime)
      }
    }
  }

  @Test func shutdownPreventsReopeningTheBridge() async throws {
    let bridge = bridge()
    await bridge.shutdown()
    await #expect(throws: BackendArrivalB7Failure.retired) {
      try await bridge.arrivalB7CaptureSiteValues(profileID: "default", lifetime: .init())
    }
    #expect(throws: (any Error).self) { try bridge.arrivalBeginSiteBinding() }
  }

  @Test func bridgeReservationRejectsOrdinaryWritersBeforeOpeningWebKit() async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime()
    try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) {
      await #expect(throws: (any Error).self) {
        try await bridge.handle("browser-data:cookies:set", ["partition": BackendBrowserProfile.partition(for: "default"),
          "details": ["url": "https://g25.example.test", "name": "synthetic", "value": "synthetic"]])
      }
    }
  }

  @Test func reservationIsPerProfileAndNeverALockAcrossAwait() async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime(), second = otherProfile
    let result = try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) {
      await #expect(throws: BackendArrivalW5Browser.Failure.busy) {
        try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) { 0 }
      }
      return try await bridge.arrivalWithDataReservation(profileID: second, lifetime: lifetime) { 42 }
    }
    #expect(result == 42)
  }

  @Test(arguments: ["write", "readback", "rollback", "crash"])
  func failureReleasesOnlyTheBridgeReservation(_ failure: String) async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime()
    await #expect(throws: ArrivalG25InjectedFailure.self) {
      try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) {
        throw ArrivalG25InjectedFailure(point: failure)
      }
    }
    #expect(lifetime.isActive)
    let result = try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) { 7 }
    #expect(result == 7)
  }

  @Test func retirementDuringReservationDoesNotUndoTheProfileTombstone() async throws {
    let bridge = bridge(), lifetime = CloudArrivalWriteLifetime()
    await #expect(throws: BackendArrivalB7Failure.retired) {
      try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) {
        await bridge.cancel(partition: BackendBrowserProfile.partition(for: "default"))
      }
    }
    await #expect(throws: BackendArrivalB7Failure.retired) {
      try await bridge.arrivalWithDataReservation(profileID: "default", lifetime: lifetime) { 1 }
    }
  }

  @Test func bindingAttemptsCannotOverwriteOneAnother() throws {
    let bridge = bridge()
    let first = try bridge.arrivalBeginSiteBinding()
    #expect(throws: BackendArrivalW5Browser.Failure.busy) { try bridge.arrivalBeginSiteBinding() }
    bridge.arrivalEndSiteBinding(UUID())
    #expect(throws: BackendArrivalW5Browser.Failure.busy) { try bridge.arrivalBeginSiteBinding() }
    bridge.arrivalEndSiteBinding(first)
    let second = try bridge.arrivalBeginSiteBinding()
    bridge.arrivalEndSiteBinding(second)
  }

  @Test func anOldAttachmentCannotUnbindANewLiveAuthorityInTheSameAccount() async {
    let lifetime = CloudArrivalWriteLifetime()
    let old = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let newer = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    old.invalidate()
    #expect(await !NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(newer, lifetime: lifetime, caller: old))
    #expect(await !NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(newer, lifetime: lifetime, caller: nil))
    #expect(await NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(old, lifetime: lifetime, caller: nil))
    #expect(await !NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(newer, lifetime: .init(), caller: newer))
    let oldKeys = BackendArrivalW3Keys.MutationAuthority(account: lifetime, attachment: .init())
    oldKeys.attachment.invalidate()
    let foreignScope = await BackendArrivalW3Keys.$mutationAuthority.withValue(oldKeys) {
      await NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(newer, lifetime: lifetime, caller: nil)
    }
    #expect(!foreignScope)
  }

  @Test func explicitUnbindAuthorityMatchesTheExactAttachment() async {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    #expect(await NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(authority, lifetime: lifetime, caller: authority))
  }

  @Test func completeSourceBytesAreComparedIndependently() async throws {
    let entry = try await entry()
    #expect(try await Adapter.matches(stream(), entry: entry))
    #expect(try await !Adapter.matches(stream(frames: frames(value: "different persisted value")), entry: entry))
  }

  @Test(arguments: ["profile", "revision"])
  func anotherProfileOrOriginalCannotVerify(_ mismatch: String) async throws {
    let entry = try await entry()
    await #expect(throws: Adapter.Failure.wrongOriginal) {
      try await Adapter.matches(stream(profile: mismatch == "profile" ? otherProfile : "default",
        revision: mismatch == "revision" ? "different-original" : revision), entry: entry)
    }
  }

  @Test(arguments: ["no-terminal", "trailing-frame", "names-without-end"])
  func incompleteInventoriesNeverMatchAnOriginal(_ defect: String) async throws {
    var frames = frames()
    if defect == "no-terminal" { frames.removeLast() }
    else if defect == "trailing-frame" { frames.append(.origin(origin)) }
    else { frames = [.origin(origin)] }
    let entry = try await entry()
    await #expect(throws: (any Error).self) { try await Adapter.matches(stream(frames: frames), entry: entry) }
  }

  @Test func failedStreamCannotBeReportedAsTrueZeroInventory() async throws {
    let failed = Site.Stream(profileID: "default", revision: revision,
      frames: AsyncThrowingStream { $0.finish(throwing: ArrivalG25InjectedFailure(point: "source-read")) })
    await #expect(throws: ArrivalG25InjectedFailure.self) { try await Adapter.digest(failed) }
    let zero = stream(frames: [.complete])
    let empty = try await Adapter.digest(zero)
    #expect(empty.bytes > 0)
  }

  @Test(arguments: ["source", "version", "length", "hash", "class", "epoch"])
  func pinnedOriginalMustRetainItsExactCustodyDescriptor(_ defect: String) async throws {
    let entry = try await entry()
    try Adapter.validate(original(entry), entry: entry)
    #expect(throws: Adapter.Failure.wrongOriginal) { try Adapter.validate(original(entry, defect: defect), entry: entry) }
  }

  @Test(arguments: ["record", "version", "raw", "normalized"])
  func wrongReceiptsCannotEscapeTheAdapter(_ defect: String) async throws {
    let entry = try await entry()
    let receipt = ArrivalPlacementReceipt(recordId: defect == "record" ? "foreign" : entry.recordId,
      versionId: defect == "version" ? "foreign" : entry.versionId,
      rawSha256: defect == "raw" ? String(repeating: "0", count: 64) : entry.rawSha256,
      normalizedSha256: defect == "normalized" ? String(repeating: "0", count: 64) : nil)
    #expect(throws: Adapter.Failure.invalidReceipt) { try Adapter.validate(receipt, entry: entry) }
  }

  @Test func matchingReceiptIsAcceptedOnlyAsTheOwnerResult() async throws {
    let entry = try await entry()
    try Adapter.validate(.init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256), entry: entry)
  }

  @Test(arguments: [BackendArrivalBrowser.RecordType.profile, .bookmark, .cookie, .history])
  func siteAdapterDoesNotAcquireOtherKindsOrBinOwners(_ type: BackendArrivalBrowser.RecordType) async throws {
    let entry = try await entry(type: type)
    #expect(throws: ArrivalBrowserHistoryFailure.invalidRecord) { try Adapter.siteRecord(entry) }
  }

  @Test func removedSiteContentIsRefusedBeforeAnyOwnerOrBinRead() async throws {
    let removed = ArrivalRemoval(intentId: "dfd3ec1e-6128-4c30-8114-d4cc58669313", by: "person", at: 42,
      scope: "everywhere", mac: "661f81a2-a0ef-4282-b3be-98b8c7b15f50",
      group: "e2e1a573-dbcf-4867-a4b9-e38be91bdb39")
    let entry = try await entry(removal: removed)
    let bridge = bridge()
    await #expect(throws: ArrivalBrowserHistoryFailure.invalidRecord) {
      try await bridge.arrivalB7PlaceSiteValues(entry, lifetime: .init())
    }
    await #expect(throws: ArrivalBrowserHistoryFailure.invalidRecord) {
      try await bridge.arrivalB7VerifySiteValues(entry, lifetime: .init())
    }
  }

  @Test func anArchiveCannotBecomeASuccessfulLogicalSubset() async throws {
    let entry = try await entry()
    let archive = Site.Payload.sealedProfileArchive(profileID: "default", revision: revision,
      original: original(entry))
    #expect(throws: Adapter.Failure.archiveUnsupported) { try Adapter.logical(archive) }
  }

  @Test func aNamedIncompleteSiteRemainsNotArrived() async {
    let partial = stream(frames: [.origin(origin), .notCarried(origin: origin, reason: .structuredClone),
      .endOrigin(origin), .incomplete])
    await #expect(throws: (any Error).self) { try await Adapter.digest(partial) }
  }

  @Test func cancelledOldStopDoesNotRevokeANewerAttachment() async throws {
    let lifetime = CloudArrivalWriteLifetime()
    let newer = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let pause = ArrivalG25Pause()
    let caller = Task {
      await pause.suspend()
      return await NativeBrowserDataBridge.arrivalMayUnbindSiteAuthority(newer, lifetime: lifetime, caller: nil)
    }
    await pause.entered()
    caller.cancel()
    pause.resume()
    #expect(await !caller.value)
    try await newer.check()
  }

  @Test func workDrainsSuspendedCallsBeforeStopCompletes() async throws {
    let work = Adapter.Work(), pause = ArrivalG25Pause()
    let task = Task { try await work.perform(profileID: "default") { await pause.suspend()
      return 9 } }
    await pause.entered()
    #expect(work.count == 1)
    await work.stop()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(work.count == 0)
    await #expect(throws: CancellationError.self) { try await work.perform(profileID: "default") { 10 } }
  }

  @Test func cancellingOneProfileDoesNotRetireAnother() async throws {
    let work = Adapter.Work(), pause = ArrivalG25Pause(), second = otherProfile
    let task = Task { try await work.perform(profileID: "default") { await pause.suspend()
      return 1 } }
    await pause.entered()
    await work.cancel(profileID: "default")
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(try await work.perform(profileID: second) { 2 } == 2)
    #expect(work.count == 0)
  }

  @Test(arguments: ["account", "attachment"])
  func revocationAtTheFinalOwnerCommitCannotReturnAReceipt(_ revoked: String) async throws {
    let work = Adapter.Work(), lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
    let pause = ArrivalG25Pause()
    var commits = 0
    let task = Task { try await work.perform(profileID: "default") {
      await pause.suspend()
      return try authority.withMutation { commits += 1
        return 42 }
    } }
    await pause.entered()
    if revoked == "account" { lifetime.invalidate() } else { authority.invalidate() }
    pause.resume()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(commits == 0 && work.count == 0)
  }

  @Test func ownerReadbackFailureLeavesNoAdapterReceiptAndDoesNotStopTheSharedOwner() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g25-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("synthetic-owner")
    let previous = Data("previous synthetic values".utf8)
    try previous.write(to: file, options: .atomic)
    let work = Adapter.Work()
    await #expect(throws: ArrivalG25InjectedFailure.self) {
      try await work.perform(profileID: "default") {
        do {
          try Data("staged synthetic values".utf8).write(to: file, options: .atomic)
          #expect(try Data(contentsOf: file) != previous)
          throw ArrivalG25InjectedFailure(point: "independent-readback")
        } catch {
          try previous.write(to: file, options: .atomic)
          throw error
        }
      }
    }
    #expect(try Data(contentsOf: file) == previous)
    #expect(work.count == 0)
    #expect(try await work.perform(profileID: "default") { 3 } == 3)
  }

  @Test(arguments: ["off", "legacy", "free", "absent-owner"])
  func inactiveFactoryDoesNotConstructSiteOwners(_ mode: String) async throws {
    var assembled = false
    _ = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: mode != "off" && mode != "legacy",
      entitled: mode != "free", ownersAvailable: mode != "absent-owner") {
        assembled = true
        throw Adapter.Failure.wrongBinding
      }
    #expect(!assembled)
  }
}

private struct ArrivalG25InjectedFailure: Error { let point: String }

@MainActor
private final class ArrivalG25Pause {
  private var started = false
  private var notice: CheckedContinuation<Void, Never>?
  private var waiter: CheckedContinuation<Void, Never>?
  func suspend() async {
    started = true
    notice?.resume()
    notice = nil
    await withTaskCancellationHandler {
      await withCheckedContinuation { waiter = $0 }
    } onCancel: {
      Task { @MainActor [weak self] in self?.resume() }
    }
  }
  func entered() async { if !started { await withCheckedContinuation { notice = $0 } } }
  func resume() { waiter?.resume()
    waiter = nil }
}
