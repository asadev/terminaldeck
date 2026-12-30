import Foundation
import TerminalDeckNativeCore

// Screens page (26 Dec 2026, his words: "there should be a way that I can see that some outsider MCP connection is
// using this thing and how it is doing it"). Who uses a simulator or emulator, and what they just did on it, in plain
// words. Said by the device tools themselves after each call that worked, for every caller; kept nowhere on disk (the
// activity log stays the record), and never with the text that was typed.

/// Who a device call came from, as the person knows them.
public struct BackendAppDeviceUser: Sendable, Equatable {
    /// agent: a connected AI app (its key). hoot. session: a session on this Mac. other: anything else.
    public enum Kind: String, Sendable { case agent, hoot, session, other }
    public let kind: Kind
    /// The key's own name for an agent; "Hoot"; empty for a session (the window knows its name by its id).
    public let name: String
    public let sessionID: String?
    /// Which work an agent said it uses the device for ("Island cloud"): two of its chats can share one key.
    public var label: String?
    public init(kind: Kind, name: String, sessionID: String? = nil, label: String? = nil) { self.kind = kind; self.name = name; self.sessionID = sessionID; self.label = label }

    /// The same agent, session or Hoot, whatever work it says the device is for.
    public func isSame(_ other: Self?) -> Bool { other.map { kind == $0.kind && name == $0.name && sessionID == $0.sessionID } ?? false }

    public static func of(_ context: BackendDeckToolsMachinesContext) -> Self {
        switch context.kind {
        case .key:
            let name = BackendDeckToolsMachinesDeviceRules.clip(context.keyName ?? "", max: 40)
            return .init(kind: .agent, name: name.isEmpty ? "An AI app" : name, label: context.label.map { BackendDeckToolsMachinesDeviceRules.clip($0, max: 40) })
        case .local: return .init(kind: .hoot, name: "Hoot")
        case .session:
            if context.sessionID == "hoot" { return .init(kind: .hoot, name: "Hoot") }
            if context.machineID.isEmpty, let id = context.sessionID, !id.isEmpty { return .init(kind: .session, name: "", sessionID: id) }
            return .init(kind: .other, name: "Another computer")
        case .remote: return .init(kind: .other, name: "Another device")
        case .unknown: return .init(kind: .other, name: "Someone")
        }
    }
}

/// One thing somebody did on a device: the words, and where on the screen (fractions, 0 to 1) when it was a finger.
public struct BackendAppDeviceStep: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        public let x: Double, y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
        init?(_ value: NativeRPCValue) {
            guard let x = value["x"].number, let y = value["y"].number, x.isFinite, y.isFinite else { return nil }
            self.init(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
        }
        var wire: NativeRPCValue { .object([.init("x", .number(x)), .init("y", .number(y))]) }
    }
    public let words: String
    /// A tap's place, or where a swipe began; `to` is where the swipe ended.
    public let from: Point?
    public let to: Point?
    /// The device is being recorded for an agent meanwhile (said beside every step).
    public var recording = false
    public init(_ words: String, from: Point? = nil, to: Point? = nil) { self.words = words; self.from = from; self.to = to }

    typealias R = BackendDeckToolsMachinesDeviceRules
    static let textRoles = ["text field", "text area", "search field", "edit text", "combo box", "text editor", "auto complete"]

    /// The step a finished devices.* call was, and the device it was on; nil when it was not on a phone (a list, the
    /// Mac's own screen, a shut down). Written from the same arguments as the activity log's sentence.
    static func of(_ tool: String, _ args: NativeRPCValue, answer: NativeRPCValue) -> (id: String, step: Self)? {
        guard let asked = args["deviceId"].string ?? (tool == "devices.open" ? answer["id"].string : nil), !asked.hasPrefix("mac:") else { return nil }
        let id = answer["deviceId"].string ?? answer["id"].string ?? BackendAppDeviceIDs.normalize(asked)
        func step(_ words: String, _ from: Point? = nil, _ to: Point? = nil) -> (String, Self) { (id, .init(words, from: from, to: to)) }
        switch tool {
        case "devices.open" where !answer["created"].isNullish: return step("made and started it")
        case "devices.open": return step(answer["started"].bool == true || answer["starting"].bool == true ? "started it" : "opened it")
        case "devices.screenshot": return step("took a picture")
        case "devices.find" where args["waitFor"].string != nil: return step("waited for the screen")
        case "devices.tree", "devices.find": return step("read the screen")
        case "devices.log": return step(args["crash"].bool == true ? "read the last crash" : "read the app's log")
        case "devices.set":
            let words = (try? R.change(args)).map(R.words) ?? []
            return step("set " + (words.isEmpty ? "the phone up" : words.joined(separator: ", ")))
        // devices.steps says each of its steps itself, as it is done.
        case "devices.tap":
            let verb = answer["longPress"].bool == true ? "held" : answer["doubleTap"].bool == true ? "double-tapped" : "tapped"
            return step(verb + " " + tapped(answer["element"]), Point(answer["tapped"]))
        case "devices.swipe":
            if let pinched = answer["pinched"].string { return step("pinched " + (pinched == "out" ? "out" : "in"), Point(answer["from"])) }
            let way = args["direction"].string.flatMap { ["up", "down", "left", "right"].contains($0) ? " " + $0 : nil } ?? ""
            return step((answer["heldMs"].isNullish ? "swiped" : "dragged") + way, Point(answer["from"]), Point(answer["to"]))
        case "devices.type":
            var parts: [String] = []
            if let text = args["text"].string, !text.isEmpty { parts.append(typed(text)) }
            if let key = args["key"].string, !key.isEmpty {
                parts.append("pressed " + (R.keys.contains(key) ? key.replacingOccurrences(of: "-", with: " ") : "a key"))
            }
            return parts.isEmpty ? nil : step(parts.joined(separator: " and "))
        case "devices.button":
            if let button = args["button"].string, !button.isEmpty {
                return step("pressed " + (R.buttons.contains(button) ? button.replacingOccurrences(of: "-", with: " ") : "a button"))
            }
            return step("turned it")
        default: return nil
        }
    }
    /// Only ever how much was typed.
    static func typed(_ text: String) -> String { text.count == 1 ? "typed 1 character" : "typed \(text.count) characters" }
    /// What a finger landed on. A field is never named: on Android its name can be what was typed into it.
    /// Nor is a key of a keyboard or a PIN pad: key after key they would spell what was typed.
    static func tapped(_ element: NativeRPCValue) -> String {
        guard !element.isNullish else { return "the screen" }
        if element["secret"].bool == true || textRoles.contains(where: { (element["role"].string ?? "").contains($0) }) { return "a text field" }
        let role = DeviceTreeQuery.plainRole(element["role"].string)
        let whole = (element["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if role == "key" || role.contains("keyboard") || whole.count == 1 { return "a key" }
        let name = R.clip(whole, max: 32)
        return name.isEmpty ? "the screen" : "“\(name)”"
    }
    /// devices_open_app, once it is done.
    static func opened(app: String?, installPath: String?, url: String?) -> Self {
        let built = (((installPath ?? "") as NSString).lastPathComponent as NSString).deletingPathExtension
        if let url, !url.isEmpty { return .init("opened a link") }
        if let app, !app.isEmpty {
            if app.lowercased() == "settings" { return .init("opened Settings") }
            return .init(built.isEmpty ? "opened an app" : "opened " + R.clip(built, max: 32))
        }
        return .init(built.isEmpty ? "opened it" : "installed " + R.clip(built, max: 32))
    }
}

/// What the device manager tells the app's window (`BackendCompositionDevices`): never pictures, never a question.
public enum BackendAppDeviceNews: Sendable, Equatable {
    /// This Mac's simulators or emulators changed: read the list once.
    case changed
    case used(id: String, by: BackendAppDeviceUser, step: BackendAppDeviceStep, at: Date)
    /// The control link of the device ended (60 seconds without use, or it was shut down).
    case ended(id: String)

    /// `devices:changed` (nothing with it) and `devices:used` (id, the step; without a step the use is over).
    public var push: (channel: String, arguments: [NativeRPCValue]) {
        switch self {
        case .changed: return ("devices:changed", [])
        case .ended(let id): return ("devices:used", [.string(id), .null])
        case .used(let id, let user, let step, let at):
            var row: [NativeRPCValue.Field] = [.init("who", .string(user.kind.rawValue)), .init("name", .string(user.name)),
                                               .init("words", .string(step.words)), .init("at", .number(at.timeIntervalSince1970 * 1000))]
            if let label = user.label { row.append(.init("for", .string(label))) }
            if let session = user.sessionID { row.append(.init("sessionId", .string(session))) }
            if let from = step.from { row.append(.init("from", from.wire)) }
            if let to = step.to { row.append(.init("to", to.wire)) }
            if step.recording { row.append(.init("recording", .bool(true))) }
            return ("devices:used", [.string(id), .object(row)])
        }
    }
}
