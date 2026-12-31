import AppKit
import SwiftUI
import XCTest
@testable import TerminalDeckNative

@MainActor
final class Fin31bSearchFieldTests: XCTestCase {
    func testPlainSingleLineTextIsCenteredAtEverySearchHeight() throws {
        let field = NativeSessionTextControl(frame: NSRect(x: 0, y: 0, width: 200, height: 28))
        field.font = .systemFont(ofSize: 13)
        field.isBordered = false
        field.cell?.usesSingleLineMode = true
        field.stringValue = "Search devices"
        let cell = try XCTUnwrap(field.cell)
        for height in [22.0, 28.0, 32.0] {
            let bounds = NSRect(x: 0, y: 0, width: 200, height: height)
            let rect = cell.drawingRect(forBounds: bounds)
            XCTAssertEqual(rect.midY, bounds.midY, accuracy: 0.5)
            XCTAssertLessThanOrEqual(rect.height, bounds.height)
        }
    }

    func testSharedPlainFieldDoesNotDrawASquareInnerFocusRing() throws {
        let host = NSHostingView(rootView: NativeSessionTextField("Search", text: .constant("query"))
            .textFieldStyle(.plain).frame(width: 200, height: 28))
        host.layoutSubtreeIfNeeded()
        func find(_ view: NSView) -> NativeSessionTextControl? {
            if let field = view as? NativeSessionTextControl { return field }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let field = try XCTUnwrap(find(host))
        XCTAssertEqual(field.focusRingType, .none)
        XCTAssertFalse(field.isBordered)
    }
}
