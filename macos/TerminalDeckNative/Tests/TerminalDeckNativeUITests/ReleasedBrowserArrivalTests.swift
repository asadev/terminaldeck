import CryptoKit
import Foundation
import Network
import WebKit
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

/// Two independent Mac roots, real browser owners and WebKit stores, the released sync
/// engine and its existing disk-backed service fixture. No app, account or real profile is opened.
@MainActor
final class ReleasedBrowserArrivalTests: XCTestCase {
  private let subject = "8c5261a0-4030-4ad0-a942-f50b76697f71"
  private let aID = "e80f7eac-e769-446b-9fd4-536a3fdde314"
  private let bID = "b7f49436-b10c-4864-8cc6-e7c92b7cfc44"
  private var clock: Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
  private let profileID = "ac31647d-9985-4d1d-adcd-6555ebdf8f3c"
  private let origin = "https://browser-sync.example.test:8443"
  private var roots: [URL] = []
  private var rigs: [Rig] = []
  override func tearDown() async throws {
    for rig in rigs { await rig.close() }
    for root in roots { try? FileManager.default.removeItem(at: root) }
    rigs = []; roots = []
  }
  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("released-browser-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    roots.append(root); return root
  }
  private func rig() async throws -> Rig {
    let made = try Rig(root: scratch())
    try await made.open(); rigs.append(made); return made
  }
  private func content(device: String) async throws -> (CloudSecretsContent, CloudSecretsPolicy) {
    // The local service fixture renews its five-minute permission on each read.
    // A large transfer can take longer; the policy still checks the real clock.
    let policy = CloudSecretsPolicy(capabilities: {
      .init(features: ["cloud"], storageEntitled: true, aiSubscriptionsEnabled: false,
        expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + 300_000)
    }, now: { Int64(Date().timeIntervalSince1970 * 1000) })
    let account = CloudSubject(issuer: CloudWire.issuer, sub: subject)
    let recovery = try CloudRecoveryKeys(entropy: Data(repeating: 45, count: 32), sub: subject).publicKey
    let slot = KeySlot(.init(subject: account, deviceId: device, epoch: 1, version: .init(1),
      root: Data(repeating: 86, count: 32), recoveryPublicKey: recovery))
    return (CloudSecretsContent(subject: account, deviceId: device, local: slot, policy: policy), policy)
  }
  private func adapter(_ rig: Rig, device: String) async throws -> (CloudSecretsLogicalAdapter, CloudSecretsContent) {
    let (content, policy) = try await content(device: device)
    let admitted = BackendCloudSecretsLean.admitted([rig.sync])
    guard admitted.count == 1, let store = admitted.first, store.sourceId == BackendCloudBrowserData.source,
      BackendCloudSecretsLean.domains(admitted) == [CloudSecretsDomain.browserCookies.rawValue] else { throw CloudFailure.unavailable }
    return (CloudSecretsLogicalAdapter(store: store, content: content, policy: policy, deviceId: device,
      keepConflicts: { _ in throw CloudFailure.unavailable }, retainIncomingConflict: { _ in }), content)
  }
  private func engine(root: URL, device: String, server: CloudSyncFixtureServer,
    adapter: CloudSecretsLogicalAdapter, protected: CloudSecretsContent) async throws -> CloudSyncEngine {
    let store = try CloudSyncStore(root: root, subject: .init(issuer: CloudWire.issuer, sub: subject))
    let ordinary = try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in Data(repeating: 17, count: 32) })
    let engine = try CloudSyncEngine(store: store, transport: server, objects: server, content: ordinary,
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: device, epoch: 1,
      brainDomains: [], secretsDomains: [CloudSecretsDomain.browserCookies.rawValue], secretsContent: protected,
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in }, firstUpload: true)
    try await engine.register(adapter: adapter)
    return engine
  }
  private func seed(_ rig: Rig, sites: Bool = true) async throws -> Data {
    _ = try await rig.profiles.rename(id: "default", name: "Portable default")
    let profile: NativeRPCValue = .object([.init("id", .string(profileID)), .init("name", .string("Work")),
      .init("createdAt", .number(1000)), .init("avatar", .string(""))])
    _ = try await rig.profiles.cloudMergeProfile(profile, replace: false)
    try await rig.refresh()
    _ = try await rig.profiles.remember(profileID: profileID, url: origin + "/history", title: "History", at: 2000)
    try await rig.profiles.flushHistory()
    check(rig.bookmarks.toggle(profile: profileID, url: URL(string: origin + "/bookmark"), title: "Bookmark", favicon: nil) == true)
    try rig.bookmarks.flush()
    let cookie = CloudBrowserCookie(profileId: profileID, domain: "browser-sync.example.test", path: "/", name: "fixture-session",
      value: "synthetic-browser-session", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
    check(try await rig.bridge.cloudInsertKeepingLocal(cookie, beforeFirstNavigation: { true }) == .applied)
    let bytes = Data((0..<100_123).map { UInt8($0 % 251) })
    let ticket = try await rig.downloads.begin(context: rig.context, binding: .init(tabID: "source-fixture", profileID: profileID),
      suggested: "report.bin", source: URL(string: origin + "/download"), expected: Int64(bytes.count), cancel: {})
    try bytes.write(to: ticket.stagingURL)
    try await rig.downloads.finish(ticket)
    let failed = try await rig.downloads.begin(context: rig.context, binding: .init(tabID: "source-fixture", profileID: profileID),
      suggested: "failed.bin", source: URL(string: origin + "/failed-download"), expected: 100, cancel: {})
    await rig.downloads.fail(failed, message: "Fixture interrupted download")
    if sites {
      _ = try await rig.profiles.remember(profileID: profileID, url: "https://browser-sync.example.test:9443/other", title: "Other", at: 2001)
      try await rig.profiles.flushHistory()
      let page = SitePage(store: rig.webStore(profileID))
      try await page.load(origin)
      _ = try await page.run("localStorage.setItem('value', 'fixture local value'); return localStorage.getItem('value')")
      try await page.load("https://browser-sync.example.test:9443")
      _ = try await page.run("localStorage.setItem('other-port', 'separate origin'); return true")
      page.close()
    }
    return bytes
  }

  func testFreshMacSignsInAndBrowserDataArrivesWithSourceOffline() async throws {
    let a = try await rig(), b = try await rig()
    let bytes = try await seed(a)
    check(try a.tabs.cloudMergeTab(.init(id: "saved-work-tab", url: origin + "/tab", title: "Saved tab", profile: profileID)) == .applied)
    _ = a.tabs.create(isolated: true, profile: profileID, show: false)
    let serverRoot = try scratch()
    var server = try CloudSyncFixtureServer(root: serverRoot, device: aID)
    let (adapterA, contentA) = try await adapter(a, device: aID)
    let sender = try await engine(root: scratch(), device: aID, server: server, adapter: adapterA, protected: contentA)
    let saved = try await adapterA.snapshot(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: clock, watermarks: [:]))
    check(saved.operations.count > 10)
    // localStorage travels too; nothing in this cut is a gap.
    check(saved.coverage.map(\.complete) == [true])
    check(saved.coverage.map(\.blockedReasons) == [[]])
    _ = try await sender.enqueue(saved.operations, files: [])
    let receipts = try await sender.flush()
    negative(receipts.isEmpty)
    // Remove A's browser files and reopen only the Cloud service fixture before B joins.
    await a.close()
    try FileManager.default.removeItem(at: a.root)
    server = try CloudSyncFixtureServer(root: serverRoot, device: bID)
    let (adapterB, contentB) = try await adapter(b, device: bID)
    let receiver = try await engine(root: scratch(), device: bID, server: server, adapter: adapterB, protected: contentB)
    let imported = try await receiver.pull()
    negative(imported.isEmpty)
    check(imported.flatMap(\.results).allSatisfy { $0.status != .blocked })
    // The "Browser history and site data" row reads the browser owner's capture count on B.
    let browser = await receiver.placementProgress().first { $0.kind == .browser }
    let captured = try await receiver.coverage(sourceId: BackendCloudBrowserData.source).items
    check(captured > 0)
    check(browser?.counts.arrivedItems.value == Int64(captured))
    check(browser?.complete == true)
    let disk = try BackendBrowserProfiles(dataRoot: b.root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await disk.open()
    check(try await disk.state().profiles.contains { $0.id == profileID && $0.name == "Work" })
    check(try await disk.state().profiles.contains { $0.id == "default" && $0.name == "Portable default" })
    check(try await disk.arrivalB7History(profileID: profileID).contains { $0.url == origin + "/history" && $0.visits == 1 })
    let reopenedMarks = NativeBrowserBookmarksStore(file: b.root.appendingPathComponent("browser-bookmarks.json"))
    check(reopenedMarks.list(profile: profileID).contains { $0.url == origin + "/bookmark" })
    check(try await b.bridge.cloudCookies(profileID: profileID).contains { $0.name == "fixture-session" && $0.value == "synthetic-browser-session" && $0.httpOnly })
    let downloads = try await b.downloads.arrivalB7Snapshot(context: b.context)
    check(downloads.count == 2)
    check(downloads.contains { $0.state == .failed && $0.name == "failed.bin" })
    let completed = try XCTUnwrap(downloads.first { $0.state == .done })
    check(try Data(contentsOf: URL(fileURLWithPath: completed.path)) == bytes)
    check(completed.path.hasPrefix(b.root.path + "/downloads/"))
    // Each site's localStorage is readable on B through an ordinary page at its exact origin.
    let page = SitePage(store: b.webStore(profileID))
    defer { page.close() }
    try await page.load(origin)
    check(try await page.run("return localStorage.getItem('value')") == "fixture local value")
    try await page.load("https://browser-sync.example.test:9443")
    check(try await page.run("return localStorage.getItem('other-port')") == "separate origin")
    check(try await page.run("return String(localStorage.getItem('value'))") == "null")
    check(try await b.profiles.state().activeID == "default")
    // 22 Dec (Stage A): open tabs travel in the browser-tabs source, never as items of browser data (a 0.23.7 Mac
    // cannot decode a "tab" item and its saved-password feed would stop).
    check(!b.tabs.cloudCurrentTabs().contains { $0.id == "saved-work-tab" })
    check(!b.tabs.tabs.contains(where: \.isolated))
  }

  func testRealSizeCookieProfileTravelsWithDatedSessionsAndSourceOffline() async throws {
    let a = try await rig(), b = try await rig()
    let expiry = Date().addingTimeInterval(86_400.25)
    let migration = NativeBrowserCookieMigration()
    let dated = CloudBrowserCookie(profileId: "default", domain: "shape.example.test", path: "/", name: "dated-session",
      value: "synthetic-dated-session", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax,
      expires: expiry.timeIntervalSince1970, session: true)
    let nativeDated = try migration.cloudCookie(dated)
    check(!nativeDated.isSessionOnly && nativeDated.expiresDate != nil)
    check(abs(nativeDated.expiresDate!.timeIntervalSince(expiry)) < 1)
    let undated = CloudBrowserCookie(profileId: "default", domain: "shape.example.test", path: "/", name: "undated",
      value: "synthetic-undated", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax,
      expires: nil, session: true)
    let nativeUndated = try migration.cloudCookie(undated)
    check(nativeUndated.isSessionOnly && nativeUndated.expiresDate == nil)
    let store = a.webStore("default").httpCookieStore
    // A busy browser profile: a few hundred cookies over about a hundred sites. Match that size
    // and variety with synthetic values, never read or copy a person's sign-ins here.
    for n in 0..<360 {
      var properties: [HTTPCookiePropertyKey: Any] = [
        .originURL: URL(string: "https://shape-\(n % 114).example.test/")!, .path: "/",
        .name: "shape-\(n)", .value: String(repeating: "x", count: 190) + String(n),
        .secure: "TRUE", .expires: expiry, .sameSitePolicy: "lax"
      ]
      if n % 3 == 0 { properties[.discard] = "TRUE" }
      if n % 2 == 0 { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
      let cookie = try XCTUnwrap(HTTPCookie(properties: properties))
      await withCheckedContinuation { done in store.setCookie(cookie) { done.resume() } }
    }
    let native = try await a.bridge.cloudCookies(profileID: "default")
    check(native.count == 360)
    check(native.allSatisfy { $0.session == ($0.expires == nil) })
    let serverRoot = try scratch()
    var server = try CloudSyncFixtureServer(root: serverRoot, device: aID)
    let (source, contentA) = try await adapter(a, device: aID)
    let sender = try await engine(root: scratch(), device: aID, server: server, adapter: source, protected: contentA)
    let saved = try await source.snapshot(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: clock, watermarks: [:]))
    check(saved.coverage.allSatisfy(\.complete))
    check(saved.operations.count == 360)
    _ = try await sender.enqueue(saved.operations, files: [])
    check(!(try await sender.flush()).isEmpty)
    await a.close()
    try FileManager.default.removeItem(at: a.root)
    server = try CloudSyncFixtureServer(root: serverRoot, device: bID)
    let (destination, contentB) = try await adapter(b, device: bID)
    let receiver = try await engine(root: scratch(), device: bID, server: server, adapter: destination, protected: contentB)
    // Like the app scheduler, continue the protected feed after each ten-second slice.
    var found: [CloudBrowserCookie] = []
    for _ in 0..<8 {
      let landed = try await receiver.pull()
      check(landed.flatMap(\.results).allSatisfy { $0.status != .blocked })
      found = try await b.bridge.cloudCookies(profileID: "default")
      if found.count == native.count || landed.isEmpty { break }
    }
    XCTAssertEqual(found.count, 360)
    check(native.allSatisfy { expected in found.contains { $0.sameAttributes(as: expected) } })
    print("Browser scratch proof: 360 synthetic cookies saved and placed; real clock; source offline")
  }

  func testTabArrivalPreservesLocalTabSelectionAndExcludesIsolatedPages() async throws {
    let a = try await rig(), b = try await rig()
    let incoming = BrowserTabRecord(id: "shared-tab", url: origin + "/incoming", title: "Remote", profile: "default")
    check(try a.tabs.cloudMergeTab(incoming) == .applied)
    _ = a.tabs.create(isolated: true, show: false)
    let local = BrowserTabRecord(id: "shared-tab", url: origin + "/local", title: "Local", profile: "default")
    check(try b.tabs.cloudMergeTab(local) == .applied)
    let selected = b.tabs.selectedID
    let (source, _) = try await adapter(a, device: aID)
    let records = try await source.exportRecords()
    // 22 Dec (Stage A): no "tab" items in browser data; tabs travel in the browser-tabs source.
    check(!records.contains { $0.payload.raw["value"]["kind"].string == "tab" })
    check(b.tabs.cloudVerifyTab(local))
    check(b.tabs.selectedID == selected)
    check(b.tabs.tab(local.id)?.webView == nil)
    // A tab save has a stream of its own; no visit/cookie change or polling is needed.
    var changes = b.tabs.cloudTabChanges().makeAsyncIterator()
    let another = BrowserTabRecord(id: "another-tab", url: origin + "/other", profile: "default")
    check(try b.tabs.cloudMergeTab(another) == .applied)
    check(await changes.next() != nil)
    check(b.tabs.selectedID == selected)
    check(b.tabs.cloudVerifyTab(another))
    check(b.tabs.tab(another.id)?.webView == nil)
  }

  func testReversedPartsSurviveReceiverRestartAndPublishOnlyCompleteDownload() async throws {
    let a = try await rig(), b = try await rig()
    let expected = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let records = try await source.exportRecords().filter { $0.payload.raw["value"]["kind"].string == "download" }
    check(records.count > 4)
    let (_, protection) = try await adapter(b, device: bID)
    let keys = try await protection.storeKeys(label: BackendCloudBrowserData.source, epoch: 1)
    await b.sync.use(keys: keys)
    _ = try await b.sync.merge(records.last!)
    check(try await b.downloads.arrivalB7Snapshot(context: b.context).isEmpty)
    // A new store instance reopens the encrypted part journal; no sender path is consulted.
    let reopened = b.owner.store(root: b.root.appendingPathComponent("sync-parts"), requireWriter: {})
    await reopened.use(keys: keys)
    for record in records.dropLast().reversed() { _ = try await reopened.merge(record) }
    let rows = try await b.downloads.arrivalB7Snapshot(context: b.context)
    check(rows.count == 1)
    check(try Data(contentsOf: URL(fileURLWithPath: rows[0].path)) == expected)
    try checkEncryptedJournal(b.root.appendingPathComponent("sync-parts"))
    // Even after loss of the sync journal, a hand deletion stays local. The real
    // download ledger retains that destination; an incoming Cloud copy cannot undo it.
    try FileManager.default.removeItem(atPath: rows[0].path)
    let lostJournal = b.owner.store(root: b.root.appendingPathComponent("new-sync-parts"), requireWriter: {})
    await lostJournal.use(keys: keys)
    var outcome = CloudApplyStatus.applied
    for record in records { outcome = try await lostJournal.merge(record) }
    check(outcome == .keptBoth)
    negative(FileManager.default.fileExists(atPath: rows[0].path))
    check(try await lostJournal.verify(records.last!, outcome: .keptBoth))
  }
  private func checkEncryptedJournal(_ journal: URL) throws {
    if let files = FileManager.default.enumerator(at: journal, includingPropertiesForKeys: [.isRegularFileKey]) {
      for case let file as URL in files {
        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
        let encrypted = try Data(contentsOf: file)
        negative(encrypted.range(of: Data("synthetic-browser-session".utf8)) != nil)
        negative(encrypted.range(of: Data("report.bin".utf8)) != nil)
      }
    }
  }

  func testMalformedPartCannotWriteNativeState() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let record = try await source.exportRecords().first!
    let forged = CloudSecretRecord(sourceId: record.sourceId, recordId: record.recordId, domain: record.domain,
      payload: CloudValue(record.payload.raw.setting("index", .number(-1))))
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    do { _ = try await b.sync.merge(forged); XCTFail("Malformed part was accepted") } catch {}
    check(try await b.profiles.state().profiles.count == 1)
    check(try await b.downloads.arrivalB7Snapshot(context: b.context).isEmpty)
  }

  func testIndexedDBGapIsExplicitAndOtherBrowserDataRemainsReadable() async throws {
    let a = try await rig()
    _ = try await seed(a)
    let server = try LoopbackSite()
    try await server.start()
    defer { server.close() }
    let page = SitePage(store: a.webStore(profileID))
    defer { page.close() }
    try await page.load(server.origin, network: true)
    _ = try await page.run("""
      await new Promise((resolve, reject) => {
        const open = indexedDB.open('fixture', 1);
        open.onupgradeneeded = () => open.result.createObjectStore('items');
        open.onerror = () => reject(new Error('fixture'));
        open.onsuccess = () => {
          const db = open.result, tx = db.transaction('items', 'readwrite');
          tx.objectStore('items').put({value:'actual IndexedDB value'}, 'fixture');
          tx.oncomplete = () => { db.close(); resolve(true) };
          tx.onerror = () => reject(new Error('fixture'));
        };
      }); return 'seeded';
      """)
    page.close()
    do {
      _ = try await a.webStore(profileID).fetchData(of: [WKWebsiteDataTypeIndexedDBDatabases])
      XCTFail("This WebKit now exports IndexedDB; the native owner must use that supported path.")
    } catch {
      let native = error as NSError
      check(native.domain == WKErrorDomain && native.localizedDescription.contains("does not support fetching"))
    }
    let (source, _) = try await adapter(a, device: aID)
    let inventory = try await source.sourceInventory()
    check(inventory.count == 1 && !inventory[0].complete)
    check(inventory[0].items > 0)
    check(inventory[0].blockedReasons.contains(NativeCloudBrowserSiteData.indexedDBProblem))
    let records = try await source.exportRecords()
    check(records.contains { $0.payload.raw["value"]["kind"].string == "history" })
    check(records.contains { $0.payload.raw["value"]["kind"].string == "cookie" })
  }

  func testExistingLocalCookieIsKeptAndIncomingValueStaysEncrypted() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a, sites: false)
    let profile = try await a.profiles.state().profiles.first { $0.id == profileID }!
    _ = try await b.profiles.cloudMergeProfile(profile.wireValue, replace: false)
    try await b.refresh()
    let local = CloudBrowserCookie(profileId: profileID, domain: "browser-sync.example.test", path: "/", name: "fixture-session",
      value: "local-newer-session", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
    _ = try await b.bridge.cloudInsertKeepingLocal(local, beforeFirstNavigation: { true })
    let (source, _) = try await adapter(a, device: aID)
    let incoming = try await source.exportRecords().first { $0.payload.raw["value"]["kind"].string == "cookie" }!
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    check(try await b.sync.merge(incoming) == .keptBoth)
    check(try await b.bridge.cloudCookies(profileID: profileID).contains { $0.sameAttributes(as: local) })
    check(try await b.sync.verify(incoming, outcome: .keptBoth))
  }

  func testExistingLocalSiteValueIsKeptAndMissingOnesArrive() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a)
    let profile = try await a.profiles.state().profiles.first { $0.id == profileID }!
    _ = try await b.profiles.cloudMergeProfile(profile.wireValue, replace: false)
    try await b.refresh()
    let page = SitePage(store: b.webStore(profileID))
    defer { page.close() }
    try await page.load(origin)
    _ = try await page.run("localStorage.setItem('value', 'local newer value'); return true")
    let (source, _) = try await adapter(a, device: aID)
    let sites = try await source.exportRecords().filter { $0.payload.raw["value"]["kind"].string == "siteData" }
    check(sites.count == 2)
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    var outcomes: [CloudApplyStatus] = []
    for record in sites { outcomes.append(try await b.sync.merge(record)) }
    check(outcomes.sorted { $0.rawValue < $1.rawValue } == [.applied, .keptBoth])
    try await page.load(origin)
    check(try await page.run("return localStorage.getItem('value')") == "local newer value")
    try await page.load("https://browser-sync.example.test:9443")
    check(try await page.run("return localStorage.getItem('other-port')") == "separate origin")
  }

  func testDisappearedDownloadIsAnExplicitGapAndDoesNotBlockOtherBrowserData() async throws {
    let a = try await rig()
    _ = try await seed(a, sites: false)
    let rows = try await a.downloads.arrivalB7Snapshot(context: a.context)
    try FileManager.default.removeItem(atPath: XCTUnwrap(rows.first { $0.state == .done }).path)
    let (source, _) = try await adapter(a, device: aID)
    let inventory = try await source.sourceInventory()
    check(inventory.count == 1 && !inventory[0].complete)
    check(inventory[0].blockedReasons.contains(BackendBrowserDownloads.cloudMissingOriginal))
    let records = try await source.exportRecords()
    check(records.contains { $0.payload.raw["value"]["kind"].string == "history" })
    negative(records.contains { $0.payload.raw["value"]["kind"].string == "download" })
  }

  func testUnchangedNativeValuesKeepTheirRecordIdentities() async throws {
    let a = try await rig()
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let first = try await source.exportRecords()
    let second = try await source.exportRecords()
    check(first.count == second.count)
    check(zip(first, second).allSatisfy { pair in pair.0.recordId == pair.1.recordId && pair.0.payload == pair.1.payload })
  }
  func testSimultaneousNativeChangeCapturesWaitAndKeepTheSameValues() async throws {
    let a = try await rig()
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let first = Task { try await source.exportRecords() }
    let second = Task { try await source.exportRecords() }
    let one = try await first.value, two = try await second.value
    check(one.count == two.count)
    check(zip(one, two).allSatisfy { pair in pair.0.recordId == pair.1.recordId && pair.0.payload == pair.1.payload })
  }

  func testCookieWriteRollsBackAndSettlesItsPreparedPreimageOnRetry() async throws {
    let state = CookieState()
    let cookie = CloudBrowserCookie(profileId: "default", domain: "transaction.example.test", path: "/", name: "fixture",
      value: "synthetic-native-cookie", hostOnly: true, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
    let native = NativeArrivalBrowserCookies.Native(read: { state.cookies }, put: { value in
      state.cookies.removeAll { $0.identity == value.identity }; state.cookies.append(value)
    }, replace: { state.cookies = $0 })
    let transaction = BackendCloudBrowserData.NativeTransaction(expectedHash: nil,
      previous: { await state.previous }, prepare: { await state.prepare($0) }, commit: { try await state.commit() })
    do {
      _ = try await NativeCloudBrowserCookieData.place(cookie, native: native, replace: false, transaction: transaction)
      XCTFail("The failed durable commit was accepted")
    } catch {}
    check(state.cookies.isEmpty && state.previous != nil)
    state.failCommit = false
    check(try await NativeCloudBrowserCookieData.place(cookie, native: native, replace: false, transaction: transaction) == .applied)
    check(state.cookies.count == 1 && state.cookies[0].sameAttributes(as: cookie))
    check(state.previous == nil)
  }

  /// 31 Dec: one name for the exact host and for all subdomains; both are saved and both arrive, in either order.
  func testOneNameForHostAndSubdomainsArrivesAsTwoCookies() async throws {
    let a = try await rig(), b = try await rig(), c = try await rig()
    for (rig, device) in [(a, aID), (b, bID), (c, bID)] {
      let (_, content) = try await adapter(rig, device: device)
      await rig.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    }
    func cookie(_ value: String, hostOnly: Bool) -> CloudBrowserCookie {
      .init(profileId: "default", domain: (hostOnly ? "" : ".") + "pair.example.test", path: "/", name: "pair", value: value,
        hostOnly: hostOnly, httpOnly: true, secure: true, sameSite: .lax, expires: nil, session: true)
    }
    let exact = cookie("synthetic-exact", hostOnly: true), wide = cookie("synthetic-wide", hostOnly: false)
    let native = try NativeArrivalBrowserCookies.native(bridge: a.bridge, profile: "default")
    try await native.put(exact); try await native.put(wide)
    let records = try await a.sync.capture().filter { $0.payload.raw["value"]["kind"].string == "cookie" }
    check(records.count == 2)
    check(await a.sync.captureProblems().contains(NativeCloudBrowserData.cookieProblem) == false)
    for (rig, order) in [(b, records), (c, Array(records.reversed()))] {
      for record in order { check(try await rig.sync.merge(record) == .applied) }
      let found = try await rig.bridge.cloudCookies(profileID: "default")
      check(found.count == 2)
      check([exact, wide].allSatisfy { wanted in found.contains { $0.sameAttributes(as: wanted) } })
      // The receiver's own look finds the same two items: nothing is sent back.
      let again = try await rig.sync.capture().filter { $0.payload.raw["value"]["kind"].string == "cookie" }
      check(Set(again.map(\.recordId)) == Set(records.map(\.recordId)))
    }
  }

  // Review P2-M2, measured through the real owner, its WebKit cookie store and the released adapter.
  func testFiftyQuickChangesBecomeOneJoinedRead() async throws {
    let a = try await rig()
    a.joinQuiet = .seconds(1)
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let reads = ReadCount()
    let stop = a.owner.observe { Task { @MainActor in reads.value += 1; _ = try? await source.exportRecords() } }
    defer { stop() }
    try await Task.sleep(for: .seconds(3)) // observing starts; any first download tick is joined and read
    let heard0 = a.owner.heardChanges, asked0 = a.owner.askedReads
    for n in 0..<50 where n % 2 == 0 {
      let cookie = CloudBrowserCookie(profileId: profileID, domain: "browser-sync.example.test", path: "/", name: "quick-\(n)",
        value: "synthetic-\(n)", hostOnly: true, httpOnly: false, secure: true, sameSite: .lax, expires: nil, session: true)
      check(try await a.bridge.cloudInsertKeepingLocal(cookie, beforeFirstNavigation: { true }) == .applied)
      _ = try await a.profiles.remember(profileID: profileID, url: origin + "/quick-\(n)", title: "Quick", at: Double(3000 + n))
      try await a.profiles.flushHistory()
    }
    try await Task.sleep(for: .seconds(3))
    let heard = a.owner.heardChanges - heard0, asked = a.owner.askedReads - asked0
    // Before this fix every heard change started its own full read.
    print("P2-M2 measure: 25 cookie and 25 visit changes, \(heard) change events heard (before: \(heard) full reads), after: \(asked) read")
    check(heard > 1)
    check(asked == 1)
    // Changes during a running read ask for exactly one more read after it, not one each.
    let during = Task { @MainActor in try await source.exportRecords() }
    for n in 0..<20 {
      let cookie = CloudBrowserCookie(profileId: profileID, domain: "browser-sync.example.test", path: "/", name: "during-\(n)",
        value: "synthetic-\(n)", hostOnly: true, httpOnly: false, secure: true, sameSite: .lax, expires: nil, session: true)
      check(try await a.bridge.cloudInsertKeepingLocal(cookie, beforeFirstNavigation: { true }) == .applied)
    }
    _ = try await during.value
    try await Task.sleep(for: .seconds(3))
    print("P2-M2 measure: 20 changes around a running read, after: \(a.owner.askedReads - asked0 - asked) more read")
    check(a.owner.askedReads - asked0 - asked == 1)
  }

  // Review P2-M3: one large finished download, two looks on the sender, arrival on a second Mac.
  func testLargeDownloadIsHashedOncePerChangeAndKeepsNoSecondCopy() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a, sites: false)
    var large = Data(repeating: 0x5a, count: 4 * 1024 * 1024 + 77)
    for index in stride(from: 0, to: large.count, by: 4093) { large[index] = UInt8(truncatingIfNeeded: index) }
    let ticket = try await a.downloads.begin(context: a.context, binding: .init(tabID: "source-fixture", profileID: profileID),
      suggested: "large.bin", source: URL(string: origin + "/large"), expected: Int64(large.count), cancel: {})
    try large.write(to: ticket.stagingURL)
    try await a.downloads.finish(ticket)
    let (source, _) = try await adapter(a, device: aID)
    _ = try await source.exportRecords()
    let looked = try await source.exportRecords()
    // Two finished downloads, two looks: each file is hashed once (before: twice per file per look, plus the cut).
    let hashed = await a.downloads.cloudHashedFiles
    check(hashed == 2)
    let parts = looked.filter { $0.payload.raw["value"]["kind"].string == "download" && $0.payload.raw["value"]["bytes"].number == Double(large.count) }
    check(parts.count == (large.count + BackendCloudBrowserData.partBytes - 1) / BackendCloudBrowserData.partBytes)
    let held = try parts.reduce(0) { $0 + (try CloudSecretsCanonical.encode($1).count) }
    let journalA = try journalBytes(a.root.appendingPathComponent("sync-parts"))
    print("P2-M3 measure: download \(large.count) bytes; part records per look \(held) bytes; sender's extra copy before: >= \(large.count) bytes, after: \(journalA) bytes for all browser items; whole-file hashes for 2 files over 2 looks: \(hashed)")
    check(journalA < large.count / 8)
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    for record in parts.reversed() { _ = try await b.sync.merge(record) }
    check(try await b.sync.verify(parts[0], outcome: .applied))
    let arrived = try await b.downloads.arrivalB7Snapshot(context: b.context)
    let landed = try XCTUnwrap(arrived.first { $0.state == .done })
    check(try Data(contentsOf: URL(fileURLWithPath: landed.path)) == large)
    // The same parts again: already on this Mac, verified by its head, and no copy is made.
    check(try await b.sync.merge(parts[5]) == .alreadyPresent)
    check(try await b.sync.verify(parts[5], outcome: .alreadyPresent))
    let journalB = try journalBytes(b.root.appendingPathComponent("sync-parts"))
    print("P2-M3 measure: receiver's extra copy before: >= \(large.count) bytes, after: \(journalB) bytes")
    check(journalB < large.count / 8)
  }
  // Review P2-M3 (rest): one look of a 64 MB download is read from the file and queued page by page in the real
  // sync engine; the first saved copy is paged the same way; every part still arrives and the file lands whole.
  func testLargeDownloadLookIsQueuedPageByPage() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a, sites: false)
    var large = Data(repeating: 0x3c, count: 64 * 1024 * 1024 + 5)
    for index in stride(from: 0, to: large.count, by: 4093) { large[index] = UInt8(truncatingIfNeeded: index) }
    let ticket = try await a.downloads.begin(context: a.context, binding: .init(tabID: "source-fixture", profileID: profileID),
      suggested: "huge.bin", source: URL(string: origin + "/huge"), expected: Int64(large.count), cancel: {})
    try large.write(to: ticket.stagingURL)
    try await a.downloads.finish(ticket)
    let (source, contentA) = try await adapter(a, device: aID)
    let policy = try await content(device: aID).1
    let server = try CloudSyncFixtureServer(root: scratch(), device: aID)
    let sender = try await engine(root: scratch(), device: aID, server: server, adapter: source, protected: contentA)
    func cut() -> CloudSnapshotCut { .init(snapshotId: UUID().uuidString.lowercased(), at: clock, watermarks: [:]) }
    @Sendable func size(_ operations: [CloudOperation]) throws -> Int { try operations.reduce(0) { $0 + (try CloudSecretsCanonical.encode($1).count) } }
    // Before: the one-list look (still the contract of `capture()`), everything held and handed over at once.
    let before: Int, records: Int, wholeCount: Int
    do {
      let whole = try await source.exportRecords()
      records = try whole.reduce(0) { $0 + (try CloudSecretsCanonical.encode($1).count) }
      let old = try await source.changedSnapshot(cut: cut())
      before = try size(old.operations); wholeCount = old.operations.count
    }
    check(wholeCount > large.count / BackendCloudBrowserData.partBytes)
    // After: the same look through the service's paged send into the real engine.
    let batches = Batches()
    let receipt = try await CloudSecretsService.queueChangedPages(source, cut: cut(), policy: policy, enqueue: { operations in
      let bytes = try size(operations)
      await batches.add(operations, bytes: bytes)
      return try await sender.enqueue(operations, files: [])
    })
    let after = await batches.largest, calls = await batches.calls, sent = await batches.operations
    check(receipt?.operationIds.count == wholeCount)
    check(sent.count == wholeCount)
    check(calls >= large.count / CloudSecretsLogicalAdapter.pageBytes)
    check(after <= 4 * CloudSecretsLogicalAdapter.pageBytes)
    check(after < before / 16)
    // A second look with nothing changed queues nothing (the queued parts wait for the Cloud's receipt).
    _ = try await CloudSecretsService.queueChangedPages(source, cut: cut(), policy: policy, enqueue: { operations in
      let bytes = try size(operations)
      await batches.add(operations, bytes: bytes)
      return try await sender.enqueue(operations, files: [])
    })
    let callsAfter = await batches.calls
    check(callsAfter == calls)
    // The first saved copy: bounded pages, and the last page states the whole source.
    var pages = 0, largestPage = 0, copied = 0
    var last: CloudCoverage?
    for try await page in await source.snapshotPages(cut: cut()) {
      pages += 1; copied += page.operations.count
      largestPage = max(largestPage, try size(page.operations)); last = page.coverage.last
    }
    check(pages > 1 && copied == wholeCount && largestPage <= 4 * CloudSecretsLogicalAdapter.pageBytes)
    check(last?.items == wholeCount && last?.complete == true)
    print("P2-M3 measure (64 MB download): one look held \(records) bytes of part records and handed \(before) bytes of sealed records at once before; after: largest page \(after) bytes, \(calls) pages; first copy largest page \(largestPage) bytes in \(pages) pages")
    // Every part sent page by page opens on the other Mac, arrives (here in reverse order), and the file lands whole.
    let (_, receiver) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await receiver.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    var parts: [CloudSecretRecord] = []
    for operation in sent {
      let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: CloudSecretsCanonical.encode(operation.payload), maximumBytes: CloudWire.maximumBlobBytes)
      let record = try CloudWire.decode(CloudSecretRecord.self, from: try await receiver.open(envelope), maximumBytes: CloudWire.maximumPlainChunkBytes)
      if record.payload.raw["value"]["kind"].string == "download", record.payload.raw["value"]["bytes"].number == Double(large.count) { parts.append(record) }
    }
    check(parts.count == (large.count + BackendCloudBrowserData.partBytes - 1) / BackendCloudBrowserData.partBytes)
    for record in parts.reversed() { _ = try await b.sync.merge(record) }
    check(try await b.sync.verify(parts[0], outcome: .applied))
    let arrived = try await b.downloads.arrivalB7Snapshot(context: b.context)
    let landed = try XCTUnwrap(arrived.first { $0.state == .done && $0.name == "huge.bin" })
    check(try Data(contentsOf: URL(fileURLWithPath: landed.path)) == large)
  }
  private actor Batches {
    var calls = 0, largest = 0
    var operations: [CloudOperation] = []
    func add(_ batch: [CloudOperation], bytes: Int) { calls += 1; largest = max(largest, bytes); operations += batch }
  }

  // Silent failure: a damaged list of deleted profiles is an error, kept aside, and nothing missing is made again.
  func testDamagedDeletedProfilesListKeepsMissingProfilesFromBeingMadeAgain() async throws {
    let a = try await rig()
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let exported = try await source.exportRecords()
    let history = try XCTUnwrap(exported.first { $0.payload.raw["value"]["kind"].string == "history" })
    let b = try Rig(root: scratch())
    let removed = b.root.appendingPathComponent("browser-profiles-removed.json")
    try Data("[\"damaged".utf8).write(to: removed)
    try await b.open(); rigs.append(b)
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    do { _ = try await b.sync.merge(history); check(false) } catch { check(true) }
    negative(try await b.profiles.state().profiles.contains { $0.id == profileID })
    let names = try FileManager.default.contentsOfDirectory(atPath: b.root.path)
    check(names.contains { $0.hasPrefix("browser-profiles-removed.json" + DamagedFile.marker) })
    let problem = await b.profiles.damagedFilesProblem()
    check(problem != nil)
    // A profile that is here is not held back by the damaged list.
    check(try await b.profiles.cloudRemovedHere("default") == false)
  }
  private func journalBytes(_ folder: URL) throws -> Int {
    var total = 0
    if let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
      for case let file as URL in files {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if values.isRegularFile == true { total += values.fileSize ?? 0 }
      }
    }
    return total
  }

  // Review P2-S6: his delete rule. A profile deleted here is not made again by a later item from another Mac.
  func testProfileDeletedHereIsNotMadeAgainByLaterItems() async throws {
    let a = try await rig(), b = try await rig()
    _ = try await seed(a, sites: false)
    let (source, _) = try await adapter(a, device: aID)
    let (_, content) = try await adapter(b, device: bID)
    await b.sync.use(keys: try await content.storeKeys(label: BackendCloudBrowserData.source, epoch: 1))
    let exported = try await source.exportRecords()
    let first = try XCTUnwrap(exported.first { $0.payload.raw["value"]["kind"].string == "history" })
    check(try await b.sync.merge(first) == .applied)
    check(try await b.profiles.state().profiles.contains { $0.id == profileID })
    // The profile owner's own delete (the tab list is not refreshed: it reaches the app's shared models).
    _ = try await b.profiles.delete(id: profileID)
    _ = try await a.profiles.remember(profileID: profileID, url: origin + "/later", title: "Later", at: 3000)
    try await a.profiles.flushHistory()
    let later = try await source.exportRecords().filter { record in
      let kind = record.payload.raw["value"]["kind"].string
      return (kind == "history" && record.payload.raw["value"]["id"].string == origin + "/later") || kind == "cookie"
    }
    check(later.count == 2)
    for record in later {
      check(try await b.sync.merge(record) == .alreadyPresent)
      check(try await b.sync.verify(record, outcome: .alreadyPresent))
    }
    negative(try await b.profiles.state().profiles.contains { $0.id == profileID })
    let disk = try BackendBrowserProfiles(dataRoot: b.root, requireWriter: {}, deleteWebsiteData: { _ in })
    try await disk.open()
    negative(try await disk.state().profiles.contains { $0.id == profileID })
    check(try await disk.cloudRemovedHere(profileID))
  }
  @MainActor private final class ReadCount { var value = 0 }

  @MainActor private final class CookieState {
    var cookies: [CloudBrowserCookie] = []
    var previous: Data?
    var failCommit = true
    func prepare(_ bytes: Data) { previous = bytes }
    func commit() throws {
      if failCommit { throw CloudFailure.unavailable }
      previous = nil
    }
  }

  private func check(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(condition, "Released browser arrival assertion", file: file, line: line)
  }
  private func negative(_ condition: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(condition, "Released browser arrival assertion", file: file, line: line)
  }

  private actor KeySlot: CloudSecretsLocalKeyPort {
    var key: CloudSecretsLocalKey
    init(_ key: CloudSecretsLocalKey) { self.key = key }
    func read() -> CloudSecretsLocalKey? { key }
    func saveVerified(_ value: CloudSecretsLocalKey) { key = value }
    func archive(_ value: CloudSecretsLocalKey) {}
    func archived(epoch: Int) -> CloudSecretsLocalKey? { nil }
    func seenCloudEpoch() -> Int? { nil }
    func saveSeenCloudEpoch(_ epoch: Int) {}
  }
  @MainActor private final class Rig {
    let root: URL
    let profiles: BackendBrowserProfiles
    let bookmarks: NativeBrowserBookmarksStore
    let tabs: NativeBrowserTabs
    let bridge: NativeBrowserDataBridge
    let downloads: BackendBrowserDownloads
    let context = NativeRPCContext(caller: .nativeApp, ownerID: "released-browser-fixture")
    var storeIDs: [String: UUID] = [:]
    var stores: [String: WKWebsiteDataStore] = [:]
    var joinQuiet = NativeCloudBrowserData.quiet
    lazy var owner = NativeCloudBrowserData(access: { [self] in
      .init(profiles: profiles, bookmarks: bookmarks, dataBridge: bridge, downloads: downloads, context: context,
        store: { self.webStore($0) }, requireWriter: {}, refresh: { try await self.refresh() },
        reserve: { _, _, operation in try await operation() }, tabs: tabs)
    }, quiet: joinQuiet)
    lazy var sync = owner.store(root: root.appendingPathComponent("sync-parts"), requireWriter: {})
    init(root: URL) throws {
      self.root = root
      profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {}, deleteWebsiteData: { _ in })
      bookmarks = NativeBrowserBookmarksStore(file: root.appendingPathComponent("browser-bookmarks.json"))
      let link = StoreLink()
      tabs = NativeBrowserTabs(persist: false, websiteDataStore: { profile in link.owner!.webStore(profile) })
      bridge = NativeBrowserDataBridge(tabs: tabs, authorizeFetch: { _, _, _ in throw CloudFailure.unsafeConfiguration })
      downloads = try BackendBrowserDownloads(dataRoot: root, defaultFolder: root.appendingPathComponent("downloads"), applicationName: "Browser fixture",
        dependencies: .init(authorize: { _, _ in }, open: { _ in throw CloudFailure.unsafeConfiguration },
          reveal: { _ in throw CloudFailure.unsafeConfiguration }, chooseFolder: { _ in throw CloudFailure.unsafeConfiguration }))
      link.owner = self
    }
    func open() async throws {
      try await profiles.open(); try await refresh(); try await downloads.restore(context: context)
    }
    func refresh() async throws { tabs.applyNativeProfiles(try await profiles.state().wireValue.foundation!) }
    func webStore(_ profile: String) -> WKWebsiteDataStore {
      if let store = stores[profile] { return store }
      let id = storeIDs[profile] ?? UUID(); storeIDs[profile] = id
      let store = WKWebsiteDataStore(forIdentifier: id); stores[profile] = store; return store
    }
    func close() async {
      await bridge.shutdown(); try? await profiles.close()
      stores.removeAll()
      for id in storeIDs.values { try? await WKWebsiteDataStore.remove(forIdentifier: id) }
      storeIDs.removeAll()
    }
  }
  @MainActor private final class StoreLink { weak var owner: Rig? }
  @MainActor private final class LoopbackSite {
    let listener: NWListener
    var origin = ""
    private var ready: CheckedContinuation<Void, Error>?
    init() throws {
      let parameters = NWParameters.tcp
      parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
      listener = try NWListener(using: parameters)
      listener.newConnectionHandler = { connection in
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, error in
          guard error == nil else { connection.cancel(); return }
          let body = "<!doctype html><title>Owned fixture</title>"
          let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
          connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
      }
    }
    func start() async throws {
      try await withCheckedThrowingContinuation { continuation in
        ready = continuation
        listener.stateUpdateHandler = { [weak self] state in
          MainActor.assumeIsolated {
            guard let self, let waiting = self.ready else { return }
            switch state {
            case .ready:
              guard let port = self.listener.port else { self.ready = nil; waiting.resume(throwing: CloudFailure.unavailable); return }
              self.origin = "http://127.0.0.1:\(port.rawValue)"
              self.ready = nil; waiting.resume()
            case .failed(let error): self.ready = nil; waiting.resume(throwing: error)
            case .cancelled: self.ready = nil; waiting.resume(throwing: CancellationError())
            default: break
            }
          }
        }
        listener.start(queue: .main)
      }
    }
    func close() { listener.cancel() }
  }
  @MainActor private final class SitePage: NSObject, WKNavigationDelegate {
    private var view: WKWebView?
    private var loaded: CheckedContinuation<Void, Error>?
    init(store: WKWebsiteDataStore) {
      let configuration = WKWebViewConfiguration(); configuration.websiteDataStore = store
      view = WKWebView(frame: .zero, configuration: configuration)
      super.init(); view?.navigationDelegate = self
    }
    func load(_ origin: String, network: Bool = false) async throws {
      guard let view else { throw CloudFailure.unavailable }
      let timeout = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .seconds(15)) } catch { return }
        guard let self else { return }
        self.loaded?.resume(throwing: CloudFailure.unavailable); self.loaded = nil
        self.view?.stopLoading()
      }
      defer { timeout.cancel() }
      try await withCheckedThrowingContinuation { continuation in
        loaded = continuation
        let request = URLRequest(url: URL(string: origin + "/")!)
        if network { view.load(request) }
        else { view.loadSimulatedRequest(request, responseHTML: "<!doctype html><title>Fixture</title>") }
      }
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?.resume(); loaded = nil }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
      loaded?.resume(throwing: error); loaded = nil
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      loaded?.resume(throwing: error); loaded = nil
    }
    func run(_ script: String) async throws -> String? {
      guard let view else { throw CloudFailure.unavailable }
      return try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page) as? String
    }
    func close() {
      loaded?.resume(throwing: CancellationError()); loaded = nil
      view?.navigationDelegate = nil; view?.stopLoading(); view = nil
    }
  }
}
