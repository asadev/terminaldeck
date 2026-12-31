import Foundation

/// 31 Dec: the window commands whose result the native window owns: which page or session shows, the split, the side
/// panel. The hidden page used to answer "done" for them while the window it no longer steers stayed as it was.
public enum NativeWindowCommand: Equatable, Sendable {
    case page(String), hoot, session, step(Int), everySession, sidePanel, pane(String), browserTab

    /// The More pages by the id a command names them with; the older page commands keep their ids.
    private static let pages: [String: String] = [
        "view.agents": "agents-all", "view.tasks": "tasks", "view.artifacts": "artifacts",
        "view.projects": Sidebar21Pages.projectsID, "view.code": Sidebar21Pages.codeID, "view.servers": "servers",
        "view.cloud": Sidebar21Pages.cloudID, "view.screens": Sidebar21Pages.screensID, "view.devices": "devices",
        "view.receiver": "receiver", "view.mcp": "mcp", "view.store": "store",
        "view.files": "files", "view.git": "git", "view.github": "github", "view.readiness": "readiness", "view.hooks": "hooks",
        "view.dashboard": "overview", "view.overview": "overview",
    ]
    public static func id(forPage page: String) -> String? { pages.first { $0.value == page && page != "overview" }?.key }

    /// A session of another of the owner's computers, which a key limited to folders may not use or be told about.
    public static func onAnotherComputer(_ tabID: String) -> Bool { SessionTarget(tabId: tabID)?.machineId != nil }

    /// The tab "next" (1) or "previous" (-1) goes to; nil when there is no other. `thisComputerOnly` passes the others over.
    public static func step(_ by: Int, in tabs: [String], active: Int?, thisComputerOnly: Bool) -> Int? {
        for n in 0..<tabs.count {
            let at = active.map { (($0 + by * (n + 1)) % tabs.count + tabs.count) % tabs.count } ?? (by > 0 ? n : tabs.count - 1 - n)
            if at == active { return nil }
            if !thisComputerOnly || !onAnotherComputer(tabs[at]) { return at }
        }
        return nil
    }

    /// nil: the page's own command (a sheet, a palette, a setting).
    public static func of(_ id: String) -> NativeWindowCommand? {
        if let page = pages[id] { return .page(page) }
        switch id {
        case "view.copilot": return .hoot
        case "view.terminal": return .session
        case "session.next": return .step(1)
        case "session.previous": return .step(-1)
        case "view.swarm": return .everySession
        case "view.sidebar": return .sidePanel
        case "view.browser": return .browserTab
        case "pane.split", "pane.close", "pane.focusLeft", "pane.focusRight": return .pane(id)
        default: return nil
        }
    }
}
