import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

@MainActor
final class Fin31SessionNameSendingTests: XCTestCase {
    func testCloudMoveAndItsUploadRowKeepTheShownNameAndAnExplicitLookalike() async throws {
        let id = UUID().uuidString, root = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-name-source-" + UUID().uuidString)
        let legacy = "Harbor Lead → Claude Code · Repair counts"
        let locator = BackendCloudChatsLocator(claudeHomes: [], codexHomes: [], geminiHome: root.path,
                                               chats: root.appendingPathComponent("chats"), hoot: root.appendingPathComponent("hoot"))
        var meta = BackendSessionMeta(id: id, input: .init(cwd: root.path),
            spawn: .init(provider: "claude", command: "/fixture-never-executed", args: [], path: "/usr/bin:/bin"))
        meta.title = legacy; meta.chat = true
        meta.title = BackendRemoteHost.shownSessionTitle(meta, given: nil)
        let item = BackendCloudChatsListedSession(meta: meta, status: "idle", lastUsedAt: 1)
        let driver = NativeCloudChats()
        driver.bind(list: { [item] }, locator: locator)
        let first = await driver.local(id)
        let generated = try XCTUnwrap(first)
        XCTAssertEqual(generated.name, "Repair counts · Harbor Lead → Claude Code")
        XCTAssertEqual(driver.listed(generated)?.row.name, generated.name)
        NativeSessionNames.shared.heard(id, title: legacy)
        defer { NativeSessionNames.shared.heard(id, title: nil) }
        let second = await driver.local(id)
        let typed = try XCTUnwrap(second)
        XCTAssertEqual(typed.name, legacy)
        XCTAssertEqual(driver.listed(typed)?.row.name, legacy)
        NativeSessionNames.shared.heard(id, title: nil)
        var explicitMeta = meta
        explicitMeta.title = legacy // A ledger-resolved explicit name, with no native in-memory override.
        let explicitItem = BackendCloudChatsListedSession(meta: explicitMeta, status: "idle", lastUsedAt: 1)
        driver.bind(list: { [explicitItem] }, locator: locator)
        let third = await driver.local(id)
        XCTAssertEqual(third?.name, legacy, "a resolved name is never projected twice")
    }

    func testArtifactUploadUsesTheShownSessionNameAndKeepsAnExplicitLookalike() throws {
        let id = UUID().uuidString, legacy = "Harbor Lead → Claude Code · Repair counts"
        let labels = NativePROJLabels.shared, before = NativePROJLabels.shared.projects
        labels.projects = [.init(id: "harbor", name: "Harbor", folders: ["/work/harbor"])]
        defer { labels.projects = before; NativeSessionNames.shared.heard(id, title: nil) }
        let row = NativeArtifactsCatalogModel.Row(root: "/work/harbor",
            artifact: .init(relPath: "report.txt", firstAt: 1, sessionIds: [id], projectID: "harbor"), source: [:])
        let generated = try XCTUnwrap(NativeCloudArtifacts.entries([row], sessionNames: [id: legacy]).first)
        XCTAssertEqual(generated.madeBy, "Repair counts · Harbor Lead → Claude Code")
        NativeSessionNames.shared.heard(id, title: legacy)
        let typed = try XCTUnwrap(NativeCloudArtifacts.entries([row], sessionNames: [id: legacy]).first)
        XCTAssertEqual(typed.madeBy, legacy)
    }
}
