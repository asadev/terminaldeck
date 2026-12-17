import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Write-only fixtures. Temporary owner files and synthetic credentials only; no real account,
/// Keychain, provider, WebKit store, installed app, network or process adapter is exercised here.
@Suite(.serialized)
final class ArrivalB7BrowserTests: Sendable {
  private static let device = "09f76994-b387-4a33-84b5-1c0528260764"
  private static let otherDevice = "c0ebd936-997a-45e4-b89c-a0d7d632a6e5"
  private static let profile = "18e52e0c-9799-4a70-b3bc-211b92b85908"
  private static func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("arrival-b7-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private static func profileStore(_ root: URL,
    clearing: @escaping @Sendable (String) async throws -> Void = { _ in }) throws -> BackendBrowserProfiles {
    try .init(dataRoot: root, requireWriter: {}, deleteWebsiteData: clearing)
  }
  private static func revision(_ id: String = UUID().uuidString.lowercased(), parents: [String] = [], at: Int64 = 41)
    -> BackendArrivalBrowser.Revision {
    .init(id: id, parents: parents, deviceId: device, modifiedAt: at, keyEpoch: 2)
  }
  private static func bookmark(title: String = "Local", revision value: BackendArrivalBrowser.Revision? = nil) throws -> ArrivalEntry {
    try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .bookmark, identity: "https://b7.example.test/",
      fields: CloudValue(.object([.init("url", .string("https://b7.example.test/")), .init("title", .string(title)),
        .init("icon", .null), .init("addedAt", .number(41))]))), revision: value ?? revision())
  }
  private static func history(_ category: BackendArrivalHistory.Category, files: [String] = []) throws -> ArrivalEntry {
    try BackendArrivalHistory.entry(.init(category: category, id: "run-identity", projectId: "registered-project",
      value: CloudValue(.object([.init("running", .bool(true)), .init("autostart", .bool(true)),
        .init("outgoingQueue", .array([.string("synthetic-job")])), .init("result", .string("original result"))])), files: files),
      revision: revision())
  }
  private static func slice(_ categories: Set<BackendArrivalHistory.Category>, entries: [ArrivalEntry] = [],
    coverage: [BackendArrivalHistory.Coverage]? = nil,
    inventory: (@Sendable () async throws -> BackendArrivalHistory.Inventory)? = nil) -> BackendArrivalB7HistoryOwner {
    .init(categories: categories, inventory: inventory ?? {
      .init(entries: entries, coverage: coverage ?? categories.map { category in
        .init(category: category, items: entries.filter { (try? BackendArrivalHistory.record($0).category) == category }.count, complete: true)
      })
    }, filesVerified: { _ in false }, mergeRetaining: { _ in throw ArrivalFailure.unavailable },
      verify: { _ in false }, removal: { _ in throw ArrivalFailure.unavailable }, changes: {
        AsyncThrowingStream { $0.finish() }
      })
  }
  private static func slices(replacing category: BackendArrivalHistory.Category? = nil,
    with replacement: BackendArrivalB7HistoryOwner? = nil) -> [BackendArrivalB7HistoryOwner] {
    BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue }.map { value in
      value == category ? (replacement ?? slice([value])) : slice([value])
    }
  }
  private static func browserAdapter(profiles: BackendBrowserProfiles) -> BackendArrivalBrowser {
    let locked = BackendArrivalBrowserPasswords.LockedState(ports: .init(authorize: {}, requireProfile: { _ in },
      capture: { _ in throw ArrivalFailure.unavailable }, place: { _ in throw ArrivalFailure.unavailable }, verify: { _ in false }))
    return .init(ports: .init(inventory: { throw ArrivalFailure.unavailable }, authorize: {}, localProfiles: { [] },
      requireProfile: { try await profiles.requireProfile($0) }, disposition: { _ in .required }, isPublished: { _ in false },
      readContent: { _, _, _ in throw ArrivalFailure.unavailable }, mergeRetaining: { try await profiles.arrivalB7Merge($0) },
      verify: { try await profiles.arrivalB7Verify($0.entry) }, removal: { _ in throw ArrivalFailure.unavailable }, locked: locked))
  }

  @Test @MainActor func missingBookmarksIsAnExplicitZero() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = NativeBrowserBookmarksStore(file: root.appendingPathComponent("bookmarks.json"))
    #expect(try owner.arrivalB7Snapshot().isEmpty)
    #expect(try owner.arrivalB7Originals().isEmpty)
  }
  @Test @MainActor func damagedBookmarksNeverBecomeZero() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json"), bytes = Data("damaged-owner".utf8)
    try bytes.write(to: file)
    let owner = NativeBrowserBookmarksStore(file: file)
    #expect(throws: (any Error).self) { try owner.arrivalB7Snapshot() }
    #expect(try Data(contentsOf: file) == bytes)
  }
  @Test(arguments: ["malformed", "duplicate", "bad-icon"])
  @MainActor func aDroppedBookmarkRowRefusesCompleteness(_ defect: String) throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json")
    let good: NativeRPCValue = .object([.init("profileID", .string("default")), .init("url", .string("https://b7.example.test/")),
      .init("title", .string("Fixture")), .init("addedAt", .number(1))])
    let rows: [NativeRPCValue]
    if defect == "malformed" { rows = [good, .object([])] }
    else if defect == "duplicate" { rows = [good, good] }
    else { rows = [good.setting("icon", .string("not-base64!"))] }
    let raw: NativeRPCValue = .object([.init("version", .number(1)), .init("entries", .array(rows))])
    try raw.encodedJSON().write(to: file)
    #expect(throws: (any Error).self) { try NativeBrowserBookmarksStore(file: file).arrivalB7Snapshot() }
  }
  @Test @MainActor func symlinkBookmarkFileIsRefused() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let target = root.appendingPathComponent("target"), link = root.appendingPathComponent("link")
    try Data("kept".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    #expect(throws: (any Error).self) { try NativeBrowserBookmarksStore(file: link).arrivalB7Snapshot() }
    #expect(try Data(contentsOf: target) == Data("kept".utf8))
  }
  @Test @MainActor func bookmarkOriginalAndReplacementSurviveReopen() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json")
    let first = try Self.bookmark()
    let next = try Self.bookmark(title: "Imported", revision: Self.revision(parents: [first.versionId], at: 42))
    let owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Merge(first)
    _ = try owner.arrivalB7Merge(next)
    let reopened = NativeBrowserBookmarksStore(file: file)
    #expect(try reopened.arrivalB7Originals() == [first, next])
    #expect(try reopened.arrivalB7Snapshot().map(\.title) == ["Imported"])
    #expect(try reopened.arrivalB7Verify(first))
    #expect(try reopened.arrivalB7Verify(next))
  }
  @Test @MainActor func independentBookmarkReadbackDetectsDiskTampering() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json"), entry = try Self.bookmark()
    let owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Merge(entry)
    let raw = try NativeRPCValue.parseJSON(Data(contentsOf: file)).setting("entries", .array([]))
    try raw.encodedJSON().write(to: file)
    #expect(try !owner.arrivalB7Verify(entry))
  }
  @Test func exhaustiveHistoryKeepsMoreThanFiveThousandRows() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let rows = (0..<6_001).map { number in
      BackendBrowserProfiles.visitValue(.init(profileID: "default", url: "https://b7.example.test/\(number)",
        title: "Retained \(number)", visitedAt: Double(number), visits: 1))
    }
    let raw: NativeRPCValue = .object([.init("version", .number(1)), .init("entries", .array(rows))])
    try raw.encodedJSON().write(to: root.appendingPathComponent("browser-history.json"))
    let owner = try Self.profileStore(root)
    try await owner.open()
    #expect(try await owner.arrivalB7History(profileID: "default").count == 6_001)
    #expect(try await owner.history(profileID: "default", limit: 9_000).count == 5_000)
    try await owner.close()
  }
  @Test func newlyVisitedHistoryDoesNotTrimTheRetainedOwner() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try Self.profileStore(root)
    try await owner.open()
    for number in 0..<5_009 {
      _ = try await owner.remember(profileID: "default", url: "https://b7.example.test/\(number)", at: Double(number))
    }
    try await owner.flushHistory()
    #expect(try await owner.arrivalB7History(profileID: "default").count == 5_009)
    try await owner.close()
  }
  @Test(arguments: ["profiles", "history"])
  func damagedProfileOrHistoryCannotSupplyCompleteCoverage(_ kind: String) async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("not-json".utf8).write(to: root.appendingPathComponent("browser-\(kind).json"))
    let owner = try Self.profileStore(root)
    await #expect(throws: (any Error).self) {
      try await owner.open()
      if kind == "profiles" { _ = try await owner.arrivalB7Profiles() }
      else { _ = try await owner.arrivalB7History(profileID: "default") }
    }
  }
  @Test func inactiveProfileImportStaysInactiveAndKeepsOriginalRevision() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try Self.profileStore(root)
    try await owner.open()
    let entry = try BackendArrivalBrowser.entry(.init(profileId: Self.profile, recordType: .profile, identity: Self.profile,
      fields: CloudValue(.object([.init("id", .string(Self.profile)), .init("name", .string("Inactive")),
        .init("createdAt", .number(41)), .init("avatar", .string(""))]))), revision: Self.revision())
    let adapter = Self.browserAdapter(profiles: owner)
    let receipt = try await adapter.place(entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(try await owner.state().activeID == "default")
    #expect(try await owner.arrivalB7OriginalEntries(history: false).contains(entry))
    try await owner.close()
    let reopened = try Self.profileStore(root)
    try await reopened.open()
    #expect(try await reopened.arrivalB7OriginalEntries(history: false).contains(entry))
    #expect(try await reopened.state().activeID == "default")
    try await reopened.close()
  }
  @Test func profileRetirementRevokesAndDrainsTheRealAdmission() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let cleared = Mutex(false)
    let owner = try Self.profileStore(root, clearing: { _ in cleared.withLock { $0 = true } })
    try await owner.open()
    let profile = try await owner.create(name: "Retirement fixture")
    let admission = try await owner.arrivalB7Admit(profile.id)
    let changes = await owner.arrivalB7Changes()
    let deletion = Task { try await owner.delete(id: profile.id) }
    var cursor = changes.makeAsyncIterator()
    _ = await cursor.next()
    #expect(!admission.lifetime.isActive)
    #expect(!cleared.withLock { $0 })
    #expect(throws: (any Error).self) { try admission.withMutation {} }
    await owner.arrivalB7Release(admission)
    _ = try await deletion.value
    #expect(cleared.withLock { $0 })
    #expect(try await owner.state().profiles.allSatisfy { $0.id != profile.id })
    try await owner.close()
  }
  @Test func sixExplicitZeroSlicesAreCompleteWithoutInventedRows() async throws {
    let assembled = try BackendArrivalB7HistorySlices(owners: Self.slices())
    let cut = try await assembled.inventory()
    #expect(cut.entries.isEmpty)
    #expect(Set(cut.coverage.map(\.category)) == Set(BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue }))
    #expect(cut.coverage.allSatisfy { $0.complete && $0.items == 0 })
  }
  @Test(arguments: BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue })
  func aMissingCategoryRefusesCompleteness(_ category: BackendArrivalHistory.Category) throws {
    let owners = Self.slices().filter { !$0.categories.contains(category) }
    #expect(throws: BackendArrivalB7Failure.missingCategory) { try BackendArrivalB7HistorySlices(owners: owners) }
  }
  @Test(arguments: BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue })
  func aDuplicateCategoryRefusesCompleteness(_ category: BackendArrivalHistory.Category) throws {
    #expect(throws: BackendArrivalB7Failure.duplicateCategory) {
      try BackendArrivalB7HistorySlices(owners: Self.slices() + [Self.slice([category])])
    }
  }
  @Test(arguments: BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue })
  func failedCoverageNeverBecomesZero(_ category: BackendArrivalHistory.Category) async throws {
    let failed = Self.slice([category], coverage: [.init(category: category, items: 0, complete: false)])
    let assembler = try BackendArrivalB7HistorySlices(owners: Self.slices(replacing: category, with: failed))
    await #expect(throws: (any Error).self) { try await assembler.inventory() }
  }
  @Test(arguments: BackendArrivalHistory.requiredCategories.sorted { $0.rawValue < $1.rawValue })
  func throwingOwnerNeverBecomesZero(_ category: BackendArrivalHistory.Category) async throws {
    let failed = Self.slice([category], inventory: { throw BackendArrivalB7Failure.damagedOwner })
    let assembler = try BackendArrivalB7HistorySlices(owners: Self.slices(replacing: category, with: failed))
    await #expect(throws: BackendArrivalB7Failure.damagedOwner) { try await assembler.inventory() }
  }
  @Test func aSliceCannotSmuggleAnotherOwnersCategory() async throws {
    let foreign = Self.slice([.scrape], entries: [try Self.history(.taskRun)], coverage: [.init(category: .scrape, items: 1, complete: true)])
    let assembler = try BackendArrivalB7HistorySlices(owners: Self.slices(replacing: .scrape, with: foreign))
    await #expect(throws: (any Error).self) { try await assembler.inventory() }
  }
  @Test func declaredCoverageMustCountActualVersions() async throws {
    let wrong = Self.slice([.scrape], entries: [try Self.history(.scrape)], coverage: [.init(category: .scrape, items: 0, complete: true)])
    let assembler = try BackendArrivalB7HistorySlices(owners: Self.slices(replacing: .scrape, with: wrong))
    await #expect(throws: (any Error).self) { try await assembler.inventory() }
  }
  @Test(arguments: [BackendArrivalHistory.Category.taskRun, .deployRun, .routineReport])
  func restoredRunsAreInertAndNeedArrivedLinkedFiles(_ category: BackendArrivalHistory.Category) async throws {
    let entry = try Self.history(category, files: ["linked-file"])
    let state = B7HistoryArchive()
    let owner = BackendArrivalHistory(ports: .init(inventory: { .init(entries: [], coverage: []) }, authorize: {},
      disposition: { _ in .required }, isPublished: { _ in false }, filesVerified: { row in await state.files(row.files) },
      mergeRetaining: { try await state.merge($0) }, verify: { await state.verify($0) }, removal: { _ in throw ArrivalFailure.unavailable }))
    await #expect(throws: (any Error).self) { try await owner.place(entry) }
    #expect(await state.merges == 0)
    await state.arrive("linked-file")
    _ = try await owner.place(entry)
    #expect(await state.merges == 1)
    #expect(await state.started == false)
    #expect(await state.original == entry)
    #expect(try await owner.verify(entry))
  }
  @Test(arguments: BackendArrivalBrowser.RecordType.allCases)
  func browserModesKeepDefinitionsAndTransfersInert(_ type: BackendArrivalBrowser.RecordType) throws {
    let record = BackendArrivalBrowser.Record(profileId: "default", recordType: type, identity: "original-item",
      fields: CloudValue(.object([.init("autostart", .bool(true))])), deviceId: type == .tab ? Self.device : nil)
    let entry = try BackendArrivalBrowser.entry(record, revision: Self.revision())
    #expect(try BackendArrivalBrowser.record(entry) == record)
    #expect(entry.payload.raw["fields"]["autostart"].bool == true)
  }
  @Test @MainActor func tabRecoveryRetainsDeviceIdentityWithoutOpeningPages() throws {
    let tabs = NativeBrowserTabs(persist: false)
    _ = tabs.create(profile: "default", show: false)
    let before = tabs.list
    let here = try tabs.arrivalB7CurrentTabs(deviceID: Self.device)
    let other = try tabs.arrivalB7CurrentTabs(deviceID: Self.otherDevice)
    #expect(here.count == 1 && other.count == 1)
    #expect(here[0].recordId != other[0].recordId)
    #expect(tabs.list == before)
    #expect(tabs.tabs.allSatisfy { $0.webView == nil })
  }
  @Test(arguments: 0..<7)
  @MainActor func inactiveFactoryNeverTouchesTheBrowser(_ flags: Int) async throws {
    var opened = false
    let attachment = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: flags & 1 != 0,
      entitled: flags & 2 != 0, ownersAvailable: flags & 4 != 0) {
      opened = true
      throw BackendArrivalB7Failure.damagedOwner
    }
    #expect(!opened && attachment.sourceKinds.isEmpty && attachment.manual == nil)
  }
  @Test func originalIdentityReuseWithDifferentBytesIsRefused() throws {
    let original = try Self.bookmark(), changed = try Self.bookmark(title: "Different",
      revision: Self.revision("7a09851a-2472-47c8-a7e7-873a9f17966f"))
    var originals = BackendArrivalB7Originals()
    try originals.remember(original)
    let reused = try Self.bookmark(title: "Different", revision: .init(id: original.versionId,
      parents: [], deviceId: original.originDeviceId, modifiedAt: original.modifiedAt, keyEpoch: original.keyEpoch))
    #expect(throws: BackendArrivalB7Failure.staleRevision) { try originals.remember(reused) }
    try originals.remember(changed)
    #expect(try BackendArrivalB7Originals(value: originals.value()).all == [original, changed])
  }
  @Test func passwordAttachmentStopsAWriterSuspendedAtProfileAdmission() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = B7AdmissionGate()
    let passwords = try Self.passwords(root, admission: { _ in await gate.suspend() })
    try await passwords.open(upgradeLegacy: false)
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let write = Task {
      try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
        try await passwords.cloudMerge(Self.login())
      }
    }
    await gate.entered()
    authority.invalidate()
    let draining = Task { await passwords.arrivalB7Drain(authority) }
    await gate.resume()
    await #expect(throws: (any Error).self) { try await write.value }
    await draining.value
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("browser-logins.bin").path))
  }
  @Test func passwordOriginalLivesInsideTheEncryptedOwnerEnvelope() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try Self.passwords(root)
    try await owner.open(upgradeLegacy: false)
    _ = try await owner.cloudMerge(Self.login())
    let first = try await owner.arrivalB7Capture(profiles: ["default"], deviceID: Self.device, keyEpoch: 2)
    let again = try await owner.arrivalB7Capture(profiles: ["default"], deviceID: Self.otherDevice, keyEpoch: 3)
    #expect(first == again)
    await owner.close()
    let reopened = try Self.passwords(root)
    try await reopened.open(upgradeLegacy: false)
    #expect(try await reopened.arrivalB7Originals() == first)
    let disk = try Data(contentsOf: root.appendingPathComponent("browser-logins.bin"))
    #expect(disk.range(of: Data("synthetic-password".utf8)) == nil)
  }
  @Test func scrapeNonemptyOrActiveRootsCannotClaimZeroHistory() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = BackendBrowserScrapingStore(dataRoot: root, changed: { _ in })
    #expect(try await store.arrivalB7HistoryInventory().coverage == [.init(category: .scrape, items: 0, complete: true)])
    try FileManager.default.createDirectory(at: root.appendingPathComponent("scrape/runs/existing"), withIntermediateDirectories: true)
    await #expect(throws: (any Error).self) { try await store.arrivalB7HistoryInventory() }
  }
  @Test func bothOldAndScopedPasswordCallShapesRemainDeclared() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Self.passwords(root)
    let lifetime = CloudArrivalWriteLifetime()
    let legacy: @Sendable (BackendCloudBrowserPassword, CloudArrivalWriteLifetime) async throws -> Bool = {
      try await store.arrivalRemoveCompared($0, lifetime: $1)
    }
    let scoped: @Sendable () async throws -> Bool = {
      let authority = BackendArrivalW5Browser.Authority(lifetime: lifetime, current: {})
      return try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
        try await legacy(Self.login(), lifetime)
      }
    }
    #expect(try await scoped())
  }
  @Test func stoppingDuringGraphAdmissionDrainsBeforeTheKeeperIsSealed() async throws {
    let gate = B7AdmissionGate(), drain = NativeArrivalW5BrowserStartDrain()
    let activated = Mutex(false), sealed = Mutex(false)
    let start = Task {
      try await drain.perform {
        await gate.suspend()
        activated.withLock { $0 = true }
      }
    }
    await gate.entered()
    let stop = Task { await drain.stop()
    sealed.withLock { $0 = true } }
    #expect(!sealed.withLock { $0 })
    await gate.resume()
    try await start.value
    await stop.value
    #expect(activated.withLock { $0 } && sealed.withLock { $0 })
    await #expect(throws: (any Error).self) { try await drain.perform {} }
  }
  @Test @MainActor func encryptedTabRecoveryIsDurableAndNeverChangesTheLiveDevice() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let custody = B7TabCustody(root: root)
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let file = root.appendingPathComponent("recovery.json")
    let tabs = NativeBrowserTabs(persist: false)
    _ = tabs.create(profile: "default", show: false)
    try await tabs.arrivalB7AttachTabs(subject: "synthetic-subject", deviceID: Self.device, epoch: 2, file: file,
      authority: authority, seal: { try await custody.seal($0) }, open: { try await custody.open($0) })
    let first = try await tabs.arrivalB7CaptureTabs(authority: authority)
    #expect(first.count == 1)
    #expect(try await tabs.arrivalB7CaptureTabs(authority: authority) == first)
    let foreign = try BackendArrivalBrowser.entry(.init(profileId: "default", recordType: .tab, identity: "foreign-tab",
      fields: CloudValue(.object([.init("url", .string("https://foreign.example.test/private"))])), deviceId: Self.otherDevice),
      revision: Self.revision())
    let before = tabs.list
    _ = try await tabs.arrivalB7MergeTab(foreign, authority: authority)
    #expect(tabs.list == before && tabs.tabs.allSatisfy { $0.webView == nil })
    #expect(try await tabs.arrivalB7VerifyTab(foreign, authority: authority))
    let disk = try String(contentsOf: file, encoding: .utf8)
    #expect(!disk.contains("foreign.example.test"))
    await tabs.arrivalB7DetachTabs(authority: authority)
    let fresh = NativeBrowserTabs(persist: false)
    try await fresh.arrivalB7AttachTabs(subject: "synthetic-subject", deviceID: Self.device, epoch: 2, file: file,
      authority: authority, seal: { try await custody.seal($0) }, open: { try await custody.open($0) })
    #expect(try await fresh.arrivalB7VerifyTab(foreign, authority: authority))
    #expect(fresh.tabs.isEmpty)
    await fresh.arrivalB7DetachTabs(authority: authority)
  }
  @Test @MainActor func retiredTabAttachmentCannotWriteRecoveryAfterSealSuspends() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let custody = B7TabCustody(root: root), pause = B7AdmissionGate()
    let authority = BackendArrivalW5Browser.Authority(lifetime: .init(), current: {})
    let tabs = NativeBrowserTabs(persist: false)
    _ = tabs.create(profile: "default", show: false)
    let file = root.appendingPathComponent("recovery.json")
    try await tabs.arrivalB7AttachTabs(subject: "synthetic-subject", deviceID: Self.device, epoch: 2, file: file,
      authority: authority, seal: { value in await pause.suspend()
      return try await custody.seal(value) },
      open: { try await custody.open($0) })
    let capture = Task { try await tabs.arrivalB7CaptureTabs(authority: authority) }
    await pause.entered()
    authority.invalidate()
    await tabs.arrivalB7DetachTabs(authority: authority)
    await pause.resume()
    await #expect(throws: (any Error).self) { try await capture.value }
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }
  @Test func originalPasswordVerificationReadsAndDecryptsTheOwnerFile() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Self.passwords(root)
    try await store.open(upgradeLegacy: false)
    _ = try await store.cloudMerge(Self.login())
    let entries = try await store.arrivalB7Capture(profiles: ["default"], deviceID: Self.device, keyEpoch: 2)
    let entry = try #require(entries.first)
    #expect(try await store.arrivalB7VerifyOriginal(entry))
    try Data("tampered-ciphertext".utf8).write(to: root.appendingPathComponent("browser-logins.bin"))
    await #expect(throws: (any Error).self) { try await store.arrivalB7VerifyOriginal(entry) }
  }
  @Test func actualSamePasswordKeeperResealsAndKeepsTheImportedOriginal() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try Self.profileStore(root)
    try await profiles.open()
    let raw = try Self.passwords(root, admission: { try await profiles.requireProfile($0) })
    try await raw.open(upgradeLegacy: false)
    let owners = NativeCloudBrowserPasswordsOwners.live(profiles: profiles, passwords: raw, stateRoot: root,
      gate: { true }, removeCompared: { try await raw.arrivalRemoveCompared($0, lifetime: .init()) },
      changes: { _ in {} }, macName: { _ in nil }, serviceClock: { 41 }, now: { 41 })
    #expect(await owners.store.canDeleteEverywhere() == false)
    await owners.store.use(keys: .init(epoch: 2, sharedKey: SymmetricKey(data: Data(repeating: 0x64, count: 32)),
      local: SymmetricKey(data: Data(repeating: 0x93, count: 32))))
    #expect(await owners.store.canDeleteEverywhere())
    let record = try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source,
      Self.login().identity, .browserPassword, Self.login())
    let entry = try BackendArrivalBrowserPasswords.entry(record, versionId: UUID().uuidString.lowercased(),
      parents: [UUID().uuidString.lowercased()], originDeviceId: Self.otherDevice, modifiedAt: 41, keyEpoch: 2)
    let ports = BackendArrivalBrowserPasswords.Ports(store: owners.store,
      inventory: { .init(entries: [], complete: false) }, authorize: {}, disposition: { _ in .required },
      isPublished: { _ in false }, retainConflict: { try await raw.arrivalB7Remember($0) },
      removal: { _ in throw ArrivalFailure.unavailable }, rememberOriginal: { try await raw.arrivalB7Adopt($0) },
      verifyOriginal: { try await raw.arrivalB7VerifyOriginal($0) })
    let exact = try #require(ports.store as? BackendProjectSecretFilesSavedDeleteOwner)
    #expect(exact === owners.store)
    let receipt = try await BackendArrivalBrowserPasswords(ports: ports).place(entry)
    #expect(receipt.versionId == entry.versionId)
    #expect(try await raw.arrivalB7Originals() == [entry])
    #expect(try await raw.arrivalB7VerifyOriginal(entry))
    await owners.store.use(keys: nil)
    #expect(await owners.store.canDeleteEverywhere() == false)
    try await profiles.close()
  }
  @Test @MainActor func acceptedOriginalsUseTheRealSignedIndexVerificationCapability() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let subject = "75f6d687-fb33-4912-b07e-6f52b8012766"
    let entry = try Self.bookmark()
    let summary = try ArrivalWholeSetProof.records([entry])
    let branches = try ArrivalWholeSetProof.branches([.init(id: "browser", summary: summary)])
    let inventory = ArrivalInventory(complete: true, items: try .init(summary.count), bytes: try .init(summary.bytes),
      root: branches.root, kinds: [.init(kind: "browser", items: try .init(summary.count),
        bytes: try .init(summary.bytes), root: summary.root)])
    let generation = try ArrivalCounter(1)
    let header = ArrivalIndexHeader(projectId: nil, generation: generation, parentGenerations: [.zero],
      scanComplete: true, kindRoots: CloudValue(.object([.init("browser", .string(summary.root))])),
      counts: CloudValue(.object([.init("browser", .string("1"))])), bytes: try .init(summary.bytes))
    let bytes = try CloudArrivalWire.encode(header) + Data([10]) + CloudArrivalWire.encode(entry) + Data([10])
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let key = Data(repeating: 0x28, count: 32)
    let sink = Mutex<Data?>(nil)
    let bundle = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "browser",
      storageClass: .secrets, keyEpoch: 2, createdBy: Self.device, createdAt: 41, format: CloudArrivalWire.indexFormat))
    let descriptor = try await bundle.sealIndex(rootKey: key,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
        let start = Int(offset)
        return bytes.subdata(in: start..<min(bytes.count, start + maximum))
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, data in sink.withLock { $0 = data } })
    let descriptorHash = try CloudArrivalWire.descriptorHash(descriptor)
    let requestID = UUID().uuidString.lowercased()
    let request = ArrivalPublishIndexRequest(requestId: requestID, scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: descriptorHash, indexBundleIds: [descriptor.bundleId],
      inventory: inventory, signature: "")
    let signature = CloudSecretsCrypto.encode(try signing.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request)).rawRepresentation)
    let answer = ArrivalIndexAnswer(requestId: requestID, generation: generation, descriptorHash: descriptorHash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: Self.device, signature: signature,
      publisherSignPublicJwk: publicKey, committedAt: 9_000)
    let wire = B7VerifiedWire(descriptor: descriptor, ciphertext: try #require(sink.withLock { $0 }), root: key, author: publicKey)
    let receiver = CloudArrivalReceiver(subject: subject, parts: wire, trust: wire, unlock: wire, placement: wire)
    let verified = try await receiver.readIndex(answer, projectId: nil)
    let file = root.appendingPathComponent("bookmarks.json")
    let owner = NativeBrowserBookmarksStore(file: file)
    _ = try owner.arrivalB7Merge(entry)
    try owner.arrivalB7Accept(verified, subject: subject)
    let disk = try NativeRPCValue.parseJSON(Data(contentsOf: file))
    let publication = try #require(disk["arrivalOriginals"]["publications"].elements?.first)
    #expect(publication["answer"]["committedAt"].number == 9_000)
    #expect(try NativeBrowserBookmarksStore(file: file).arrivalB7Originals() == [entry])
    #expect(throws: (any Error).self) { try owner.arrivalB7Accept(verified, subject: Self.otherDevice) }
  }
  @Test func aLocalReversionMintsANewDescendantAndRetentionDoesNotAdvanceCurrent() throws {
    let a = try BackendArrivalBrowser.record(Self.bookmark(title: "A"))
    let b = try BackendArrivalBrowser.record(Self.bookmark(title: "B"))
    var originals = BackendArrivalB7Originals()
    let first = try originals.admit(a, deviceID: Self.device, keyEpoch: 2, modifiedAt: 41)
    let second = try originals.admit(b, deviceID: Self.device, keyEpoch: 2, modifiedAt: 42)
    let third = try originals.admit(a, deviceID: Self.device, keyEpoch: 2, modifiedAt: 43)
    #expect(third.versionId != first.versionId && third.parents.contains(second.versionId))
    let conflict = try Self.bookmark(title: "Retained", revision: Self.revision(at: 100))
    try originals.remember(conflict)
    #expect(originals.original(recordId: a.recordId, payload: third.payload) == third)
    #expect(try BackendArrivalB7Originals(value: originals.value()).original(recordId: a.recordId, payload: third.payload) == third)
    var unversionedLocal = BackendArrivalB7Originals()
    try unversionedLocal.remember(conflict)
    let admitted = try unversionedLocal.admit(a, deviceID: Self.device, keyEpoch: 2, modifiedAt: 41)
    #expect(admitted.parents.isEmpty)
  }
  @Test @MainActor func failedBookmarkPersistenceDoesNotInventACommittedOriginal() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bookmarks.json")
    let kept = root.appendingPathComponent("original.json")
    let owner = NativeBrowserBookmarksStore(file: file)
    let a = try Self.bookmark(title: "A")
    _ = try owner.arrivalB7Merge(a)
    _ = try owner.arrivalB7Capture(deviceID: Self.device, keyEpoch: 2)
    try FileManager.default.moveItem(at: file, to: kept)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    #expect(owner.toggle(profile: "default", url: URL(string: "https://b7.example.test/"), title: "A", favicon: nil) == nil)
    #expect(owner.toggle(profile: "default", url: URL(string: "https://b7.example.test/"), title: "B", favicon: nil) == nil)
    #expect(throws: (any Error).self) { try owner.flush() }
    #expect(try owner.arrivalB7Originals() == [a])
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: kept, to: file)
    #expect(owner.toggle(profile: "default", url: URL(string: "https://b7.example.test/"), title: "A", favicon: nil) == false)
    #expect(owner.toggle(profile: "default", url: URL(string: "https://b7.example.test/"), title: "B", favicon: nil) == true)
    try owner.flush()
    let originals = try owner.arrivalB7Originals()
    #expect(originals.count == 2 && originals[1].parents.contains(a.versionId))
  }
  @Test func aMissingOrReplacedProfileRootIsUnavailableInsteadOfZero() async throws {
    let root = try Self.scratch()
    let displaced = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: displaced) }
    let owner = try Self.profileStore(root)
    try await owner.open()
    _ = try await owner.arrivalB7Profiles()
    try FileManager.default.moveItem(at: root, to: displaced)
    await #expect(throws: (any Error).self) { try await owner.arrivalB7Profiles() }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) { try await owner.arrivalB7Profiles() }
    try await owner.close()
  }
  private static func login() -> BackendCloudBrowserPassword {
    .init(profileId: "default", origin: "https://b7.example.test", username: "fixture", password: "synthetic-password", updatedAt: 41)
  }
  private static func passwords(_ root: URL,
    admission: @escaping @Sendable (String) async throws -> Void = { _ in }) throws -> BackendBrowserPasswords {
    try .init(dataRoot: root, cipher: .init(available: { true }, decrypt: { data in
      let clear = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: SymmetricKey(data: Data(repeating: 0x71, count: 32)))
      guard let value = String(data: clear, encoding: .utf8) else { throw CloudFailure.secretsLocked }
      return value
    }, encrypt: { value, _ in
      guard let sealed = try AES.GCM.seal(Data(value.utf8), using: SymmetricKey(data: Data(repeating: 0x71, count: 32))).combined else {
        throw CloudFailure.secretsLocked
      }
      return sealed
    }),
      host: .init(tab: { _ in nil }, fill: { _, _, _ in false }, copy: { _ in }, reveal: { _ in }),
      requireWriter: {}, requireProfile: admission)
  }
}

private actor B7HistoryArchive {
  private var arrived: Set<String> = []
  private(set) var original: ArrivalEntry?
  private(set) var merges = 0
  private(set) var started = false
  func arrive(_ id: String) { arrived.insert(id) }
  func files(_ ids: [String]) -> Bool { ids.allSatisfy(arrived.contains) }
  func merge(_ value: BackendArrivalHistory.Restoration) throws -> ArrivalPlacementReceipt {
    guard !value.running, !value.enqueue, value.readableValue.raw["autostart"].isNullish,
      value.readableValue.raw["outgoingQueue"].isNullish else { throw ArrivalBrowserHistoryFailure.invalidRecord }
    original = value.entry
    merges += 1
    return .init(recordId: value.entry.recordId, versionId: value.entry.versionId, rawSha256: value.entry.rawSha256)
  }
  func verify(_ value: BackendArrivalHistory.Restoration) -> Bool { original == value.entry }
}

private actor B7AdmissionGate {
  private var waiting: CheckedContinuation<Void, Never>?
  private var enteredWaiter: CheckedContinuation<Void, Never>?
  private var hasEntered = false
  func suspend() async {
    hasEntered = true
    enteredWaiter?.resume()
    enteredWaiter = nil
    await withCheckedContinuation { waiting = $0 }
  }
  func entered() async {
    if hasEntered { return }
    await withCheckedContinuation { enteredWaiter = $0 }
  }
  func resume() { waiting?.resume()
  waiting = nil }
}

private actor B7TabCustody {
  let root: URL
  private let key = SymmetricKey(data: Data(repeating: 0x45, count: 32))
  init(root: URL) { self.root = root }
  func seal(_ bytes: Data) throws -> BackendArrivalKeys.Sealed {
    let id = UUID().uuidString.lowercased()
    guard let encrypted = try AES.GCM.seal(bytes, using: key).combined else { throw CloudFailure.secretsLocked }
    try NativeArrivalB7OwnerFile.write(encrypted, to: root.appendingPathComponent(id))
    return .init(reference: id, rawBytes: Int64(bytes.count), rawSha256: CloudSyncBytes.hash(bytes))
  }
  func open(_ material: BackendArrivalKeys.Sealed) throws -> Data {
    guard UUID(uuidString: material.reference) != nil else { throw CloudFailure.invalidRequest }
    return try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: root.appendingPathComponent(material.reference))), using: key)
  }
}

/// Only the real receiver constructs ArrivalVerifiedIndex. This fixture supplies signed wire
/// bytes, encrypted index data and public verification facts; it has no setter for that capability.
private struct B7VerifiedWire: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort, ArrivalPlacementPort {
  let descriptor: ArrivalDescriptor
  let ciphertext: Data
  let root: Data
  let author: CloudPublicJWK
  func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
    guard bundleId == descriptor.bundleId else { throw ArrivalFailure.unavailable }
    return .init(requestId: UUID().uuidString.lowercased(), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      descriptor: descriptor, authorSignPublicJwk: author)
  }
  func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
    guard descriptor == self.descriptor, partNumber == 1 else { throw ArrivalFailure.unavailable }
    return ciphertext
  }
  func authorKey(deviceId: String) async throws -> CloudPublicJWK { author }
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
    guard storageClass == .secrets, keyEpoch == 2 else { throw ArrivalFailure.unavailable }
    return root
  }
  func stage(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
  func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
  func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
  func abandon(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
}
