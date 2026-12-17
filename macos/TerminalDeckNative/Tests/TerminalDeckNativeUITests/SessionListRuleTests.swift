import Foundation
import Testing
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@Suite("Session list — on or readable, never Hoot")
@MainActor
struct SessionListRuleTests {
    @Test func everyCombinationAndRestoredViewer() throws {
        let cases: [(on: Bool, readable: Bool, hoot: Bool, rows: [String])] = [
            (false, false, false, []), (false, true, false, ["saved"]),
            (true, false, false, ["saved"]), (true, true, false, ["saved"]),
            (false, false, true, []), (false, true, true, []),
            (true, false, true, []), (true, true, true, [])
        ]
        for c in cases {
            #expect(SessionListRule.shows(deviceOn: c.on, readable: c.readable, hoot: c.hoot) == !c.rows.isEmpty)
            let data = try JSONSerialization.data(withJSONObject: [
                "ref": "saved", "sessionId": "tab", "name": "Moss Lab", "machineName": "Mac mini",
                "machineOn": c.on, "readable": c.readable, "kind": c.hoot ? "hoot" : "terminal"
            ])
            let row = try JSONDecoder().decode(BackendCloudSessionsRead.Row.self, from: data)
            #expect(NativeCloudLiveChoice.shownOthers([row], ownIDs: [], links: .empty).map(\.ref) == c.rows)
            // Decode again as after restart: a saved list never overrides current eligibility.
            let restored = try JSONDecoder().decode(BackendCloudSessionsRead.Row.self, from: data)
            #expect(NativeCloudLiveChoice.shownOthers([restored], ownIDs: [], links: .empty).map(\.ref) == c.rows)
        }
        let shell = BackendCloudSessionsRead.Row(ref: "shell", name: "Moss Lab", lastUsedAt: 0,
            project: nil, ai: "shell", kind: "terminal", machineName: "Mac mini", machineOn: false)
        #expect(NativeCloudLiveChoice.shownOthers([shell], ownIDs: [], links: .empty).isEmpty)
        let projectedHoot = BackendCloudSessionsRead.Row(ref: "hoot", name: "Hoot", lastUsedAt: 0,
            project: nil, ai: "claude", kind: "chat", machineName: "Mac mini", machineOn: true, sessionId: "hoot-mini")
        #expect(NativeCloudLiveChoice.shownOthers([projectedHoot], ownIDs: [], links: .empty).isEmpty)
        let state = SidebarState(groups: [.init(id: "sessions", title: "", items: [
            .init(id: "machine reach-mini tab", title: "Moss Lab", kind: .session)
        ])], projects: [], selectedId: nil)
        #expect(NativeRemoteSessionRows.running(state, localIDs: [], links: .empty,
            liveRefs: [:], moves: [:], started: [:]).isEmpty)
    }
    @Test func restoredViewerStopsCountingAsLiveWhenTheHostExitsOrOmitsIt() throws {
        let tab = "machine reach-mini tab"
        let row = SidebarItem(id: tab, title: "Restored name", kind: .session)
        let state = SidebarState(groups: [.init(id: "sessions", title: "", items: [row])], projects: [], selectedId: tab)
        func running(_ sessions: [[String: Any]], move: BackendCloudSessionMoveEntry? = nil) throws -> [SidebarItem] {
            let links = try #require(MachinesSnapshot.decode(["links": [
                ["id": "reach-mini", "state": "online", "sessions": sessions]
            ]]))
            return NativeRemoteSessionRows.running(state, localIDs: [], links: links, liveRefs: [tab: "ref"],
                moves: move.map { ["ref": $0] } ?? [:], started: [:])
        }
        #expect(try running([["id": "tab", "status": "idle", "title": "Live name"]]).map(\.title) == ["Live name"])
        #expect(try running([["id": "tab", "status": "exited"]]).isEmpty)
        #expect(try running([["id": "tab", "status": "idle", "exitCode": 0]]).isEmpty)
        #expect(try running([]).isEmpty)

        var move = BackendCloudSessionMoveEntry(ref: "ref", sessionId: "tab", role: .taker, step: .launching,
                                               moveId: "move", other: "Mac mini", startedAt: 1)
        #expect(try running([], move: move).map(\.status) == ["working"])
        move.step = .failed
        #expect(try running([], move: move).isEmpty)
    }

}
