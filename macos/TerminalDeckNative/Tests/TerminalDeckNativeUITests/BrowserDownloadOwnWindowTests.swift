import AppKit
import WebKit
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 26 Dec: the wait for a download sees every download of the app. Its answer says whether the file came from the page the
/// call was about, so that a key with a folder limit never gets a file the person downloaded in a tab of his own.
@MainActor
final class BrowserDownloadOwnWindowTests: XCTestCase {
    private final class Downloads: NativeCompositionBrowserDownloadsPresentation {
        var items: [NativeBrowserDownloads.Item] = []
        var rows: [UUID: BackendBrowserDownloadRow] = [:]
        var badge: (label: String, tone: String)? { nil }
        var runningCount: Int { 0 }
        var overallFraction: Double? { nil }
        var message: String { "" }
        func backendRow(_ id: UUID) -> BackendBrowserDownloadRow? { rows[id] }
        func adopt(_ download: WKDownload, webView: WKWebView) { download.cancel { _ in } }
        func cancel(_ id: UUID) {}
        func clearFinished() {}
        func open(_ id: UUID) {}
        func reveal(_ id: UUID) {}
        func openDownloadsFolder() {}
    }

    func testOnlyADownloadOfTheAskedPageIsItsOwn() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-own-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("statement.pdf"); try Data("x".utf8).write(to: file)
        let downloads = Downloads(), tabs = NativeBrowserTabs(persist: false, downloads: downloads)
        let runtime = NativeSafariRuntime(tabs: tabs, bindings: BackendBrowserBindings(), dataRoot: root, screenshotDirectory: root,
            browserData: { _, _ in NSNull() }, authorizePopup: { _, _, _ in }, publish: { _, _ in })
        defer { for tab in tabs.tabs { tabs.close(tab.id) }; runtime.shutdown(); try? FileManager.default.removeItem(at: root) }
        let mine = tabs.create(isolated: true, show: false), his = tabs.create(isolated: true, show: false)
        mine.ensurePage(); his.ensurePage()
        func wait(from tabID: String?) async throws -> NativeRPCValue {
            let id = UUID()
            downloads.items = [.init(id: id, name: "statement.pdf", destination: file, state: .finished)]
            downloads.rows = [id: .init(id: "d", name: "statement.pdf", url: "", bytes: 1, received: 1, state: .done, path: file.path, onMachine: "", onMachineName: "",
                message: "", startedAt: 0, digest: "", binding: tabID.map { .init(tabID: $0, profileID: "p") })]
            return try await runtime.pageCommand(mine.id, operation: "wait", arguments: .object([.init("for", .string("download")), .init("timeoutMs", .number(1_000))]))
        }
        for (tab, own) in [(mine.id, true), (his.id, false), (nil, false)] as [(String?, Bool)] {
            let answer = try await wait(from: tab)
            XCTAssertEqual(answer["done"], .bool(true)); XCTAssertEqual(answer["path"], .string(file.path)); XCTAssertEqual(answer["ownWindow"], .bool(own))
        }
    }
}
