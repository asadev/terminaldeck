import AppKit
import Foundation
import Testing
@testable import TerminalDeckNative

@Suite("Hoot screenshots after arrival")
@MainActor struct CloudHootScreenshotArrivalTests {
    @Test func aRestoredChatOpensItsPictureUnderThisMacsHootFolder() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scratch-hoot-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pictures = root.appendingPathComponent("hoot/screenshots")
        try FileManager.default.createDirectory(at: pictures, withIntermediateDirectories: true)
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        rep.setColor(.blue, atX: 0, y: 0)
        let original = "/Users/old/Library/Application Support/terminaldeck/hoot/screenshots/capture.png"
        #expect(HootSavedPicture.thumbnail(path: original, localCapture: true, dataRoot: root) == nil)
        try #require(rep.representation(using: .png, properties: [:])).write(to: pictures.appendingPathComponent("capture.png"))
        #expect(HootSavedPicture.thumbnail(path: original, localCapture: true, dataRoot: root) != nil)
        #expect(HootSavedPicture.thumbnail(path: original, localCapture: false, dataRoot: root) == nil)
        #expect(HootSavedPicture.arrivedScreenshotPath("/other/secret.png", dataRoot: root) == nil)
        #expect(HootSavedPicture.arrivedScreenshotPath("/old/hoot/screenshots/../secret.png", dataRoot: root) == nil)
    }
}
