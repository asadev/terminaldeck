import Foundation
import TerminalDeckNativeCore

/// The devices_ tools on a window of an app on this Mac: "mac:window:<number>" and "mac:app:<bundle id>" (26 Dec).
/// Only Hoot and a key that stands in for Hoot come here; for everybody else these ids stay unknown, as before.
public struct BackendDeckToolsMacAppWindows: Sendable {
    public typealias V = NativeRPCValue
    typealias R = BackendDeckToolsMachinesDeviceRules
    typealias S = BackendDeckToolsMachinesShared
    typealias Rules = BackendMacAppRules
    public let service: any BackendMacAppWindowService
    public init(service: any BackendMacAppWindowService) { self.service = service }

    /// `standsInForHoot` comes from the key itself, never from an argument.
    public static func permits(_ context: BackendDeckToolsMachinesContext) -> Bool {
        (context.kind == .local || context.standsInForHoot) && context.machineID.isEmpty && context.deviceID == nil
    }
    static let note = "Open app windows of this Mac are listed as mac:window:…. devices_screenshot, devices_tree, devices_find, devices_tap, devices_type, devices_swipe (a direction) and devices_button (close, minimize, zoom) take that id like a device; positions are fractions of the window. Menu items are elements too: tap the name “File > Save”. devices_open with mac:app:<bundle id> opens an app behind the other windows. Most steps leave his pointer and his front window alone; a menu item, and a place with no handle, bring the window forward for a moment and give his back, and the answer says so. Rows marked forHim are left to him."

    static func target(_ args: V) -> BackendMacAppTarget? { BackendMacAppTarget.parse(args["deviceId"].string) }

    /// The one log line: the app and the element, never typed text.
    func sentence(_ tool: String, _ args: V, _ target: BackendMacAppTarget) async throws -> String {
        let place: String
        switch target {
        case .app(let app): return "Open \(app) on this Mac"
        case .window(let number): place = await service.appName(number) ?? "a closed window"
        }
        func percent(_ raw: V) -> String { "\(Int(((raw.number ?? 0) * 100).rounded()))%" }
        switch tool {
        case "devices.open": return "Look for the window of \(place)"
        case "devices.screenshot": return "Photograph the window of \(place)"
        case "devices.tree": return "Read the window of \(place)"
        case "devices.find": return "Find \(try R.selector(args).map(R.words) ?? "elements") in \(place)"
        case "devices.tap":
            let wanted = try R.tapTarget(args), verb = (try R.hold(args) ?? 0) >= 400 ? "Open the menu of" : "Tap"
            if let point = wanted.point { return "\(verb) \(place) at \(percent(point["x"])) across, \(percent(point["y"])) down" }
            return "\(verb) the \(R.words(wanted.selector!)) in \(place)"
        case "devices.type":
            let typing = try R.typing(args)
            let parts = [typing.text.map { "type \($0.utf16.count) characters" }, typing.key.map { "press " + (typing.modifiers + [$0]).joined(separator: "+") }].compactMap { $0 }
            let words = parts.joined(separator: " and ")
            return words.prefix(1).uppercased() + String(words.dropFirst()) + " in " + place
        case "devices.swipe": return "Scroll \(args["direction"].string ?? "") in \(place)"
        case "devices.button": return "Press \(args["button"].string ?? "a button") on the window of \(place)"
        default: return "Use the window of \(place)"
        }
    }

    /// Refuses what a Mac window cannot do before the call is let in; nil when this is not one of our ids.
    func policy(_ spec: BackendMCPTool, _ args: V, _ context: BackendDeckToolsMachinesContext) async throws -> BackendDeckToolsMachinesPolicy? {
        guard BackendMacAppTarget.looksLikeOne(args["deviceId"].string) else { return nil }
        if ["devices.steps", "devices.log", "devices.set"].contains(spec.id) { throw S.refused("\(spec.wireName) is for simulators, emulators and phones, not for a window of this Mac. Nothing was done.") }
        guard let target = Self.target(args) else { throw S.refused("That is not a window or an app of this Mac. Ids look like mac:window:123 (from devices_list) and mac:app:com.apple.TextEdit.") }
        if case .app = target, spec.id != "devices.open" { throw S.refused("An app is opened with devices_open; the answer gives its windows. \(spec.wireName) takes one window: mac:window:… from devices_list.") }
        // What came for phones the same day: refused here in words, never done as something else.
        let phoneOnly = ["devices.open": ["create", "model", "system"], "devices.tap": ["count"], "devices.swipe": ["pinch", "holdMs"], "devices.find": ["waitFor", "seconds"]]
        if let given = phoneOnly[spec.id]?.first(where: { !args[$0].isNullish && args[$0].bool != false && ![0, 1].contains(args[$0].number) }) {
            throw S.refused("\(given) is for simulators, emulators and phones, not for a window of this Mac. Nothing was done.")
        }
        switch spec.id {
        case "devices.tap": _ = try R.tapTarget(args); _ = try R.hold(args)
        case "devices.swipe": guard try R.swipe(args).direction != nil else { throw S.refused("On a Mac window give a direction to scroll (up, down, left, right). Dragging from one point to another is not possible there.") }
        case "devices.type": _ = try R.typing(args)
        case "devices.button":
            guard let button = try R.button(args).button, Rules.windowButtons.contains(button) else { throw S.refused("A Mac window has three buttons: \(Rules.windowButtons.joined(separator: ", ")). Nothing was pressed.") }
        case "devices.find": if try R.selector(args) == nil { throw S.refused("Give a name, an identifier or a role to look for.") }
        case "devices.shutdown": throw S.refused("devices_shutdown is for simulators and emulators. An app of this Mac is quit with its own menu item, such as “TextEdit > Quit TextEdit”.")
        default: break
        }
        return .init(tool: spec, arguments: args, loggedArguments: BackendDeckToolsMachinesFactory.loggedArguments(toolID: spec.id, arguments: args), tier: spec.tier,
                     ownerMustAnswer: context.kind == .local && spec.tier != .read,
                     spends: ["devices.tap", "devices.swipe", "devices.type", "devices.button"].contains(spec.id) ? "device-input" : "changes",
                     sentence: try await sentence(spec.id, args, target))
    }

    /// Everything but the picture, which the caller's picture way takes (`BackendDeckToolsMacPictures`).
    func run(_ tool: String, _ args: V, _ target: BackendMacAppTarget) async throws -> BackendDeckToolsMachinesOutput {
        let number: UInt32
        switch target {
        case .app(let app): return try await open(app)
        case .window(let window): number = window
        }
        let base = S.object(["deviceId": .string(target.id)])
        switch tool {
        case "devices.open":
            guard let row = await service.list().first(where: { $0["id"].string == target.id }) else { throw S.refused(Rules.gone) }
            return .init(S.empty(S.object(["id": .string(target.id), "started": .bool(false), "device": row]), count: 1, reason: ""), base.setting("app", row["app"]))
        case "devices.tree": return try await tree(number, args, base)
        case "devices.find": return try await find(number, args, base)
        case "devices.tap":
            let wanted = try R.tapTarget(args), hold = (try R.hold(args) ?? 0) >= 400
            if let selector = wanted.selector { return Self.done(try await service.tap(number, element: selector, hold: hold), base, did: hold ? "openedMenuOf" : "tapped") }
            return Self.done(try await service.tap(number, x: wanted.point!["x"].number!, y: wanted.point!["y"].number!, hold: hold), base, did: hold ? "openedMenuOf" : "tapped")
        case "devices.type":
            let typing = try R.typing(args)
            let did = try await service.type(number, text: typing.text, key: typing.key, modifiers: typing.modifiers)
            let result = Self.done(did, base, did: "into")
            let count = V.number(Double(typing.text?.utf16.count ?? 0)), key = did.unsure ? V.null : typing.key.map(V.string) ?? .null
            return .init(result.value.setting("typedCharacters", did.unsure ? .null : count).setting("pressed", key),
                         result.summary.setting("chars", count).setting("key", key))
        case "devices.swipe": return Self.done(try await service.scroll(number, direction: try R.swipe(args).direction ?? "up"), base, did: "scrolled")
        case "devices.button": return Self.done(try await service.press(number, button: try R.button(args).button ?? ""), base, did: "pressed")
        default: throw S.refused("\(tool) does not work on a Mac window.")
        }
    }

    static func done(_ result: BackendMacAppDone, _ base: V, did: String) -> BackendDeckToolsMachinesOutput {
        var value = base.setting("app", .string(result.app)).setting("window", .string(result.title)).setting("way", .string(result.way.rawValue))
        var summary = base.setting("app", .string(result.app)).setting("macWay", .string(result.way.rawValue))
        if let element = result.element {
            // What a field holds may be what he or the agent just wrote: it is in the answer, never in the log.
            value = value.setting(did, R.element(element))
            summary = summary.setting("element", .string(String((DeviceTreeQuery.plainRole(element.role) + " " + DeviceTreeQuery.nodeName(BackendMacAppRules.isField(element.role) ? Self.unwritten(element) : element)).prefix(80))))
        }
        if result.after.fields?.isEmpty == false { value = value.setting("after", result.after) }
        if !result.note.isEmpty { value = value.setting("note", .string(result.note)) }
        return .init(value, summary)
    }
    private static func unwritten(_ node: DeviceNode) -> DeviceNode { var bare = node; bare.value = nil; bare.text = nil; return bare }

    /// Also devices_open_app with platform "mac".
    func open(_ app: String) async throws -> BackendDeckToolsMachinesOutput {
        let opened = try await service.open(app)
        let id = opened.windows.first?["id"] ?? .null
        var value = S.object(["id": id, "app": .string(opened.name), "windows": .array(opened.windows)])
        if opened.windows.isEmpty { value = value.setting("note", .string("\(opened.name) is running and shows no window here yet, or its windows are on another desktop of his. Call devices_list in a moment.")) }
        return .init(value, S.object(["app": .string(opened.name), "windows": .number(Double(opened.windows.count))]))
    }

    private func tree(_ number: UInt32, _ args: V, _ base: V) async throws -> BackendDeckToolsMachinesOutput {
        let scope = R.scope(args), reading = try await service.read(number, everything: scope == "full", menus: true)
        let list = R.listElements(R.scoped(reading.root, scope), limit: R.limit(args["limit"], fallback: 150, max: 400))
        // The menus by name only, unless everything is asked for: an app has hundreds of items.
        let items = DeviceTreeQuery.flatten(reading.menus).filter { $0.role == "AXMenuItem" }.compactMap(\.label)
        var tops: [String] = []
        for item in items { let top = item.components(separatedBy: " > ")[0]; if !tops.contains(top) { tops.append(top) } }
        var notes: [String] = []
        if list.total > list.rows.count { notes.append("Showing \(list.rows.count) of \(list.total) elements; pass a larger limit (at most 400) or use devices_find.") }
        if reading.truncated { notes.append("This window holds more than was read. devices_find with a name looks for one thing.") }
        if !tops.isEmpty, scope != "full" { notes.append("A menu item is an element named by its path, such as “\(items.first { $0.contains(" > ") } ?? "File > Save")”: tap it by that name, find it with devices_find, or list them all with scope full.") }
        var value = base.setting("source", .string("accessibility")).setting("foreground", S.object(["app": .string(reading.app), "screen": .string(reading.title)]))
            .setting("elements", .array(list.rows)).setting("shown", .number(Double(list.rows.count))).setting("total", .number(Double(list.total)))
            .setting("truncated", .bool(reading.truncated || list.total > list.rows.count)).setting("menus", .array((scope == "full" ? Array(items.prefix(600)) : tops).map(V.string)))
        if !notes.isEmpty { value = value.setting("note", .string(notes.joined(separator: " "))) }
        return .init(S.empty(value, count: list.rows.count, reason: "the window names no element, as a drawing area, a game or a map does. devices_screenshot shows it, and devices_tap takes a position in it."),
                     S.emptySummary(list.rows.count).setting("deviceId", base["deviceId"]).setting("app", .string(reading.app)).setting("shown", .number(Double(list.rows.count))).setting("total", .number(Double(list.total))))
    }

    static let longestText = 4_000
    private func find(_ number: UInt32, _ args: V, _ base: V) async throws -> BackendDeckToolsMachinesOutput {
        guard let query = try R.selector(args) else { throw S.refused("Give a name, an identifier or a role to look for.") }
        let scope = R.scope(args), reading = try await service.read(number, everything: scope == "full", menus: true)
        var scoped = reading; scoped.root = R.scoped(reading.root, scope)
        let found = Rules.matches(scoped, query), all = found.window + found.menus
        let rows = all.prefix(20).map { node -> V in
            // A document is read here, not only its first line.
            guard !node.valueRedacted, let text = node.value, text.utf16.count > 200, BackendMacAppRules.isField(node.role) else { return R.element(node) }
            return R.element(node).setting("value", .string(String(text.prefix(Self.longestText)))).setting("valueCharacters", .number(Double(text.count)))
        }
        let value = base.setting("source", .string("accessibility")).setting("foreground", S.object(["app": .string(reading.app), "screen": .string(reading.title)]))
            .setting("matches", .array(rows)).setting("count", .number(Double(all.count))).setting("truncated", .bool(all.count > rows.count || reading.truncated))
        return .init(S.empty(value, count: rows.count, reason: "nothing in the window or its menus matches the \(R.words(query)). Names are matched whole and ignoring case: try partial: true, or devices_tree to see what is there. Scope full includes what is scrolled away."),
                     S.emptySummary(rows.count).setting("deviceId", base["deviceId"]).setting("app", .string(reading.app)).setting("count", .number(Double(all.count))))
    }
}
