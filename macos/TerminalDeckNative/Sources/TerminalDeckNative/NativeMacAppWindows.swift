import AppKit
import ApplicationServices
import Carbon.HIToolbox
import ScreenCaptureKit
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The windows of the apps on this Mac, read and used for Hoot and for a key that stands in for Hoot (26 Dec).
///
/// A step goes through macOS Accessibility first: his pointer stays where it is and his front window stays in front.
/// Only when the app gives no handle does a real click or real keys go out: after a short pause in his own typing and
/// mouse use, on the named window only, and the pointer and his app are given back afterwards.
///
/// Accessibility waits for the other app, so everything runs on two queues of its own (looking never waits for a step
/// that is waiting for his hands), never on the main thread. The one exception is Terminal Deck's own window, which may
/// be read on the main thread only (NativeMacScreenElements).
final class NativeMacAppWindows: BackendMacAppWindowService, @unchecked Sendable {
    static let shared = NativeMacAppWindows(ownBundleID: Bundle.main.bundleIdentifier)
    typealias Rules = BackendMacAppRules
    typealias X = NativeMacAppAccess

    private let ownBundleID: String
    private let looking = DispatchQueue(label: "dev.terminaldeck.mac-app-windows.look", qos: .userInitiated)
    private let acting = DispatchQueue(label: "dev.terminaldeck.mac-app-windows.act", qos: .userInitiated)
    // Only on `acting`:
    /// The field a tap put the cursor in, per window: an app in the background does not always say which one it is.
    private var fields: [UInt32: AXUIElement] = [:]
    /// His app and pointer, kept while a menu a real click opened is still waiting for its choice.
    private var owed: Debt?
    /// A field that said yes to a write and did not change, and what it read then: asked again, it gets real keys.
    private var silent: (field: AXUIElement, reads: String)?
    /// The size a window had before it was zoomed.
    private var zoomed: [UInt32: CGRect] = [:]
    // On both queues, under the lock:
    private let lock = NSLock()
    private var woken: Set<pid_t> = []

    init(ownBundleID: String?) { self.ownBundleID = ownBundleID ?? "dev.terminaldeck" }

    // MARK: The way in

    private final class Stop: @unchecked Sendable {
        private let lock = NSLock(); private var on = false
        func set() { lock.withLock { on = true } }
        var isSet: Bool { lock.withLock { on } }
    }
    private func run<T: Sendable>(_ queue: DispatchQueue, _ work: @escaping @Sendable (Stop) throws -> T) async throws -> T {
        let stop = Stop()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
                queue.async {
                    if stop.isSet { continuation.resume(throwing: CancellationError()) } else { continuation.resume(with: Result { try work(stop) }) }
                }
            }
        } onCancel: { stop.set() }
    }
    static func refused(_ message: String) -> NativeRPCError { NativeRPCError(code: "not-permitted", message: message) }

    func list() async -> [NativeRPCValue] { (try? await run(looking) { [self] _ in rows() }) ?? [] }
    func appName(_ window: UInt32) async -> String? { (try? await run(looking) { _ in X.window(window)?.app }) ?? nil }
    func read(_ window: UInt32, everything: Bool, menus: Bool) async throws -> BackendMacAppReading {
        try await run(looking) { [self] _ in try reading(window, everything: everything, menus: menus).0 }
    }
    func tap(_ window: UInt32, element: Rules.Selector, hold: Bool) async throws -> BackendMacAppDone {
        try await run(acting) { [self] stop in
            let target = try usable(window)
            // The menus are read only when the window itself has no such element, or a menu path is named.
            var (read, elements) = try reading(window, everything: false, menus: Rules.isMenuPath(element.name))
            if read.menus.children.isEmpty, Rules.matches(read, element).window.isEmpty { (read, elements) = try reading(window, everything: true, menus: true) }
            let node = try Rules.resolve(read, element)
            guard let found = elements[node.ref] else { throw Self.refused(Rules.gone) }
            return try press(node, found, target, hold: hold, at: nil, stop)
        }
    }
    func tap(_ window: UInt32, x: Double, y: Double, hold: Bool) async throws -> BackendMacAppDone {
        try await run(acting) { [self] stop in
            let target = try usable(window)
            let (read, elements) = try reading(window, everything: false, menus: false)
            let point = CGPoint(x: target.frame.minX + x * target.frame.width, y: target.frame.minY + y * target.frame.height)
            guard let here = Rules.smallest(atX: x, y: y, in: read.root), let found = elements[here.ref] else { return try click(nil, nil, target, at: point, hold: hold, stop) }
            return try press(here, found, target, hold: hold, at: point, stop)
        }
    }
    func type(_ window: UInt32, text: String?, key: String?, modifiers: [String]) async throws -> BackendMacAppDone {
        try await run(acting) { [self] stop in try write(try usable(window), text: text, key: key, modifiers: modifiers, stop) }
    }
    func press(_ window: UInt32, button: String) async throws -> BackendMacAppDone {
        try await run(acting) { [self] _ in
            let target = try usable(window)
            if button == "zoom" { return try zoom(target) }
            let attribute = button == "close" ? kAXCloseButtonAttribute : kAXMinimizeButtonAttribute
            guard let control = X.element(target.element, attribute) else { throw Self.refused("“\(target.app) · \(target.title)” has no \(button) button. Nothing was pressed.") }
            let before = state(target, nil)
            guard X.sent(AXUIElementPerformAction(control, kAXPressAction as CFString)) else { throw Self.refused("The \(button) button of “\(target.app) · \(target.title)” did not take the press. Nothing was changed.") }
            let after = changes(target, nil, before)
            return .init(app: target.app, title: target.title, way: .quiet, element: DeviceNode(ref: "b", role: "AXButton", label: button), after: after.value, note: after.note)
        }
    }
    /// The green button would give the window a full-screen desktop of its own and take him there (tried 26 Dec). So the
    /// window is made as large as its display where it lies, and the second time as it was.
    private func zoom(_ target: Target) throws -> BackendMacAppDone {
        let here = target.frame
        let back = zoomed.removeValue(forKey: target.number)
        let large: CGRect? = DispatchQueue.main.sync { MainActor.assumeIsolated {
            guard let first = NSScreen.screens.first else { return nil }
            let boxes = NSScreen.screens.map { CGRect(x: $0.visibleFrame.minX, y: first.frame.maxY - $0.visibleFrame.maxY, width: $0.visibleFrame.width, height: $0.visibleFrame.height) }
            return boxes.max { $0.intersection(here).width * $0.intersection(here).height < $1.intersection(here).width * $1.intersection(here).height }
        } }
        guard let large, X.move(target.element, to: back ?? large) else { throw Self.refused("“\(target.app) · \(target.title)” does not let its size be changed. Nothing was changed.") }
        if back == nil { zoomed[target.number] = here }
        return .init(app: target.app, title: target.title, way: .quiet, note: back == nil ? "The window fills its display now; zoom again makes it as it was." : "The window has its earlier size again.")
    }
    func scroll(_ window: UInt32, direction: String) async throws -> BackendMacAppDone {
        try await run(acting) { [self] stop in try scrolled(try usable(window), direction, stop) }
    }
    func open(_ app: String) async throws -> (name: String, windows: [NativeRPCValue]) {
        guard let url = X.application(app) else { throw Self.refused("There is no app “\(app)” on this Mac. Give its bundle id, such as com.apple.TextEdit, or its exact name.") }
        let bundle = Bundle(url: url)?.bundleIdentifier ?? "", name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        func windows() async -> [NativeRPCValue] { await list().filter { $0["bundleId"].string == bundle && $0["forHim"].bool != true } }
        if isOwn(bundle) { return (name, await windows()) }
        if Rules.isForHim(bundleID: bundle, program: nil) { throw Self.refused(Rules.forHim(name, "it belongs to macOS's own passwords and permissions")) }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration) }
        catch { throw NativeRPCError(code: "unavailable", message: "\(name) did not open: \(error.localizedDescription)") }
        for _ in 0..<40 {
            let open = await windows()
            if !open.isEmpty { return (name, open) }
            try await Task.sleep(for: .milliseconds(200))
        }
        return (name, [])
    }

    /// The window on its own, also when others cover it (`NativeMacScreen.shot`).
    static func filter(_ number: UInt32, in content: SCShareableContent) throws -> SCContentFilter {
        guard let window = content.windows.first(where: { $0.windowID == number }) else { throw refused(Rules.gone) }
        return SCContentFilter(desktopIndependentWindow: window)
    }

    // MARK: Which windows

    func isOwn(_ bundleID: String?) -> Bool {
        guard let bundle = bundleID?.lowercased(), !bundle.isEmpty else { return false }
        let own = ownBundleID.lowercased()
        return bundle == own || bundle.hasPrefix(own + ".") || bundle.hasPrefix("dev.terminaldeck")
    }
    private func rows() -> [NativeRPCValue] {
        let canUse = AXIsProcessTrusted(), front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var frontSeen = false, rows: [NativeRPCValue] = [], away: [pid_t: Set<UInt32>] = [:]
        for window in X.windows() where rows.count < 80 {
            let him = Rules.isForHim(bundleID: window.bundleID, program: window.program)
            if him { guard window.onScreen, window.frame.width >= 80, window.frame.height >= 40, window.layer >= 0 else { continue } }
            else {
                guard window.layer == 0, window.regular, window.alpha > 0.01, window.frame.width >= 60, window.frame.height >= 40 else { continue }
                // Apps keep closed and helper windows off the screen; Accessibility knows the ones that are only minimized.
                if !window.onScreen {
                    guard canUse, !isOwn(window.bundleID), !window.title.isEmpty, window.frame.height >= 80 else { continue }
                    if away[window.pid] == nil { away[window.pid] = X.numbers(window.pid) }
                    guard away[window.pid]?.contains(window.number) == true else { continue }
                }
            }
            let isFront = !him && window.onScreen && window.pid == front && !frontSeen
            if isFront { frontSeen = true }
            var fields: [NativeRPCValue.Field] = [.init("id", .string(BackendMacAppTarget.window(window.number).id)),
                .init("name", .string(window.title.isEmpty ? window.app : window.app + " · " + String(window.title.prefix(120)))), .init("platform", .string("mac")), .init("kind", .string("window")),
                .init("app", .string(window.app)), .init("bundleId", .string(window.bundleID)), .init("title", .string(String(window.title.prefix(200)))),
                .init("front", .bool(isFront)), .init("state", .string(window.onScreen ? "open" : "minimized")), .init("usable", .bool(canUse && !him && !isOwn(window.bundleID)))]
            if him { fields += [.init("forHim", .bool(true)), .init("note", .string("macOS asks him something here (a password, a permission or a warning). Leave it to him and tell him."))] }
            else if isOwn(window.bundleID) { fields.append(.init("note", .string("Only for looking at."))) }
            else if !canUse { fields.append(.init("note", .string(Rules.accessibilityMissing))) }
            rows.append(.object(fields))
        }
        return rows
    }

    /// One window with its Accessibility element, ready to be used.
    struct Target {
        let number: UInt32, pid: pid_t, app: String, bundleID: String, title: String
        let element: AXUIElement, process: AXUIElement
        var frame: CGRect
    }
    /// Checks what may never be touched, anew for every step.
    private func usable(_ number: UInt32) throws -> Target {
        guard let window = X.window(number) else { throw Self.refused(Rules.gone) }
        if isOwn(window.bundleID) || window.pid == getpid() { throw Self.refused(Rules.ownWindow(window.app)) }
        return try found(window)
    }
    private func found(_ window: X.Window) throws -> Target {
        if NativeMacScreen.screenState == .locked { throw NativeRPCError(code: "unavailable", message: Rules.locked) }
        if Rules.isForHim(bundleID: window.bundleID, program: window.program) { throw Self.refused(Rules.forHim(window.title.isEmpty ? window.app : window.app + " · " + window.title, "macOS asks for a password or a permission, or warns him")) }
        guard AXIsProcessTrusted() else { throw NativeRPCError(code: "unavailable", message: Rules.accessibilityMissing) }
        let process = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(process, 1.5)
        if wake(window, process) { Thread.sleep(forTimeInterval: 0.6) }
        guard let element = X.element(of: window, in: process) else { throw Self.refused(Rules.gone) }
        return Target(number: window.number, pid: window.pid, app: window.app, bundleID: window.bundleID, title: window.title,
                      element: element, process: process, frame: X.frame(element) ?? window.frame)
    }
    /// Electron apps and Chromium browsers describe their pages only after being asked. Once per run of the app.
    private func wake(_ window: X.Window, _ process: AXUIElement) -> Bool {
        guard let bundle = NSRunningApplication(processIdentifier: window.pid)?.bundleURL else { return false }
        let electron = FileManager.default.fileExists(atPath: bundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path)
        let chromium = ["com.google.chrome", "org.chromium.", "com.microsoft.edgemac", "com.brave.browser", "company.thebrowser.", "com.vivaldi.", "com.operasoftware."].contains { window.bundleID.lowercased().hasPrefix($0) }
        guard electron || chromium, lock.withLock({ woken.insert(window.pid).inserted }) else { return false }
        AXUIElementSetAttributeValue(process, (electron ? "AXManualAccessibility" : "AXEnhancedUserInterface") as CFString, kCFBooleanTrue)
        return true
    }

    // MARK: Reading

    private func reading(_ number: UInt32, everything: Bool, menus: Bool) throws -> (BackendMacAppReading, [String: AXUIElement]) {
        guard let window = X.window(number) else { throw Self.refused(Rules.gone) }
        if NativeMacScreen.screenState == .locked { throw NativeRPCError(code: "unavailable", message: Rules.locked) }
        let own = window.pid == getpid()
        func read() throws -> (BackendMacAppReading, [String: AXUIElement]) {
            // A window that is for him is only named, never read out.
            let target = try found(window)
            var reader = X.Reader(frame: target.frame, everything: everything, seconds: own ? 1.5 : nil)
            var root = reader.window(target.element)
            // A menu opened in this app (by a tap on a pop-up button, or held down) lies beside the windows.
            root.children += reader.openMenus(target.process)
            let bar = menus && !own ? reader.menuBar(target.process) : DeviceNode(ref: "menus", role: "AXMenuBar")
            return (.init(app: target.app, title: target.title, root: root, menus: bar, truncated: reader.cut), reader.elements)
        }
        guard own else { return try read() }
        // Terminal Deck's own window: AppKit answers it in this process, on the main thread only, and the whole app stands
        // still meanwhile. So one short limit for all of it, and no menus, which may not be used there anyway.
        return try DispatchQueue.main.sync { try read() }
    }

    // MARK: Pressing

    /// The checks made immediately before anything is touched.
    private func guardTouch(_ element: AXUIElement?, role: String?, subrole: String?, _ target: Target, privacy: Bool = true) throws {
        if Rules.isSecret(role: role, subrole: subrole) { throw Self.refused(Rules.forHim("\(target.app) · \(target.title)", "a password field")) }
        if let element {
            // A password or payment sheet of macOS inside another app's window belongs to its own program.
            var owner: pid_t = 0
            if AXUIElementGetPid(element, &owner) == .success, owner != target.pid, owner > 0 {
                let program = X.program(owner)
                if Rules.isForHim(bundleID: program.bundleID, program: program.name) { throw Self.refused(Rules.forHim("\(target.app) · \(target.title)", "macOS asks for a password, a permission or a payment")) }
            }
        }
        // The search field on the left leads away from the page; it is a text field by its role.
        if Rules.isSystemSettings(target.bundleID), Rules.isPrivacyControl(role: subrole == kAXSearchFieldSubrole ? "AXSearchField" : role), privacyPage(target) {
            throw Self.refused(Rules.forHim("\(target.app) · \(target.title)", "a privacy setting"))
        }
    }
    private func privacyPage(_ target: Target) -> Bool {
        // A sheet belongs to the page of the window it hangs on.
        var window = target.element
        for _ in 0..<4 {
            guard ["AXSheet", "AXDrawer"].contains(X.string(window, kAXRoleAttribute) ?? ""), let parent = X.element(window, kAXParentAttribute) else { break }
            window = parent
        }
        var reader = X.Reader(frame: X.frame(window) ?? target.frame, everything: false)
        let nodes = DeviceTreeQuery.flatten(reader.window(window)), elements = reader.elements, selected = reader.selected
        let chosen = nodes.lazy.filter { $0.role == "AXRow" && selected.contains($0.ref) }
            .compactMap { row in DeviceTreeQuery.flatten(row).map(DeviceTreeQuery.nodeName).first { !$0.isEmpty } }.first
        // A search that cannot be seen to be empty counts as one.
        let searches = nodes.filter { Rules.isField($0.role) }.compactMap { elements[$0.ref] }
            .filter { X.string($0, kAXSubroleAttribute) == kAXSearchFieldSubrole || X.string($0, kAXRoleAttribute) == "AXSearchField" }
        let searching = reader.cut || searches.isEmpty || searches.contains { X.string($0, kAXValueAttribute)?.isEmpty == false }
        let pane = Bundle(path: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex")?.localizedInfoDictionary?["CFBundleDisplayName"] as? String
        return Rules.isPrivacyPage(title: X.string(window, kAXTitleAttribute) ?? target.title, chosen: chosen, searching: searching, localName: pane)
    }
    /// A password or permission prompt of macOS that is open now, over the spot of a click; anywhere for keys and menu commands.
    private func guardPrompts(at point: CGPoint?) throws {
        let his = X.shown().filter { Rules.isForHim(bundleID: $0.bundleID, program: $0.program) }
        guard let one = Rules.prompt(at: point, of: his.map(\.asLayer)), let window = his.first(where: { $0.number == one.number }) else { return }
        throw Self.refused(Rules.forHim(window.title.isEmpty ? window.app : window.app + " · " + window.title, "macOS asks for a password or a permission, or warns him"))
    }
    /// What a click at this spot would really meet, banners and floating panels among it. The window server names the window
    /// that takes the click (click-through ones are passed over); only then is Accessibility asked, because an element of
    /// Terminal Deck itself may not be asked from this thread.
    private func guardSpot(_ point: CGPoint, _ target: Target) throws {
        let number = DispatchQueue.main.sync { MainActor.assumeIsolated { () -> Int in
            guard let first = NSScreen.screens.first else { return 0 }
            return NSWindow.windowNumber(at: NSPoint(x: point.x, y: first.frame.maxY - point.y), belowWindowWithWindowNumber: 0)
        } }
        let under = UInt32(exactly: number).flatMap { $0 > 0 ? X.window($0) : nil }
        if let under, Rules.isForHim(bundleID: under.bundleID, program: under.program) { throw Self.refused(Rules.forHim(under.app, "macOS asks for a password or a permission, or warns him")) }
        guard let under, under.pid == target.pid else {
            throw Self.refused("\(under?.app ?? "Another window") lies over that spot of “\(target.app) · \(target.title)” and stays on top. Nothing was clicked.")
        }
        // Content of a helper program (a web page, an open panel) lies in the app's own window; a prompt of macOS is refused in guardTouch.
        if let hit = X.element(AXUIElementCreateSystemWide(), at: point) ?? X.element(target.process, at: point) {
            try guardTouch(hit, role: X.string(hit, kAXRoleAttribute), subrole: X.string(hit, kAXSubroleAttribute), target)
        }
    }

    private func press(_ node: DeviceNode, _ element: AXUIElement, _ target: Target, hold: Bool, at point: CGPoint?, _ stop: Stop) throws -> BackendMacAppDone {
        let role = X.string(element, kAXRoleAttribute), subrole = X.string(element, kAXSubroleAttribute)
        try guardTouch(element, role: role, subrole: subrole, target)
        if node.enabled == false, role != kAXMenuItemRole, role != kAXMenuBarItemRole { throw Self.refused("The \(Rules.described(node)) is greyed out in “\(target.app) · \(target.title)”. Nothing was pressed.") }
        if subrole == kAXZoomButtonSubrole || subrole == kAXFullScreenButtonSubrole { return try zoom(target) }
        if role == kAXMenuBarItemRole { throw Self.refused("“\(DeviceTreeQuery.nodeName(node))” is a whole menu. Nothing was opened: name one of its items, such as “\(DeviceTreeQuery.flatten(node).compactMap(\.label).first { $0.contains(" > ") } ?? "File > Save")”.") }
        if role == kAXMenuItemRole, !hold, node.ref.hasPrefix("m") { return try choose(node, element, target, stop) }

        var control = element, controlRole = role
        for _ in 0..<4 {
            if let handle = Rules.handle(role: controlRole, actions: X.actions(control), canFocus: X.settable(control, kAXFocusedAttribute), canSelect: X.settable(control, kAXSelectedAttribute), hold: hold) {
                try guardTouch(control, role: controlRole, subrole: X.string(control, kAXSubroleAttribute), target)
                let before = state(target, control)
                let took: Bool
                switch handle {
                case .perform(let action): took = X.sent(AXUIElementPerformAction(control, action as CFString))
                case .focus:
                    took = AXUIElementSetAttributeValue(control, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
                    if took { fields[target.number] = control }
                case .select: took = AXUIElementSetAttributeValue(control, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
                }
                if took {
                    settle()
                    if handle == .focus { return .init(app: target.app, title: target.title, way: .quiet, element: node, note: "The cursor is in this field now; devices_type writes there.") }
                    let after = changes(target, control, before)
                    return .init(app: target.app, title: target.title, way: .quiet, element: node, after: after.value, note: after.note)
                }
                break
            }
            guard Rules.standsForItsParent(controlRole), let parent = X.element(control, kAXParentAttribute) else { break }
            control = parent; controlRole = X.string(parent, kAXRoleAttribute)
        }
        if role == kAXMenuItemRole { throw Self.refused("The menu item “\(DeviceTreeQuery.nodeName(node))” did not take the press. Nothing was done.") }
        // No handle: the real thing, at the asked position or the middle of the element.
        _ = AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
        let middle = X.frame(element).map { CGPoint(x: $0.midX, y: $0.midY) }
        guard let spot = point ?? middle else { throw Self.refused("The \(Rules.described(node)) has no position to click. Nothing was done.") }
        return try click(node, element, target, at: spot, hold: hold, stop)
    }

    /// An item of the app's menus. macOS hands a menu command ("Save") to the window in front of the app in front; to an
    /// app in the background it goes nowhere and answers "done" all the same (tried 26 Dec). So the app comes forward for
    /// that moment. The pointer stays where it is.
    private func choose(_ node: DeviceNode, _ item: AXUIElement, _ target: Target, _ stop: Stop) throws -> BackendMacAppDone {
        let before = state(target, nil)
        var after: (value: NativeRPCValue, note: String) = (.object([]), "")
        func press() throws {
            // "Edit > Paste" writes where the cursor is: never into a password. (A menu command cannot flip a privacy switch.)
            try guardPrompts(at: nil)
            if let focus = X.element(target.process, kAXFocusedUIElementAttribute) {
                try guardTouch(focus, role: X.string(focus, kAXRoleAttribute), subrole: X.string(focus, kAXSubroleAttribute), target, privacy: false)
            }
            // Many apps decide only when the menu opens whether an item can be used now, and ignore a greyed one: then its
            // menu is opened for a moment, as his click would.
            var opened: AXUIElement?
            defer { if let opened { X.closeMenu(opened, of: target.pid) } }
            if !X.enabled(item, within: 0.2) {
                let menus = X.menusAbove(item)
                opened = menus.first
                for menu in menus {
                    AXUIElementSetMessagingTimeout(menu, 0.25) // an open menu answers only after it closes
                    AXUIElementPerformAction(menu, kAXPressAction as CFString)
                    if X.enabled(item, within: 0.3) { break }
                }
                guard X.enabled(item, within: 0.2) else {
                    throw Self.refused("The menu item “\(DeviceTreeQuery.nodeName(node))” is greyed out in “\(target.app) · \(target.title)”. Nothing was done.")
                }
            }
            try guardPrompts(at: nil)
            guard X.sent(AXUIElementPerformAction(item, kAXPressAction as CFString)) else { throw Self.refused("The menu item “\(DeviceTreeQuery.nodeName(node))” did not take the press. Nothing was done.") }
            if let menu = opened { opened = nil; X.closeMenu(menu, of: target.pid) } // the menu this step opened is not a change
            after = changes(target, nil, before)
        }
        var note = ""
        if X.bool(target.process, kAXFrontmostAttribute) == true, X.windows(of: target.pid).first(where: { $0.layer == 0 })?.number == target.number { try press() }
        else { note = try really(target, at: nil, stop, why: "A menu works only on the window in front, so this one came forward for a moment. His window is back.") { _ in try press() } }
        return .init(app: target.app, title: target.title, way: .quiet, element: node, after: after.value,
                     note: [after.note, note].filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// What can be read of a window before and after a step.
    private struct State { var value: String?, enabled: Bool?, title: String?, windows: Set<UInt32>, there: Bool, minimized: Bool? }
    private func state(_ target: Target, _ element: AXUIElement?) -> State {
        .init(value: element.flatMap { X.value($0, role: X.string($0, kAXRoleAttribute), subrole: X.string($0, kAXSubroleAttribute)) }, enabled: element.flatMap { X.bool($0, kAXEnabledAttribute) },
              title: X.string(target.element, kAXTitleAttribute), windows: Set(X.windows(of: target.pid).map(\.number)), there: X.string(target.element, kAXRoleAttribute) != nil, minimized: X.bool(target.element, kAXMinimizedAttribute))
    }
    /// Looks again for up to 0.8 seconds and says what is different: a press that did nothing is never just "done".
    private func changes(_ target: Target, _ element: AXUIElement?, _ before: State) -> (value: NativeRPCValue, note: String) {
        var now = before
        for _ in 0..<8 {
            Thread.sleep(forTimeInterval: 0.1)
            now = state(target, element)
            if now.there != before.there || now.minimized != before.minimized || now.value != before.value || now.enabled != before.enabled || now.title != before.title || now.windows != before.windows { break }
        }
        var fields: [NativeRPCValue.Field] = []
        if now.there {
            if let value = now.value, value != before.value { fields.append(.init("value", .string(String(value.prefix(200))))) }
            if let enabled = now.enabled, enabled != before.enabled { fields.append(.init("enabled", .bool(enabled))) }
            if let minimized = now.minimized, minimized != before.minimized { fields.append(.init("minimized", .bool(minimized))) }
            if let title = now.title, title != before.title { fields.append(.init("title", .string(title))) }
        } else if before.there { fields.append(.init("closed", .bool(true))) }
        let fresh = X.windows(of: target.pid).filter { !before.windows.contains($0.number) && $0.frame.width >= 40 && $0.frame.height >= 20 }
        if !fresh.isEmpty { fields.append(.init("newWindows", .array(fresh.prefix(5).map { .object([.init("id", .string(BackendMacAppTarget.window($0.number).id)), .init("title", .string($0.title))]) }))) }
        return (.object(fields), fields.isEmpty ? "It was sent. Nothing that can be read here has changed; look with devices_tree or devices_screenshot." : "")
    }

    // MARK: Writing

    private func write(_ target: Target, text: String?, key: String?, modifiers: [String], _ stop: Stop) throws -> BackendMacAppDone {
        let field = currentField(target)
        let role = field.flatMap { X.string($0, kAXRoleAttribute) }, subrole = field.flatMap { X.string($0, kAXSubroleAttribute) }
        try guardTouch(field, role: role ?? "AXTextField", subrole: subrole, target)
        var way = BackendMacAppWay.quiet, note = "", restKey = key, realText: String?, unsure: Rules.Written?
        // The last write here was accepted without any effect, and it still reads the same: this time real keys.
        let deaf = field.flatMap { field in silent.map { CFEqual($0.field, field) && $0.reads == X.string(field, kAXValueAttribute) ?? "" } } ?? false
        silent = nil
        if let text, !text.isEmpty {
            var written = Rules.Written.untouched
            if let field, !deaf { written = put(text, into: field) }
            switch written {
            case .took: note = "The field holds the text."
            case .untouched: realText = text
            case .changed, .silent: unsure = written
            }
        }
        let before = state(target, nil)
        // A key without its real key; not after text that still has to go out as keys, or the order would turn round.
        if unsure == nil, realText == nil, !deaf, let key, modifiers.isEmpty {
            let written = try quietKey(key, field, role, target)
            switch written {
            case .took: restKey = nil
            case .untouched: break
            case .changed, .silent: unsure = written
            }
        }
        if let unsure, let field {
            settle()
            let reads = X.string(field, kAXValueAttribute)
            if unsure == .silent { silent = (field, reads ?? "") }
            var node = X.node(field, frame: X.frame(target.element) ?? target.frame)
            node.children = []
            return .init(app: target.app, title: target.title, way: .quiet, element: node, after: .object([.init("value", reads.map { .string(String($0.prefix(200))) } ?? .null)]),
                         note: Rules.unsure(unsure, reads: reads, key: text?.isEmpty == false ? key : nil), unsure: true)
        }
        if realText != nil || restKey != nil {
            way = .keys
            note = try keys(target, field, text: realText, key: restKey, modifiers: modifiers, stop)
        }
        settle()
        let after = key == nil ? (value: NativeRPCValue.object([]), note: "") : changes(target, nil, before)
        var node = field.map { X.node($0, frame: X.frame(target.element) ?? target.frame) }
        node?.children = []
        return .init(app: target.app, title: target.title, way: way, element: node, after: after.value, note: note)
    }

    /// Where the cursor is in this window: the app's own word, then the field tapped last, then the only field there is.
    private func currentField(_ target: Target) -> AXUIElement? {
        // Of several windows an app answers for its main one; naming this one does not bring the app forward.
        if let main = X.element(target.process, kAXMainWindowAttribute), X.number(main) != target.number, X.string(target.element, kAXRoleAttribute) == kAXWindowRole {
            AXUIElementSetAttributeValue(target.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let focused = X.element(target.process, kAXFocusedUIElementAttribute), X.isInside(focused, target.element, number: target.number),
           Rules.isField(X.string(focused, kAXRoleAttribute)) || X.settable(focused, kAXSelectedTextAttribute) || Rules.isSecret(role: X.string(focused, kAXRoleAttribute), subrole: X.string(focused, kAXSubroleAttribute)) { return focused }
        if let tapped = fields[target.number], X.string(tapped, kAXRoleAttribute) != nil { return tapped }
        var reader = X.Reader(frame: target.frame, everything: false)
        let nodes = DeviceTreeQuery.flatten(reader.window(target.element)).filter { Rules.isField($0.role) || $0.role == "AXSecureTextField" }
        if let marked = nodes.first(where: { $0.focused == true }) { return reader.elements[marked.ref] }
        let open = nodes.filter { $0.enabled != false && $0.role != "AXSecureTextField" }
        return open.count == 1 ? reader.elements[open[0].ref] : nil
    }
    /// Writes at the cursor and reads the field again, for up to 1.5 seconds: a web page may show it late. Only one write
    /// is ever accepted; the second way is for a field that refused the first.
    private func put(_ text: String, into field: AXUIElement) -> Rules.Written {
        let before = X.string(field, kAXValueAttribute) ?? ""
        let range = X.range(field, kAXSelectedTextRangeAttribute)
        let whole = Rules.inserted(text, into: before, at: range)
        func written(_ error: AXError) -> Rules.Written {
            let accepted = X.sent(error) // no answer in time may still arrive
            var now = Rules.Written.untouched
            for turn in 0..<30 {
                if turn > 0 { Thread.sleep(forTimeInterval: 0.05) }
                now = Rules.written(text, before: before, after: X.string(field, kAXValueAttribute) ?? "", expected: whole, accepted: accepted)
                if now == .took || now == .untouched { break }
            }
            return now
        }
        if X.settable(field, kAXSelectedTextAttribute) {
            let first = written(AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString))
            if first != .untouched { return first }
        }
        guard X.settable(field, kAXValueAttribute) else { return .untouched }
        let second = written(AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, whole as CFString))
        if second == .took, let range { X.setRange(field, kAXSelectedTextRangeAttribute, NSRange(location: range.location + (text as NSString).length, length: 0)) }
        return second
    }
    /// return, escape, delete and select-all have a meaning Accessibility can carry; the others need the key ("untouched").
    private func quietKey(_ key: String, _ field: AXUIElement?, _ role: String?, _ target: Target) throws -> Rules.Written {
        func pressed(_ button: AXUIElement) throws -> Rules.Written {
            try guardTouch(button, role: X.string(button, kAXRoleAttribute), subrole: X.string(button, kAXSubroleAttribute), target)
            return X.sent(AXUIElementPerformAction(button, kAXPressAction as CFString)) ? .took : .untouched
        }
        switch key {
        case "return", "enter":
            if let field, role == kAXTextAreaRole { return put("\n", into: field) }
            if let field, X.actions(field).contains(kAXConfirmAction), X.sent(AXUIElementPerformAction(field, kAXConfirmAction as CFString)) { return .took }
            guard let button = X.element(target.element, kAXDefaultButtonAttribute), X.bool(button, kAXEnabledAttribute) != false else { return .untouched }
            return try pressed(button)
        case "escape":
            guard let button = X.element(target.element, kAXCancelButtonAttribute) else { return .untouched }
            return try pressed(button)
        case "select-all":
            guard let field, let text = X.string(field, kAXValueAttribute) else { return .untouched }
            let whole = NSRange(location: 0, length: (text as NSString).length)
            return X.setRange(field, kAXSelectedTextRangeAttribute, whole) && X.range(field, kAXSelectedTextRangeAttribute) == whole ? .took : .untouched
        case "delete":
            guard let field, let text = X.string(field, kAXValueAttribute), let range = X.range(field, kAXSelectedTextRangeAttribute), X.settable(field, kAXSelectedTextAttribute) else { return .untouched }
            if range.length == 0 {
                guard range.location > 0, range.location <= (text as NSString).length else { return range.location == 0 ? .took : .untouched }
                guard X.setRange(field, kAXSelectedTextRangeAttribute, (text as NSString).rangeOfComposedCharacterSequence(at: range.location - 1)) else { return .untouched }
            }
            guard X.sent(AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, "" as CFString)) else { return .untouched }
            // As with text: a slow field is not sent the key a second time.
            for _ in 0..<30 {
                if X.string(field, kAXValueAttribute) != text { return .took }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return .silent
        default: return .untouched
        }
    }

    // MARK: Scrolling

    private func scrolled(_ target: Target, _ direction: String, _ stop: Stop) throws -> BackendMacAppDone {
        var reader = X.Reader(frame: target.frame, everything: false)
        // The largest scrolling area on the screen is the one meant.
        let area = DeviceTreeQuery.flatten(reader.window(target.element)).filter { $0.role == "AXScrollArea" }
            .max { ($0.usableFrame?.area ?? 0) < ($1.usableFrame?.area ?? 0) }
        let vertical = direction == "up" || direction == "down"
        // "up" is the way the finger travels: it shows what is further down.
        let further = direction == "up" || direction == "left"
        if let area, let element = reader.elements[area.ref] {
            let bar = X.element(element, vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute)
            let before = bar.flatMap { X.number($0, kAXValueAttribute) }
            func moved() -> Double? {
                for _ in 0..<6 {
                    if let now = bar.flatMap({ X.number($0, kAXValueAttribute) }), now != before { return now }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                return nil
            }
            func done(_ now: Double) -> BackendMacAppDone {
                .init(app: target.app, title: target.title, way: .quiet, element: area, after: .object([.init("position", .number((now * 1000).rounded() / 1000))]))
            }
            let action = vertical ? (further ? "AXScrollDownByPage" : "AXScrollUpByPage") : (further ? "AXScrollRightByPage" : "AXScrollLeftByPage")
            if X.actions(element).contains(action), X.sent(AXUIElementPerformAction(element, action as CFString)), let now = moved() { return done(now) }
            if let bar, let before {
                if further ? before >= 1 : before <= 0 { return .init(app: target.app, title: target.title, way: .quiet, element: area, note: "It is already at the \(vertical ? (further ? "bottom" : "top") : (further ? "right" : "left")) end.") }
                // One page: the share of the whole that is seen. Without that, a tenth.
                let inside = X.elements(element, kAXContentsAttribute).compactMap(X.frame).map { vertical ? $0.height : $0.width }.max() ?? 0
                let seen = (X.frame(element).map { vertical ? $0.height : $0.width }) ?? 0
                let page = inside > seen && seen > 0 ? min(1, seen * 0.9 / (inside - seen)) : 0.1
                let next = min(1, max(0, before + (further ? page : -page)))
                if AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, next as CFNumber) == .success, let now = moved() { return done(now) }
            }
        }
        // No handle: the wheel, over the middle of that area.
        let box = area?.usableFrame.map { CGRect(x: target.frame.minX + $0.x * target.frame.width, y: target.frame.minY + $0.y * target.frame.height, width: $0.width * target.frame.width, height: $0.height * target.frame.height) } ?? target.frame
        let spot = CGPoint(x: box.midX, y: box.midY)
        let note = try really(target, at: spot, stop) { frame in
            let x = (spot.x - frame.minX) / frame.width, y = (spot.y - frame.minY) / frame.height, share = 0.6 * (further ? -1.0 : 1.0)
            BackendMacReachInput.postNow(.scroll(x: x, y: y, dx: vertical ? 0 : share, dy: vertical ? share : 0), bounds: frame)
            Thread.sleep(forTimeInterval: 0.3)
        }
        return .init(app: target.app, title: target.title, way: .pointer, element: area, note: note)
    }

    // MARK: The real pointer and the real keys

    private func click(_ node: DeviceNode?, _ element: AXUIElement?, _ target: Target, at point: CGPoint, hold: Bool, _ stop: Stop) throws -> BackendMacAppDone {
        try guardTouch(element, role: node?.role, subrole: element.flatMap { X.string($0, kAXSubroleAttribute) }, target)
        let before = state(target, element)
        var after: (value: NativeRPCValue, note: String) = (.object([]), "")
        let note = try really(target, at: point, stop) { [self] frame in
            let x = (point.x - frame.minX) / frame.width, y = (point.y - frame.minY) / frame.height
            BackendMacReachInput.postNow(hold ? .secondaryTap(x: x, y: y) : .tap(x: x, y: y, holdMilliseconds: nil), bounds: frame)
            Thread.sleep(forTimeInterval: 0.15)
            after = changes(target, element, before)
            if let element, Rules.isField(X.string(element, kAXRoleAttribute)) { fields[target.number] = element }
        }
        return .init(app: target.app, title: target.title, way: .pointer, element: node, after: after.value, note: [after.note, note].filter { !$0.isEmpty }.joined(separator: " "))
    }

    private func keys(_ target: Target, _ field: AXUIElement?, text: String?, key: String?, modifiers: [String], _ stop: Stop) throws -> String {
        var typed = 0, stopped = false
        let note = try really(target, at: nil, stop) { [self] frame in
            if let field { AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue); Thread.sleep(forTimeInterval: 0.05) }
            func check() throws {
                try guardPrompts(at: nil)
                if IsSecureEventInputEnabled() { throw Self.refused(Rules.forHim(X.secureTyping() ?? target.app, "a password is being typed (macOS has secure typing on)")) }
                guard let focus = X.element(target.process, kAXFocusedUIElementAttribute) else { return }
                try guardTouch(focus, role: X.string(focus, kAXRoleAttribute), subrole: X.string(focus, kAXSubroleAttribute), target)
            }
            func mayType() throws {
                do { try check() } catch let error as NativeRPCError where typed > 0 {
                    throw NativeRPCError(code: error.code, message: error.message.replacingOccurrences(of: "Nothing was done.", with: "\(typed) of \(text?.count ?? 0) characters were typed before that, and nothing after it."))
                }
            }
            var rest = Substring(text ?? "")
            while !rest.isEmpty {
                try mayType()
                // His hands are quiet, yet his window could come forward by itself: a piece at a time, never into another app.
                guard X.bool(target.process, kAXFrontmostAttribute) == true else { stopped = true; return }
                let piece = String(rest.prefix(160))
                BackendMacReachInput.postNow(.type(piece), bounds: frame)
                typed += piece.count; rest = rest.dropFirst(160)
                Thread.sleep(forTimeInterval: 0.05 + Double(piece.count) / 1500)
            }
            if let key {
                try mayType()
                guard X.bool(target.process, kAXFrontmostAttribute) == true else { stopped = true; return }
                BackendMacReachInput.postNow(modifiers.isEmpty ? .key(key) : .shortcut(key, modifiers: modifiers), bounds: frame)
            }
            Thread.sleep(forTimeInterval: 0.2)
        }
        if stopped { throw NativeRPCError(code: "try-again", message: "Another window came to the front, so typing stopped after \(typed) of \(text?.count ?? 0) characters. Read the field with devices_find before sending the rest.") }
        return note
    }

    private struct Before { let app: NSRunningApplication?, window: AXUIElement?, pointer: CGPoint? }
    /// `to` is the app whose open menu keeps his window waiting.
    private struct Debt { let before: Before, to: pid_t, madeAt: Double }
    /// The debt, if it still holds; an old one is forgotten here and never takes the front from him later.
    private func debt() -> Before? {
        guard let debt = owed else { return nil }
        if Rules.stillOwed(to: debt.to, front: NSWorkspace.shared.frontmostApplication?.processIdentifier, madeAt: debt.madeAt, now: ProcessInfo.processInfo.systemUptime, sinceHisInput: X.sinceClickOrKey()) { return debt.before }
        owed = nil
        return nil
    }

    /// Waits for his hands, brings the window forward, checks once more, acts, and gives everything back.
    private func really(_ target: Target, at point: CGPoint?, _ stop: Stop, why: String? = nil, _ act: (CGRect) throws -> Void) throws -> String {
        guard Rules.waitForPause(idle: X.idle, now: { ProcessInfo.processInfo.systemUptime }, sleep: { Thread.sleep(forTimeInterval: $0) }, cancelled: { stop.isSet }) else {
            if stop.isSet { throw CancellationError() }
            throw NativeRPCError(code: "try-again", message: Rules.busy)
        }
        let front = NSWorkspace.shared.frontmostApplication
        let before = debt() ?? Before(app: front, window: front.flatMap { $0.processIdentifier == getpid() ? nil : X.element(AXUIElementCreateApplication($0.processIdentifier), kAXFocusedWindowAttribute) },
                                     pointer: CGEvent(source: nil)?.location)
        owed = nil
        guard forward(target) else {
            giveBack(before, target, pointer: false)
            throw Self.refused("macOS did not let “\(target.app) · \(target.title)” come to the front, so nothing was clicked or typed: it would have landed in another window.")
        }
        let frame = X.frame(target.element) ?? target.frame
        if let point {
            do {
                guard frame.contains(point) else { throw Self.refused("That spot is outside the window now. Nothing was clicked. Read the window again.") }
                guard let top = Rules.onTop(at: point, of: X.windows().filter(\.onScreen).map(\.asLayer)), top.pid == target.pid else {
                    let name = Rules.onTop(at: point, of: X.windows().filter(\.onScreen).map(\.asLayer)).flatMap { X.window($0.number)?.app } ?? "another window"
                    throw Self.refused("\(name) lies over that spot of “\(target.app) · \(target.title)” and stays on top. Nothing was clicked.")
                }
                try guardPrompts(at: point)
                try guardSpot(point, target)
            } catch { giveBack(before, target, pointer: false); throw error }
        }
        do { try act(frame) } catch { giveBack(before, target, pointer: point != nil); throw error }
        // A menu closes when its app leaves the front: it stays open for the next step, which then gives his window back.
        if X.menuIsOpen(target.pid) {
            if let at = before.pointer { CGWarpMouseCursorPosition(at) }
            owed = Debt(before: before, to: target.pid, madeAt: ProcessInfo.processInfo.systemUptime)
            return "A menu is open in this window now. Choose in it with devices_tap and the item's name; his window comes back to the front after that."
        }
        giveBack(before, target, pointer: point != nil)
        return why ?? "This app gives no other handle here, so its window came to the front for a moment. His window\(point == nil ? " is" : " and pointer are") back."
    }
    private func forward(_ target: Target) -> Bool {
        if X.bool(target.element, kAXMinimizedAttribute) == true { AXUIElementSetAttributeValue(target.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse); Thread.sleep(forTimeInterval: 0.4) }
        AXUIElementSetAttributeValue(target.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(target.element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(target.process, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for turn in 0..<30 {
            if X.bool(target.process, kAXFrontmostAttribute) == true, X.window(target.number)?.onScreen == true { Thread.sleep(forTimeInterval: 0.08); return true }
            if turn == 10 { NSRunningApplication(processIdentifier: target.pid)?.activate(options: []) }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
    private func giveBack(_ before: Before, _ target: Target, pointer: Bool) {
        if pointer, let at = before.pointer { CGWarpMouseCursorPosition(at); CGAssociateMouseAndMouseCursorPosition(1) }
        guard let app = before.app, !app.isTerminated else { return }
        if app.processIdentifier == getpid() {
            // Terminal Deck hands the front away again unless somebody asked for it (NativeFrontGuard): this is his window coming back.
            let reason = "his window, after an agent's step in " + target.app
            DispatchQueue.main.async { MainActor.assumeIsolated { NativeFrontGuard.expect(reason) } }
            return
        }
        let process = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(process, 1)
        if let window = before.window { AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
        if app.processIdentifier != target.pid { AXUIElementSetAttributeValue(process, kAXFrontmostAttribute as CFString, kCFBooleanTrue) }
    }
    /// After a quiet step: his window comes back when an earlier real click left a menu open and that is chosen now.
    private func settle() {
        guard debt() != nil else { return }
        Thread.sleep(forTimeInterval: 0.25)
        if X.shown().contains(where: { $0.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) }) { return }
        guard let before = debt() else { return }
        owed = nil
        guard let app = before.app, let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != app.processIdentifier else { return }
        giveBack(before, .init(number: 0, pid: front.processIdentifier, app: "", bundleID: "", title: "", element: AXUIElementCreateSystemWide(), process: AXUIElementCreateSystemWide(), frame: .zero), pointer: false)
    }
}

/// Plain calls into Accessibility and the window list. Nothing here decides anything.
enum NativeMacAppAccess {
    struct Window: Sendable {
        let number: UInt32, pid: pid_t, app: String, bundleID: String, program: String, title: String
        let frame: CGRect, layer: Int, alpha: Double, onScreen: Bool, regular: Bool
        var asLayer: BackendMacAppRules.Layer { .init(number: number, pid: pid, layer: layer, frame: frame, alpha: alpha) }
    }

    // MARK: The window list

    private static func parse(_ rows: [[String: Any]]) -> [Window] {
        var owners: [pid_t: (name: String, bundle: String, regular: Bool)] = [:]
        return rows.compactMap { row in
            guard let number = row[kCGWindowNumber as String] as? UInt32, let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                  let box = row[kCGWindowBounds as String] as? [String: Any], let frame = CGRect(dictionaryRepresentation: box as CFDictionary) else { return nil }
            let program = row[kCGWindowOwnerName as String] as? String ?? ""
            let owner = owners[pid] ?? {
                let running = NSRunningApplication(processIdentifier: pid)
                return (running?.localizedName ?? program, running?.bundleIdentifier ?? "", running.map { $0.activationPolicy != .prohibited } ?? false)
            }()
            owners[pid] = owner
            return Window(number: number, pid: pid, app: owner.name, bundleID: owner.bundle, program: program, title: row[kCGWindowName as String] as? String ?? "", frame: frame,
                          layer: row[kCGWindowLayer as String] as? Int ?? 0, alpha: row[kCGWindowAlpha as String] as? Double ?? 1,
                          onScreen: row[kCGWindowIsOnscreen as String] as? Bool ?? false, regular: owner.regular)
        }
    }
    /// Front to back; the ones away from the screen after those on it.
    static func windows() -> [Window] {
        let shown = shown()
        let seen = Set(shown.map(\.number))
        let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return shown + parse(all.filter { !seen.contains($0[kCGWindowNumber as String] as? UInt32 ?? 0) && ($0[kCGWindowLayer as String] as? Int ?? 0) == 0 })
    }
    /// Only what is on the screen now, front to back, at every height.
    static func shown() -> [Window] { parse(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []) }
    static func windows(of pid: pid_t) -> [Window] {
        parse((CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []).filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid })
    }
    static func window(_ number: UInt32) -> Window? {
        // By its number, also when it is minimized.
        var raw = UnsafeRawPointer(bitPattern: UInt(number))
        guard let one = CFArrayCreate(nil, &raw, 1, nil) else { return nil }
        return parse(CGWindowListCreateDescriptionFromArray(one) as? [[String: Any]] ?? []).first { $0.number == number }
    }
    static func program(_ pid: pid_t) -> (bundleID: String?, name: String?) {
        if let running = NSRunningApplication(processIdentifier: pid), let bundle = running.bundleIdentifier { return (bundle, running.localizedName) }
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return (nil, nil) }
        let url = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        // …/Name.xpc/Contents/MacOS/Name
        let bundle = Bundle(url: url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())?.bundleIdentifier
        return (bundle, url.lastPathComponent)
    }
    static func application(_ wanted: String) -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: wanted) { return url }
        let name = wanted.lowercased().hasSuffix(".app") ? wanted : wanted + ".app"
        let folders = ["/Applications", "/System/Applications", "/Applications/Utilities", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications", "/System/Library/CoreServices"]
        return folders.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Seconds since he last touched the keyboard, mouse or trackpad; none while he holds a button down.
    static func idle() -> Double {
        if CGEventSource.buttonState(.combinedSessionState, button: .left) || CGEventSource.buttonState(.combinedSessionState, button: .right) { return 0 }
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }
    /// Seconds since the last click or key; moving the pointer does not count.
    static func sinceClickOrKey() -> Double {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown].map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }
    /// The app that has secure typing on.
    static func secureTyping() -> String? {
        guard let pid = (CGSessionCopyCurrentDictionary() as? [String: Any])?["kCGSSessionSecureInputPID"] as? pid_t, pid > 0 else { return nil }
        return program(pid).name
    }

    // MARK: Accessibility values

    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
    static func string(_ element: AXUIElement, _ attribute: String) -> String? { copy(element, attribute) as? String }
    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? { copy(element, attribute) as? Bool }
    static func number(_ element: AXUIElement, _ attribute: String) -> Double? { (copy(element, attribute) as? NSNumber)?.doubleValue }
    static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }
    static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] { NativeMacScreenElements.elements(element, attribute) }
    static func frame(_ element: AXUIElement) -> CGRect? { NativeMacScreenElements.frame(element) }
    static func element(_ process: AXUIElement, at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        return AXUIElementCopyElementAtPosition(process, Float(point.x), Float(point.y), &hit) == .success ? hit : nil
    }
    static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var can = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, attribute as CFString, &can) == .success && can.boolValue
    }
    static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success ? names as? [String] ?? [] : []
    }
    static func enabled(_ element: AXUIElement, within seconds: Double) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while bool(element, kAXEnabledAttribute) == false { if Date() >= end { return false }; Thread.sleep(forTimeInterval: 0.05) }
        return true
    }
    /// The menus an item lies in, the one in the menu bar first.
    static func menusAbove(_ item: AXUIElement) -> [AXUIElement] {
        var menus: [AXUIElement] = [], next = element(item, kAXParentAttribute)
        while let here = next, menus.count < 6 {
            let role = string(here, kAXRoleAttribute)
            if role == kAXMenuItemRole || role == kAXMenuBarItemRole { menus.insert(here, at: 0) }
            if role == kAXMenuBarItemRole || role == kAXApplicationRole || role == nil { break }
            next = element(here, kAXParentAttribute)
        }
        return menus
    }
    static func menuIsOpen(_ pid: pid_t) -> Bool {
        windows(of: pid).contains { $0.layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) }
    }
    /// A chosen menu fades by itself within half a second; one that stays is closed.
    static func closeMenu(_ bar: AXUIElement, of pid: pid_t) {
        for turn in 0..<24 where menuIsOpen(pid) {
            if turn == 12 { for menu in elements(bar, kAXChildrenAttribute) { AXUIElementPerformAction(menu, kAXCancelAction as CFString) } }
            Thread.sleep(forTimeInterval: 0.05)
        }
    }
    /// An app that opens a dialog or a menu answers only after it closes: "cannot complete" is then a press that arrived.
    static func sent(_ error: AXError) -> Bool { error == .success || error == .cannotComplete }
    static func range(_ element: AXUIElement, _ attribute: String) -> NSRange? {
        guard let value = copy(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(unsafeDowncast(value, to: AXValue.self), .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }
    static func move(_ element: AXUIElement, to frame: CGRect) -> Bool {
        var origin = frame.origin, size = frame.size
        guard let at = AXValueCreate(.cgPoint, &origin), let large = AXValueCreate(.cgSize, &size) else { return false }
        let moved = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, at) == .success
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, large) == .success && moved
    }
    @discardableResult static func setRange(_ element: AXUIElement, _ attribute: String, _ range: NSRange) -> Bool {
        var raw = CFRange(location: range.location, length: range.length)
        guard let value = AXValueCreate(.cfRange, &raw) else { return false }
        return AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
    }
    /// The words for a value; nil for a password, which is never asked for.
    static func value(_ element: AXUIElement, role: String?, subrole: String?) -> String? {
        guard !BackendMacAppRules.isSecret(role: role, subrole: subrole), let raw = copy(element, kAXValueAttribute) else { return nil }
        if let text = raw as? String { return text }
        guard let number = raw as? NSNumber else { return nil }
        if ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle", "AXMenuItem"].contains(role ?? "") || subrole == "AXSwitch" { return number.intValue == 0 ? "off" : number.intValue == 1 ? "on" : "mixed" }
        return number.stringValue
    }

    // MARK: Windows

    /// macOS's own number for an Accessibility window. Not in the public headers; without it the place and title decide.
    private static let numberOf: (@convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError).self)
    }()
    static func number(_ element: AXUIElement) -> UInt32? {
        var number: UInt32 = 0
        return numberOf?(element, &number) == .success && number > 0 ? number : nil
    }
    /// The windows Accessibility knows of an app, the minimized ones among them.
    static func numbers(_ pid: pid_t) -> Set<UInt32> {
        let process = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(process, 0.4)
        return Set(elements(process, kAXWindowsAttribute).compactMap(number))
    }
    static func element(of window: Window, in process: AXUIElement) -> AXUIElement? {
        let tops = elements(process, kAXWindowsAttribute)
        let sheets = tops.flatMap { elements($0, kAXChildrenAttribute).filter { ["AXSheet", "AXDrawer"].contains(string($0, kAXRoleAttribute) ?? "") } }
        if let exact = (tops + sheets).first(where: { number($0) == window.number }) { return exact }
        // Without the number: one window at exactly this place, and of several the one with this title.
        let near = (tops + sheets).filter { candidate in
            guard number(candidate) == nil, let frame = frame(candidate) else { return false }
            return abs(frame.minX - window.frame.minX) < 2 && abs(frame.minY - window.frame.minY) < 2 && abs(frame.width - window.frame.width) < 2 && abs(frame.height - window.frame.height) < 2
        }
        return near.count == 1 ? near[0] : near.first { string($0, kAXTitleAttribute) == window.title }
    }
    static func isInside(_ element: AXUIElement, _ window: AXUIElement, number wanted: UInt32) -> Bool {
        if let owner = self.element(element, kAXWindowAttribute) { return CFEqual(owner, window) || number(owner) == wanted }
        return number(element) == wanted
    }

    /// One element as the tools list it; `frame` is its window's.
    static func node(_ element: AXUIElement, frame window: CGRect, ref: String = "e") -> DeviceNode {
        var raw: CFArray?
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, "AXIdentifier", kAXEnabledAttribute, kAXFocusedAttribute, kAXPlaceholderValueAttribute]
        AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
        let values = raw as? [Any] ?? []
        func text(_ index: Int) -> String? { index < values.count ? (values[index] as? String).flatMap { $0.isEmpty ? nil : $0 } : nil }
        func flag(_ index: Int) -> Bool? { index < values.count ? values[index] as? Bool : nil }
        let role = text(0) ?? "", subrole = text(1) ?? "", secret = BackendMacAppRules.isSecret(role: role, subrole: subrole)
        var node = DeviceNode(ref: ref, role: secret ? "AXSecureTextField" : subrole == "AXSwitch" ? "AXSwitch" : role, label: text(2) ?? text(3), identifier: text(4), placeholder: text(7), enabled: flag(5), focused: flag(6))
        node.valueRedacted = secret
        if let title = text(2), let more = text(3), more != title { node.title = more }
        switch subrole {
        case "AXCloseButton": node.label = "Close window"
        case "AXMinimizeButton": node.label = "Minimize window"
        case "AXZoomButton", "AXFullScreenButton": node.label = "Zoom window"
        default: break
        }
        if role == "AXStaticText" { node.text = value(element, role: role, subrole: subrole) }
        else if !secret, ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXSlider", "AXIncrementor", "AXMenuButton", "AXDisclosureTriangle", "AXSwitch", "AXLevelIndicator", "AXProgressIndicator", "AXDateTimeArea"].contains(role) {
            node.value = value(element, role: role, subrole: subrole)
        }
        // A control without words of its own is called by the label beside it.
        if node.label == nil, let beside = self.element(element, kAXTitleUIElementAttribute) { node.label = string(beside, kAXValueAttribute) ?? string(beside, kAXTitleAttribute) }
        if node.placeholder == nil, let label = node.label, label.hasSuffix("…") || label.hasSuffix("...") { node.placeholder = BackendMacAppRules.plainName(label) }
        if let box = frame(element), window.width > 0, window.height > 0, box.width > 0, box.height > 0 {
            node.frame = NormRect(x: (box.minX - window.minX) / window.width, y: (box.minY - window.minY) / window.height, width: box.width / window.width, height: box.height / window.height)
        }
        return node
    }

    /// Reads one window (and its app's menus) within a fixed time and number of elements, and says when it stopped early.
    struct Reader {
        let frame: CGRect, everything: Bool
        private(set) var elements: [String: AXUIElement] = [:]
        private(set) var selected: Set<String> = []
        private(set) var cut = false
        private var left = 3_000, count = 0, deadline: Date

        init(frame: CGRect, everything: Bool, seconds: Double? = nil) { self.frame = frame; self.everything = everything; deadline = Date().addingTimeInterval(seconds ?? (everything ? 9 : 5)) }

        private mutating func ref(_ element: AXUIElement, _ kind: String) -> String { count += 1; let ref = kind + String(count); elements[ref] = element; return ref }
        mutating func window(_ element: AXUIElement) -> DeviceNode { visit(element, 0, nil) ?? DeviceNode(ref: "w", role: "AXWindow") }

        /// `seen` is the part of the window its scrolling areas leave open: what lies outside is scrolled away.
        private mutating func visit(_ element: AXUIElement, _ depth: Int, _ seen: NormRect?) -> DeviceNode? {
            guard depth < 60 else { return nil }
            guard left > 0, Date() < deadline else { cut = true; return nil }
            left -= 1
            var node = NativeMacAppAccess.node(element, frame: frame, ref: ref(element, "e"))
            node.frame = BackendMacAppRules.shown(node.frame, in: seen)
            // Columns repeat the cells of the rows; a menu in the window belongs to its button.
            if node.role == "AXColumn" { return nil }
            if node.role == "AXRow" || node.role == "AXCell", bool(element, kAXSelectedAttribute) == true { selected.insert(node.ref); node.value = "selected" }
            var children = NativeMacAppAccess.elements(element, kAXChildrenAttribute)
            if ["AXTable", "AXOutline", "AXList"].contains(node.role ?? ""), !everything {
                // A long list: what is on the screen, not ten thousand rows.
                let shown = NativeMacAppAccess.elements(element, node.role == "AXList" ? kAXVisibleChildrenAttribute : kAXVisibleRowsAttribute)
                if !shown.isEmpty, shown.count < children.count { children = shown }
            }
            let inside = node.role == "AXScrollArea" ? node.frame ?? seen : seen
            node.children = children.compactMap { visit($0, depth + 1, inside) }
            return node
        }
        /// Menus standing open in the app that are not part of a window (a right-click menu).
        mutating func openMenus(_ process: AXUIElement) -> [DeviceNode] {
            NativeMacAppAccess.elements(process, kAXChildrenAttribute).filter { string($0, kAXRoleAttribute) == kAXMenuRole }.compactMap { visit($0, 1, nil) }
        }
        /// Every item under its whole path. The Apple menu is macOS's own (Restart, Shut Down, Log Out), not the app's.
        mutating func menuBar(_ process: AXUIElement) -> DeviceNode {
            var bar = DeviceNode(ref: "menus", role: "AXMenuBar"), room = 1_500
            let end = Date().addingTimeInterval(5)
            guard let element = NativeMacAppAccess.element(process, kAXMenuBarAttribute) else { return bar }
            func items(_ parent: AXUIElement) -> [AXUIElement] {
                NativeMacAppAccess.elements(parent, kAXChildrenAttribute).flatMap { string($0, kAXRoleAttribute) == kAXMenuRole ? NativeMacAppAccess.elements($0, kAXChildrenAttribute) : [] }
            }
            func add(_ parent: AXUIElement, _ path: [String], _ into: inout [DeviceNode], _ reader: inout Reader) {
                for item in items(parent) {
                    guard room > 0, Date() < end else { reader.cut = true; return }
                    room -= 1
                    guard let title = string(item, kAXTitleAttribute), !title.isEmpty else { continue }
                    let whole = path + [title]
                    let mark = string(item, kAXMenuItemMarkCharAttribute)?.isEmpty == false
                    into.append(BackendMacAppRules.menuNode(ref: reader.ref(item, "m"), path: whole, enabled: bool(item, kAXEnabledAttribute), checked: mark))
                    if path.count < 4 { add(item, whole, &into, &reader) }
                }
            }
            for top in NativeMacAppAccess.elements(element, kAXChildrenAttribute).dropFirst() {
                guard let title = string(top, kAXTitleAttribute), !title.isEmpty else { continue }
                var children: [DeviceNode] = []
                add(top, [title], &children, &self)
                bar.children.append(DeviceNode(ref: ref(top, "m"), role: "AXMenuBarItem", label: title, children: children))
            }
            return bar
        }
    }
}
