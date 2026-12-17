import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Write-only wave: these are new synthetic adapter checks, not a rerun of accepted component
/// evidence. No test reaches WebKit, Keychain, Safe Storage, a provider or a network service.
@Suite(.serialized)
final class ArrivalW5BrowserTests: Sendable {
  private static let device = "11111111-1111-4111-8111-111111111111"
  private static let version = "22222222-2222-4222-8222-222222222222"
  private static let profile = "33333333-3333-4333-8333-333333333333"
  private static let otherVersion = "44444444-4444-4444-8444-444444444444"
  private static let group = "55555555-5555-4555-8555-555555555555"

  private static func revision(_ version: String = version, parents: [String] = [], at: Int64 = 10) -> BackendArrivalBrowser.Revision {
    .init(id: version, parents: parents, deviceId: device, modifiedAt: at, keyEpoch: 1)
  }
  private static func browser(_ type: BackendArrivalBrowser.RecordType = .bookmark, profile: String = "default",
    version: String = version, file: Data? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    let path = try file.map { _ in try PortablePath(anchor: .deck, segments: ["logical-export", "project.log"]) }
    return try BackendArrivalBrowser.entry(.init(profileId: profile, recordType: type, identity: "synthetic-item",
      fields: CloudValue(.object([.init("title", .string("Synthetic record")),
        .init("autostart", .bool(true))])), file: path, deviceId: type == .tab ? device : nil),
      revision: revision(version), content: file.map { .init(bytes: Int64($0.count), sha256: CloudSyncBytes.hash($0)) }, removed: removed)
  }
  private static func history(_ category: BackendArrivalHistory.Category = .taskRun,
    files: [String] = [], removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try BackendArrivalHistory.entry(.init(category: category, id: "synthetic-run", projectId: "synthetic-project",
      value: CloudValue(.object([.init("running", .bool(true)), .init("outgoingQueue", .array([.string("synthetic")]))])),
      files: files), revision: revision(), removed: removed)
  }
  private static func login(_ profile: String = "default", password: String = "synthetic-only", updated: Double = 10) -> BackendCloudBrowserPassword {
    .init(profileId: profile, origin: "https://arrival.example.test", username: "fixture", password: password, updatedAt: updated)
  }
  private static func password(_ value: BackendCloudBrowserPassword? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    let value = value ?? login()
    let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, value.identity, .browserPassword, value)
    return try BackendArrivalBrowserPasswords.entry(record, versionId: version, parents: [], originDeviceId: device,
      modifiedAt: 10, keyEpoch: 1, removed: removed)
  }
  private static func removal(_ scope: String = "everywhere") -> ArrivalRemoval {
    .init(intentId: group, by: "ai", at: 20, scope: scope, mac: device, session: "synthetic-session",
      agent: "Synthetic agent", group: group, place: CloudValue(.object([.init("name", .string("Synthetic record"))])))
  }
  private static func entries(_ snapshot: ArrivalSourceSnapshot) async throws -> [ArrivalEntry] {
    var rows: [ArrivalEntry] = []
    for try await entry in snapshot.entries { rows.append(entry) }
    return rows
  }
  private static func place(_ entry: ArrivalEntry, on lane: BackendArrivalW5Browser, content: Data? = nil) async throws -> ArrivalPlacementReceipt {
    let bytes = try content ?? CloudArrivalWire.encode(entry.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    try await lane.stage(entry: entry)
    if !bytes.isEmpty { try await lane.write(entry: entry, offset: .zero, bytes: bytes) }
    return try await lane.verifyAndCommit(entry: entry)
  }

  @Test @MainActor func runtimeFactoryUsesTheFrozenBrowserProtocol() throws {
    let type = try #require(NSClassFromString("TDArrivalW5BrowserFactory"))
    #expect(type as? any NativeArrivalBrowserFactory.Type != nil)
    #expect(type as? any NativeArrivalCodeFactory.Type == nil)
    #expect(NativeArrivalWave.factories(discover: { $0 == "TDArrivalW5BrowserFactory" ? type : nil }).count == 1)
  }

  // Three boolean axes: seven inert combinations, one active combination.
  @Test(arguments: 0..<8)
  @MainActor func activationRequiresServiceEntitlementAndTheExistingOwner(_ flags: Int) async throws {
    let enabled = (flags & 1) != 0, entitled = (flags & 2) != 0, owner = (flags & 4) != 0
    var calls = 0
    let attachment = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: enabled, entitled: entitled, ownersAvailable: owner) {
      calls += 1
      return .init(id: "w5", sourceKinds: ["browser"], source: W5EmptySource())
    }
    #expect(calls == (enabled && entitled && owner ? 1 : 0))
    #expect(attachment.sourceKinds.isEmpty == !(enabled && entitled && owner))
    if calls == 0 {
      #expect(attachment.manual == nil && attachment.placement == nil)
      try await attachment.start(); await attachment.stop()
    }
  }

  @Test func activeAttachmentRoutesExactlyThreeKindsAndLeavesW8RemovalOwnership() async throws {
    let f = try await W5Fixture.make()
    let attachment = f.lane.attachment()
    #expect(attachment.id == "w5")
    #expect(attachment.sourceKinds == ["browser", "browser-logins", "app-history"])
    #expect(attachment.placementKinds == attachment.sourceKinds)
    #expect(attachment.payloadTypes.isEmpty && attachment.removal == nil)
    #expect(attachment.source != nil && attachment.placement != nil && attachment.manual != nil)
    await f.lane.stop()
  }

  @Test(arguments: BackendArrivalBrowser.RecordType.allCases, ["default", "33333333-3333-4333-8333-333333333333"])
  func everyBrowserTypeKeepsOriginalRevisionAndProfile(_ type: BackendArrivalBrowser.RecordType, _ profile: String) async throws {
    let entry = try Self.browser(type, profile: profile)
    let f = try await W5Fixture.make(browser: [entry])
    let snapshot = try await f.lane.snapshot(projectId: nil, kind: "browser")
    #expect(snapshot.scanComplete)
    let rows = try await Self.entries(snapshot)
    #expect(rows == [entry])
    let receipt = try await Self.place(entry, on: f.lane)
    #expect(receipt.versionId == entry.versionId && receipt.rawSha256 == entry.rawSha256)
    #expect(entry.storageClass == .secrets && entry.keyEpoch == 1)
    #expect(try await f.owner.installed(entry))
    #expect(await f.owner.activeProfile == "default")
    await f.lane.stop()
  }

  @Test(arguments: BackendArrivalHistory.Category.allCases)
  func allSixHistoryCategoriesRemainReadableAndInert(_ category: BackendArrivalHistory.Category) async throws {
    let entry = try Self.history(category)
    let f = try await W5Fixture.make(history: [entry])
    #expect(try await Self.entries(f.lane.snapshot(projectId: entry.projectId, kind: "app-history")) == [entry])
    _ = try await Self.place(entry, on: f.lane)
    #expect(await f.owner.historyProjections.count == 1)
    #expect(await f.owner.historyProjections.allSatisfy { !$0.running && !$0.enqueue && $0.readableValue.raw["outgoingQueue"].isNullish })
    #expect(await f.owner.launched == 0)
    await f.lane.stop()
  }

  @Test(arguments: ["browser", "browser-logins", "app-history"])
  func completeZeroIsExplicitAndDoesNotInferDeleteAuthority(_ kind: String) async throws {
    let f = try await W5Fixture.make()
    let snapshot = try await f.lane.snapshot(projectId: nil, kind: kind)
    #expect(snapshot.scanComplete)
    #expect(try await Self.entries(snapshot).isEmpty)
    #expect(await f.owner.removals.isEmpty)
    await f.lane.stop()
  }

  @Test(arguments: BackendArrivalBrowser.RecordType.allCases)
  func missingBrowserCoverageNeverBecomesAnEmptySuccess(_ type: BackendArrivalBrowser.RecordType) async throws {
    let f = try await W5Fixture.make()
    await f.owner.omitBrowser(type)
    await #expect(throws: ArrivalBrowserHistoryFailure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser")
    }
    await f.lane.stop()
  }

  @Test(arguments: BackendArrivalBrowser.RecordType.allCases)
  func failedBrowserCoverageNeverBecomesAnEmptySuccess(_ type: BackendArrivalBrowser.RecordType) async throws {
    let f = try await W5Fixture.make()
    await f.owner.failBrowser(type)
    await #expect(throws: ArrivalBrowserHistoryFailure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser")
    }
    await f.lane.stop()
  }

  @Test(arguments: BackendArrivalHistory.requiredCategories)
  func missingHistoryCoverageNeverClaimsThatCategoryIsHere(_ category: BackendArrivalHistory.Category) async throws {
    let f = try await W5Fixture.make()
    await f.owner.omitHistory(category)
    await #expect(throws: ArrivalBrowserHistoryFailure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "app-history")
    }
    await f.lane.stop()
  }

  @Test func incompletePasswordsAndHiddenReadableLoginsAreRefused() async throws {
    let entry = try Self.password()
    let f = try await W5Fixture.make(passwords: [entry])
    await f.owner.setPasswordsComplete(false)
    await #expect(throws: BackendArrivalBrowserPasswords.Failure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser-logins")
    }
    await f.owner.setPasswordsComplete(true)
    await f.owner.hidePasswordInventory()
    await #expect(throws: BackendArrivalBrowserPasswords.Failure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser-logins")
    }
    await f.lane.stop()
  }

  @Test func unknownProfileNeverFallsBackToTheActiveProfile() async throws {
    let f = try await W5Fixture.make()
    await f.owner.removeLocalProfile(Self.profile)
    let entry = try Self.browser(.cookie, profile: Self.profile)
    await #expect(throws: (any Error).self) { _ = try await Self.place(entry, on: f.lane) }
    #expect(await f.owner.merges == 0)
    #expect(await f.owner.activeProfile == "default")
    await f.lane.stop()
  }

  @Test func logicalLockedStateMustAppearInTheFullRevisionInventory() async throws {
    let cookie = try Self.browser(.cookie)
    let f = try await W5Fixture.make(browser: [cookie])
    await f.owner.hideBrowserInventory()
    await #expect(throws: ArrivalBrowserHistoryFailure.incompleteInventory) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser")
    }
    await f.lane.stop()
  }

  @Test func archivedFilesUsePinnedBoundedReadsAndVerifiedStaging() async throws {
    let bytes = Data(repeating: 91, count: 4096)
    let entry = try Self.browser(.screenshot, file: bytes)
    let f = try await W5Fixture.make(browser: [entry], content: [entry.recordId: bytes])
    _ = try await f.lane.snapshot(projectId: nil, kind: "browser")
    let read = try await f.lane.read(entry: entry, offset: .zero, maximumBytes: Int.max)
    #expect(read == bytes && read.count <= CloudArrivalBundle.readBufferBytes)
    _ = try await Self.place(entry, on: f.lane, content: bytes)
    #expect(await f.owner.finishedContent == [entry.recordId])
    #expect(try await f.owner.installed(entry))
    #expect(await f.owner.launched == 0)
    await f.lane.stop()
  }

  @Test(arguments: [false, true])
  func incompleteOrCorruptFileBytesCannotEarnAReceipt(_ corrupt: Bool) async throws {
    let bytes = Data([7, 8, 9])
    let entry = try Self.browser(.download, file: bytes)
    let f = try await W5Fixture.make()
    try await f.lane.stage(entry: entry)
    try await f.lane.write(entry: entry, offset: .zero, bytes: corrupt ? Data([7, 8, 0]) : Data([7]))
    await #expect(throws: BackendArrivalW5Browser.Failure.incompleteContent) {
      _ = try await f.lane.verifyAndCommit(entry: entry)
    }
    #expect(await f.owner.merges == 0)
    try await f.lane.abandon(entry: entry)
    #expect(await f.owner.staging.isEmpty)
    await f.lane.stop()
  }

  @Test func linkedHistoryFilesMustVerifyBeforeTheRowCanBePlaced() async throws {
    let entry = try Self.history(.scrape, files: ["project-log"])
    let f = try await W5Fixture.make()
    await #expect(throws: ArrivalBrowserHistoryFailure.verificationFailed) { _ = try await Self.place(entry, on: f.lane) }
    #expect(await f.owner.merges == 0)
    try await f.lane.abandon(entry: entry)
    await f.owner.verifyFile("project-log")
    _ = try await Self.place(entry, on: f.lane)
    #expect(try await f.owner.installed(entry))
    await f.lane.stop()
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff], ["browser", "browser-logins", "app-history"])
  func durableLocalChoicesPreserveKnownCloudEntriesAndPreventWrites(_ mark: ArrivalLocalDisposition, _ kind: String) async throws {
    let entry = try kind == "browser" ? Self.browser() : kind == "browser-logins" ? Self.password() : Self.history()
    let f = try await W5Fixture.make(browser: kind == "browser" ? [entry] : [],
      passwords: kind == "browser-logins" ? [entry] : [], history: kind == "app-history" ? [entry] : [])
    await f.owner.setDisposition(mark)
    try await f.lane.published.accept(entries: [entry], projectId: entry.projectId, generation: try .init(1), complete: true)
    #expect(try await Self.entries(f.lane.snapshot(projectId: entry.projectId, kind: kind)) == [entry])
    await #expect(throws: (any Error).self) { _ = try await Self.place(entry, on: f.lane) }
    #expect(await f.owner.merges == 0)
    #expect(await f.owner.removals.isEmpty)
    await f.lane.stop()
  }

  @Test func publishedComparisonUsesVerifiedFullEntriesInsteadOfTheSuppliersClaim() async throws {
    let original = try Self.browser()
    let changed = try Self.browser(version: Self.otherVersion)
    let f = try await W5Fixture.make(browser: [changed])
    await f.owner.setDisposition(.onlyOnThisDevice)
    // The fixture's original isPublished callbacks deliberately always return true.
    try await f.lane.published.accept(entries: [original], projectId: nil, generation: try .init(2), complete: true)
    #expect(await f.lane.published.contains(original))
    #expect(await f.lane.published.contains(changed) == false)
    await #expect(throws: ArrivalBrowserHistoryFailure.localCopySuppressed) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser")
    }
    await #expect(throws: BackendArrivalW5Browser.Failure.invalidEntry) {
      try await f.lane.published.accept(entries: [], projectId: nil, generation: try .init(1), complete: true)
    }
    await f.lane.stop()
  }

  @Test func accountCatalogIncludesProjectHistoryAndNewerAccountPagesReplaceOldProof() async throws {
    let bookmark = try Self.browser(), history = try Self.history()
    let f = try await W5Fixture.make()
    try await f.lane.published.accept(entries: [bookmark, history], projectId: nil, generation: try .init(1), complete: true)
    #expect(await f.lane.published.contains(bookmark))
    #expect(await f.lane.published.contains(history))
    try await f.lane.published.accept(entries: [history], projectId: history.projectId, generation: try .init(1), complete: true)
    try await f.lane.published.accept(entries: [bookmark], projectId: nil, generation: try .init(2), complete: true)
    #expect(await f.lane.published.contains(history) == false)
    #expect(await f.lane.published.contains(bookmark))
    // Replaying the identical older scoped proof does not make it current again.
    try await f.lane.published.accept(entries: [history], projectId: history.projectId, generation: try .init(1), complete: true)
    #expect(await f.lane.published.contains(history) == false)
    await f.lane.stop()
  }

  @Test func scopedRemovalPreservesAttributionAndNeverControlsALiveTab() async throws {
    let entry = try Self.browser(.tab)
    let removed = try Self.browser(.tab, removed: Self.removal())
    let f = try await W5Fixture.make(browser: [entry])
    _ = try await Self.place(entry, on: f.lane)
    _ = try await f.lane.applyRemoval(removed)
    #expect(await f.owner.removals == [removed])
    #expect(await f.owner.removals.first?.removed?.session == "synthetic-session")
    #expect(await f.owner.launched == 0)
    #expect(await f.owner.activeProfile == "default")
    #expect(await f.owner.binned.count == 1)
    await f.lane.stop()
  }

  @Test func cloudOnlyRemovalKeepsTheLocalCopyAndSetsTheOwnersMark() async throws {
    let entry = try Self.browser()
    let removed = try Self.browser(removed: Self.removal("cloud"))
    let f = try await W5Fixture.make()
    _ = try await Self.place(entry, on: f.lane)
    _ = try await f.lane.applyRemoval(removed)
    #expect(try await f.owner.installed(entry))
    #expect(try await f.lane.disposition(entry) == .onlyOnThisDevice)
    await f.lane.stop()
  }

  @Test func accountSwitchAtTheActualWriterLeaseCancelsTheCommit() async throws {
    let f = try await W5Fixture.make()
    let entry = try Self.browser()
    await f.owner.holdNextMerge()
    let work = Task { try await Self.place(entry, on: f.lane) }
    await f.owner.waitForHeldMerge()
    f.sharedLifetime.invalidate()
    await f.owner.releaseMerge()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await f.owner.merges == 0)
    await f.lane.stop()
  }

  @Test func stopAtTheActualWriterLeaseCancelsWithoutRevokingAnotherAttachment() async throws {
    let f = try await W5Fixture.make()
    await f.owner.holdNextMerge()
    let work = Task { try await Self.place(Self.browser(), on: f.lane) }
    await f.owner.waitForHeldMerge()
    await f.lane.stop()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await f.owner.merges == 0)
    try f.sharedLifetime.check()
  }

  @Test func abandonmentCannotRaceAnActiveOwnerCommit() async throws {
    let entry = try Self.browser()
    let f = try await W5Fixture.make()
    await f.owner.holdNextMerge()
    let work = Task { try await Self.place(entry, on: f.lane) }
    await f.owner.waitForHeldMerge()
    await #expect(throws: BackendArrivalW5Browser.Failure.busy) { try await f.lane.abandon(entry: entry) }
    await f.owner.releaseMerge()
    _ = try await work.value
    #expect(try await f.owner.installed(entry))
    await f.lane.stop()
  }

  @Test func snapshotCursorAndAllPortsRejectAfterStop() async throws {
    let entry = try Self.browser()
    let f = try await W5Fixture.make(browser: [entry])
    let snapshot = try await f.lane.snapshot(projectId: nil, kind: "browser")
    let manual = try #require(f.lane.attachment().manual)
    await f.lane.stop(); await f.lane.stop()
    await #expect(throws: CancellationError.self) { _ = try await Self.entries(snapshot) }
    await #expect(throws: CancellationError.self) { _ = try await f.lane.read(entry: entry, offset: .zero, maximumBytes: 1) }
    await #expect(throws: CancellationError.self) { _ = try await manual.contents() }
    #expect(await f.owner.stops == 1)
  }

  @Test func startOwnsOneObservationAndUsesTheCommonSourceChangeDoor() async throws {
    let f = try await W5Fixture.make()
    try await f.lane.start(); try await f.lane.start()
    #expect(await f.owner.starts == 1)
    #expect(await f.owner.changedKinds.count == 3)
    await f.owner.emit("browser")
    await f.owner.waitForChanges(4)
    #expect(await f.owner.changedKinds.last == "browser")
    await f.lane.stop()
    #expect(await f.owner.observationDetached)
    await #expect(throws: CancellationError.self) { try await f.lane.event("arrival.changed") }
  }

  @Test func malformedSourceEventsReportAFixedFailure() async throws {
    let f = try await W5Fixture.make()
    try await f.lane.start()
    await f.owner.emit("foreign-kind")
    await f.owner.waitForFailure()
    #expect(await f.owner.failures == [.sourceObservation])
    await f.lane.stop()
  }

  @Test func burstCoalescingKeepsEveryKindAndStopFinishesTheConsumer() async throws {
    let pending = NativeArrivalW5BrowserPendingKinds()
    try await pending.send("app-history")
    for _ in 0..<100 { try await pending.send("browser") }
    try await pending.send("browser-logins")
    var seen: Set<String> = []
    for _ in 0..<3 { if let kind = try await pending.next() { seen.insert(kind) } }
    #expect(seen == BackendArrivalW5Browser.kinds)
    await pending.stop()
    #expect(try await pending.next() == nil)
  }

  @Test func manualVersionOperationsStayWithTheirExistingOwners() async throws {
    let f = try await W5Fixture.make()
    let manual = try #require(f.lane.attachment().manual)
    _ = try await manual.owners()
    _ = try await manual.contents()
    #expect(try await manual.open("fixture", "revision") == Data([1, 2, 3]))
    try await manual.useVersion("fixture", "revision")
    #expect(await f.owner.manualCalls == ["owners", "contents", "open", "useVersion"])
    await f.lane.stop()
  }

  @Test func toolsUseScopedCountsAndTheExistingApprovalDoorWithoutManualAccess() async throws {
    let f = try await W5Fixture.make()
    let definitions = try await f.lane.definitions(access: f.access)
    #expect(definitions.count == 2 && definitions.allSatisfy(\.hasHandler))
    for tool in definitions {
      _ = try await tool.handler(f.context(definitions), .object([.init("kind", .string("browser"))]))
    }
    #expect(await f.owner.toolReads == 1)
    #expect(await f.owner.consentTiers == [.read, .act])
    #expect(await f.owner.manualCalls.isEmpty)
    #expect(await f.owner.changedKinds == ["browser"])
    await f.lane.stop()
  }

  @Test(arguments: ["bin", "allowBin", "generation", "version"])
  func toolsCannotSelectTheBinOrReadVersions(_ key: String) async throws {
    let f = try await W5Fixture.make()
    let definitions = try await f.lane.definitions(access: f.access)
    let tool = try #require(definitions.first)
    await #expect(throws: (any Error).self) {
      _ = try await tool.handler(f.context(definitions), .object([.init("kind", .string("browser")), .init(key, .string("true"))]))
    }
    #expect(await f.owner.toolReads == 0)
    #expect(await f.owner.manualCalls.isEmpty)
    await f.lane.stop()
  }

  @Test func toolGrantsAreRecheckedAfterConsentSuspends() async throws {
    let f = try await W5Fixture.make()
    await f.owner.revokeAtConsent()
    let definitions = try await f.lane.definitions(access: f.access)
    let retry = try #require(definitions.last)
    await #expect(throws: (any Error).self) {
      _ = try await retry.handler(f.context(definitions), .object([.init("kind", .string("browser"))]))
    }
    #expect(await f.owner.changedKinds.isEmpty)
    await f.lane.stop()
  }

  @Test func loginConflictIsEncryptedBeforeTheAdapterRefusesPlacement() async throws {
    let local = try Self.password()
    let incoming = try Self.password(Self.login(password: "other-synthetic-only"))
    let f = try await W5Fixture.make(passwords: [local])
    await #expect(throws: BackendArrivalBrowserPasswords.Failure.conflict) { _ = try await Self.place(incoming, on: f.lane) }
    let retained = try #require(await f.owner.encryptedConflicts.first)
    let plain = try CloudArrivalWire.encode(incoming)
    #expect(retained != plain && retained.range(of: Data("other-synthetic-only".utf8)) == nil)
    #expect(try await f.owner.decryptConflict(retained) == plain)
    await f.lane.stop()
  }

  @Test func failedWriterReadbackNeverReturnsAPlacementReceipt() async throws {
    let f = try await W5Fixture.make()
    await f.owner.refuseVerification()
    await #expect(throws: ArrivalBrowserHistoryFailure.verificationFailed) {
      _ = try await Self.place(Self.browser(), on: f.lane)
    }
    await f.lane.stop()
  }

  @Test func logicalLoginIsResealedWithTheDestinationKeyAndComparedBeforeRemoval() async throws {
    let a = try W5Vault(), b = try W5Vault()
    defer { a.removeScratch(); b.removeScratch() }
    try await a.passwords.open(upgradeLegacy: false)
    try await b.passwords.open(upgradeLegacy: false)
    try await b.profiles.open()
    let value = Self.login()
    _ = try await a.passwords.cloudMerge(value)
    let keeper = b.nativeOwners().store
    await keeper.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(size: .bits256), local: SymmetricKey(size: .bits256)))
    let incoming = try Self.password(value)
    let f = try await W5Fixture.make(passwords: [incoming], passwordStore: keeper)
    _ = try await Self.place(incoming, on: f.lane)
    let snapshot = try await f.lane.snapshot(projectId: nil, kind: "browser-logins")
    #expect(try await Self.entries(snapshot) == [incoming])
    let sourceBytes = try Data(contentsOf: a.passwords.file), targetBytes = try Data(contentsOf: b.passwords.file)
    #expect(sourceBytes != targetBytes && targetBytes.range(of: Data(value.password.utf8)) == nil)
    #expect(try await b.passwords.arrivalRemoveCompared(Self.login(updated: 11), lifetime: .init()) == false)
    #expect(try await b.passwords.arrivalRemoveCompared(value, lifetime: .init()))
    #expect(try await b.logical.capture().isEmpty)
    await f.lane.stop()
    await keeper.use(keys: nil)
  }

  @Test func unavailableLogicalPasswordStoreCannotClaimACompleteZero() async throws {
    let vault = try W5Vault(available: false)
    defer { vault.removeScratch() }
    let f = try await W5Fixture.make(passwordStore: vault.logical)
    await #expect(throws: CloudFailure.secretsLocked) {
      _ = try await f.lane.snapshot(projectId: nil, kind: "browser-logins")
    }
    await f.lane.stop()
  }

  @Test func passwordSaveComparedRemoveAndClearAreObservedWithoutValues() async throws {
    let vault = try W5Vault()
    defer { vault.removeScratch() }
    try await vault.passwords.open(upgradeLegacy: false)
    let changes = await vault.passwords.arrivalChanges()
    var iterator = changes.makeAsyncIterator()
    _ = try await vault.passwords.cloudMerge(Self.login())
    #expect(await iterator.next() != nil)
    #expect(try await vault.passwords.arrivalRemoveCompared(Self.login(), lifetime: .init()))
    #expect(await iterator.next() != nil)
    _ = try await vault.passwords.forgetAll()
    #expect(await iterator.next() != nil)
    let waiter = Task { var pull = changes.makeAsyncIterator(); return await pull.next() == nil }
    waiter.cancel()
    #expect(await waiter.value)
  }

  @Test func cancelledAccountCannotUseTheRealComparedPasswordWriter() async throws {
    let vault = try W5Vault()
    defer { vault.removeScratch() }
    try await vault.passwords.open(upgradeLegacy: false)
    _ = try await vault.passwords.cloudMerge(Self.login())
    let lifetime = CloudArrivalWriteLifetime()
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) {
      _ = try await vault.passwords.arrivalRemoveCompared(Self.login(), lifetime: lifetime)
    }
    #expect(try await vault.logical.capture().count == 1)
  }

  @Test @MainActor func oldPresentationDetachCannotClearTheNewAccountsKeeper() async throws {
    let a = try W5Vault(), b = try W5Vault()
    defer { a.removeScratch(); b.removeScratch() }
    let presentation = NativeArrivalWavePresentation()
    let first = NativeArrivalW5BrowserPresentationLease(a.nativeOwners(), presentation: presentation)
    let secondOwners = b.nativeOwners()
    try first.publish()
    presentation.browserPasswords = secondOwners
    first.detach()
    #expect(presentation.browserPasswords?.store === secondOwners.store)
    let second = NativeArrivalW5BrowserPresentationLease(secondOwners, presentation: presentation)
    second.detach()
    #expect(presentation.browserPasswords == nil)
  }
}

private struct W5EmptySource: ArrivalSourcePort {
  func snapshot(projectId: String?, kind: String) throws -> ArrivalSourceSnapshot {
    .init(scanComplete: true, entries: AsyncThrowingStream { $0.finish() })
  }
  func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data { throw ArrivalFailure.unavailable }
}

private struct W5Fixture: Sendable {
  let owner: W5Owner
  let lane: BackendArrivalW5Browser
  let sharedLifetime: CloudArrivalWriteLifetime

  static func make(browser: [ArrivalEntry] = [], passwords: [ArrivalEntry] = [], history: [ArrivalEntry] = [],
    content: [String: Data] = [:], passwordStore: (any CloudSecretsLogicalStore)? = nil) async throws -> Self {
    let shared = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW5Browser.Authority(lifetime: shared, current: {})
    let owner = try W5Owner(browser: browser, passwords: passwords, history: history, content: content, authority: authority)
    let locked = BackendArrivalBrowserPasswords.LockedState(ports: .init(authorize: { try await authority.check() },
      requireProfile: { try await owner.requireProfile($0) }, capture: { try await owner.lockedCapture($0) },
      place: { try await owner.mergeEntry($0) }, verify: { try await owner.installed($0) }))
    let browserPorts = BackendArrivalBrowser.Ports(inventory: { try await owner.browserInventory() },
      authorize: { try await authority.check() }, localProfiles: { await owner.profiles.sorted() },
      requireProfile: { try await owner.requireProfile($0) }, disposition: { _ in await owner.mark },
      isPublished: { _ in true }, readContent: { try await owner.readContent($0, offset: $1, maximum: $2) },
      mergeRetaining: { try await owner.mergeBrowser($0) }, verify: { try await owner.installed($0.entry) },
      removal: { try await owner.remove($0) }, locked: locked)
    let passwordPorts = BackendArrivalBrowserPasswords.Ports(store: passwordStore ?? owner,
      inventory: { await owner.passwordInventory() }, authorize: { try await authority.check() },
      disposition: { _ in await owner.mark }, isPublished: { _ in true },
      retainConflict: { try await owner.retainConflict($0) }, removal: { try await owner.remove($0) })
    let historyPorts = BackendArrivalHistory.Ports(inventory: { try await owner.historyInventory() },
      authorize: { try await authority.check() }, disposition: { _ in await owner.mark }, isPublished: { _ in true },
      filesVerified: { await owner.filesVerified($0) }, mergeRetaining: { try await owner.mergeHistory($0) },
      verify: { try await owner.installed($0.entry) }, removal: { try await owner.remove($0) })
    let contentPorts = BackendArrivalW5Browser.Content(stage: { try await owner.stageFile($0, authority: $1) },
      write: { try await owner.writeFile($0, offset: $1, bytes: $2, authority: $3) },
      finish: { try await owner.finishFile($0, authority: $1) }, abandon: { await owner.abandonFile($0) })
    let manual = BackendArrivalComposition.ManualAccess(owners: {
      await owner.manual("owners")
      return ["browser": owner, "browser-logins": owner, "app-history": owner]
    }, contents: { await owner.manual("contents"); return [] }, open: { _, _ in
      await owner.manual("open"); return Data([1, 2, 3])
    }, useVersion: { _, _ in await owner.manual("useVersion") })
    let tools = BackendArrivalW5Browser.ToolPorts(scope: { _, scope in try await owner.toolScope(scope) },
      currentCounts: { _, scope in try await owner.toolCounts(scope) })
    let ports = BackendArrivalW5Browser.Owners(browser: browserPorts, passwords: passwordPorts,
      history: historyPorts, content: contentPorts, manual: manual, tools: tools,
      start: { await owner.start() }, changes: { await owner.changeStream() },
      changed: { await owner.changed($0) }, event: { await owner.event($0) },
      catalog: { _, _ in await owner.event("catalog") }, failure: { await owner.failure($0) },
      stop: { await owner.stop() })
    return .init(owner: owner, lane: BackendArrivalW5Browser(owners: ports, authority: authority), sharedLifetime: shared)
  }

  var access: BackendDeckToolsAppAccess {
    BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "synthetic-session") },
      knownFolder: { _, value in value }, session: { _, _ in .null }, runnableProject: { _, value in value },
      rpc: { _ in throw ArrivalFailure.unavailable },
      authorize: { _, _, _, tier, _, _ in await owner.consent(tier) }, record: { _, _, _, _ in })
  }
  func context(_ definitions: [BackendDeckToolsDefinition]) -> BackendMCPCallContext {
    .init(sessionID: "synthetic-session", machineID: "", projectRoot: nil, attended: true,
      allowedTools: Set(definitions.map(\.id)), allowedTiers: [.read, .act], cancellation: .init())
  }
}

/// Stand-in for the actual per-profile writer and encrypted conflict keeper. All state is
/// synthetic; the lease suspension is explicit, so cancellation assertions need no sleeps.
private actor W5Owner: CloudSecretsLogicalStore, CloudDeleteOwning {
  nonisolated let sourceId = BackendCloudBrowserPasswordsDomain.source
  nonisolated let inventoryRow = "I22"
  nonisolated let domain = CloudSecretsDomain.browserPassword
  private let authority: BackendArrivalW5Browser.Authority
  private let conflictKey = SymmetricKey(size: .bits256)
  private var browserEntries: [ArrivalEntry]
  private var lockedEntries: [ArrivalEntry]
  private var historyEntries: [ArrivalEntry]
  private var passwordEntries: [ArrivalEntry]
  private var localLogins: [String: CloudSecretRecord] = [:]
  private let sourceContent: [String: Data]
  var profiles: Set<String> = ["default", "33333333-3333-4333-8333-333333333333"]
  let activeProfile = "default"
  let launched = 0
  var mark = ArrivalLocalDisposition.required
  private var omittedBrowser: BackendArrivalBrowser.RecordType?
  private var failedBrowser: BackendArrivalBrowser.RecordType?
  private var omittedHistory: BackendArrivalHistory.Category?
  private var passwordsComplete = true
  private var values: [String: ArrivalEntry] = [:]
  private var verifiedFiles: Set<String> = []
  var historyProjections: [BackendArrivalHistory.Restoration] = []
  var staging: [String: Data] = [:]
  var finishedContent: [String] = []
  var encryptedConflicts: [Data] = []
  var removals: [ArrivalEntry] = []
  var binned: [ArrivalEntry] = []
  var versions: [ArrivalEntry] = []
  var merges = 0
  var starts = 0
  var stops = 0
  var changedKinds: [String] = []
  var failures: [BackendArrivalW5Browser.Failure] = []
  var manualCalls: [String] = []
  var toolReads = 0
  var consentTiers: [BackendMCPTier] = []
  private var denyTools = false
  private var denyAfterConsent = false
  private var shouldVerify = true
  private var continuation: AsyncThrowingStream<String, Error>.Continuation?
  private let detached = Mutex(false)
  var observationDetached: Bool { detached.withLock { $0 } }
  private var changeWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
  private var failureWaiters: [CheckedContinuation<Void, Never>] = []
  private var holding = false
  private var held = false
  private var heldWaiters: [CheckedContinuation<Void, Never>] = []
  private var mergeWaiter: CheckedContinuation<Void, Never>?

  init(browser: [ArrivalEntry], passwords: [ArrivalEntry], history: [ArrivalEntry], content: [String: Data],
    authority: BackendArrivalW5Browser.Authority) throws {
    browserEntries = browser; historyEntries = history; passwordEntries = passwords; sourceContent = content
    lockedEntries = try browser.filter { try BackendArrivalBrowser.record($0).recordType.lockedState }
    self.authority = authority
    for entry in passwords { localLogins[entry.recordId] = try BackendArrivalBrowserPasswords.record(entry) }
  }

  func browserInventory() throws -> BackendArrivalBrowser.Inventory {
    let records = try browserEntries.map(BackendArrivalBrowser.record)
    let coverage = profiles.sorted().flatMap { profile in
      BackendArrivalBrowser.RecordType.allCases.filter { $0 != omittedBrowser }.map { type in
        BackendArrivalBrowser.Coverage(profileId: profile, recordType: type,
          items: records.filter { $0.profileId == profile && $0.recordType == type }.count, complete: type != failedBrowser)
      }
    }
    return .init(profiles: profiles.sorted(), entries: browserEntries, coverage: coverage, complete: true)
  }
  func historyInventory() throws -> BackendArrivalHistory.Inventory {
    let records = try historyEntries.map(BackendArrivalHistory.record)
    return .init(entries: historyEntries, coverage: BackendArrivalHistory.Category.allCases.filter { $0 != omittedHistory }.map { category in
      .init(category: category, items: records.filter { $0.category == category }.count, complete: true)
    })
  }
  func passwordInventory() -> BackendArrivalBrowserPasswords.Inventory {
    .init(entries: passwordEntries, complete: passwordsComplete)
  }
  func requireProfile(_ id: String) throws {
    guard profiles.contains(id) else { throw ArrivalFailure.unavailable }
  }
  func lockedCapture(_ id: String) throws -> [ArrivalEntry] {
    try requireProfile(id)
    return try lockedEntries.filter { try BackendArrivalBrowser.record($0).profileId == id }
  }
  func omitBrowser(_ type: BackendArrivalBrowser.RecordType) { omittedBrowser = type }
  func failBrowser(_ type: BackendArrivalBrowser.RecordType) { failedBrowser = type }
  func omitHistory(_ category: BackendArrivalHistory.Category) { omittedHistory = category }
  func setPasswordsComplete(_ value: Bool) { passwordsComplete = value }
  func hidePasswordInventory() { passwordEntries = [] }
  func hideBrowserInventory() { browserEntries = [] }
  func removeLocalProfile(_ id: String) { profiles.remove(id) }
  func setDisposition(_ value: ArrivalLocalDisposition) { mark = value }
  func verifyFile(_ id: String) { verifiedFiles.insert(id) }
  func refuseVerification() { shouldVerify = false }
  func filesVerified(_ record: BackendArrivalHistory.Record) -> Bool { record.files.allSatisfy(verifiedFiles.contains) }

  func mergeEntry(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    if holding {
      held = true
      for waiter in heldWaiters { waiter.resume() }; heldWaiters.removeAll()
      await withCheckedContinuation { mergeWaiter = $0 }
    }
    try await authority.check()
    // This is the actual synthetic writer's lease, rather than an async preflight assertion.
    return try authority.withMutation {
      if let replaced = values[entry.recordId], replaced != entry { versions.append(replaced) }
      values[entry.recordId] = entry
      merges += 1
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256,
        normalizedSha256: entry.normalizedSha256)
    }
  }
  func mergeBrowser(_ restoration: BackendArrivalBrowser.Restoration) async throws -> ArrivalPlacementReceipt {
    #expect(restoration.readableFields.raw["autostart"].isNullish)
    return try await mergeEntry(restoration.entry)
  }
  func mergeHistory(_ restoration: BackendArrivalHistory.Restoration) async throws -> ArrivalPlacementReceipt {
    let receipt = try await mergeEntry(restoration.entry)
    historyProjections.append(restoration)
    return receipt
  }
  func installed(_ entry: ArrivalEntry) throws -> Bool { shouldVerify && values[entry.recordId] == entry }
  func readContent(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) throws -> Data {
    guard let bytes = sourceContent[entry.recordId], CloudSyncBytes.hash(bytes) == entry.rawSha256,
      offset.value <= Int64(bytes.count) else { throw ArrivalFailure.unavailable }
    let start = Int(offset.value)
    return bytes.subdata(in: start..<min(start + maximum, bytes.count))
  }
  func stageFile(_ entry: ArrivalEntry, authority: BackendArrivalW5Browser.Authority) throws {
    try authority.withMutation { staging[entry.recordId] = Data() }
  }
  func writeFile(_ entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data, authority: BackendArrivalW5Browser.Authority) throws {
    try authority.withMutation {
      guard staging[entry.recordId]?.count == Int(offset.value) else { throw ArrivalFailure.invalidWire }
      staging[entry.recordId]?.append(bytes)
    }
  }
  func finishFile(_ entry: ArrivalEntry, authority: BackendArrivalW5Browser.Authority) throws {
    try authority.withMutation {
      guard let bytes = staging[entry.recordId], CloudSyncBytes.hash(bytes) == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      finishedContent.append(entry.recordId)
    }
  }
  func abandonFile(_ entry: ArrivalEntry) { staging[entry.recordId] = nil }

  func capture() -> [CloudSecretRecord] { localLogins.values.sorted { $0.recordId < $1.recordId } }
  func validate(_ record: CloudSecretRecord) throws {
    let value = try BackendCloudSecretsRecords.decode(BackendCloudBrowserPassword.self, record,
      source: sourceId, domain: domain)
    try value.validate(); try requireProfile(value.profileId)
  }
  func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try validate(record)
    try await authority.check()
    return try authority.withMutation {
      if let previous = localLogins[record.recordId] { return previous == record ? .alreadyPresent : .keptBoth }
      localLogins[record.recordId] = record
      return .applied
    }
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) throws -> Bool {
    shouldVerify && localLogins[record.recordId] == record
  }
  func retainConflict(_ entry: ArrivalEntry) throws {
    let plain = try CloudArrivalWire.encode(entry)
    guard let sealed = try AES.GCM.seal(plain, using: conflictKey).combined else { throw ArrivalFailure.unavailable }
    try authority.withMutation { encryptedConflicts.append(sealed) }
  }
  func decryptConflict(_ bytes: Data) throws -> Data { try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: conflictKey) }
  func remove(_ entry: ArrivalEntry) throws {
    try authority.withMutation {
      guard let removal = entry.removed, removal.scope != nil else { throw ArrivalFailure.invalidWire }
      removals.append(entry)
      if removal.scope == "cloud" { mark = .onlyOnThisDevice }
      else { if let value = values.removeValue(forKey: entry.recordId) { binned.append(value) } }
    }
  }

  func holdNextMerge() { holding = true }
  func waitForHeldMerge() async {
    if held { return }
    await withCheckedContinuation { heldWaiters.append($0) }
  }
  func releaseMerge() { holding = false; mergeWaiter?.resume(); mergeWaiter = nil }
  func start() { starts += 1 }
  func stop() {
    stops += 1
    releaseMerge()
    continuation?.finish(); continuation = nil
  }
  func changeStream() -> AsyncThrowingStream<String, Error> {
    let pair = AsyncThrowingStream<String, Error>.makeStream()
    pair.continuation.onTermination = { [self] _ in detached.withLock { $0 = true } }
    continuation = pair.continuation
    return pair.stream
  }
  func emit(_ kind: String) { continuation?.yield(kind) }
  func changed(_ kind: String) {
    changedKinds.append(kind)
    let ready = changeWaiters.filter { $0.0 <= changedKinds.count }
    changeWaiters.removeAll { $0.0 <= changedKinds.count }
    for (_, waiter) in ready { waiter.resume() }
  }
  func waitForChanges(_ count: Int) async {
    if changedKinds.count >= count { return }
    await withCheckedContinuation { changeWaiters.append((count, $0)) }
  }
  func event(_ type: String) {}
  func failure(_ value: BackendArrivalW5Browser.Failure) {
    failures.append(value)
    for waiter in failureWaiters { waiter.resume() }; failureWaiters.removeAll()
  }
  func waitForFailure() async {
    if !failures.isEmpty { return }
    await withCheckedContinuation { failureWaiters.append($0) }
  }
  func manual(_ operation: String) { manualCalls.append(operation) }
  func revokeAtConsent() { denyAfterConsent = true }
  func consent(_ tier: BackendMCPTier) { consentTiers.append(tier); if denyAfterConsent { denyTools = true } }
  func toolScope(_ scope: BackendArrivalW5Browser.ToolScope) throws -> BackendArrivalW5Browser.ToolScope {
    guard !denyTools else { throw ArrivalFailure.unavailable }
    return scope
  }
  func toolCounts(_ scope: BackendArrivalW5Browser.ToolScope) throws -> BackendArrivalW5Browser.Counts {
    guard !denyTools else { throw ArrivalFailure.unavailable }
    toolReads += 1
    return .init(items: try .init(2), bytes: try .init(32))
  }

  func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by actor: CloudDeleteActor) throws -> CloudBinGroup {
    .init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session,
      agent: actor.agent, at: actor.at, items: items)
  }
  func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) -> [CloudDeleteItem] { items }
  func notHere() -> [CloudNotHereItem] { [] }
  func binGroups() -> [CloudBinGroup] { [] }
  func putBackGroup(_ group: String) -> [CloudDeleteItem] { [] }
  func deleteForGood(_ items: [CloudDeleteItem]) {}
}

/// A new scratch encrypted login file only. This uses the real logical domain/compared writer;
/// the cipher and host are synthetic and cannot reach the machine's Safe Storage or Keychain.
private struct W5Vault: Sendable {
  let root: URL
  let profiles: BackendBrowserProfiles
  let passwords: BackendBrowserPasswords
  let logical: BackendCloudBrowserPasswordsDomain
  init(available: Bool = true) throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("w5-vault-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let key = SymmetricKey(size: .bits256)
    let cipher = BackendBrowserPasswordsCipher(available: { available }, decrypt: { sealed in
      let data = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: key)
      guard let text = String(data: data, encoding: .utf8) else { throw ArrivalFailure.invalidWire }
      return text
    }, encrypt: { text, _ in
      guard let combined = try AES.GCM.seal(Data(text.utf8), using: key).combined else { throw ArrivalFailure.unavailable }
      return combined
    })
    profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
    passwords = try BackendBrowserPasswords(dataRoot: root, cipher: cipher,
      host: .init(tab: { _ in nil }, fill: { _, _, _ in false }, copy: { _ in throw ArrivalFailure.unavailable },
        reveal: { _ in throw ArrivalFailure.unavailable }), requireWriter: {}, requireProfile: { id in
        guard id == "default" else { throw ArrivalFailure.unavailable }
      })
    logical = BackendCloudBrowserPasswordsDomain(stores: [BackendCloudBrowserPasswordStore(
      sourceId: BackendCloudBrowserPasswordsDomain.source, profileId: "default", store: passwords)])
  }
  func nativeOwners() -> NativeCloudBrowserPasswordsOwners {
    .live(profiles: profiles, passwords: passwords, stateRoot: root,
      gate: { true }, removeCompared: { try await passwords.arrivalRemoveCompared($0, lifetime: .init()) },
      changes: { _ in {} }, macName: { _ in nil }, serviceClock: { nil }, now: { 10 })
  }
  func removeScratch() {
    do { try FileManager.default.removeItem(at: root) }
    catch { Issue.record("Could not remove the synthetic W5 vault") }
  }
}
