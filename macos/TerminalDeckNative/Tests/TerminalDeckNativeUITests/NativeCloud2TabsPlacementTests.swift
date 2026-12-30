import Foundation
import WebKit
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Real native owners with scratch preferences and a synthetic in-memory page only.
@MainActor
final class NativeCloud2TabsPlacementTests: XCTestCase {
    private enum FixtureFailure: Error { case writeDenied }

    private func owner() -> NativeBrowserTabs {
        NativeBrowserTabs(persist: false, websiteDataStore: { _ in .nonPersistent() })
    }
    /// The profiles this Mac knows (fix9 C42: tabs are placed only into a profile that exists here).
    private func known(_ tabs: NativeBrowserTabs, _ extra: [String] = ["fixture-work", "fixture-personal", "fixture-local"]) {
        var rows: [[String: Any]] = [["id": "default", "name": "Default", "isDefault": true]]
        for id in extra { rows.append(["id": id, "name": id, "isDefault": false]) }
        tabs.applyNativeProfiles(["profiles": rows, "activeId": "default"])
    }
    private func document(at: Double = Date().timeIntervalSince1970 * 1000) throws -> Data {
        try CloudBrowserTabsDocument(list: BrowserTabList(tabs: [
            .init(id: "fixture-one", url: "https://example.invalid/one", title: "First fixture", profile: "fixture-work"),
            .init(id: "fixture-two", url: "https://example.invalid/two", title: "Second fixture", profile: "fixture-personal")
        ], selectedID: "fixture-two"), at: at).encoded()
    }
    private func assertPagesStayUnopened(_ tabs: NativeBrowserTabs, file: StaticString = #filePath, line: UInt = #line) {
        for tab in tabs.tabs {
            XCTAssertNil(tab.webView, file: file, line: line)
            XCTAssertFalse(tab.isLoading, file: file, line: line)
        }
    }

    func testNativePlacementAfterDonorReleasedKeepsIsolatedTabAndReplaysWithoutNavigation() throws {
        let clock = ContinuousClock(), started = ContinuousClock.now
        let receiver = owner()
        known(receiver)
        let isolated = receiver.create(isolated: true, profile: "fixture-isolated", show: false)
        XCTAssertNil(isolated.webView)
        let receiverAt = try CloudBrowserTabsDocument.decode(receiver.cloudTabsBytes()).at
        let sentAt = Date().timeIntervalSince1970 * 1000
        XCTAssertGreaterThan(sentAt, receiverAt)
        var donor: NativeBrowserTabs? = owner()
        if let donor { known(donor) }
        weak var releasedDonor = donor
        XCTAssertEqual(try donor?.cloudTabsApply(document(at: sentAt)), .applied)
        let sent = try XCTUnwrap(try donor?.cloudTabsBytes())
        assertPagesStayUnopened(try XCTUnwrap(donor))
        donor = nil
        XCTAssertNil(releasedDonor, "Placement must work after the donor owner is gone")

        XCTAssertEqual(try receiver.cloudTabsApply(sent), .applied)
        XCTAssertEqual(receiver.tabs.map(\.id), [isolated.id, "fixture-one", "fixture-two"])
        XCTAssertEqual(Array(receiver.tabs.suffix(2)).map(\.title), ["First fixture", "Second fixture"])
        XCTAssertEqual(Array(receiver.tabs.suffix(2)).map(\.profile), ["fixture-work", "fixture-personal"])
        XCTAssertEqual(receiver.selectedID, isolated.id)
        XCTAssertTrue(receiver.tab(isolated.id) === isolated)
        XCTAssertTrue(try receiver.cloudTabsVerify(sent), "Unmentioned local tabs and selection stay on this Mac")
        assertPagesStayUnopened(receiver)
        XCTAssertEqual(try receiver.cloudTabsApply(sent), .alreadyPresent)
        assertPagesStayUnopened(receiver)
        print("NativeCloud2TabsPlacement: 2 native tabs placed with donor released, isolated tab retained, replay idle, 0 pages opened; elapsed \(started.duration(to: clock.now))")
    }

    func testOlderArrivalCannotReplaceNewerPublicEditOrReopenLocallyClosedTabs() throws {
        let tabs = owner(), sent = try document()
        known(tabs)
        XCTAssertEqual(try tabs.cloudTabsApply(sent), .applied)
        _ = tabs.create(profile: "fixture-local", show: false)
        let edited = try tabs.cloudTabsBytes()
        XCTAssertGreaterThan(try CloudBrowserTabsDocument.decode(edited).at, try CloudBrowserTabsDocument.decode(sent).at)
        XCTAssertEqual(try tabs.cloudTabsApply(sent), .alreadyPresent, "fix9 C41: an older list is settled, not a conflict")
        XCTAssertEqual(try tabs.cloudTabsBytes(), edited)
        assertPagesStayUnopened(tabs)

        for id in tabs.tabs.map(\.id) { tabs.close(id) }
        XCTAssertTrue(tabs.tabs.isEmpty)
        let closed = try tabs.cloudTabsBytes()
        XCTAssertEqual(try tabs.cloudTabsApply(sent), .alreadyPresent, "fix9 C41: a tab closed here is settled, not a conflict")
        XCTAssertEqual(try tabs.cloudTabsBytes(), closed)
        XCTAssertTrue(tabs.tabs.isEmpty)
    }

    func testNewerShorterSnapshotKeepsLiveFormAndBothCarriersHonorLocalCloses() async throws {
        _ = NSApplication.shared
        let tabs = owner()
        tabs.applyNativeProfiles(["profiles": [["id": "default", "name": "Default", "isDefault": true]], "activeId": "default"])
        let live = tabs.create(profile: "default", show: false)
        defer { for id in tabs.tabs.map(\.id) { tabs.close(id) } }
        live.ensurePage()
        let page = try XCTUnwrap(live.webView)
        // Keep this real form page independent of the app-only history fallback.
        page.navigationDelegate = nil
        page.loadHTMLString("<input id='draft' value='unfinished local work'>", baseURL: nil)
        var value: String?
        for _ in 0..<100 {
            value = try? await page.evaluateJavaScript("document.getElementById('draft')?.value ?? ''") as? String
            if value == "unfinished local work" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(value, "unfinished local work")
        let at = Date().timeIntervalSince1970 * 1000
        let remote = BrowserTabRecord(id: "remote-only", url: "https://example.invalid/new", title: "New", profile: "default")
        let changedLive = BrowserTabRecord(id: live.id, url: "https://example.invalid/replacement", title: "Remote replacement", profile: "default")
        let sent = try CloudBrowserTabsDocument(list: .init(tabs: [changedLive, remote], selectedID: remote.id), at: at).encoded()
        XCTAssertEqual(try tabs.cloudTabsApply(sent), .applied, "fix9 C41: the new tab is placed; the live page is kept by rule, not a conflict")
        XCTAssertTrue(tabs.tab(live.id) === live)
        XCTAssertTrue(live.webView === page)
        XCTAssertEqual(tabs.selectedID, live.id)
        XCTAssertNil(tabs.tab(remote.id)?.webView)
        let shorter = try CloudBrowserTabsDocument(list: .init(tabs: [remote]), at: at + 1).encoded()
        XCTAssertEqual(try tabs.cloudTabsApply(shorter), .applied)
        XCTAssertTrue(live.webView === page)
        let retainedValue = try await page.evaluateJavaScript("document.getElementById('draft').value") as? String
        XCTAssertEqual(retainedValue, "unfinished local work")
        tabs.close(remote.id)
        let localEditAt = try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).at
        XCTAssertEqual(try tabs.cloudMergeTab(remote), .alreadyPresent)
        XCTAssertTrue(tabs.cloudVerifyTab(remote))
        let later = try CloudBrowserTabsDocument(list: .init(tabs: [remote]), at: max(at + 2, localEditAt + 1)).encoded()
        XCTAssertEqual(try tabs.cloudTabsApply(later), .applied)
        XCTAssertTrue(try tabs.cloudTabsVerify(later))
        XCTAssertNil(tabs.tab(remote.id))
        let beforeImport = try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).at
        let extra = BrowserTabRecord(id: "another-remote", profile: "default")
        XCTAssertEqual(try tabs.cloudMergeTab(extra), .applied)
        XCTAssertEqual(try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).at, beforeImport,
                       "A per-tab import must not become a new local edit")
        XCTAssertNil(tabs.tab(extra.id)?.webView)
        let suite = "app-fixr-tabs-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = NativeBrowserTabs(persist: true, defaults: defaults, websiteDataStore: { _ in .nonPersistent() })
        known(saved, [])
        XCTAssertEqual(try saved.cloudTabsApply(shorter), .applied)
        saved.close(remote.id)
        let reopened = NativeBrowserTabs(persist: true, defaults: defaults, websiteDataStore: { _ in .nonPersistent() })
        reopened.applyNativeProfiles(["profiles": [["id": "default", "name": "Default", "isDefault": true]], "activeId": "default"])
        let reopenedAt = try CloudBrowserTabsDocument.decode(reopened.cloudTabsBytes()).at
        let replay = try CloudBrowserTabsDocument(list: .init(tabs: [remote]), at: reopenedAt + 1).encoded()
        XCTAssertEqual(try reopened.cloudTabsApply(replay), .applied)
        XCTAssertEqual(try reopened.cloudMergeTab(remote), .alreadyPresent)
        XCTAssertTrue(reopened.tabs.isEmpty, "Both carriers honor the saved local close after restart")
    }

    func testDeniedWriterLeavesExactNativeSnapshotUntouched() throws {
        let tabs = owner(), initial = try document()
        known(tabs)
        XCTAssertEqual(try tabs.cloudTabsApply(initial), .applied)
        let before = try tabs.cloudTabsBytes()
        let replacement = try CloudBrowserTabsDocument(list: BrowserTabList(tabs: [.init(id: "denied-tab", title: "Must not arrive")]),
            at: Date().timeIntervalSince1970 * 1000).encoded()
        XCTAssertThrowsError(try tabs.cloudTabsApply(replacement, requiringWriter: { throw FixtureFailure.writeDenied })) { error in
            XCTAssertTrue(error is FixtureFailure)
        }
        XCTAssertEqual(try tabs.cloudTabsBytes(), before)
        XCTAssertEqual(tabs.tabs.map(\.id), ["fixture-one", "fixture-two"])
        assertPagesStayUnopened(tabs)
    }

    private func dated(_ tabs: [BrowserTabRecord], at: Double, dates: [String: Double]) throws -> Data {
        try CloudBrowserTabsDocument(list: BrowserTabList(tabs: tabs), at: at, dates: dates).encoded()
    }

    /// fix9 C40: a busier Mac's newer list date never puts an older tab address back.
    func testNewerTabAddressWinsOverOlderAddressInANewerList() throws {
        let tabs = owner(); known(tabs)
        let t = Date().timeIntervalSince1970 * 1000
        let old = BrowserTabRecord(id: "x", url: "https://example.invalid/u1", title: "U1", profile: "fixture-work")
        let moved = BrowserTabRecord(id: "x", url: "https://example.invalid/u2", title: "U2", profile: "fixture-work")
        XCTAssertEqual(try tabs.cloudTabsApply(dated([old], at: t, dates: ["x": t])), .applied)
        // The quieter Mac moved X to u2; its list is older than this Mac's, but X itself is newer.
        XCTAssertEqual(try tabs.cloudTabsApply(dated([moved], at: t - 5_000, dates: ["x": t + 1_000])), .applied)
        XCTAssertEqual(tabs.tab("x")?.url?.absoluteString, moved.url)
        // The busier Mac's next list (a title flash dated it later) still holds X at u1 with X's old date.
        let busier = try dated([old], at: t + 60_000, dates: ["x": t])
        XCTAssertEqual(try tabs.cloudTabsApply(busier), .applied, "only the list date advances")
        XCTAssertEqual(tabs.tab("x")?.url?.absoluteString, moved.url)
        XCTAssertTrue(try tabs.cloudTabsVerify(busier))
        // A list from an older Mac carries no tab dates: it adds tabs, never changes one this Mac has.
        let undated = BrowserTabRecord(id: "x", url: "https://example.invalid/u0", title: "U0", profile: "fixture-work")
        XCTAssertEqual(try tabs.cloudTabsApply(dated([undated], at: t + 120_000, dates: [:])), .applied)
        XCTAssertEqual(tabs.tab("x")?.url?.absoluteString, moved.url)
        XCTAssertEqual(try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).dates["x"], t + 1_000)
        assertPagesStayUnopened(tabs)
    }

    /// fix9 C41: a title change, an Isolated page's change and a selection stay on this Mac (no new list date),
    /// and the other Mac's older copy of a live tab is settled here, never a conflict.
    /// (An Isolated page carries the title change: a normal tab's title also goes to the app's shared history.)
    func testLocalOnlyChangesDoNotDateTheListAndKeptTabsAreSettled() async throws {
        _ = NSApplication.shared
        let tabs = owner(); known(tabs, [])
        let his = tabs.create(profile: "default", show: false)
        let quiet = tabs.create(isolated: true, profile: "default", show: false)
        let live = tabs.create(profile: "default", show: false)
        defer { for id in tabs.tabs.map(\.id) { tabs.close(id) } }
        live.ensurePage()
        let livePage = try XCTUnwrap(live.webView)
        livePage.navigationDelegate = nil
        livePage.loadHTMLString("<p>unfinished</p>", baseURL: nil)
        for _ in 0..<100 where live.url == nil { try await Task.sleep(for: .milliseconds(50)) }
        let before = try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes())
        quiet.ensurePage()
        let page = try XCTUnwrap(quiet.webView)
        page.navigationDelegate = nil
        page.loadHTMLString("<title>First</title>", baseURL: nil)
        for _ in 0..<100 where quiet.title != "First" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(quiet.title, "First")
        _ = try await page.evaluateJavaScript("document.title = 'Second'; 1")
        for _ in 0..<100 where quiet.title != "Second" { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(quiet.title, "Second")
        tabs.select(his.id)
        let after = try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes())
        XCTAssertEqual(after.at, before.at, "local-only changes must not date the whole list")
        XCTAssertEqual(after.dates, before.dates)
        let stale = BrowserTabRecord(id: live.id, url: "https://example.invalid/elsewhere", title: "Elsewhere", profile: "default")
        let sent = try dated([stale], at: before.at - 1, dates: [live.id: before.at + 1])
        XCTAssertEqual(try tabs.cloudTabsApply(sent), .alreadyPresent)
        XCTAssertTrue(try tabs.cloudTabsVerify(sent))
        XCTAssertEqual(try tabs.cloudMergeTab(stale), .alreadyPresent)
        XCTAssertTrue(tabs.cloudVerifyTab(stale))
        XCTAssertTrue(live.webView === livePage, "a tab arrival never tears down his live page")
        XCTAssertNotEqual(tabs.tab(live.id)?.url?.absoluteString, stale.url)
    }

    /// fix9 C42: an arrival never puts a tab into a profile this Mac does not have (a deleted one included).
    func testArrivalNeverPlacesTabsInAProfileMissingHere() throws {
        let tabs = owner(); known(tabs, [])
        let mine = tabs.create(profile: "default", show: false)
        let t = Date().timeIntervalSince1970 * 1000
        let movedBack = BrowserTabRecord(id: mine.id, url: "https://example.invalid/work", title: "Work", profile: "deleted-work")
        let onlyThere = BrowserTabRecord(id: "work-only", url: "https://example.invalid/other", title: "Other", profile: "deleted-work")
        let sent = try dated([movedBack, onlyThere], at: t + 10_000, dates: [mine.id: t + 10_000, "work-only": t + 10_000])
        XCTAssertNotEqual(try tabs.cloudTabsApply(sent), .keptBoth)
        XCTAssertEqual(tabs.tab(mine.id)?.profile, "default")
        XCTAssertNil(tabs.tab(mine.id)?.url)
        XCTAssertNil(tabs.tab("work-only"))
        XCTAssertTrue(try tabs.cloudTabsVerify(sent))
        // Until this Mac knows its profiles, nothing is placed: the arrival waits.
        let fresh = owner()
        XCTAssertThrowsError(try fresh.cloudTabsApply(sent))
        XCTAssertTrue(fresh.tabs.isEmpty)
        assertPagesStayUnopened(tabs)
    }

    /// fix9 C43: a page an AI opened in the background stays on this Mac until he has seen it.
    func testBackgroundToolTabTravelsOnlyAfterHeSeesIt() throws {
        let tabs = owner(); known(tabs, [])
        let his = tabs.create(profile: "default", show: false)
        let agents = tabs.create(profile: "default", show: false, toolOpened: true)
        let ids = { try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).list.tabs.map(\.id) }
        XCTAssertEqual(try ids(), [his.id])
        XCTAssertEqual(tabs.cloudCurrentTabs().map(\.id), [his.id])
        let before = try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).at
        tabs.cloudTabShown(agents)
        XCTAssertEqual(Set(try ids()), [his.id, agents.id])
        XCTAssertEqual(Set(tabs.cloudCurrentTabs().map(\.id)), [his.id, agents.id])
        XCTAssertGreaterThanOrEqual(try CloudBrowserTabsDocument.decode(tabs.cloudTabsBytes()).at, before)
        assertPagesStayUnopened(tabs)
    }

    /// fix9 C44: one address rule for both tab carriers; a page with no web address is simply not carried.
    func testPageWithoutWebAddressIsNotCarriedByEitherCarrier() throws {
        let blank = BrowserTabRecord(id: "blank", url: "about:blank", profile: "default")
        let data = BrowserTabRecord(id: "data", url: "data:text/html,hi", profile: "default")
        let web = BrowserTabRecord(id: "web", url: "https://example.invalid/", profile: "default")
        let start = BrowserTabRecord(id: "start", profile: "default")
        XCTAssertFalse(CloudBrowserTabsDocument.travels(blank))
        XCTAssertFalse(CloudBrowserTabsDocument.travels(data))
        XCTAssertTrue(CloudBrowserTabsDocument.travels(web))
        XCTAssertTrue(CloudBrowserTabsDocument.travels(start))
        let document = CloudBrowserTabsDocument(list: BrowserTabList(tabs: [blank, data, web, start]), at: 1)
        XCTAssertEqual(document.list.tabs.map(\.id), ["web", "start"])
        let tabs = owner(); known(tabs, [])
        XCTAssertEqual(try tabs.cloudTabsApply(document.encoded()), .applied)
        XCTAssertEqual(tabs.cloudCurrentTabs().map(\.id), ["web", "start"])
    }
}
