import Foundation

/// Names given to sessions, laid over what the page's rail and tab strip say.
///
/// Asad, 12 Oct (install 18): "I can't rename sessions like before. If I edit and apply, it does not work."
/// Both renames (the side panel's "Rename…" and the session bar's title) went through the hidden page, which
/// dropped them without a word. A rename now goes straight to the engine (`session:rename`: the session, the
/// helper that runs it, its saved launch). These overrides make the new name show at once in every native
/// place that reads the page's rail or strip (rows, the session bar, pop-out windows, panes), before the page
/// repaints it, and whether or not it ever does.
public enum SessionNames {
    private final class GivenNames: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: String] = [:]
    }
    private static let givenNames = GivenNames()

    /// The native rename overlay also covers AI-started chats that have no remembered launch in the ledger.
    /// This is process-local display state, never a new saved name or a field sent to peers.
    public static func rememberGiven(_ id: String, title: String?) {
        givenNames.lock.withLock { givenNames.values[id] = title }
    }
    public static func given(_ id: String) -> String? {
        givenNames.lock.withLock { givenNames.values[id] }
    }

    /// One display/send projection. A recorded explicit rename is authoritative, even when it looks generated.
    /// Stored metadata and the wire schema stay unchanged.
    // Accepted cold start: an unremembered typed legacy-shaped name is shown title first, just like a generated name.
    public static func shown(given: String?, own: String?, rail: String, folder: String?, retained: String? = nil) -> String {
        if let given, !given.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return given }
        for candidate in [retained.flatMap { isPlaceholder($0) ? nil : $0 }, own] {
            let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !text.isEmpty { return jobTitle(text) }
        }
        let rail = rail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rail.isEmpty && !isPlaceholder(rail) { return jobTitle(rail) }
        let name = folder.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
        return name.isEmpty ? "Untitled session" : name
    }

    /// Legacy team-job names lead with routing words; new names already lead with their title.
    public static func jobTitle(_ title: String) -> String {
        guard let arrow = title.range(of: " → "), let separator = title.range(of: " · ", range: arrow.upperBound..<title.endIndex),
              separator.upperBound < title.endIndex else { return title }
        return String(title[separator.upperBound...]) + " · " + String(title[..<separator.lowerBound])
    }

    private static func isPlaceholder(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).range(of: #"^Session [0-9]+$"#, options: .regularExpression) != nil
    }

    /// The rail with each named session's row (in a project or a group) showing its name.
    public static func applied(_ names: [String: String], to state: SidebarState) -> SidebarState {
        guard !names.isEmpty else { return state }
        var next = state
        next.groups = state.groups.map { group in
            SidebarGroup(id: group.id, title: group.title, items: group.items.map { named($0, names) })
        }
        next.projects = state.projects.map { project in
            SidebarProject(id: project.id, title: project.title, expanded: project.expanded,
                           sessions: project.sessions.map { named($0, names) })
        }
        return next
    }

    /// The tab strip with each named session's tab showing its name.
    public static func applied(_ names: [String: String], to state: TabsState) -> TabsState {
        guard !names.isEmpty else { return state }
        var next = state
        next.tabs = state.tabs.map { tab in
            guard let name = usable(names[tab.id]), name != tab.title, tab.kind != "browser", !tab.isHoot else { return tab }
            return TabItem(id: tab.id, title: name, symbol: tab.symbol, kind: tab.kind, active: tab.active,
                           unread: tab.unread, status: tab.status, closable: tab.closable, server: tab.server)
        }
        return next
    }

    static func named(_ item: SidebarItem, _ names: [String: String]) -> SidebarItem {
        guard item.kind == .session, let name = usable(names[item.id]), name != item.title else { return item }
        return SidebarItem(id: item.id, title: name, symbol: item.symbol, kind: item.kind, unread: item.unread,
                           status: item.status, subtitle: item.subtitle, help: item.help, turn: item.turn,
                           promoted: item.promoted, promoteBlocked: item.promoteBlocked)
    }

    private static func usable(_ name: String?) -> String? {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return name
    }
}
