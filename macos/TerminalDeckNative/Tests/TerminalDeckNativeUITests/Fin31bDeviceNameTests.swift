import Foundation
import XCTest
@testable import TerminalDeckNative

final class Fin31bDeviceNameTests: XCTestCase {
    func testScreensNameKeepsBothEndsOnOneLine() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/TerminalDeckNative/NativeScreensHub.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("Text(entry.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)\n                        .lineLimit(1).truncationMode(.middle)"))
    }
}
