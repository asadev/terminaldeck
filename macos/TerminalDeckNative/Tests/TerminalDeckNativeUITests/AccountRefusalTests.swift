import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// 31 Dec: an account its provider turns away says why in the chat, in one plain line.
final class AccountRefusalTests: XCTestCase {
    static let plan = "Claude Code can't use your Claude subscription, usually because your plan has ended or a payment is past due · Pay or renew at https://claude.ai/settings/billing (if you just paid, try again shortly)"

    func testTheChatSaysWhyInOnePlainLine() {
        for (said, shown) in [(Self.plan, AccountRefusal.plan), ("Credit balance is too low", AccountRefusal.credit),
                              ("OAuth token has expired · Please run /login", AccountRefusal.signIn)] {
            XCTAssertEqual(HootTurnEnd.of(kind: .error, text: said, stoppedByPerson: false), .failed(shown))
            XCTAssertFalse(shown.contains("http") || shown.contains("/login") || shown.contains("\n"), shown)
        }
        // A limit names its own end, and any other failure keeps its own words.
        for said in ["You've hit your weekly limit · resets 9pm (Asia/Dubai)", "Connection lost. Try again."] {
            XCTAssertNil(AccountRefusal.line(said))
            XCTAssertEqual(HootTurnEnd.of(kind: .error, text: said, stoppedByPerson: false), .failed(said))
        }
    }

    private func turn(_ id: String, _ kinds: [(String, String)], at: Double) -> [NativeRPCValue] {
        kinds.map { kind, text in .object([.init("kind", .string(kind)), .init("turnId", .string(id)), .init("at", .number(at)),
                                           .init("value", .object([.init("text", .string(text))]))]) }
    }
    private func snapshot(_ events: [NativeRPCValue]) -> NativeRPCValue { .object([.init("events", .array(events))]) }

    func testTheNewestFinishedTurnSpeaksForTheAccount() {
        let refused = turn("1", [("user", "hi"), ("error", Self.plan), ("completed", "")], at: 10)
        let good = turn("2", [("user", "again"), ("message", "Hello"), ("completed", "")], at: 20)
        let note = [NativeRPCValue.object([.init("kind", .string("session")), .init("turnId", .string("")), .init("at", .number(30))])]
        XCTAssertEqual(AccountRefusal.verdict(snapshot(refused + note)), .init(refusal: AccountRefusal.plan, at: 10))
        XCTAssertEqual(AccountRefusal.verdict(snapshot(refused + good + note)), .init(refusal: nil, at: 20))
        XCTAssertNil(AccountRefusal.verdict(snapshot(refused + turn("3", [("user", "still running")], at: 30))))
        XCTAssertNil(AccountRefusal.verdict(snapshot(turn("4", [("user", "hi"), ("error", "Connection lost."), ("completed", "")], at: 40))))
        XCTAssertNil(AccountRefusal.verdict(snapshot([])))
    }

    func testARefusalStaysUntilThatAccountsNextGoodAnswer() {
        var ledger = AccountRefusalLedger(since: 5)
        XCTAssertFalse(ledger.note(chat: "old", account: "work", .init(refusal: AccountRefusal.plan, at: 4)), "an old chat opened again says nothing new")
        XCTAssertTrue(ledger.note(chat: "a", account: "work", .init(refusal: AccountRefusal.plan, at: 10)))
        // The same chat moved to another account repeats its old rows: they are not about that account.
        XCTAssertFalse(ledger.note(chat: "a", account: "home", .init(refusal: AccountRefusal.plan, at: 10)))
        XCTAssertFalse(ledger.note(chat: "a", account: "home", .init(refusal: nil, at: 12)))
        XCTAssertEqual(ledger.refused["work"]?.line, AccountRefusal.plan)
        XCTAssertNil(ledger.refused["home"])
        XCTAssertTrue(ledger.note(chat: "b", account: "work", .init(refusal: nil, at: 20)))
        XCTAssertNil(ledger.refused["work"])
    }

    @MainActor func testSettingsShowsARefusedAccountAsNotFineAndFineAgainAfter() {
        var work = CodingAIAccount(id: "work", name: "Work", provider: "claude"); work.system = false
        let signedIn = CodingAISignIn(state: .signedIn, account: "work@example.com", plan: "Max")
        let model = CodingAIAccountRowModel.make(account: work, snapshot: CodingAIAccountsSnapshot(accounts: [work], defaultId: nil),
                                                 signIn: ["work": signedIn], history: [:], providerRows: [], sessionTitles: nil,
                                                 canStartSessions: true, canSignOut: true)
        let refused = NativeCodingAIAccountFacts.make(account: work, signIn: signedIn, model: model, refusal: .init(line: AccountRefusal.plan, at: 10))
        XCTAssertEqual(refused.dot, .needsAction)
        XCTAssertEqual(refused.state, NativeCodingAIAccountFacts.needsAttention)
        XCTAssertTrue(refused.info.contains(AccountRefusal.plan))
        XCTAssertEqual(NativeCodingAIAccountFacts.make(account: work, signIn: signedIn, model: model).dot, .ready)
    }
}
