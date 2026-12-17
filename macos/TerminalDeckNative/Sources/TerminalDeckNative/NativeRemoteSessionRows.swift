import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The keeper's live ids describe this Mac only. Live remote viewers keep their names through a handover;
/// offline viewers give way to the readable Cloud row, without changing any saved session record.
enum NativeRemoteSessionRows {
    static func running(_ state: SidebarState, localIDs: Set<String>, links: MachinesSnapshot,
                        liveRefs: [String: String], cloudRows: [BackendCloudSessionsRead.Row] = [], moves: [String: BackendCloudSessionMoveEntry],
                        started: [String: Double]) -> [SidebarItem] {
        let remote = state.allItems.compactMap { row -> String? in
            if case .machine = SessionTarget(tabId: row.id) { return row.id }
            return nil
        }
        return SIDEBARLayout.running(state, liveIDs: localIDs.union(remote), started: started).filter { row in
            listed(row, links: links, liveRefs: liveRefs, cloudRows: cloudRows, moves: moves)
        }.map { row in
            guard case .machine(let machine, let id) = SessionTarget(tabId: row.id) else { return row }
            let facts = links.links[machine]?.session(id)
            var title = facts?.title.isEmpty == false ? facts!.title : row.title
            var status = facts?.status ?? row.status
            if let ref = liveRefs[row.id], let move = moves[ref], move.role == .taker, !move.finished {
                title = move.source?.name ?? title
                status = "working"
            }
            return SidebarItem(id: row.id, title: title, symbol: row.symbol, kind: row.kind, unread: row.unread, status: status,
                subtitle: row.subtitle, help: row.help, turn: row.turn, promoted: row.promoted, promoteBlocked: row.promoteBlocked)
        }
    }

    static func listed(_ row: SidebarItem, links: MachinesSnapshot, liveRefs: [String: String],
                       cloudRows: [BackendCloudSessionsRead.Row], moves: [String: BackendCloudSessionMoveEntry] = [:]) -> Bool {
        let cloud = cloudRows.first { $0.ref == liveRefs[row.id] }
        let hoot = row.kind == .hoot || row.id == "hoot" || cloud?.isHootConversation == true
        guard case .machine(let machine, let session) = SessionTarget(tabId: row.id) else {
            return SessionListRule.shows(deviceOn: true, readable: false, hoot: hoot)
        }
        // The guest enters online on welcome, which already includes the complete session list.
        // A taking Mac may still be launching the replacement after the source has closed.
        guard let link = links.links[machine], link.state == .online else { return false }
        let moving = liveRefs[row.id].flatMap { moves[$0] }.map { $0.role == .taker && !$0.finished } ?? false
        let running = link.session(session).map(isRunning) ?? false
        return SessionListRule.shows(deviceOn: running || moving, readable: false,
            hoot: hoot || session == "hoot" || session.hasPrefix("hoot-"))
    }

    private static func isRunning(_ session: RemoteSessionFacts) -> Bool {
        session.exitCode == nil && session.status != "exited"
    }

    /// 19 Nov free plan (Decker, 20 Nov: "He started in Windows. He can see and control from Mac"): a free account's
    /// other computers' running sessions, from the live links of its account's computers (its Cloud rows are refused).
    /// One row per session that is not shown here already; the row opens the live session there.
    static func liveOthers(links: MachinesSnapshot, shown: Set<String>) -> [SidebarItem] {
        let online = links.links.values.filter { $0.state == .online && $0.id.hasPrefix(MachinesSnapshot.reachLinkPrefix) }
            .sorted { $0.id < $1.id }
        var rows: [SidebarItem] = []
        for link in online {
            for session in link.sessions where isRunning(session) {
                let id = MachinesRules.tabId(machineId: link.id, sessionId: session.id)
                guard !shown.contains(id), SessionListRule.shows(deviceOn: true, readable: false,
                    hoot: session.id == "hoot" || session.id.hasPrefix("hoot-")) else { continue }
                let folder = URL(fileURLWithPath: session.cwd).lastPathComponent
                let title = !session.title.isEmpty ? session.title : (folder.isEmpty || session.cwd.isEmpty ? "Session" : folder)
                rows.append(SidebarItem(id: id, title: title, kind: .session, status: session.status))
            }
        }
        return rows
    }

    static func chat(_ tabId: String, links: MachinesSnapshot) -> Bool {
        guard case .machine(let machine, let id) = SessionTarget(tabId: tabId) else { return false }
        return links.links[machine]?.session(id)?.chat == true
    }
}
