import XCTest
@testable import TerminalDeckNative

/// 27 Dec: clicking a session that had ended froze the app. Its page asked for both device panels, each one made
/// threw the other away, and the page drew itself again without end.
@MainActor final class EndedSessionPanelsTests: XCTestCase {
    private final class Owner: NativeUIGSimulatorOwner {
        let sessionId: String
        var ended = false, removed = false
        init(_ id: String, ended: Bool = false) { sessionId = id; self.ended = ended }
    }
    private func withStore(_ body: (NativeUIGSessionSimulatorStore) throws -> Void) throws {
        let suite = "td-ended-panels-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite)); defer { defaults.removePersistentDomain(forName: suite) }
        try body(NativeUIGSessionSimulatorStore(defaults: defaults, lifecycleEnabled: false))
    }

    func testBothSlotsOfAnEndedSessionStayTheSameTwoPanels() throws {
        try withStore { store in
            let owner = Owner("ended", ended: true)
            let first = store.entry(owner), second = store.entry(owner, slot: 1)
            for _ in 0..<5 {
                XCTAssertTrue(store.entry(owner) === first, "Making slot 1 threw slot 0 away")
                XCTAssertTrue(store.entry(owner, slot: 1) === second, "Making slot 0 threw slot 1 away")
            }
        }
    }

    func testAnEndedSessionThatNeverHadAPhonePanelBuildsNone() throws {
        try withStore { store in
            let owner = Owner("ended", ended: true)
            for _ in 0..<5 { XCTAssertTrue(store.panels(for: owner).isEmpty) }
            owner.ended = false; owner.removed = true
            XCTAssertTrue(store.panels(for: owner).isEmpty)
        }
    }

    func testASessionKeepsItsPanelsWhenItEnds() throws {
        try withStore { store in
            let owner = Owner("live")
            let before = store.panels(for: owner)
            XCTAssertEqual(before.map(\.slot), [0, 1])
            owner.ended = true
            for _ in 0..<5 {
                let after = store.panels(for: owner)
                XCTAssertEqual(after.count, 2); XCTAssertTrue(zip(before, after).allSatisfy { $0 === $1 })
            }
        }
    }
}
