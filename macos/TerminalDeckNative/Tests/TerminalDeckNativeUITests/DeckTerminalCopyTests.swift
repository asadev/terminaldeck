import AppKit
@preconcurrency import SwiftTerm
import XCTest
@testable import TerminalDeckNative

/// "i cant copy in terminal it goes away quickly" (Asad, 25 Dec). What SwiftTerm does with the selection is
/// tested in vendor/SwiftTerm (SelectionOutputTests); here: what reaches the clipboard. Own pasteboard, never his.
@MainActor final class DeckTerminalCopyTests: XCTestCase {
    private var pasteboard: NSPasteboard!

    override func setUp() async throws {
        pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("from before", forType: .string)
    }

    override func tearDown() async throws { pasteboard.releaseGlobally() }

    private func terminal() -> DeckTerminalView {
        let view = DeckTerminalView(frame: .init(x: 0, y: 0, width: 640, height: 240),
                                    font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        view.clipboard = pasteboard
        return view
    }

    private func mouse(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: .init(x: x, y: y), modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    private var copied: String? { pasteboard.string(forType: .string) }

    func testCopyTakesWhatWasHighlightedAfterMoreOutput() {
        let view = terminal()
        view.feed(text: "the answer\r\n* Working 1")
        view.selection.setSelection(start: Position(col: 4, row: 0), end: Position(col: 10, row: 0))
        view.feed(text: "\r\u{1b}[2K* Working 2")
        XCTAssertTrue(view.selection.active)
        view.run(.copy)
        XCTAssertEqual(copied, "answer")
        view.feed(text: "\u{1b}[H\u{1b}[2Jsomething else")
        view.copy(self)
        XCTAssertEqual(copied, "answer")
    }

    func testCopyOnSelectCopiesWhenOutputCameBeforeTheRelease() {
        let view = terminal()
        view.copyOnSelect = true
        view.feed(text: "copy me now\r\n* Working 1")
        view.mouseDown(with: mouse(.leftMouseDown, x: 2, y: 236))
        view.mouseDragged(with: mouse(.leftMouseDragged, x: 2, y: 236))
        view.mouseDragged(with: mouse(.leftMouseDragged, x: 600, y: 236))
        view.feed(text: "\r\u{1b}[2K* Working 2\r\n")
        view.mouseUp(with: mouse(.leftMouseUp, x: 600, y: 236))
        XCTAssertEqual(copied, "copy me now")
    }

    func testNothingSelectedLeavesTheClipboardAlone() {
        let view = terminal()
        view.copyOnSelect = true
        view.feed(text: "text")
        view.run(.copy)
        view.mouseDown(with: mouse(.leftMouseDown, x: 2, y: 20))
        view.mouseUp(with: mouse(.leftMouseUp, x: 2, y: 20))
        XCTAssertEqual(copied, "from before")
    }
}
