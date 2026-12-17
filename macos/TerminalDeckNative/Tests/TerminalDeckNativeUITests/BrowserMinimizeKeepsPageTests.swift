import AppKit
import XCTest
@testable import TerminalDeckNative

/// Only offscreen fixture windows in the test process; no app launch or live page.
@MainActor
final class BrowserMinimizeKeepsPageTests: XCTestCase {
    private final class FixtureWindow: NSWindow {
        var fixtureMiniaturized = false
        override var isMiniaturized: Bool { fixtureMiniaturized }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    func testMinimizeHideAndRestoreKeepPageInItsWindow() throws {
        _ = NSApplication.shared
        let tabs = NativeBrowserTabs(persist: false)
        let tab = tabs.create(isolated: true, show: false)
        defer { tabs.close(tab.id) }
        tab.ensurePage()
        let page = try XCTUnwrap(tab.webView)
        let window = FixtureWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 900, height: 650),
            styleMask: [.titled, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 650))
        window.contentView = host
        defer { page.removeFromSuperview(); window.contentView = nil; window.close() }
        host.addSubview(page)
        page.frame = host.bounds
        let frame = page.frame
        XCTAssertTrue(page.window === window)
        XCTAssertNil(tab.automation.parkingWindow)

        window.fixtureMiniaturized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        XCTAssertTrue(page.window === window)
        XCTAssertTrue(page.superview === host)
        XCTAssertNil(tab.automation.parkingWindow)

        NotificationCenter.default.post(name: NSApplication.didHideNotification, object: NSApp)
        XCTAssertTrue(page.window === window)
        XCTAssertTrue(page.superview === host)
        XCTAssertNil(tab.automation.parkingWindow)

        window.fixtureMiniaturized = false
        for name in [NSWindow.didDeminiaturizeNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.post(name: name, object: nil)
            XCTAssertTrue(page.window === window)
            XCTAssertTrue(page.superview === host)
            XCTAssertEqual(page.frame, frame)
            XCTAssertNil(tab.automation.parkingWindow)
        }
    }

    func testWindowlessPageStillParksAndKeepsItsParkingWindow() throws {
        _ = NSApplication.shared
        let tabs = NativeBrowserTabs(persist: false)
        let tab = tabs.create(isolated: true, show: false)
        defer { tabs.close(tab.id) }
        tab.ensurePage()
        let page = try XCTUnwrap(tab.webView)
        let parking = try XCTUnwrap(tab.automation.parkingWindow)
        XCTAssertTrue(page.window === parking)
        XCTAssertTrue(parking is NativeBrowserCaptureWindow)

        for name in [NSWindow.didMiniaturizeNotification, NSApplication.didHideNotification,
                     NSWindow.didDeminiaturizeNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.post(name: name, object: nil)
            XCTAssertTrue(page.window === parking)
            XCTAssertTrue(tab.automation.parkingWindow === parking)
        }
    }
}
