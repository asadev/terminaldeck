import Foundation
import TerminalDeckNativeCore

/// The app under test on an iOS Simulator (`simctl`) or an Android device (`adb`): install it, empty it, close and open
/// it again, take it off, say what is installed. Headless commands only, never Simulator.app or an emulator window. A
/// command that failed answers with the first lines of its own error, so the app's builder reads the real reason.
public struct BackendAppDeviceApps: Sendable {
    /// What devices_open_app was asked to do, in the order it is done.
    public struct Order: Sendable, Equatable {
        public var app: String?, installPath: String?, url: String?
        /// For the app at its start: words on an iOS Simulator, key=value on Android.
        public var arguments: [String] = []
        public var restart = false, reset = false, uninstall = false
        public init(app: String? = nil, installPath: String? = nil, url: String? = nil, arguments: [String] = [],
                    restart: Bool = false, reset: Bool = false, uninstall: Bool = false) {
            self.app = app; self.installPath = installPath; self.url = url; self.arguments = arguments
            self.restart = restart; self.reset = reset; self.uninstall = uninstall
        }
        public var isEmpty: Bool { app == nil && installPath == nil && url == nil }
    }

    typealias V = NativeRPCValue
    typealias S = BackendDeckToolsMachinesShared
    let platform: BackendAppDevicePlatform
    let id: String
    init(platform: BackendAppDevicePlatform, id: String) { self.platform = platform; self.id = id }

    var udid: String? { id.hasPrefix("ios:") && UUID(uuidString: String(id.dropFirst(4))) != nil ? String(id.dropFirst(4)) : nil }
    var serial: String? { BackendAndroidScreenRecord.serial(id) }

    // MARK: Commands

    static let xcrun = "/usr/bin/xcrun"
    /// `simctl <verb> <udid> …`; the output, or its own words as the error. `reads`: the output is what was asked for (a
    /// log, a list), not how it went, so only the exit says whether it failed.
    @discardableResult func simctl(_ arguments: [String], _ failure: String, timeout: Int = 60_000, reads: Bool = false) async throws -> String {
        try Self.answered(await platform.run(Self.xcrun, ["simctl"] + arguments, timeout), failure, reads: reads)
    }
    func adb() throws -> String {
        guard let adb = platform.tool("platform-tools/adb") else { throw NativeRPCError(code: "unavailable", message: "adb is not installed on this Mac (Android Studio's platform tools).") }
        return adb
    }
    @discardableResult func adb(_ arguments: [String], _ failure: String, timeout: Int = 60_000, reads: Bool = false) async throws -> String {
        guard let serial else { throw S.refused("\(id) is not an Android device.") }
        return try Self.answered(await platform.run(try adb(), ["-s", serial] + arguments, timeout), failure, reads: reads)
    }
    static func answered(_ result: BackendAppSessionCommandResult, _ failure: String, reads: Bool = false) throws -> String {
        if reads, result.ok { return result.stdout }
        // adb and pm answer some failures with a clean exit and "Failure [...]" or "Error: ..." in their output.
        let said = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let failed = said.hasPrefix("Failure") || said.contains("\nFailure") || said.hasPrefix("Error:") || said.contains("\nError:") || said.contains("Exception occurred")
        if result.ok, !failed { return result.stdout }
        let why = reason(result)
        throw NativeRPCError(code: "device-fault", message: why.isEmpty ? failure : failure + " " + why)
    }
    /// The first lines of a command's own error, without secrets.
    static func reason(_ result: BackendAppSessionCommandResult) -> String {
        if result.killed { return "The device did not answer in time." }
        let words = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? result.stdout : result.stderr
        let lines = words.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "Performing Streamed Install" }
        return String(BackendSharedRedact.redact(lines.prefix(6).joined(separator: "\n")).prefix(900))
    }
    /// One word for the phone's own shell: whatever is in it, it stays one word.
    static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func identifier(_ app: String) throws -> String {
        guard BackendSharedText.matches(app, #"^[A-Za-z0-9][A-Za-z0-9._-]{0,200}$"#) else {
            throw S.refused("“\(BackendDeckToolsMachinesDeviceRules.clip(app, max: 60))” is not a bundle id or package name. They look like com.example.app; devices_open_app with apps: true lists what is installed.")
        }
        return app
    }

    // MARK: What is installed

    func installed() async throws -> V {
        let rows: [V]
        if let udid {
            rows = Self.simulatorApps(try await simctl(["listapps", udid], "The installed apps could not be read.", reads: true))
        } else {
            rows = Self.packages(try await adb(["shell", "pm", "list", "packages", "-3"], "The installed apps could not be read.", reads: true))
        }
        return .array(rows)
    }
    /// `simctl listapps` (a property list): the apps somebody installed, not the ones that came with the phone.
    static func simulatorApps(_ text: String) -> [V] {
        guard let list = try? PropertyListSerialization.propertyList(from: Data(text.utf8), options: [], format: nil) as? [String: Any] else { return [] }
        return list.compactMap { id, value -> (String, V)? in
            guard let app = value as? [String: Any], app["ApplicationType"] as? String != "System" else { return nil }
            let name = (app["CFBundleDisplayName"] ?? app["CFBundleName"]) as? String ?? id
            var row: [V.Field] = [.init("app", .string(id)), .init("name", .string(name))]
            if let version = app["CFBundleShortVersionString"] ?? app["CFBundleVersion"] { row.append(.init("version", .string("\(version)"))) }
            return (id, .object(row))
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }
    static func packages(_ text: String) -> [V] {
        text.components(separatedBy: .newlines).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return line.hasPrefix("package:") ? String(line.dropFirst(8)) : nil
        }.sorted().map { .object([.init("app", .string($0))]) }
    }

    // MARK: Doing it

    /// What was done, in plain words, one line each.
    func carry(out order: Order) async throws -> V {
        guard udid != nil || serial != nil else { throw NativeRPCError(code: "device-fault", message: "That phone cannot open apps here.") }
        var done: [String] = []
        let settings = order.app?.lowercased() == "settings"
        let app = try order.app.map { settings ? "settings" : try Self.identifier($0) }
        if settings, order.reset || order.uninstall { throw S.refused("Settings is part of the phone. It cannot be emptied or taken off.") }
        if order.uninstall {
            guard let app else { throw S.refused("Say which app to take off (app).") }
            try await uninstall(app); done.append("took \(app) off")
        } else if order.reset {
            guard let app = app ?? order.installPath.flatMap(Self.bundleID) else { throw S.refused("Say which app to empty (app).") }
            // With a build to install, the old copy goes first: a fresh install has no data.
            if order.installPath == nil { try await empty(app) } else if await isInstalled(app) { try await uninstall(app) }
            done.append("emptied \(app)")
        }
        if let path = order.installPath { try await install(path); done.append("installed \((path as NSString).lastPathComponent)") }
        if let app, !order.uninstall || order.installPath != nil {
            done.append(try await launch(app, arguments: order.arguments, restart: order.restart || !order.arguments.isEmpty))
        }
        if let url = order.url { try await open(url); done.append("opened \(url)") }
        return .array(done.map(V.string))
    }

    func install(_ path: String) async throws {
        guard FileManager.default.fileExists(atPath: path) else { throw S.refused("There is no \((path as NSString).lastPathComponent) at that path on this Mac.") }
        if let udid { try await simctl(["install", udid, path], "The app could not be installed on the simulator.", timeout: 120_000) }
        else { try await adb(["install", "-r", path], "The app could not be installed on the phone.", timeout: 120_000) }
    }
    private func uninstall(_ app: String) async throws {
        if let udid { try await simctl(["uninstall", udid, app], "The app could not be taken off the simulator.") }
        else { try await adb(["uninstall", app], "The app could not be taken off the phone.") }
    }
    private func isInstalled(_ app: String) async -> Bool {
        if let udid { return await platform.run(Self.xcrun, ["simctl", "get_app_container", udid, app], 20_000).ok }
        guard let serial, let adb = try? adb() else { return false }
        return await platform.run(adb, ["-s", serial, "shell", "pm", "path", app], 20_000).stdout.contains("package:")
    }
    /// The app as it was on its first day. A simulator has no command for it: the same build is taken off and put back.
    private func empty(_ app: String) async throws {
        guard let udid else { try await adb(["shell", "pm", "clear", app], "The app's data could not be emptied."); return }
        let bundle = try await simctl(["get_app_container", udid, app, "app"], "The app was not found on the simulator.", reads: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard bundle.contains("/Containers/Bundle/Application/"), bundle.hasSuffix(".app") else { throw S.refused("\(app) is part of the phone. It cannot be emptied.") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-app-reset-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent((bundle as NSString).lastPathComponent)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: bundle), to: copy)
        try await uninstall(app)
        try await install(copy.path)
    }
    static func bundleID(_ path: String) -> String? {
        let info = URL(fileURLWithPath: path).appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: info) else { return nil }
        return ((try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any])?["CFBundleIdentifier"] as? String
    }

    private func launch(_ app: String, arguments: [String], restart: Bool) async throws -> String {
        let settings = app == "settings", again = restart ? "closed and opened \(app) again" : nil
        if let udid {
            try await simctl(["launch"] + (restart ? ["--terminate-running-process"] : []) + [udid, settings ? "com.apple.Preferences" : app] + arguments,
                             "The app could not be opened on the simulator.")
            return again ?? "opened \(app)"
        }
        guard let serial else { throw NativeRPCError(code: "device-fault", message: "That phone cannot open apps here.") }
        let extras = try Self.extras(arguments)
        if restart { try await adb(["shell", "am", "force-stop", settings ? "com.android.settings" : app], "The app could not be closed.") }
        let opened = try await BackendANDROIDPhoneOpenApp.launchAndroid(app, serial: serial, executable: try adb(), executor: platform.executor, extras: extras)
        return opened == "opened \(app)" ? again ?? opened : opened
    }
    /// Android has no words after an app's name: each `key=value` is an extra of the start.
    static func extras(_ arguments: [String]) throws -> [String] {
        try arguments.flatMap { argument -> [String] in
            guard let cut = argument.firstIndex(of: "="), cut != argument.startIndex else {
                throw S.refused("On Android each argument is key=value; it reaches the app as an extra of its start.")
            }
            return ["--es", quoted(String(argument[..<cut])), quoted(String(argument[argument.index(after: cut)...]))]
        }
    }
    /// adb hands its words to the phone's shell, which would cut a link at its first "&".
    func open(_ url: String) async throws {
        if let udid { try await simctl(["openurl", udid, url], "The link could not be opened on the simulator."); return }
        try await adb(["shell", "am", "start", "-a", "android.intent.action.VIEW", "-d", Self.quoted(url)], "The link could not be opened on the phone.")
    }

    // MARK: Gestures without the window's direct path

    /// Android's own input command: a double tap and hold-then-drag. It has no second finger.
    func gesture(_ gesture: BackendAppDeviceGesture) async throws {
        guard serial != nil else { throw S.refused("The simulator's input helper is not ready, so nothing was sent. Open the device (devices_open) and try again.") }
        let failed = "The phone's screen could not be measured."
        let width: Double, height: Double
        if let now = try? await adb(["shell", BackendAppDeviceAndroidParsing.screenQuestion], failed, timeout: 8_000, reads: true),
           let shown = BackendAppDeviceAndroidParsing.screen(now) {
            (width, height) = (Double(shown.width), Double(shown.height))
        } else {
            let measured = try await adb(["shell", "wm", "size"], failed, timeout: 8_000, reads: true)
            let turned = try await adb(["shell", "dumpsys", "input"], failed, timeout: 8_000, reads: true)
            guard let size = BackendAppDeviceAndroidParsing.size(measured) else { throw S.refused(failed + " Nothing was sent.") }
            let wide = (BackendAppDeviceAndroidParsing.rotation(turned) ?? 0) % 2 == 1
            (width, height) = (Double(wide ? size.height : size.width), Double(wide ? size.width : size.height))
        }
        func place(_ x: Double, _ y: Double) -> [String] { [String(Int(x * (width - 1))), String(Int(y * (height - 1)))] }
        switch gesture {
        case let .doubleTap(x, y):
            let tap = "input tap " + place(x, y).joined(separator: " ")
            try await adb(["shell", tap + " & sleep 0.1; " + tap], "The phone did not take the double tap.", timeout: 15_000)
        case let .drag(fromX, fromY, toX, toY, _, ms):
            try await adb(["shell", "input", "draganddrop"] + place(fromX, fromY) + place(toX, toY) + [String(ms)],
                          "The phone did not take the drag.", timeout: 20_000 + ms)
        case .pinch: throw S.refused("A pinch needs two fingers, and this phone takes only one from here (an iOS Simulator or an upright Android emulator takes two). Nothing was sent.")
        }
    }
}
