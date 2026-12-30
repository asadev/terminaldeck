import AppKit
import ImageIO
import WebKit
import TerminalDeckNativeCore
import TerminalDeckBackend

/// Created explicitly by app composition after it supplies its live tab owner.
/// Init does not resolve singletons, read saved data or launch any services.
@MainActor
final class NativeSafariRuntime: NSObject, BackendBrowserRuntime, WKScriptMessageHandler {
    let tabs: NativeBrowserTabs
    let map: BackendBrowserBindings
    let dataRoot: URL
    let userScreenshotDirectory: URL
    let publish: @MainActor (String, NativeRPCValue) -> Void
    private let browserData: @MainActor (String, [String: Any]) async throws -> Any
    private let authorizePopup: @MainActor (String, URL?, Bool) throws -> Void
    var ownTabID: String?
    var eventNumber = 0
    private var installed: [String: ObjectIdentifier] = [:]
    private var controllers: [ObjectIdentifier: NativeSafariWeakController] = [:]
    private struct Frame { let info: WKFrameInfo; let webView: ObjectIdentifier; let document: String; let url: String }
    private var frames: [String: [String: Frame]] = [:]
    private var savedScreenshots: Set<String> = []
    private var popupOpeners: [String: String] = [:]
    private var transientPopups: Set<String> = []
    private var handoverCalls: [String: NativeSafariHandoverOutcome] = [:]
    private let handlerName = "tdNativeSafariFrame"
    /// S4: the in-page picker (hover, click capture, Esc) in its own content world. One per runtime.
    private var inspectingTabs: Set<String> = []
    private lazy var guest: BackendS4BrowserGuestBridge = makeGuest()
    init(tabs: NativeBrowserTabs, bindings: BackendBrowserBindings, dataRoot: URL, screenshotDirectory: URL,
         browserData: @escaping @MainActor (String, [String: Any]) async throws -> Any,
         authorizePopup: @escaping @MainActor (String, URL?, Bool) throws -> Void,
         publish: @escaping @MainActor (String, NativeRPCValue) -> Void) {
        self.tabs = tabs; map = bindings; self.dataRoot = dataRoot.standardizedFileURL
        userScreenshotDirectory = screenshotDirectory.standardizedFileURL; self.publish = publish
        self.browserData = browserData
        self.authorizePopup = authorizePopup
        super.init()
        tabs.agentHolds = { [weak bindings] in bindings?.agents.holder(of: $0) != nil }
    }
    /// Call for each existing/created/replaced WKWebView before its first load.
    /// Reusing a profile creates no new store: the existing tabs owner wins.
    func attachPage(_ id: String) throws {
        let tab = try requireTab(id); tab.ensurePage()
        guard let view = tab.webView else { throw refusal("This tab has no WebKit page.") }
        let identity = ObjectIdentifier(view)
        guard installed[id] != identity else { return }
        installed[id] = identity; frames[id] = [:]
        prepareConfiguration(view.configuration)
        // Existing documents register their top frame now; existing child frames
        // register on next navigation. No guessed cross-origin frame handles.
        view.evaluateJavaScript(Self.frameRegistration, in: nil, in: .defaultClient, completionHandler: nil)
        note(tab)
    }
    /// Must be called before constructing a normal, restored or popup page.
    /// Popup configurations can share their opener's user-content controller.
    func prepareConfiguration(_ configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        let key = ObjectIdentifier(controller)
        guard controllers[key]?.value !== controller else { return }
        controllers[key] = NativeSafariWeakController(controller)
        controller.add(NativeSafariWeakFrameHandler(self), contentWorld: .defaultClient, name: handlerName)
        controller.addUserScript(WKUserScript(source: Self.frameRegistration, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: false, in: .defaultClient))
        guest.install(into: configuration)
        // Console messages and page errors from this machine's and the local network's pages
        // (a developer's own app); other sites only when an agent asks (browser_page console).
        controller.addUserScript(WKUserScript(source: BrowserPageHooks.console(auto: true), injectionTime: .atDocumentStart,
                                             forMainFrameOnly: true, in: .page))
    }
    /// Call from WKUIDelegate using its real supplied configuration and action.
    /// Returning the actual child WKWebView retains window.opener/postMessage;
    /// opening a second independent tab at the URL would break OAuth completion.
    func adoptPopup(configuration: WKWebViewConfiguration, openerID: String, requestedURL: URL?, transientSignIn: Bool) throws -> WKWebView {
        let opener = try requireTab(openerID), openerView = try requireView(openerID)
        guard configuration.websiteDataStore === openerView.configuration.websiteDataStore else { throw refusal("The popup did not retain its opener's exact website store.") }
        if let requestedURL { _ = try BrowserStepRules.openableURL(requestedURL.absoluteString) }
        try authorizePopup(openerID, requestedURL, transientSignIn)
        prepareConfiguration(configuration)
        guard let view = tabs.adoptWindowRequest(configuration: configuration, from: opener),
              let child = tabs.tabs.first(where: { $0.webView === view }) else { throw refusal("The popup did not create a live browser tab.") }
        popupOpeners[child.id] = openerID
        if transientSignIn { transientPopups.insert(child.id) }
        do {
            try attachPage(child.id)
            if !transientSignIn, let session = map.owner(of: openerID) { _ = try map.attach(child.id, to: session) }
            // Only what the agent's own action opened; a window from the person's click in this page is his.
            if opener.agentActedLast, map.agents.adopt(child.id, from: openerID), let name = map.displayName(child.id) {
                opener.automation.noteForTool(.init(kind: "popup", message: "The page opened another window.", site: requestedURL?.host() ?? "",
                    answer: "opened, window \(name)", by: "built-in browser", at: Date(), window: name))
            }
            return view
        } catch { closeTab(child.id); throw error }
    }
    func isTransientPopup(_ id: String) -> Bool { transientPopups.contains(id) }
    func detachedPage(_ id: String) {
        for child in popupOpeners.filter({ $0.value == id }).map(\.key) { closeTab(child) }
        popupOpeners[id] = nil; transientPopups.remove(id); inspectingTabs.remove(id)
        unpark(id)
        installed[id] = nil; frames[id] = nil; map.closed(id)
    }
    func shutdown() {
        for holder in controllers.values {
            holder.value?.removeScriptMessageHandler(forName: handlerName, contentWorld: .defaultClient)
            holder.value?.removeAllScriptMessageHandlers(from: BackendS4BrowserGuestBridge.world)
        }
        inspectingTabs.removeAll()
        controllers.removeAll(); installed.removeAll(); frames.removeAll(); popupOpeners.removeAll(); transientPopups.removeAll(); ownTabID = nil
    }
    func navigationStarted(_ id: String) {
        frames[id] = [:]
        // The new document's picker starts off; the tab says so instead of claiming a picker that is gone.
        if inspectingTabs.remove(id) != nil, let state = try? pageState(id) { publish("browser:state", state) }
    }
    func note(_ tab: NativeBrowserTab) {
        guard handoverPrompt(tab.id) == nil else { return }
        map.observe(.init(tabID: tab.id, viewID: tab.id, url: pageURL(tab.id), title: tab.title,
                          visible: tab.pageInWindow, width: Double(tab.webView?.bounds.width ?? 0)))
        if let state = try? pageState(tab.id) { publish("browser:state", state) }
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == handlerName, let view = message.webView,
              let tab = tabs.tabs.first(where: { $0.webView === view }), installed[tab.id] == ObjectIdentifier(view),
              let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        if kind == "frame", let document = body["document"] as? String, document.count <= 80,
           let url = body["url"] as? String, BackendBrowserOrigin.exact(url) != nil {
            if message.frameInfo.isMainFrame {
                // A new top document invalidates every handle from the old page.
                let old = frames[tab.id]?.values.first { $0.info.isMainFrame }?.document
                if let old, old != document { frames[tab.id] = [:] }
            }
            let id = message.frameInfo.isMainFrame ? "main" : document
            frames[tab.id, default: [:]][id] = Frame(info: message.frameInfo, webView: ObjectIdentifier(view), document: document, url: url)
        }
        // Element picks arrive only through the S4 guest bridge (its own world, TS browser-tab.ts checks).
    }
    func bindings() async -> BrowserBindings { BrowserBindings() }
    func tabExists(_ id: String) -> Bool { tabs.tab(id) != nil }
    func createTab(url: URL, isolated: Bool) -> String {
        createProfileTab(url: url, isolated: isolated, profileID: tabs.activeProfileID)
    }
    func createProfileTab(url: URL, isolated: Bool, profileID: String) -> String {
        let configuration = tabs.makeConfiguration(profile: profileID, isolated: isolated)
        prepareConfiguration(configuration)
        let tab = tabs.create(url: url, isolated: isolated, profile: profileID, show: false, configuration: configuration, toolOpened: true)
        drove(tab.id)
        do { try attachPage(tab.id) } catch { publish("browser:error", .string(error.localizedDescription)) }
        return tab.id
    }
    func attach(_ id: String, to session: BrowserDriverSession) async -> String? { try? map.attach(id, to: session).name }
    func load(_ id: String, url: URL) { drove(id); navigationStarted(id); tabs.tab(id)?.load(url) }
    /// MAC-NEXT-15b: a tool's input or navigation on this page (never a read, a screenshot or a state query): what the
    /// page asks next is answered for the tool, never put in front of the person (BrowserPagePersonRule).
    func drove(_ id: String) { tabs.tab(id)?.automation.toolTouched() }
    /// MAC-NEXT-15c: a browser_step is input, so the page is driven from its start (BrowserDriverHost.toolStepStarts).
    func toolStepStarts(_ id: String) { drove(id) }
    func isIsolated(_ id: String) -> Bool { tabs.tab(id)?.isolated ?? false }
    func setIsolated(_ id: String, _ isolated: Bool) {
        guard let tab = tabs.tab(id) else { return }
        tab.switchStore(profile: tab.profile, isolated: isolated)
        do { try attachPage(id) } catch { publish("browser:error", .string(error.localizedDescription)) }
    }
    func settle(_ id: String, timeoutMs: Int) async -> Bool {
        guard let tab = tabs.tab(id) else { return false }; tab.ensurePage()
        parkForTool(id)
        let ready = await tab.settle(timeout: .milliseconds(max(0, timeoutMs)))
        return ready && tabs.tab(id) === tab && tab.pageRequests.waitingReason == nil
    }
    func pageURL(_ id: String) -> String { (tabs.tab(id)?.webView?.url ?? tabs.tab(id)?.url)?.absoluteString ?? "" }
    func title(_ id: String) -> String { tabs.tab(id)?.title ?? "" }
    func displayTitle(_ id: String) -> String { tabs.tab(id)?.displayTitle ?? "" }
    func evaluate(_ id: String, _ script: String) async throws -> Any? {
        try Task.checkCancellation()
        guard let name = BrowserDriverScripts.name(of: script) else { throw refusal("The browser driver only runs its own bounded scripts.") }
        let view = try requireView(id)
        parkForTool(id)
        try requireBackgroundRendering(id)
        if BrowserPagePersonRule.actingScripts.contains(name) { drove(id) }
        // Browser 27: a page replaced mid-call (or stuck behind a dialog) never holds the tool forever.
        let value = try await pageOperation(view, timeoutMs: 30_000) {
            NativeBrowserUnchecked(try await view.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient))
        }.value
        try Task.checkCancellation(); return value
    }
    /// A tool's page, ready for real input where it is (Asad, 31 Oct and 13 Nov: "use everything in the
    /// background"): its page is made and, when the person is not showing it, parked in an off-screen window that is
    /// never key. The tab is never selected and nothing comes forward. True once the page is in a window.
    func readyForInput(_ id: String) async -> Bool {
        guard let tab = tabs.tab(id) else { return false }
        tab.ensurePage()
        parkForTool(id)
        return !Task.isCancelled && tabs.tab(id) === tab && tab.webView?.window != nil
    }
    /// The person's own menu choice only (BackendBrowserRuntime.showForPerson).
    func showForPerson(_ id: String) async -> Bool { await tabs.showForPerson(id) } // person-ok: the Session menu's new window
    func handoverOpened(_ id: String) -> Bool { tabs.tab(id)?.handoverOpened ?? false }
    /// MAC-NEXT-15: what the page asked while this tool drove it (BrowserDriverHost.takePageNotes).
    func takePageNotes(_ id: String) -> [[String: Any]] {
        (tabs.tab(id)?.automation.takeToolNotes() ?? []).map { note -> [String: Any] in
            var row: [String: Any] = ["kind": note.kind, "message": note.message, "site": note.site, "answer": note.answer]
            if let window = note.window { row["window"] = window }
            return row
        } + (tabs.tab(id)?.pageRequests.toolNotes() ?? [])
    }
    func screen(_ id: String) -> (WKWebView, NSWindow)? {
        guard !Task.isCancelled, let view = tabs.tab(id)?.webView, let window = view.window,
              tabs.tab(id)?.handoverPrompt == nil else { return nil }
        guard tabs.tab(id)?.pageRequests.waitingReason == nil else { return nil }
        return (view, window)
    }
    func click(_ id: String, cssRect: CGRect) -> Bool {
        guard let (view, window) = screen(id) else { return false }
        drove(id)
        let point = BrowserInputGeometry.viewPoint(cssRect: cssRect, pageZoom: view.pageZoom,
            magnification: view.magnification, viewHeight: view.bounds.height, flipped: view.isFlipped)
        let location = view.convert(point, to: nil)
        for kind in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            eventNumber += 1
            guard let event = NSEvent.mouseEvent(with: kind, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: eventNumber, clickCount: kind == .mouseMoved ? 0 : 1, pressure: kind == .leftMouseDown ? 1 : 0) else { return false }
            switch kind { case .mouseMoved: view.mouseMoved(with: event); case .leftMouseDown: view.mouseDown(with: event); default: view.mouseUp(with: event) }
        }
        return true
    }
    /// MAC-NEXT-14 (Asad, 14 Nov 00:59: an AI typing `#f5d76e` into a website showed up in HIS session's prompt).
    /// An AI's keys never become AppKit key events. WebKit hands every key event its page does not take (no field
    /// focused, the field blurred itself, the page lost focus when the keyboard was given back) to
    /// `NSApp.sendEvent` again, a moment later, and AppKit gives a key event to the KEY window's first responder: his
    /// terminal or text field. And a page could only take real keys as its window's first responder, which in his own
    /// window is his keyboard. So `type` and `press` answer false here, always, and the driver types at page level
    /// (BrowserDriverScripts.scriptedInput: the editing commands a real keyboard uses, with key events around them):
    /// nothing leaves the page's own process, no first responder changes, and there is nothing to deliver late.
    func focusForTyping(_ id: String) -> Bool { false }
    func type(_ id: String, plan: BrowserTypingPlan) -> Bool { false }
    func press(_ id: String, key: BrowserKeySpec) -> Bool { false }
    func pageState(_ id: String) throws -> NativeRPCValue {
        let tab = try requireTab(id)
        return .object([.init("id", .string(id)), .init("url", .string(pageURL(id))), .init("title", .string(tab.title)),
            .init("loading", .bool(tab.isLoading)), .init("canGoBack", .bool(tab.canGoBack)), .init("canGoForward", .bool(tab.canGoForward)),
            .init("zoom", .number(tab.webView.map { Double($0.pageZoom) } ?? tab.zoom)), .init("error", tab.failure.map { .string($0.message) } ?? .null),
            .init("profileId", .string(tab.profile)), .init("isolated", .bool(tab.isolated)), .init("recording", .bool(tab.recording)),
            .init("personRequest", tab.pageRequests.line.map { .string($0) } ?? .null), .init("waitingForPerson", .bool(tab.pageRequests.waitingReason != nil)),
            .init("popup", .bool(popupOpeners[id] != nil)), .init("transientSignIn", .bool(transientPopups.contains(id))),
            .init("inspecting", .bool(inspectingTabs.contains(id))), .init("selected", .bool(tabs.selectedID == id))])
    }
    func pageCommand(_ id: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        let tab = try requireTab(id)
        if ["state", "dialogs", "stop", "close"].contains(operation) {
            return try await performPageCommand(id, operation: operation, arguments: arguments)
        }
        return try await tab.pageRequests.perform(timeoutMs: 30_000) { try await self.performPageCommand(id, operation: operation, arguments: arguments) }
    }
    private func performPageCommand(_ id: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        try Task.checkCancellation(); let tab = try requireTab(id)
        if operation == "close" { closeTab(id); return .null }
        let view = try requireView(id)
        parkForTool(id)
        if !["state", "dialogs", "stop", "close"].contains(operation), let reason = tab.pageRequests.waitingReason { throw refusal(reason) }
        switch operation {
        case "state": return try pageState(id)
        case "navigate": load(id, url: try BrowserStepRules.openableURL(try arguments["url"].requireString("url", nonempty: true)))
        case "back": drove(id); navigationStarted(id); tab.goBack()
        case "forward": drove(id); navigationStarted(id); tab.goForward()
        case "reload": drove(id); navigationStarted(id); tab.reload()
        case "stop": tab.stop()
        case "show": guard await readyForInput(id) else { throw refusal("This page could not be made ready.") } // in the background: never selected for the person
        case "zoom":
            if arguments["factor"].isNullish { return .number(view.pageZoom) }
            guard let factor = arguments["factor"].number, (0.25...3).contains(factor) else { throw refusal("Zoom must be between 0.25 and 3.") }
            tab.setZoom(factor)
        case "find":
            let config = WKFindConfiguration(); config.backwards = arguments["backwards"].bool ?? (arguments["forward"].bool == false)
            config.caseSensitive = arguments["matchCase"].bool ?? false; config.wraps = true
            let text = try arguments["text"].requireString("text")
            if text.isEmpty { tab.clearFind(); return .object([.init("matchFound", .bool(false))]) }
            let found = await withCheckedContinuation { continuation in view.find(text, configuration: config) { continuation.resume(returning: $0.matchFound) } }
            return .object([.init("matchFound", .bool(found))])
        case "findstop": tab.clearFind()
        case "print": guard view.window != nil else { throw refusal("Bring this page on screen to print it.") }; tab.printPage() // person-ok: his toolbar's Print (browser-view:print from the app)
        case "print-file":
            // MAC-NEXT-15b: a tool's print never opens the print sheet on his window; the page becomes a PDF file.
            guard handoverPrompt(id) == nil else { throw refusal("The person has this page.") }
            // WebKit's own callback form (its async overlay failed on a page in a plain window in tests).
            let made: Result<Data, Error> = await withCheckedContinuation { done in
                view.createPDF(configuration: WKPDFConfiguration()) { done.resume(returning: $0) }
            }
            let pdf = try made.get()
            let file = try savePNG(pdf, folder: RNMHootPaths(dataRoot: dataRoot).screenshots, prefix: "print", ext: "pdf")
            return .object([.init("path", .string(file.path)), .init("bytes", .number(Double(pdf.count))), .init("url", .string(pageURL(id))),
                .init("note", .string(BrowserPagePersonRule.printNote))])
        case "devtools": throw refusal("WebKit has no public API to open Web Inspector. Use Safari's Develop menu or the page's Inspect Element menu.")
        case "useragent": tab.setUserAgent(arguments["userAgent"].string ?? arguments["ua"].string)
        case "inspect":
            let on = (arguments["on"].bool ?? arguments["enabled"].bool ?? false) && tab.handoverPrompt == nil
            if on { inspectingTabs.insert(id) } else { inspectingTabs.remove(id) }
            await guest.setInspecting(view, on)
            publish("browser:state", try pageState(id))
        case "record": if tab.recording != (arguments["on"].bool ?? true) { tab.toggleRecording() }
        case "recordclear": tab.clearRecording()
        case "resume": tab.endHandover(arguments["carryOn"].bool == true ? "resumed" : "stopped"); map.changed?(); return .null
        case "recording": return .object([.init("recording", .bool(tab.recording)), .init("steps", .array(tab.steps.map { step in
            .object([.init("kind", .string(step.kind.rawValue)), .init("selector", .string(step.selector)), .init("label", .string(step.label)),
                .init("tag", .string(step.tag)), .init("value", .string(step.redacted ? "" : step.value)), .init("redacted", .bool(step.redacted)),
                .init("key", .string(step.key)), .init("checked", .bool(step.checked)), .init("url", .string(step.url)), .init("at", .number(step.at))])
        }))])
        case "scroll":
            let x = arguments["x"].number ?? 0, y = arguments["y"].number ?? 0
            guard abs(x) <= 100_000, abs(y) <= 100_000 else { throw refusal("Scroll distance is too large.") }
            _ = try await view.callAsyncJavaScript("window.scrollBy(x,y); return {x:window.scrollX,y:window.scrollY};", arguments: ["x": x, "y": y], in: nil, contentWorld: .defaultClient)
        case "extract": return try await NativeSafariRecipeScripts.run(view, recipe: arguments["recipe"], limit: min(2_000, max(1, Int(arguments["limit"].number ?? 200))))
        case "pick":
            guard let x = arguments["x"].number, let y = arguments["y"].number, x.isFinite, y.isFinite else {
                throw refusal("Picking needs a finite document CSS point.")
            }
            guard handoverPrompt(id) == nil else { throw refusal("The person has this page right now.") }
            let epoch = tab.documentEpoch
            let picked = try await NativeCompositionBrowserPicking.run(view, x: x, y: y, up: arguments["up"].number ?? 0)
            try Task.checkCancellation()
            guard tabs.tab(id)?.webView === view, tab.documentEpoch == epoch, handoverPrompt(id) == nil else {
                throw refusal("This picking document or its current baton changed.")
            }
            let selector = BrowserLine.sanitize(picked["selector"].string ?? "", max: 400)
            let tag = BrowserLine.sanitize(picked["tag"].string ?? "", max: 40)
            let label = BrowserLine.sanitize(picked["label"].string ?? "", max: 150)
            let url = pageURL(id)
            return picked.setting("attributes", .object([])).setting("url", .string(url))
                .setting("context", .string(BrowserLine.sanitize("Browser element on \(url): \(selector) (\(tag)) \(label)", max: 1_200)))
                .setting("pageImage", .string(""))
        case "screenshot-marked":
            let raw: Data?
            if case .bytes(let data) = arguments["png"] { raw = data }
            else if let encoded = arguments["png"].string, encoded.hasPrefix("data:image/png;base64,") { raw = Data(base64Encoded: String(encoded.dropFirst(22))) }
            else { raw = nil }
            guard let raw, raw.count <= 32 * 1024 * 1024, raw.starts(with: [137,80,78,71,13,10,26,10]),
                  let source = CGImageSourceCreateWithData(raw as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) == 1,
                  let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = metadata[kCGImagePropertyPixelWidth] as? Int, let height = metadata[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, width <= 16_384, height <= 16_384, width * height <= 64 * 1024 * 1024 else {
                throw refusal("The drawing is not a bounded PNG image. Nothing was saved.")
            }
            let file = try savePNG(raw, folder: userScreenshotDirectory, prefix: "marked")
            return .object([.init("path", .string(file.path)), .init("width", .number(Double(width))), .init("height", .number(Double(height))), .init("url", .string(pageURL(id)))])
        case "screenshot", "snapshot":
            let shot = try await screenshot(id)
            return .object([.init("path", .string(shot.path)), .init("width", .number(Double(shot.width))), .init("height", .number(Double(shot.height))), .init("masked", .number(Double(shot.masked)))])
        case "user-screenshot":
            let shot = try await privacySnapshotPNG(id)
            let file = try savePNG(shot.bytes, folder: userScreenshotDirectory, prefix: "page")
            // A full capture already succeeded. Source captureBrowserView keeps
            // that receipt even when its independent thumbnail encode fails.
            let preview = try? resizedPNG(shot.bytes, maximumWidth: 1_200)
            return .object([.init("path", .string(file.path)), .init("width", .number(Double(shot.width))), .init("height", .number(Double(shot.height))),
                .init("preview", .string(preview.map { "data:image/png;base64," + $0.bytes.base64EncodedString() } ?? ""))])
        case "frame":
            let shot = try await privacySnapshotPNG(id), small = try resizedPNG(shot.bytes, maximumWidth: 2_000)
            return .object([.init("image", .string("data:image/png;base64," + small.bytes.base64EncodedString())),
                .init("width", .number(Double(small.width))), .init("height", .number(Double(small.height))), .init("url", .string(pageURL(id)))])
        default:
            if let answer = try await automationCommand(id, tab: tab, view: view, operation: operation, arguments: arguments) { return answer }
            throw refusal("Safari does not implement page action '\(operation)'.")
        }
        note(tab); return try pageState(id)
    }
    func frameCommand(_ id: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        let tab = try requireTab(id)
        parkForTool(id)
        return try await tab.pageRequests.perform(timeoutMs: 30_000) { try await self.performFrameCommand(id, operation: operation, arguments: arguments) }
    }
    private func performFrameCommand(_ id: String, operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        let view = try requireView(id); try Task.checkCancellation()
        if operation == "frames" {
            return .array((frames[id] ?? [:]).sorted { $0.key < $1.key }.map { key, frame in
                .object([.init("id", .string(key)), .init("url", .string(frame.url)), .init("main", .bool(frame.info.isMainFrame)), .init("document", .string(frame.document))])
            })
        }
        let name = arguments["frameId"].string ?? "main"
        guard let frame = frames[id]?[name], frame.webView == ObjectIdentifier(view) else {
            throw refusal("That frame has no live WebKit handle. Reload the page, list its frames, and use the returned id.")
        }
        let current = try await view.callAsyncJavaScript("return {url:String(location.href),document:window.__tdNativeDocument};", arguments: [:], in: frame.info, contentWorld: .defaultClient) as? [String: Any]
        guard current?["document"] as? String == frame.document else { throw refusal("That frame navigated. List frames again.") }
        if operation == "state" { return try NativeRPCValue.fromFoundation(current) }
        guard let authorizedOrigin = arguments["authorizedOrigin"].string,
              BackendBrowserOrigin.exact(current?["url"] as? String ?? "") == authorizedOrigin else {
            throw refusal("That frame's origin changed while approval was pending. Try again after listing frames.")
        }
        if let requested = arguments["waitFor"].string ?? (operation == "wait" ? arguments["selector"].string : nil) {
            let selector = BrowserElementRef.selector(for: requested)
            guard selector.count <= 400 else { throw refusal("That selector exceeds 400 characters.") }
            let timeout = min(30_000, max(500, arguments["timeoutMs"].number ?? 10_000))
            try Task.checkCancellation()
            guard handoverPrompt(id) == nil else { throw refusal("The person has this page.") }
            let probe = BrowserDriverScripts.with(BrowserDriverScripts.probe, args: ["selector": selector])
            let waitScript = """
              return await new Promise(resolve => {
                let timer, done = false;
                const events = ['resize', 'load', 'transitionend', 'animationend'];
                const finish = value => {
                  if (done) return; done = true; observer.disconnect(); resize.disconnect(); clearTimeout(timer);
                  for (const name of events) window.removeEventListener(name, check, true);
                  resolve(value);
                };
                const check = () => {
                  const value = \(probe);
                  value.url = String(location.href);
                  if (value.invalid || (value.found && value.visible)) finish(value);
                };
                const observer = new MutationObserver(check), resize = new ResizeObserver(check);
                observer.observe(document, {subtree:true, childList:true, attributes:true, characterData:true});
                if (document.documentElement) resize.observe(document.documentElement);
                for (const name of events) window.addEventListener(name, check, true);
                timer = setTimeout(() => finish({url:String(location.href), timedOut:true}), timeout);
                check();
              });
              """
            let raw = try await view.callAsyncJavaScript(waitScript, arguments: ["timeout": timeout], in: frame.info, contentWorld: .defaultClient) as? [String: Any]
            try Task.checkCancellation()
            guard handoverPrompt(id) == nil else { throw refusal("The person has this page.") }
            guard BackendBrowserOrigin.exact(raw?["url"] as? String ?? "") == authorizedOrigin else { throw refusal("The frame moved to another site while waiting.") }
            if raw?["invalid"] as? Bool == true { throw refusal("That is not a valid CSS selector.") }
            guard raw?["found"] as? Bool == true, raw?["visible"] as? Bool == true else { throw refusal("The requested frame element did not appear before the timeout.") }
            if operation == "wait" { return .object([.init("found", .bool(true)), .init("frameId", .string(name))]) }
        }
        let script: String
        switch operation {
        case "read":
            let selected = arguments["selector"].string.map { BrowserElementRef.selector(for: $0) }
            let limit = min(40_000, max(200, arguments["textChars"].number ?? 4_000))
            script = BrowserDriverScripts.with(selected == nil ? BrowserDriverScripts.outline : BrowserDriverScripts.text,
                args: ["selector": selected ?? "", "limit": selected == nil ? 60 : Int(limit), "textLimit": Int(limit)])
        case "scroll":
            let x = arguments["x"].number ?? 0, y = arguments["y"].number ?? 0
            guard abs(x) <= 100_000, abs(y) <= 100_000 else { throw refusal("Scroll distance is too large.") }
            return try NativeRPCValue.fromFoundation(await view.callAsyncJavaScript("window.scrollBy(x,y); return {x:window.scrollX,y:window.scrollY};", arguments: ["x": x, "y": y], in: frame.info, contentWorld: .defaultClient))
        case "evaluate": script = try arguments["script"].requireString("script", nonempty: true)
        case "step":
            // The frame driver uses the same actionability/secret rules. WebKit
            // exposes no cross-origin native coordinate transform, so its input
            // is explicitly the driver's DOM fallback, never labelled trusted.
            let host = NativeSafariFrameHost(runtime: self, tabID: id, frame: frame.info, url: current?["url"] as? String ?? frame.url)
            guard let command = BrowserDriverCommand.decode([["id": UUID().uuidString, "verb": "browser_step", "args": arguments.foundation ?? [:]]]) else { throw refusal("Invalid frame step.") }
            let result = try NativeRPCValue.fromFoundation(await BrowserDriverEngine(host: host).answer(command))
            if let error = result["error"].string { throw refusal(error) }
            return result["value"].setting("inputMode", .string("dom-events"))
        default: throw refusal("That frame operation is unavailable.")
        }
        guard script.utf8.count <= 131_072 else { throw refusal("The frame script is too large.") }
        return try NativeRPCValue.fromFoundation(await view.evaluateJavaScript(script, in: frame.info, contentWorld: .defaultClient))
    }
    func dataCommand(_ operation: String, arguments: NativeRPCValue) async throws -> NativeRPCValue {
        guard let args = arguments.foundation as? [String: Any] else { throw refusal("Browser data arguments must be an object.") }
        return try NativeRPCValue.fromFoundation(await browserData(operation, args))
    }
    func screenshot(_ id: String) async throws -> (path: String, width: Int, height: Int, masked: Int) {
        let shot = try await privacySnapshotPNG(id)
        let file = try savePNG(shot.bytes, folder: RNMHootPaths(dataRoot: dataRoot).screenshots, prefix: "page")
        return (file.path, shot.width, shot.height, shot.masked)
    }
    func privacySnapshotPNG(_ id: String) async throws -> (bytes: Data, width: Int, height: Int, masked: Int) {
        let tab = try requireTab(id)
        return try await tab.pageRequests.perform(timeoutMs: 15_000) { try await self.makePrivacySnapshotPNG(id) }
    }
    private func makePrivacySnapshotPNG(_ id: String) async throws -> (bytes: Data, width: Int, height: Int, masked: Int) {
        let view = try requireView(id); guard handoverPrompt(id) == nil else { throw refusal("The person has this page.") }
        parkForTool(id)
        try requireBackgroundRendering(id)
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width > 0, view.bounds.height > 0 else { throw refusal("This page has no drawable size.") }
        // Mask password and card fields, plus cross-origin frames because WebKit
        // cannot enumerate the secrets inside them. A probe failure refuses
        // the entire capture; it never writes an unredacted fallback picture.
        let raw = try await view.evaluateJavaScript(Self.secretRectangles, in: nil, contentWorld: .defaultClient)
        guard let fields = raw as? [String: Any], let values = fields["rects"] as? [[String: Any]] else { throw refusal("The page's privacy masks could not be read.") }
        let url = view.url
        // Wait for layout and paint on the permanently hosted page, rather than photographing the
        // empty backing store immediately after reattachment. This also exercises animation scheduling.
        _ = try await view.callAsyncJavaScript(Self.settledForPicture, arguments: [:], in: nil, contentWorld: .defaultClient)
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = true
        let image = try await view.takeSnapshot(configuration: configuration)
        try Task.checkCancellation()
        let after = try await view.evaluateJavaScript(Self.secretRectangles, in: nil, contentWorld: .defaultClient) as? [String: Any]
        guard let afterRects = after?["rects"] as? [[String: Any]],
              try JSONSerialization.data(withJSONObject: values, options: .sortedKeys) == JSONSerialization.data(withJSONObject: afterRects, options: .sortedKeys) else {
            throw refusal("A protected field moved during capture. No image was saved; try after the page settles.")
        }
        guard handoverPrompt(id) == nil, view.url == url,
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw refusal("The page changed during capture; no image was saved.") }
        let rects = values.map { CGRect(x: ($0["x"] as? NSNumber)?.doubleValue ?? 0, y: ($0["y"] as? NSNumber)?.doubleValue ?? 0,
                                       width: ($0["width"] as? NSNumber)?.doubleValue ?? 0, height: ($0["height"] as? NSNumber)?.doubleValue ?? 0) }
        let scale = Double(cg.width) / max(1, view.bounds.width) * view.pageZoom * view.magnification
        let png = try NativeBrowserShotMask.maskedPNG(cg, rects: rects, scale: scale)
        return (png, cg.width, cg.height, rects.count)
    }
    func resizedPNG(_ png: Data, maximumWidth: Int) throws -> (bytes: Data, width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil), let original = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw refusal("The captured image could not be decoded.") }
        let width = min(maximumWidth, original.width), height = max(1, Int(Double(original.height) * Double(width) / Double(original.width)))
        if width == original.width { return (png, width, height) }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw refusal("The captured preview could not be resized.") }
        context.interpolationQuality = .high; context.draw(original, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(), let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { throw refusal("The captured preview could not be encoded.") }
        return (bytes, width, height)
    }
    func revealScreenshot(_ path: String) throws {
        guard savedScreenshots.contains(path), FileManager.default.fileExists(atPath: path),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) == nil else {
            throw refusal("This run did not save that screenshot. Open older images from the explicitly selected screenshot folder.")
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) // person-ok: the toolbar's browser-view:reveal; browser_page reveal returns the path
    }
    func savePNG(_ png: Data, folder: URL, prefix: String, ext: String = "png") throws -> URL {
        var ancestor = folder
        while ancestor.path != "/" {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: ancestor.path)) == nil else { throw refusal("The screenshot destination contains a symbolic link.") }
            ancestor.deleteLastPathComponent()
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("\(prefix)-\(UUID().uuidString).\(ext)")
        try png.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        savedScreenshots.insert(file.path); return file
    }
    func handoverPrompt(_ id: String) -> String? {
        var current: String? = id; var seen: Set<String> = []
        while let tab = current, seen.insert(tab).inserted {
            if let prompt = tabs.tab(tab)?.handoverPrompt { return prompt }
            current = popupOpeners[tab]
        }
        return nil
    }
    func otherHandover(than id: String) -> String? { tabs.tabs.first { $0.id != id && $0.handoverPrompt != nil }?.displayTitle }
    func handoverTabs() -> [String] { tabs.tabs.filter { $0.handoverPrompt != nil }.map(\.id) }
    func handOver(_ id: String, prompt: String, windowMs: Int) async -> String {
        guard let tab = tabs.tab(id) else { return "drive-ended" }
        if tab.handoverPrompt == nil { tab.beginHandover(prompt) }
        map.changed?()
        // The person is asked quietly (the session row's raised hand, the page's own band): his view never moves.
        _ = await readyForInput(id)
        let answer = NativeSafariHandoverOutcome()
        // Every end of a handover (Carry on, Stop, tab closed) goes through endHandover, which calls the waiter.
        if tab.handoverPrompt != nil, tabs.tab(id) != nil {
            tab.handoverWaiter?("still-waiting")
            tab.handoverWaiter = { [weak self] in answer.finish($0); self?.map.changed?() }
            handoverCalls[id] = answer
            // The agent's next call installs its own waiter before this one returns; leave that one alone.
            defer { if handoverCalls[id] === answer { handoverCalls[id] = nil; tab.handoverWaiter = nil } }
            let window = Task { if (try? await Task.sleep(for: .milliseconds(max(0, windowMs)))) != nil { answer.finish("still-waiting") } }
            defer { window.cancel() }
            await withTaskCancellationHandler { await answer.wait() } onCancel: { Task { @MainActor in answer.finish("still-waiting") } }
        }
        let outcome = answer.value ?? (tabs.tab(id) == nil ? "drive-ended" : "stopped")
        if outcome == "stopped" || outcome == "drive-ended" { map.release(id) }
        return outcome
    }
    func closeTab(_ id: String) {
        // An agent closing its page does not take along a tab the person opened from it (a sign-in pop-up still goes).
        if map.agents.holder(of: id) != nil {
            for child in popupOpeners.filter({ $0.value == id }).map(\.key)
            where map.agents.holder(of: child) == nil && !transientPopups.contains(child) { popupOpeners[child] = nil }
        }
        detachedPage(id); tabs.close(id)
    }
    func unbind(_ id: String) { map.detach(id) }
    func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
    func pause(ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
    func requireTab(_ id: String) throws -> NativeBrowserTab { guard let tab = tabs.tab(id) else { throw refusal("That page is no longer open.") }; return tab }
    func requireBackgroundRendering(_ id: String) throws {
        guard tabs.tab(id)?.webView?.backgroundRenderingAvailable == true else {
            throw refusal("This WebKit no longer provides the background rendering switch. The built-in browser cannot reliably render hidden tabs on this macOS version.")
        }
    }
    func requireView(_ id: String) throws -> WKWebView { let tab = try requireTab(id); tab.ensurePage(); guard let view = tab.webView else { throw refusal("That page has no live WebKit view.") }; return view }
    func refusal(_ message: String) -> NativeRPCError { .init(code: "browser-refused", message: message) }
    // MARK: S4 guest picker

    private func makeGuest() -> BackendS4BrowserGuestBridge {
        var hooks = BackendS4BrowserGuestHooks()
        hooks.isInspecting = { [weak self] view in
            guard let self, let tab = self.tabs.tabs.first(where: { $0.webView === view }) else { return false }
            return self.inspectingTabs.contains(tab.id) && tab.handoverPrompt == nil
        }
        hooks.isIsolated = { [weak self] view in self?.tabs.tabs.first(where: { $0.webView === view })?.isolated ?? true }
        hooks.element = { [weak self] view, element in self?.inspected(view, element) }
        hooks.cancelled = { [weak self] view in
            guard let self, let tab = self.tabs.tabs.first(where: { $0.webView === view }),
                  self.inspectingTabs.remove(tab.id) != nil, let state = try? self.pageState(tab.id) else { return }
            self.publish("browser:state", state)
        }
        // Sign-in forms stay with the native password adapter and steps with the native recorder.
        return BackendS4BrowserGuestBridge(hooks: hooks)
    }
    /// TS browser-tab.ts GUEST_ELEMENT_CHANNEL: photograph first, then send capture + context + picture + box.
    private func inspected(_ view: WKWebView, _ element: BackendS4BrowserElement) {
        guard let tab = tabs.tabs.first(where: { $0.webView === view }), installed[tab.id] == ObjectIdentifier(view),
              tab.handoverPrompt == nil else { return }
        let id = tab.id
        Task { @MainActor [weak self] in
            let picture = await Self.freezeFrame(view)
            guard let self, self.tabs.tab(id)?.webView === view else { return }
            let c = element.capture
            var fields: [NativeRPCValue.Field] = [.init("id", .string(id)), .init("selector", .string(c.selector)), .init("tag", .string(c.tag)),
                .init("label", .string(c.label)), .init("labelSource", .string(c.labelSource)), .init("url", .string(c.url)),
                .init("attributes", .object(c.attributes.keys.sorted().map { .init($0, .string(c.attributes[$0] ?? "")) })),
                .init("context", .string(element.context)), .init("pageImage", .string(picture))]
            fields.append(.init("rect", element.rect.map { .object([.init("x", .number($0.x)), .init("y", .number($0.y)),
                .init("width", .number($0.width)), .init("height", .number($0.height))]) } ?? .null))
            self.publish("browser:element", .object(fields))
            // One click ends the live picker (the guest script disables itself,
            // and the frozen Annotate surface does any further picks). Clear the
            // record now — after the element is delivered — so every later
            // browser:state is honest; otherwise the toolbar's Annotate button
            // stays stuck "on" until the page navigates or the tab is reopened.
            if self.inspectingTabs.remove(id) != nil, let state = try? self.pageState(id) { self.publish("browser:state", state) }
        }
    }
    /// TS freezeFrame: the visible page as a JPEG data URL, at most 1600 wide, quality 80; empty when it cannot.
    private static func freezeFrame(_ view: WKWebView) async -> String {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let image = try? await view.takeSnapshot(configuration: nil),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > 0, cg.height > 0 else { return "" }
        let width = min(cg.width, 1600), height = max(1, Int((Double(cg.height) * Double(width) / Double(cg.width)).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return "" }
        context.interpolationQuality = .high
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage(),
              let jpeg = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else { return "" }
        return "data:image/jpeg;base64," + jpeg.base64EncodedString()
    }

    /// Two frames of the page. 24 Dec: a page in his minimised or hidden window gets no frames, so waiting for one never
    /// ended ("The page did not answer within 15000 ms"). Such a page is not waited for, also when it becomes hidden
    /// meanwhile: WebKit lays it out and paints it afresh for the picture itself, and the page stays in its window.
    static let settledForPicture = """
        if (!document.hidden) await new Promise(r => {
          document.addEventListener('visibilitychange', r, {once: true});
          requestAnimationFrame(() => requestAnimationFrame(r));
        });
        return true;
        """

    /// Asad, 18 Oct (decision 11): grey out only password and card fields, never whole forms or page sections.
    /// Same-origin frames are searched like the page; a frame it cannot read stays masked (payment card fields live there).
    static let secretRectangles = #"""
    (function(){const rects=[]; function cut(r,c){const x=Math.max(r.x,c?c.x:r.x),y=Math.max(r.y,c?c.y:r.y);
    const w=Math.min(r.x+r.width,c?c.x+c.width:Infinity)-x,h=Math.min(r.y+r.height,c?c.y+c.height:Infinity)-y; return w>0&&h>0?{x,y,width:w,height:h}:null;}
    function secret(e){const t=(e.getAttribute('type')||'').toLowerCase(); return e.matches('input,textarea')&&(t==='password'||
    /(password|one-time-code|cc-[a-z-]+)/i.test(e.getAttribute('autocomplete')||'')||/(card.?num|credit.?card|cc.?num|cvc|cvv|csc|one.?time.?code|password|passwd)/i.test((e.getAttribute('name')||'')+' '+e.id));}
    function walk(root,dx,dy,clip){for(const e of root.querySelectorAll('*')){
    if(e.shadowRoot)walk(e.shadowRoot,dx,dy,clip); const frame=e.matches('iframe,frame'); if(!frame&&!secret(e))continue;
    const b=e.getBoundingClientRect(), r=cut({x:b.x+dx,y:b.y+dy,width:b.width,height:b.height},clip); if(!r)continue;
    let d=null; if(frame)try{d=e.contentDocument}catch(_){}
    if(!d){rects.push(r);continue;} const s=getComputedStyle(e);
    walk(d,b.x+dx+e.clientLeft+parseFloat(s.paddingLeft||0),b.y+dy+e.clientTop+parseFloat(s.paddingTop||0),r);}
    } walk(document,0,0,null); return {rects};})()
    """#
    private static let frameRegistration = #"""
    (function(){if(window.__tdNativeDocument){window.webkit.messageHandlers.tdNativeSafariFrame.postMessage({kind:'frame',document:window.__tdNativeDocument,url:String(location.href)});return;} const bytes=new Uint8Array(16);crypto.getRandomValues(bytes);window.__tdNativeDocument=Array.from(bytes,n=>n.toString(16).padStart(2,'0')).join('');
    function announce(){window.webkit.messageHandlers.tdNativeSafariFrame.postMessage({kind:'frame',document:window.__tdNativeDocument,url:String(location.href)});}
    announce(); addEventListener('pageshow',announce);})()
    """#
}

@MainActor private final class NativeSafariHandoverOutcome {
    private(set) var value: String?
    private var waiting: CheckedContinuation<Void, Never>?
    func finish(_ outcome: String) { guard value == nil else { return }; value = outcome; waiting?.resume(); waiting = nil }
    func wait() async { if value == nil { await withCheckedContinuation { waiting = $0 } } }
}
@MainActor private final class NativeSafariWeakController {
    weak var value: WKUserContentController?
    init(_ value: WKUserContentController) { self.value = value }
}

@MainActor
private final class NativeSafariWeakFrameHandler: NSObject, WKScriptMessageHandler {
    weak var target: NativeSafariRuntime?
    init(_ target: NativeSafariRuntime) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) { target?.userContentController(userContentController, didReceive: message) }
}

/// Frame commands deliberately have no trusted native-input claim.
@MainActor
private final class NativeSafariFrameHost: BrowserDriverHost {
    let runtime: NativeSafariRuntime; let id: String; let frame: WKFrameInfo; let url: String
    var ownTabID: String?
    init(runtime: NativeSafariRuntime, tabID: String, frame: WKFrameInfo, url: String) { self.runtime = runtime; id = tabID; self.frame = frame; self.url = url; ownTabID = tabID }
    func bindings() async -> BrowserBindings { BrowserBindings() }
    func tabExists(_ id: String) -> Bool { runtime.tabExists(id) }
    func createTab(url: URL, isolated: Bool) -> String { runtime.createTab(url: url, isolated: isolated) }
    func attach(_ id: String, to session: BrowserDriverSession) async -> String? { nil }
    func load(_ id: String, url: URL) { runtime.load(id, url: url) }
    func isIsolated(_ id: String) -> Bool { runtime.isIsolated(id) }
    func setIsolated(_ id: String, _ isolated: Bool) { runtime.setIsolated(id, isolated) }
    func settle(_ id: String, timeoutMs: Int) async -> Bool { await runtime.settle(id, timeoutMs: timeoutMs) }
    func pageURL(_ id: String) -> String { url }
    func title(_ id: String) -> String { runtime.title(id) }
    func displayTitle(_ id: String) -> String { runtime.displayTitle(id) }
    func evaluate(_ id: String, _ script: String) async throws -> Any? {
        try Task.checkCancellation(); let view = try runtime.requireView(id)
        if let name = BrowserDriverScripts.name(of: script), BrowserPagePersonRule.actingScripts.contains(name) { runtime.drove(id) }
        let current = try await view.callAsyncJavaScript("return String(location.href);", arguments: [:], in: frame, contentWorld: .defaultClient) as? String
        guard BackendBrowserOrigin.exact(current ?? "") == BackendBrowserOrigin.exact(url), runtime.handoverPrompt(id) == nil else {
            throw NativeRPCError(code: "origin-changed", message: "The frame's origin changed or the person took over. Try again after listing frames.")
        }
        return try await runtime.pageOperation(view, timeoutMs: 30_000) { NativeBrowserUnchecked(try await view.evaluateJavaScript(script, in: self.frame, contentWorld: .defaultClient)) }.value
    }
    func readyForInput(_ id: String) async -> Bool { await runtime.readyForInput(id) }
    func takePageNotes(_ id: String) -> [[String: Any]] { runtime.takePageNotes(id) }
    func toolStepStarts(_ id: String) { runtime.drove(id) }
    func click(_ id: String, cssRect: CGRect) -> Bool { false }
    func focusForTyping(_ id: String) -> Bool { false }
    func type(_ id: String, plan: BrowserTypingPlan) -> Bool { false }
    func press(_ id: String, key: BrowserKeySpec) -> Bool { false }
    func screenshot(_ id: String) async throws -> (path: String, width: Int, height: Int, masked: Int) { try await runtime.screenshot(id) }
    func handoverPrompt(_ id: String) -> String? { runtime.handoverPrompt(id) }
    func otherHandover(than id: String) -> String? { runtime.otherHandover(than: id) }
    func handOver(_ id: String, prompt: String, windowMs: Int) async -> String { await runtime.handOver(id, prompt: prompt, windowMs: windowMs) }
    func closeTab(_ id: String) { runtime.closeTab(id) }
    func unbind(_ id: String) { runtime.unbind(id) }
    func now() -> Double { runtime.now() }
    func pause(ms: Int) async { await runtime.pause(ms: ms) }
}
