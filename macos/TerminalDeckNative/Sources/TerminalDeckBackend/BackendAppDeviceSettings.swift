import Foundation
import TerminalDeckNativeCore

/// devices_set: the state an app is tested in. Several values in one call, each done by itself: one that the device
/// cannot do is said in words and the others still happen.
public struct BackendAppDeviceSettings: Sendable {
    public struct Permission: Sendable, Equatable {
        public let name: String, access: String
        public init(name: String, access: String) { self.name = name; self.access = access }
    }
    public struct Change: Sendable, Equatable {
        public var app: String?
        public var permissions: [Permission] = []
        /// A place, or `clearLocation`.
        public var latitude: Double?, longitude: Double?, clearLocation = false
        public var appearance: String?, textSize: String?, language: String?
        /// A text size in the device's own words (the Screens page only).
        public var textStep: String?
        public var push: NativeRPCValue?
        public var clipboard: String?, photo: String?
        public init() {}
    }
    typealias V = NativeRPCValue
    typealias S = BackendDeckToolsMachinesShared
    static let accesses = ["allow", "deny", "reset"]
    static let sizes: [(name: String, ios: String, android: String)] = [
        ("small", "small", "0.85"), ("default", "large", "1.0"), ("large", "extra-extra-large", "1.15"),
        ("extra-large", "accessibility-medium", "1.3"), ("largest", "accessibility-extra-extra-extra-large", "2.0")]
    /// `simctl privacy`'s own names.
    static let simulatorPermissions = ["calendar", "contacts", "contacts-limited", "location", "location-always", "photos", "photos-add",
                                       "media-library", "microphone", "motion", "reminders", "siri", "all"]
    static let androidPermissions: [String: [String]] = [
        "camera": ["CAMERA"], "microphone": ["RECORD_AUDIO"], "contacts": ["READ_CONTACTS", "WRITE_CONTACTS"],
        "calendar": ["READ_CALENDAR", "WRITE_CALENDAR"], "location": ["ACCESS_FINE_LOCATION", "ACCESS_COARSE_LOCATION"],
        "location-always": ["ACCESS_FINE_LOCATION", "ACCESS_COARSE_LOCATION", "ACCESS_BACKGROUND_LOCATION"],
        "photos": ["READ_MEDIA_IMAGES", "READ_MEDIA_VIDEO", "READ_EXTERNAL_STORAGE"], "notifications": ["POST_NOTIFICATIONS"],
        "motion": ["ACTIVITY_RECOGNITION"], "phone": ["READ_PHONE_STATE", "CALL_PHONE"], "messages": ["READ_SMS", "SEND_SMS", "RECEIVE_SMS"],
        "nearby": ["BLUETOOTH_SCAN", "BLUETOOTH_CONNECT", "NEARBY_WIFI_DEVICES"]]
    static let photoKinds = ["png", "jpg", "jpeg", "heic", "gif", "webp", "mp4", "mov", "m4v"]
    static let mostPush = 4_096

    let platform: BackendAppDevicePlatform
    let id: String
    private var apps: BackendAppDeviceApps { .init(platform: platform, id: id) }
    init(platform: BackendAppDevicePlatform, id: String) { self.platform = platform; self.id = id }

    func apply(_ change: Change) async throws -> V {
        var done: [V] = [], notDone: [V] = []
        func each(_ what: String, _ work: () async throws -> String) async {
            do { done.append(.string(try await work())) }
            catch { notDone.append(.object([.init("what", .string(what)), .init("why", .string(BackendDeckToolsMachinesDeviceRules.words(error)))])) }
        }
        for permission in change.permissions {
            await each("permission " + permission.name) { try await self.permission(permission, app: try self.app(change)) }
        }
        if change.clearLocation || change.latitude != nil {
            await each("location") { try await self.location(change) }
        }
        if let look = change.appearance { await each("appearance") { try await self.appearance(look) } }
        if let size = change.textSize { await each("textSize") { try await self.textSize(size) } }
        if let step = change.textStep { await each("textSize") { try await self.textStep(step) } }
        if let language = change.language { await each("language") { try await self.language(language, app: change.app) } }
        if let photo = change.photo { await each("photo") { try await self.photo(photo) } }
        if let clipboard = change.clipboard { await each("clipboard") { try await self.clipboard(clipboard) } }
        if let push = change.push { await each("push") { try await self.push(push, app: try self.app(change)) } }
        if done.isEmpty { throw S.refused("Nothing was changed. " + notDone.compactMap { $0["why"].string }.joined(separator: " ")) }
        var value: [V.Field] = [.init("deviceId", .string(id)), .init("done", .array(done))]
        if !notDone.isEmpty { value.append(.init("notDone", .array(notDone))) }
        return .object(value)
    }
    private func app(_ change: Change) throws -> String {
        guard let app = change.app else { throw S.refused("Say which app it is for (app).") }
        return try BackendAppDeviceApps.identifier(app)
    }

    private func permission(_ asked: Permission, app: String) async throws -> String {
        let words = "\(asked.name) for \(app): \(asked.access)"
        if let udid = apps.udid {
            guard Self.simulatorPermissions.contains(asked.name) else {
                throw S.refused(asked.name == "camera" ? "An iOS Simulator has no camera, so it has no camera permission to set."
                    : asked.name == "notifications" ? "Apple gives no way to set the notifications permission of a simulator: let the app ask, and tap its answer with devices_tap."
                    : "An iOS Simulator has no \(asked.name) permission. It has: \(Self.simulatorPermissions.joined(separator: ", ")).")
            }
            let verb = ["allow": "grant", "deny": "revoke"][asked.access] ?? "reset"
            try await apps.simctl(["privacy", udid, verb, asked.name, app], "The permission could not be set.")
            return words
        }
        let full = asked.name.hasPrefix("android.permission.") ? [asked.name] : (Self.androidPermissions[asked.name] ?? []).map { "android.permission." + $0 }
        guard !full.isEmpty, full.allSatisfy({ BackendSharedText.matches($0, #"^android\.permission\.[A-Z0-9_]{1,80}$"#) }) else {
            throw S.refused("There is no \(asked.name) permission. Use one of: \(Self.androidPermissions.keys.sorted().joined(separator: ", ")), or its full android.permission name.")
        }
        // The app declares some of a group only (READ_MEDIA_IMAGES or the older one): what it has is set.
        var set = 0, why: (any Error)?
        for name in full {
            do {
                try await apps.adb(["shell", "pm", asked.access == "allow" ? "grant" : "revoke", app, name], "The permission could not be set.", timeout: 20_000)
                if asked.access == "reset" { _ = try? await apps.adb(["shell", "pm", "clear-permission-flags", app, name, "user-set", "user-fixed"], "", timeout: 20_000) }
                set += 1
            } catch { why = why ?? error }
        }
        if set == 0 { throw why ?? S.refused("The permission could not be set.") }
        return words
    }

    private func location(_ change: Change) async throws -> String {
        if let udid = apps.udid {
            guard let latitude = change.latitude, let longitude = change.longitude else {
                try await apps.simctl(["location", udid, "clear"], "The location could not be cleared."); return "location cleared"
            }
            // Its own argument ends the options: a place in the south or west begins with "-".
            try await apps.simctl(["location", udid, "set", "\(latitude),\(longitude)"], "The location could not be set.")
            return "location \(latitude), \(longitude)"
        }
        guard apps.serial?.hasPrefix("emulator-") == true else { throw S.refused("A phone on a cable keeps its own location.") }
        guard let latitude = change.latitude, let longitude = change.longitude else { throw S.refused("An Android emulator keeps the last place it was given; give it another one instead.") }
        try await apps.adb(["emu", "geo", "fix", "\(longitude)", "\(latitude)"], "The location could not be set.", timeout: 15_000)
        return "location \(latitude), \(longitude)"
    }

    private func appearance(_ look: String) async throws -> String {
        if let udid = apps.udid { try await apps.simctl(["ui", udid, "appearance", look], "The appearance could not be changed.") }
        else { try await apps.adb(["shell", "cmd", "uimode", "night", look == "dark" ? "yes" : "no"], "The appearance could not be changed.", timeout: 15_000) }
        return look
    }
    private func textSize(_ name: String) async throws -> String {
        guard let size = Self.sizes.first(where: { $0.name == name }) else { throw S.refused("textSize is one of: \(Self.sizes.map(\.name).joined(separator: ", ")).") }
        try await textStep(apps.udid == nil ? size.android : size.ios)
        return "text size \(name)"
    }
    /// A step in the device's own words (`BackendAppDevicePage`): the Screens page's slider has all of them.
    @discardableResult private func textStep(_ step: String) async throws -> String {
        guard (apps.udid == nil ? BackendAppDevicePage.androidSizes : BackendAppDevicePage.simulatorSizes).contains(step) else { throw S.refused("That is not a text size of this device.") }
        if let udid = apps.udid { try await apps.simctl(["ui", udid, "content_size", step], "The text size could not be changed.") }
        else { try await apps.adb(["shell", "settings", "put", "system", "font_scale", step], "The text size could not be changed.", timeout: 15_000) }
        return "text size \(step)"
    }
    private func language(_ language: String, app: String?) async throws -> String {
        guard BackendSharedText.matches(language, #"^[A-Za-z]{2,3}([-_][A-Za-z0-9]{2,8}){0,2}$"#) else { throw S.refused("language is a code such as ar, ur or en-US.") }
        let code = language.replacingOccurrences(of: "_", with: "-")
        if let udid = apps.udid {
            for write in [["AppleLanguages", "-array", code], ["AppleLocale", "-string", code.replacingOccurrences(of: "-", with: "_")]] {
                try await apps.simctl(["spawn", udid, "defaults", "write", "Apple Global Domain"] + write, "The language could not be changed.", timeout: 20_000)
            }
            return "language \(code): an app takes it when it starts again (devices_open_app with restart), the phone's own screens after a restart (the command xcrun simctl shutdown \(udid), then devices_open)"
        }
        guard let app else { throw S.refused("On Android the language is set for one app: say which (app).") }
        try await apps.adb(["shell", "cmd", "locale", "set-app-locales", try BackendAppDeviceApps.identifier(app), "--locales", code],
                           "This phone cannot set an app's language (it needs Android 13 or newer).", timeout: 15_000)
        return "language \(code) for \(app)"
    }

    /// A photo or video of the Mac, put into the phone's library.
    private func photo(_ path: String) async throws -> String {
        let name = (path as NSString).lastPathComponent, kind = (path as NSString).pathExtension.lowercased()
        guard path.hasPrefix("/"), Self.photoKinds.contains(kind), FileManager.default.fileExists(atPath: path) else {
            throw S.refused("photo is the whole path of a picture or video on the Mac (\(Self.photoKinds.joined(separator: ", "))).")
        }
        if let udid = apps.udid { try await apps.simctl(["addmedia", udid, path], "The picture could not be added.", timeout: 120_000); return "added \(name) to Photos" }
        let place = "/sdcard/Pictures/td-\(UUID().uuidString.prefix(8)).\(kind)"
        try await apps.adb(["push", path, place], "The picture could not be added.", timeout: 120_000)
        // The gallery lists it once the phone's media index has read it: one way on Android 11 and newer, one before.
        _ = try? await apps.adb(["shell", "content", "call", "--method", "scan_volume", "--uri", "content://media", "--arg", "external_primary"], "", timeout: 30_000)
        _ = try? await apps.adb(["shell", "am", "broadcast", "-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE", "-d", "file://" + place], "", timeout: 15_000)
        return "added \(name) to the phone's pictures"
    }

    /// The device's own clipboard, never the Mac's.
    private func clipboard(_ text: String) async throws -> String {
        let words = "put \(text.count) characters on the phone's clipboard"
        if let udid = apps.udid {
            if await BackendAppDeviceOwnIOS.pasteboardReachesTheMac() {
                throw S.refused("Apple's Simulator app is open with Edit › Automatically Sync Pasteboard on, so the text would land on the person's own Mac clipboard. The clipboard was left as it is.")
            }
            let copied = await BackendAppDeviceDrivers.bytes(platform, BackendAppDeviceApps.xcrun, ["simctl", "pbcopy", udid], input: Data(text.utf8), timeoutMilliseconds: 15_000)
            guard copied.data != nil else { throw NativeRPCError(code: "device-fault", message: "The clipboard could not be set. " + copied.why) }
            return words
        }
        guard let routes = BackendAppDeviceDirectMore.shared.routes, apps.serial?.hasPrefix("emulator-") == true else {
            throw S.refused("A phone on a cable gives no way to its clipboard from here.")
        }
        _ = try await routes.copy(id, text)
        return words
    }

    /// A push message as Apple's own test tool delivers it. Android has none: its messages come from Google's servers.
    private func push(_ asked: V, app: String) async throws -> String {
        guard let udid = apps.udid else { throw S.refused("An Android device takes a push message only from the app's own server; there is no test message to send from here.") }
        let payload = try Self.payload(asked)
        let sent = await BackendAppDeviceDrivers.bytes(platform, BackendAppDeviceApps.xcrun, ["simctl", "push", udid, app, "-"], input: payload, timeoutMilliseconds: 20_000)
        guard sent.data != nil else { throw NativeRPCError(code: "device-fault", message: "The push message was not delivered. " + BackendSharedRedact.redact(sent.why)) }
        return "sent a push message to \(app) (it shows when the app has the notifications permission)"
    }
    static func payload(_ asked: V) throws -> Data {
        var payload = asked["payload"].fields == nil ? V.object([]) : asked["payload"]
        var aps = payload["aps"].fields == nil ? V.object([]) : payload["aps"]
        if asked["title"].string != nil || asked["body"].string != nil {
            aps = aps.setting("alert", .object(["title", "body"].compactMap { key in asked[key].string.map { .init(key, .string($0)) } }))
            if aps["sound"].isNullish { aps = aps.setting("sound", .string("default")) }
        }
        if let badge = asked["badge"].number { aps = aps.setting("badge", .number(badge)) }
        guard aps.fields?.isEmpty == false else { throw S.refused("A push message needs a title or a body (or payload with an aps object).") }
        payload = payload.setting("aps", aps)
        let data = Data(payload.compact.utf8)
        guard data.count <= mostPush else { throw S.refused("The push message is \(data.count) bytes and at most \(mostPush) are delivered.") }
        return data
    }
}
