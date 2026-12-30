import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 27 Dec: the page of a session that something outside ended offers its own conversation, not another session.
@MainActor final class EndedSessionPageWordsTests: XCTestCase {
    func testASessionEndedFromOutsideOffersItsOwnConversation() {
        let end = SessionEnd.exited(code: 143)
        let words = NativeSessionEndedLook.words(end, notice: end.notice, continues: true)
        XCTAssertEqual(words.action, "Continue this conversation")
        XCTAssertEqual(words.title, "This session was stopped")
        XCTAssertFalse((words.detail ?? "").contains("143"), "a code says nothing to a person")
        XCTAssertEqual(NativeSessionEndedLook.words(end, notice: end.notice).action, "Start again here")
    }

    func testOnlyAnAITerminalWithAConversationGoesOn() {
        for code in [129, 137, 143] { XCTAssertTrue(NativeSessionReturn.endedFromOutside(code)) }
        for code in [nil, 0, 1, 130, -1] as [Int?] { XCTAssertFalse(NativeSessionReturn.endedFromOutside(code)) }
        XCTAssertTrue(NativeSessionReturn.continues(provider: "claude", conversation: "c", chat: false))
        XCTAssertTrue(NativeSessionReturn.continues(provider: "codex", conversation: "c", chat: false))
        XCTAssertFalse(NativeSessionReturn.continues(provider: "claude", conversation: nil, chat: false))
        XCTAssertFalse(NativeSessionReturn.continues(provider: "claude", conversation: "c", chat: true))
        XCTAssertFalse(NativeSessionReturn.continues(provider: "shell", conversation: "c", chat: false))
    }
}
