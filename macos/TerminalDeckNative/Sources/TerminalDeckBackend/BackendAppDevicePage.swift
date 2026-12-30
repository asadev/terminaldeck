import Foundation
import TerminalDeckNativeCore

/// What the Screens page asks about the device it shows (27 Dec 2026, the page that looks like Xcode's Device Hub): the
/// values the device has NOW, its installed apps, what it is, and the models a new simulator can be. Reading only;
/// every change goes through the same requests the device tools use (`BackendAppDeviceRequest.set`, `.app`, `create`).
/// A value that cannot be read is left out, and then the page has no row for it.
struct BackendAppDevicePage: Sendable {
    typealias V = NativeRPCValue
    let platform: BackendAppDevicePlatform
    let id: String
    private var apps: BackendAppDeviceApps { .init(platform: platform, id: id) }

    // MARK: Settings

    /// Text sizes from small to large, in each system's own words.
    static let simulatorSizes = ["extra-small", "small", "medium", "large", "extra-large", "extra-extra-large", "extra-extra-extra-large",
                                 "accessibility-medium", "accessibility-large", "accessibility-extra-large",
                                 "accessibility-extra-extra-large", "accessibility-extra-extra-extra-large"]
    static let androidSizes = ["0.85", "1.0", "1.15", "1.3", "1.5", "1.8", "2.0"]

    /// {appearance: light|dark, textSize: {value, steps}, language}; only what this device answered.
    func settings() async -> V {
        var value: [V.Field] = []
        if let udid = apps.udid {
            async let look = try? apps.simctl(["ui", udid, "appearance"], "", timeout: 15_000, reads: true)
            async let size = try? apps.simctl(["ui", udid, "content_size"], "", timeout: 15_000, reads: true)
            async let languages = try? apps.simctl(["spawn", udid, "defaults", "read", "Apple Global Domain", "AppleLanguages"], "", timeout: 20_000, reads: true)
            if let look = Self.word(await look), ["light", "dark"].contains(look) { value.append(.init("appearance", .string(look))) }
            if let size = Self.word(await size), Self.simulatorSizes.contains(size) { value.append(.init("textSize", Self.size(size, Self.simulatorSizes))) }
            if let language = await languages.flatMap(Self.firstLanguage) { value.append(.init("language", .string(language))) }
        } else {
            async let look = try? apps.adb(["shell", "cmd", "uimode", "night"], "", timeout: 15_000, reads: true)
            async let scale = try? apps.adb(["shell", "settings", "get", "system", "font_scale"], "", timeout: 15_000, reads: true)
            if let look = await look.flatMap(Self.nightMode) { value.append(.init("appearance", .string(look))) }
            if let scale = await scale.flatMap(Self.fontScale) { value.append(.init("textSize", Self.size(scale, Self.androidSizes))) }
        }
        return .object(value)
    }
    private static func size(_ value: String, _ steps: [String]) -> V {
        .object([.init("value", .string(value)), .init("steps", .array(steps.map(V.string)))])
    }
    static func word(_ text: String?) -> String? {
        let word = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return word.isEmpty ? nil : word
    }
    /// `defaults read` prints a list: the first code in it.
    static func firstLanguage(_ text: String) -> String? {
        text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }).first
            .map { $0.replacingOccurrences(of: "_", with: "-") }
            .flatMap { BackendSharedText.matches($0, #"^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,2}$"#) ? $0 : nil }
    }
    /// "Night mode: yes". A phone that follows the clock says "auto": that is neither, so it is not shown.
    static func nightMode(_ text: String) -> String? {
        guard let said = text.lowercased().components(separatedBy: "night mode:").dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return said.hasPrefix("yes") ? "dark" : said.hasPrefix("no") ? "light" : nil
    }
    /// The step nearest to the phone's own scale; a phone nobody changed answers "null" (its usual size).
    static func fontScale(_ text: String) -> String? {
        guard let word = word(text) else { return nil }
        guard let scale = word == "null" ? 1 : Double(word) else { return nil }
        return androidSizes.min { abs(Double($0)! - scale) < abs(Double($1)! - scale) }
    }

    // MARK: Apps

    /// The installed apps as `installed()` lists them, with what the page also shows: a picture file, and on Android the version.
    func installedApps() async throws -> V {
        if let udid = apps.udid {
            return .array(Self.simulatorApps(try await apps.simctl(["listapps", udid], "The installed apps could not be read.", reads: true)))
        }
        async let versions = try? apps.adb(["shell", "dumpsys", "package", "packages"], "", timeout: 30_000, reads: true)
        let rows = try await apps.installed().elements ?? []
        let known = Self.versions(await versions ?? "")
        return .array(rows.map { row in row["app"].string.flatMap { known[$0] }.map { row.setting("version", .string($0)) } ?? row })
    }
    static func simulatorApps(_ text: String, folder: (String) -> [String] = { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }) -> [V] {
        let list = (try? PropertyListSerialization.propertyList(from: Data(text.utf8), options: [], format: nil)) as? [String: Any] ?? [:]
        let rows = BackendAppDeviceApps.simulatorApps(text).map { row -> V in
            guard let id = row["app"].string, let path = (list[id] as? [String: Any])?["Path"] as? String else { return row }
            let icons = folder(path).filter { $0.hasPrefix("AppIcon") && $0.hasSuffix(".png") && !$0.contains("~ipad") }
            guard let icon = icons.sorted(by: { ($0.contains("60x60@") ? 1 : 0, $0) > ($1.contains("60x60@") ? 1 : 0, $1) }).first else { return row }
            return row.setting("icon", .string((path as NSString).appendingPathComponent(icon)))
        }
        return rows.sorted { ($0["name"].string ?? "").localizedCaseInsensitiveCompare($1["name"].string ?? "") == .orderedAscending }
    }
    /// "Package [com.example] (…):" and, inside it, its first "versionName=".
    static func versions(_ text: String) -> [String: String] {
        var found: [String: String] = [:], app = ""
        for line in text.split(separator: "\n") {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("Package ["), let end = line.firstIndex(of: "]") { app = String(line[line.index(line.startIndex, offsetBy: 9)..<end]) }
            else if line.hasPrefix("versionName="), !app.isEmpty, found[app] == nil { found[app] = String(line.dropFirst(12)) }
        }
        return found
    }

    // MARK: What it is

    /// {model, system, screen}: read from this Mac's own files for a simulator or emulator, so it is there while it is off too.
    func about(folder: URL?) async -> V {
        var value: [V.Field] = []
        func add(_ key: String, _ text: String?) { if let text = Self.word(text) { value.append(.init(key, .string(text))) } }
        if apps.udid != nil {
            guard let folder, let type = Self.plist(folder.appendingPathComponent("device.plist"))["deviceType"] as? String,
                  let listed = try? await apps.simctl(["list", "devicetypes", "-j"], "", timeout: 20_000, reads: true),
                  let json = try? V.parseJSON(Data(listed.utf8)),
                  let row = json["devicetypes"].elements?.first(where: { $0["identifier"].string == type }) else { return .object(value) }
            add("model", row["name"].string)
            if let bundle = row["bundlePath"].string {
                add("screen", Self.screen(Self.plist(URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Resources/capabilities.plist"))))
            }
        } else if let folder {
            let config = Self.config((try? String(contentsOf: folder.appendingPathComponent("config.ini"), encoding: .utf8)) ?? "")
            add("model", config["hw.device.name"]?.replacingOccurrences(of: "_", with: " ").capitalized)
            if let width = config["hw.lcd.width"], let height = config["hw.lcd.height"] { add("screen", "\(width) × \(height)") }
        } else if apps.serial != nil {
            add("model", try? await apps.adb(["shell", "getprop", "ro.product.model"], "", timeout: 8_000, reads: true))
            if let measured = try? await apps.adb(["shell", "wm", "size"], "", timeout: 8_000, reads: true),
               let size = BackendAppDeviceAndroidParsing.size(measured) { add("screen", "\(Int(size.width)) × \(Int(size.height))") }
        }
        if apps.serial != nil, let version = Self.word(try? await apps.adb(["shell", "getprop", "ro.build.version.release"], "", timeout: 8_000, reads: true)) {
            add("system", "Android " + version)
        }
        return .object(value)
    }
    private static func plist(_ file: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        return (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] ?? [:]
    }
    /// Its first display is its own screen; the others are what can be plugged into it.
    static func screen(_ capabilities: [String: Any]) -> String? {
        guard let displays = (capabilities["capabilities"] as? [String: Any])?["displays"] as? [[String: Any]], let own = displays.first,
              let width = (own["width"] as? NSNumber)?.intValue, let height = (own["height"] as? NSNumber)?.intValue, width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }
    static func config(_ text: String) -> [String: String] {
        Dictionary(text.split(separator: "\n").compactMap { line in
            line.firstIndex(of: "=").map { (line[..<$0].trimmingCharacters(in: .whitespaces), line[line.index(after: $0)...].trimmingCharacters(in: .whitespaces)) }
        }, uniquingKeysWith: { $1 })
    }

    // MARK: A new simulator

    /// {system, models}: the iPhones and iPads of the newest iOS on this Mac, newest first as Apple lists them.
    static func models(_ json: V) -> V {
        guard let choice = try? BackendAppDeviceCreate.choose(json, model: nil, system: nil),
              let row = json["runtimes"].elements?.first(where: { $0["identifier"].string == choice.systemID }) else { return .object([]) }
        let names = (row["supportedDeviceTypes"].elements ?? []).compactMap { $0["name"].string }.filter { $0.hasPrefix("iPhone") || $0.hasPrefix("iPad") }
        return .object([.init("system", .string(choice.system)), .init("models", .array(names.map(V.string)))])
    }
}

extension BackendAppDeviceManager {
    private func page(_ id: String) -> BackendAppDevicePage { .init(platform: platform, id: id) }
    func pageSettings(_ id: String) async -> NativeRPCValue { await page(id).settings() }
    func pageApps(_ id: String) async throws -> NativeRPCValue { try await page(id).installedApps() }
    func pageAbout(_ id: String) async -> NativeRPCValue { await page(id).about(folder: try? await deviceFolder(id)) }
    func pageModels() async throws -> NativeRPCValue {
        let listed = await platform.run(BackendAppDeviceApps.xcrun, ["simctl", "list", "-j", "runtimes"], 30_000)
        guard listed.ok, let json = try? NativeRPCValue.parseJSON(Data(listed.stdout.utf8)) else { return .object([]) }
        return BackendAppDevicePage.models(json)
    }
    /// One setting: the same request devices_set makes. A refusal comes back in its own words.
    func pageSet(_ id: String, _ asked: NativeRPCValue) async throws {
        var change = BackendAppDeviceSettings.Change()
        if let look = asked["appearance"].string {
            guard ["light", "dark"].contains(look) else { throw BackendDeckToolsMachinesShared.refused("The appearance is light or dark.") }
            change.appearance = look
        }
        change.textStep = asked["textSize"].string; change.language = asked["language"].string
        _ = try await more(id, .set(change))
    }
    /// Open, install or take off one app: the same request devices_open_app makes.
    func pageApp(_ id: String, _ asked: NativeRPCValue) async throws {
        if let path = asked["install"].string { _ = try await more(id, .app(.init(installPath: path))); return }
        guard let app = asked["app"].string, !app.isEmpty else { throw BackendDeckToolsMachinesShared.refused("Choose an app.") }
        _ = try await more(id, .app(.init(app: app, uninstall: asked["remove"].bool == true)))
    }
}
