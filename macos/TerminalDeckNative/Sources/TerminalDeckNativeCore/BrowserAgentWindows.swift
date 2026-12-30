import CoreGraphics
import Foundation

/// 26 Dec 2026: the browser windows of one connected agent (one access key), by the names the app gives every
/// browser window (W7). A session's own windows keep their B names (`BrowserBindings`).
public struct BrowserAgentWindows: Equatable, Sendable {
    public struct Window: Equatable, Sendable {
        public let name: String
        public let tabID: String
        public init(name: String, tabID: String) { self.name = name; self.tabID = tabID }
    }
    /// The windows it may name: those it opened, their pop-ups, and those attached to a session.
    public let windows: [Window]
    /// The ones it opened itself (with their pop-ups), for a refusal that says what there is.
    public let opened: [String]

    public init(windows: [Window] = [], opened: [String] = []) { self.windows = windows; self.opened = opened }

    /// `W7`, `w7`, ` W7 `.
    public static func isName(_ said: String) -> Bool {
        let text = said.trimmingCharacters(in: .whitespaces).uppercased()
        return text.first == "W" && text.count > 1 && text.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    public func named(_ said: String) -> Window? {
        let text = said.trimmingCharacters(in: .whitespaces).uppercased()
        return windows.first { $0.name.uppercased() == text }
    }

    public func unknown(_ said: String) -> String {
        let yours = opened.isEmpty ? "You have no window open; browser_open opens one and answers with its name."
            : "Yours: \(opened.joined(separator: ", "))."
        return "you have no window called \(said.trimmingCharacters(in: .whitespaces)). You can name the windows you opened, "
            + "their pop-ups, and windows attached to a session. The person's own tabs are theirs. \(yours)"
    }

    public var noneNamed: String {
        opened.isEmpty ? "there is no page being driven; call browser_open first"
            : "name one of your windows (\(opened.joined(separator: ", "))), or call browser_open"
    }
}

extension BrowserDriverTargeting {
    static let sessionWindowNeedsSession =
        "B names belong to a session: name sessionId and window together. Your own windows have W names (W7)."

    /// What a connected agent's call is about when it names a W window or asks for a new one of its own.
    /// Nil: the rules every caller shares decide (its own window, or a session's window by sessionId and B name).
    static func agentTarget(_ command: BrowserDriverCommand, named: String?, namedSession: String?,
                            agent: BrowserAgentWindows) throws(BrowserDriverRefusal) -> BrowserDriverTarget? {
        let isOpen = command.verb == .open
        if let named {
            guard BrowserAgentWindows.isName(named) else {
                if namedSession == nil { throw BrowserDriverRefusal(sessionWindowNeedsSession) }
                return nil
            }
            if isOpen, command.flag("newWindow") { throw BrowserDriverRefusal("name window or newWindow, not both") }
            guard let window = agent.named(named) else { throw BrowserDriverRefusal(agent.unknown(named)) }
            return .agentWindow(name: window.name, tabID: window.tabID)
        }
        guard namedSession == nil, isOpen, command.flag("newWindow") else { return nil }
        return .newAgentWindow
    }
}

/// Click, double click and hover at a point: inside the named element, or on the visible page.
public enum BrowserStepPoint {
    public static let verbs: Set<String> = ["click", "dblclick", "hover"]

    /// The point a step names, or nil when it names none (or the verb uses x and y for something else).
    public static func read(_ command: BrowserDriverCommand, verb: String) throws(BrowserDriverRefusal) -> CGPoint? {
        guard verbs.contains(verb) else { return nil }
        func number(_ key: String) throws(BrowserDriverRefusal) -> Double? {
            guard let raw = command.args[key], !(raw is NSNull) else { return nil }
            guard let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else {
                throw BrowserDriverRefusal("\(key) must be a number")
            }
            return value.doubleValue
        }
        let x = try number("x"), y = try number("y")
        if x == nil, y == nil { return nil }
        guard let x, let y else { throw BrowserDriverRefusal("a point needs both x and y") }
        return CGPoint(x: x, y: y)
    }

    /// The point on the visible page. `rect` is the named element's place there; nil: the page itself.
    public static func onPage(_ point: CGPoint, in rect: CGRect?, said: String, viewport: CGSize) throws(BrowserDriverRefusal) -> CGPoint {
        func whole(_ value: Double) -> String { String(Int(value.rounded())) }
        var place = point
        if let rect {
            guard point.x >= 0, point.y >= 0, point.x <= rect.width, point.y <= rect.height else {
                throw BrowserDriverRefusal("that point is outside \(said), which is \(whole(rect.width)) wide and \(whole(rect.height)) high. x and y count from its top left corner.")
            }
            place = CGPoint(x: rect.minX + point.x, y: rect.minY + point.y)
        }
        guard place.x >= 0, place.y >= 0, place.x < viewport.width, place.y < viewport.height else {
            throw BrowserDriverRefusal("that point is not on the visible page, which is \(whole(viewport.width)) wide and \(whole(viewport.height)) high. Scroll to it first.")
        }
        return place
    }
}

/// What the person reads about a page an AI uses: its last action in plain words ("clicked Save"). Never typed text,
/// never a chosen value, never a script.
public enum BrowserAgentWords {
    static let maxLabel = 40

    public static func label(_ raw: String) -> String {
        let flat = BrowserLine.sanitize(raw, max: 200).trimmingCharacters(in: .whitespaces)
        return flat.count > maxLabel ? String(flat.prefix(maxLabel)).trimmingCharacters(in: .whitespaces) + "\u{2026}" : flat
    }

    /// `label` is the element's own name on the page; empty when it has none, or when its text could be typed text.
    public static func step(_ verb: String, label raw: String, key: String? = nil) -> String {
        let name = label(raw)
        func on(_ named: String, _ plain: String) -> String { name.isEmpty ? plain : "\(named) \(name)" }
        switch verb {
        case "click": return on("clicked", "clicked on the page")
        case "dblclick": return on("double-clicked", "double-clicked on the page")
        case "rightclick": return on("right-clicked", "right-clicked on the page")
        case "hover": return on("pointed at", "moved the pointer")
        case "focus": return on("went to", "went to a field")
        case "type": return on("typed into", "typed into a field")
        case "clear": return on("cleared", "cleared a field")
        case "select": return on("chose an option in", "chose an option")
        case "check": return on("ticked", "ticked a box")
        case "uncheck": return on("unticked", "unticked a box")
        case "submit": return "sent the form"
        case "scroll": return "scrolled the page"
        case "drag": return on("moved", "moved something")
        case "upload": return on("added a file to", "added a file")
        // A single character can be part of what is typed, so only a named key is told.
        case "press": return key.flatMap { BrowserKeySpec.pressable[$0] == nil ? nil : "pressed \($0)" } ?? "pressed a key"
        default: return "used the page"
        }
    }

    public static func verb(_ verb: BrowserDriverVerb) -> String {
        switch verb {
        case .open: return "opened the page"
        case .read: return "read the page"
        case .screenshot: return "took a picture of the page"
        case .handover: return "asked for your help"
        case .step: return "used the page"
        case .close: return "closed the page"
        }
    }

    /// A browser_page action; nil when it says nothing worth telling (a look at the page's state).
    public static func page(_ operation: String, answered: Bool = false) -> String? {
        switch operation {
        case "navigate": return "opened the page"
        case "back": return "went back"
        case "forward": return "went forward"
        case "reload": return "loaded the page again"
        case "evaluate": return "ran a script"
        case "console": return "read the page's messages"
        case "requests": return "read the page's requests"
        case "emulate": return "changed the page's size or look"
        case "storage": return "used the page's storage"
        case "dialogs": return answered ? "answered the page's question" : nil
        case "find": return "searched the page"
        case "zoom": return "changed the zoom"
        case "screenshot", "snapshot", "print": return "took a picture of the page"
        case "extract", "collect": return "read the page"
        case "wait": return "waited for the page"
        default: return nil
        }
    }
}

/// One page an AI uses, as the person's window hears it (`browser:drive-state`, `pages`).
public struct DrivePage: Equatable, Sendable {
    public let tabId: String
    /// The key's name, or "Hoot"; empty for a session, whose name the window knows itself.
    public let agent: String
    public let action: String
    public init(tabId: String, agent: String, action: String) { self.tabId = tabId; self.agent = agent; self.action = action }

    public static func read(_ raw: Any?) -> [DrivePage] {
        ((raw as? [Any]) ?? []).compactMap { item in
            guard let row = item as? [String: Any], let tab = row["tabId"] as? String, !tab.isEmpty else { return nil }
            return DrivePage(tabId: tab, agent: row["agent"] as? String ?? "", action: row["action"] as? String ?? "")
        }
    }
}

extension BRDriveChip {
    /// "Claude clicked Save"; "Claude is driving" before its first action.
    public static func line(agent: String, action: String) -> String {
        let who = agent.isEmpty ? "An agent" : agent
        return action.isEmpty ? "\(who) is driving" : "\(who) \(action)"
    }
}
