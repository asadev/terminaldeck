import Foundation
import TerminalDeckNativeCore

/// 26 Dec 2026 (Asad: "make sure it is capable to use the local browser as well properly"): which browser windows a
/// connected agent (one access key) opened, which page it handed to the person, and what every AI did last on a page.
/// In memory only, like the window names: a window that closes leaves nothing behind.
@MainActor
public final class BackendBrowserAgentWindows {
    public struct Holder: Equatable, Sendable {
        public let keyID: String
        /// The name of its key, as the person gave it ("Claude").
        public let name: String
        public init(keyID: String, name: String) { self.keyID = keyID; self.name = name }
    }
    struct Use: Equatable { let slot: String; let name: String; var action: String }
    struct Handed: Equatable { let keyID: String; let window: String }

    private var holders: [String: Holder] = [:]
    private var handed: [String: Handed] = [:]
    private(set) var uses: [String: Use] = [:]

    public func holder(of tab: String) -> Holder? { holders[tab] }
    func tabs(of keyID: String) -> Set<String> { Set(holders.filter { $0.value.keyID == keyID }.keys) }
    public func claim(_ tab: String, for holder: Holder) { if !tab.isEmpty { holders[tab] = holder } }

    /// A page's pop-up belongs to the agent that opened the page. False: nobody's agent opened it.
    @discardableResult public func adopt(_ child: String, from opener: String) -> Bool {
        guard let holder = holders[opener] else { return false }
        holders[child] = holder
        return true
    }

    /// The agent's page is with the person now; the end of that is told to the agent's key once.
    func handOver(_ tab: String, keyID: String, window: String) { handed[tab] = .init(keyID: keyID, window: window) }
    func takeHanded(_ tab: String) -> Handed? { handed.removeValue(forKey: tab) }

    func using(_ tab: String, slot: String, name: String) {
        if uses[tab]?.slot != slot || uses[tab]?.name != name { uses[tab] = .init(slot: slot, name: name, action: "") }
    }
    func did(_ tab: String, _ action: String) { uses[tab]?.action = action }

    /// The person took the page back (Stop), or it closed. `handed` stays: its end is still to be told.
    func drop(_ tab: String) { holders[tab] = nil; uses[tab] = nil }
    func reset() { holders.removeAll(); handed.removeAll(); uses.removeAll() }
}

/// What a connected agent hears when the person is done with a page it handed over (`notifications_wait`).
public enum BackendBrowserHandoverNews {
    public static let kind = "browser.handover"
    static func event(window: String, outcome: String) -> NativeRPCValue {
        let said: String, note: String
        switch outcome {
        case "resumed":
            (said, note) = ("done", "The person pressed Done on window \(window). Read the page and carry on.")
        case "stopped":
            (said, note) = ("stopped", "The person pressed Stop on window \(window) and keeps the page. Do not carry on with it.")
        default:
            (said, note) = ("closed", "The person closed window \(window).")
        }
        return BackendDeckKeyNews.event(kind: kind, fields: [("window", .string(window)), ("outcome", .string(said))],
                                        suggestedTool: said == "done" ? "browser_read" : nil, note: note)
    }
}

extension BackendBrowserService {
    /// Every end of a hand-over comes here (Done, Stop, the tab closing), also when no call waits for it any more.
    public func handoverEnded(_ tab: String, outcome: String) {
        guard let handed = bindings.agents.takeHanded(tab) else { return }
        // Stop means the page is his again, whether or not the agent was still waiting on the call.
        if outcome == "stopped" { bindings.release(tab) }
        let event = BackendBrowserHandoverNews.event(window: handed.window, outcome: outcome)
        guard let news else { return }
        Task { await news(handed.keyID, event) }
    }

    /// The pages AIs use now, for the person's window: who, and the last thing it did. A page whose agent let it go is
    /// not listed.
    func pagesInUse() -> NativeRPCValue {
        .array(bindings.agents.uses.sorted { $0.key < $1.key }.compactMap { tab, use in
            guard runtime.tabExists(tab), holds(tab, slot: use.slot) else { return nil }
            return .object([.init("tabId", .string(tab)), .init("agent", .string(use.name)), .init("action", .string(use.action))])
        })
    }

    /// Whether the caller with this slot still has the page: its unnamed one, a window its key opened, or a session's.
    func holds(_ tab: String, slot: String) -> Bool {
        if bindings.ownTab(slot) == tab { return true }
        if let holder = bindings.agents.holder(of: tab), Self.slot(key: holder.keyID) == slot { return true }
        return bindings.owner(of: tab) != nil
    }
    nonisolated static func slot(key: String) -> String { "key:" + key }

    /// The name on the blue line: the key's, "Hoot", or empty for a session (the window knows its name itself).
    static func displayName(_ who: BackendBrowserPrincipal) -> String {
        if who.session != nil { return "" }
        guard who.keyID != nil else { return "Hoot" }
        let name = BrowserAgentWords.label(who.agentName ?? "")
        return name.isEmpty ? "An AI app" : name
    }
}
