import AppKit
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// D12 (23 Dec): after an update the window opened with the side panel hidden, and the whole tab strip (his sessions,
/// his browser tabs, the Cloud word) sat behind the toolbar's overflow "»". The strip's first width was worked out
/// before anything was read, as if it started 4 pt from the window's left edge, and once in the overflow its own view
/// had no window, so it was never read again.
@MainActor
final class TabStripOverflowTests: XCTestCase {
    func testAStripNotReadYetLeavesTheToolbarItsRoomAndTheWindowIsReadWithoutIt() {
        // Nothing read yet: his window, 1920 wide, the side panel hidden, the Cloud word at the right. Before the update
        // the strip fitted starting at 131 (the toolbar's own place for it); it may never be wider than that.
        let unread = StripAnchorBox()
        let first = TabStripLayout.width(windowWidth: 1920, detailMinX: 0, anchorMinX: unread.minX,
                                         leadingFloor: unread.leadingFloor, trailing: TabStripLayout.trailingReserve)
        XCTAssertLessThanOrEqual(first, 1920 - 131 - TabStripLayout.trailingReserve)

        // The strip is in the overflow (its view has no window): the room is still read, from the window itself.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1920, height: 1050),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let box = StripAnchorBox()
        let anchor = NSView() // the strip's anchor, in no window
        box.view = anchor
        box.window = window
        box.remeasure()
        XCTAssertEqual(box.windowWidth, window.frame.width.rounded())
        XCTAssertNil(box.minX, "the strip's own place is read only while it is in the toolbar")
        let lights = window.standardWindowButton(.zoomButton).map { $0.convert($0.bounds, to: nil).maxX } ?? 0
        XCTAssertGreaterThan(lights, 0)
        XCTAssertEqual(box.leadingFloor, (lights + 12 + 34 + 8 + TabStripLayout.floorMargin).rounded())
    }
}
