import AppKit
import Observation
import WebKit
import TerminalDeckNativeCore
import TerminalDeckBackend

/// The native browser's tabs — each one a tab in the main window's strip,
/// beside the session tabs, exactly like the Electron app. The strip (lane S)
/// draws them from here; the window shows `NativeBrowserScreen(tabId:)` for the
/// chosen one.
///
/// ## The API the strip uses
///
///     let store = NativeBrowserTabs.shared
///     store.tabs                      // [NativeBrowserTab], in strip order (observable)
///       tab.id                        // stable String id — the strip item's id, kind "browser"
///       tab.displayTitle              // page title, else host, else "New Tab"
///       tab.favicon                   // NSImage? (16 pt), nil until the site's icon loads
///       tab.url                       // URL? — nil while on "Open a page"
///       tab.isLoading                 // Bool
///       tab.isolated                  // Bool — own in-memory cookies (draw an accent)
///     store.create(url:after:)        // a new tab (nil url = "Open a page"); returns it
///     store.close(id)                 // stop it and drop it
///     store.select(id)                // the strip chose it (call when it is shown)
///     store.move(id, to: index)       // reorder (index among browser tabs, after the move)
///     store.selectedID                // the browser tab last chosen, if any
///     store.onSelect = { id in … }    // the browser asks the window to show a tab:
///                                     // ⌘T, a link opened in a new tab, a page's window.open
///
/// Closing never chooses a neighbour itself: the strip mixes sessions and
/// browser tabs, so the strip picks what to show next when `tabs` loses the
/// chosen one. Tabs are kept across relaunch (address, title, profile, Isolated).
@MainActor
@Observable
final class NativeBrowserTabs {
    static let shared = NativeBrowserTabs()
    nonisolated static let arrivalB7PublicationOwnerID = "browser-tab-recovery"

    /// Order and the chosen tab follow `BrowserTabList` (tested in Core).
    private(set) var list: BrowserTabList
    private var pages: [String: NativeBrowserTab] = [:]
    private var legacyDownloads: NativeBrowserDownloads?
    private var suppliedDownloads: (any NativeCompositionBrowserDownloadsPresentation)?
    var downloads: any NativeCompositionBrowserDownloadsPresentation {
        if let suppliedDownloads { return suppliedDownloads }
        if let legacyDownloads { return legacyDownloads }
        let legacy = NativeBrowserDownloads(); legacyDownloads = legacy; return legacy
    }
    @ObservationIgnored private(set) weak var browserComposition: NativeCompositionBrowser?
    /// Whether a connected agent opened this page (NativeSafariRuntime sets it; BackendBrowserAgentWindows knows).
    @ObservationIgnored var agentHolds: ((String) -> Bool)?

    /// The browser asks the window to show this tab.
    @ObservationIgnored var onSelect: ((String) -> Void)?
    /// A tab is about to close (the window's split lets it go; its neighbour is still in `tabs`).
    @ObservationIgnored var onClosing: ((String) -> Void)?

    /// The engine's browser profiles, and which one new tabs use.
    private(set) var profiles: [BrowserProfile] = []
    private(set) var activeProfileID = ""
    var downloadsShown = false
    /// A short confirmation at the bottom of the page ("Address copied").
    private(set) var notice: String?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var favicons: [URL: NSImage] = [:]
    @ObservationIgnored private var stores: [UUID: WKWebsiteDataStore] = [:]
    @ObservationIgnored private var profileSubscription: EngineSubscription?
    @ObservationIgnored private lazy var recordHandler = NativeBrowserRecordHandler { [weak self] webView, body in
        self?.tabs.first { $0.webView === webView }?.recorded(body)
    }

    @ObservationIgnored lazy var requestBridge = NativeBrowserRequestBridge(tabs: self)
    private struct ArrivalTabReference: Codable, Equatable {
        let recordID: String
        let versionID: String
        let material: BackendArrivalKeys.Sealed
        var publication: BackendArrivalKeys.Sealed? = nil
    }
    private struct ArrivalTabFile: Codable, Equatable {
        let subject: String
        var entries: [ArrivalTabReference]
        var pendingPublications: [String: BackendArrivalKeys.Sealed]? = nil
    }
    private struct ArrivalTabPendingPublication: Codable, Equatable {
        let entries: [ArrivalEntry]
        let receipt: ArrivalIndexPublished
    }
    private struct ArrivalTabOwner {
        let subject: String
        let deviceID: String
        let epoch: Int
        let file: URL
        let authority: BackendArrivalW5Browser.Authority
        let seal: @Sendable (Data) async throws -> BackendArrivalKeys.Sealed
        let open: @Sendable (BackendArrivalKeys.Sealed) async throws -> Data
    }
    @ObservationIgnored private var arrivalTabOwner: ArrivalTabOwner?
    @ObservationIgnored private var arrivalTabWrite: Task<Void, Never>?
    @ObservationIgnored private var arrivalTabWriteID: UUID?
    @ObservationIgnored private var arrivalTabDirty = false
    @ObservationIgnored private var arrivalProfileGate: NativeArrivalBrowserProfileGate?
    private var cloudTabsAt: Double = 0
    private var locallyClosedTabs: Set<String> = []
    /// fix9 C40: when each tab's address or profile last changed here or arrived (ms). Compared per tab,
    /// so a busier Mac's list date never puts an older address back over a newer one.
    @ObservationIgnored private var tabDates: [String: Double] = [:]
    /// fix9 C43: tabs an AI opened in the background and he never saw stay on this Mac until he looks at one.
    @ObservationIgnored private var heldBackTabs: Set<String> = []
    /// fix9 C41: the whole-list Cloud copy is told at most once per 3 s of quiet (30 s at the latest).
    @ObservationIgnored private var cloudPost: Task<Void, Never>?
    @ObservationIgnored private var cloudPostFirst: ContinuousClock.Instant?
    private static let datesKey = "nativeBrowser.tabs.dates.v1", heldBackKey = "nativeBrowser.tabs.heldBack.v1"
    @ObservationIgnored private var cloudTabListeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    private let persists: Bool
    private let defaults: UserDefaults
    private let suppliedStore: (@MainActor (String) -> WKWebsiteDataStore)?

    init(persist: Bool = true, defaults: UserDefaults = .standard, downloads: (any NativeCompositionBrowserDownloadsPresentation)? = nil,
        websiteDataStore: (@MainActor (String) -> WKWebsiteDataStore)? = nil) {
        persists = persist
        self.defaults = defaults
        suppliedStore = websiteDataStore
        suppliedDownloads = downloads
        _ = NativeBrowserWebView.checkSuppressSwitchOnce
        cloudTabsAt = persist ? defaults.double(forKey: "nativeBrowser.tabs.changedAt.v1") : 0
        list = BrowserTabsStore.decode(persist ? defaults.data(forKey: BrowserTabsStore.defaultsKey) : nil)
        if !persist { return }
        locallyClosedTabs = Set(defaults.stringArray(forKey: "nativeBrowser.tabs.closed.v1") ?? [])
        let ids = Set(list.tabs.map(\.id))
        tabDates = ((defaults.dictionary(forKey: Self.datesKey) as? [String: Double]) ?? [:]).filter { ids.contains($0.key) }
        heldBackTabs = Set(defaults.stringArray(forKey: Self.heldBackKey) ?? []).intersection(ids)
        profileSubscription = EngineBridge.shared.on("browser-profile:state") { [weak self] args in
            if let value = args.first { self?.applyProfiles(value) }
        }
        for record in list.tabs {
            pages[record.id] = NativeBrowserTab(record: record, owner: self)
        }
    }

    // MARK: Tabs

    var tabs: [NativeBrowserTab] { list.tabs.compactMap { pages[$0.id] } }
    var selectedID: String? { list.selectedID }
    func tab(_ id: String) -> NativeBrowserTab? { pages[id] }

    /// A new tab after `after` (default: the chosen browser tab). With no address
    /// it shows "Open a page". `show` asks the window to show it (`onSelect`).
    @discardableResult
    func create(url: URL? = nil, after: String? = nil, isolated: Bool = false, profile: String? = nil,
                show: Bool = true, configuration: WKWebViewConfiguration? = nil, toolOpened: Bool = false) -> NativeBrowserTab {
        let record = BrowserTabRecord(url: url?.absoluteString ?? "", title: "",
                                      profile: profile ?? activeProfileID, isolated: isolated)
        let tab = NativeBrowserTab(record: record, owner: self, configuration: configuration)
        do {
            try arrivalWithTabMutation(profiles: [record.profile]) {
                pages[record.id] = tab
                list.insert(record, after: after ?? list.selectedID, select: show)
                if toolOpened && !show { heldBackTabs.insert(record.id) }
                tabDates[record.id] = Self.now()
                save(travels: carried(record))
            }
        } catch { arrivalMutationFailed(error); return tab }
        // A page's own window, or a link opened in the background, loads at once.
        if show || configuration != nil || url != nil { tab.ensurePage() }
        if show && url == nil && configuration == nil { tab.focusAddress() }
        announce(tab)
        if show { onSelect?(record.id) }
        return tab
    }

    /// The strip chose this tab (or the window is showing it).
    func select(_ id: String) {
        guard let tab = pages[id] else { return }
        do { try arrivalProfileGate?.requireOrdinaryAccess(tab.profile) }
        catch { arrivalMutationFailed(error); return }
        if list.selectedID != id {
            let previous = list.selectedID.flatMap { pages[$0] }
            do { try arrivalWithTabMutation(profiles: [tab.profile]) { list.select(id); save(travels: false) } }
            catch { arrivalMutationFailed(error); return }
            if let previous { announce(previous) }
            announce(tab)
        }
        tab.ensurePage()
    }

    /// Select a tab and show it: the person's own menu choice ONLY (NativeSafariRuntime.showForPerson). An agent's
    /// click, type, screenshot or handover never comes here; its page works where it is (readyForInput, parked off
    /// screen when he is not showing it). True once its page is in a window.
    func showForPerson(_ id: String) async -> Bool {
        guard let tab = pages[id] else { return false }
        select(id)
        onSelect?(id)
        let ready = await NativeBrowserSignalWait.until(timeout: .seconds(1)) { [weak tab] in
            tab?.pageInWindow == true
        }
        return ready && !Task.isCancelled && pages[id] === tab && tab.pageInWindow
    }

    func close(_ id: String) {
        guard let tab = pages[id] else { return }
        do {
            try arrivalWithTabMutation(profiles: [tab.profile]) {
                onClosing?(id)
                let wasCarried = list.record(id).map(carried) ?? false
                locallyClosedTabs.insert(id)
                tabDates[id] = nil; heldBackTabs.remove(id)
                if persists { defaults.set(locallyClosedTabs.sorted(), forKey: "nativeBrowser.tabs.closed.v1") }
                list.close(id)
                pages[id] = nil
                browserComposition?.dataBridge.tabClosed(id)
                tab.tearDown()
                NativeBRMachines.windowClosed(id)
                save(travels: wasCarried)
            }
        } catch { arrivalMutationFailed(error) }
    }

    func move(_ id: String, to index: Int) {
        do { try arrivalWithTabMutation(profiles: list.tabs.map(\.profile)) { list.move(id, to: index); save(travels: true) } }
        catch { arrivalMutationFailed(error) }
    }

    func duplicate(_ id: String) {
        guard let tab = pages[id] else { return }
        create(url: tab.url, after: id, isolated: tab.isolated, profile: tab.profile)
    }

    /// A page asked for a window (`window.open`, a target=_blank link, "Open Link
    /// in New Tab"): it becomes a tab, made with the page's own configuration so
    /// the opener link and the cookies are the page's.
    /// MAC-NEXT-15: when a tool is driving the opener (its click opened the window), the new tab opens in the
    /// background: not selected, not shown, nothing focused, and the tool drives it too. His own click shows it.
    func adoptWindowRequest(configuration: WKWebViewConfiguration, from opener: NativeBrowserTab) -> WKWebView? {
        let byTool = opener.handoverPrompt == nil && opener.automation.toolDriving
        let showing = opener.webView.map(NativeBrowserPageDelegate.personUsing) == true && !byTool
        let tab = create(after: opener.id, isolated: opener.isolated, profile: opener.profile,
                         show: showing, configuration: configuration, toolOpened: byTool)
        if byTool { tab.automation.toolTouched() }
        // A pop-up of a connected agent's page is that agent's own window: nothing waits for the person
        // (NativeSafariRuntime.adoptPopup gives it over and tells the agent its name). After his own click it is his.
        if !showing, !opener.agentActedLast {
            tab.pageRequests.notice("Waiting for the person: this page opened a new window. Review this tab if it asks you to sign in.")
            opener.automation.noteForTool(.init(kind: "popup", message: "A page pop-up opened in another browser tab.", site: opener.url?.host ?? "", answer: "waiting for the person", by: "built-in browser", at: Date()))
        }
        return tab.webView
    }

    /// Called by a tab when its address, title, profile or isolation changes.
    func tabChanged(_ tab: NativeBrowserTab) {
        do {
            let previous = list.record(tab.id)?.profile ?? tab.profile
            try arrivalWithTabMutation(profiles: [previous, tab.profile]) {
                let before = list.record(tab.id)
                list.update(tab.id, url: tab.url?.absoluteString ?? "", title: tab.title,
                    profile: tab.profile, isolated: tab.isolated)
                let after = list.record(tab.id)
                // fix9 C40/C41: only an address, profile or Isolated change dates the tab and travels. A title,
                // a selection or an Isolated page's own change stays local: no new list date, no Cloud upload.
                let moved = before?.url != after?.url || before?.isolated != after?.isolated
                    || before.map { BackendBrowserProfiles.normalizedID($0.profile) } != after.map { BackendBrowserProfiles.normalizedID($0.profile) }
                if moved { tabDates[tab.id] = Self.now() }
                save(travels: moved && (before.map(carried) == true || after.map(carried) == true))
            }
            announce(tab)
        } catch { arrivalMutationFailed(error) }
    }

    func arrivalB7UseProfileGate(_ gate: NativeArrivalBrowserProfileGate) throws {
        guard arrivalProfileGate == nil || arrivalProfileGate === gate else { throw ArrivalReceiveFailure.ownerBusy }
        arrivalProfileGate = gate
    }
    private func arrivalWithTabMutation<T>(profiles: [String], operation: () throws -> T) throws -> T {
        if let arrivalProfileGate { return try arrivalProfileGate.withMutations(profileIDs: profiles, operation: operation) }
        return try BackendArrivalW5Browser.withCurrentOwnerMutation(operation)
    }
    private func arrivalMutationFailed(_ error: any Error) {
        browserComposition?.arrivalB7ReportFailure()
        show(NativeRPCError.wrapping(error).message)
    }

    private static func now() -> Double { Date().timeIntervalSince1970 * 1000 }
    /// This tab is in the Cloud copy: not Isolated, a web address (or none), and not a page an AI opened unseen.
    private func carried(_ record: BrowserTabRecord) -> Bool {
        CloudBrowserTabsDocument.travels(record) && !heldBackTabs.contains(record.id)
    }

    /// He looked at a page an AI opened in the background: from now on it is his and travels.
    func cloudTabShown(_ tab: NativeBrowserTab) {
        guard heldBackTabs.contains(tab.id) else { return }
        do {
            try arrivalWithTabMutation(profiles: [tab.profile]) {
                heldBackTabs.remove(tab.id)
                tabDates[tab.id] = Self.now()
                save(travels: list.record(tab.id).map(carried) ?? false)
            }
        } catch { arrivalMutationFailed(error) }
    }

    private func save(travels: Bool) {
        if travels {
            cloudTabsAt = Self.now()
            if persists { defaults.set(cloudTabsAt, forKey: "nativeBrowser.tabs.changedAt.v1") }
        }
        if let owner = arrivalTabOwner {
            arrivalTabDirty = true
            if arrivalTabWrite == nil {
                let id = UUID()
                arrivalTabWriteID = id
                arrivalTabWrite = Task { [weak self] in
                    guard let self else { return }
                    defer {
                        if self.arrivalTabWriteID == id { self.arrivalTabWrite = nil; self.arrivalTabWriteID = nil }
                    }
                    while self.arrivalTabDirty, self.arrivalTabOwner?.authority === owner.authority, !Task.isCancelled {
                        self.arrivalTabDirty = false
                        do { _ = try await self.arrivalB7CaptureTabs(authority: owner.authority) }
                        catch is CancellationError { return }
                        catch BackendArrivalB7Failure.staleRevision {
                            if !self.arrivalTabDirty { self.browserComposition?.arrivalB7ReportFailure() }
                        }
                        catch { self.browserComposition?.arrivalB7ReportFailure(); return }
                    }
                }
            }
        }
        if persists {
            defaults.set(BrowserTabsStore.encode(list), forKey: BrowserTabsStore.defaultsKey)
            persistCloudTabMarks()
            if travels { scheduleCloudPost() }
        }
        if travels { for listener in cloudTabListeners.values { listener.yield(()) } }
    }

    private func persistCloudTabMarks() {
        guard persists else { return }
        defaults.set(tabDates, forKey: Self.datesKey)
        defaults.set(heldBackTabs.sorted(), forKey: Self.heldBackKey)
    }

    /// fix9 C41: one Cloud capture after 3 s of quiet, or 30 s after the first unsent change.
    private func scheduleCloudPost() {
        let now = ContinuousClock.now
        let first = cloudPostFirst ?? now
        cloudPostFirst = first
        let wait = min(Duration.seconds(3), max(.zero, first + .seconds(30) - now))
        cloudPost?.cancel()
        cloudPost = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            self.cloudPost = nil; self.cloudPostFirst = nil
            BackendCloudPortableChanges.changed("browser-tabs")
        }
    }

    private func cloudTabsDocument() -> CloudBrowserTabsDocument {
        CloudBrowserTabsDocument(list: BrowserTabList(tabs: list.tabs.filter { !heldBackTabs.contains($0.id) }, selectedID: list.selectedID),
            at: cloudTabsAt, dates: tabDates)
    }
    func cloudTabsBytes() throws -> Data { try cloudTabsDocument().encoded() }
    func cloudTabsApply(_ bytes: Data, requiringWriter: @Sendable () throws -> Void = {}) throws -> CloudApplyStatus {
        try requiringWriter()
        let incoming = try CloudBrowserTabsDocument.decode(bytes)
        if incoming == cloudTabsDocument() { return .alreadyPresent }
        let dates = incoming.dates, records = incoming.list.tabs
        // fix9 C42: which profiles exist here decides placement; until the list is known, wait.
        if !records.isEmpty, profiles.isEmpty { throw CloudFailure.unavailable }
        // fix9 C40: each tab is compared by its own date, never by the date of the whole list.
        if incoming.at <= cloudTabsAt, records.allSatisfy({ cloudTabPlan($0, date: dates[$0.id] ?? 0, updating: true).settled }) {
            return .alreadyPresent
        }
        return try arrivalWithTabMutation(profiles: list.tabs.map(\.profile) + records.map(\.profile)) {
            try requiringWriter()
            var changed = false
            let hadSelection = list.selectedID != nil
            for record in records {
                changed = cloudReceiveTab(record, date: dates[record.id] ?? 0, updating: true) == .applied || changed
            }
            if !hadSelection, let selected = incoming.list.selectedID { list.select(selected) }
            let advanced = incoming.at > cloudTabsAt
            cloudTabsAt = max(cloudTabsAt, incoming.at)
            if changed || advanced { cloudPersistTabArrival() }
            // fix9 C41: a tab kept here by rule (closed here, a live page, a newer copy here, a profile deleted or
            // unknown here) is settled, not a conflict: no conflict copy, no echo upload, no full browser read.
            return changed || advanced ? .applied : .alreadyPresent
        }
    }

    /// The released saved-data route reads the same records the tab strip owns.
    /// Isolated pages stay on this Mac; an empty profile means the default profile.
    func cloudCurrentTabs() -> [BrowserTabRecord] {
        list.tabs.filter(carried).map(Self.cloudTab)
    }

    private static func cloudTab(_ tab: BrowserTabRecord) -> BrowserTabRecord {
        var normalized = tab
        normalized.profile = BackendBrowserProfiles.normalizedID(tab.profile)
        return normalized
    }

    /// Retain this Mac's tab when both Macs changed it. A new tab is restored unloaded,
    /// without navigating, changing the selected tab or asking the window to show it.
    func cloudMergeTab(_ incoming: BrowserTabRecord) throws -> CloudApplyStatus {
        let incoming = Self.cloudTab(incoming)
        guard !incoming.id.isEmpty, !incoming.isolated,
              BackendBrowserProfiles.validID(incoming.profile), profile(incoming.profile) != nil else {
            throw CloudFailure.invalidRequest
        }
        if !incoming.url.isEmpty {
            guard let address = URLComponents(string: incoming.url),
                  ["http", "https"].contains(address.scheme?.lowercased() ?? ""),
                  address.host?.isEmpty == false, address.user == nil, address.password == nil else {
                throw CloudFailure.invalidRequest
            }
        }
        return try arrivalWithTabMutation(profiles: [incoming.profile]) {
            let outcome = cloudReceiveTab(incoming, date: 0, updating: false)
            if outcome == .applied { cloudPersistTabArrival() }
            return outcome
        }
    }

    private enum CloudTabPlan: Equatable {
        case same, kept, insert, update
        var settled: Bool { self == .same || self == .kept }
    }

    private func knownProfile(_ id: String) -> Bool {
        let id = BackendBrowserProfiles.normalizedID(id)
        return profile(id) != nil || (id == "default" && profile("") != nil)
    }

    /// Both arrival carriers use the tab strip's local close decisions. A live page
    /// keeps its web view and unfinished work, even when the incoming address differs.
    /// fix9: an existing tab changes only from a newer dated copy (C40), and never into a
    /// profile this Mac does not have, a deleted one included (C42).
    private func cloudTabPlan(_ incoming: BrowserTabRecord, date: Double, updating: Bool) -> CloudTabPlan {
        let incoming = Self.cloudTab(incoming)
        guard !locallyClosedTabs.contains(incoming.id), CloudBrowserTabsDocument.travels(incoming),
              knownProfile(incoming.profile) else { return .kept }
        guard let local = list.record(incoming.id) else { return .insert }
        if Self.cloudTab(local) == incoming { return .same }
        guard updating, !local.isolated, date > (tabDates[incoming.id] ?? 0),
              pages[incoming.id]?.webView == nil else { return .kept }
        return .update
    }

    private func cloudReceiveTab(_ incoming: BrowserTabRecord, date: Double, updating: Bool) -> CloudApplyStatus {
        switch cloudTabPlan(incoming, date: date, updating: updating) {
        case .same, .kept: return .alreadyPresent
        case .insert: list.insert(incoming, select: false)
        case .update: list.update(incoming.id, url: incoming.url, title: incoming.title, profile: incoming.profile, isolated: false)
        }
        if date > 0 { tabDates[incoming.id] = date }
        pages[incoming.id] = NativeBrowserTab(record: incoming, owner: self)
        if let tab = pages[incoming.id] { browserComposition?.runtime.note(tab) }
        return .applied
    }

    /// An import is persisted without dating it as a fresh edit on this Mac.
    private func cloudPersistTabArrival() {
        if persists {
            defaults.set(BrowserTabsStore.encode(list), forKey: BrowserTabsStore.defaultsKey)
            defaults.set(cloudTabsAt, forKey: "nativeBrowser.tabs.changedAt.v1")
            persistCloudTabMarks()
        }
        for listener in cloudTabListeners.values { listener.yield(()) }
    }

    func cloudTabsVerify(_ bytes: Data) throws -> Bool {
        let incoming = try CloudBrowserTabsDocument.decode(bytes)
        let dates = incoming.dates
        return incoming.list.tabs.allSatisfy { cloudTabPlan($0, date: dates[$0.id] ?? 0, updating: true).settled }
    }

    func cloudVerifyTab(_ tab: BrowserTabRecord) -> Bool {
        let expected = Self.cloudTab(tab)
        guard !expected.isolated else { return false }
        // fix9 C41: a tab closed here, or this Mac's own copy kept by rule, is settled (not a conflict).
        if locallyClosedTabs.contains(expected.id) { return true }
        guard let local = list.record(expected.id).map(Self.cloudTab), pages[expected.id] != nil else { return false }
        guard persists else { return true }
        let saved = BrowserTabsStore.decode(defaults.data(forKey: BrowserTabsStore.defaultsKey))
        return saved.record(expected.id).map(Self.cloudTab) == local
    }

    /// One event for each saved tab change, including unloaded tabs arriving from another Mac.
    func cloudTabChanges() -> AsyncStream<Void> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            cloudTabListeners[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in self?.cloudTabListeners[id] = nil }
            }
        }
    }

    /// A recovery projection only. It never ensures a page, selects, closes or navigates one.
    /// Durable original revisions still require the actual tab owner's keeper transaction.
    func arrivalB7CurrentTabs(deviceID: String) throws -> [BackendArrivalBrowser.Record] {
        try CloudArrivalWire.uuid(deviceID)
        return try list.tabs.filter { !$0.isolated }.map { tab in
            let fields = try NativeRPCValue.parseJSON(JSONEncoder().encode(tab))
            return .init(profileId: BackendBrowserProfiles.normalizedID(tab.profile), recordType: .tab,
                identity: tab.id, fields: CloudValue(fields), deviceId: deviceID)
        }
    }

    /// This retained tab owner holds only encrypted references in its recovery file. The existing
    /// account secret owner retains the raw original bytes; there is no parallel key or raw store.
    func arrivalB7AttachTabs(subject: String, deviceID: String, epoch: Int, file: URL,
        authority: BackendArrivalW5Browser.Authority,
        seal: @escaping @Sendable (Data) async throws -> BackendArrivalKeys.Sealed,
        open: @escaping @Sendable (BackendArrivalKeys.Sealed) async throws -> Data) async throws {
        try await authority.check()
        guard !subject.isEmpty, epoch > 0 else { throw BackendArrivalB7Failure.invalidContent }
        try CloudArrivalWire.uuid(deviceID)
        if let current = arrivalTabOwner {
            guard current.authority === authority, current.subject == subject, current.file == file else {
                throw ArrivalReceiveFailure.ownerBusy
            }
            return
        }
        let owner = ArrivalTabOwner(subject: subject, deviceID: deviceID, epoch: epoch, file: file,
            authority: authority, seal: seal, open: open)
        _ = try await arrivalReadTabs(owner)
        try await authority.check()
        guard arrivalTabOwner == nil else { throw ArrivalReceiveFailure.ownerBusy }
        arrivalTabOwner = owner
    }
    private func arrivalFile(_ owner: ArrivalTabOwner) throws -> ArrivalTabFile {
        guard let bytes = try NativeArrivalB7OwnerFile.read(owner.file) else {
            return .init(subject: owner.subject, entries: [])
        }
        let saved = try JSONDecoder().decode(ArrivalTabFile.self, from: bytes)
        guard saved.subject == owner.subject,
            Set(saved.entries.map { $0.recordID + ":" + $0.versionID }).count == saved.entries.count else {
            throw BackendArrivalB7Failure.damagedOwner
        }
        return saved
    }
    private func arrivalReferences(_ owner: ArrivalTabOwner) throws -> [ArrivalTabReference] { try arrivalFile(owner).entries }
    private func arrivalReadTabs(_ owner: ArrivalTabOwner) async throws -> [ArrivalEntry] {
        let references = try arrivalReferences(owner)
        var entries: [ArrivalEntry] = []
        for reference in references {
            try await owner.authority.check()
            // Each sealed logical record is bounded by the existing index-line contract. Large
            // browser values use content handles; no whole-file small-material fallback is used.
            guard reference.material.rawBytes <= Int64(CloudArrivalWire.maximumManifestBytes) else {
                throw BackendArrivalB7Failure.unavailable("tab.largeLogicalRecord")
            }
            let bytes = try await owner.open(reference.material)
            try await owner.authority.check()
            guard bytes.count == reference.material.rawBytes,
                CloudSyncBytes.hash(bytes) == reference.material.rawSha256 else { throw ArrivalBrowserHistoryFailure.verificationFailed }
            var entry = try CloudArrivalWire.decode(ArrivalEntry.self, from: bytes)
            let record = try BackendArrivalBrowser.record(entry)
            guard record.recordType == .tab, entry.removed == nil,
                entry.recordId == reference.recordID, entry.versionId == reference.versionID else {
                throw ArrivalBrowserHistoryFailure.invalidRecord
            }
            if let publication = reference.publication {
                let proof = try await owner.open(publication)
                try await owner.authority.check()
                guard proof.count == publication.rawBytes, CloudSyncBytes.hash(proof) == publication.rawSha256 else {
                    throw ArrivalBrowserHistoryFailure.verificationFailed
                }
                var accepted = try BackendArrivalB7Originals(value: NativeRPCValue.parseJSON(proof))
                try accepted.bind(subject: owner.subject)
                guard accepted.all.count == 1 else { throw BackendArrivalB7Failure.damagedOwner }
                // remember compares every original field while allowing its authenticated
                // service locator to have been added. It never invents an older original.
                try accepted.remember(entry)
                guard accepted.all.count == 1, let received = accepted.all.first else {
                    throw BackendArrivalB7Failure.damagedOwner
                }
                entry = received
            }
            entries.append(entry)
        }
        return entries
    }
    func arrivalB7CaptureTabs(authority: BackendArrivalW5Browser.Authority) async throws -> [ArrivalEntry] {
        guard let owner = arrivalTabOwner, owner.authority === authority else { throw BackendArrivalB7Failure.retired }
        let cut = list
        let originals = try await arrivalReadTabs(owner)
        var retained = BackendArrivalB7Originals()
        for entry in originals { try retained.remember(entry) }
        for recordID in Set(originals.map(\.recordId)) {
            try retained.adoptCurrent(CloudArrivalCompatibility.resolve(originals.filter { $0.recordId == recordID }).current)
        }
        for record in try arrivalB7CurrentTabs(deviceID: owner.deviceID) {
            _ = try retained.admit(record, deviceID: owner.deviceID, keyEpoch: owner.epoch,
                modifiedAt: Int64(Date().timeIntervalSince1970 * 1000))
        }
        try await arrivalWriteTabs(retained.all, owner: owner, expectedTabs: cut)
        return try await arrivalStableTabs(owner, expectedTabs: cut)
    }
    private func arrivalStableTabs(_ owner: ArrivalTabOwner, expectedTabs: BrowserTabList) async throws -> [ArrivalEntry] {
        let references = try arrivalReferences(owner)
        let entries = try await arrivalReadTabs(owner)
        try await owner.authority.check()
        let check = {
            guard self.arrivalTabOwner?.authority === owner.authority, self.list == expectedTabs,
                  try self.arrivalReferences(owner) == references else { throw BackendArrivalB7Failure.staleRevision }
        }
        if let arrivalProfileGate {
            try arrivalProfileGate.requireAuthority(owner.authority)
            try arrivalProfileGate.withMutations(profileIDs: entries.map { try BackendArrivalBrowser.record($0).profileId }, operation: check)
        } else { try owner.authority.withMutation(check) }
        return entries
    }
    private func arrivalWriteTabs(_ entries: [ArrivalEntry], owner: ArrivalTabOwner, expectedTabs: BrowserTabList) async throws {
        let priorBytes = try NativeArrivalB7OwnerFile.read(owner.file)
        let priorFile = try arrivalFile(owner), priorReferences = priorFile.entries
        var references = priorReferences
        for entry in entries where !references.contains(where: { $0.recordID == entry.recordId && $0.versionID == entry.versionId }) {
            let bytes = try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes)
            let material = try await owner.seal(bytes)
            guard material.rawBytes == bytes.count, material.rawSha256 == CloudSyncBytes.hash(bytes) else {
                throw ArrivalBrowserHistoryFailure.verificationFailed
            }
            // Verify independently through the real sealed owner, not its returned hash alone.
            let reopened = try await owner.open(material)
            guard reopened == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
            references.append(.init(recordID: entry.recordId, versionID: entry.versionId, material: material))
        }
        try await owner.authority.check()
        guard arrivalTabOwner?.authority === owner.authority, list == expectedTabs,
            try NativeArrivalB7OwnerFile.read(owner.file) == priorBytes,
            try arrivalReferences(owner) == priorReferences else { throw BackendArrivalB7Failure.staleRevision }
        if references == priorReferences { return }
        var nextFile = priorFile
        nextFile.entries = references
        try arrivalCommitTabFile(nextFile, replacing: priorFile, owner: owner, expectedTabs: expectedTabs,
            profiles: expectedTabs.tabs.map(\.profile) + entries.map { try BackendArrivalBrowser.record($0).profileId })
    }
    private func arrivalCommitTabFile(_ next: ArrivalTabFile, replacing prior: ArrivalTabFile,
        owner: ArrivalTabOwner, expectedTabs: BrowserTabList, profiles: [String]) throws {
        let commit = {
            guard self.arrivalTabOwner?.authority === owner.authority, self.list == expectedTabs,
                  try self.arrivalFile(owner) == prior else { throw BackendArrivalB7Failure.staleRevision }
            try NativeArrivalB7OwnerFile.write(JSONEncoder().encode(next), to: owner.file)
        }
        if let arrivalProfileGate {
            try arrivalProfileGate.requireAuthority(owner.authority)
            try arrivalProfileGate.withMutations(profileIDs: profiles, operation: commit)
        } else { try owner.authority.withMutation(commit) }
    }
    func arrivalB7MergeTab(_ entry: ArrivalEntry, authority: BackendArrivalW5Browser.Authority) async throws -> ArrivalPlacementReceipt {
        let record = try BackendArrivalBrowser.record(entry)
        guard record.recordType == .tab, entry.removed == nil,
              let owner = arrivalTabOwner, owner.authority === authority else {
            throw BackendArrivalB7Failure.retired
        }
        let cut = list
        var originals = BackendArrivalB7Originals()
        for existing in try await arrivalReadTabs(owner) { try originals.remember(existing) }
        try originals.remember(entry)
        try await arrivalWriteTabs(originals.all, owner: owner, expectedTabs: cut)
        guard try await arrivalStableTabs(owner, expectedTabs: cut).contains(entry) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        // Recovery only: this method never changes list/pages, ensures a view, selects or closes.
        return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    func arrivalB7VerifyTab(_ entry: ArrivalEntry, authority: BackendArrivalW5Browser.Authority) async throws -> Bool {
        guard let owner = arrivalTabOwner, owner.authority === authority else { throw BackendArrivalB7Failure.retired }
        let found = try await arrivalStableTabs(owner, expectedTabs: list).contains(entry)
        try await authority.check()
        guard arrivalTabOwner?.authority === authority else { throw CancellationError() }
        return found
    }

    /// Receiver-verified publication custody, sealed beside each exact tab original. There is
    /// no live-tab projection here and no close/retirement action (D44). The assembly calls this
    /// before acknowledging this owner's publication through the common G09 journal.
    func arrivalB7AcceptTabs(_ index: ArrivalVerifiedIndex, subject: String,
        authority: BackendArrivalW5Browser.Authority) async throws {
        guard let owner = arrivalTabOwner, owner.authority === authority, owner.subject == subject,
              index.isForAccount(subject), index.scanComplete else {
            throw BackendArrivalB7Failure.retired
        }
        try await authority.check()
        let cut = list, priorFile = try arrivalFile(owner), prior = priorFile.entries
        let entries = try await arrivalReadTabs(owner)
        var next = prior
        for (offset, entry) in entries.enumerated() {
            var original: BackendArrivalB7Originals
            if let previous = prior[offset].publication {
                let bytes = try await owner.open(previous)
                guard bytes.count == previous.rawBytes, CloudSyncBytes.hash(bytes) == previous.rawSha256 else {
                    throw ArrivalBrowserHistoryFailure.verificationFailed
                }
                original = try BackendArrivalB7Originals(value: NativeRPCValue.parseJSON(bytes))
            } else { original = BackendArrivalB7Originals() }
            try original.bind(subject: subject)
            try original.remember(entry)
            guard try original.accept(index, subject: subject) else { continue }
            let bytes = try original.value().encodedJSON()
            if let existing = next[offset].publication, try await owner.open(existing) == bytes { continue }
            let sealed = try await owner.seal(bytes)
            guard sealed.rawBytes == bytes.count, sealed.rawSha256 == CloudSyncBytes.hash(bytes),
                  try await owner.open(sealed) == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
            next[offset].publication = sealed
        }
        // Even a true zero must reject a foreign/incomplete index before returning success.
        var validation = BackendArrivalB7Originals()
        _ = try validation.accept(index, subject: subject)
        try await authority.check()
        var nextFile = priorFile
        nextFile.entries = next
        try arrivalCommitTabFile(nextFile, replacing: priorFile, owner: owner, expectedTabs: cut,
            profiles: entries.map { try BackendArrivalBrowser.record($0).profileId })
        let reopened = try arrivalReferences(owner)
        guard reopened == next else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        _ = try await arrivalReadTabs(owner)
    }

    /// G09 acknowledges only the actual pending originals named by the common publisher.
    /// Its accepted journal remains the sole send/receipt journal; this owner fsyncs encrypted
    /// original/receipt references before releasing its registered recipient ID.
    func arrivalB7RecordTabPublication(requestId: String, expected: [ArrivalEntry],
        index: ArrivalVerifiedIndex, subject: String, publisher: BackendArrivalCatalogPublisher,
        authority: BackendArrivalW5Browser.Authority) async throws {
        try await arrivalB7RecordTabPublication(requestId: requestId, expected: expected,
            index: index, subject: subject, publication: .init(
                lookup: { try await publisher.acceptedPublication(requestId: $0) },
                acknowledge: { try await publisher.acknowledgePublication(requestId: $0, ownerId: $1) }),
            authority: authority)
    }
    struct ArrivalTabPublicationPort: Sendable {
        let lookup: @Sendable (String) async throws -> ArrivalIndexPublished?
        let acknowledge: @Sendable (String, String) async throws -> Void
    }
    /// Internal service-port injection for scratch owner tests; production binds G09 above.
    func arrivalB7RecordTabPublication(requestId: String, expected: [ArrivalEntry],
        index: ArrivalVerifiedIndex, subject: String, publication port: ArrivalTabPublicationPort,
        authority: BackendArrivalW5Browser.Authority) async throws {
        guard !expected.isEmpty, let owner = arrivalTabOwner, owner.authority === authority, owner.subject == subject,
              index.isForAccount(subject), index.scanComplete else { throw BackendArrivalB7Failure.retired }
        try await authority.check()
        let published = try await port.lookup(requestId)
        try await authority.check()
        guard arrivalTabOwner?.authority === authority else { throw CancellationError() }
        let localPending: ArrivalTabPendingPublication?
        if let saved = try arrivalFile(owner).pendingPublications?[requestId] {
            let bytes = try await owner.open(saved)
            guard bytes.count == saved.rawBytes, CloudSyncBytes.hash(bytes) == saved.rawSha256 else {
                throw ArrivalBrowserHistoryFailure.verificationFailed
            }
            localPending = try JSONDecoder().decode(ArrivalTabPendingPublication.self, from: bytes)
            guard localPending?.entries == expected else { throw ArrivalReceiveFailure.journalConflict }
        } else { localPending = nil }
        // G09 retains a binding tombstone after the last acknowledgement. If its reply was
        // lost, this owner's authenticated durable receipt permits that SAME ack to be retried;
        // nil alone never claims service acceptance or clears any local original.
        guard !expected.isEmpty, let publication = index.publication,
              let receipt = published ?? localPending?.receipt,
              receipt.requestId == requestId, receipt.generation == publication.generation,
              receipt.descriptorHash == publication.descriptorHash,
              receipt.inventory == publication.inventory, receipt.committedAt == publication.committedAt else {
            throw ArrivalReceiveFailure.invalidIndex
        }
        let retained = try await arrivalReadTabs(owner)
        for entry in expected {
            guard try BackendArrivalBrowser.record(entry).recordType == .tab else {
                throw ArrivalBrowserHistoryFailure.invalidRecord
            }
            var candidate = BackendArrivalB7Originals()
            try candidate.remember(entry)
            guard try candidate.accept(index, subject: subject), let accepted = candidate.all.first,
                  retained.contains(entry) || retained.contains(accepted) else { throw BackendArrivalB7Failure.staleRevision }
        }
        try await arrivalB7AcceptTabs(index, subject: subject, authority: authority)
        // The exact common-publisher receipt (including its request/sequence) and pending
        // originals are sealed in THIS owner's file before acknowledgement. Another catalog
        // acceptance cannot replace the only durable receipt for this still-pending request.
        let pending = ArrivalTabPendingPublication(entries: expected, receipt: receipt)
        let cut = list, before = try arrivalFile(owner)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(pending)
        let sealed: BackendArrivalKeys.Sealed
        if let existing = before.pendingPublications?[requestId] {
            guard existing.rawBytes == bytes.count, existing.rawSha256 == CloudSyncBytes.hash(bytes),
                  try await owner.open(existing) == bytes else { throw ArrivalReceiveFailure.journalConflict }
            sealed = existing
        } else {
            sealed = try await owner.seal(bytes)
            guard sealed.rawBytes == bytes.count, sealed.rawSha256 == CloudSyncBytes.hash(bytes),
                  try await owner.open(sealed) == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        }
        var next = before
        if next.pendingPublications == nil { next.pendingPublications = [:] }
        next.pendingPublications?[requestId] = sealed
        let profiles = try expected.map { try BackendArrivalBrowser.record($0).profileId }
        try arrivalCommitTabFile(next, replacing: before, owner: owner, expectedTabs: cut, profiles: profiles)
        guard let stored = try arrivalFile(owner).pendingPublications?[requestId], stored == sealed,
              try await owner.open(stored) == bytes else { throw ArrivalBrowserHistoryFailure.verificationFailed }
        try await authority.check()
        guard arrivalTabOwner?.authority === authority else { throw CancellationError() }
        try await port.acknowledge(requestId, Self.arrivalB7PublicationOwnerID)
        // Only a successful acknowledgement releases this request's reference. Lost replies
        // keep the exact receipt for replay; neither stop nor another publication clears it.
        let acknowledged = try arrivalFile(owner)
        guard acknowledged.pendingPublications?[requestId] == sealed else { throw ArrivalReceiveFailure.journalConflict }
        var cleared = acknowledged
        cleared.pendingPublications?.removeValue(forKey: requestId)
        if cleared.pendingPublications?.isEmpty == true { cleared.pendingPublications = nil }
        try arrivalCommitTabFile(cleared, replacing: acknowledged, owner: owner, expectedTabs: list, profiles: profiles)
    }
    func arrivalB7DetachTabs(authority: BackendArrivalW5Browser.Authority) async {
        guard arrivalTabOwner?.authority === authority else { return }
        arrivalTabOwner = nil
        let task = arrivalTabWrite
        arrivalTabWrite = nil
        arrivalTabWriteID = nil
        arrivalTabDirty = false
        task?.cancel()
        await task?.value
    }

    // MARK: Page set-up

    /// The configuration a tab's web view is made with: its profile's store, or a
    /// fresh in-memory one when the tab is Isolated.
    func makeConfiguration(profile: String, isolated: Bool) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = isolated ? .nonPersistent() : store(for: profile)
        configuration.applicationNameForUserAgent = Self.safariUserAgentSuffix
        configuration.preferences.isElementFullscreenEnabled = true
        // Pop-ups only from a click, like Safari's default blocker.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Record: the page's recorder lives in WebKit's isolated world, and only it can post steps.
        configuration.userContentController.addUserScript(
            WKUserScript(source: BrowserDriverScripts.recorder, injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.add(recordHandler, contentWorld: .defaultClient,
                                                name: BrowserDriverScripts.recordHandler)
        Self.enableInspectElement(configuration.preferences)
        browserComposition?.prepareConfiguration(configuration)
        return configuration
    }

    /// One persistent store per profile, apart from the app's own engine pages.
    func store(for profile: String) -> WKWebsiteDataStore {
        if let suppliedStore { return suppliedStore(profile) }
        let isDefault = profile.isEmpty || profile == "default" || profiles.first(where: { $0.id == profile })?.isDefault == true
        let identifier = BrowserProfile.storeIdentifier(for: isDefault ? "" : profile)
        if let existing = stores[identifier] { return existing }
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        stores[identifier] = store
        return store
    }

    func evictStore(for profile: String) {
        stores[BrowserProfile.storeIdentifier(for: profile.isEmpty || profile == "default" ? "" : profile)] = nil
    }

    func retireLegacyBrowserOwners() async {
        if let legacyDownloads { await legacyDownloads.stop(); self.legacyDownloads = nil }
        await NativeBrowserHistoryStore.stopExistingWriter()
    }
    func installNativeBrowser(_ composition: NativeCompositionBrowser, downloads: NativeSafariDownloads) {
        browserComposition = composition; suppliedDownloads = downloads
        arrivalProfileGate = composition.arrivalProfileGate
    }
    func uninstallNativeBrowser(_ composition: NativeCompositionBrowser) {
        guard browserComposition === composition else { return }
        browserComposition = nil; suppliedDownloads = nil
        if arrivalProfileGate === composition.arrivalProfileGate { arrivalProfileGate = nil }
    }
    private func announce(_ tab: NativeBrowserTab) { browserComposition?.note(tab) }
    func applyNativeProfiles(_ value: Any) { applyProfiles(value) }

    /// "Version/<Safari> Safari/605.1.15", so sites treat this as the Safari it is
    /// and do not serve a cut-down page to an unknown WebKit browser.
    private static let safariUserAgentSuffix: String = {
        let plist = URL(fileURLWithPath: "/Applications/Safari.app/Contents/Info.plist")
        let version = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? "26.0"
        return "Version/\(version) Safari/605.1.15"
    }()

    /// Adds "Inspect Element" to the page's right-click menu (Safari's Web
    /// Inspector, docked in the tab). Set only if this WebKit still has it.
    private static func enableInspectElement(_ preferences: WKPreferences) {
        if preferences.responds(to: NSSelectorFromString("_setDeveloperExtrasEnabled:")) {
            preferences.setValue(true, forKey: "developerExtrasEnabled")
        }
    }

    func cachedFavicon(_ url: URL) -> NSImage? { favicons[url] }
    func cacheFavicon(_ image: NSImage, for url: URL) { favicons[url] = image }

    // MARK: Profiles (the engine's list; the cookies are this browser's own)

    func refreshProfiles() async {
        guard EngineBridge.shared.isReady,
              let value = try? await EngineBridge.shared.invoke("browser-profile:list") else { return }
        applyProfiles(value)
    }

    func forgetStore(for profile: String) { stores[BrowserProfile.storeIdentifier(for: profile)] = nil }

    private func applyProfiles(_ value: Any) {
        let state = BrowserProfile.read(value)
        let deleted = Set(profiles.map(\.id)).subtracting(state.profiles.map(\.id))
        profiles = state.profiles
        activeProfileID = state.activeID
        for id in deleted {
            stores[BrowserProfile.storeIdentifier(for: id)] = nil
            do { try NativeBrowserBookmarksStore.shared.dropProfile(id) }
            catch { arrivalMutationFailed(error) }
        }
        for tab in tabs where deleted.contains(tab.profile) {
            tab.switchStore(profile: "default", isolated: tab.isolated)
        }
    }

    func profile(_ id: String) -> BrowserProfile? {
        if id.isEmpty { return profiles.first(where: \.isDefault) }
        return profiles.first { $0.id == id }
    }

    /// Use this profile for `tab` (it reloads in that profile's cookies) and for new tabs.
    func choose(profile id: String, for tab: NativeBrowserTab) {
        do { try arrivalProfileGate?.requireOrdinaryAccess(BackendBrowserProfiles.normalizedID(tab.profile))
            try arrivalProfileGate?.requireOrdinaryAccess(BackendBrowserProfiles.normalizedID(id)) }
        catch { arrivalMutationFailed(error); return }
        activeProfileID = id
        if EngineBridge.shared.isReady {
            Task { _ = try? await EngineBridge.shared.invoke("browser-profile:activate", [id]) }
        }
        tab.switchStore(profile: id, isolated: tab.isolated)
    }

    func createProfile(named name: String, for tab: NativeBrowserTab) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, EngineBridge.shared.isReady,
              let value = try? await EngineBridge.shared.invoke("browser-profile:create", [trimmed]) else { return }
        let state = BrowserProfile.read(value)
        profiles = state.profiles
        if let made = state.profiles.first(where: { $0.name == trimmed }) {
            choose(profile: made.id, for: tab)
        }
    }

    // MARK: Small confirmations

    func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

/// Receives Record's steps from the pages, without WebKit keeping the store alive.
@MainActor
final class NativeBrowserRecordHandler: NSObject, WKScriptMessageHandler {
    private let deliver: (WKWebView?, Any) -> Void

    init(_ deliver: @escaping (WKWebView?, Any) -> Void) {
        self.deliver = deliver
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        deliver(message.webView, message.body)
    }
}

/// The pages this browser has visited, per profile, for the address field's
/// suggestions (`BrowserHistory` holds the rules). Kept in one file beside the
/// app's other data; written a moment after a change, not on every page.
@MainActor
final class NativeBrowserHistoryStore {
    private static var instance: NativeBrowserHistoryStore?
    static var shared: NativeBrowserHistoryStore {
        if let instance { return instance }
        let made = NativeBrowserHistoryStore(); instance = made; return made
    }
    static func stopExistingWriter() async { await instance?.stop() }

    private var visits: [BrowserVisit]
    private var writeTask: Task<Void, Never>?
    private let file: URL
    private var stopped = false

    private init() {
        file = AppModel.shared.engine.configuration.dataRoot.appendingPathComponent("browser-history.json")
        visits = BrowserHistory.decode(try? Data(contentsOf: file))
    }

    func note(profile: String, url: URL, title: String) {
        visits = BrowserHistory.note(visits, profileID: BrowserHistory.profileKey(profile), url: url.absoluteString,
                                     title: title, at: Date().timeIntervalSince1970 * 1000)
        scheduleWrite()
    }

    func retitle(profile: String, url: URL, title: String) {
        visits = BrowserHistory.retitle(visits, profileID: BrowserHistory.profileKey(profile), url: url.absoluteString, title: title)
        scheduleWrite()
    }

    func suggest(profile: String, typed: String) -> [BrowserVisit] {
        BrowserHistory.suggest(visits, profileID: BrowserHistory.profileKey(profile), typed: typed)
    }

    func forget(profile: String, url: String) {
        visits = BrowserHistory.forget(visits, profileID: BrowserHistory.profileKey(profile), url: url)
        scheduleWrite()
    }

    func clear(profile: String) {
        visits = BrowserHistory.clear(visits, profileID: BrowserHistory.profileKey(profile))
        scheduleWrite()
    }

    private func scheduleWrite() {
        guard !stopped else { return }
        writeTask?.cancel()
        writeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            let data = BrowserHistory.encode(self.visits)
            try? FileManager.default.createDirectory(at: self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: self.file, options: .atomic)
        }
    }
    private func stop() async {
        stopped = true
        let pending = writeTask; writeTask = nil; pending?.cancel(); await pending?.value
    }
}
