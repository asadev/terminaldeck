import Foundation
import TerminalDeckNativeCore

// The windows of the apps on this Mac, for Hoot and for a key that stands in for Hoot (26 Dec). The rules only: what an
// id looks like, what no agent may ever touch, which handle of an element is used, and when a real click may go out.
// NativeMacAppWindows (the app) reads and acts by them; BackendDeckToolsMacAppWindows is the way in for the tools.

/// What the devices_ tools accept beside phones and displays.
public enum BackendMacAppTarget: Equatable, Sendable {
    case window(UInt32)
    /// A bundle id; an app's name works as well.
    case app(String)

    public static let windowPrefix = "mac:window:", appPrefix = "mac:app:"
    /// Nil for every other id ("mac:main", "mac:app" for this app's own front window, "ios:…").
    public static func parse(_ id: String?) -> Self? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if id.hasPrefix(windowPrefix) {
            let digits = id.dropFirst(windowPrefix.count)
            guard !digits.isEmpty, digits.allSatisfy(\.isASCII), let number = UInt32(digits), number > 0 else { return nil }
            return .window(number)
        }
        if id.hasPrefix(appPrefix) {
            let name = String(id.dropFirst(appPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.count <= 200, !name.hasPrefix("."), !name.contains(where: { "/:\0\n".contains($0) }) else { return nil }
            return .app(name)
        }
        return nil
    }
    public static func looksLikeOne(_ id: String?) -> Bool { id?.hasPrefix(windowPrefix) == true || id?.hasPrefix(appPrefix) == true }
    public var id: String {
        switch self {
        case .window(let number): return Self.windowPrefix + String(number)
        case .app(let name): return Self.appPrefix + name
        }
    }
}

/// Which way a step was done; the answer and the activity log say it in these words.
public enum BackendMacAppWay: String, Sendable {
    case quiet = "without the pointer", pointer = "with the pointer", keys = "with real keys"
}

public struct BackendMacAppReading: Sendable {
    public var app: String, title: String
    /// The window's elements; positions are fractions of the window.
    public var root: DeviceNode
    /// The app's menu items, each under its whole path ("File > Save"). Empty unless asked for.
    public var menus: DeviceNode
    public var truncated: Bool
    public init(app: String, title: String, root: DeviceNode, menus: DeviceNode, truncated: Bool) {
        self.app = app; self.title = title; self.root = root; self.menus = menus; self.truncated = truncated
    }
}

/// What a step did, after looking again.
public struct BackendMacAppDone: Sendable {
    public var app: String, title: String
    public var way: BackendMacAppWay
    public var element: DeviceNode?
    /// What is different now ("value", "newWindows", "closed"), empty when nothing readable changed.
    public var after: NativeRPCValue
    public var note: String
    /// The text was sent once and the field does not read as asked: nothing more went out, the key neither.
    public var unsure: Bool
    public init(app: String, title: String, way: BackendMacAppWay, element: DeviceNode? = nil, after: NativeRPCValue = .object([]), note: String = "", unsure: Bool = false) {
        self.app = app; self.title = title; self.way = way; self.element = element; self.after = after; self.note = note; self.unsure = unsure
    }
}

/// The app side. Every action checks `BackendMacAppRules` immediately before it touches anything.
public protocol BackendMacAppWindowService: Sendable {
    func list() async -> [NativeRPCValue]
    /// The app's name, for the log line; nil when the window is gone.
    func appName(_ window: UInt32) async -> String?
    func read(_ window: UInt32, everything: Bool, menus: Bool) async throws -> BackendMacAppReading
    func tap(_ window: UInt32, element: BackendDeckToolsMachinesDeviceRules.Selector, hold: Bool) async throws -> BackendMacAppDone
    func tap(_ window: UInt32, x: Double, y: Double, hold: Bool) async throws -> BackendMacAppDone
    func type(_ window: UInt32, text: String?, key: String?, modifiers: [String]) async throws -> BackendMacAppDone
    func press(_ window: UInt32, button: String) async throws -> BackendMacAppDone
    func scroll(_ window: UInt32, direction: String) async throws -> BackendMacAppDone
    /// Starts the app behind his windows and answers its name and its windows (rows as in `list`).
    func open(_ app: String) async throws -> (name: String, windows: [NativeRPCValue])
}

public enum BackendMacAppRules {
    public typealias Selector = BackendDeckToolsMachinesDeviceRules.Selector
    /// The three buttons every Mac window has. Phones have none of them.
    public static let windowButtons = ["close", "minimize", "zoom"]

    // MARK: Never by an agent

    /// macOS's own programs for passwords, permissions, app-opening warnings and payments (read off macOS 27.4).
    static let hisBundles = ["com.apple.securityagent", "com.apple.authorizationhost", "com.apple.loginwindow", "com.apple.localauthentication",
        "com.apple.tcc", "com.apple.usernotificationcenter", "com.apple.corelocationagent", "com.apple.coreservices.uiagent",
        "com.apple.accessibility.universalaccessauthwarn", "com.apple.passkit", "com.apple.servicespaymentangel", "com.apple.authkit",
        "com.apple.platformsso", "com.apple.security.keychain-circle-notification", "com.apple.escrowsecurityalert", "com.apple.netauthagent",
        "com.apple.wifi.wifiagent", "com.apple.iokit.iouiagent"]
    static let hisFamilies = ["com.apple.passkit", "com.apple.authkit", "com.apple.localauthentication", "com.apple.tcc"]
    static let hisPrograms: Set<String> = ["securityagent", "authorizationhost", "loginwindow", "coreautha", "authorizationpromptservice",
        "usernotificationcenter", "corelocationagent", "coreservicesuiagent", "universalaccessauthwarn", "servicespaymentangel",
        "authkituimacservice", "platformssouiagent", "keychain circle notification", "escrowsecurityalert", "netauthagent", "wifiagent", "iouiagent"]
    public static func isForHim(bundleID: String?, program: String?) -> Bool {
        let bundle = bundleID?.lowercased() ?? ""
        if hisBundles.contains(where: { bundle == $0 || bundle.hasPrefix($0 + ".") }) || hisFamilies.contains(where: { bundle.hasPrefix($0) }) { return true }
        // Some of them have no bundle id of their own. Another maker's app may be called what it likes.
        return (bundle.isEmpty || bundle.hasPrefix("com.apple.")) && program.map { hisPrograms.contains($0.lowercased()) } == true
    }
    public static func isSecret(role: String?, subrole: String?) -> Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }
    public static func isSystemSettings(_ bundleID: String?) -> Bool { bundleID?.lowercased() == "com.apple.systempreferences" }

    /// The privacy pages of System Settings. `chosen` is the row marked in its list on the left, when it can be read;
    /// "Accessibility" is a page of its own as well as a privacy page, and the marked row tells them apart, but only while
    /// the search field is empty: a search marks its result, whatever page that opens.
    static let privacyPages: Set<String> = ["privacy", "privacy & security", "privacy and security", "location services", "screen & system audio recording",
        "screen recording", "system audio recording only", "full disk access", "files & folders", "files and folders", "input monitoring", "accessibility",
        "automation", "app management", "developer tools", "camera", "microphone", "contacts", "calendars", "reminders", "photos", "bluetooth",
        "local network", "speech recognition", "media & apple music", "homekit", "home", "motion & fitness", "passkeys access for web browsers", "pasteboard",
        "remote desktop", "sensitive content warning", "analytics & improvements", "apple advertising", "extensions", "advanced", "filevault", "lockdown mode"]
    static let ordinaryPagesToo: Set<String> = ["accessibility", "bluetooth"]
    public static func isPrivacyPage(title: String, chosen: String?, searching: Bool, localName: String? = nil) -> Bool {
        func fold(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let names: Set<String> = ["privacy & security", "privacy and security", "privacy", localName.map(fold) ?? "privacy"]
        let page = fold(title), row = chosen.map(fold) ?? ""
        if names.contains(row) || names.contains(page) { return true }
        guard privacyPages.contains(page) else { return false }
        return searching || row != page || !ordinaryPagesToo.contains(page)
    }
    /// On a privacy page the list on the left, the menus and scrolling stay usable; switches and buttons are his.
    public static func isPrivacyControl(role: String?) -> Bool {
        !["AXRow", "AXCell", "AXOutline", "AXTable", "AXMenuItem", "AXMenuBarItem", "AXScrollArea", "AXSearchField"].contains(role ?? "")
    }

    public static func forHim(_ window: String, _ what: String) -> String {
        "This one is for him: \(what) (\(window)). Nothing was done. Tell him which window it is, and go on with other work."
    }
    public static let busy = "Not done yet: he is using the Mac, and this app needs a real click or real keys. Nothing was done. Send the same call again in a moment."
    public static let accessibilityMissing = "Terminal Deck may not read or use app windows yet: he switches on Accessibility for Terminal Deck in System Settings > Privacy & Security > Accessibility (Settings > Privacy in Terminal Deck shows it and opens it)."
    public static let locked = "The Mac is locked, so its windows cannot be seen or used. He has to unlock it first."
    public static let gone = "That window is not open any more, or it is on another desktop of his. Nothing was done. Call devices_list for the windows open now, or devices_open with mac:app:<bundle id>."
    public static func ownWindow(_ app: String) -> String {
        "\(app)'s own window is only for looking at. Nothing was done. Its own tools do what its buttons do: tools_describe lists them."
    }

    // MARK: Menu items as elements

    /// "File>Save As…" and "file › save as..." both mean "File > Save As".
    public static func plainName(_ name: String) -> String {
        let steps = name.split(whereSeparator: { ">›→▸".contains($0) }).map { step -> String in
            var text = step.trimmingCharacters(in: .whitespacesAndNewlines)
            while text.hasSuffix("…") || text.hasSuffix("...") { text = String(text.dropLast(text.hasSuffix("…") ? 1 : 3)).trimmingCharacters(in: .whitespaces) }
            return text
        }.filter { !$0.isEmpty }
        return steps.isEmpty ? name : steps.joined(separator: " > ")
    }
    public static func isMenuPath(_ name: String?) -> Bool {
        guard let name else { return false }
        return name.contains(where: { ">›→▸".contains($0) }) && plainName(name).contains(" > ")
    }
    /// One menu item: shown under its whole path, also found under its last word alone.
    public static func menuNode(ref: String, path: [String], enabled: Bool?, checked: Bool) -> DeviceNode {
        let whole = path.joined(separator: " > ")
        return DeviceNode(ref: ref, role: "AXMenuItem", label: whole, value: checked ? "on" : nil, title: path.last, placeholder: plainName(path.last ?? ""),
                          enabled: enabled, text: plainName(whole))
    }

    public static func matches(_ reading: BackendMacAppReading, _ query: Selector) -> (window: [DeviceNode], menus: [DeviceNode]) {
        typealias R = BackendDeckToolsMachinesDeviceRules
        let plain = query.name.map { Selector(name: plainName($0), identifier: query.identifier, role: query.role, partial: query.partial) } ?? query
        let menus = R.find(reading.menus, plain)
        if isMenuPath(query.name), !menus.isEmpty { return ([], menus) }
        var window = R.find(reading.root, query)
        if window.isEmpty, plain.name != query.name { window = R.find(reading.root, plain) }
        return (window, menus)
    }

    /// The one element a name means. An element of the window comes before a menu item; of a label and its button the
    /// button is meant. Throws with the candidates when it stays unclear.
    public static func resolve(_ reading: BackendMacAppReading, _ query: Selector) throws -> DeviceNode {
        typealias R = BackendDeckToolsMachinesDeviceRules
        func refused(_ message: String) -> NativeRPCError { NativeRPCError(code: "not-permitted", message: message) }
        let found = matches(reading, query)
        let visible = found.window.filter(R.onScreen)
        var places: [DeviceNode] = []
        for node in visible {
            // Of several at one spot (a button and the words in it) the one that can be used.
            if let index = places.firstIndex(where: { samePlace($0, node) }) {
                if !R.isActionable(places[index]), R.isActionable(node) { places[index] = node }
            } else { places.append(node) }
        }
        if places.count > 1 { let usable = places.filter(R.isActionable); if usable.count == 1 { places = usable } }
        if places.count > 1 {
            throw refused("\(places.count) elements match: \(places.prefix(5).map(described).joined(separator: "; ")). Nothing was done. Add an identifier or a role, or give x and y.")
        }
        if let one = places.first { return one }
        // Scrolled away: Accessibility reaches it where a finger would not.
        let away = found.window.filter { R.isActionable($0) }
        if away.count == 1 { return away[0] }
        if away.count > 1 { throw refused("\(away.count) elements match, all scrolled out of view. Nothing was done. Scroll with devices_swipe, or add an identifier.") }
        if found.menus.count == 1 { return found.menus[0] }
        if found.menus.count > 1 {
            throw refused("\(found.menus.count) menu items match: \(found.menus.prefix(5).map { "“" + ($0.label ?? "") + "”" }.joined(separator: ", ")). Nothing was done. Give the whole path as the name.")
        }
        let near = query.name.map { matches(reading, Selector(name: $0, identifier: nil, role: nil, partial: true)) }
        let close = near.map { $0.window.prefix(3).map(described) + $0.menus.prefix(3).map { "menu item “" + ($0.label ?? "") + "”" } } ?? []
        throw refused("Nothing in “\(reading.app) · \(reading.title)” matches. Nothing was done. " + (close.isEmpty ? "devices_tree shows what is there." : "Close: \(close.joined(separator: "; "))."))
    }
    /// The part of an element that its scrolling area shows; far outside the window when it is scrolled away.
    public static func shown(_ frame: NormRect?, in seen: NormRect?) -> NormRect? {
        guard let frame, let seen else { return frame }
        let left = max(frame.x, seen.x), top = max(frame.y, seen.y), right = min(frame.x + frame.width, seen.x + seen.width), bottom = min(frame.y + frame.height, seen.y + seen.height)
        guard right > left, bottom > top else { return .init(x: -10, y: -10, width: frame.width, height: frame.height) }
        return .init(x: left, y: top, width: right - left, height: bottom - top)
    }
    /// The smallest element at a position; an area without a name is still where the click goes.
    public static func smallest(atX x: Double, y: Double, in root: DeviceNode) -> DeviceNode? {
        DeviceTreeQuery.flatten(root).filter { $0.usableFrame?.contains(x, y) == true && $0.role != "AXWindow" && $0.hidden != true }
            .min { ($0.usableFrame?.area ?? 1) < ($1.usableFrame?.area ?? 1) }
    }
    static func samePlace(_ a: DeviceNode, _ b: DeviceNode) -> Bool {
        guard let one = DeviceTreeQuery.centre(of: a), let two = DeviceTreeQuery.centre(of: b) else { return false }
        return abs(one.x - two.x) <= 0.005 && abs(one.y - two.y) <= 0.005
    }
    /// 'button “Save” at x 0.9, y 0.95'
    public static func described(_ node: DeviceNode) -> String {
        let name = DeviceTreeQuery.nodeName(node), role = DeviceTreeQuery.plainRole(node.role)
        var text = (role.isEmpty ? "element" : role) + (name.isEmpty ? "" : " “" + String(name.prefix(60)) + "”")
        if let at = DeviceTreeQuery.centre(of: node) { text += " at x \((at.x * 1000).rounded() / 1000), y \((at.y * 1000).rounded() / 1000)" }
        return text
    }

    // MARK: Which handle

    public enum Handle: Equatable, Sendable {
        /// An Accessibility action by its own name.
        case perform(String)
        /// Text is written where the cursor is: a tap on a field puts it there.
        case focus
        case select
    }
    static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static func isField(_ role: String?) -> Bool { fields.contains(role ?? "") }
    /// The way to use an element without the pointer, or nil when it gives none (then its parent is asked, then a real click).
    public static func handle(role: String?, actions: [String], canFocus: Bool, canSelect: Bool, hold: Bool) -> Handle? {
        if hold { return actions.contains("AXShowMenu") ? .perform("AXShowMenu") : nil }
        if isField(role) { return canFocus ? .focus : nil }
        if role == "AXSlider" || role == "AXScrollBar" || role == "AXSplitter" { return nil }
        for action in ["AXPress", "AXPick"] where actions.contains(action) { return .perform(action) }
        return canSelect && (role == "AXRow" || role == "AXCell") ? .select : nil
    }
    /// The words, picture or cell inside a control stand for it; a bare area does not, it wants the click where it was asked for.
    public static func standsForItsParent(_ role: String?) -> Bool { ["AXStaticText", "AXImage", "AXCell"].contains(role ?? "") }

    // MARK: Writing without keys

    /// `text` in place of the marked part of `old` (UTF-16, as Accessibility counts), or at the end when nothing is marked.
    public static func inserted(_ text: String, into old: String, at range: NSRange?) -> String {
        let whole = old as NSString
        guard let range, range.location >= 0, range.length >= 0, range.location + range.length <= whole.length else { return old + text }
        return whole.replacingCharacters(in: range, with: text)
    }
    /// The field took the text: it reads differently now and the text is in it (a field may reformat line ends or spaces).
    public static func took(_ text: String, before: String, after: String) -> Bool {
        func bare(_ value: String) -> String { String(value.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }) }
        if text.isEmpty { return true }
        if bare(text).isEmpty { return after != before }
        return after != before && bare(after).contains(bare(text))
    }

    public enum Written: Equatable, Sendable {
        case took
        /// The app refused the write and the field is as it was: only then may real keys follow.
        case untouched
        /// The field changed, but reads differently ("ABC" for "abc", "1,000" for "1000").
        case changed
        /// The app said yes and the field still reads the same: the text may be on its way.
        case silent
    }
    /// `expected` is what the field would read if the text went in as it is.
    public static func written(_ text: String, before: String, after: String, expected: String, accepted: Bool) -> Written {
        if !accepted, after == before { return .untouched }
        if after == expected || took(text, before: before, after: after) { return .took }
        return after == before ? .silent : .changed
    }
    /// After a write that is not sure: nothing more is sent, so that nothing is written twice.
    public static func unsure(_ written: Written, reads now: String?, key: String?) -> String {
        let reads = now.map { $0.isEmpty ? "is empty" : "reads “" + String($0.prefix(200)) + "”" } ?? "cannot be read"
        return "This was sent once. The field \(reads) now, which is not what was sent. Nothing more was typed, so that nothing is written twice" + (key.map { ", and \($0) was not pressed" } ?? "")
            + ". Check the field with devices_find or devices_screenshot before you go on."
            + (written == .silent ? " If it still has not changed, send the same call again: it then goes out as real keys." : "")
    }

    // MARK: His window comes back after a menu

    /// A menu left open by a step keeps his window waiting. That holds only while the menu's app is still in front and he
    /// has not clicked or typed since; after that the front is where he wants it.
    public static func stillOwed(to app: Int32, front: Int32?, madeAt: Double, now: Double, sinceHisInput: Double) -> Bool {
        front == app && now - sinceHisInput <= madeAt + 0.05
    }

    // MARK: A real click waits for his hands

    public static let quiet = 0.5, longest = 20.0
    /// True once he has touched nothing for `quiet` seconds; false after `longest`.
    public static func waitForPause(idle: () -> Double, now: () -> Double, sleep: (Double) -> Void, cancelled: () -> Bool = { false }) -> Bool {
        let start = now()
        while !cancelled() {
            let still = idle()
            if still >= quiet { return true }
            if now() - start >= longest { return false }
            sleep(min(0.1, max(0.02, quiet - still)))
        }
        return false
    }
    /// The windows from front to back that could catch a click at a spot; true only when the wanted app's own one is first.
    public struct Layer: Sendable, Equatable {
        public let number: UInt32, pid: Int32, layer: Int, frame: CGRect, alpha: Double
        public init(number: UInt32, pid: Int32, layer: Int, frame: CGRect, alpha: Double) { self.number = number; self.pid = pid; self.layer = layer; self.frame = frame; self.alpha = alpha }
    }
    /// The Dock, the menu bar and what floats above them lie over every app and let clicks through where they show nothing.
    public static func onTop(at point: CGPoint, of layers: [Layer]) -> Layer? {
        layers.first { $0.layer >= 0 && $0.layer < 20 && $0.alpha > 0.01 && $0.frame.contains(point) }
    }
    /// Of the open windows of macOS's own prompts (`isForHim`) the one that stops a step: over the spot of a click, and
    /// anywhere (`point` nil) for real keys and menu commands, which such a prompt could take. At any height.
    public static func prompt(at point: CGPoint?, of his: [Layer]) -> Layer? {
        his.first { $0.alpha > 0.01 && $0.frame.width >= 80 && $0.frame.height >= 40 && (point.map($0.frame.contains) ?? true) }
    }
}
