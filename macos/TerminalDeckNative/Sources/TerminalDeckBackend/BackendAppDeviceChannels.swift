import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import TerminalDeckNativeCore

public struct BackendAppDeviceChannels: Sendable {
    public static let channels: Set<String> = Set(["devices:list", "devices:boot", "devices:shutdown", "devices:open", "devices:watch", "devices:tap", "devices:touch", "devices:swipe", "devices:type", "devices:key", "devices:button", "devices:rotate", "devices:screenshot", "devices:freeze", "annotate:save", "annotate:sent", "devices:folder", "devices:rename", "devices:reset", "devices:delete", "devices:restart", "devices:cold-start"]).union(pageChannels)
    /// The Screens page's own (BackendAppDevicePage.swift): never a session panel's.
    public static let pageChannels: Set<String> = ["devices:settings", "devices:set", "devices:apps", "devices:app", "devices:about", "devices:models", "devices:create"]
    private let manager: BackendAppDeviceManager
    private let authorize: @Sendable (NativeRPCContext) throws -> Void
    public init(manager: BackendAppDeviceManager, authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void) {
        self.manager = manager; authorize = authorizeMutation
    }
    public static func deviceID(_ value: NativeRPCValue) throws -> String {
        guard let id = value.string, BackendSharedText.matches(id, #"^(ios|android|avd):[A-Za-z0-9._:-]{1,120}$"#) else { throw BackendAppSessionError("That is not a device this app listed.") }
        return id
    }
    public static func unit(_ value: NativeRPCValue) throws -> Double {
        guard let number = value.number else { throw BackendAppSessionError("A position must be a number.") }; return min(max(number, 0), 1)
    }
    /// The call comes from the app's own window (his phone panel), never from a tool or another app.
    public static func fromHisPanel(_ context: NativeRPCContext) -> Bool { (try? BackendCompositionRoot.requireLocalUI(context)) != nil }
    private static func point(_ value: NativeRPCValue) throws -> NativeRPCValue { try BackendAppDeviceParsing.object([("x", .number(unit(value["x"]))), ("y", .number(unit(value["y"])))]) }
    public static func preview(_ png: Data, height: Int = 900) -> String {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.height > 0 else { return "" }
        if image.height <= height { return "data:image/png;base64," + png.base64EncodedString() }
        let maxPixels = max(1, Int(ceil(Double(max(image.width, image.height)) * Double(height) / Double(image.height))))
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels, kCGImageSourceCreateThumbnailWithTransform: true]
        guard let resized = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return "" }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return "" }
        CGImageDestinationAddImage(destination, resized, nil)
        guard CGImageDestinationFinalize(destination) else { return "" }
        return "data:image/png;base64," + (data as Data).base64EncodedString()
    }
    public func invoke(_ channel: String, args: [NativeRPCValue], context: NativeRPCContext, viewer: BackendAppDeviceViewer? = nil) async throws -> NativeRPCValue {
        guard Self.channels.contains(channel) else { throw BackendAppSessionError("The native device facade does not handle this channel.") }
        func value(_ n: Int) -> NativeRPCValue { args.indices.contains(n) ? args[n] : .missing }
        if !["devices:list", "devices:folder", "devices:settings", "devices:apps", "devices:about", "devices:models"].contains(channel) { try authorize(context) }
        if ["devices:list", "devices:open", "devices:watch"].contains(channel), let viewer { await manager.registerInterest(viewer) }
        switch channel {
        case "devices:list": return await manager.list()
        case "devices:boot": return try await manager.boot(Self.deviceID(value(0)))
        case "devices:shutdown": return try await manager.shutDown(Self.deviceID(value(0)))
        case "devices:open": return try await manager.open(Self.deviceID(value(0)))
        case "devices:folder":
            return .object([.init("path", .string(try await manager.deviceFolder(Self.deviceID(value(0))).path))])
        case "devices:rename":
            return try await manager.manageDevice(.rename, id: Self.deviceID(value(0)), name: value(1).requireString("Device name"))
        case "devices:reset", "devices:delete":
            return try await manager.manageDevice(channel == "devices:reset" ? .reset : .delete, id: Self.deviceID(value(0)), confirmed: value(1).bool == true)
        case "devices:restart", "devices:cold-start":
            return try await manager.manageDevice(channel == "devices:restart" ? .restart : .coldStart, id: Self.deviceID(value(0)))
        case "devices:watch":
            guard let viewer else { throw BackendAppSessionError("The native device viewer is unavailable, so its screen stream could not be attached.") }
            let mode: BackendAppDeviceWatchMode = value(1).bool == true ? .on : value(1).string == "paused" ? .paused : .off
            // Each screen of the window (its token) is a watcher of its own: closing one never ends another's picture.
            try await manager.watch(viewer.screen(value(2).string), id: Self.deviceID(value(0)), mode: mode)
        case "devices:tap":
            try await BackendAppDeviceHand.$onLivePicture.withValue(true) {
                try await manager.tap(Self.deviceID(value(0)), x: Self.unit(value(1)), y: Self.unit(value(2)), holdMilliseconds: value(3).number.map { min($0, 5_000) })
            }
        case "devices:touch":
            guard let phase = value(1).string, ["down", "move", "up"].contains(phase) else { throw BackendAppSessionError("A touch is down, move or up.") }
            try await BackendAppDeviceHand.$onLivePicture.withValue(true) {
                try await manager.touch(Self.deviceID(value(0)), phase: phase, x: Self.unit(value(2)), y: Self.unit(value(3)))
            }
        case "devices:swipe":
            let duration = value(3).number.map { min(max($0, 50), 5_000) } ?? 300
            try await BackendAppDeviceHand.$onLivePicture.withValue(true) {
                try await manager.swipe(Self.deviceID(value(0)), from: Self.point(value(1)), to: Self.point(value(2)), durationMilliseconds: duration)
            }
        case "devices:type":
            guard let text = value(1).string, text.utf16.count <= 2_000 else { throw BackendAppSessionError("Text to type must be a short string.") }
            let id = try Self.deviceID(value(0))
            // MAC-NEXT-15c: his own typing in the phone panel (the app's own window) is marked as his; any other caller
            // of this channel is not, so the simulator's pasteboard route stays refused for it by default.
            try await BackendSimulatorPasteboard.$typingForPerson.withValue(Self.fromHisPanel(context)) { try await manager.type(id, text: text) }
        case "devices:key":
            guard let key = value(1).string, ["delete", "return", "enter", "tab", "escape", "arrow-up", "arrow-down", "arrow-left", "arrow-right", "select-all"].contains(key) else { throw BackendAppSessionError("That key is not one a device can be sent.") }
            let modifiers = BackendAppDeviceParsing.strings(value(2)).filter { ["command", "shift", "option", "control"].contains($0) }
            try await manager.key(Self.deviceID(value(0)), key: key, modifiers: modifiers)
        case "devices:button":
            guard let button = value(1).string, ["home", "back", "overview", "lock", "volume-up", "volume-down", "action"].contains(button) else { throw BackendAppSessionError("That is not a hardware button.") }
            try await manager.button(Self.deviceID(value(0)), button: button)
        case "devices:rotate": return .string(try await manager.rotate(Self.deviceID(value(0))))
        case "devices:screenshot":
            let shot = try await manager.screenshot(Self.deviceID(value(0)))
            return shot.wireValue.setting("preview", .string(Self.preview(shot.shot.png))).setting("url", .string(""))
        case "devices:freeze": return try await manager.freeze(Self.deviceID(value(0)))
        case "devices:settings": return await manager.pageSettings(try Self.deviceID(value(0)))
        case "devices:apps": return try await manager.pageApps(Self.deviceID(value(0)))
        case "devices:about": return await manager.pageAbout(try Self.deviceID(value(0)))
        case "devices:models": return try await manager.pageModels()
        case "devices:set": try await manager.pageSet(Self.deviceID(value(0)), value(1))
        case "devices:app": try await manager.pageApp(Self.deviceID(value(0)), value(1))
        case "devices:create": return try await manager.create(.init(owner: "", model: value(0).string, system: value(1).string))
        case "annotate:save": return try await manager.saveRound(png: value(0), round: BackendAppDeviceParsing.round(value(1)))
        case "annotate:sent":
            guard let id = value(0).string else { return .missing }
            await manager.markSent(id, sessionID: value(1)["sessionId"].string ?? "", label: BackendAppDeviceParsing.text(value(1)["label"], maximum: 200))
        default: throw BackendAppSessionError("The native device channel has no implementation.")
        }
        return .missing
    }
}
