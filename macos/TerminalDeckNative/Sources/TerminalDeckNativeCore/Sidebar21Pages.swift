import Foundation

/// Page pins are separate from session pins, notifications and Settings.
public struct Sidebar21Page: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let symbol: String
    public init(_ id: String, _ title: String, _ symbol: String) {
        self.id = id; self.title = title; self.symbol = symbol
    }
    public var item: SidebarItem { .init(id: id, title: title, symbol: symbol, kind: .panel) }
}

public enum Sidebar21Pages {
    public static let projectsID = "sidebar-projects"
    /// The Code page (L5, 14 Nov): every project's code and its last backup to GitHub, beside Projects.
    public static let codeID = "code"
    /// Owner, 14 Nov: what is in his Cloud, as a main page (it was a separate window behind a Settings button).
    public static let cloudID = "cloud-page"
    /// Asad, 26 Dec: every running simulator and emulator side by side, live, and who is using it.
    public static let screensID = "screens"
    public static let defaults = ["agents-all", "tasks"]
    /// Exactly the previous native rail's drawing order. Projects was a section.
    public static let upgradeOrder = Array(SIDEBARLayout.main.dropFirst()) + [projectsID]
        + SIDEBARLayout.machines + SIDEBARLayout.integrations
    public static let standard: [Sidebar21Page] = [
        .init("agents-all", "Agents", "person.3"),
        .init("tasks", "Tasks", "list.bullet"),
        .init("artifacts", "Artifacts", "doc.richtext"),
        .init(projectsID, "Projects", "folder"),
        .init(codeID, "Code", "chevron.left.forwardslash.chevron.right"),
        .init("servers", "Servers", "server.rack"),
        .init(cloudID, "Cloud", "cloud"),
        .init(screensID, "Screens", "iphone"),
        .init("devices", "Devices", "laptopcomputer.and.iphone"),
        .init("receiver", "Receiver", "antenna.radiowaves.left.and.right"),
        .init("mcp", "MCP servers", "puzzlepiece.extension"),
        .init("store", "Store", "bag")
        // Overview is gone (Owner, 15 Nov: the app always lands on New session). A saved "overview" pin is dropped
        // by `unique`; its old id opens SHELLRoutes.overviewStandIn.
    ]
    public static func catalogue(_ state: SidebarState?) -> [Sidebar21Page] {
        standard.filter { CloudSubscriptionOffers.shared.showsCommand($0.id) }
    }
    /// Owner, 14 Nov review: the Cloud page exists only where this copy can use Cloud.
    /// 26 Dec: the Screens page exists only on a Mac with at least one simulator or emulator.
    public static func catalogue(_ state: SidebarState?, cloud: Bool, screens: Bool = true) -> [Sidebar21Page] {
        standard.filter { (cloud || $0.id != cloudID) && (screens || $0.id != screensID) && CloudSubscriptionOffers.shared.showsCommand($0.id) }
    }
    /// The pins with Screens added: after Cloud, else after Tasks, else last.
    public static func addingScreens(_ ids: [String]) -> [String] {
        guard !ids.contains(screensID) else { return ids }
        var next = ids
        next.insert(screensID, at: (ids.firstIndex(of: cloudID) ?? ids.firstIndex(of: "tasks")).map { $0 + 1 } ?? ids.count)
        return next
    }
    public static func unique(_ ids: [String], pages: [Sidebar21Page]) -> [String] {
        let allowed = Set(pages.map(\.id)); var seen = Set<String>()
        return ids.filter { allowed.contains($0) && seen.insert($0).inserted }
    }
    public static func selection(_ id: String?) -> String? {
        // Routines and Skills have their own pins now; they no longer light up Agents.
        ["agents-org", "agents-watch"].contains(id ?? "") ? "agents-all" : id
    }
    public static func stepped(_ selected: String?, delta: Int, pages: [Sidebar21Page]) -> String? {
        guard !pages.isEmpty else { return nil }
        let current = pages.firstIndex { $0.id == selected }
        let next = current.map { min(max($0 + delta, 0), pages.count - 1) } ?? (delta > 0 ? 0 : pages.count - 1)
        return pages[next].id
    }
}
