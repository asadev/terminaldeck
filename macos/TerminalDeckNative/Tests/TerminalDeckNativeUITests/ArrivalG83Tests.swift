import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// New assembly checks only. Every store, credential, key, account and receipt is synthetic.
/// Native ports are injected: no persistent WebKit, provider, Keychain or service is opened.
@Suite(.serialized)
final class ArrivalG83Tests: Sendable {
  private static let device = "06844602-c05e-47d2-acd6-17e9d8dd03a5"
  private static let profile = "4ce00fca-f23a-46ae-9902-85d0a495323f"
  private static let subject = "7b16190f-981b-47d5-94da-6dddac0b6b73"

  private static func entry(_ type: BackendArrivalBrowser.RecordType, profile: String = "default",
    identity: String = "owned-original", version: String = UUID().uuidString.lowercased(),
    parents: [String] = []) throws -> ArrivalEntry {
    let file = [.download, .screenshot, .siteData].contains(type)
      ? try PortablePath(anchor: .deck, segments: ["browser-owned", UUID().uuidString.lowercased()]) : nil
    let bytes = Data("synthetic original bytes".utf8)
    return try BackendArrivalBrowser.entry(.init(profileId: profile, recordType: type,
      identity: identity, fields: CloudValue(.object([.init("label", .string("Original value"))])),
      file: file, deviceId: type == .tab ? device : nil),
      revision: .init(id: version, parents: parents, deviceId: device, modifiedAt: 73, keyEpoch: 1),
      content: file == nil ? nil : .init(bytes: Int64(bytes.count), sha256: CloudSyncBytes.hash(bytes)))
  }
  private static func cuts(_ entries: [ArrivalEntry]) throws -> [NativeArrivalG83Inventory.Cut] {
    try BackendArrivalBrowser.RecordType.allCases.map { type in
      .init(types: [type], entries: try entries.filter { try BackendArrivalBrowser.record($0).recordType == type })
    }
  }
  private static func authority(_ account: CloudArrivalWriteLifetime = .init()) -> BackendArrivalW5Browser.Authority {
    .init(lifetime: account, current: {})
  }
  private static func scratch() throws -> URL {
    let path = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG83-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    return path
  }

  @Test func assemblyKeepsAllEightKindsAndExactOriginalMetadata() throws {
    let first = try Self.entry(.history)
    let descendant = try Self.entry(.history, identity: "owned-original", parents: [first.versionId])
    let entries = try BackendArrivalBrowser.RecordType.allCases.map { try Self.entry($0) } + [first, descendant]
    let result = try NativeArrivalG83Inventory.browser(profiles: ["default"], current: ["default"], cuts: Self.cuts(entries))
    let actual = result.entries.sorted { $0.versionId < $1.versionId }
    let expected = entries.sorted { $0.versionId < $1.versionId }
    #expect(result.complete && actual == expected)
    #expect(result.coverage.count == 8)
    #expect(result.coverage.reduce(0) { $0 + $1.items } == entries.count)
    #expect(result.entries.first { $0.versionId == descendant.versionId }?.parents == [first.versionId])
    #expect(result.entries.allSatisfy { $0.storageClass == .secrets && $0.modifiedAt == 73 && $0.originDeviceId == Self.device })
  }

  @Test(arguments: BackendArrivalBrowser.RecordType.allCases)
  func absentSupplierCannotBecomeCompleteZero(_ missing: BackendArrivalBrowser.RecordType) throws {
    let entries = [try Self.entry(.profile)]
    let supplied = try Self.cuts(entries).filter { !$0.types.contains(missing) }
    #expect(throws: (any Error).self) {
      try NativeArrivalG83Inventory.browser(profiles: ["default"], current: ["default"], cuts: supplied)
    }
  }

  @Test func explicitEmptyPartitionsKeepTheProfileDefinitionAndNoDeleteIntent() throws {
    let definition = try Self.entry(.profile)
    let result = try NativeArrivalG83Inventory.browser(profiles: ["default"], current: ["default"], cuts: Self.cuts([definition]))
    #expect(result.complete && result.entries == [definition])
    #expect(result.coverage.filter { $0.items == 0 }.count == 7)
    #expect(result.entries.allSatisfy { $0.removed == nil })
  }

  @Test func inactiveProfilesHaveEveryCoveragePartition() throws {
    let definitions = [try Self.entry(.profile), try Self.entry(.profile, profile: Self.profile)]
    let cookie = try Self.entry(.cookie, profile: Self.profile)
    let result = try NativeArrivalG83Inventory.browser(profiles: ["default", Self.profile],
      current: [Self.profile, "default"], cuts: Self.cuts(definitions + [cookie]))
    #expect(result.coverage.count == 16)
    #expect(result.coverage.first { $0.profileId == Self.profile && $0.recordType == .cookie }?.items == 1)
  }

  @Test(arguments: ["retired", "duplicate", "added"])
  func changedProfileCutRefusesTheWholeScan(_ change: String) throws {
    let current = change == "retired" ? [] : change == "duplicate" ? ["default", "default"] : ["default", Self.profile]
    #expect(throws: (any Error).self) {
      try NativeArrivalG83Inventory.browser(profiles: ["default"], current: current,
        cuts: Self.cuts([Self.entry(.profile)]))
    }
  }

  @Test func foreignProfileOrDuplicateOriginalCannotBeCounted() throws {
    let profile = try Self.entry(.profile)
    for entries in [[profile, profile], [profile, try Self.entry(.cookie, profile: Self.profile)]] {
      #expect(throws: (any Error).self) {
        try NativeArrivalG83Inventory.browser(profiles: ["default"], current: ["default"], cuts: Self.cuts(entries))
      }
    }
  }

  @Test func anotherSupplierCannotClaimTheSameType() throws {
    var supplied = try Self.cuts([Self.entry(.profile)])
    supplied.append(.init(types: [.cookie], entries: []))
    #expect(throws: (any Error).self) {
      try NativeArrivalG83Inventory.browser(profiles: ["default"], current: ["default"], cuts: supplied)
    }
  }

  @Test func streamFailureAfterValuesDoesNotReturnAShorterSuccessfulInventory() async throws {
    let stream = AsyncThrowingStream<ArrivalEntry, Error> { continuation in
      do { continuation.yield(try Self.entry(.profile)); continuation.finish(throwing: G83Failure.incompleteSite) }
      catch { continuation.finish(throwing: error) }
    }
    await #expect(throws: G83Failure.incompleteSite) {
      try await NativeArrivalG83Inventory.collect(stream, check: {})
    }
  }

  @Test func streamChecksTheAttachmentAgainAfterItsLastValue() async throws {
    let account = CloudArrivalWriteLifetime(), auth = Self.authority()
    let stream = AsyncThrowingStream<ArrivalEntry, Error> { $0.finish() }
    let checks = Mutex(0)
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Inventory.collect(stream, check: {
        let count = checks.withLock { $0 += 1; return $0 }
        if count == 2 { auth.invalidate(); account.invalidate() }
        try await auth.check()
      })
    }
    #expect(checks.withLock { $0 } == 2)
  }

  @Test @MainActor func actualBookmarkStoreDistinguishesZeroFromDamagedSource() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json")
    let owner = NativeBrowserBookmarksStore(file: file)
    #expect(try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 1).isEmpty)
    try Data("not an owner envelope".utf8).write(to: file)
    #expect(throws: (any Error).self) { try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 1) }
    #expect(try Data(contentsOf: file) == Data("not an owner envelope".utf8))
  }

  @Test func samePasswordKeeperRetainsParentsAcrossItsOwnReopen() async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    try await NativeArrivalG83Passwords.retain([entry], keeper: fixture.keeper, authority: fixture.authority)
    let captured = try await fixture.keeper.arrivalCapture(deviceId: Self.device, epoch: 1,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", fixture.keeper.sourceId]))
    #expect(captured.first?.identity.versionId == entry.versionId)
    #expect(captured.first?.identity.parents == entry.parents)
    await fixture.keeper.use(keys: nil)
    let reopened = fixture.reopenKeeper()
    await reopened.use(keys: fixture.keys)
    let again = try await reopened.arrivalCapture(deviceId: Self.device, epoch: 1,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", reopened.sourceId]))
    #expect(again.first?.identity == captured.first?.identity)
    #expect(again.first?.record == captured.first?.record)
    #expect(try await fixture.passwords.arrivalB7VerifyOriginal(entry))
  }

  @Test func retainedOriginalCannotBeReboundToDifferentPasswordBytes() async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    try await NativeArrivalG83Passwords.retain([entry], keeper: fixture.keeper, authority: fixture.authority)
    let different = BackendCloudBrowserPassword(profileId: "default", origin: G83Stores.login.origin,
      username: G83Stores.login.username, password: "different synthetic value", updatedAt: 73)
    let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, different.identity, .browserPassword, different)
    let forged = try BackendArrivalBrowserPasswords.entry(record, versionId: entry.versionId, parents: entry.parents,
      originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt, keyEpoch: entry.keyEpoch)
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Passwords.retain([forged], keeper: fixture.keeper, authority: fixture.authority)
    }
    #expect(try await fixture.passwords.arrivalB7VerifyOriginal(entry))
  }

  @Test(arguments: [false, true])
  func realKeeperMarksAndTheSecretsChoiceDrivePasswordDisposition(_ enabled: Bool) async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    try await NativeArrivalG83Passwords.retain([entry], keeper: fixture.keeper, authority: fixture.authority)
    #expect(try await NativeArrivalG83Passwords.disposition(entry.recordId, keeper: fixture.keeper,
      authority: fixture.authority, enabled: enabled) == (enabled ? .required : .syncOff))
    let items = try await fixture.keeper.items()
    let actor = CloudDeleteActor(by: .person, mac: Self.device, macName: "Scratch Mac", at: 74,
      group: UUID().uuidString.lowercased())
    _ = try await fixture.keeper.deleteItems(items, scope: .cloud, by: actor)
    #expect(try await NativeArrivalG83Passwords.disposition(entry.recordId, keeper: fixture.keeper,
      authority: fixture.authority, enabled: enabled) == (enabled ? .onlyOnThisDevice : .syncOff))
    #expect(try await fixture.passwords.cloudExport(profileID: "default") == [G83Stores.login])
  }

  @Test(arguments: ["account", "attachment"])
  func cancelledPasswordAuthorityCannotReachTheRealKeeper(_ fence: String) async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    if fence == "account" { fixture.authority.lifetime.invalidate() } else { fixture.authority.invalidate() }
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Passwords.retain([entry], keeper: fixture.keeper, authority: fixture.authority)
    }
    #expect(throws: (any Error).self) { try fixture.authority.withMutation { Issue.record("revoked final commit ran") } }
  }

  @Test func verifiedCatalogReachesTheSamePasswordKeeperBeforeRemoval() async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    let index = try await G83SignedCatalog.make(entry, subject: Self.subject)
    #expect(try await fixture.keeper.arrivalPublication(entry.versionId) == nil)
    try await NativeArrivalG83Passwords.accept([entry], index: index, subject: Self.subject,
      keeper: fixture.keeper, authority: fixture.authority)
    let accepted = try await fixture.keeper.arrivalPublication(entry.versionId)
    let publication = try #require(accepted)
    #expect(publication.generation == index.generation && publication.committedAt == 9_000)
    #expect(try await fixture.passwords.cloudExport(profileID: "default") == [G83Stores.login])
  }

  @Test(arguments: ["account", "original"])
  func mismatchedCatalogCannotAuthorizePasswordRetentionOrRemoval(_ defect: String) async throws {
    let fixture = try await G83Stores.make()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let entry = try await fixture.original()
    let index = try await G83SignedCatalog.make(entry, subject: Self.subject)
    let forged = try BackendArrivalBrowserPasswords.entry(BackendArrivalBrowserPasswords.record(entry),
      versionId: entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt + 1, keyEpoch: entry.keyEpoch)
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Passwords.accept([defect == "original" ? forged : entry], index: index,
        subject: defect == "account" ? "wrong-account" : Self.subject, keeper: fixture.keeper, authority: fixture.authority)
    }
    #expect(try await fixture.keeper.arrivalPublication(entry.versionId) == nil)
    #expect(try await fixture.passwords.cloudExport(profileID: "default") == [G83Stores.login])
  }

  @Test @MainActor func logicalSiteBindingIsOnceAndReadsActualSuppliedValues() async throws {
    let entry = try Self.entry(.siteData)
    let native = G83SitePort(entries: [entry])
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    try await owner.start(); try await owner.start()
    #expect(try await owner.capture("default") == [entry])
    #expect(native.events == ["bind", "capture:default"])
    await owner.stop(); await owner.stop()
    #expect(native.events == ["bind", "capture:default", "unbind"])
  }

  @Test @MainActor func sitePortsAreInertBeforeBinding() async throws {
    let native = G83SitePort(entries: [])
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    await #expect(throws: (any Error).self) { try await owner.capture("default") }
    #expect(native.events.isEmpty)
    await owner.stop()
    #expect(native.events.isEmpty)
  }

  @Test @MainActor func incompleteLogicalSiteStaysFailedWithItsExactReason() async throws {
    let native = G83SitePort(entries: [try Self.entry(.siteData)])
    let reason = NativeArrivalWebKitExport.Incomplete(sites: [
      .init(site: "https://not-carried.example.test", reason: .cloneUnsupported, values: 1)
    ])
    native.captureFailure = reason
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    try await owner.start()
    await #expect(throws: reason) { try await owner.capture("default") }
    #expect(native.events == ["bind", "capture:default"])
    await owner.stop()
  }

  @Test(arguments: ["profile", "kind"])
  @MainActor func siteCaptureRejectsForeignOwnerRows(_ defect: String) async throws {
    let entry = try Self.entry(defect == "kind" ? .cookie : .siteData,
      profile: defect == "profile" ? Self.profile : "default")
    let native = G83SitePort(entries: [entry])
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    try await owner.start()
    await #expect(throws: (any Error).self) { try await owner.capture("default") }
    await owner.stop()
  }

  @Test(arguments: ["record", "version", "hash", "readback"])
  @MainActor func siteReceiptNeedsTheSameOriginalAndIndependentReadback(_ defect: String) async throws {
    let entry = try Self.entry(.siteData)
    let native = G83SitePort(entries: [entry])
    native.receipt = .init(recordId: defect == "record" ? "other" : entry.recordId,
      versionId: defect == "version" ? UUID().uuidString.lowercased() : entry.versionId,
      rawSha256: defect == "hash" ? String(repeating: "0", count: 64) : entry.rawSha256)
    native.readback = defect != "readback"
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    try await owner.start()
    await #expect(throws: (any Error).self) { try await owner.place(entry) }
    await owner.stop()
  }

  @Test @MainActor func successfulSitePlacementUsesTheSameOwnerForReopenedReadback() async throws {
    let entry = try Self.entry(.siteData)
    let native = G83SitePort(entries: [entry])
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    try await owner.start()
    let receipt = try await owner.place(entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(native.events == ["bind", "place", "verify"])
    await owner.stop()
  }

  @Test @MainActor func failedBindingDoesNotUnbindAnUnacquiredOwner() async throws {
    let native = G83SitePort(entries: [])
    native.bindFailure = G83Failure.unavailable
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    await #expect(throws: G83Failure.unavailable) { try await owner.start() }
    await #expect(throws: (any Error).self) { try await owner.capture("default") }
    await owner.stop()
    #expect(native.events == ["bind"])
  }

  @Test(arguments: ["account", "attachment"])
  @MainActor func siteReadCannotReturnAfterEitherFenceRetires(_ fence: String) async throws {
    let auth = Self.authority()
    let native = G83SitePort(entries: [try Self.entry(.siteData)])
    native.afterCapture = { if fence == "account" { auth.lifetime.invalidate() } else { auth.invalidate() } }
    let owner = NativeArrivalG83SiteOwner(authority: auth, ports: native.ports())
    try await owner.start()
    await #expect(throws: (any Error).self) { try await owner.capture("default") }
    await owner.stop()
    #expect(native.events.last == "unbind")
  }

  @Test @MainActor func retirementCancelsAndDrainsOnlyItsOwnSiteWork() async throws {
    let gate = G83Barrier()
    let native = G83SitePort(entries: [])
    native.captureGate = gate
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    let unrelated = G83SitePort(entries: [])
    let other = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: unrelated.ports())
    try await owner.start(); try await other.start()
    let read = Task { try await owner.capture("default") }
    await gate.entered()
    let stop = Task { await owner.stop() }
    await native.unbound()
    let secondStop = Task { await owner.stop() }
    #expect(native.events.last == "unbind")
    #expect(unrelated.events == ["bind"])
    await gate.release()
    await #expect(throws: (any Error).self) { try await read.value }
    await stop.value
    await secondStop.value
    #expect(try await other.capture("default").isEmpty)
    await other.stop()
  }

  @Test @MainActor func stopDuringBindingDrainsAndUnbindsTheCompletedAttempt() async throws {
    let gate = G83Barrier(), native = G83SitePort(entries: [])
    native.bindGate = gate
    let owner = NativeArrivalG83SiteOwner(authority: Self.authority(), ports: native.ports())
    let start = Task { try await owner.start() }
    await gate.entered()
    let stop = Task { await owner.stop() }
    await gate.cancelled()
    await gate.release()
    await #expect(throws: (any Error).self) { try await start.value }
    await stop.value
    #expect(native.events == ["bind", "unbind"])
  }

  @Test func workDrainRejectsNewWorkAfterItsAcceptedOperationsFinish() async throws {
    let work = NativeArrivalB7OwnerWork(), gate = G83Barrier()
    let task = Task { try await work.perform { await gate.pause(); return 4 } }
    await gate.entered()
    let stop = Task { await work.stop() }
    // A second task awaiting stop does not revoke an unrelated account or process.
    await gate.release()
    _ = await task.result
    await stop.value
    await #expect(throws: (any Error).self) { try await work.perform { 5 } }
  }

  @Test func restrictedHistoryRefusesBeforeAnyUnscopedOwnerEnumeration() async throws {
    let reads = Mutex(0)
    let owners = BackendArrivalHistory.Category.allCases.map { category in
      Self.historyOwner(category, read: { reads.withLock { $0 += 1 }; return [] })
    }
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Inventory.historyCounts(owners, scope: Self.scope(projects: ["one"]), projectID: "one")
    }
    #expect(reads.withLock { $0 } == 0)
  }

  @Test func scopedHistoryBuildsEveryPartitionBeforeReadingAndKeepsBinOut() async throws {
    let events = Mutex<[String]>([])
    let owners = BackendArrivalHistory.Category.allCases.map { category in
      Self.historyOwner(category, read: { events.withLock { $0.append("ACCOUNT") }; throw G83Failure.unavailable })
        .withArrivalScope { scope in
          guard scope.projects == Set(["one"]) else { throw G83Failure.unavailable }
          events.withLock { $0.append("scope") }
          return Self.historyOwner(category, read: { events.withLock { $0.append("selected") }; return [] })
        }
    }
    let counts = try await NativeArrivalG83Inventory.historyCounts(owners, scope: Self.scope(projects: ["one"]), projectID: "one")
    #expect(counts.items == .zero && counts.bytes == .zero)
    let actual = events.withLock { $0 }
    #expect(actual == Array(repeating: "scope", count: 6) + Array(repeating: "selected", count: 6))
    // No manual owner or Bin capability is passed to the current-count supplier.
    #expect(!actual.contains("ACCOUNT"))
  }

  @Test func requestedProjectNeverWidensToSeveralGrantedProjects() async throws {
    let reads = Mutex(0)
    let owners = BackendArrivalHistory.Category.allCases.map { category in
      Self.historyOwner(category, read: { reads.withLock { $0 += 1 }; return [] })
    }
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Inventory.historyCounts(owners, scope: Self.scope(projects: ["one", "two"]), projectID: "one")
    }
    #expect(reads.withLock { $0 } == 0)
  }

  @Test func revokedFinalGrantCannotReturnHistoryCounts() async throws {
    let active = Mutex(true)
    let owners = BackendArrivalHistory.Category.allCases.map { category in
      Self.historyOwner(category, read: { active.withLock { $0 = false }; return [] })
    }
    let scope = Self.scope(projects: nil, commit: { body in
      try active.withLock { value in guard value else { throw CancellationError() }; try body() }
    })
    await #expect(throws: (any Error).self) {
      try await NativeArrivalG83Inventory.historyCounts(owners, scope: scope, projectID: nil)
    }
  }

  @Test(arguments: 0..<7)
  @MainActor func offLegacyFreeOrMissingOwnersRemainInert(_ flags: Int) async throws {
    var reached = false
    let attachment = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: flags & 1 != 0,
      entitled: flags & 2 != 0, ownersAvailable: flags & 4 != 0) {
      reached = true
      throw G83Failure.unavailable
    }
    #expect(!reached && attachment.sourceKinds.isEmpty && attachment.placementKinds.isEmpty)
    #expect(attachment.manual == nil && attachment.source == nil && attachment.placement == nil)
    try await attachment.start(); await attachment.stop()
  }

  private static func scope(projects: Set<String>?,
    commit: @escaping @Sendable (() throws -> Void) throws -> Void = { try $0() }) -> BackendArrivalB10Scope {
    .init(subject: subject, revision: "synthetic-grant", rpc: .init(caller: .internalEngine, ownerID: "g83-scratch"),
      projects: projects, folders: nil, providers: nil, currentGrant: .init(commit: commit))
  }
  private static func historyOwner(_ category: BackendArrivalHistory.Category,
    read: @escaping @Sendable () async throws -> [ArrivalEntry]) -> BackendArrivalB7HistoryOwner {
    .init(categories: [category], inventory: {
      let rows = try await read()
      return .init(entries: rows, coverage: [.init(category: category, items: rows.count, complete: true)])
    }, filesVerified: { _ in throw G83Failure.forbiddenHistoryAction },
      mergeRetaining: { _ in throw G83Failure.forbiddenHistoryAction },
      verify: { _ in throw G83Failure.forbiddenHistoryAction },
      removal: { _ in throw G83Failure.forbiddenHistoryAction },
      changes: { throw G83Failure.forbiddenHistoryAction })
  }
}

private enum G83Failure: Error, Equatable { case unavailable, incompleteSite, forbiddenHistoryAction }

@MainActor
private final class G83SitePort {
  var events: [String] = []
  let entries: [ArrivalEntry]
  var receipt: ArrivalPlacementReceipt?
  var readback = true
  var bindFailure: (any Error)?
  var captureFailure: (any Error)?
  var afterCapture: (() -> Void)?
  var captureGate: G83Barrier?
  var bindGate: G83Barrier?
  private var unboundWaiter: CheckedContinuation<Void, Never>?
  init(entries: [ArrivalEntry]) { self.entries = entries }
  func unbound() async {
    if events.contains("unbind") { return }
    await withCheckedContinuation { unboundWaiter = $0 }
  }
  func ports() -> NativeArrivalG83SiteOwner.Ports {
    .init(bind: { [self] in
      events.append("bind")
      if let bindGate { await bindGate.pause() }
      if let bindFailure { throw bindFailure }
    }, unbind: { [self] in
      events.append("unbind")
      unboundWaiter?.resume(); unboundWaiter = nil
    }, capture: { [self] profile in
      events.append("capture:" + profile)
      if let captureGate { await captureGate.pause() }
      afterCapture?()
      if let captureFailure { throw captureFailure }
      return entries
    }, place: { [self] entry in
      events.append("place")
      return receipt ?? .init(recordId: entry.recordId, versionId: entry.versionId,
        rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }, verify: { [self] _ in events.append("verify"); return readback })
  }
}

private actor G83Barrier {
  private var enteredFlag = false
  private var released = false
  private var entrant: CheckedContinuation<Void, Never>?
  private var paused: CheckedContinuation<Void, Never>?
  private var cancellationObserved = false
  private var cancellationWaiter: CheckedContinuation<Void, Never>?
  func pause() async {
    enteredFlag = true
    entrant?.resume(); entrant = nil
    await withTaskCancellationHandler {
      if !released { await withCheckedContinuation { paused = $0 } }
    } onCancel: { Task { await self.noteCancellation() } }
  }
  private func noteCancellation() {
    cancellationObserved = true
    cancellationWaiter?.resume(); cancellationWaiter = nil
  }
  func cancelled() async {
    if !cancellationObserved { await withCheckedContinuation { cancellationWaiter = $0 } }
  }
  func entered() async {
    if !enteredFlag { await withCheckedContinuation { entrant = $0 } }
  }
  func release() { released = true; paused?.resume(); paused = nil }
}

private struct G83Stores: Sendable {
  static let device = "06844602-c05e-47d2-acd6-17e9d8dd03a5"
  static let login = BackendCloudBrowserPassword(profileId: "default", origin: "https://g83.example.test",
    username: "synthetic", password: "scratch-only password", updatedAt: 73)
  let root: URL
  let profiles: BackendBrowserProfiles
  let passwords: BackendBrowserPasswords
  let keeper: BackendProjectSecretFilesSavedDeleteOwner
  let authority: BackendArrivalW5Browser.Authority
  var keys: CloudSecretsStoreKeys {
    .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 0x52, count: 32)),
      local: SymmetricKey(data: Data(repeating: 0x34, count: 32)))
  }
  static func make() async throws -> Self {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG83-password-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await profiles.open()
    let passwords = try BackendBrowserPasswords(dataRoot: root, cipher: .init(available: { true }, decrypt: { bytes in
      let key = SymmetricKey(data: Data(repeating: 0x77, count: 32))
      let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key)
      guard let text = String(data: clear, encoding: .utf8) else { throw G83Failure.unavailable }
      return text
    }, encrypt: { text, _ in
      let key = SymmetricKey(data: Data(repeating: 0x77, count: 32))
      guard let bytes = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw G83Failure.unavailable }
      return bytes
    }), host: .init(tab: { _ in nil }, fill: { _, _, _ in false }, copy: { _ in }, reveal: { _ in }),
      requireWriter: {}, requireProfile: { try await profiles.requireProfile($0) })
    try await passwords.open(upgradeLegacy: false)
    _ = try await passwords.cloudMerge(login)
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let owners = NativeCloudBrowserPasswordsOwners.live(profiles: profiles, passwords: passwords, stateRoot: root,
      gate: { true }, removeCompared: { try await passwords.arrivalRemoveCompared($0, lifetime: authority.lifetime) },
      changes: { _ in {} }, macName: { _ in "Scratch Mac" }, serviceClock: { 1_000 }, now: { 1_000 })
    let result = Self(root: root, profiles: profiles, passwords: passwords, keeper: owners.store, authority: authority)
    await result.keeper.use(keys: result.keys)
    try await result.keeper.arrivalConfigure(deviceId: device)
    return result
  }
  func original() async throws -> ArrivalEntry {
    let originals = try await passwords.arrivalB7Capture(profiles: ["default"], deviceID: Self.device, keyEpoch: 1)
    let first = try #require(originals.first)
    let record = try BackendArrivalBrowserPasswords.record(first)
    let imported = try BackendArrivalBrowserPasswords.entry(record, versionId: UUID().uuidString.lowercased(),
      parents: [first.versionId], originDeviceId: Self.device, modifiedAt: 73, keyEpoch: 1)
    try await passwords.arrivalB7Adopt(imported)
    return imported
  }
  func reopenKeeper() -> BackendProjectSecretFilesSavedDeleteOwner {
    NativeCloudBrowserPasswordsOwners.live(profiles: profiles, passwords: passwords, stateRoot: root,
      gate: { true }, removeCompared: { try await passwords.arrivalRemoveCompared($0, lifetime: authority.lifetime) },
      changes: { _ in {} }, macName: { _ in "Scratch Mac" }, serviceClock: { 1_000 }, now: { 1_000 }).store
  }
}

/// Creates the public signature/encrypted-wire inputs, never a forgeable verified-index object.
private struct G83SignedCatalog: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
  let descriptorValue: ArrivalDescriptor
  let parts: [Int: Data]
  let signingKey: CloudPublicJWK
  let root: Data

  static func make(_ entry: ArrivalEntry, subject: String) async throws -> ArrivalVerifiedIndex {
    let proof = try ArrivalWholeSetProof.records([entry])
    let tree = try ArrivalWholeSetProof.branches([.init(id: entry.kind, summary: proof)])
    let generation = try ArrivalCounter(1)
    let inventory = ArrivalInventory(complete: true, items: try .init(proof.count), bytes: try .init(proof.bytes),
      root: tree.root, kinds: [.init(kind: entry.kind, items: try .init(proof.count), bytes: try .init(proof.bytes), root: proof.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: generation, parentGenerations: [.zero], scanComplete: true,
      kindRoots: CloudValue(.object([.init(entry.kind, .string(proof.root))])),
      counts: CloudValue(.object([.init(entry.kind, .string("1"))])), bytes: try .init(proof.bytes))
    var plaintext = try CloudArrivalWire.encode(header)
    plaintext.append(10)
    plaintext.append(try CloudArrivalWire.encode(entry))
    plaintext.append(10)
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let root = Data(repeating: 0x68, count: 32)
    let sealed = Mutex<[Int: Data]>([:])
    let bundle = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: entry.kind,
      storageClass: .secrets, keyEpoch: 1, createdBy: entry.originDeviceId, createdAt: 73, format: CloudArrivalWire.indexFormat))
    let body = plaintext
    let descriptor = try await bundle.sealIndex(rootKey: root,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
      read: { offset, maximum in
        let start = Int(offset)
        return body.subdata(in: start..<min(body.count, start + maximum))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
      emit: { part, bytes in sealed.withLock { $0[part.n] = bytes } })
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "")
    let signature = try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request))
    let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: generation,
      descriptorHash: request.descriptorHash, indexBundleIds: request.indexBundleIds,
      inventory: inventory, createdBy: entry.originDeviceId, signature: CloudSecretsCrypto.encode(signature.rawRepresentation),
      publisherSignPublicJwk: publicKey, committedAt: 9_000)
    let wire = Self(descriptorValue: descriptor, parts: sealed.withLock { $0 }, signingKey: publicKey, root: root)
    let receiver = CloudArrivalReceiver(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire)
    return try await receiver.readIndex(answer, projectId: nil)
  }
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptorValue.bundleId else { throw G83Failure.unavailable }
    return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(descriptorValue),
      descriptor: descriptorValue, authorSignPublicJwk: signingKey)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    guard descriptor == descriptorValue, let data = parts[partNumber] else { throw G83Failure.unavailable }
    return data
  }
  func authorKey(deviceId: String) async throws -> CloudPublicJWK {
    guard deviceId == descriptorValue.createdBy else { throw G83Failure.unavailable }
    return signingKey
  }
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 1 else { throw G83Failure.unavailable }
    return root
  }
  func stage(entry: ArrivalEntry) async throws { throw G83Failure.unavailable }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw G83Failure.unavailable }
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw G83Failure.unavailable }
  func abandon(entry: ArrivalEntry) async throws { throw G83Failure.unavailable }
}
