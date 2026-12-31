import XCTest
@testable import TerminalDeckNative

@MainActor
final class Fin31bSidebarMenuTests: XCTestCase {
    func testTitleFollowsTheObservedSidebarAndToggleUsesExistingRoute() {
        let panel = NativeSidePanelSwitch()
        panel.hidden = false
        XCTAssertEqual(panel.menuTitle, "Hide Sidebar")
        panel.toggle()
        XCTAssertEqual(panel.asked, 1)
        panel.hidden = true
        XCTAssertEqual(panel.menuTitle, "Show Sidebar")
        panel.hidden = false
        XCTAssertEqual(panel.menuTitle, "Hide Sidebar")
    }
}
