import XCTest
@testable import TerminalDeckNativeCore

final class ChatTableLayoutTests: XCTestCase {
    private func check(_ natural: [Double], _ words: [Double], _ available: Double) throws -> [Double] {
        let widths = try XCTUnwrap(ChatTableLayout.widths(natural: natural, words: words, available: available))
        XCTAssertEqual(widths.count, natural.count)
        XCTAssertEqual(widths.reduce(0, +) + Double(natural.count - 1) * ChatTableLayout.gap, available, accuracy: 0.001)
        XCTAssertTrue(widths.allSatisfy { $0 >= 72 - 0.001 })
        return widths
    }
    func testTwoFourAndSixColumnsStayInsideTheWidth() throws {
        let natural = [55.0, 640, 420, 20, 180, 900], words = [55.0, 70, 90, 20, 60, 700]
        for available in [650.0, 380] {
            for count in [2, 4] { _ = try check(Array(natural.prefix(count)), Array(words.prefix(count)), available) }
        }
        _ = try check(natural, words, 650)
        // Six columns of 72 need 512 points: at 380 they are blocks, never narrower columns.
        XCTAssertNil(ChatTableLayout.widths(natural: natural, words: words, available: 380))
    }
    func testShortColumnsKeepTheirWidthAndWordsStayWhole() throws {
        let widths = try check([55, 640, 420, 100], [55, 70, 130, 100], 650)
        XCTAssertEqual(widths[0], 72, accuracy: 0.001)
        XCTAssertEqual(widths[3], 100, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(widths[2], 130)
        XCTAssertGreaterThan(widths[1], widths[2])
    }
    func testAPathWiderThanTheTableLeavesRoomForTheOthers() throws {
        let widths = try check([3000, 110, 300], [3000, 110, 80], 650)
        XCTAssertGreaterThanOrEqual(widths[1], 109.999)
        XCTAssertGreaterThanOrEqual(widths[2], 80)
    }
    func testSevenColumnsAtANarrowWidthBecomeBlocks() {
        let seven = [Double](repeating: 60, count: 7)
        XCTAssertNil(ChatTableLayout.widths(natural: seven, words: seven, available: 380))
        XCTAssertLessThan(ChatTableLayout.columnsThatFit(380), 7)
        XCTAssertEqual(ChatTableLayout.columnsThatFit(248), 3)
        XCTAssertEqual(ChatTableLayout.columnsThatFit(247), 2)
    }
    func testRowsOfDifferentLengthsLoseNoCell() {
        let blocks = ChatTableLayout.blocks(header: ["Name", "State"], rows: [["a"], ["b", "ready"], ["c", "", "extra", "more"], ["", "alone"], []])
        XCTAssertEqual(blocks.map(\.title), ["a", "b", "c", ""])
        XCTAssertEqual(blocks.map { $0.lines.map(\.value) }, [[], ["ready"], ["extra", "more"], ["alone"]])
        XCTAssertEqual(blocks[1].lines[0].header, "State")
        XCTAssertEqual(blocks[2].lines.map(\.header), ["", ""])
        XCTAssertEqual(ChatTableLayout.blocks(header: ["Name", "State"], rows: []).first?.lines.map(\.value), ["State"])
    }
    func testInvalidSizesAndEmptyTablesAreRefused() {
        for width in [0.0, -1, .infinity, .nan] { XCTAssertNil(ChatTableLayout.widths(natural: [50], words: [50], available: width)) }
        XCTAssertNil(ChatTableLayout.widths(natural: [], words: [], available: 360))
        XCTAssertTrue(ChatTableLayout.blocks(header: [], rows: []).isEmpty)
    }
}
