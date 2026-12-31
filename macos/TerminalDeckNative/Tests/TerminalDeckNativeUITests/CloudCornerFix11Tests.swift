import AppKit
import SwiftUI
import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// fix11 (owner, 23 Dec: "this button in the corner is always showing something"): the corner Cloud button follows the
/// side panel's own rule, and its word is never cut by the toolbar's capsule.
@MainActor
final class CloudCornerFix11Tests: XCTestCase {
    /// C04: drawn only when the side panel's Cloud mark would show (signed out, something needs him, can't sync).
    func testTheCornerShowsOnlyWhatTheSidePanelMarks() {
        for kind in BackendCloudStatusLine.Kind.allCases {
            let line = BackendCloudStatusLine(kind: kind, text: "fixture")
            let expected = [.needsYou, .problem, .signedOut].contains(kind)
            XCTAssertEqual(NativeCloudStatusShortLive.shows(line), expected, kind.rawValue)
            XCTAssertEqual(NativeCloudStatusShortLive.shows(line), NativeCloudStatusWatch.mark(line) != nil, kind.rawValue)
        }
        // "Sending 6,883 changes…" (what he saw for hours) leaves the corner empty.
        XCTAssertFalse(NativeCloudStatusShortLive.shows(.init(kind: .sending, text: BackendCloudStatusLineWords.sending(6_883), canSyncNow: true)))
    }

    func testOpenPanelUsesTheSameLiveNoticeAndDestination() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sidebar = try String(contentsOf: package.appendingPathComponent("Sources/TerminalDeckNative/SidebarView.swift"), encoding: .utf8)
        let notice = try XCTUnwrap(sidebar.range(of: "NativeCloudStatusShortLive(open: { choose(Sidebar21Pages.cloudID) })"))
        let scroll = try XCTUnwrap(sidebar.range(of: "            ScrollView {", range: notice.upperBound..<sidebar.endIndex))
        XCTAssertLessThan(notice.lowerBound, scroll.lowerBound)
        XCTAssertFalse(sidebar.contains("SidebarCloudStatusLine(line:"), "No long Cloud status sentence returns to the panel")
    }

    /// C06: with a word beside the mark, the button keeps room at both ends of it.
    func testTheCornerWordHasRoomAtBothEnds() {
        let needs = BackendCloudStatusLine(kind: .needsYou, text: BackendCloudStatusLineWords.needsYou([BackendCloudStatusLineWords.device]),
                                           needs: [BackendCloudStatusLineWords.device], canSyncNow: true)
        let button = NSHostingView(rootView: NativeCloudStatusShort(line: needs, open: {})).fittingSize.width
        let word = NSHostingView(rootView: Text("Needs you").font(.system(size: 12)).fixedSize()).fittingSize.width
        let mark = NSHostingView(rootView: Image(systemName: NativeCloudStatusShort.symbol(.needsYou)).font(.system(size: 14))).fittingSize.width
        XCTAssertGreaterThanOrEqual(button, mark + 4 + word + 2 * NativeCloudStatusShort.wordPadding - 0.5)
    }
}
