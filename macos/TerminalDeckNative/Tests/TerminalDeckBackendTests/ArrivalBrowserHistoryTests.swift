import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Synthetic logical owners and in-memory bytes only. No WebKit, Keychain, account service,
/// provider configuration, live filesystem database, process, session or application is reached.
final class ArrivalBrowserHistoryTests: XCTestCase, @unchecked Sendable {
  private let device = "11111111-1111-4111-8111-111111111111"
  private let version = "22222222-2222-4222-8222-222222222222"
  private let profile = "33333333-3333-4333-8333-333333333333"
  private let otherDevice = "44444444-4444-4444-8444-444444444444"
  private var revision: BackendArrivalBrowser.Revision {
    .init(id: version, parents: [], deviceId: device, modifiedAt: 1234, keyEpoch: 1)
  }
  private func check(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) {
    // Diagnostics never print payloads, URLs, cookies, exception text or other secret values.
    XCTAssertTrue(condition, "Browser/history arrival assertion", file: file, line: line)
  }
  private func rejected(_ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await work()
      XCTFail("Expected fixed refusal", file: file, line: line)
    } catch {}
  }
  private func browserEntry(_ type: BackendArrivalBrowser.RecordType = .bookmark,
    profile: String = "default", identity: String = "logical-item", fields: NativeRPCValue = .object([]),
    deviceId: String? = nil, file: PortablePath? = nil, content: BackendArrivalBrowser.FileContent? = nil,
    projectId: String? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: profile, recordType: type, identity: identity,
      fields: CloudValue(fields), file: file, deviceId: deviceId), revision: revision,
      projectId: projectId, content: content, removed: removed)
  }
  private func historyEntry(_ category: BackendArrivalHistory.Category = .taskRun,
    id: String = "history-item", value: NativeRPCValue = .object([]), files: [String] = [],
    projectId: String? = nil, removed: ArrivalRemoval? = nil) throws -> ArrivalEntry {
    try BackendArrivalHistory.entry(.init(category: category, id: id, projectId: projectId,
      value: CloudValue(value), files: files), revision: revision, removed: removed)
  }
  private func browserInventory(_ entries: [ArrivalEntry], profiles: [String] = ["default"],
    complete: Bool = true) throws -> BackendArrivalBrowser.Inventory {
    let records = try entries.map(BackendArrivalBrowser.record)
    return .init(profiles: profiles, entries: entries, coverage: profiles.flatMap { profile in
      BackendArrivalBrowser.RecordType.allCases.map { type in
        .init(profileId: profile, recordType: type,
          items: records.filter { $0.profileId == profile && $0.recordType == type }.count, complete: true)
      }
    }, complete: complete)
  }
  private func historyInventory(_ entries: [ArrivalEntry]) throws -> BackendArrivalHistory.Inventory {
    let records = try entries.map(BackendArrivalHistory.record)
    return .init(entries: entries, coverage: BackendArrivalHistory.Category.allCases.map { category in
      .init(category: category, items: records.filter { $0.category == category }.count, complete: true)
    })
  }
  private func browser(_ owner: ArrivalBrowserHistoryOwner) -> BackendArrivalBrowser {
    let locked = BackendArrivalBrowserPasswords.LockedState(ports: .init(
      authorize: { try await owner.authorize() }, requireProfile: { try await owner.requireProfile($0) },
      capture: { try await owner.lockedCapture($0) }, place: { try await owner.lockedPlace($0) },
      verify: { await owner.lockedVerify($0) }))
    return BackendArrivalBrowser(ports: .init(inventory: { await owner.browserInventory() },
      authorize: { try await owner.authorize() }, localProfiles: { await owner.localProfiles() },
      requireProfile: { try await owner.requireProfile($0) },
      disposition: { await owner.disposition($0) }, isPublished: { await owner.published($0) },
      readContent: { try await owner.read($0, offset: $1, maximum: $2) },
      mergeRetaining: { try await owner.merge($0) }, verify: { await owner.verify($0) },
      removal: { await owner.remove($0) }, locked: locked))
  }
  private func history(_ owner: ArrivalBrowserHistoryOwner) -> BackendArrivalHistory {
    BackendArrivalHistory(ports: .init(inventory: { await owner.historyInventory() },
      authorize: { try await owner.authorize() }, disposition: { await owner.disposition($0) },
      isPublished: { await owner.published($0) }, filesVerified: { await owner.filesVerified($0) },
      mergeRetaining: { try await owner.merge($0) }, verify: { await owner.verify($0) },
      removal: { await owner.remove($0) }))
  }
  private func copy(_ entry: ArrivalEntry, payload: CloudValue? = nil, recordId: String? = nil,
    storageClass: CloudStorageClass? = nil, rawSha256: String? = nil) throws -> ArrivalEntry {
    let value = payload ?? entry.payload
    let bytes = try CloudArrivalWire.encode(value, maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let rawBytes: ArrivalCounter
    if payload == nil { rawBytes = entry.rawBytes }
    else { rawBytes = try .init(Int64(bytes.count)) }
    return .init(kind: entry.kind, recordId: recordId ?? entry.recordId, projectId: entry.projectId,
      rootId: entry.rootId, versionId: entry.versionId, parents: entry.parents,
      originDeviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt,
      storageClass: storageClass ?? entry.storageClass, keyEpoch: entry.keyEpoch,
      platforms: entry.platforms, path: entry.path, payloadType: entry.payloadType, payload: value,
      rawBytes: rawBytes,
      rawSha256: rawSha256 ?? (payload == nil ? entry.rawSha256 : CloudSyncBytes.hash(bytes)),
      slices: entry.slices, removed: entry.removed)
  }

  func testSameLogicalIdentityInTwoProfilesRemainsIsolated() async throws {
    let one = try browserEntry(.history, fields: .object([.init("url", .string("https://history.example.test"))]))
    let two = try browserEntry(.history, profile: profile, fields: one.payload.raw["fields"])
    check(one.recordId != two.recordId)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([one, two], profiles: ["default", profile]))
    let source = browser(owner)
    let cut = try await source.capture()
    check(cut.entries.count == 2)
    _ = try await source.place(one)
    _ = try await source.place(two)
    check(await owner.browserCount() == 2)
    check(try await source.verify(one))
    check(try await source.verify(two))
  }

  func testProfileRelabellingFailsEvenWithARecomputedPayloadHash() async throws {
    let entry = try browserEntry()
    let payload = CloudValue(entry.payload.raw.setting("profileId", .string(profile)))
    let forged = try copy(entry, payload: payload)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await rejected { _ = try await self.browser(owner).place(forged) }
    check(await owner.browserCount() == 0)
  }

  func testUnknownDestinationProfileDoesNotFallBackToActiveProfile() async throws {
    let entry = try browserEntry(profile: profile)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await rejected { _ = try await self.browser(owner).place(entry) }
    check(await owner.browserCount() == 0)
  }

  func testCookiesAndSiteStateUseL4LockedPortsForBothProfiles() async throws {
    var entries: [ArrivalEntry] = []
    for profileId in ["default", profile] {
      for type in [BackendArrivalBrowser.RecordType.cookie, .siteData] {
        entries.append(try browserEntry(type, profile: profileId,
          fields: .object([.init("value", .string("synthetic-session-value"))])))
      }
    }
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory(entries, profiles: ["default", profile]), locked: entries)
    let source = browser(owner)
    check(try await source.capture().entries.count == 4)
    for entry in entries {
      check(entry.storageClass == .secrets)
      _ = try await source.place(entry)
      check(try await source.verify(entry))
    }
    check(await owner.lockedCount() == 4)
    check(await owner.browserCount() == 0)
  }

  func testBrainClassCookieAndSiteDataAreRejectedBeforeOwnerWrites() async throws {
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    for type in [BackendArrivalBrowser.RecordType.cookie, .siteData] {
      let forged = try copy(browserEntry(type), storageClass: .brain)
      await rejected { _ = try await self.browser(owner).place(forged) }
    }
    check(await owner.lockedCount() == 0)
  }

  func testArbitraryURLsAndDownloadedCredentialsStayLocked() throws {
    let entry = try browserEntry(.bookmark, fields: .object([
      .init("url", .string("https://example.test/path?token=synthetic-only"))]))
    check(entry.storageClass == .secrets)
    let path = try PortablePath(anchor: .deck, segments: ["browser-downloads", "credentials.txt"])
    let download = try browserEntry(.download, file: path,
      content: .init(bytes: 7, sha256: CloudSyncBytes.hash(Data(repeating: 7, count: 7))))
    check(download.storageClass == .secrets)
    check(try BackendArrivalBrowser.priority(entry) == .firstUse)
    check(try BackendArrivalBrowser.priority(download) == .archive)
  }

  func testLockedCurrentValueCannotBeOmittedFromCompleteInventory() async throws {
    let cookie = try browserEntry(.cookie)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]), locked: [cookie])
    await rejected { _ = try await self.browser(owner).capture() }
  }

  func testMissingBrowserTypeCoverageIsUnknownNotAnEmptyCompleteSource() async throws {
    let complete = try browserInventory([])
    let owner = ArrivalBrowserHistoryOwner(browser: .init(profiles: complete.profiles, entries: [],
      coverage: Array(complete.coverage.dropLast()), complete: true))
    await rejected { _ = try await self.browser(owner).capture() }
  }

  func testFailedOrDuplicateBrowserCoverageIsRefused() async throws {
    let cut = try browserInventory([])
    let duplicate = ArrivalBrowserHistoryOwner(browser: .init(profiles: cut.profiles, entries: [],
      coverage: cut.coverage + cut.coverage, complete: true))
    await rejected { _ = try await self.browser(duplicate).capture() }
    let failed = ArrivalBrowserHistoryOwner(browser: try browserInventory([], complete: false))
    await rejected { _ = try await self.browser(failed).capture() }
  }

  func testExplicitZeroesForAllBrowserCategoriesAreComplete() async throws {
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    let cut = try await browser(owner).capture()
    check(cut.entries.isEmpty && cut.coverage.count == 8 && cut.coverage.allSatisfy { $0.items == 0 })
  }

  func testLargeDownloadSplitsAndRoundTripsThroughSharedCodecWithBoundedReads() async throws {
    // A real slice boundary, larger than 25 MB and one sealed bundle. No giant source Data or file.
    let length = Int64(CloudArrivalBundle.maximumFileSliceBytes) + 17
    let expectedHash = ArrivalBrowserHistoryPattern.hash(length: length)
    let path = try PortablePath(anchor: .deck, segments: ["browser-downloads", "large.dat"])
    let entry = try browserEntry(.download, file: path, content: .init(bytes: length, sha256: expectedHash))
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([entry]))
    await owner.pattern(length: length)
    let source = browser(owner)
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let subject = "55555555-5555-4555-8555-555555555555"
    let root = Data(repeating: 0x6a, count: 32)
    let sink = ArrivalBrowserHistoryPattern(publicKey: publicKey, root: root, subject: subject)
    let context = ArrivalBundleContext(subject: subject, projectId: nil, kind: "browser", storageClass: .secrets,
      keyEpoch: 1, createdBy: device, createdAt: 1234)
    try await CloudArrivalBundle.sealFile(entryId: entry.recordId, versionId: entry.versionId,
      length: entry.rawBytes, context: { context }, rootKey: root,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
      read: { try await source.read(entry: entry, offset: .init($0), maximumBytes: $1) },
      emit: { try await sink.accept($0, slice: $1) })
    let result = await sink.result()
    check(result.parts == 2 && result.bytes == length && result.hash == expectedHash)
    check(result.bundleIds.count == 2 && result.maximumCiphertext <= CloudArrivalWire.maximumPartBytes)
    check(await owner.maximumRead() <= CloudArrivalBundle.readBufferBytes)
    check(await owner.bytesRead() == length)
  }

  func testShortOrOversizedContentReadCannotPretendSuccess() async throws {
    let path = try PortablePath(anchor: .deck, segments: ["browser-downloads", "item"])
    let entry = try browserEntry(.download, file: path,
      content: .init(bytes: 100, sha256: CloudSyncBytes.hash(Data(repeating: 0x5a, count: 100))))
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([entry]))
    let source = browser(owner)
    await owner.readMode(.empty)
    await rejected { _ = try await source.read(entry: entry, offset: .zero, maximumBytes: 10) }
    await owner.readMode(.oversized)
    await rejected { _ = try await source.read(entry: entry, offset: .zero, maximumBytes: 10) }
  }

  func testLogicalReadsDoNotRequestAFileOrDatabaseClone() async throws {
    let entry = try browserEntry(.history, fields: .object([.init("title", .string("Synthetic visit"))]))
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([entry]))
    let source = browser(owner)
    let bytes = try await source.read(entry: entry, offset: .zero, maximumBytes: Int.max)
    check(bytes == (try CloudArrivalWire.encode(entry.payload)))
    check(await owner.bytesRead() == 0)
    await rejected { _ = try await source.read(entry: entry, offset: .zero, maximumBytes: 0) }
    await rejected { _ = try await source.read(entry: entry, offset: .init(entry.rawBytes.value + 1), maximumBytes: 1) }
  }

  func testTabSnapshotsHaveDeviceIdentityAndNeverRequestLiveNavigationOrFocus() async throws {
    let one = try browserEntry(.tab, fields: .object([.init("url", .string("https://one.example.test"))]), deviceId: device)
    let two = try browserEntry(.tab, fields: .object([.init("url", .string("https://two.example.test"))]), deviceId: otherDevice)
    check(one.recordId != two.recordId)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([one, two]))
    let source = browser(owner)
    _ = try await source.place(one)
    _ = try await source.place(two)
    check(await owner.onlyRecoveryModes())
  }

  func testTabWithoutDeviceIsInvalidAndProfileImportDoesNotActivate() async throws {
    await rejected { _ = try self.browserEntry(.tab) }
    let entry = try browserEntry(.profile, profile: profile)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    _ = try await browser(owner).place(entry)
    check(await owner.profileDefinitionCount() == 1)
  }

  func testDownloadAndScreenshotImportAreArchivesNotLiveOperations() async throws {
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    let source = browser(owner)
    for type in [BackendArrivalBrowser.RecordType.download, .screenshot] {
      let entry = try browserEntry(type, fields: .object([
        .init("downloadTask", .string("synthetic-runtime")), .init("autostart", .bool(true)),
        .init("name", .string("Readable item"))]))
      _ = try await source.place(entry)
    }
    check(await owner.contentArchiveCount() == 2)
    check(await owner.runtimeWasRemoved())
  }

  func testBrowserOwnerMustVerifyBeforeReceiptIsAccepted() async throws {
    let entry = try browserEntry()
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await owner.verification(false)
    await rejected { _ = try await self.browser(owner).place(entry) }
  }

  func testWrongRevisionReceiptIsRefusedEvenWhenOwnerSaysVerified() async throws {
    let entry = try browserEntry()
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await owner.badReceipt(true)
    await rejected { _ = try await self.browser(owner).place(entry) }
  }

  func testRawHashOrUnknownStructuredFieldCannotBeSilentlyChanged() async throws {
    let entry = try browserEntry()
    let badHash = try copy(entry, rawSha256: String(repeating: "0", count: 64))
    await rejected { _ = try BackendArrivalBrowser.record(badHash) }
    let extra = try copy(entry, payload: CloudValue(entry.payload.raw.setting("future", .string("retain upstream"))))
    await rejected { _ = try BackendArrivalBrowser.record(extra) }
  }

  func testLocalMarksKeepKnownCloudEntriesButSuppressRepublishingAndPlacement() async throws {
    let entry = try browserEntry()
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([entry]))
    let source = browser(owner)
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice] {
      await owner.mark(disposition, published: true)
      check(try await source.capture().entries == [entry])
      await rejected { _ = try await source.place(entry) }
      check(!(try await source.verify(entry)))
      await rejected { _ = try await source.read(entry: entry, offset: .zero, maximumBytes: 1) }
      await owner.mark(disposition, published: false)
      await rejected { _ = try await source.capture() }
    }
    check(await owner.removedCount() == 0)
  }

  func testAttributableRemovalGoesOnlyToKeeperAndNeverBecomesABinRead() async throws {
    let removal = ArrivalRemoval(intentId: otherDevice, by: "ai", at: 1234, scope: "everywhere",
      mac: device, session: "synthetic-session", agent: "synthetic-agent", group: otherDevice,
      place: CloudValue(.string("Browser")))
    let entry = try browserEntry(.tab, deviceId: otherDevice, removed: removal)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    let source = browser(owner)
    try await source.applyRemoval(entry)
    check(await owner.lastRemoval() == entry)
    await rejected { _ = try await source.place(entry) }
    await rejected { _ = try await source.read(entry: entry, offset: .zero, maximumBytes: 1) }
    check(await owner.browserCount() == 0)
  }

  func testIncompleteRemovalAttributionIsRefused() async throws {
    let entry = try browserEntry(removed: .init(intentId: otherDevice, by: "person", at: 1234,
      scope: "cloud", mac: device, group: otherDevice))
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await rejected { try await self.browser(owner).applyRemoval(entry) }
    check(await owner.removedCount() == 0)
  }

  func testEveryHistoryCategoryIsCountedAndRestoredReadable() async throws {
    let entries = try BackendArrivalHistory.Category.allCases.map { category in
      try historyEntry(category, value: .object([.init("report", .string("Synthetic readable history"))]))
    }
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory(entries))
    let source = history(owner)
    let cut = try await source.capture()
    check(cut.coverage.count == 6 && cut.coverage.allSatisfy { $0.items == 1 })
    for entry in entries {
      _ = try await source.place(entry)
      check(try await source.verify(entry))
      let bytes = try await source.read(entry: entry, offset: .zero, maximumBytes: Int.max)
      check(bytes == (try CloudArrivalWire.encode(entry.payload)))
    }
    check(await owner.historyCount() == 6)
  }

  func testMissingFailedOrWrongHistoryCountsNeverMeanComplete() async throws {
    let entry = try historyEntry()
    let complete = try historyInventory([entry])
    let missing = ArrivalBrowserHistoryOwner(history: .init(entries: [entry], coverage: Array(complete.coverage.dropLast())))
    await rejected { _ = try await self.history(missing).capture() }
    let failed = ArrivalBrowserHistoryOwner(history: .init(entries: [entry], coverage:
      complete.coverage.map { .init(category: $0.category, items: $0.items, complete: false) }))
    await rejected { _ = try await self.history(failed).capture() }
    let shorter = ArrivalBrowserHistoryOwner(history: .init(entries: [], coverage: complete.coverage))
    await rejected { _ = try await self.history(shorter).capture() }
  }

  func testHistoryRestorationNeverLaunchesATaskOrSendsAnOutgoingMessage() async throws {
    let raw = NativeRPCValue.object([
      .init("status", .string("running")), .init("pid", .number(42)), .init("autostart", .bool(true)),
      .init("queuedMessages", .array([.string("synthetic unsent draft")])),
      .init("nested", .object([.init("resumeInput", .string("synthetic launch input")), .init("report", .string("Readable"))]))
    ])
    let entries = try BackendArrivalHistory.Category.allCases.map { try historyEntry($0, value: raw) }
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory(entries))
    let source = history(owner)
    for entry in entries { _ = try await source.place(entry) }
    check(await owner.historyIsInert())
    check(await owner.historyCount() == 6)
    // The sealed original still retains the draft and original historical outcome for readability.
    check(try BackendArrivalHistory.record(entries[0]).value == CloudValue(raw))
  }

  func testMissingLinkedHistoryFileWaitsBeforeMerging() async throws {
    let entry = try historyEntry(files: ["attachment-record"])
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory([entry]))
    let source = history(owner)
    await owner.filesReady(false)
    await rejected { _ = try await source.place(entry) }
    check(await owner.historyCount() == 0)
    await owner.filesReady(true)
    _ = try await source.place(entry)
    check(try await source.verify(entry))
  }

  func testProjectLogsAndHistoryAreKeptWithoutExtensionOrAgeExclusions() async throws {
    let raw = NativeRPCValue.object([.init("filename", .string("logs/project.log")),
      .init("at", .number(1)), .init("text", .string("Synthetic historical outcome"))])
    let entry = try historyEntry(.scrape, value: raw)
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory([entry]))
    let cut = try await history(owner).capture()
    check(cut.entries == [entry])
    _ = try await history(owner).place(entry)
    check(await owner.lastHistoryValue() == CloudValue(raw))
  }

  func testHistoryFoldKindsAreDisjointAndDoNotInventProgressTotals() {
    check(BackendArrivalHistory.Category.taskRun.progressKind == "tasks")
    check(BackendArrivalHistory.Category.routineReport.progressKind == "tasks")
    check(BackendArrivalHistory.Category.deployRun.progressKind == "projects")
    check(BackendArrivalHistory.Category.dashboard.progressKind == "projects")
    check(BackendArrivalHistory.Category.scrape.progressKind == "projects")
    check(BackendArrivalHistory.Category.sessionStart.progressKind == "chats")
  }

  func testCatalogProfileAbsentHereIsKeptWithoutOpeningItsLocalStore() async throws {
    let known = try browserEntry(.history, profile: profile)
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([known], profiles: ["default", profile]))
    await owner.localProfiles(["default"])
    let source = browser(owner)
    check(try await source.capture().entries == [known])
    await rejected { _ = try await source.place(known) }
    check(await owner.browserCount() == 0)
  }

  func testHistoryIdentitiesRemainDisjointAcrossProjects() throws {
    let one = try historyEntry(.dashboard, projectId: "project-one")
    let two = try historyEntry(.dashboard, projectId: "project-two")
    check(one.recordId != two.recordId)
  }

  func testAccountAuthorizationFailureStopsAllOwnerOperations() async throws {
    let browserEntry = try browserEntry(.cookie)
    let historyEntry = try historyEntry()
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([browserEntry]), history: try historyInventory([historyEntry]))
    await owner.deny(true)
    await rejected { _ = try await self.browser(owner).capture() }
    await rejected { _ = try await self.browser(owner).place(browserEntry) }
    await rejected { _ = try await self.history(owner).capture() }
    await rejected { _ = try await self.history(owner).place(historyEntry) }
    check(await owner.browserCount() == 0)
    check(await owner.lockedCount() == 0)
    check(await owner.historyCount() == 0)
  }

  func testRevocationDuringMergeCannotReturnSuccessfulReceipt() async throws {
    let entry = try browserEntry()
    let owner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await owner.revokeOnMerge(true)
    await rejected { _ = try await self.browser(owner).place(entry) }
  }

  func testLocalMarkChangedDuringVerificationCannotClaimArrival() async throws {
    let browserEntry = try browserEntry()
    let browserOwner = ArrivalBrowserHistoryOwner(browser: try browserInventory([]))
    await browserOwner.markOnVerify(true)
    await rejected { _ = try await self.browser(browserOwner).place(browserEntry) }
    let historyEntry = try historyEntry()
    let historyOwner = ArrivalBrowserHistoryOwner(history: try historyInventory([]))
    await historyOwner.markOnVerify(true)
    await rejected { _ = try await self.history(historyOwner).place(historyEntry) }
  }

  func testProjectSnapshotKeepsOriginalRevisionsAndFiltersOnlyRequestedProject() async throws {
    let one = try historyEntry(id: "one", projectId: "p-one")
    let two = try historyEntry(id: "two", projectId: "p-two")
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory([one, two]))
    let snapshot = try await history(owner).snapshot(projectId: "p-two", kind: "app-history")
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    check(snapshot.scanComplete && entries == [two])
    let restored = try XCTUnwrap(entries.first)
    check(restored.versionId == version && restored.originDeviceId == device && restored.modifiedAt == 1234)
  }

  func testHistoryKeeperRemovalAndLocalAbsencePreserveTheExactEntry() async throws {
    let entry = try historyEntry()
    let owner = ArrivalBrowserHistoryOwner(history: try historyInventory([entry]))
    let source = history(owner)
    await owner.mark(.notOnThisDevice, published: true)
    check(try await source.capture().entries == [entry])
    await rejected { _ = try await source.place(entry) }
    let removal = ArrivalRemoval(intentId: otherDevice, by: "person", at: 1234, scope: "cloud", mac: device,
      group: otherDevice, place: CloudValue(.string("History")))
    let deleted = try historyEntry(removed: removal)
    try await source.applyRemoval(deleted)
    check(await owner.lastRemoval() == deleted)
    await rejected { _ = try await source.read(entry: deleted, offset: .zero, maximumBytes: 1) }
  }
}

private actor ArrivalBrowserHistoryOwner {
  enum ReadMode: Sendable { case pattern, empty, oversized }
  private let browserCut: BackendArrivalBrowser.Inventory
  private let historyCut: BackendArrivalHistory.Inventory
  private let lockedSource: [ArrivalEntry]
  private var profiles: Set<String>
  private var browserRows: [String: BackendArrivalBrowser.Restoration] = [:]
  private var historyRows: [String: BackendArrivalHistory.Restoration] = [:]
  private var lockedRows: [String: ArrivalEntry] = [:]
  private var removals: [ArrivalEntry] = []
  private var localDisposition = ArrivalLocalDisposition.required
  private var isPublished = false
  private var verified = true
  private var linkedFilesReady = true
  private var wrongReceipt = false
  private var denied = false
  private var revokeWhileMerging = false
  private var suppressWhileVerifying = false
  private var length: Int64 = 0
  private var mode = ReadMode.pattern
  private var maxRead = 0
  private var readBytes: Int64 = 0
  init(browser: BackendArrivalBrowser.Inventory? = nil, history: BackendArrivalHistory.Inventory? = nil, locked: [ArrivalEntry] = []) {
    browserCut = browser ?? .init(profiles: [], entries: [], coverage: [], complete: true)
    historyCut = history ?? .init(entries: [], coverage: [])
    lockedSource = locked
    profiles = Set(browser?.profiles ?? ["default"])
  }
  func browserInventory() -> BackendArrivalBrowser.Inventory { browserCut }
  func historyInventory() -> BackendArrivalHistory.Inventory { historyCut }
  func localProfiles() -> [String] { profiles.sorted() }
  func localProfiles(_ value: [String]) { profiles = Set(value) }
  func authorize() throws { if denied { throw ArrivalBrowserHistoryFailure.verificationFailed } }
  func requireProfile(_ profile: String) throws {
    guard profiles.contains(profile) else { throw ArrivalBrowserHistoryFailure.invalidRecord }
  }
  func lockedCapture(_ profile: String) throws -> [ArrivalEntry] {
    try lockedSource.filter { try BackendArrivalBrowser.record($0).profileId == profile }
  }
  func lockedPlace(_ entry: ArrivalEntry) throws -> ArrivalPlacementReceipt {
    lockedRows[entry.recordId] = entry
    return receipt(entry)
  }
  func lockedVerify(_ entry: ArrivalEntry) -> Bool { verified && lockedRows[entry.recordId] == entry }
  func disposition(_ entry: ArrivalEntry) -> ArrivalLocalDisposition { localDisposition }
  func published(_ entry: ArrivalEntry) -> Bool { isPublished }
  func filesVerified(_ record: BackendArrivalHistory.Record) -> Bool { record.files.isEmpty || linkedFilesReady }
  func merge(_ restoration: BackendArrivalBrowser.Restoration) throws -> ArrivalPlacementReceipt {
    if restoration.mode == .profileDefinition { profiles.insert(restoration.record.profileId) }
    browserRows[restoration.entry.recordId] = restoration
    if revokeWhileMerging { denied = true }
    return receipt(restoration.entry)
  }
  func merge(_ restoration: BackendArrivalHistory.Restoration) throws -> ArrivalPlacementReceipt {
    historyRows[restoration.entry.recordId] = restoration
    if revokeWhileMerging { denied = true }
    return receipt(restoration.entry)
  }
  func verify(_ restoration: BackendArrivalBrowser.Restoration) -> Bool {
    let present = verified && browserRows[restoration.entry.recordId]?.entry == restoration.entry
    if suppressWhileVerifying { localDisposition = .notOnThisDevice }
    return present
  }
  func verify(_ restoration: BackendArrivalHistory.Restoration) -> Bool {
    let present = verified && historyRows[restoration.entry.recordId]?.entry == restoration.entry
    if suppressWhileVerifying { localDisposition = .notOnThisDevice }
    return present
  }
  func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
    .init(recordId: entry.recordId, versionId: wrongReceipt ? "66666666-6666-4666-8666-666666666666" : entry.versionId,
      rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
  }
  func remove(_ entry: ArrivalEntry) { removals.append(entry) }
  func pattern(length: Int64) { self.length = length; mode = .pattern }
  func readMode(_ mode: ReadMode) { self.mode = mode }
  func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) throws -> Data {
    maxRead = max(maxRead, maximum)
    switch mode {
    case .empty: return Data()
    case .oversized: return Data(repeating: 0, count: maximum + 1)
    case .pattern:
      let count = Int(min(Int64(maximum), max(0, length - offset.value)))
      readBytes += Int64(count)
      return Data(repeating: 0x5a, count: count)
    }
  }
  func mark(_ value: ArrivalLocalDisposition, published: Bool) { localDisposition = value; isPublished = published }
  func verification(_ value: Bool) { verified = value }
  func badReceipt(_ value: Bool) { wrongReceipt = value }
  func filesReady(_ value: Bool) { linkedFilesReady = value }
  func deny(_ value: Bool) { denied = value }
  func revokeOnMerge(_ value: Bool) { revokeWhileMerging = value }
  func markOnVerify(_ value: Bool) { suppressWhileVerifying = value }
  func browserCount() -> Int { browserRows.count }
  func historyCount() -> Int { historyRows.count }
  func lockedCount() -> Int { lockedRows.count }
  func removedCount() -> Int { removals.count }
  func maximumRead() -> Int { maxRead }
  func bytesRead() -> Int64 { readBytes }
  func lastRemoval() -> ArrivalEntry? { removals.last }
  func lastHistoryValue() -> CloudValue? { historyRows.values.first?.record.value }
  func onlyRecoveryModes() -> Bool { !browserRows.isEmpty && browserRows.values.allSatisfy { $0.mode == .tabRecovery } }
  func profileDefinitionCount() -> Int { browserRows.values.filter { $0.mode == .profileDefinition }.count }
  func contentArchiveCount() -> Int { browserRows.values.filter { $0.mode == .contentArchive }.count }
  func runtimeWasRemoved() -> Bool {
    browserRows.values.allSatisfy { $0.readableFields.raw["downloadTask"].isNullish && $0.readableFields.raw["autostart"].isNullish }
  }
  func historyIsInert() -> Bool {
    historyRows.values.allSatisfy { restoration in
      !restoration.running && !restoration.enqueue && restoration.readableValue.raw["pid"].isNullish
        && restoration.readableValue.raw["queuedMessages"].isNullish && restoration.readableValue.raw["autostart"].isNullish
        && restoration.readableValue.raw["nested"]["resumeInput"].isNullish
        && restoration.readableValue.raw["nested"]["report"].string == "Readable"
    }
  }
}

private actor ArrivalBrowserHistoryPattern {
  private let publicKey: CloudPublicJWK
  private let root: Data
  private let subject: String
  private var bytes: Int64 = 0
  private var parts = 0
  private var maximumCiphertext = 0
  private var bundleIds = Set<String>()
  private var digest = SHA256()
  init(publicKey: CloudPublicJWK, root: Data, subject: String) {
    self.publicKey = publicKey
    self.root = root
    self.subject = subject
  }
  static func hash(length: Int64) -> String {
    var hash = SHA256()
    var offset: Int64 = 0
    while offset < length {
      let count = Int(min(Int64(CloudArrivalBundle.readBufferBytes), length - offset))
      hash.update(data: Data(repeating: 0x5a, count: count))
      offset += Int64(count)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
  func accept(_ bundle: ArrivalSealedBundle, slice: ArrivalManifestSlice) throws {
    guard slice.fileOffset.value == bytes, bundle.descriptor.kind == "browser", bundle.descriptor.storageClass == .secrets,
      bundleIds.insert(bundle.descriptor.bundleId).inserted else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    let opened = try CloudArrivalBundle.open(bundle.ciphertext, descriptor: bundle.descriptor, subject: subject,
      rootKey: root, authorKey: publicKey)
    guard opened.manifest == [slice] else { throw ArrivalBrowserHistoryFailure.verificationFailed }
    digest.update(data: opened.payload)
    bytes += Int64(opened.payload.count)
    parts += 1
    maximumCiphertext = max(maximumCiphertext, bundle.ciphertext.count)
  }
  func result() -> (parts: Int, bytes: Int64, hash: String, bundleIds: Set<String>, maximumCiphertext: Int) {
    (parts, bytes, digest.finalize().map { String(format: "%02x", $0) }.joined(), bundleIds, maximumCiphertext)
  }
}
