import Foundation
import TerminalDeckNativeCore

/// Both session delivery paths pass here. Keep terminal input on one line so
/// adding attribution never submits a separate shell command.
public enum BackendConnectedAgentDelivery {
    public static func message(_ text: String, caller: BackendDeckToolsAppCaller) -> String {
        message(text, caller: .init(kind: caller.kind == .key ? .key : .local, tiers: [], keyID: caller.keyID, keyName: caller.keyName))
    }
    public static func context(_ raw: NativeRPCValue, caller: BackendDeckToolsAppCaller) -> NativeRPCValue {
        context(raw, caller: .init(kind: caller.kind == .key ? .key : .local, tiers: [], keyID: caller.keyID, keyName: caller.keyName))
    }
    /// Identity comes from authentication; a key cannot supply a different source in chat context.
    public static func context(_ raw: NativeRPCValue, caller: BackendDeckCoreSecurityCaller) -> NativeRPCValue {
        guard caller.kind == .key else { return raw }
        return raw.setting("source", .object([.init("kind", .string("connected-agent:" + (caller.keyID ?? ""))),
            .init("title", .string(message("", caller: caller).trimmingCharacters(in: .whitespaces)))]))
    }

    /// A plain shell runs its line as a command, so a label in front would break it; the activity log keeps
    /// who sent it. A shell tab with an AI running inside it is an AI session.
    public static func isPlainShell(_ session: NativeRPCValue, shells: BackendAGTShellAgents? = .current) -> Bool {
        session["provider"].string == "shell" && session["chat"].bool != true && shells?.runsAgent(session) != true
    }

    public static func message(_ text: String, caller: BackendDeckCoreSecurityCaller) -> String {
        guard caller.kind == .key else { return text }
        let name = (caller.keyName ?? "AI app").unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
        }.map { String($0) }.joined().trimmingCharacters(in: .whitespaces)
        return "From \(name.isEmpty ? "AI app" : name) (your connected agent): " + text
    }
}
