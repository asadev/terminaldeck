import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor
final class Fin31bSessionSearchTests: XCTestCase {
    func testReplacingTheWholeSearchTextKeepsSessionMode() {
        for text in ["", "d", "deploy", ">new", "filename.swift"] {
            let query = NativeCommandPalette.effectiveQuery(text, openedAs: .sessions)
            XCTAssertEqual(Palette.mode(of: query, projectRoot: "/fixture"), .sessions)
            XCTAssertEqual(Palette.term(of: query, projectRoot: "/fixture").text, text)
        }
        let all = NativeCommandPalette.effectiveQuery("??deploy", openedAs: .sessions)
        XCTAssertEqual(Palette.sessionScope(all), "all")
        XCTAssertEqual(Palette.term(of: all, projectRoot: "/fixture").text, "deploy")
        XCTAssertEqual(NativeCommandPalette.effectiveQuery("file.swift", openedAs: .files), "file.swift")
    }

    func testPendingSearchNeverClaimsZeroResults() {
        XCTAssertEqual(NativeCommandPalette.resultStatus(count: 0, searching: true, truncated: false), "Reading past sessions…")
        XCTAssertEqual(NativeCommandPalette.resultStatus(count: 8, searching: true, truncated: false), "Reading past sessions…")
        XCTAssertEqual(NativeCommandPalette.resultStatus(count: 1, searching: false, truncated: false), "1 result")
        XCTAssertEqual(NativeCommandPalette.resultStatus(count: 0, searching: false, truncated: true), "0 results · Search limit reached")
    }
}
