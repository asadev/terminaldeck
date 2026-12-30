import Foundation
import XCTest
@testable import TerminalDeckBackend

/// 25 Dec: a terminal that was open for long keeps the rows older than the session's own saved screen at a new size.
final class S25M5TerminalHistoryTests: XCTestCase {
    func testANewSizeKeepsTheRowsOlderThanTheSavedScreen() {
        let said = (1...6_000).map { "answer number \($0) end" }.joined(separator: "\r\n")
        let viewer = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); viewer.feed(said)
        let session = BackendTerminalProbe(cols: 70, rows: 30); session.feed(said) // keeps 4,000 rows of history
        let screen = BackendTerminalRedraw.clear + "\u{1b}[<99u" + session.remount
        let older = BackendTerminalRedraw.older(in: viewer.terminal, than: screen, cols: 70, rows: 30)
        // As the Mac's terminal takes it (`NativeTerminalSession.newSize`).
        viewer.feed(BackendTerminalRedraw.clear); viewer.resize(cols: 70, rows: 30)
        viewer.feed(BackendTerminalRedraw.text(of: screen, under: older, rows: 30))
        let rows = viewer.history.filter { $0.hasPrefix("answer number") }
        XCTAssertEqual(rows.count, 6_000)
        XCTAssertEqual(rows.first, "answer number 1 end"); XCTAssertEqual(rows.last, "answer number 6000 end")
        XCTAssertEqual(Set(rows).count, 6_000, "nothing is there twice")
        XCTAssertEqual(viewer.rows, session.rows, "the visible page is the session's own")
    }
    func testAShortScreenStillBeginsAtTheTopRowUnderOlderText() {
        let viewer = BackendTerminalProbe(cols: 60, rows: 10, scrollback: 1_000)
        viewer.feed(BackendTerminalRedraw.text(of: BackendTerminalRedraw.clear + "fresh", under: "old one\r\nold two\r\n", rows: 10))
        XCTAssertEqual(viewer.rows.first, "fresh")
        XCTAssertTrue(viewer.history.contains("old one")); XCTAssertTrue(viewer.history.contains("old two"))
        XCTAssertEqual(BackendTerminalRedraw.text(of: "as it is", under: "", rows: 10), "as it is")
    }
}
