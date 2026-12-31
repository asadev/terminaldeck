import Foundation
import SwiftUI
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor
final class SidebarSessionTruthTests: XCTestCase {
    func testEndedLocalChatWinsOverItsStaleLiveHelperTwin() {
        let rows = SIDEBARProjectStore.uniqueSessions([
            ["id": "ended", "exitCode": 0, "title": "Ended"],
            ["id": "one", "exitCode": NSNull()], ["id": "two", "exitCode": NSNull()],
            ["id": "ended", "exitCode": NSNull(), "title": "Stale helper"]])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.first?["title"] as? String, "Ended")
        XCTAssertEqual(Set(rows.filter { $0["exitCode"] is NSNull }.compactMap { $0["id"] as? String }), ["one", "two"])
    }

    func testPinnedSessionsCountAndFinishedRefusalsDoNotAndAProjectStays() throws {
        let suite = "sidebar-session-truth-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SIDEBARProjectStore(defaults: defaults)
        let root = "/work/harbor", child = root + "/trial"
        let project = PROJProject(id: "harbor", name: "Harbor", folders: [root])
        store.projects = [project]
        store.liveIDs = ["one", "two"]
        store.sessionProjects = ["one": ("harbor", child), "two": ("harbor", child), "ended": ("harbor", root)]
        store.updateOpenFolders([root, child])
        store.updateOpenFolders([root]) // recent-folders snapshot loses the test folder
        XCTAssertTrue(store.projectRows(open: [], registry: [project]).contains { $0.id == child })
        store.liveIDs = ["two"]
        XCTAssertTrue(store.projectRows(open: [], registry: [project]).contains { $0.id == child })
        let pins = SIDEBARPins(defaults: defaults)
        pins.toggle("two")
        let panel = SIDEBARPanel(state: .init(groups: [], projects: [], selectedId: nil), selected: nil, store: store,
            choose: { _ in }, openProject: {}, newSession: { _ in }, closeProject: { _ in }, openWindow: { _ in },
            rename: { _ in }, close: { _ in }, stop: { _ in }, sessionPins: pins,
            pagePins: Sidebar21Store(defaults: defaults)) { EmptyView() } hostFailure: { EmptyView() }
        let lines = ["two", "ended"].map { SIDEBARPanel<EmptyView, EmptyView>.RunningLine(id: $0, entry: .own($0), item: nil) }
        XCTAssertEqual(panel.projectCounts(lines), ["harbor": 1])
        store.liveIDs = []
        XCTAssertFalse(store.projectRows(open: [], registry: [project]).contains { $0.id == child })
    }

    func testOnlyTheNewestListedAccountRefusalIsRetainedAndItIsNotLive() {
        func job(_ id: String, at: Double, result: String, account: String = "sample") -> NativeRPCValue {
            .object([.init("session", .object([.init("id", .string(id)), .init("profileId", .string(account)), .init("createdAt", .number(at))])),
                .init("finishedAt", .number(at)), .init("failed", .bool(true)), .init("result", .string(result))])
        }
        let rows = [job("old", at: 1, result: "Please run /login"), job("new", at: 2, result: "Please run /login"),
            job("ordinary", at: 4, result: "A file was missing")]
        XCTAssertEqual(SIDEBARProjectStore.retainedRefusals(rows, listed: ["old", "new", "ordinary"]), ["new"])
        XCTAssertTrue(SIDEBARProjectStore.retainedRefusals(rows, listed: ["old", "ordinary"]).isEmpty)
    }
}
