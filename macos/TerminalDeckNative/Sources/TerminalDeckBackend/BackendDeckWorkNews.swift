import Foundation
import TerminalDeckNativeCore

/// The kinds of news about work a key started and that went on by itself (26 Dec 2026).
public extension BackendDeckKeyNews {
    static let callFinished = "call.finished", deviceReady = "device.ready", deviceFailed = "device.failed"
    static let serverReady = "server.ready", serverFailed = "server.failed", serverStopped = "server.stopped"
    /// The ids a piece of news is about: a session, a command, a ticket, a device, a task or a browser window.
    static func about(_ event: NativeRPCValue) -> Set<String> {
        Set(["id", "sessionId", "callTicket", "ticket", "deviceId", "was", "taskId", "window", "folder"].compactMap { event[$0].string } + [event["task"]["id"].string].compactMap { $0 })
    }
}

/// Tells the key that started a development server when it is ready, failed or stopped. It listens to the server's own
/// changes and ends with the server; nothing asks in a loop.
final class BackendDevServerFollower: @unchecked Sendable {
    private let lock = NSLock()
    private let folder: String, session: String
    private let publish: @Sendable (NativeRPCValue) async -> Void
    private var isReady = false, done = false, token: UUID?

    /// `ready`: the start's own answer already said so.
    init(folder: String, session: String, ready: Bool = false, publish: @escaping @Sendable (NativeRPCValue) async -> Void) {
        self.folder = folder; self.session = session; self.publish = publish; isReady = ready
    }
    private enum Step { case nothing, ready, failed, stopped }
    /// One change of the server; true when nothing more will be told.
    @discardableResult func take(_ state: NativeRPCValue) async -> Bool {
        guard Self.key(state["folder"].string) == Self.key(folder) else { return isDone }
        let status = state["status"].string ?? "", same = state["sessionId"].string == session
        let step: Step = lock.withLock {
            if done { return .nothing }
            if status == "starting", same { return .nothing }
            if status == "ready", same { if isReady { return .nothing }; isReady = true; return .ready }
            done = true
            return status == "failed" && same ? .failed : .stopped
        }
        var fields: [(String, NativeRPCValue)] = [("folder", .string(folder)), ("sessionId", .string(session))]
        switch step {
        case .nothing: break
        case .ready:
            for name in ["url", "port"] where !state[name].isNullish { fields.append((name, state[name])) }
            await publish(BackendDeckKeyNews.event(kind: BackendDeckKeyNews.serverReady, fields: fields, suggestedTool: "browser_open",
                note: "The development server is ready\(state["url"].string.map { " at " + $0 } ?? ""). Stop it with sessions_stop and this sessionId."))
        case .failed:
            let why = state["message"].string ?? "It did not come up."
            await publish(BackendDeckKeyNews.event(kind: BackendDeckKeyNews.serverFailed, fields: fields + [("message", .string(why))], suggestedTool: "sessions_screen",
                note: why + " sessions_screen with this sessionId shows its output."))
        case .stopped:
            await publish(BackendDeckKeyNews.event(kind: BackendDeckKeyNews.serverStopped, fields: fields, suggestedTool: "dev_servers_start",
                note: "The development server has stopped. dev_servers_start starts it again."))
        }
        return isDone
    }
    private var isDone: Bool { lock.withLock { done } }
    private static func key(_ path: String?) -> String { URL(fileURLWithPath: path ?? "").standardizedFileURL.path }

    /// `state` is the answer of the start that made this server.
    static func follow(_ dev: BackendDevServers, state: NativeRPCValue, folder: String, context: NativeRPCContext,
                       publish: @escaping @Sendable (NativeRPCValue) async -> Void) async {
        guard let session = state["sessionId"].string, ["starting", "ready"].contains(state["status"].string ?? "") else { return }
        let follower = BackendDevServerFollower(folder: folder, session: session, ready: state["status"].string == "ready", publish: publish)
        let token = await dev.onChange { [weak dev] value in
            if await follower.take(value), let token = follower.lock.withLock({ follower.token }) { await dev?.removeListener(token) }
        }
        follower.lock.withLock { follower.token = token }
        // It may have moved on between the start's answer and now.
        if let current = try? await dev.status(folder: folder, context: context), await follower.take(current) { await dev.removeListener(token) }
    }
}
