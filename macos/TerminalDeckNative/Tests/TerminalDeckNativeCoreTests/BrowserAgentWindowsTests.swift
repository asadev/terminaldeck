import CoreGraphics
import Foundation
import Testing
@testable import TerminalDeckNativeCore

/// 26 Dec 2026: a connected agent (an access key) has browser windows of its own, by their W names.
@Suite("Browser windows of a connected agent")
@MainActor
struct BrowserAgentWindowsTests {
    static let session = BrowserDriverSession(sessionId: "s1", machineId: "")

    static func target(_ verb: String, _ args: [String: Any], bindings: BrowserBindings) throws -> BrowserDriverTarget {
        let command = try #require(BrowserDriverCommand.decode([["id": "c", "verb": verb, "args": args, "session": NSNull()] as [String: Any]]))
        return try BrowserDriverTargeting.resolve(command, bindings: bindings)
    }

    @Test func aWNameIsEnoughAndOnlyItsOwnWindowsHaveOne() throws {
        let agent = BrowserAgentWindows(windows: [.init(name: "W3", tabID: "t3"), .init(name: "W7", tabID: "t7")], opened: ["W7"])
        let mine = BrowserBindings(windows: [BrowserBindings.key(Self.session): [BrowserBoundWindow(n: 1, tabID: "t3")]], agent: agent)
        #expect(try Self.target("browser_read", ["window": "W7"], bindings: mine) == .agentWindow(name: "W7", tabID: "t7"))
        #expect(try Self.target("browser_read", ["window": " w7 "], bindings: mine) == .agentWindow(name: "W7", tabID: "t7"))
        #expect(try Self.target("browser_read", [:], bindings: mine) == .own)
        #expect(try Self.target("browser_open", ["url": "https://a.test/", "newWindow": true], bindings: mine) == .newAgentWindow)
        #expect(try Self.target("browser_open", ["url": "https://a.test/", "newWindow": true, "isolate": true], bindings: mine) == .newAgentWindow)
        // A session's window still goes by the session and its B name.
        #expect(try Self.target("browser_read", ["sessionId": "s1", "window": "B1"], bindings: mine)
            == .window(BrowserBoundWindow(n: 1, tabID: "t3"), Self.session))
        #expect(throws: BrowserDriverRefusal.self) { try Self.target("browser_read", ["window": "B1"], bindings: mine) }
        #expect(throws: BrowserDriverRefusal.self) { try Self.target("browser_open", ["url": "https://a.test/", "newWindow": true, "window": "W7"], bindings: mine) }
        do { _ = try Self.target("browser_read", ["window": "W2"], bindings: mine); Issue.record("his own tab was not refused") }
        catch let refusal as BrowserDriverRefusal {
            #expect(refusal.message.contains("W2") && refusal.message.contains("Yours: W7."))
        }
        // Without an agent (Hoot, a session) a W name means nothing here, as before.
        #expect(throws: BrowserDriverRefusal.self) { try Self.target("browser_open", ["url": "https://a.test/", "newWindow": true], bindings: BrowserBindings()) }
        #expect(BrowserAgentWindows.isName("W12") && !BrowserAgentWindows.isName("W") && !BrowserAgentWindows.isName("B1") && !BrowserAgentWindows.isName("W1x"))
    }

    static func agent(_ engine: FakeEngine, _ names: [String: String]) {
        engine.host.agentNames = names
        engine.host.view = BrowserBindings(agent: BrowserAgentWindows(windows: names.map { .init(name: $1, tabID: $0) }.sorted { $0.name < $1.name },
                                                                     opened: names.values.sorted()))
    }

    @Test func openNamesTheWindowAndASecondOneNeverTakesThePlaceOfTheFirst() async {
        let engine = FakeEngine()
        Self.agent(engine, ["t1": "W1", "t2": "W2", "t3": "W3"])
        let first = await engine.call("browser_open", ["url": "https://a.test/"])
        #expect(resultValue(first)["window"] as? String == "W1")
        let second = await engine.call("browser_open", ["url": "https://b.test/", "newWindow": true, "isolate": true])
        #expect(resultError(second) == nil)
        #expect(resultValue(second)["window"] as? String == "W2")
        #expect(engine.host.ownTabID == "t1")
        #expect(engine.host.isIsolated("t2") && !engine.host.isIsolated("t1"))
        #expect(resultValue(await engine.call("browser_read"))["window"] as? String == "W1")
        #expect(resultValue(await engine.call("browser_read", ["window": "W2"]))["url"] as? String == "https://b.test/")
        #expect(resultValue(await engine.call("browser_open", ["url": "https://c.test/", "window": "W2"]))["window"] as? String == "W2")
        #expect(engine.host.pageURL("t1") == "https://a.test/")
        #expect(resultError(await engine.call("browser_open", ["url": "https://c.test/", "window": "W1", "isolate": true]))?.contains("newWindow") == true)
        // It closes its own, by name and without one.
        #expect(resultValue(await engine.call("browser_close", ["window": "W2"]))["closed"] as? String == "W2")
        #expect(resultValue(await engine.call("browser_close"))["closed"] as? String == "W1")
        #expect(engine.host.closed == ["t2", "t1"])
        #expect(resultError(await engine.call("browser_read", ["window": "W2"]))?.contains("not open any more") == true)
    }

    @Test func aWindowKeepsItsStorageAndAskingForTheOtherKindOpensAnother() async {
        let engine = FakeEngine()
        Self.agent(engine, ["t1": "W1", "t2": "W2"])
        await engine.call("browser_open", ["url": "https://a.test/"])
        let separate = await engine.call("browser_open", ["url": "https://b.test/", "isolate": true])
        #expect(resultValue(separate)["window"] as? String == "W2")
        #expect(engine.host.pageURL("t1") == "https://a.test/" && !engine.host.isIsolated("t1"))
        // Without the word it stays in the window it is in.
        #expect(resultValue(await engine.call("browser_open", ["url": "https://c.test/"]))["window"] as? String == "W2")
        #expect(engine.host.isIsolated("t2") && engine.host.pageURL("t2") == "https://c.test/")
    }

    @Test func aStillWaitingHandoverSaysToWaitForTheNotification() async {
        let engine = FakeEngine()
        Self.agent(engine, ["t1": "W1"])
        await engine.call("browser_open", ["url": "https://a.test/"])
        engine.host.handoverOutcome = "still-waiting"
        let asked = resultValue(await engine.call("browser_handover", ["prompt": "Sign in"]))
        #expect(asked["window"] as? String == "W1")
        #expect((asked["line"] as? String)?.contains("notifications_wait") == true)
        #expect(resultError(await engine.call("browser_read"))?.contains("notifications_wait") == true)
        let hoot = FakeEngine()
        await hoot.call("browser_open", ["url": "https://a.test/"])
        hoot.host.handoverOutcome = "still-waiting"
        #expect(resultValue(await hoot.call("browser_handover"))["line"] == nil)
    }

    @Test func aClickLandsAtThePointItNames() async {
        let engine = FakeEngine()
        await engine.call("browser_open", ["url": "https://a.test/"])
        // Inside the element: from its own top left (10, 20 on the page).
        let inside = await engine.call("browser_step", ["verb": "click", "selector": "#map", "x": 5, "y": 6])
        #expect(resultError(inside) == nil)
        #expect(engine.host.clicks.last == CGRect(x: 15, y: 26, width: 0, height: 0))
        // On the visible page, without a selector.
        #expect(resultError(await engine.call("browser_step", ["verb": "click", "x": 300, "y": 400])) == nil)
        #expect(engine.host.clicks.last == CGRect(x: 300, y: 400, width: 0, height: 0))
        #expect(resultError(await engine.call("browser_step", ["verb": "click", "selector": "#map", "x": 500, "y": 6]))?.contains("outside") == true)
        #expect(resultError(await engine.call("browser_step", ["verb": "click", "x": 3_000, "y": 6]))?.contains("not on the visible page") == true)
        #expect(resultError(await engine.call("browser_step", ["verb": "click", "x": 3]))?.contains("both x and y") == true)
        #expect(engine.host.clicks.count == 2)
        // This host has no native double click: the page-level one gets the same point.
        #expect(resultError(await engine.call("browser_step", ["verb": "dblclick", "x": 30, "y": 40])) == nil)
        let last = engine.host.scripts.last { $0.name == "domAction" }
        #expect((last?.args["at"] as? [String: Any])?["x"] as? Double == 30)
        // Without a point nothing changed: the whole element.
        await engine.call("browser_step", ["verb": "click", "selector": "#go"])
        #expect(engine.host.clicks.last == CGRect(x: 10, y: 20, width: 100, height: 40))
    }

    @Test func thePagesQuestionAndItsPopupAreTold() async {
        let engine = FakeEngine()
        Self.agent(engine, ["t1": "W1"])
        await engine.call("browser_open", ["url": "https://a.test/"])
        engine.host.pageNotes = [["kind": "popup", "message": "The page opened another window.", "site": "a.test", "answer": "opened, window W8", "window": "W8"]]
        let opened = resultValue(await engine.call("browser_step", ["verb": "click", "selector": "#go"]))
        #expect(opened["opened"] as? String == "W8")
        #expect(opened["status"] == nil)
        engine.host.pageNotes = [["kind": "confirm", "message": "Delete it?", "site": "a.test", "answer": BrowserPagePersonRule.agentAnswers]]
        let asked = resultValue(await engine.call("browser_step", ["verb": "click", "selector": "#go"]))
        #expect(asked["status"] as? String == "the page is asking")
        #expect((asked["line"] as? String)?.contains("\"Delete it?\"") == true)
        engine.host.pageNotes = [["kind": "confirm", "message": "This page asks you to confirm.", "site": "a.test", "answer": "waiting for the person"]]
        #expect(resultValue(await engine.call("browser_step", ["verb": "click", "selector": "#go"]))["status"] as? String == "waiting for the person")
    }

    @Test func theLastActionNeverHoldsWhatWasTyped() async {
        #expect(BrowserAgentWords.step("click", label: "Save") == "clicked Save")
        #expect(BrowserAgentWords.step("click", label: "") == "clicked on the page")
        #expect(BrowserAgentWords.step("press", label: "", key: "Enter") == "pressed Enter")
        #expect(BrowserAgentWords.step("press", label: "", key: "k") == "pressed a key")
        #expect(BrowserAgentWords.step("click", label: String(repeating: "a", count: 90)).count <= "clicked ".count + BrowserAgentWords.maxLabel + 1)
        #expect(BrowserAgentWords.page("state") == nil && BrowserAgentWords.page("dialogs") == nil)
        #expect(BrowserAgentWords.page("dialogs", answered: true) == "answered the page's question")
        #expect(BRDriveChip.line(agent: "Claude", action: "clicked Save") == "Claude clicked Save")
        #expect(BRDriveChip.line(agent: "Claude", action: "") == "Claude is driving")

        let engine = FakeEngine()
        await engine.call("browser_open", ["url": "https://a.test/"])
        #expect(resultSummary(await engine.call("browser_step", ["verb": "click", "selector": "#go"]))["action"] as? String == "clicked Save")
        // A text area made of a plain element is named by its own text: that is what was typed there.
        engine.host.probeAnswer["tag"] = "div"; engine.host.probeAnswer["editable"] = true; engine.host.probeAnswer["label"] = "my private words"
        let typed = await engine.call("browser_step", ["verb": "type", "selector": "#note", "value": "hello"])
        #expect(resultSummary(typed)["action"] as? String == "typed into a field")
    }

    @Test func whatWorksWithoutAnIsolatedWindow() {
        func refused(_ operation: String, _ fields: [NativeRPCValue.Field] = [], agent: Bool, here: Bool) -> Bool {
            BrowserAutomationPolicy.refusal(operation: operation, arguments: .object(fields), isolated: false, agentWindow: agent, thisMac: here) != nil
        }
        for operation in ["dialogs", "console", "emulate"] {
            #expect(!refused(operation, agent: true, here: false), "\(operation)")
            #expect(refused(operation, agent: false, here: true), "\(operation) on anyone else's window")
        }
        #expect(refused("emulate", [.init("locale", .string("de-DE"))], agent: true, here: true))
        for operation in ["evaluate", "requests", "storage"] {
            #expect(!refused(operation, agent: true, here: true), "\(operation)")
            #expect(refused(operation, agent: true, here: false), "\(operation) with his sign-ins")
            #expect(refused(operation, agent: false, here: true), "\(operation) on anyone else's window")
        }
        #expect(refused("route", agent: true, here: true))
        #expect(!refused("wait", [.init("for", .string("function"))], agent: true, here: true))
        #expect(refused("wait", [.init("for", .string("function"))], agent: true, here: false))
    }

    @Test func theWindowReadsEveryPageAnAIUses() {
        let now = DriveNow.of(["state": "agent", "tabId": "t1", "step": "", "url": "", "pages": [
            ["tabId": "t1", "agent": "Claude", "action": "clicked Save"], ["tabId": "", "agent": "x"], ["tabId": "t2", "agent": "", "action": "read the page"],
        ]] as [String: Any])
        #expect(now?.pages == [DrivePage(tabId: "t1", agent: "Claude", action: "clicked Save"), DrivePage(tabId: "t2", agent: "", action: "read the page")])
        #expect(DriveNow.of(["state": "idle"])?.pages == [])
    }
}
