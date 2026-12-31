import CoreGraphics
import Foundation

// The Screens page as Xcode's Device Hub (Asad, 27 Dec 2026: "I think it can look like Device Hub"): a list, one device
// on a canvas, its settings. What stands where is decided here, without a window, so all of it is tested.
// Design: notes/screens-devicehub-20261227/REQUIREMENTS.md.

public extension DeviceScreens {
    // MARK: The list

    enum Filter: String, CaseIterable, Sendable {
        case all = "All", simulators = "Simulators", phones = "Phones"
        func shows(_ entry: DeviceEntry) -> Bool {
            switch self {
            case .all: true
            case .simulators: entry.kind != "physical"
            case .phones: entry.kind == "physical"
            }
        }
    }
    struct Listed: Equatable, Sendable {
        public var running: [DeviceEntry]
        public var others: [DeviceEntry]
        public var all: [DeviceEntry] { running + others }
    }
    /// Everything that can stand on the canvas, always in the same order: what runs or starts, then the rest.
    static func listed(_ devices: [DeviceEntry], starting: Set<String> = [], filter: Filter = .all, search: String = "") -> Listed {
        let words = search.lowercased().split(separator: " ")
        let rows = devices.filter { entry in
            guard ["simulator", "emulator", "physical"].contains(entry.kind), filter.shows(entry) else { return false }
            let text = (entry.name + " " + entry.runtime + " " + kindLine(entry)).lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        let on = rows.filter { runs($0, starting: starting) }
        return Listed(running: sorted(on), others: sorted(rows.filter { row in !on.contains { $0.id == row.id } }))
    }
    static func runs(_ entry: DeviceEntry, starting: Set<String> = []) -> Bool {
        entry.available || entry.state == "booting" || starting.contains(entry.id)
    }
    private static func sorted(_ rows: [DeviceEntry]) -> [DeviceEntry] {
        rows.sorted { ($0.name.lowercased(), $0.runtime, $0.id) < ($1.name.lowercased(), $1.runtime, $1.id) }
    }
    /// The grey line of a row nobody uses.
    static func kindLine(_ entry: DeviceEntry) -> String {
        switch entry.kind {
        case "emulator": return "Emulator"
        case "physical": return entry.available || entry.stateLine.isEmpty ? (entry.platform == "ios" ? "iPhone" : "Android phone") : entry.stateLine
        default: return entry.hasNoPicture ? "No picture" : "Simulator"
        }
    }
    /// "iOS 27.0" is "27.0" at the right of a row.
    static func version(_ entry: DeviceEntry) -> String {
        entry.runtime.split(separator: " ").last.map(String.init).flatMap { $0.first?.isNumber == true ? $0 : nil } ?? ""
    }
    /// Under the name: the system with its version, or the system alone while a device does not say it.
    static func system(_ entry: DeviceEntry) -> String {
        entry.runtime.isEmpty ? (entry.platform == "ios" ? "iOS" : "Android") : entry.runtime
    }

    /// A simulator's id is 36 characters: its two ends. The copy button copies all of it.
    static func short(_ id: String) -> String { id.count > 20 ? id.prefix(8) + "…" + id.suffix(4) : id }

    // MARK: The one on the canvas

    /// His own choice stays, also when it is shut down. Without one: what was shown while it runs, else the first that
    /// runs, else what was shown, else the first of the list. So a second device that starts moves nothing.
    static func selected(_ listed: Listed, chosen: String?, shown: String?) -> String? {
        let ids = Set(listed.all.map(\.id)), on = Set(listed.running.map(\.id))
        if let chosen, ids.contains(chosen) { return chosen }
        if let shown, on.contains(shown) { return shown }
        if let first = listed.running.first { return first.id }
        if let shown, ids.contains(shown) { return shown }
        return listed.others.first?.id
    }
    /// The grid is there only for two or more.
    static func offersGrid(_ listed: Listed) -> Bool { listed.running.count > 1 }

    /// The device's shape, for its small picture and for the large quiet one while it is off.
    enum Shape: Sendable { case phone, homePhone, android, tablet, watch, tv, headset }
    static func shape(_ entry: DeviceEntry) -> Shape {
        let name = entry.name.lowercased()
        if entry.platform == "android" { return name.contains("tablet") || name.contains("tab ") ? .tablet : .android }
        if name.contains("ipad") { return .tablet }
        if name.contains("watch") { return .watch }
        if name.contains("apple tv") { return .tv }
        if name.contains("vision") { return .headset }
        return name.contains("iphone se") ? .homePhone : .phone
    }

    // MARK: Three parts

    static let listWidth: CGFloat = 240
    static let sideWidth: CGFloat = 270
    /// Where the elements of a screen are marked (Annotate) the right part is a little wider.
    static let annotateWidth: CGFloat = 330
    private static let leastCanvas: CGFloat = 400
    private static let leastAsked: CGFloat = 280

    struct Parts: Equatable, Sendable {
        /// False: the list is a small button at the top left.
        public var list: Bool
        public var side: Bool
        public init(list: Bool, side: Bool) { self.list = list; self.side = side }
    }
    /// Narrow: the right part folds away first, then the list. `asked`: he opened the right part in this narrow window
    /// himself (or annotates); then the list makes room for it. Nothing ever lies over anything.
    static func parts(width: CGFloat, side: Bool, asked: Bool = false, sideWidth: CGFloat = DeviceScreens.sideWidth) -> Parts {
        if side, width >= listWidth + leastCanvas + sideWidth { return Parts(list: true, side: true) }
        if asked, width >= leastAsked + sideWidth { return Parts(list: false, side: true) }
        return Parts(list: width >= listWidth + leastCanvas, side: false)
    }

    // MARK: Zoom

    enum Zoom: Equatable, Sendable {
        case fit
        /// 1: as large as the device's own points.
        case scale(CGFloat)
    }
    static let zoomRange: ClosedRange<CGFloat> = 0.25...3
    /// One step larger or smaller than what is shown now.
    static func zoomed(_ shown: CGFloat, larger: Bool) -> Zoom {
        .scale(min(max(shown * (larger ? 1.25 : 0.8), zoomRange.lowerBound), zoomRange.upperBound))
    }

    // MARK: The right part

    enum Side: String, CaseIterable, Sendable { case settings = "Settings", apps = "Apps", info = "Info" }
    /// A device that is off has no settings to read and no apps to list: only what it is.
    static func sides(_ entry: DeviceEntry) -> [Side] { entry.available ? Side.allCases : [.info] }
}

/// The values a device has now, from `devices:settings`. What is nil could not be read, and has no row.
public struct DeviceScreenSettings: Equatable, Sendable {
    public struct TextSize: Equatable, Sendable {
        public var steps: [String]
        public var at: Int
        public init(steps: [String], at: Int) { self.steps = steps; self.at = at }
    }
    public enum Row: String, Sendable { case appearance, textSize, language }
    /// "light" or "dark".
    public var appearance: String?
    public var textSize: TextSize?
    public var language: String?

    public init(appearance: String? = nil, textSize: TextSize? = nil, language: String? = nil) {
        self.appearance = appearance; self.textSize = textSize; self.language = language
    }
    public init(json: Any?) {
        let row = json as? [String: Any] ?? [:]
        appearance = (row["appearance"] as? String).flatMap { ["light", "dark"].contains($0) ? $0 : nil }
        if let size = row["textSize"] as? [String: Any], let steps = size["steps"] as? [String], let value = size["value"] as? String,
           steps.count > 1, let at = steps.firstIndex(of: value) { textSize = TextSize(steps: steps, at: at) }
        language = (row["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    }
    public var rows: [Row] {
        [appearance == nil ? nil : .appearance, textSize == nil ? nil : .textSize, language == nil ? nil : .language].compactMap { $0 }
    }
    /// The languages offered, by their names, the device's own among them.
    public static let offered = ["en", "ar", "zh-Hans", "zh-Hant", "nl", "fr", "de", "he", "hi", "id", "it", "ja", "ko", "pl", "pt-BR", "ru", "es", "sv", "th", "tr", "uk", "ur", "vi"]
    public static func name(_ code: String) -> String {
        // "English (US)", not "English (United States)": it stands in a narrow row.
        let parts = code.split(separator: "-").map(String.init), region = parts.count > 1 && parts.last!.count == 2 ? parts.last! : nil
        let language = region == nil ? code : parts.dropLast().joined(separator: "-")
        return (Locale(identifier: "en").localizedString(forIdentifier: language) ?? language) + (region.map { " (\($0))" } ?? "")
    }
    /// "en-US" is the "en" of the list: the device's own code stands in its place.
    public static func languages(with own: String?) -> [String] {
        var codes = offered
        if let own, !codes.contains(own) {
            if let same = codes.firstIndex(of: String(own.prefix { $0 != "-" })) { codes[same] = own } else { codes.append(own) }
        }
        return codes.sorted { name($0) < name($1) }
    }
}

/// An installed app, from `devices:apps`.
public struct DeviceScreenApp: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var version: String
    /// Its picture's file, where this Mac has one.
    public var icon: String?
    public init(id: String, name: String, version: String = "", icon: String? = nil) { self.id = id; self.name = name; self.version = version; self.icon = icon }
    public init?(json: Any?) {
        guard let row = json as? [String: Any], let id = row["app"] as? String, !id.isEmpty else { return nil }
        self.init(id: id, name: row["name"] as? String ?? id, version: row["version"] as? String ?? "", icon: row["icon"] as? String)
    }
}

/// What a device is, from `devices:about`.
public struct DeviceScreenAbout: Equatable, Sendable {
    public var model: String?, system: String?, screen: String?
    public init(model: String? = nil, system: String? = nil, screen: String? = nil) { self.model = model; self.system = system; self.screen = screen }
    public init(json: Any?) {
        let row = json as? [String: Any] ?? [:]
        self.init(model: row["model"] as? String, system: row["system"] as? String, screen: row["screen"] as? String)
    }
}
