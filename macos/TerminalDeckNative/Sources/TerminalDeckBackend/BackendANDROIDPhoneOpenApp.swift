import Foundation
import TerminalDeckNativeCore

/// One call for "open app X on a phone, in this session" (ANDROID lane, 10 Oct). Asad: sessions opened
/// Simulator.app or an emulator window instead of Terminal Deck's own phone panel. This tool picks the
/// session's phone (or a running one, or one it can start), attaches it to the calling session (asking
/// the person first when it is a new device), starts it headless, shows it in the session's phone panel,
/// then installs / launches / opens what was asked. iOS Simulator (simctl) and Android emulator (adb).
///
/// 26 Dec: a connected agent or Hoot needs no session for it. Without one the phone is on the page Screens under the
/// agent's name, and without a deviceId it is one nobody else uses (Asad: a cloud session works on its own). What is
/// done to the app itself is `BackendAppDeviceApps`, through the device service.
public struct BackendANDROIDPhoneOpenApp: Sendable {
    public static let id = "devices.open_app"
    /// How long the session's panel has to show the phone before the app is installed and opened anyway.
    static let showWithin: Double = 45
    let service: any BackendDeckToolsMachinesDeviceService
    let attachments: BackendUIGSessionSimulatorAttachments
    let macPictures: BackendDeckToolsMacPictures?

    public init(service: any BackendDeckToolsMachinesDeviceService, attachments: BackendUIGSessionSimulatorAttachments,
                macPictures: BackendDeckToolsMacPictures? = nil) {
        self.service = service; self.attachments = attachments; self.macPictures = macPictures
    }
    /// The app of this Mac asked for: deviceId "mac:app:…", or platform "mac" with the app in `app`. Nil for a phone.
    static func macApp(_ args: NativeRPCValue) throws -> String? {
        if case .app(let app)? = BackendMacAppTarget.parse(args["deviceId"].string) { return app }
        guard args["platform"].string == "mac" else { return nil }
        guard let raw = args["app"].string, !raw.isEmpty, case .app(let app)? = BackendMacAppTarget.parse(raw.hasPrefix(BackendMacAppTarget.appPrefix) ? raw : BackendMacAppTarget.appPrefix + raw) else {
            throw NativeRPCError.invalidArguments("Say which app of this Mac to open: app with its bundle id, such as com.apple.TextEdit, or deviceId mac:app:com.apple.TextEdit.")
        }
        return app
    }

    public func definitions(environment: any BackendDeckToolsMachinesEnvironment) throws -> [BackendDeckToolsDefinition] {
        func text(_ description: String) -> NativeRPCValue { .object([.init("type", .string("string")), .init("description", .string(description))]) }
        func yes(_ description: String) -> NativeRPCValue { .object([.init("type", .string("boolean")), .init("description", .string(description))]) }
        let schema: NativeRPCValue = .object([.init("type", .string("object")), .init("properties", .object([
            .init("platform", .object([.init("type", .string("string")), .init("enum", .array([.string("ios"), .string("android"), .string("mac")]))])),
            .init("app", text("Bundle id (iOS) or package (Android) to launch, or \"settings\" for the phone's Settings. Optional.")),
            .init("installPath", text("A built .app (iOS Simulator) or .apk (Android) on this Mac to install first. Optional.")),
            .init("url", text("A link or deep link to open on the phone. Optional.")),
            .init("deviceId", text("A specific device id from devices_list. Optional. By default a session gets its own phone, else a running one, else one that can start; a connected agent or Hoot gets the phone it already uses, else a running one nobody else uses, else one that can start.")),
            .init("sessionId", text("Connected agents and Hoot only: show it in this session's phone panel. Leave it out to work without a session; the phone is then on the page Screens. Sessions omit this.")),
            .init("arguments", .object([.init("type", .string("array")), .init("items", .object([.init("type", .string("string"))])), .init("maxItems", .number(30)),
                                        .init("description", .string("For the app at its start: launch arguments on an iOS Simulator, key=value extras on Android. The app is closed first when it is open."))])),
            .init("restart", yes("Close the app first when it is open, and open it again.")),
            .init("reset", yes("Empty the app's data first, as on the day it was installed.")),
            .init("uninstall", yes("Take the app off the phone. With installPath the new build goes on afterwards.")),
            .init("apps", yes("List the apps that were installed on the phone (id, name, version).")),
        ])), .init("required", .array([.string("platform")])), .init("additionalProperties", .bool(false))])
        let title = "Open an app on a phone"
        let spec = try BackendMCPTool(id: Self.id, wireName: "devices_open_app",
            description: title + ". Use this instead of `open -a Simulator`, `xcrun simctl boot/install/launch` or `emulator -avd`: it starts the iOS Simulator or Android emulator headless and installs/launches the app or opens the link. A session’s phone shows in its own phone panel inside Terminal Deck; attaching a new device to the session counts as a change and runs when the calling AI’s permission mode allows it. A connected agent or Hoot needs no session: the phone then shows on Terminal Deck’s page Screens under the agent’s name. It can also restart the app, start it with arguments, empty its data, take it off, or list the installed apps; when an install or a start fails the answer has the first lines of the real error. For Hoot, and an AI app that stands in for Hoot, platform mac (or deviceId mac:app:<bundle id>) opens an app of this Mac behind the other windows and answers its window ids for the other devices tools; it needs no session.",
            inputSchema: schema, tier: .alter, advertised: true)
        let service = self.service, attachments = self.attachments, macPictures = self.macPictures
        return [BackendDeckToolsDefinition(spec: spec, title: title, index: spec.description) { call, args in
            var prepared: BackendDeckToolsMachinesPolicy?
            do {
                let context = try await environment.context(for: call)
                try await environment.validate(arguments: args, schema: schema)
                if let app = try Self.macApp(args) {
                    guard let windows = macPictures?.windows(for: context), await macPictures?.authorize(context) == true else {
                        throw NativeRPCError(code: "device-refused", message: "Only Hoot, or an AI app that stands in for Hoot, opens apps of this Mac. Nothing was opened.")
                    }
                    guard ["installPath", "url", "arguments", "restart", "reset", "uninstall", "apps"].allSatisfy({ args[$0].isNullish || args[$0].bool == false }) else {
                        throw NativeRPCError.invalidArguments("installPath, url, arguments, restart, reset, uninstall and apps are for phones. Nothing was opened.")
                    }
                    let policy = BackendDeckToolsMachinesPolicy(tool: spec, arguments: args, loggedArguments: args, tier: .act, spends: "device-input", sentence: "Open \(app) on this Mac")
                    prepared = policy
                    return try await environment.execute(context: context, policy: policy) {
                        if call.cancellation.isCancelled { throw CancellationError() }
                        return try await windows.open(app)
                    }
                }
                if let reason = await service.unavailable() { throw NativeRPCError(code: "unavailable", message: reason) }
                let sessionID: String? // nil: nobody's panel, the page Screens
                if context.kind == .session {
                    guard context.machineID.isEmpty, let id = context.sessionID, !id.isEmpty, args["sessionId"].isNullish else {
                        throw NativeRPCError(code: "device-refused", message: "A session opens apps only on its own phone panel on this Mac.")
                    }
                    sessionID = id
                } else {
                    guard context.actsAsOwner else { throw NativeRPCError(code: "device-refused", message: "Only the person at this Mac may choose another session's phone.") }
                    sessionID = args["sessionId"].string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                }
                let platform = try args["platform"].requireString("platform")
                let rows = try await service.list()
                try await attachments.refresh(service: service, devices: rows)
                let held = try await Self.held(sessionID, attachments)
                let mine = held.first { ticket in rows.contains { $0["id"].string == ticket.deviceID && $0["platform"].string == platform } }
                let wanted = args["deviceId"].string.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                let me = BackendAppDeviceUser.of(context)
                // Only who works without a session keeps off the others' phones: a session shows the phone that is running,
                // which is often the very one the person has open.
                let picks = context.kind != .session, users = picks ? await service.users() : [:]
                let taken = picks ? Self.taken(rows: rows, me: me, session: sessionID, users: users, attached: await attachments.sessionsByDevice(), his: await service.hisDevices()) : [:]
                let options = rows.filter { $0["platform"].string == platform && ["simulator", "emulator"].contains($0["kind"].string ?? "") }
                let pick: NativeRPCValue? = {
                    // Any spelling of the id ("emulator-5554", a bare UDID), its name or its AVD; a running one first,
                    // so an emulator that is already up is adopted as it is and never started a second time.
                    if let wanted {
                        let id = BackendAppDeviceIDs.normalize(wanted)
                        return options.first { $0["id"].string == id }
                            ?? options.first { $0["state"].string == "ready" && BackendAppDeviceIDs.matches($0, wanted) }
                            ?? options.first { BackendAppDeviceIDs.matches($0, wanted) }
                    }
                    if let mine { return options.first { $0["id"].string == mine.deviceID } }
                    let free = options.filter { taken[$0["id"].string ?? ""] == nil }
                    return free.first { $0["state"].string == "ready" && me.isSame(users[$0["id"].string ?? ""]) }
                        ?? free.first { $0["state"].string == "ready" } ?? free.first { $0["canBoot"].bool == true }
                }()
                guard let row = pick, let deviceID = row["id"].string else {
                    let kind = platform == "ios" ? "iOS Simulator" : "Android emulator"
                    if let wanted {
                        if let other = rows.first(where: { BackendAppDeviceIDs.matches($0, wanted) }), let otherPlatform = other["platform"].string, otherPlatform != platform {
                            throw NativeRPCError(code: "device-refused", message: "\(wanted) is \(otherPlatform == "ios" ? "an iOS Simulator" : "an Android device"), so call this again with platform \(otherPlatform).")
                        }
                        throw NativeRPCError(code: "device-refused", message: "There is no \(kind) \(wanted) on this Mac right now. Call devices_list for the current ids (they look like android:emulator-5554 or ios:…) and pass one of them.")
                    }
                    if !options.isEmpty, !taken.isEmpty {
                        let names = options.compactMap { row in taken[row["id"].string ?? ""].map { "\(row["name"].string ?? "a phone") (\($0))" } }.joined(separator: ", ")
                        throw NativeRPCError(code: "device-refused", message: "Every \(kind) here is in use: \(names). Pass a deviceId to use one of them all the same\(platform == "ios" && context.actsAsOwner ? ", or make a fresh one with devices_open and create: true" : "").")
                    }
                    if options.isEmpty, let why = await service.emptyReason() { throw NativeRPCError(code: "device-refused", message: "No \(kind) can be opened: \(why)") }
                    throw NativeRPCError(code: "device-refused", message: platform == "ios"
                        ? "No iOS Simulator on this Mac. " + (context.actsAsOwner ? "Make one with devices_open and create: true, then call this again." : "Create one in Xcode, then call this again.")
                        : "No Android emulator on this Mac. Create one in Android Studio's Device Manager, then call this again.")
                }
                let order = try Self.order(args)
                if context.kind == .key, let path = order.installPath, !BackendDeckToolsMachinesDevices.mayRead(path, context) {
                    throw BackendDeckToolsMachinesShared.refused("That build is outside the folders you may read on this Mac.")
                }
                let attaching = sessionID != nil && !held.contains { $0.deviceID == deviceID }
                let logged = BackendDeckToolsMachinesDeviceRules.logged(Self.id, args)
                let policy = BackendDeckToolsMachinesPolicy(tool: spec, arguments: args, loggedArguments: logged, tier: attaching ? .alter : .act,
                    ownerMustAnswer: attaching, spends: "device-input",
                    sentence: attaching ? "Show \(row["name"].string ?? deviceID) in this session’s phone panel and open \(args["app"].string ?? args["url"].string ?? "it")"
                        : sessionID == nil ? "\(order.uninstall ? "Take an app off" : order.isEmpty ? "Use" : "Open an app on") \(row["name"].string ?? deviceID)" : title)
                prepared = policy
                return try await environment.execute(context: context, policy: policy) {
                    if call.cancellation.isCancelled { throw CancellationError() }
                    try await attachments.refresh(service: service)
                    let held = try await Self.held(sessionID, attachments)
                    var ticket: BackendUIGSessionSimulatorTicket?
                    if let current = held.first(where: { $0.deviceID == deviceID }) { ticket = current }
                    // Said before it starts: another agent that asks for a free phone meanwhile gets another one.
                    else if sessionID == nil { await service.used(deviceID, by: me, .init(row["state"].string == "ready" ? "took it" : "is starting it")) }
                    if let sessionID, ticket == nil {
                        let taken = Set(held.map(\.slot))
                        guard let slot = BackendUIGSessionSimulatorAttachments.slots.first(where: { !taken.contains($0) }) else {
                            throw NativeRPCError(code: "device-refused", message: "This session already shows two devices. Detach one first.")
                        }
                        ticket = try await attachments.attach(sessionID: sessionID, deviceID: deviceID, slot: slot, service: service)
                    }
                    var liveID = deviceID
                    if row["state"].string != "ready" {
                        let booted = try await service.boot(deviceID) // headless: simctl boot / emulator -no-window
                        if booted["ok"].bool == false { throw NativeRPCError(code: "device-fault", message: booted["message"].string ?? "The phone did not start.") }
                        if let next = booted["id"].string, next != deviceID { if let was = ticket { ticket = try await attachments.booted(was, as: next) }; liveID = next }
                    }
                    // The session's phone panel (opens it when closed); a window-less engine just skips this.
                    // Devices freeze (26 Oct): showing it in the panel is a courtesy with its own deadline; a panel that does
                    // not answer never holds the install, the launch or the next device call.
                    if let sessionID, let shown = (try? await service.list())?.first(where: { $0["id"].string == liveID }) {
                        _ = try? await BackendAppDeviceDeadline.run(within: Self.showWithin, "Showing the phone in the session's panel") {
                            try await BackendFIXESDevicePresenter.shared.show(shown, destination: "beside", sessionID: sessionID)
                        }
                    }
                    var done = [sessionID == nil ? "shown on the page Screens" : "shown in the session’s phone panel"]
                    if !order.isEmpty { done += (try await service.more(liveID, .app(order)).elements ?? []).compactMap(\.string) }
                    await service.used(liveID, by: me, Self.step(order))
                    var value = (ticket?.value ?? .object([])).setting("deviceId", .string(liveID)).setting("name", row["name"])
                        .setting("done", .array(done.map(NativeRPCValue.string)))
                    if args["apps"].bool == true { value = value.setting("apps", try await service.more(liveID, .apps)) }
                    return .init(value, .object([.init("deviceId", .string(liveID)), .init("done", .string(done.joined(separator: "; ")))]))
                }
            } catch {
                try? await attachments.refresh(service: service)
                return await environment.failed(call: call, tool: spec, policy: prepared, loggedArguments: BackendDeckToolsMachinesDeviceRules.logged(Self.id, args), error: error)
            }
        }]
    }

    // MARK: On the phone (headless commands only; never Simulator.app or an emulator window)

    /// What to do to the app, from the call's arguments.
    static func order(_ args: NativeRPCValue) throws -> BackendAppDeviceApps.Order {
        func text(_ key: String) -> String? { args[key].string.flatMap { $0.isEmpty ? nil : $0 } }
        let order = BackendAppDeviceApps.Order(app: text("app"), installPath: text("installPath"), url: text("url"),
            arguments: (args["arguments"].elements ?? []).compactMap(\.string), restart: args["restart"].bool == true,
            reset: args["reset"].bool == true, uninstall: args["uninstall"].bool == true)
        if order.app == nil, order.restart || !order.arguments.isEmpty || order.uninstall || (order.reset && order.installPath == nil) {
            throw BackendDeckToolsMachinesShared.refused("Say which app (app): arguments, restart, reset and uninstall are about one app.")
        }
        return order
    }
    static func step(_ order: BackendAppDeviceApps.Order) -> BackendAppDeviceStep {
        if order.uninstall, order.installPath == nil { return .init("took an app off") }
        if order.reset, order.url == nil { return .init("emptied an app and opened it") }
        return .opened(app: order.app, installPath: order.installPath, url: order.url)
    }
    private static func held(_ session: String?, _ attachments: BackendUIGSessionSimulatorAttachments) async throws -> [BackendUIGSessionSimulatorTicket] {
        guard let session else { return [] }
        return try await attachments.attached(sessionID: session)
    }
    /// The devices somebody else has (device id → who, in words): used just now (the Screens page's record), shown in
    /// another session's phone panel, or open in front of the person himself.
    static func taken(rows: [NativeRPCValue], me: BackendAppDeviceUser, session: String?, users: [String: BackendAppDeviceUser],
                      attached: [String: [String]], his: Set<String>) -> [String: String] {
        var taken: [String: String] = [:]
        for id in rows.compactMap({ $0["id"].string }) {
            if let user = users[id], !me.isSame(user), user.sessionID == nil || user.sessionID != session {
                taken[id] = user.name.isEmpty ? "a session uses it" : "\(user.name) uses it"
            } else if let sessions = attached[id], sessions.contains(where: { $0 != session }) { taken[id] = "in a session’s phone panel" }
            else if his.contains(id), !me.isSame(users[id]), attached[id]?.contains(session ?? "") != true { taken[id] = "open in Terminal Deck’s window" }
        }
        return taken
    }
    /// monkey also performs input/graphics checks after sending the launch. Its exit status does
    /// not tell us whether the activity opened. Resolve the launcher and ask Activity Manager instead.
    static func launchAndroid(_ app: String, serial: String, executable: String,
                              executor: any BackendAppSessionCommandExecuting = BackendAppSessionCommandExecutor(),
                              extras: [String] = []) async throws -> String {
        let settings = app.lowercased() == "settings"
        func command(_ args: [String], timeout: Int = 30_000) async -> BackendAppSessionCommandResult {
            await BackendAppDeviceDeadline.command(executor, executable, arguments: ["-s", serial, "shell"] + args,
                environment: ProcessInfo.processInfo.environment, cwd: NSHomeDirectory(), timeoutMilliseconds: timeout, maximumBytes: 256 * 1024)
        }
        var args = ["am", "start", "-W"]
        if settings { args += ["-a", "android.settings.SETTINGS"] }
        else {
            let resolved = await command(["cmd", "package", "resolve-activity", "--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", app])
            guard resolved.ok, let component = resolved.stdout.split(separator: "\n").map(String.init).last(where: { $0.hasPrefix(app + "/") && !$0.contains(" ") }) else {
                if resolved.killed || resolved.exitCode == nil { return "The emulator is slow to answer. Opening \(app) could not be confirmed; try again when it responds." }
                throw NativeRPCError(code: "device-fault", message: "Android could not find an opening screen for \(app). Check that it is installed on this emulator.")
            }
            args += ["-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", "-n", component]
        }
        let started = await command(args + extras, timeout: 60_000)
        let package = settings ? "com.android.settings" : app
        let output = started.stdout + "\n" + started.stderr
        if Self.androidLaunchConfirmed(output) { return "opened \(app)" }
        // A slow guest can time out after launching. Read the actual resumed activity, accepting
        // any activity in this package (a splash or redirect can replace the launcher immediately).
        let foreground = await command(["dumpsys", "activity", "activities"], timeout: 10_000)
        if Self.androidForeground(foreground.stdout, package: package) { return "opened \(app)" }
        if started.killed || started.exitCode == nil || output.contains("Status: timeout") {
            return "Opening \(app) was requested, but the emulator is slow to answer. The app may be open; its screen could not be confirmed."
        }
        throw NativeRPCError(code: "device-fault", message: "Android did not confirm opening \(app). Check that the app has a launcher and that the emulator responds.")
    }
    static func androidLaunchConfirmed(_ output: String) -> Bool {
        let lines = output.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.contains("Status: ok") && !lines.contains(where: { $0.hasPrefix("Error:") || $0.hasPrefix("Exception") })
    }
    static func androidForeground(_ output: String, package: String) -> Bool {
        output.components(separatedBy: .newlines).contains {
            ($0.contains("mResumedActivity") || $0.contains("topResumedActivity")) && $0.contains(" " + package + "/")
        }
    }
}
