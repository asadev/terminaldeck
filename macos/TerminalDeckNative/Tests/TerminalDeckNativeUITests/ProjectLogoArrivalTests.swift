import AppKit
import Combine
import SwiftUI
import TerminalDeckNativeCore
import XCTest
@testable import TerminalDeckNative

final class ProjectLogoArrivalTests: XCTestCase {
    @MainActor
    func testLatePictureArrivalRefreshesExistingTiles() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("scratch-logo-arrival-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logos = root.appendingPathComponent("project-logos")
        let changes = ProjectLogoChanges()
        defer { changes.stop() }
        let changed = expectation(description: "The picture directory wakes existing project tiles")
        let subscription = changes.$revision.dropFirst().prefix(1).sink { _ in changed.fulfill() }
        changes.start(directory: logos)
        try FileManager.default.createDirectory(at: logos, withIntermediateDirectories: true)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="))
        try png.write(to: logos.appendingPathComponent("arrived.png"), options: .atomic)
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertGreaterThan(changes.revision, 0)
        XCTAssertTrue(try XCTUnwrap(NSImage(contentsOf: logos.appendingPathComponent("arrived.png"))).isValid)
        withExtendedLifetime(subscription) {}
    }
    @MainActor
    func testProjectTileRendersItsArrivingPictureInAScratchFrame() async throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = repo.appendingPathComponent("macos/night/codex/scratch-project-tile-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); ProjectLogoChanges.shared.stop() }
        let project = PROJProject(id: "fixture", name: "Example project", folders: [], logo: "arrived.png")
        XCTAssertNil(ProjectLogos.image(project, directory: root))
        let image = NSImage(size: NSSize(width: 80, height: 80), flipped: false) { rect in
            NSColor.systemTeal.setFill(); NSBezierPath(rect: rect).fill()
            let text = NSAttributedString(string: "P", attributes: [.font: NSFont.boldSystemFont(ofSize: 44), .foregroundColor: NSColor.white])
            text.draw(at: NSPoint(x: 26, y: 12)); return true
        }
        let fixture = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)).flatMap { $0.representation(using: .png, properties: [:]) })
        try fixture.write(to: root.appendingPathComponent(project.logo), options: .atomic)
        XCTAssertTrue(try XCTUnwrap(ProjectLogos.image(project, directory: root)).isValid)
        let frame = VStack(alignment: .leading, spacing: 18) {
            Text("Projects").font(.title2.bold())
            HStack(spacing: 18) {
                ProjectLogoView(project: project, size: 80, pictureDirectory: root)
                VStack(alignment: .leading, spacing: 5) {
                    Text(project.name).font(.headline)
                    Text("Picture received").foregroundStyle(.secondary)
                }
                Spacer()
            }
        }.padding(24).frame(width: 420, height: 180).background(Color(nsColor: .windowBackgroundColor))
        let view = NSHostingView(rootView: frame)
        view.frame = NSRect(x: 0, y: 0, width: 420, height: 180)
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 420, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.contentView = nil; window.close() }
        for _ in 0..<4 {
            view.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertFalse(window.isVisible)
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        var picturePixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                    color.greenComponent > color.redComponent + 0.08,
                    color.blueComponent > color.redComponent + 0.05 { picturePixels += 1 }
            }
        }
        XCTAssertGreaterThan(picturePixels, 500, "The received picture must be visible in the rendered tile")
        let output = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try output.write(to: repo.appendingPathComponent("macos/night/codex/app-cloud2-project-tile.png"), options: .atomic)
        XCTAssertGreaterThan(output.count, 100)
    }

    @MainActor
    func testRestoredBrowserScreenshotLoadsFromThisMacAfterLateArrival() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("scratch-browser-picture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldPath = "/Users/source/Library/Application Support/terminaldeck/browser-screenshots/nested/arrived.png"
        XCTAssertNil(HootSavedPicture.thumbnail(path: oldPath, localCapture: true, dataRoot: root))
        let local = root.appendingPathComponent("browser-screenshots/nested/arrived.png")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemTeal.setFill(); NSBezierPath(rect: rect).fill(); return true
        }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: local, options: .atomic)
        XCTAssertNotNil(HootSavedPicture.thumbnail(path: oldPath, localCapture: true, dataRoot: root))
        XCTAssertNil(HootSavedPicture.thumbnail(path: oldPath, localCapture: false, dataRoot: root))
        XCTAssertNil(HootSavedPicture.arrivedScreenshotPath(oldPath.replacingOccurrences(of: "nested/arrived.png", with: "../outside.png"), dataRoot: root))
    }

}
