import AppKit
import WebKit
import XCTest
@testable import TerminalDeckNative

/// Asad, 24 Dec: "after i minimize terminal deck, but browser is still showing there". A display was unplugged and came
/// back; AppKit then put the background page's window on the main display. Runs only windows of the test process.
@MainActor
final class BrowserParkingNeverShownTests: XCTestCase {
    /// AppKit's own step for one window after a display change; skipped, with its reason, if macOS renames it.
    private func displayChanged(_ window: NSWindow) throws {
        let step = NSSelectorFromString("_displayChanged")
        try XCTSkipUnless(window.responds(to: step), "This macOS names its display-change step differently.")
        typealias Call = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(window.method(for: step), to: Call.self)(window, step)
    }
    /// Windows other test classes left open are not this test's.
    private var earlier: Set<ObjectIdentifier> = []
    override func setUp() async throws { _ = NSApplication.shared; earlier = Set(NSApp.windows.map(ObjectIdentifier.init)) }
    private func nothingShows(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
        for window in NSApp.windows where window.isVisible && !earlier.contains(ObjectIdentifier(window)) {
            XCTAssertFalse(NSScreen.screens.contains { $0.frame.intersects(window.frame) }, "\(step): \(type(of: window)) stands on a display", file: file, line: line)
        }
    }

    func testABackgroundPageNeverStandsOnADisplayAndKeepsWorking() async throws {
        let tabs = NativeBrowserTabs(persist: false)
        let tab = tabs.create(isolated: true, show: false)
        defer { tabs.close(tab.id) }
        tab.ensurePage()
        let page = try XCTUnwrap(tab.webView), parking = try XCTUnwrap(tab.automation.parkingWindow)
        page.loadHTMLString("<body style='margin:0;background:rgb(20,120,210)'><script>window.ticks=0;setInterval(()=>ticks++,20)</script>", baseURL: nil)
        for _ in 0..<100 {
            if (try? await page.evaluateJavaScript("window.ticks > 0")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(parking.alphaValue, 0, "nothing shows even if macOS moved the window by itself")
        nothingShows("parked")
        try displayChanged(parking); nothingShows("display changed")
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp); nothingShows("display notice")
        let size = parking.frame.size
        parking.setFrame(NSRect(origin: CGPoint(x: 480, y: 250), size: size), display: true); nothingShows("placed on a display")
        parking.setFrameOrigin(.zero); nothingShows("moved to a display")
        parking.center(); nothingShows("centred")
        for name in [NSWindow.didMiniaturizeNotification, NSApplication.didHideNotification, NSWindow.didDeminiaturizeNotification, NSApplication.didUnhideNotification] {
            NotificationCenter.default.post(name: name, object: nil); nothingShows(name.rawValue)
        }
        parking.orderOut(nil); parking.orderBack(nil); nothingShows("ordered again")

        XCTAssertTrue(page.window === parking)
        XCTAssertEqual(parking.frame.size, size)
        let beforeReading = try await page.evaluateJavaScript("window.ticks") as? Int
        let before = try XCTUnwrap(beforeReading)
        _ = try await page.callAsyncJavaScript("await new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(r))); await new Promise(r=>setTimeout(r,200)); return true;", arguments: [:], in: nil, contentWorld: .page)
        let afterReading = try await page.evaluateJavaScript("window.ticks") as? Int
        let after = try XCTUnwrap(afterReading)
        XCTAssertGreaterThan(after, before, "the page's timers run")
        let configuration = WKSnapshotConfiguration(); configuration.afterScreenUpdates = true
        let picture = try await page.takeSnapshot(configuration: configuration)
        XCTAssertEqual(picture.size, size)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(picture.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(color.blueComponent, 0.5); XCTAssertLessThan(color.redComponent, 0.25)
    }

    func testTheChatCheckWindowNeverStandsOnADisplay() throws {
        let panel = NativePassiveChatPanel(contentRect: NSRect(x: -30_000, y: -30_000, width: 960, height: 680),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.prepareForPassiveCapture()
        defer { panel.close() }
        panel.orderBack(nil); nothingShows("opened")
        try displayChanged(panel); nothingShows("display changed")
        panel.setFrameOrigin(.zero); nothingShows("moved to a display")
        XCTAssertEqual(panel.frame.size, CGSize(width: 960, height: 680))
        XCTAssertEqual(panel.alphaValue, 1, "a check still pictures it")
    }
}
