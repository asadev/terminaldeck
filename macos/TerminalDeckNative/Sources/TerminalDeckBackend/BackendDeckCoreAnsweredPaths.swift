import Foundation
import TerminalDeckNativeCore

/// The files our own tools answered to a connected agent's key since the app started: a screenshot, a recording, a
/// download its browser window waited for, its upload. files.read takes such a path as it is, also when the key is
/// limited to folders. In memory only.
final class BackendDeckCoreAnsweredPaths: @unchecked Sendable {
    static let shared = BackendDeckCoreAnsweredPaths()
    private static let most = 500
    private let lock = NSLock()
    private var known: [String: [String]] = [:]

    /// What a key may read besides open projects: the folders it was given, also when they are not open, and the files
    /// answered to it. Nothing for any other caller; nothing here may be written.
    static func keyReads(_ caller: BackendDeckCoreSecurityCaller, answered: BackendDeckCoreAnsweredPaths = .shared) -> [String] {
        guard caller.kind == .key else { return [] }
        return (caller.folders ?? []) + (caller.keyID.map(answered.paths(keyID:)) ?? [])
    }

    /// Only answers whose path the app itself chose. What a page or a script returned is never taken for a path.
    static func path(tool: String, arguments: NativeRPCValue, answer: NativeRPCValue) -> String? {
        switch tool {
        case "devices.screenshot", "devices.steps", "browser.screenshot", "devices.record", "devices.recording", "files.upload": return answer["path"].string
        case "browser.page":
            guard arguments["action"].string == "wait", arguments["for"].string == "download", answer["done"].bool == true, answer["state"].string == "done",
                  answer["ownWindow"].bool == true else { return nil }
            return answer["path"].string
        default: return nil
        }
    }
    /// The wait for a download looks at the one list of the whole app, the person's own downloads included. The browser says
    /// `ownWindow` when the file came from the page the call was about; it stays true only for the caller's own page on this
    /// Mac, not for a window it named.
    static func download(_ answer: NativeRPCValue, onOwnPage: Bool) -> NativeRPCValue {
        answer["ownWindow"].bool == true && !onOwnPage ? answer.setting("ownWindow", .bool(false)) : answer
    }
    func remember(keyID: String, tool: String, arguments: NativeRPCValue, answer: NativeRPCValue) {
        guard let path = Self.path(tool: tool, arguments: arguments, answer: answer), path.hasPrefix("/"), let real = Self.real(path) else { return }
        lock.withLock {
            var list = known[keyID] ?? []
            list.removeAll { $0 == real }; list.append(real)
            known[keyID] = Array(list.suffix(Self.most))
        }
    }
    func paths(keyID: String) -> [String] { lock.withLock { known[keyID] ?? [] } }
    func contains(_ path: String, keyID: String) -> Bool {
        guard path.hasPrefix("/"), let real = Self.real(path) else { return false }
        return paths(keyID: keyID).contains(real)
    }
    /// The file itself, links resolved: a link put in its place later is another file.
    private static func real(_ path: String) -> String? { try? BackendFilesystemAuthority.canonical(URL(fileURLWithPath: path)).path }
}
