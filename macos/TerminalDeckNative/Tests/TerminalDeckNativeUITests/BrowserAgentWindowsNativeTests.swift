import AppKit
import WebKit
import XCTest
@testable import TerminalDeckNative
import TerminalDeckBackend
import TerminalDeckNativeCore

/// 26 Dec: the page's own questions and pop-ups on a window a connected agent opened. Local pages only, never shown.
@MainActor
final class BrowserAgentWindowsNativeTests: XCTestCase {
    @MainActor private final class Rig {
        let tabs = NativeBrowserTabs(persist: false), map = BackendBrowserBindings()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-agent-windows-\(UUID().uuidString)")
        init() { _ = NSApplication.shared }
        lazy var runtime = NativeSafariRuntime(tabs: tabs, bindings: map, dataRoot: root, screenshotDirectory: root,
            browserData: { _, _ in NSNull() }, authorizePopup: { _, _, _ in }, publish: { _, _ in })
        func page(held: Bool, isolated: Bool = true) async throws -> NativeBrowserTab {
            _ = runtime
            let tab = tabs.create(isolated: isolated, show: false)
            tab.ensurePage()
            map.observe(.init(tabID: tab.id, viewID: tab.id))
            if held { map.agents.claim(tab.id, for: .init(keyID: "A", name: "Claude")) }
            // A finished load of a tab that is not isolated writes the browser history through AppModel.shared, which in a
            // test is the installed app's own data folder: such a tab stays without a page here.
            guard isolated else { return tab }
            tab.webView?.loadHTMLString("<!doctype html><body>Fixture</body>", baseURL: URL(string: "https://fixture.invalid/"))
            try await BrowserAgentWindowsNativeTests.wait { !tab.isLoading && tab.webView?.url != nil }
            return tab
        }
        func close() {
            for tab in tabs.tabs { tabs.close(tab.id) }
            runtime.shutdown()
            try? FileManager.default.removeItem(at: root)
        }
    }
    private static func wait(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw BrowserDriverRefusal("The fixture did not reach the expected state.")
    }
    private func dialogs(_ rig: Rig, _ tab: NativeBrowserTab, _ fields: [NativeRPCValue.Field]) async throws -> NativeRPCValue {
        try await rig.runtime.pageCommand(tab.id, operation: "dialogs", arguments: .object(fields))
    }

    func testTheAgentHearsTheWordsAndAnswersTheQuestionThatIsUp() async throws {
        let rig = Rig(); defer { rig.close() }
        let tab = try await rig.page(held: true), page = try XCTUnwrap(tab.webView)
        _ = try await page.evaluateJavaScript("setTimeout(()=>{window.a=confirm('Delete it?');window.b=prompt('Name?','x');window.c=confirm('Really?')},0);true")
        try await Self.wait { !tab.pageRequests.questions.isEmpty }
        let note = rig.runtime.takePageNotes(tab.id).last
        XCTAssertEqual(note?["answer"] as? String, BrowserPagePersonRule.agentAnswers)
        XCTAssertEqual(note?["message"] as? String, "Delete it?")
        let first = try await dialogs(rig, tab, [.init("policy", .string("accept"))])
        XCTAssertEqual(first["answered"].bool, true)
        XCTAssertEqual(first["policy"].string, "ask", "answering this one says nothing about later ones")
        try await Self.wait { tab.pageRequests.questions.first?.kind == "prompt" }
        _ = try await dialogs(rig, tab, [.init("policy", .string("accept")), .init("promptText", .string("Sara"))])
        try await Self.wait { tab.pageRequests.questions.first?.words == "Really?" }
        _ = try await dialogs(rig, tab, [.init("policy", .string("dismiss"))])
        try await Self.wait { !tab.pageRequests.needsAttention }
        let answers = try await page.evaluateJavaScript("[window.a,window.b,window.c]") as? [Any]
        XCTAssertEqual(answers?[0] as? Bool, true)
        XCTAssertEqual(answers?[1] as? String, "Sara")
        XCTAssertEqual(answers?[2] as? Bool, false)
        XCTAssertFalse(NSApp.isActive)
    }

    func testHisOwnTabAndAPageHeHasNowKeepTheQuestionForHim() async throws {
        let rig = Rig(); defer { rig.close() }
        for held in [false, true] {
            let tab = try await rig.page(held: held), page = try XCTUnwrap(tab.webView)
            if held { tab.beginHandover("Sign in, please.") }
            _ = try await page.evaluateJavaScript("setTimeout(()=>{window.a=confirm('Pay now?')},0);true")
            try await Self.wait { !tab.pageRequests.questions.isEmpty }
            XCTAssertNil(tab.pageRequests.questions.first?.words)
            XCTAssertNil(tab.pageRequests.answerForAgent(.accept(nil)))
            XCTAssertEqual(rig.runtime.takePageNotes(tab.id).last?["answer"] as? String, "waiting for the person")
        }
    }

    private func popup(_ rig: Rig, from opener: NativeBrowserTab) throws -> NativeBrowserTab {
        let view = try XCTUnwrap(opener.webView)
        let configuration = rig.tabs.makeConfiguration(profile: opener.profile, isolated: opener.isolated)
        configuration.websiteDataStore = view.configuration.websiteDataStore
        configuration.userContentController = view.configuration.userContentController
        let child = try rig.runtime.adoptPopup(configuration: configuration, openerID: opener.id, requestedURL: URL(string: "https://fixture.invalid/two"), transientSignIn: false)
        return try XCTUnwrap(rig.tabs.tabs.first { $0.webView === child })
    }

    func testAPopupOfHisOwnClickInTheAgentsPageIsHis() async throws {
        let rig = Rig(); defer { rig.close() }
        let opener = try await rig.page(held: true)
        rig.runtime.drove(opener.id)
        opener.automation.personTouched()
        XCTAssertTrue(opener.automation.personActedLast)
        let his = try popup(rig, from: opener)
        XCTAssertNil(rig.map.agents.holder(of: his.id))
        let note = rig.runtime.takePageNotes(opener.id).last
        XCTAssertNil(note?["window"] as? String, "the agent gets no window name")
        XCTAssertEqual(note?["answer"] as? String, "waiting for the person")
        // A pop-up of his tab is his too, and the agent's next click is the agent's again.
        XCTAssertNil(rig.map.agents.holder(of: try popup(rig, from: his).id))
        rig.runtime.drove(opener.id)
        let agents = try popup(rig, from: opener)
        XCTAssertEqual(rig.map.agents.holder(of: agents.id)?.keyID, "A")
        // The agent closes its page: its own pop-up goes, his tab stays.
        rig.runtime.closeTab(opener.id)
        XCTAssertNil(rig.tabs.tab(agents.id))
        XCTAssertNotNil(rig.tabs.tab(his.id))
    }

    func testAStandingAnswerNeverSpeaksForHisOwnClick() async throws {
        let rig = Rig(); defer { rig.close() }
        let tab = try await rig.page(held: true), page = try XCTUnwrap(tab.webView)
        _ = try await dialogs(rig, tab, [.init("policy", .string("accept")), .init("once", .bool(false))])
        rig.runtime.drove(tab.id)
        _ = try await page.evaluateJavaScript("setTimeout(()=>{window.a=confirm('Agent?')},0);true")
        try await Self.wait { tab.automation.dialogs.contains { $0.message == "Agent?" && $0.by == "agent" } }
        XCTAssertTrue(tab.pageRequests.questions.isEmpty)
        tab.automation.personTouched()
        _ = try await page.evaluateJavaScript("setTimeout(()=>{window.b=confirm('Are you sure?')},0);true")
        try await Self.wait { !tab.pageRequests.questions.isEmpty }
        XCTAssertFalse(tab.automation.dialogs.contains { $0.message == "Are you sure?" && $0.by == "agent" })
    }

    func testAnAcceptThatFindsNoQuestionIsNotKeptOnAWindowWithHisSignIns() async throws {
        let rig = Rig(); defer { rig.close() }
        let tab = try await rig.page(held: true, isolated: false)
        let late = try await dialogs(rig, tab, [.init("policy", .string("accept"))])
        XCTAssertEqual(late["answered"].bool, false)
        XCTAssertEqual(late["asking"], .null)
        XCTAssertEqual(late["policy"].string, "ask")
        XCTAssertEqual(tab.automation.dialogPolicy, .ask)
        for once in [true, false] {
            let kept = try await dialogs(rig, tab, [.init("policy", .string("accept")), .init("once", .bool(once))])
            XCTAssertEqual(kept["policy"].string, "accept")
            XCTAssertEqual(tab.automation.dialogOnce, once)
        }
        _ = try await dialogs(rig, tab, [.init("policy", .string("ask"))])
        XCTAssertEqual(tab.automation.dialogPolicy, .ask)
        let isolated = try await rig.page(held: true)
        _ = try await dialogs(rig, isolated, [.init("policy", .string("accept"))])
        XCTAssertEqual(isolated.automation.dialogPolicy, .accept, "an isolated tab stays as it was")
    }

    func testAPopupOfTheAgentsPageIsTheAgentsWindow() async throws {
        let rig = Rig(); defer { rig.close() }
        for held in [true, false] {
            let opener = try await rig.page(held: held), view = try XCTUnwrap(opener.webView)
            let configuration = rig.tabs.makeConfiguration(profile: opener.profile, isolated: true)
            configuration.websiteDataStore = view.configuration.websiteDataStore
            configuration.userContentController = view.configuration.userContentController
            let child = try rig.runtime.adoptPopup(configuration: configuration, openerID: opener.id, requestedURL: URL(string: "https://fixture.invalid/two"), transientSignIn: false)
            let tab = try XCTUnwrap(rig.tabs.tabs.first { $0.webView === child })
            let note = rig.runtime.takePageNotes(opener.id).last
            if held {
                let name = try XCTUnwrap(rig.map.displayName(tab.id))
                XCTAssertEqual(note?["window"] as? String, name)
                XCTAssertEqual(note?["answer"] as? String, "opened, window \(name)")
                XCTAssertEqual(rig.map.agents.holder(of: tab.id)?.keyID, "A")
                XCTAssertNil(tab.pageRequests.reviewNotice)
            } else {
                XCTAssertEqual(note?["answer"] as? String, "waiting for the person")
                XCTAssertNil(rig.map.agents.holder(of: tab.id))
            }
        }
    }
}
