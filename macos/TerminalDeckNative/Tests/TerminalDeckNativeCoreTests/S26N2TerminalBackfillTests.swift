import Foundation
import Testing
@testable import TerminalDeckNativeCore

/// d9f23658ff28: the newest lines were shown twice in a tab opened on a session that is printing.
@Suite("Terminal backfill by number: nothing twice, nothing missing, in order")
struct S26N2TerminalBackfillTests {
    @Test func whatTheHistoryHoldsIsDroppedAndTheRestFollows() {
        var fill = TerminalBackfill()
        _ = fill.push("one ")                 // on its way before the history was asked for: no number
        _ = fill.push("two ", sequence: 7)
        _ = fill.push("three ", sequence: 9)
        #expect(fill.release(backlog: "[one two drawn afresh]", through: 7) == .init(history: "[one two drawn afresh]", live: "three "))
        #expect(fill.push("four ") == "four ")
    }

    @Test func whatIsStillOnItsWayWhenTheHistoryComesIsDroppedToo() {
        var fill = TerminalBackfill()
        #expect(fill.release(backlog: "[one two three]", through: 9) == .init(history: "[one two three]", live: ""))
        #expect(fill.push("one ") == nil)
        #expect(fill.push("two ", sequence: 7) == nil)
        #expect(fill.push("three ", sequence: 9) == nil)
        #expect(fill.push("four ", sequence: 12) == "four ")
        #expect(fill.push("five ") == "five ")
        #expect(fill.push("six ", sequence: 3) == "six ") // the join is over: nothing is dropped any more
    }

    @Test func aHistoryWithoutANumberIsTreatedAsBefore() {
        var fill = TerminalBackfill()
        _ = fill.push("two ")
        _ = fill.push("three ")
        #expect(fill.release(backlog: "one two ")?.text == "one two three ")
        #expect(fill.push("four ") == "four ")
    }

    @Test func aReadThatFailedDropsNothing() {
        var fill = TerminalBackfill()
        _ = fill.push("a", sequence: 1)
        _ = fill.push("b")
        #expect(fill.release(backlog: nil, through: 5)?.text == "ab")
        #expect(fill.push("c", sequence: 2) == "c")
    }

    @Test func theAppsOwnEndLineIsNeverDropped() {
        var fill = TerminalBackfill()
        _ = fill.push("bye", sequence: 4)
        _ = fill.push(TerminalEndNotice.exitLine, sequence: .max)
        #expect(fill.release(backlog: "[bye]", through: 4)?.live == TerminalEndNotice.exitLine)
    }

    /// Every place the reading can fall in the stream, and every moment its answer can come.
    @Test func everyOrderOfOutputAndAnswerShowsEachPieceOnce() {
        let pieces = (1...8).map { "<\($0)>" }
        for begun in 0...8 {                      // pieces that went out before the history was asked for: no number
            for read in begun...8 {               // the history holds this many
                for ended in read...8 {           // the number stops with the first piece after the read that goes out later
                    for answered in 0...8 {       // pieces that arrived before the answer
                        var fill = TerminalBackfill(), shown = ""
                        func number(_ index: Int) -> UInt64? { index < begun || index > ended ? nil : UInt64(index + 1) * 3 }
                        for index in 0..<answered { shown += fill.push(pieces[index], sequence: number(index)) ?? "" }
                        shown += fill.release(backlog: pieces[0..<read].joined(), through: read == 0 ? 0 : UInt64(read) * 3)?.text ?? ""
                        for index in answered..<8 { shown += fill.push(pieces[index], sequence: number(index)) ?? "" }
                        #expect(shown == pieces.joined(), "asked after \(begun), holds \(read), numbered to \(ended), answered after \(answered)")
                    }
                }
            }
        }
    }

    /// Codex asks for the cursor's place as it starts and ends when nobody answers.
    @Test func whatAProgramAskedInDroppedOutputIsStillAsked() {
        var fill = TerminalBackfill()
        _ = fill.push("\u{1b}[?2004h\u{1b}[31mhello\u{1b}[6n\u{1b}]11;?\u{1b}\\", sequence: 1)
        #expect(fill.release(backlog: "[hello]", through: 2)?.live == "\u{1b}[6n\u{1b}]11;?\u{1b}\\")
        #expect(fill.push("text \u{1b}[c more", sequence: 2) == "\u{1b}[c")
        #expect(fill.push("new", sequence: 3) == "new")
    }

    @Test func aSequenceCutInTwoAtTheEndOfTheHistoryIsFinished() {
        var fill = TerminalBackfill()
        _ = fill.push("red \u{1b}[3", sequence: 1)
        _ = fill.push("1mrose", sequence: 2)
        #expect(fill.release(backlog: "red ", through: 1)?.live == "\u{1b}[31mrose")
        // Cut between two dropped pieces: nothing of it is left.
        var other = TerminalBackfill()
        _ = other.release(backlog: "red ", through: 2)
        #expect(other.push("red \u{1b}[3", sequence: 1) == nil)
        #expect(other.push("1m", sequence: 2) == nil)
        #expect(other.push("rose", sequence: 3) == "rose")
    }

    @Test func onlyQuestionsAreTakenOut() {
        func asked(_ text: String) -> String { TerminalBackfill.questions(in: Array(text.utf8)).asked }
        for question in ["\u{1b}[5n", "\u{1b}[?6n", "\u{1b}[>c", "\u{1b}[?2026$p", "\u{1b}[>0q", "\u{1b}[?u", "\u{1b}[14t",
                         "\u{1b}]4;1;?\u{07}", "\u{1b}]52;c;aGk=\u{07}", "\u{1b}P+q544e\u{1b}\\", "\u{1b}P$qm\u{1b}\\"] {
            #expect(asked("é┤" + question + "x") == question)
        }
        for drawing in ["\u{1b}[2J", "\u{1b}[!p", "\u{1b}[>4;2m", "\u{1b}[>1u", "\u{1b}[8;30;100t", "\u{1b}[2 q", "\u{1b}]0;is it?\u{07}",
                        "\u{1b}]8;;https://a.b/?\u{1b}\\", "\u{1b}(B", "\u{1b}7", "\u{1b}\u{1b}[1A", "\u{1b}[?1049h"] {
            #expect(asked("é┤" + drawing + "x") == "")
        }
    }
}
