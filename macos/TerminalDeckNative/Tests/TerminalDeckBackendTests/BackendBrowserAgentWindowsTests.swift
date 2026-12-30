import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// A page host for the real service and the real driver, without WebKit.
@MainActor
private final class AgentWindowsHost: BackendBrowserRuntime {
    var ownTabID: String?
    var urls: [String: String] = [:]
    var made = 0
    var waiting: [String: String] = [:]
    var outcome = "still-waiting"
    var asked: [(id: String, operation: String)] = []

    func bindings() async -> BrowserBindings { .init(windows: [:]) }
    func tabExists(_ id: String) -> Bool { urls[id] != nil }
    func createTab(url: URL, isolated: Bool) -> String { made += 1; urls["n\(made)"] = url.absoluteString; return "n\(made)" }
    func createProfileTab(url: URL, isolated: Bool, profileID: String) -> String { createTab(url: url, isolated: isolated) }
    func attach(_ id: String, to session: BrowserDriverSession) async -> String? { "B1" }
    func load(_ id: String, url: URL) { urls[id] = url.absoluteString }
    func isIsolated(_ id: String) -> Bool { false }
    func setIsolated(_ id: String, _ isolated: Bool) {}
    func settle(_ id: String, timeoutMs: Int) async -> Bool { true }
    func pageURL(_ id: String) -> String { urls[id] ?? "" }
    func title(_ id: String) -> String { "Title " + id }
    func displayTitle(_ id: String) -> String { "Title " + id }
    func evaluate(_ id: String, _ script: String) async throws -> Any? {
        ["url": pageURL(id), "title": "T", "text": "hello", "textTruncated": false, "elements": [], "matched": 0, "truncated": false,
         "found": true, "visible": true, "enabled": true, "hit": true, "secret": false, "label": "Save", "tag": "BUTTON", "ok": true,
         "rect": ["x": 10, "y": 10, "width": 100, "height": 20], "viewport": ["width": 1024, "height": 768]] as [String: Any]
    }
    func readyForInput(_ id: String) async -> Bool { true }
    func click(_ id: String, cssRect: CGRect) -> Bool { true }
    func focusForTyping(_ id: String) -> Bool { true }
    func type(_ id: String, plan: BrowserTypingPlan) -> Bool { true }
    func press(_ id: String, key: BrowserKeySpec) -> Bool { true }
    func screenshot(_ id: String) async throws -> (path: String, width: Int, height: Int, masked: Int) { ("/tmp/x.png", 1, 1, 0) }
    func handoverPrompt(_ id: String) -> String? { waiting[id] }
    func handoverTabs() -> [String] { waiting.keys.sorted() }
    func otherHandover(than id: String) -> String? { waiting.keys.first { $0 != id }.map(displayTitle) }
    func handOver(_ id: String, prompt: String, windowMs: Int) async -> String { waiting[id] = prompt; return outcome }
    func closeTab(_ id: String) { urls[id] = nil }
    func unbind(_ id: String) {}
    func now() -> Double { 0 }
    func pause(ms: Int) async {}
    func pageState(_ tabID: String) throws -> NativeRPCValue {
        .object([.init("id", .string(tabID)), .init("url", .string(pageURL(tabID))), .init("profileId", .string("default"))])
    }
    func pageCommand(_ tabID: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        asked.append((tabID, operation)); return .object([.init("url", .string(pageURL(tabID)))])
    }
    func frameCommand(_ tabID: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        .object([.init("url", .string("https://other.test/frame"))])
    }
    func dataCommand(_ operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue { .null }
    func revealScreenshot(_ path: String) throws {}
}

private actor AgentWindowsNews {
    private(set) var told: [(key: String, event: NativeRPCValue)] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func add(_ key: String, _ event: NativeRPCValue) { told.append((key, event)); waiters.forEach { $0.resume() }; waiters = [] }
    func first() async -> (key: String, event: NativeRPCValue) {
        if told.isEmpty { await withCheckedContinuation { waiters.append($0) } }
        return told[0]
    }
}

@Suite("Browser windows of a connected agent: the service")
@MainActor
struct BackendBrowserAgentWindowsTests {
    @MainActor private final class Rig {
        let host = AgentWindowsHost(), bindings = BackendBrowserBindings()
        let service: BackendBrowserService
        init() {
            service = BackendBrowserService(runtime: host, bindings: bindings, resolve: { context in
                let id = context.ownerID
                return id == "hoot" ? .init(ownerID: id, managesWindows: true)
                    : .init(ownerID: id, managesWindows: true, keyID: id, agentName: id == "A" ? "Claude" : "Duet")
            }, resolveSession: { .init(sessionId: $0, machineId: "") }, resolveProfile: { _, _ in .init(id: "default", name: "Default", partition: "persist:default") },
                resolveCreationProfile: { _, _ in .init(id: "default", name: "Default", partition: "persist:default") },
                authorize: { _ in }, publish: { _, _, _ in }, reportEventFailure: { _ in })
        }
        func rpc(_ who: String) -> NativeRPCContext { .init(caller: .internalEngine, ownerID: who) }
        func call(_ who: String, _ verb: BrowserDriverVerb, _ fields: [NativeRPCValue.Field] = []) async throws -> NativeRPCValue {
            try await service.drive(rpc(who), verb: verb, arguments: .object(fields))
        }
        func open(_ who: String, _ url: String, new: Bool = false) async throws -> String {
            try await call(who, .open, [.init("url", .string(url)), .init("newWindow", .bool(new))])["window"].string ?? ""
        }
        func page(_ who: String, _ operation: String, _ fields: [NativeRPCValue.Field] = [], frame: Bool = false) async throws -> NativeRPCValue {
            try await service.page(rpc(who), operation: operation, arguments: .object(fields), frame: frame, agentTool: !frame)
        }
        /// A tab the person opened himself.
        func his(_ id: String) -> String {
            host.urls[id] = "https://bank.test/"
            bindings.observe(.init(tabID: id, viewID: id, url: "https://bank.test/", title: "Bank"))
            return bindings.displayName(id) ?? ""
        }
    }
    private static func refusal(_ body: () async throws -> Void) async -> String {
        do { try await body(); return "" } catch { return (error as? NativeRPCError)?.message ?? error.localizedDescription }
    }

    @Test func twoAgentsAndHootNeverShareAWindow() async throws {
        let rig = Rig(), bank = rig.his("bank")
        let a = try await rig.open("A", "http://localhost:3000/"), b = try await rig.open("B", "https://b.test/")
        let hoot = try await rig.call("hoot", .open, [.init("url", .string("https://hoot.test/"))])
        #expect(!a.isEmpty && !b.isEmpty && a != b)
        #expect(hoot["window"].isNullish, "Hoot's answer is as before")
        #expect(rig.host.urls.count == 4)
        #expect(try await rig.call("A", .read)["window"].string == a)
        #expect(try await rig.call("A", .read)["url"].string == "http://localhost:3000/")
        for name in [b, bank] {
            let window = [NativeRPCValue.Field("window", .string(name))]
            #expect(await Self.refusal { _ = try await rig.call("A", .read, window) }.contains("no window called \(name)"))
            #expect(await Self.refusal { _ = try await rig.call("A", .close, window) }.contains("no window called \(name)"))
            #expect(await Self.refusal { _ = try await rig.page("A", "reload", window) }.contains("no window called \(name)"))
        }
        // The same address again loads the same window; newWindow makes another and leaves the first one the unnamed one.
        #expect(try await rig.open("A", "http://localhost:3001/") == a)
        let second = try await rig.open("A", "https://a2.test/", new: true)
        #expect(second != a)
        #expect(try await rig.call("A", .read)["window"].string == a)
        #expect(try await rig.call("A", .step, [.init("verb", .string("click")), .init("selector", .string("#go")), .init("window", .string(second))])["window"].string == second)
        #expect(try await rig.page("A", "reload", [.init("window", .string(second))])["window"].string == second)
        // It closes its own; Hoot still cannot close its unnamed one.
        #expect(try await rig.call("A", .close)["closed"].string == a)
        #expect(await Self.refusal { _ = try await rig.call("A", .read) }.contains(second))
        #expect(await Self.refusal { _ = try await rig.call("hoot", .close) }.contains("closed by the person"))
        #expect(rig.host.urls["bank"] != nil)
    }

    @Test func aPopupBelongsToTheAgentAndAWindowAttachedToASessionCanBeNamed() async throws {
        let rig = Rig()
        let a = try await rig.open("A", "https://a.test/")
        let opener = try #require(rig.bindings.named(a)?.tabID)
        let popup = rig.his("popup")
        #expect(rig.bindings.agents.adopt("popup", from: opener))
        #expect(try await rig.call("A", .read, [.init("window", .string(popup))])["window"].string == popup)
        #expect(await Self.refusal { _ = try await rig.call("B", .read, [.init("window", .string(popup))]) }.contains("no window called"))
        let bank = rig.his("bank")
        #expect(!rig.bindings.agents.adopt("other", from: "bank"), "a pop-up of his own page is his")
        _ = try rig.bindings.attach("bank", to: .init(sessionId: "s1", machineId: ""))
        #expect(try await rig.call("A", .read, [.init("window", .string(bank))])["window"].string == bank)
    }

    @Test func hisDoneStopOrClosingReachesTheKeyOnce() async throws {
        for (outcome, said) in [("resumed", "done"), ("stopped", "stopped"), ("drive-ended", "closed")] {
            let rig = Rig(), news = AgentWindowsNews()
            rig.service.news = { await news.add($0, $1) }
            let a = try await rig.open("A", "https://a.test/"), tab = try #require(rig.bindings.named(a)?.tabID)
            _ = try await rig.open("A", "https://a2.test/", new: true)
            let other = try await rig.open("B", "https://b.test/")
            let waiting = try await rig.call("A", .handover, [.init("prompt", .string("Sign in"))])
            #expect(waiting["reason"].string == "still-waiting" && waiting["window"].string == a)
            #expect(waiting["line"].string?.contains("notifications_wait") == true)
            // One waiting page per agent; another agent's is not in the way.
            #expect(try await rig.call("B", .handover, [.init("prompt", .string("Sign in"))])["window"].string == other)
            // Nobody waits on the call any more: the person answers now.
            rig.host.waiting[tab] = nil
            if outcome == "drive-ended" { rig.host.urls[tab] = nil; rig.bindings.closed(tab) }
            rig.service.handoverEnded(tab, outcome: outcome)
            rig.service.handoverEnded(tab, outcome: outcome)
            let told = await news.first()
            #expect(told.key == "A")
            #expect(told.event["type"].string == "browser.handover" && told.event["window"].string == a && told.event["outcome"].string == said)
            #expect(BackendDeckKeyNews.valid(told.event) && told.event["id"].string != nil && told.event["at"].number != nil)
            for _ in 0..<20 { await Task.yield() }
            #expect(await news.told.count == 1)
            #expect((rig.bindings.agents.holder(of: tab) == nil) == (outcome != "resumed"), "Stop and closing take the page back")
        }
    }

    @Test func thePagesOwnQuestionConsoleAndScriptsPerWindow() async throws {
        let rig = Rig(), bank = rig.his("bank")
        let local = try await rig.open("A", "http://localhost:3000/"), site = try await rig.open("A", "https://shop.test/", new: true)
        func on(_ name: String, _ more: [NativeRPCValue.Field] = []) -> [NativeRPCValue.Field] { [.init("window", .string(name))] + more }
        for name in [local, site] {
            _ = try await rig.page("A", "dialogs", on(name, [.init("policy", .string("accept"))]))
            _ = try await rig.page("A", "console", on(name))
            _ = try await rig.page("A", "emulate", on(name, [.init("colorScheme", .string("dark"))]))
        }
        for operation in ["evaluate", "requests", "storage"] {
            _ = try await rig.page("A", operation, on(local, [.init("script", .string("1"))]))
            #expect(await Self.refusal { _ = try await rig.page("A", operation, on(site, [.init("script", .string("1"))])) }.contains("isolate: true"))
        }
        // A frame of another site inside this Mac's page keeps the other site's rule.
        #expect(await Self.refusal { _ = try await rig.page("A", "evaluate", on(local, [.init("script", .string("1"))]), frame: true) }.contains("isolate: true"))
        // Hoot's windows and the person's tabs are as before.
        _ = try await rig.call("hoot", .open, [.init("url", .string("http://localhost:4000/"))])
        #expect(await !Self.refusal { _ = try await rig.page("hoot", "console") }.isEmpty)
        #expect(await !Self.refusal { _ = try await rig.page("hoot", "console", on(bank)) }.isEmpty)
        #expect(BackendBrowserOrigin.isThisMac("http://app.localhost:3000/") && BackendBrowserOrigin.isThisMac("http://127.0.0.1/") && BackendBrowserOrigin.isThisMac("http://[::1]:8080/"))
        #expect(!BackendBrowserOrigin.isThisMac("http://192.168.1.4/") && !BackendBrowserOrigin.isThisMac("https://localhost.evil.test/") && !BackendBrowserOrigin.isThisMac("http://127.0.0.1.evil.test/"))
    }

    @Test func theWindowHearsWhoUsesAPageAndItsLastAction() async throws {
        let rig = Rig()
        let a = try await rig.open("A", "https://a.test/"), tab = try #require(rig.bindings.named(a)?.tabID)
        _ = try await rig.call("hoot", .open, [.init("url", .string("https://hoot.test/"))])
        func pages() -> [DrivePage] { DriveNow.of(rig.service.showingStatusValue().foundation)?.pages ?? [] }
        #expect(pages().first { $0.tabId == tab } == DrivePage(tabId: tab, agent: "Claude", action: "opened the page"))
        _ = try await rig.call("A", .step, [.init("verb", .string("click")), .init("selector", .string("#go"))])
        #expect(pages().first { $0.tabId == tab }?.action == "clicked Save")
        #expect(pages().contains { $0.agent == "Hoot" })
        #expect(rig.service.agentHolds(tab))
        rig.bindings.release(tab)
        #expect(!pages().contains { $0.tabId == tab })
        #expect(!rig.service.agentHolds(tab))
    }

    @Test func theNewsSurvivesARestartInTheQueue() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-key-news-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings: BackendDeckCoreEventsHub.Settings = { _ in BackendDeckCoreEventsSupport.object([("mode", .string("wait")), ("url", .null), ("secret", .null)]) }
        let event = BackendBrowserHandoverNews.event(window: "W7", outcome: "resumed")
        let first = BackendDeckCoreEventsHub(directory: folder, settings: settings)
        #expect(await first.enqueue(keyId: "A", event: event))
        await first.awaitIdle(); await first.stop()
        let second = BackendDeckCoreEventsHub(directory: folder, settings: settings)
        await second.load()
        #expect(await second.list(keyId: "A").first?["window"].string == "W7")
        #expect(BackendDeckCoreEventsChannelBridge.content(event).contains("W7"))
        await second.stop()
    }
}
