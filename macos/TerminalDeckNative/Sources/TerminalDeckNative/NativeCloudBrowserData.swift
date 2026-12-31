import CryptoKit
import Foundation
import WebKit
import TerminalDeckBackend
import TerminalDeckNativeCore

/// One native owner over the browser already installed by composition. Account assembly
/// supplies this to the released secrets graph; none of the V2 activation/gates are used.
@MainActor
final class NativeCloudBrowserData {
  typealias DataStore = BackendCloudBrowserData
  static let cookieProblem = "Some browser cookies could not be saved from this Mac. Other browser data still travels."
  static let tabProblem = "Some browser tabs could not be saved from this Mac. Other browser data still travels."
  struct Access {
    let profiles: BackendBrowserProfiles
    let bookmarks: NativeBrowserBookmarksStore
    let dataBridge: NativeBrowserDataBridge
    let downloads: BackendBrowserDownloads
    let context: NativeRPCContext
    let store: @MainActor (String) -> WKWebsiteDataStore
    let requireWriter: @Sendable () throws -> Void
    let refresh: @MainActor () async throws -> Void
    /// The profile, whether only cookies are written (review P2-S4: a registered service worker does not hold those), the work.
    let reserve: @MainActor (String, Bool, @escaping @MainActor @Sendable () async throws -> CloudApplyStatus) async throws -> CloudApplyStatus
    var tabs: NativeBrowserTabs? = nil
  }
  private let access: @MainActor @Sendable () throws -> Access
  private var cookies: NativeCloudBrowserCookies?
  private var observers: [UUID: Task<Void, Never>] = [:]
  private var listeners: [UUID: @Sendable () -> Void] = [:]
  private var observed = false
  /// Review P2-M2: native changes (cookies, visits, bookmarks, download ticks, and the events
  /// this Mac's own arrivals emit) come in bursts. They are joined into ONE full read after a
  /// short quiet moment (and at the latest `longest` after the first unread change); while a
  /// read runs, any number of changes only asks for one more read after it.
  static let quiet: Duration = .seconds(3)
  static let longest: Duration = .seconds(30)
  private let quietFor: Duration
  private let longestFor: Duration
  private var wanted: ContinuousClock.Instant?
  private var reading = 0
  /// A read was asked for and has not started yet (it may wait behind an arrival): no second one is asked meanwhile.
  private var askedAt: ContinuousClock.Instant?
  private var joining: Task<Void, Never>?
  /// What the joining did, for the tests' before/after measure: changes heard and reads asked for.
  private(set) var heardChanges = 0
  private(set) var askedReads = 0
  init(access: @escaping @MainActor @Sendable () throws -> Access,
       quiet: Duration = NativeCloudBrowserData.quiet, longest: Duration = NativeCloudBrowserData.longest) {
    self.access = access; quietFor = quiet; longestFor = longest
  }
  static func live(dataRoot: URL, requireWriter: @escaping @Sendable () throws -> Void) -> Owners {
    let owner = NativeCloudBrowserData(access: {
      let browser = try NativeCompositionRoot.shared.browserForComposition()
      guard browser.started, let downloads = browser.arrivalB7Downloads else { throw CloudFailure.unavailable }
      return Access(profiles: browser.profiles, bookmarks: NativeBrowserBookmarksStore.shared,
        dataBridge: browser.dataBridge, downloads: downloads, context: browser.dependencies.uiContext,
        store: { browser.tabs.store(for: $0) }, requireWriter: browser.dependencies.requireWriter,
        refresh: { try await browser.cloudProfilesChanged() }, reserve: { profile, cookies, work in
          try await browser.cloudWithUnloadedProfile(profile, cookiesOnly: cookies, operation: work)
        }, tabs: browser.tabs)
    })
    let store = owner.store(root: dataRoot.appendingPathComponent("browser-cloud", isDirectory: true), requireWriter: requireWriter)
    return Owners(store: store, changes: { changed in owner.observe(changed) })
  }
  struct Owners: Sendable {
    let store: DataStore
    let changes: @Sendable (@escaping @Sendable () -> Void) -> @Sendable () -> Void
  }
  func store(root: URL, requireWriter: @escaping @Sendable () throws -> Void) -> DataStore {
    DataStore(root: root, ports: .init(capture: { [self] in try await capture() },
      apply: { [self] in try await apply($0, file: $1, replace: $2, transaction: $3) },
      verify: { [self] in try await verify($0, file: $1, outcome: $2) }), requireWriter: requireWriter)
  }
  nonisolated func observe(_ changed: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
    let id = UUID()
    let start = Task { @MainActor [self] in
      guard !Task.isCancelled else { return }
      listeners[id] = changed
      try? await startObserving()
    }
    return { start.cancel(); Task { @MainActor [self] in
      listeners[id] = nil
      if listeners.isEmpty {
        for task in observers.values { task.cancel() }
        observers.removeAll(); cookies?.close(); cookies = nil; observed = false
        joining?.cancel(); joining = nil; wanted = nil; askedAt = nil
      }
    } }
  }
  private func changed() {
    heardChanges += 1
    if wanted == nil { wanted = .now }
    join()
  }
  /// One timer for all waiting changes; nothing is scheduled while a read runs (its end does).
  private func join() {
    joining?.cancel(); joining = nil
    guard let first = wanted, reading == 0 else { return }
    var due = min(ContinuousClock.now + quietFor, first + longestFor)
    // An asked read that never starts (the Cloud side refused it) does not stop later reads for good.
    if let askedAt { due = max(due, askedAt + longestFor) }
    joining = Task { @MainActor [weak self] in
      do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
      guard let self, !Task.isCancelled, self.reading == 0, self.wanted != nil else { return }
      self.joining = nil; self.wanted = nil; self.askedAt = .now; self.askedReads += 1
      for listener in self.listeners.values { listener() }
    }
  }
  private func startObserving() async throws {
    guard !observed, !listeners.isEmpty else { return }
    let browser = try access()
    let profiles = try await browser.profiles.arrivalB7Profiles()
    guard !Task.isCancelled else { return }
    observed = true
    let cookieObserver = NativeCloudBrowserCookies(bridge: browser.dataBridge,
      beforeFirstNavigation: { _ in false }, changed: { [weak self] _ in self?.changed() })
    for profile in profiles.profiles { try cookieObserver.observe(profileId: profile.id) }
    cookies = cookieObserver
    watch(await browser.profiles.arrivalB7Changes())
    watch(browser.bookmarks.arrivalB7Changes())
    if let tabs = browser.tabs { watch(tabs.cloudTabChanges()) }
    let downloads = try await browser.downloads.updates(context: browser.context)
    let id = UUID()
    observers[id] = Task { @MainActor [weak self] in
      do {
        for try await _ in downloads {
          guard !Task.isCancelled, let self else { break }
          self.changed()
        }
      } catch { if !Task.isCancelled { self?.changed() } }
    }
  }
  private func watch<T: Sendable>(_ stream: AsyncStream<T>) {
    let id = UUID()
    observers[id] = Task { @MainActor [weak self] in
      for await _ in stream {
        guard !Task.isCancelled, let self else { break }
        self.changed()
      }
    }
  }
  private func capture() async throws -> DataStore.Capture {
    // A change heard during this read waits for its end: one more read, never one per change.
    reading += 1; askedAt = nil
    defer { reading -= 1; if reading == 0 { join() } }
    let browser = try access()
    try browser.requireWriter()
    try await startObserving()
    let state = try await browser.profiles.arrivalB7Profiles()
    try await browser.profiles.flushHistory()
    try browser.bookmarks.flush()
    let marks = try browser.bookmarks.arrivalB7Snapshot()
    var items: [DataStore.Item] = [], problems: [String] = []
    for profile in state.profiles {
      let raw = profile.wireValue
      if observed { try cookies?.observe(profileId: profile.id) }
      if !(try await browser.profiles.cloudIsImplicitDefault(profile)) {
        items.append(.init(kind: .profile, profile: raw, id: profile.id,
          material: .bytes(try CloudSyncCanonical.encode(CloudValue(raw)))))
      }
      // 22 Dec (Stage A): no per-tab items here. Tabs travel in the browser-tabs source; a 0.23.7 Mac cannot decode a
      // "tab" item and its whole saved-password feed would stop on it.
      let visits = try await browser.profiles.arrivalB7History(profileID: profile.id)
      for visit in visits {
        let value = BackendBrowserProfiles.visitValue(visit)
        items.append(.init(kind: .history, profile: raw, id: visit.url, material: .bytes(try CloudSyncCanonical.encode(CloudValue(value)))))
      }
      for mark in marks where mark.profileID == profile.id {
        items.append(.init(kind: .bookmark, profile: raw, id: mark.url,
          material: .bytes(BrowserBookmarks.encode([mark]))))
      }
      let time = Date().timeIntervalSince1970
      let live = try await browser.dataBridge.cloudCookies(profileID: profile.id).filter { $0.expires.map { $0 > time } ?? true }
      let chosen = CloudBrowserCookie.onePerIdentity(live, now: time)
      if chosen.differing > 0 { problems.append(Self.cookieProblem) }
      for cookie in chosen.kept {
        do { try cookie.validate() }
        catch { problems.append(Self.cookieProblem); continue }
        items.append(.init(kind: .cookie, profile: raw, id: cookie.identity, material: .bytes(try cookie.material(beside: false))))
        // The same name for all subdomains is a cookie of its own.
        if let wide = chosen.beside[cookie.identity] {
          items.append(.init(kind: .cookie, profile: raw, id: wide.besideIdentity, material: .bytes(try wide.material(beside: true))))
        }
      }
      // localStorage travels per exact origin. WebKit's own export (fetchData) returns only
      // sites loaded right now and its records name sites, not origins (measured 27 Nov), so
      // the origins come from this profile's history and each one is read through the V2
      // reader's hidden blank page. Only sites WebKit lists as storing data cost a page.
      // IndexedDB stays an explicit gap: WebKit refuses to export it.
      let siteTypes = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([
        WKWebsiteDataTypeCookies, WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache,
        WKWebsiteDataTypeHashSalt, WKWebsiteDataTypeScreenTime
      ])
      let native = await browser.store(profile.id).dataRecords(ofTypes: siteTypes)
      if native.contains(where: { $0.dataTypes.contains(WKWebsiteDataTypeIndexedDBDatabases) }) {
        problems.append(NativeCloudBrowserSiteData.indexedDBProblem)
      }
      let storing = Set(native.filter { $0.dataTypes.contains(WKWebsiteDataTypeLocalStorage) }.map { $0.displayName.lowercased() })
      for origin in NativeCloudBrowserSiteData.origins(visits.map(\.url), storing: storing) {
        do {
          let values = try await NativeCloudBrowserSiteData.read(store: browser.store(profile.id), origin: origin)
          guard !values.isEmpty else { continue }
          items.append(.init(kind: .siteData, profile: raw, id: origin,
            material: .bytes(try NativeCloudBrowserSiteData.encode(profileID: profile.id, origin: origin, values: values))))
        } catch is CancellationError { throw CancellationError() }
        catch { problems.append(NativeCloudBrowserSiteData.readProblem) }
      }
      if native.contains(where: { !$0.dataTypes.subtracting([WKWebsiteDataTypeLocalStorage, WKWebsiteDataTypeIndexedDBDatabases]).isEmpty }) {
        problems.append(NativeCloudBrowserSiteData.otherStorageProblem)
      }
    }
    let downloads = browser.downloads
    let completed = try await downloads.cloudFiles(context: browser.context)
    problems.append(contentsOf: completed.problems)
    for item in completed.items {
      guard let profile = state.profiles.first(where: { $0.id == item.profile["id"].string }) else { throw CloudFailure.invalidRequest }
      items.append(.init(kind: item.kind, profile: profile.wireValue, id: item.id, material: item.material, metadata: item.metadata))
    }
    return .init(items: items, problems: Array(Set(problems)).sorted())
  }
  private func apply(_ value: DataStore.Value, file: URL, replace: Bool, transaction: DataStore.NativeTransaction) async throws -> CloudApplyStatus {
    let browser = try access()
    try browser.requireWriter()
    if let lifetime = CloudArrivalWriteLifetime.current { try lifetime.check() }
    // 22 Dec (Stage A): a "tab" item 0.23.7.8 may have sent is read and ignored (tabs travel in browser-tabs), never refused.
    if value.kind == .tab { return .alreadyPresent }
    let bytes = value.kind == .download ? Data() : try Data(contentsOf: file)
    // Validate logical identity before creating the target profile. A well-formed transport
    // part is not proof that its native value belongs to the advertised browser owner.
    switch value.kind {
    case .tab:
      try Self.validateTab(JSONDecoder().decode(BrowserTabRecord.self, from: bytes), id: value.id, profile: value.profileID)
    case .profile:
      guard value.id == value.profileID,
        CloudValue(try NativeRPCValue.parseJSON(bytes)) == value.profile else { throw CloudFailure.invalidRequest }
    case .history:
      let raw = try NativeRPCValue.parseJSON(bytes)
      guard raw["profileId"].string == value.profileID, raw["url"].string == value.id,
        BrowserHistory.visitable(value.id) == value.id, let title = raw["title"].string,
        BrowserHistory.cleanTitle(title) == title, let at = raw["visitedAt"].number, at.isFinite, at >= 0,
        let visits = raw["visits"].number, visits >= 1, visits < Double(Int.max), visits.rounded() == visits else {
        throw CloudFailure.invalidRequest
      }
    case .bookmark:
      let rows = BrowserBookmarks.decode(bytes)
      guard rows.count == 1, let row = rows.first, row.profileID == value.profileID, row.url == value.id,
        CloudValue(try NativeRPCValue.parseJSON(bytes)) == CloudValue(try NativeRPCValue.parseJSON(BrowserBookmarks.encode(rows))) else {
        throw CloudFailure.invalidRequest
      }
    case .cookie:
      guard try CloudBrowserCookie.received(bytes, id: value.id).cookie.profileId == value.profileID else { throw CloudFailure.invalidRequest }
    case .siteData: _ = try NativeCloudBrowserSiteData.decode(bytes, value: value)
    case .download: try BackendBrowserDownloads.cloudValidateFile(value)
    case .downloadRecord:
      try BackendBrowserDownloads.cloudValidateRecord(value)
      guard CloudValue(try NativeRPCValue.parseJSON(bytes)) == value.metadata else { throw CloudFailure.invalidRequest }
    }
    // Review P2-S6: a profile he deleted on this Mac stays deleted. Nothing is placed and the
    // profile is not made again; the Cloud keeps the item (removals never travel).
    if try await browser.profiles.cloudRemovedHere(value.profileID) { return .alreadyPresent }
    let profileOutcome = try await browser.profiles.cloudMergeProfile(value.profile.raw, replace: value.kind == .profile && replace,
      expectingHash: value.kind == .profile ? transaction.expectedHash : nil)
    try await browser.refresh()
    if value.kind == .profile { return profileOutcome }
    // No incoming item may fall back to whichever profile happens to be selected here.
    try await browser.profiles.requireProfile(value.profileID)
    if value.kind == .download {
      let downloads = browser.downloads
      return try await downloads.cloudMergeFile(value, source: file, context: browser.context)
    }
    switch value.kind {
    case .tab:
      guard let tabs = browser.tabs else { throw CloudFailure.unavailable }
      return try tabs.cloudMergeTab(JSONDecoder().decode(BrowserTabRecord.self, from: bytes))
    case .history:
      let raw = try NativeRPCValue.parseJSON(bytes)
      guard raw["profileId"].string == value.profileID, raw["url"].string == value.id else { throw CloudFailure.invalidRequest }
      return try await browser.profiles.cloudMergeVisit(raw, replace: replace, expectingHash: transaction.expectedHash)
    case .bookmark:
      let marks = BrowserBookmarks.decode(bytes)
      guard marks.count == 1, let mark = marks.first, mark.profileID == value.profileID, mark.url == value.id else { throw CloudFailure.invalidRequest }
      return try browser.bookmarks.cloudMerge(mark, replace: replace, expectingHash: transaction.expectedHash)
    case .cookie:
      let (cookie, beside) = try CloudBrowserCookie.received(bytes, id: value.id)
      guard cookie.profileId == value.profileID else { throw CloudFailure.invalidRequest }
      if cookie.expires.map({ $0 <= Date().timeIntervalSince1970 }) == true { return .alreadyPresent }
      return try await browser.reserve(value.profileID, true) {
        let native = try NativeArrivalBrowserCookies.native(bridge: browser.dataBridge, profile: value.profileID)
        return try await NativeCloudBrowserCookieData.place(cookie, beside: beside, native: native, replace: replace, transaction: transaction)
      }
    case .downloadRecord: return try await browser.downloads.cloudMergeRecord(value, replace: replace, context: browser.context)
    case .siteData:
      let storage = try NativeCloudBrowserSiteData.decode(bytes, value: value)
      return try await browser.reserve(value.profileID, false) {
        try await NativeCloudBrowserSiteData.place(storage, store: browser.store(value.profileID), replace: replace, transaction: transaction)
      }
    case .profile, .download: throw CloudFailure.invalidRequest
    }
  }
  private func verify(_ value: DataStore.Value, file: URL, outcome: CloudApplyStatus) async throws -> Bool {
    if outcome == .keptBoth { return true } // the sync adapter retains the encrypted incoming conflict
    let browser = try access()
    if try await browser.profiles.cloudRemovedHere(value.profileID) { return true }
    let bytes = value.kind == .download ? Data() : try Data(contentsOf: file)
    switch value.kind {
    case .tab:
      return true
    case .profile:
      let disk = try BackendBrowserProfiles(dataRoot: browser.profiles.dataRoot, requireWriter: {}, deleteWebsiteData: { _ in })
      try await disk.open()
      return try await disk.state().profiles.contains { $0.id == value.profileID && CloudValue($0.wireValue) == value.profile }
    case .history:
      try await browser.profiles.flushHistory()
      let disk = try BackendBrowserProfiles(dataRoot: browser.profiles.dataRoot, requireWriter: {}, deleteWebsiteData: { _ in })
      try await disk.open()
      let raw = try NativeRPCValue.parseJSON(bytes)
      return try await disk.arrivalB7History(profileID: value.profileID).contains {
        $0.url == raw["url"].string && $0.title == raw["title"].string && $0.visitedAt == raw["visitedAt"].number && Double($0.visits) == raw["visits"].number
      }
    case .bookmark:
      guard let mark = BrowserBookmarks.decode(bytes).first else { return false }
      return try browser.bookmarks.cloudVerify(mark)
    case .cookie:
      let cookie = try CloudBrowserCookie.received(bytes, id: value.id).cookie
      if cookie.expires.map({ $0 <= Date().timeIntervalSince1970 }) == true { return true }
      return try await browser.dataBridge.cloudCookies(profileID: value.profileID).contains { $0.sameAttributes(as: cookie) }
    case .download: return try await browser.downloads.cloudVerifyFile(value)
    case .downloadRecord: return try await browser.downloads.cloudVerifyRecord(value)
    case .siteData:
      let storage = try NativeCloudBrowserSiteData.decode(bytes, value: value)
      let current = NativeCloudBrowserSiteData.map(try await NativeCloudBrowserSiteData.read(store: browser.store(value.profileID), origin: storage.origin))
      return storage.values.allSatisfy { current[Data($0.key.utf8)] == Data($0.value.utf8) }
    }
  }
  private static func validateTab(_ tab: BrowserTabRecord, id: String, profile: String) throws {
    guard !tab.isolated, !id.isEmpty, tab.id == id,
      BackendBrowserProfiles.normalizedID(tab.profile) == profile else { throw CloudFailure.invalidRequest }
    if !tab.url.isEmpty {
      guard let address = URLComponents(string: tab.url),
        ["http", "https"].contains(address.scheme?.lowercased() ?? ""), address.host?.isEmpty == false,
        address.user == nil, address.password == nil else { throw CloudFailure.invalidRequest }
    }
  }
}

@MainActor
enum NativeCloudBrowserStorageFailure: Error { case rollbackFailed }

@MainActor
enum NativeCloudBrowserCookieData {
  private struct Previous: Codable { let cookies: [CloudBrowserCookie]; let incoming: CloudBrowserCookie }
  private static func same(_ left: [CloudBrowserCookie], _ right: [CloudBrowserCookie]) -> Bool {
    left.count == right.count && left.allSatisfy { cookie in right.contains { $0.sameAttributes(as: cookie) } }
  }
  /// The very same cookie: the exact host's and the subdomains' one share their identity and never stand for each other here.
  private static func sameCookie(_ one: CloudBrowserCookie, _ two: CloudBrowserCookie) -> Bool {
    one.identity == two.identity && one.hostOnly == two.hostOnly
  }
  private static func restore(_ prior: Previous, native: NativeArrivalBrowserCookies.Native) async throws -> Bool {
    let current = try await native.read()
    let before = prior.cookies.first { sameCookie($0, prior.incoming) }
    let present = current.first { sameCookie($0, prior.incoming) }
    if present?.sameAttributes(as: prior.incoming) != true {
      // A later local renewal must not be erased by replaying an old recovery journal.
      return before == nil ? present == nil : present?.sameAttributes(as: before!) == true
    }
    var restored = current.filter { !sameCookie($0, prior.incoming) }
    if let before { restored.append(before) }
    try await native.replace(restored)
    guard same(try await native.read(), restored) else { throw NativeCloudBrowserStorageFailure.rollbackFailed }
    return true
  }
  static func place(_ cookie: CloudBrowserCookie, beside: Bool = false, native: NativeArrivalBrowserCookies.Native,
    replace: Bool, transaction: BackendCloudBrowserData.NativeTransaction) async throws -> CloudApplyStatus {
    if let pending = try await transaction.previous() {
      guard try await restore(JSONDecoder().decode(Previous.self, from: pending), native: native) else { return .keptBoth }
    }
    let before = try await native.read()
    var existing = before.first { sameCookie($0, cookie) }
    if existing == nil, !beside, let other = before.first(where: { $0.identity == cookie.identity }) {
      // Only the other one of the two is here: a conflict, unless it came as the subdomains' half of this same pair.
      var pair = false
      if cookie.hostOnly { pair = try await transaction.landed(cookie.besideIdentity) }
      if !pair { existing = other }
    }
    if let existing {
      if existing.sameAttributes(as: cookie) { try await transaction.commit(); return .alreadyPresent }
      guard replace, try CloudSyncBytes.hash(existing.material(beside: beside)) == transaction.expectedHash else { return .keptBoth }
    }
    let prior = Previous(cookies: before, incoming: cookie)
    try await transaction.prepare(CloudSyncCanonical.encode(prior))
    do {
      if let lifetime = CloudArrivalWriteLifetime.current { try lifetime.check() }
      try await native.put(cookie)
      guard try await native.read().contains(where: { $0.sameAttributes(as: cookie) }) else { throw CloudFailure.checksumMismatch }
      try await transaction.commit()
      return .applied
    } catch {
      let original = error
      let rollback = Task { @MainActor in
        // Physical cleanup survives cancellation of the account that accepted this write.
        try await restore(prior, native: native)
      }
      guard (try? await rollback.value) == true else { throw NativeCloudBrowserStorageFailure.rollbackFailed }
      throw original
    }
  }
}


@MainActor
enum NativeCloudBrowserSiteData {
  static let indexedDBProblem = "Browser site databases (IndexedDB) cannot travel: the browser engine cannot export them and does not list every site's exact address."
  static let otherStorageProblem = "Some other browser website data cannot travel: the browser engine cannot export it."
  static let readProblem = "Some browser site storage could not be read this time; it travels on the next save."

  struct Entry: Codable, Equatable, Sendable { let key: String; let value: String }
  struct Storage: Codable, Equatable, Sendable { let profileId: String; let origin: String; let values: [Entry] }
  private struct Previous: Codable { let before: [Entry]; let written: [Entry] }

  /// Exact origins from history whose site WebKit lists as storing localStorage.
  static func origins(_ urls: [String], storing: Set<String>) -> [String] {
    guard !storing.isEmpty else { return [] }
    var found: Set<String> = []
    for url in urls {
      guard let origin = BackendBrowserPasswords.origin(url), let host = URLComponents(string: origin)?.host?.lowercased(),
        storing.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { continue }
      found.insert(origin)
    }
    return found.sorted()
  }
  /// Swift String equality normalizes Unicode; site keys are compared by their exact bytes.
  static func map(_ entries: [Entry]) -> [Data: Data] {
    Dictionary(entries.map { (Data($0.key.utf8), Data($0.value.utf8)) }, uniquingKeysWith: { first, _ in first })
  }
  private static func sorted(_ entries: [Entry]) -> [Entry] {
    entries.sorted { Array($0.key.utf16).lexicographicallyPrecedes(Array($1.key.utf16)) }
  }
  static func encode(profileID: String, origin: String, values: [Entry]) throws -> Data {
    try CloudSyncCanonical.encode(Storage(profileId: profileID, origin: origin, values: sorted(values)))
  }
  static func decode(_ bytes: Data, value: BackendCloudBrowserData.Value) throws -> Storage {
    let storage = try JSONDecoder().decode(Storage.self, from: bytes)
    guard storage.profileId == value.profileID, storage.origin == value.id,
      BackendBrowserPasswords.origin(storage.origin) == storage.origin, !storage.values.isEmpty,
      map(storage.values).count == storage.values.count,
      try encode(profileID: storage.profileId, origin: storage.origin, values: storage.values) == bytes else {
      throw CloudFailure.invalidRequest
    }
    return storage
  }
  /// Reads one origin's localStorage through the V2 reader's hidden blank page (its local
  /// frames come first), then closes the page. One page at a time, never the site's own page.
  static func read(store: WKWebsiteDataStore, origin: String) async throws -> [Entry] {
    let page = try await NativeArrivalWebKitExport.Page.open(store: store, origin: origin)
    do {
      var entries: [Entry] = []
      while true {
        let frame = try await page.next()
        guard frame["type"].string == "local" else { break }
        entries.append(try await Task.detached(priority: .utility) {
          Entry(key: try NativeArrivalWebKitExport.units(frame["key"], site: origin),
            value: try NativeArrivalWebKitExport.units(frame["value"], site: origin))
        }.value)
      }
      try await page.close()
      return entries
    } catch {
      try? await page.close()
      throw error
    }
  }
  private static func write(store: WKWebsiteDataStore, origin: String, set: [Entry], remove: [String] = []) async throws {
    let page = try NativeArrivalWebKitImport.Page(store: store, origin: origin)
    defer { page.close() }
    try await page.load()
    for entry in set { try await page.local(key: entry.key, value: entry.value) }
    for key in remove { try await page.removeLocal(key: key) }
  }
  /// A value this Mac wrote and nobody changed since goes back to what was there before.
  private static func restore(_ prior: Previous, store: WKWebsiteDataStore, origin: String) async throws -> Bool {
    let current = map(try await read(store: store, origin: origin)), before = map(prior.before)
    var set: [Entry] = [], remove: [String] = [], settled = true
    for entry in prior.written {
      let key = Data(entry.key.utf8), now = current[key]
      if now == Data(entry.value.utf8) {
        if let old = prior.before.first(where: { Data($0.key.utf8) == key }) { set.append(old) } else { remove.append(entry.key) }
      } else if now != before[key] { settled = false }
    }
    if !set.isEmpty || !remove.isEmpty {
      try await write(store: store, origin: origin, set: set, remove: remove)
      let after = map(try await read(store: store, origin: origin))
      guard set.allSatisfy({ after[Data($0.key.utf8)] == Data($0.value.utf8) }),
        remove.allSatisfy({ after[Data($0.utf8)] == nil }) else { throw NativeCloudBrowserStorageFailure.rollbackFailed }
    }
    return settled
  }
  /// The cookie rule: a key missing here is added; a different value here is kept unless the
  /// person chose to replace exactly the local version (its hash) the conflict was shown for.
  static func place(_ storage: Storage, store: WKWebsiteDataStore, replace: Bool,
    transaction: BackendCloudBrowserData.NativeTransaction) async throws -> CloudApplyStatus {
    if let pending = try await transaction.previous() {
      guard try await restore(JSONDecoder().decode(Previous.self, from: pending), store: store, origin: storage.origin) else { return .keptBoth }
    }
    let local = try await read(store: store, origin: storage.origin)
    let before = map(local)
    let missing = storage.values.filter { before[Data($0.key.utf8)] == nil }
    let differing = storage.values.filter { entry in before[Data(entry.key.utf8)].map { $0 != Data(entry.value.utf8) } ?? false }
    if missing.isEmpty && differing.isEmpty { try await transaction.commit(); return .alreadyPresent }
    let localHash = CloudSyncBytes.hash(try encode(profileID: storage.profileId, origin: storage.origin, values: local))
    let overwrite = !differing.isEmpty && replace && localHash == transaction.expectedHash
    let written = missing + (overwrite ? differing : [])
    guard !written.isEmpty else { return .keptBoth }
    let keys = Set(written.map { Data($0.key.utf8) })
    let prior = Previous(before: local.filter { keys.contains(Data($0.key.utf8)) }, written: written)
    try await transaction.prepare(CloudSyncCanonical.encode(prior))
    do {
      if let lifetime = CloudArrivalWriteLifetime.current { try lifetime.check() }
      try await write(store: store, origin: storage.origin, set: written)
      let after = map(try await read(store: store, origin: storage.origin))
      guard written.allSatisfy({ after[Data($0.key.utf8)] == Data($0.value.utf8) }) else { throw CloudFailure.checksumMismatch }
      try await transaction.commit()
      return differing.isEmpty || overwrite ? .applied : .keptBoth
    } catch {
      let original = error
      let rollback = Task { @MainActor in try await restore(prior, store: store, origin: storage.origin) }
      guard (try? await rollback.value) != nil else { throw NativeCloudBrowserStorageFailure.rollbackFailed }
      throw original
    }
  }
}
