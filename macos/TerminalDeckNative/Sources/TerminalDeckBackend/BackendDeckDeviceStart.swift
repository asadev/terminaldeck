import Foundation
import TerminalDeckNativeCore

/// Starting a simulator or emulator for an access key's AI: a slow one is answered as "still starting" while the call
/// can still be heard (over the internet that is 50 seconds), and `notifications_wait` tells when it is ready, or why
/// it is not.
enum BackendDeckDeviceStart {
    static let waits: Double = 40
    /// The system says "started" while a phone can still show its start picture (trial, 26 Dec), and nothing tells later.
    static let screenLater = "It has started, but its screen may still show the start picture for some seconds and no news follows: before the first tap look with devices_screenshot, or wait with devices_find and waitFor."

    /// What is said with "started": nothing more when the start saw the phone's own screen (`BackendAppDeviceFirstPicture`).
    static func note(_ boot: NativeRPCValue) -> String? { boot["screen"].bool == true ? nil : screenLater }

    /// Nil: it is still starting and its end will be news. A caller without news waits to the end, as before.
    static func boot(_ id: String, name: String, waits: Double, service: any BackendDeckToolsMachinesDeviceService,
                     context: BackendDeckToolsMachinesContext) async throws -> NativeRPCValue? {
        guard let news = context.news else { return try await service.boot(id) }
        let result = await BackendMCPCallBudget.within(waits, late: { await news(await event(id, name: name, result: $0, service: service)) }) { () -> Result<NativeRPCValue, any Error> in
            do { return .success(try await service.boot(id)) } catch { return .failure(error) }
        }
        return try result?.get()
    }
    private static func event(_ id: String, name: String, result: Result<NativeRPCValue, any Error>, service: any BackendDeckToolsMachinesDeviceService) async -> NativeRPCValue {
        var why = "The device did not start."
        do {
            let boot = try result.get()
            if boot["ok"].bool == true, let now = boot["id"].string {
                _ = try await service.open(now)
                return BackendDeckKeyNews.event(kind: BackendDeckKeyNews.deviceReady, fields: [("deviceId", .string(now)), ("was", .string(id)), ("name", .string(name))],
                    suggestedTool: "devices_tree", note: "\(name) is running now as \(now). Use that id from here on." + (note(boot).map { " " + $0 } ?? ""))
            }
            why = boot["message"].string ?? why
        } catch { why = error.localizedDescription }
        return BackendDeckKeyNews.event(kind: BackendDeckKeyNews.deviceFailed, fields: [("deviceId", .string(id)), ("was", .string(id)), ("name", .string(name)), ("message", .string(why))],
            suggestedTool: "devices_list", note: "\(name) could not be started: \(why)")
    }
    static func stillStarting(_ id: String, name: String) -> BackendDeckToolsMachinesOutput {
        .init(BackendDeckToolsSupport.object([("id", .string(id)), ("started", .bool(false)), ("starting", .bool(true)),
            ("note", .string("\(name) is still starting; it goes on by itself. Do not start it again: notifications_wait answers with device.ready and the id to use, or with device.failed and why."))]),
            BackendDeckToolsSupport.object([("id", .string(id)), ("starting", .bool(true))]))
    }
}
