import Foundation
import XCTest
@testable import TerminalDeckBackend

/// 26 Dec (Asad: "why am I losing the chats inside here? ... it just vanished"): Claude Code had made its conversation
/// shorter by itself, and the next new size of the terminal took away everything from before that. A redraw only takes away
/// rows that the fresh drawing has.
final class TerminalRedrawKeepsTextTests: XCTestCase {
    // MARK: A made-up conversation, printed as Claude Code prints one

    private static let head = ["▐▛███▜▌   Claude Code v2.1.355", "▝▜█████▛▘  Opus with medium effort · Max", "  ▘▘ ▝▝    ~/Projects/A Shop With A Long Name", ""]
    private static let note = ["✻ Conversation compacted (ctrl+o for history)", ""]
    private static func box(_ cols: Int) -> [String] {
        let line = String(repeating: "─", count: cols)
        return [line, "❯ ", line, String("  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt".prefix(cols))]
    }
    private static func wrapped(_ text: String, _ cols: Int) -> [String] {
        var rows = [""]
        for word in text.split(separator: " ") {
            if rows[rows.count - 1].count + word.count + 1 > cols - 4 { rows.append(" ") }
            rows[rows.count - 1] += (rows[rows.count - 1].isEmpty ? "" : " ") + word
        }
        return rows + [""]
    }
    /// Tool rows that all begin alike, as in his session, a sentence now and then, one long answer with a table.
    private static func talk(_ name: String, _ count: Int, _ cols: Int) -> [String] {
        (0..<count).flatMap { number -> [String] in
            var rows = Array(wrapped("⏺ Bash(S=/private/tmp/work/a-folder-with-a-long-name/scratchpad; python3 -I \"$S/step.py\" \(name)-\(number))", cols).dropLast())
                + ["  ⎿  (No output)", "     … +23 lines (ctrl+o to expand)", ""]
            if number % 4 == 1 { rows += ["  Calling deck-control 3 times… (ctrl+o to expand)", ""] }
            if number % 5 == 2 { rows += wrapped("⏺ Sentence \(name)-\(number) says what was found in this step and what is done about it, long enough to be cut in two rows at a narrow width.", cols) }
            return rows
        }
    }
    private static func answer(_ cols: Int) -> [String] {
        let wide = cols - 24
        func cell(_ text: String) -> [String] { wrapped(text, wide).dropLast().map { $0.trimmingCharacters(in: .whitespaces) } }
        func line(_ a: String, _ b: String, _ c: String) -> String { a + String(repeating: "─", count: 12) + b + String(repeating: "─", count: wide) + c }
        var rows = wrapped("⏺ The long answer above the cut: everything that was found, in one table, with the next step at its end.", cols) + [line("┌", "┬", "┐")]
        for number in 1...8 {
            for (at, part) in cell("Finding number \(number) of the long answer, told in a whole sentence so that a narrow table needs several rows for it.").enumerated() {
                rows.append("│ " + (at == 0 ? "Finding\(number)" : "").padding(toLength: 11, withPad: " ", startingAt: 0) + "│ " + part.padding(toLength: wide - 1, withPad: " ", startingAt: 0) + "│")
            }
            rows.append(number < 8 ? line("├", "┼", "┤") : line("└", "┴", "┘"))
        }
        return rows + [""] + wrapped("The last sentence of the long answer.", cols)
    }

    // MARK: A program that draws it

    private static let back = "\r\n\u{1b}[2C\u{1b}[3A"
    private static func drawing(_ tree: [String], _ rows: Int) -> String {
        "\u{1b}[?2026h\u{1b}[H" + String(repeating: "\u{1b}[2K\u{1b}[1B", count: rows) + "\u{1b}[H" + tree.suffix(rows - 1).joined(separator: "\r\n") + back + "\u{1b}[?2026l"
    }
    /// Rows that are printed above the text box.
    private static func more(_ rows: [String], _ cols: Int) -> String {
        "\u{1b}[?2026h\u{1b}[1A\r\u{1b}[J" + (rows + box(cols)).joined(separator: "\r\n") + back + "\u{1b}[?2026l"
    }
    private static func screen(_ rows: [String], _ cols: Int) -> BackendTerminalKeptScreen {
        .init(cols: cols, rows: 40, screen: (rows + box(cols)).joined(separator: "\r\n") + back)
    }
    private func redraw(_ kept: BackendTerminalKeptScreen, _ cols: Int, _ tree: (Int) -> [String], shown: BackendTerminalKeptScreen? = nil, printing: String = "") throws -> (kept: BackendTerminalKeptScreen, measure: BackendTerminalRedraw.Measure) {
        let tall = try XCTUnwrap(BackendTerminalRedraw.tallRows(cols: cols, rows: 40)), rows = Self.head + tree(cols) + Self.box(cols)
        let flow = BackendTerminalRedrawFlow(base: kept, current: shown, modes: (shown ?? kept).open().modes, cols: cols, rows: 40, tall: tall)
        _ = flow.begin()
        _ = flow.received(printing + Self.drawing(rows, tall)); _ = flow.received(Self.drawing(rows, 40))
        XCTAssertTrue(flow.hasEnded && flow.drewTall && flow.drewReal)
        let made = flow.compose()()
        return (.init(cols: cols, rows: 40, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)), try XCTUnwrap(made.measure))
    }
    private static func text(_ kept: BackendTerminalKeptScreen) -> [String] {
        let probe = BackendTerminalProbe(cols: kept.cols, rows: kept.rows, scrollback: 10_000); probe.feed(kept.render())
        return probe.history
    }
    /// How often each step's own words are there: a number for each of `count` steps.
    private static func times(_ name: String, _ count: Int, in rows: [String]) -> [Int] {
        let all = rows.joined().filter { $0 != " " }
        return (0..<count).map { all.components(separatedBy: "\(name)-\($0))").count - 1 }
    }
    private static func count(_ words: String, in rows: [String]) -> Int { rows.count { $0.contains(words) } }

    /// The start: a session drawn before (its header at the top), a long answer, a shortening, the newest part.
    /// `again`: the header is printed once more at the shortening.
    private func shortened(again: Bool) -> BackendTerminalKeptScreen {
        var kept = Self.screen(Self.head + Self.note + Self.talk("early", 40, 160) + Self.answer(160) + Self.talk("late", 6, 160), 160)
        kept.add(Self.more((again ? Self.head : []) + Self.note, 160))
        kept.add(Self.more(Self.talk("new", 30, 160), 160))
        return kept
    }
    private func newest(_ cols: Int) -> [String] { Self.note + Self.talk("new", 30, cols) }
    private func assertAllThere(_ kept: BackendTerminalKeptScreen, _ what: String, line: UInt = #line) {
        let rows = Self.text(kept)
        XCTAssertEqual(Self.times("early", 40, in: rows), .init(repeating: 1, count: 40), what + ": before the shortening", line: line)
        XCTAssertEqual(Self.times("late", 6, in: rows), .init(repeating: 1, count: 6), what + ": just before the shortening", line: line)
        XCTAssertEqual(Self.times("new", 30, in: rows), .init(repeating: 1, count: 30), what + ": the newest part once", line: line)
        XCTAssertEqual(Self.count("The long answer above the cut", in: rows), 1, what, line: line)
        XCTAssertEqual(Self.count("The last sentence of the long answer", in: rows), 1, what, line: line)
        for number in 1...8 { XCTAssertEqual(Self.count("Finding\(number)", in: rows), 1, what + ": the table of the long answer", line: line) }
        let places = ["early-0)", "The long answer above", "late-0)", "new-0)", "new-29)"].map { words in rows.firstIndex { $0.contains(words) } ?? -1 }
        XCTAssertEqual(places, places.sorted(), what + ": in their order", line: line)
    }

    // MARK: His case

    func testTextFromBeforeAShorteningStaysAtTheSameWidth() throws {
        for again in [false, true] {
            let (kept, measure) = try redraw(shortened(again: again), 160, newest)
            assertAllThere(kept, "header again \(again)")
            XCTAssertTrue(measure.found)
            XCTAssertGreaterThan(measure.kept, 200); XCTAssertEqual(measure.copies, 0)
        }
    }
    func testTextFromBeforeAShorteningStaysAtAnotherWidth() throws {
        for again in [false, true] { assertAllThere(try redraw(shortened(again: again), 200, newest).kept, "header again \(again)") }
        // Narrower the old rows are cut by the terminal; their words are all there.
        let rows = Self.text(try redraw(shortened(again: false), 90, newest).kept)
        XCTAssertEqual(Self.times("early", 40, in: rows), .init(repeating: 1, count: 40))
        XCTAssertEqual(Self.times("new", 30, in: rows), .init(repeating: 1, count: 30))
        XCTAssertEqual(Self.count("Finding", in: rows), 8, "eight findings in the table")
    }
    /// As at 17:33 that day: narrow and wide again within two seconds, then more text and one more; and a panel that is
    /// opened and closed all day adds nothing.
    func testManyRedrawsAfterAShorteningKeepItAndAddNothing() throws {
        for again in [false, true] {
            var kept = try redraw(shortened(again: again), 90, newest).kept
            kept = try redraw(kept, 160, newest).kept
            assertAllThere(kept, "narrow and wide")
            kept.add(Self.more(Self.talk("after", 5, 160), 160))
            let tree = { (cols: Int) in self.newest(cols) + Self.talk("after", 5, cols) }
            kept = try redraw(kept, 160, tree).kept
            assertAllThere(kept, "and once more")
            let rows = Self.text(kept).count
            for _ in 0..<3 { kept = try redraw(try redraw(kept, 90, tree).kept, 160, tree).kept }
            assertAllThere(kept, "a panel opened and closed")
            XCTAssertEqual(Self.times("after", 5, in: Self.text(kept)), .init(repeating: 1, count: 5))
            XCTAssertEqual(Self.text(kept).count, rows, "no row more")
        }
    }
    /// Two shortenings with a redraw between them, and two without.
    func testSeveralShorteningsKeepEveryPart() throws {
        for between in [true, false] {
            var kept = shortened(again: false)
            if between { kept = try redraw(kept, 160, newest).kept }
            kept.add(Self.more(Self.note + Self.talk("third", 7, 160), 160))
            kept = try redraw(kept, 160) { Self.note + Self.talk("third", 7, $0) }.kept
            assertAllThere(kept, "between \(between)")
            XCTAssertEqual(Self.times("third", 7, in: Self.text(kept)), .init(repeating: 1, count: 7))
        }
    }
    /// A few short words of his own just before the shortening, all of which stand somewhere in the newest part too.
    func testAShortMessageBeforeAShorteningStays() throws {
        var kept = Self.screen(Self.head + Self.note + ["❯ do this step", "", "❯ what", ""], 160)
        kept.add(Self.more(Self.note + Self.talk("new", 30, 160), 160))
        for cols in [160, 90] {
            let rows = Self.text(try redraw(kept, cols, newest).kept)
            XCTAssertEqual(Self.count("❯ do this step", in: rows), 1, "\(cols)"); XCTAssertEqual(Self.count("❯ what", in: rows), 1, "\(cols)")
            XCTAssertEqual(Self.times("new", 30, in: rows), .init(repeating: 1, count: 30))
        }
    }
    /// The drawing's words are nowhere on the old screen: nothing is known of what it replaces, so nothing goes.
    func testADrawingWithOtherWordsTakesNothingAway() throws {
        let (kept, _) = try redraw(shortened(again: false), 160) { Self.talk("other", 30, $0) }
        assertAllThere(kept, "other words")
        XCTAssertEqual(Self.times("other", 30, in: Self.text(kept)), .init(repeating: 1, count: 30))
    }

    /// Tools whose rows begin alike, of whose output another number of rows is shown at every width.
    private static func tools(_ name: String, _ count: Int, _ cols: Int) -> [String] {
        (0..<count).flatMap { number -> [String] in
            let shown = cols < 120 ? 1 + number % 2 : 3
            return Array(wrapped("⏺ Bash(S=/private/tmp/work/a-folder-with-a-long-name/scratchpad; python3 -I \"$S/step.py\" \(name)-\(number))", cols).dropLast())
                + (0..<shown).map { ($0 == 0 ? "  ⎿  " : "     ") + "output \($0) of \(name) number \(number)" }
                + ["     … +\(30 + number % 3 - shown) lines (ctrl+o to expand)", ""]
        }
    }
    /// A panel opened and closed four times: no row more, no tool and no row of its output twice, and what was there
    /// before the shortening keeps its output.
    func testOutputShownShorterAtAnotherWidthAddsNothing() throws {
        var kept = Self.screen(Self.head + Self.tools("old", 12, 160), 160)
        kept.add(Self.more(Self.note + Self.tools("now", 25, 160), 160))
        let tree = { (cols: Int) in Self.note + Self.tools("now", 25, cols) }
        kept = try redraw(kept, 160, tree).kept
        let first = Self.text(kept)
        for turn in 1...4 {
            let narrow = try redraw(kept, 90, tree).kept
            XCTAssertEqual(Self.times("now", 25, in: Self.text(narrow)), .init(repeating: 1, count: 25), "narrow \(turn)")
            kept = try redraw(narrow, 160, tree).kept
            XCTAssertEqual(Self.text(kept).count, first.count, "no row more, \(turn)")
        }
        let rows = Self.text(kept)
        for (name, count) in [("old", 12), ("now", 25)] {
            XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), name)
            for number in 0..<count { for row in 0..<3 {
                XCTAssertEqual(rows.count { $0.hasSuffix("output \(row) of \(name) number \(number)") }, 1, "\(name) \(number), row \(row)")
            } }
        }
        XCTAssertEqual(Self.count("lines (ctrl+o", in: rows), 37)
    }

    // MARK: A slow program, and a shortening before it answers

    /// A size it did not answer; then more text, a shortening, more text, and only then its drawing. The try begins at
    /// the clean screen from before the first one, which knows nothing of the text in between.
    func testTextFromBetweenAnUnansweredSizeAndTheNextTryStays() throws {
        for (again, cols) in [(false, 160), (true, 160), (false, 200), (false, 90)] {
            let base = Self.screen(Self.head + Self.talk("early", 40, 160) + Self.answer(160), 160)
            var shown = base
            shown.add(Self.more(Self.talk("late", 6, 160), 160))
            shown.add(Self.more((again ? Self.head : []) + Self.note, 160)); shown.add(Self.more(Self.talk("new", 30, 160), 160))
            let (kept, measure) = try redraw(base, cols, newest, shown: shown)
            if cols >= 160 { assertAllThere(kept, "\(cols), header again \(again)") }
            let rows = Self.text(kept)
            for (name, count) in [("early", 40), ("late", 6), ("new", 30)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "\(cols) \(name)") }
            XCTAssertGreaterThan(measure.old, Self.text(base).count, "the log counts the rows from in between")
            XCTAssertGreaterThan(measure.kept, 200)
        }
    }
    /// The same inside one redraw: text and a shortening arrive while it waits.
    func testTextPrintedWhileARedrawWaitsStays() throws {
        let base = Self.screen(Self.head + Self.talk("early", 40, 160) + Self.answer(160), 160)
        for cols in [160, 200] {
            let printing = Self.more(Self.talk("late", 6, cols), cols) + Self.more(Self.note, cols) + Self.more(Self.talk("new", 30, cols), cols)
            assertAllThere(try redraw(base, cols, newest, printing: printing).kept, "\(cols)")
        }
        // And both: before the try and during it.
        var shown = base
        shown.add(Self.more(Self.talk("late", 6, 160), 160))
        let (kept, _) = try redraw(base, 160, newest, shown: shown, printing: Self.more(Self.note, 160) + Self.more(Self.talk("new", 30, 160), 160))
        assertAllThere(kept, "before and during")
    }
    /// The same few commands before and after the shortening, each with its own output: one from before it is not taken
    /// for the newer one with the same title, whose output the drawing has.
    /// Also in a session as long as one is kept, whose oldest rows go while new ones come.
    func testCommandsWithTheSameTitleKeepTheirOwnOutput() throws {
        let titles = ["git status", "ls -la", "python3 -I check.py", "swift build 2>&1 | tail -5"]
        func commands(_ name: String, _ count: Int) -> [String] {
            (0..<count).flatMap { ["⏺ Bash(\(titles[($0 * 7_919 + $0 / 3 * 104_729) / 7 % titles.count]))", "  ⎿  value (\(name)-\($0))", "     and (\(name)-more-\($0))", ""]
                + ($0 % 3 == 1 ? ["⏺ Then (\(name)-said-\($0)) was clear, \(name.count * 1_000 + $0)\($0 * 62_710_561).", ""] : []) }
        }
        let news = Self.more(Self.note, 160) + Self.more(commands("now", 9), 160)
        let long = commands("first", 900)
        for (earlier, cols) in [([], 160), ([], 200), (long, 160)] {
            let base = Self.screen(Self.head + earlier + commands("old", 14), 160)
            var shown = base
            shown.add(news)
            for (what, current, printing) in [("unanswered", Optional(shown), ""), ("printed while waiting", nil, news)] {
                let (kept, measure) = try redraw(base, cols, { _ in Self.note + commands("now", 9) }, shown: current, printing: printing)
                let rows = Self.text(kept), here = "\(what), \(cols), \(earlier.count) rows before"
                for (name, count) in [("old", 14), ("now", 9)] {
                    XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "\(here), \(name)")
                    XCTAssertEqual(Self.times(name + "-more", count, in: rows), .init(repeating: 1, count: count), "\(here), \(name), second row")
                    XCTAssertEqual(Self.times(name + "-said", count, in: rows), (0..<count).map { $0 % 3 == 1 ? 1 : 0 }, "\(here), \(name), sentences")
                }
                if earlier.isEmpty { XCTAssertEqual(rows.count { $0.contains("⏺ Bash(") }, 23, here + ": every title") }
                // Of the long one all but what the length itself takes at its top.
                else { XCTAssertEqual(Self.times("first", 900, in: rows).suffix(800), .init(repeating: 1, count: 800), here) }
                XCTAssertTrue(measure.found)
            }
        }
    }
    /// Without a shortening the drawing has all of it: nothing stands twice.
    func testTextFromInBetweenThatIsDrawnStandsOnce() throws {
        let base = Self.screen(Self.head + Self.talk("early", 10, 160), 160)
        var shown = base
        shown.add(Self.more(Self.talk("late", 6, 160), 160))
        for cols in [160, 90] {
            let (kept, _) = try redraw(base, cols, { Self.talk("early", 10, $0) + Self.talk("late", 6, $0) + Self.talk("new", 4, $0) }, shown: shown, printing: Self.more(Self.talk("new", 4, cols), cols))
            let rows = Self.text(kept)
            for (name, count) in [("early", 10), ("late", 6), ("new", 4)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "\(cols) \(name)") }
            XCTAssertEqual(Self.count("⏵⏵ auto mode", in: rows), 1); XCTAssertEqual(Self.count("Claude Code v", in: rows), 1)
        }
    }

    // MARK: What still goes

    /// The same text a second and a third time, at two widths, as 0.23.7.18 and older left it.
    func testRealCopiesStillGo() throws {
        let tree = { (cols: Int) in Self.talk("new", 30, cols) + Self.answer(cols) }
        for widths in [[160, 160], [90, 160], [160, 90, 160]] {
            let rows = widths.flatMap { Self.head + tree($0) }
            let (kept, measure) = try redraw(Self.screen(rows, 160), 160, tree), shown = Self.text(kept)
            XCTAssertEqual(Self.times("new", 30, in: shown), .init(repeating: 1, count: 30), "\(widths)")
            XCTAssertEqual(Self.count("Claude Code v", in: shown), 1, "\(widths)")
            XCTAssertEqual(Self.count("Finding1 ", in: shown), 1, "\(widths): one table")
            XCTAssertGreaterThan(measure.copies, 100, "\(widths)")
        }
    }
    /// A counter and a tool's line that changed since are not kept as text.
    func testALineThatOnlyToldHowFarItIsGoes() throws {
        var kept = Self.screen(Self.head + Self.talk("new", 30, 160), 160)
        kept.add(Self.more(["  Calling some-tool 3 times… (ctrl+o to expand)", "", "✻ Working… (12s · ↓ 2.3k tokens)", "  ⎿  Tip: a word of advice", ""], 160))
        let (after, measure) = try redraw(kept, 160) { Self.talk("new", 30, $0) + ["  Called some-tool 5 times (ctrl+o to expand)", "", "✻ Working… (13s · ↓ 2.4k tokens)", ""] }
        XCTAssertEqual(measure.kept, 0)
        let rows = Self.text(after)
        XCTAssertEqual(Self.count("some-tool", in: rows), 1); XCTAssertEqual(Self.count("Working…", in: rows), 1); XCTAssertEqual(Self.count("Tip:", in: rows), 0)
    }
    /// He cleared the conversation himself, before a redraw or while one runs.
    func testHisClearStillClears() throws {
        let clear = "\u{1b}[2J\u{1b}[3J\u{1b}[H"
        var before = shortened(again: false)
        before.add(clear + (Self.head + Self.box(160)).joined(separator: "\r\n") + Self.back)
        for (kept, printing) in [(before, ""), (shortened(again: false), clear)] {
            let (after, measure) = try redraw(kept, 90, { _ in [] }, printing: printing), rows = Self.text(after)
            XCTAssertEqual(rows.count { $0.contains("early-") || $0.contains("new-") || $0.contains("Finding") }, 0)
            XCTAssertEqual(Self.count("Claude Code v", in: rows), 1)
            XCTAssertEqual(measure.kept, 0)
        }
        // While it waits for an answer, in both orders of the two codes.
        for clear in [clear, "\u{1b}[H\u{1b}[3J\u{1b}[2J"] {
            var shown = shortened(again: false)
            shown.add(Self.more(Self.talk("late", 6, 160), 160))
            let printing = clear + (Self.head + Self.box(160)).joined(separator: "\r\n") + Self.back
            let (after, measure) = try redraw(shortened(again: false), 160, { _ in [] }, shown: shown, printing: printing), rows = Self.text(after)
            XCTAssertEqual(rows.count { $0.contains("early-") || $0.contains("new-") || $0.contains("late-") || $0.contains("Finding") }, 0)
            XCTAssertEqual(measure.kept, 0)
        }
        // And in the drawings themselves, with marks and without.
        for height in [40, 14, 11, 9] { for (mark, end) in [("\u{1b}[?2026h", "\u{1b}[?2026l"), ("", "")] {
            let kept = shortened(again: false), drawn = mark + clear + (Self.head + Self.box(160)).joined(separator: "\r\n") + Self.back + end
            let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: 160, rows: height, tall: 1_000)
            var action = flow.begin()
            while case .give = action { action = flow.received(drawn).action; if action == .none { action = flow.timedOut(step: flow.step) } }
            let made = flow.compose()(), rows = Self.text(.init(cols: 160, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
            XCTAssertEqual(rows.count { $0.contains("early-") || $0.contains("new-") || $0.contains("Finding") }, 0, "\(height) rows")
            XCTAssertEqual(Self.count("Claude Code v", in: rows), 1)
        } }
    }
    /// A program that wipes the history for every drawing of its own, and prints a lot (or stands in a low pane) meanwhile:
    /// nothing of the last text is on the real screen any more, but that is no /clear. `marks`: between the marks of a
    /// synchronized frame, or without them, as in a session that was started while no terminal page was open.
    func testAWipeForADrawingIsNoClear() throws {
        for codes in ["\u{1b}[2J\u{1b}[3J\u{1b}[H", "\u{1b}[H\u{1b}[2J\u{1b}[3J"] { for marks in [true, false] { for height in [40, 9] { for cols in [160, 200] { for lots in [0, 3, 20] {
            let tree = Self.head + newest(cols) + Self.talk("lots", lots, cols) + Self.box(cols), here = "\(cols)x\(height), \(lots) more, marks \(marks), home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
            func draw(_ rows: Int) -> String { (marks ? "\u{1b}[?2026h" : "") + codes + tree.suffix(rows - 1).joined(separator: "\r\n") + Self.back + (marks ? "\u{1b}[?2026l" : "") }
            let kept = shortened(again: false), tall = try XCTUnwrap(BackendTerminalRedraw.tallRows(cols: cols, rows: height))
            let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: height, tall: tall)
            var action = flow.begin()
            for _ in 0..<4 {
                guard case .give(_, let rows, _) = action else { break }
                action = flow.received(draw(rows)).action
                if action == .none { action = flow.timedOut(step: flow.step) }
            }
            XCTAssertTrue(flow.hasEnded, here)
            let made = flow.compose()()
            let rows = Self.text(.init(cols: cols, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
            for (name, count) in [("early", 40), ("late", 6), ("new", 30), ("lots", lots)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "\(here): \(name)") }
        } } } } }
    }
    // MARK: A wipe while the size changes, in low panes too

    private enum Moment: CaseIterable { case beforeTheTall, inTheTall, between, inTheReal }
    private static let wipes = ["\u{1b}[2J\u{1b}[3J\u{1b}[H", "\u{1b}[H\u{1b}[2J\u{1b}[3J"]
    /// The conversation becomes `now` at one moment of a redraw, and the program wipes its history for it.
    /// `printing`: rows above the text box before that. `again`: another height is asked for in between.
    private func wiping(_ kept: BackendTerminalKeptScreen, _ cols: Int, _ height: Int, _ moment: Moment, _ codes: String, marks: Bool = true,
                        printing: [String] = [], again: Bool = false, from old: [String], to now: [String]) -> [String] {
        var tree = Self.head + old + printing + Self.box(cols)
        func draw(_ rows: Int, wipe: Bool) -> String {
            let whole = tree.suffix(rows - 1).joined(separator: "\r\n") + Self.back
            return (marks ? "\u{1b}[?2026h" : "") + (wipe ? codes : "\u{1b}[H" + String(repeating: "\u{1b}[2K\u{1b}[1B", count: rows) + "\u{1b}[H") + whole + (marks ? "\u{1b}[?2026l" : "")
        }
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{1b}[?2026h", with: "").replacingOccurrences(of: "\u{1b}[?2026l", with: "") }
        let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: height, tall: 1_000)
        _ = flow.begin()
        if !printing.isEmpty { _ = flow.received(Self.more(printing, cols)) }
        func happen() { tree = Self.head + now + Self.box(cols) }
        if moment == .beforeTheTall { happen(); _ = flow.received(plain(draw(1_000, wipe: true))) }
        if moment == .inTheTall { happen() }
        var action = flow.received(draw(1_000, wipe: moment == .inTheTall)).action
        if again, case .give = action {
            _ = flow.change(cols: cols, rows: height + 1, tall: 1_000)
            action = flow.received(draw(height, wipe: false)).action
            if action == .none { action = flow.timedOut(step: flow.step) }
            action = flow.received(draw(1_000, wipe: false)).action
        }
        if action == .none { action = flow.timedOut(step: flow.step) }
        if moment == .between { happen(); _ = flow.received(plain(draw(height, wipe: true))) }
        if moment == .inTheReal { happen() }
        if !flow.hasEnded { _ = flow.received(draw(flow.rows, wipe: moment == .inTheReal)) }
        for _ in 0..<4 where !flow.hasEnded { _ = flow.timedOut(step: flow.step) }
        XCTAssertTrue(flow.hasEnded)
        let made = flow.compose()()
        return Self.text(.init(cols: cols, rows: flow.rows, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
    }
    /// His /clear at any moment of a size change, at any height: in a low pane only the last of the session's own rows are on
    /// the screen, or none. Also in a session whose first rows fell out of the saved text, in a short one, and with text
    /// that came while the size changed.
    func testHisClearAtAnyMomentOfANewSizeClears() throws {
        for (name, count, cutTop) in [("long", 40, 0), ("long without its top", 40, 7), ("short", 1, 0)] {
            let old = Self.talk("early", count, 160)
            let kept = Self.screen(Array((Self.head + old).dropFirst(cutTop)), 160)
            for height in [7, 9, 11, 40] { for moment in Moment.allCases { for codes in Self.wipes { for (marks, printing, again) in [(true, [], false), (false, [], false), (true, Self.talk("late", 2, 160), false), (true, [], true)] {
                let rows = wiping(kept, 160, height, moment, codes, marks: marks, printing: printing, again: again && moment != .beforeTheTall, from: old, to: [])
                let here = "\(name), \(height) rows, \(moment), marks \(marks), \(printing.count) printed, again \(again), home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
                XCTAssertEqual(rows.count { $0.contains("early-") || $0.contains("late-") }, 0, here)
                XCTAssertLessThanOrEqual(Self.count("Claude Code v", in: rows), 1, here)
            } } } }
        }
    }
    /// The program makes its conversation shorter at any moment of a size change and wipes its history for it: no /clear.
    /// What stood there before stays, and what came while the size changed, all of it once.
    func testAShorteningWithAWipeAtAnyMomentOfANewSizeKeepsTheText() throws {
        for (what, now) in [("the note", Self.note), ("the note and more", Self.note + Self.talk("new", 6, 160)), ("no note", Self.talk("new", 6, 160)), ("his command", ["❯ /compact", "  ⎿  Compacted", ""])] {
            let old = Self.talk("early", 20, 160), kept = Self.screen(Self.head + old, 160)
            for height in [9, 14, 40] { for moment in Moment.allCases { for codes in Self.wipes { for (marks, printing) in [(true, []), (false, []), (true, Self.talk("late", 2, 160))] {
                let rows = wiping(kept, 160, height, moment, codes, marks: marks, printing: printing, from: old, to: now)
                let here = "\(what), \(height) rows, \(moment), marks \(marks), \(printing.count) printed, home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
                let times = Self.times("early", 20, in: rows)
                XCTAssertFalse(times.contains(0), here)
                // Shorter only on the real screen: it covers the end of the longer drawing, and can cut one tool in two there.
                XCTAssertLessThanOrEqual(times.reduce(0, +), moment == .inTheReal ? 21 : 20, here)
                if !printing.isEmpty { XCTAssertEqual(Self.times("late", 2, in: rows), [1, 1], here) }
                if now.count > 3, height == 40 || moment == .beforeTheTall || moment == .inTheTall { XCTAssertEqual(Self.times("new", 6, in: rows), .init(repeating: 1, count: 6), here) }
            } } } }
        }
    }
    /// A row that a narrow drawing cuts at its edge ("shop-…") stays beside it, for it does not tell which row it is. Wide
    /// again the drawing has it whole: it stands once, however often the pane becomes narrow and wide. A row like it from
    /// before a shortening stays too.
    func testARowCutAtTheEdgeStandsOnceWhenItIsWideAgain() throws {
        let names = ["shop-alpha", "shop-beta", "shop-gamma", "shop-delta", "shop-omega"]
        for older in [false, true] { for (height, cols) in [(40, 29), (9, 29), (40, 48)] {
            func edge(_ row: String, _ cols: Int) -> String { row.count <= cols ? row : row.prefix(cols - 1) + "…" }
            func said(_ name: String, _ count: Int, _ cols: Int) -> [String] {
                (0..<count).flatMap { Self.wrapped("⏺ Sentence \(name)-\($0)) says what was found in this step and what is done about it.", cols) }
            }
            func tree(_ cols: Int) -> [String] {
                (older ? Self.note : []) + said("early", 5, cols) + names.flatMap { [edge("⏺ Wrote the long report about \($0)", cols), ""] } + said("late", 2, cols)
            }
            let before = older ? ["⏺ Wrote the long report about shop-alpha", "", "⏺ That was before it became shorter.", ""] : []
            var kept = Self.screen(Self.head + before + tree(120), 120)
            let first = Self.text(kept).count { !$0.isEmpty }
            for turn in 1...3 { for width in [cols, 120] {
                let rows = Self.head.map { edge($0, width) } + tree(width) + Self.box(width).map { edge($0, width) }
                let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: width, rows: height, tall: 1_000)
                _ = flow.begin(); _ = flow.received(Self.drawing(rows, 1_000)); _ = flow.received(Self.drawing(rows, height))
                let made = flow.compose()()
                kept = .init(cols: width, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true), cut: made.sheet.cut)
                let after = Self.text(kept), all = after.joined().filter { $0 != " " }, here = "\(width)x\(height), older \(older), turn \(turn)"
                for (at, name) in names.enumerated() {
                    let times = all.components(separatedBy: "Wrotethelongreportabout" + name).count - 1
                    if width == 120 { XCTAssertEqual(times, older && at == 0 ? 2 : 1, "\(here): \(name)") } else { XCTAssertGreaterThan(times, 0, "\(here): \(name)") }
                }
                if width == 120 { XCTAssertLessThanOrEqual(after.count { !$0.isEmpty }, first + (cols == 29 ? 3 : 0), here + ": no row more, but for the narrow header's own, once") }
            } }
        } }
    }
    private func composed(_ kept: BackendTerminalKeptScreen, _ cols: Int, _ height: Int, _ pieces: [String]) -> (kept: BackendTerminalKeptScreen, rows: [String]) {
        let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: height, tall: 1_000)
        _ = flow.begin()
        for piece in pieces { _ = flow.received(piece) }
        XCTAssertTrue(flow.hasEnded && flow.drewTall && flow.drewReal)
        let made = flow.compose()()
        let next = BackendTerminalKeptScreen(cols: cols, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true), cut: made.sheet.cut)
        return (next, Self.text(next))
    }
    /// The wipe comes by itself between the two drawings, and then a normal whole one. The empty screen right after it tells
    /// nothing, the drawing does: with the conversation in it that is no clear, with only the session's first rows it is one.
    func testAWipeSentByItselfIsJudgedByTheDrawingAfterIt() throws {
        let kept = shortened(again: false)
        for codes in Self.wipes { for height in [9, 14, 40] { for cols in [160, 200] {
            // "more" is in the program's own drawing only: nothing else has it.
            let whole = Self.head + newest(cols) + Self.talk("more", 5, cols) + Self.box(cols), here = "\(cols)x\(height), home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
            let rows = composed(kept, cols, height, [Self.drawing(whole, 1_000), codes, Self.drawing(whole, height)]).rows
            for (name, count) in [("early", 40), ("late", 6), ("new", 30), ("more", 5)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "\(here): \(name)") }
            let cleared = composed(kept, cols, height, [Self.drawing(whole, 1_000), codes, Self.drawing(Self.head + Self.box(cols), height)]).rows
            XCTAssertEqual(cleared.count { $0.contains("early-") || $0.contains("late-") || $0.contains("new-") || $0.contains("more-") || $0.contains("Finding") }, 0, here + ": his clear")
        } } }
    }
    /// The same wipe between the marks of a frame of its own, with its rows in the next one; and one after which nothing comes
    /// any more, with the program's drawing for the tall screen or without any. None of them tells that he cleared it.
    func testAWipeWithNothingBehindItIsNoClear() throws {
        let kept = shortened(again: false)
        for codes in Self.wipes { for height in [9, 14, 40] {
            let whole = Self.head + newest(160) + Self.talk("more", 5, 160) + Self.box(160), here = "\(height) rows, home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
            let tall = Self.drawing(whole, 1_000), real = Self.drawing(whole, height), framed = "\u{1b}[?2026h" + codes + "\u{1b}[?2026l"
            var rows = composed(kept, 160, height, [tall, framed, real]).rows
            for (name, count) in [("early", 40), ("late", 6), ("new", 30), ("more", 5)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "in a frame, \(here): \(name)") }
            rows = composed(kept, 160, height, [tall, framed, Self.drawing(Self.head + Self.box(160), height)]).rows
            XCTAssertEqual(rows.count { $0.contains("early-") || $0.contains("late-") || $0.contains("new-") || $0.contains("more-") || $0.contains("Finding") }, 0, "in a frame, \(here): his clear")
            for drawn in [true, false] {
                let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: 160, rows: height, tall: 1_000)
                _ = flow.begin()
                for piece in (drawn ? [tall] : []) + [codes] { _ = flow.received(piece) }
                for _ in 0..<4 where !flow.hasEnded { _ = flow.timedOut(step: flow.step) }
                XCTAssertTrue(flow.hasEnded && !flow.drewReal)
                let made = flow.compose()()
                rows = Self.text(.init(cols: 160, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
                for (name, count) in [("early", 40), ("late", 6), ("new", 30), ("more", drawn ? 5 : 0)] { XCTAssertEqual(Self.times(name, count, in: rows), .init(repeating: 1, count: count), "nothing after it, drawn \(drawn), \(here): \(name)") }
            }
        } }
    }
    private static func edge(_ row: String, _ cols: Int) -> String { row.count <= cols ? row : row.prefix(cols - 1) + "…" }
    private static func said(_ name: String, _ cols: Int) -> [String] { wrapped("⏺ Sentence \(name) says what was found in this step and what is done about it.", cols) }
    /// The whole screen of `body`; a program cuts its own first and last rows at the edge.
    private static func page(_ body: [String], _ cols: Int) -> [String] { head.map { edge($0, cols) } + body + box(cols).map { edge($0, cols) } }
    /// Short lines around rows that were cut when narrow. Wide again those rows are taken out of the comparison first; what is
    /// left of the stretch is no "one line in place of another": lines the drawing has with another end stay.
    func testLinesBesideRowsThatWereCutStay() throws {
        let names = ["shop-alpha", "shop-beta", "shop-gamma", "shop-delta"]
        func tree(_ cols: Int, _ day: String) -> [String] {
            Self.said("before", cols) + ["  Lamp one is lit (\(day)-0)"] + names.map { Self.edge("  Wrote the long report about \($0)", cols) }
                + ["  Lamp two is lit (\(day)-1)", "  Lamp three is lit (\(day)-2)", ""] + Self.said("behind", cols)
        }
        for height in [14, 40] {
            let kept = Self.screen(Self.head + tree(120, "day"), 120), narrow = Self.page(tree(29, "day"), 29), wide = Self.page(tree(120, "eve"), 120)
            let made = composed(kept, 29, height, [Self.drawing(narrow, 1_000), Self.drawing(narrow, height)]).kept
            XCTAssertEqual(made.cut.count { row in names.contains { "Wrotethelongreportabout\($0)".unicodeScalars.map(\.value) == row } }, 4, "\(height) rows")
            let rows = composed(made, 120, height, [Self.drawing(wide, 1_000), Self.drawing(wide, height)]).rows
            for day in ["day", "eve"] { XCTAssertEqual(Self.times(day, 3, in: rows), [1, 1, 1], "\(height) rows, \(day)") }
            for name in names { XCTAssertEqual(Self.count("report about \(name)", in: rows), 1, "\(height) rows, \(name)") }
        }
    }
    /// One whole row, and the narrow drawing has it cut: that is no newer wording of it. It stays, also when the conversation is
    /// shorter by the time the pane is wide again; else it stands once.
    func testAWholeRowIsNotReplacedByItsOwnCutForm() throws {
        func tree(_ cols: Int) -> [String] { Self.said("before", cols) + [Self.edge("⏺ Wrote the long report about shop-alpha", cols), ""] + Self.said("behind", cols) }
        for height in [9, 14, 40] {
            let kept = Self.screen(Self.head + tree(120), 120), narrow = Self.page(tree(29), 29)
            let made = composed(kept, 29, height, [Self.drawing(narrow, 1_000), Self.drawing(narrow, height)])
            let all = made.rows.joined().filter { $0 != " " }
            XCTAssertEqual(all.components(separatedBy: "Wrotethelongreportaboutshop-alpha").count, 2, "\(height) rows, narrow: once")
            for (what, body) in [("the same", tree(120)), ("shorter", Self.note + Self.talk("new", 3, 120))] {
                let wide = Self.page(body, 120)
                let rows = composed(made.kept, 120, height, [Self.drawing(wide, 1_000), Self.drawing(wide, height)]).rows
                XCTAssertEqual(Self.count("report about shop-alpha", in: rows), 1, "\(height) rows, wide, \(what)")
            }
        }
    }
    /// A row from before with the very same words as one that was cut when narrow: when the drawing has that one whole again, it
    /// is still the older one that the drawing does not have. Also when a third one was printed while the pane was narrow.
    func testAnOlderRowWithTheSameWordsAsACutOneStays() throws {
        let row = "⏺ Wrote the long report about shop-alpha", words = "Wrotethelongreportaboutshop-alpha"
        // The rest is drawn as it was, but for one line in the older one's place.
        for height in [9, 14, 40] {
            var kept = Self.screen(Self.head + [row, ""] + Self.said("before", 120) + [row, ""] + Self.said("behind", 120), 120)
            kept.cut = ["⏺\(words)".unicodeScalars.map(\.value)]
            let wide = Self.page(["⏺ Wrote the long report about shop-omega", ""] + Self.said("before", 120) + [row, ""] + Self.said("behind", 120), 120)
            let rows = composed(kept, 120, height, [Self.drawing(wide, 1_000), Self.drawing(wide, height)]).rows
            XCTAssertEqual(Self.count("report about shop-alpha", in: rows), 2, "\(height) rows")
            XCTAssertEqual(Self.count("report about shop-omega", in: rows), 1, "\(height) rows")
        }
        // Before a shortening once, after it once, and a third time while the pane is narrow.
        for height in [9, 14, 40] {
            func tree(_ cols: Int, _ times: Int) -> [String] {
                let one = [Self.edge(row, cols), ""], whole = Self.note + Self.said("before", cols) + one + Self.said("behind", cols)
                return times > 1 ? whole + one : whole
            }
            let kept = Self.screen(Self.head + [row, ""] + tree(120, 1), 120), narrow = Self.page(tree(29, 1), 29), wide = Self.page(tree(120, 2), 120)
            var made = composed(kept, 29, height, [Self.drawing(narrow, 1_000), Self.drawing(narrow, height)]).kept
            let third = [Self.edge(row, 29), ""] + Self.box(29).map { Self.edge($0, 29) }
            made.add("\u{1b}[?2026h\u{1b}[1A\r\u{1b}[J" + third.joined(separator: "\r\n") + Self.back + "\u{1b}[?2026l")
            let rows = composed(made, 120, height, [Self.drawing(wide, 1_000), Self.drawing(wide, height)]).rows
            XCTAssertEqual(Self.count("report about shop-alpha", in: rows), 3, "\(height) rows, a third one")
            XCTAssertEqual(Self.count("abou…", in: rows), 0, "\(height) rows: no cut form is left")
        }
    }
    /// The wipe comes in the moment before the saved screen is read: it is judged like any other one. With its rows behind it, or
    /// by itself.
    func testAWipeBeforeTheSavedScreenIsReadIsJudgedToo() async throws {
        final class Host: @unchecked Sendable { var redraws: BackendTerminalRedraws! }
        let saved = shortened(again: false).render()
        for codes in Self.wipes { for alone in [true, false] { for clear in [true, false] {
            let host = Host(), queue = DispatchQueue(label: "redraw-early-wipe"), here = "alone \(alone), clear \(clear), home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
            let rows = Self.head + (clear ? [] : newest(160)) + Self.box(160)
            host.redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { _ in (0, saved) },
                resize: { _, _, rowsNow in queue.async { _ = host.redraws.absorb(.data(id: "s", text: Self.drawing(rows, rowsNow)), sequence: 2) } },
                answer: { _, _ in }, forward: { _, _ in }, publish: { _, _, _ in }))
            queue.sync {
                host.redraws.begin("s", cols: 160, rows: 40, from: .init(cols: 160, rows: 40))
                _ = host.redraws.absorb(.data(id: "s", text: codes + (alone ? "" : rows.suffix(39).joined(separator: "\r\n") + Self.back)), sequence: 1)
            }
            let done = await host.redraws.finished("s"); XCTAssertTrue(done, here)
            let kept = try XCTUnwrap(queue.sync { host.redraws.keptScreen("s") }, here)
            if !clear { assertAllThere(kept, here); continue }
            let text = Self.text(kept)
            XCTAssertEqual(text.count { $0.contains("early-") || $0.contains("late-") || $0.contains("new-") || $0.contains("Finding") }, 0, here)
            XCTAssertEqual(Self.count("Claude Code v", in: text), 1, here)
        } } }
    }
    /// A row that was cut when narrow, and whose words then stand only in what he is typing: the drawing does not have it.
    func testACutRowWhoseWordsStandOnlyInHisDraftStays() throws {
        let row = "⏺ Wrote the long report about the shop and all of its lamps, and where each one hangs by the path: shop-alpha"
        func said(_ name: String, _ cols: Int) -> [String] { Self.wrapped("⏺ Sentence \(name) says what was found in this step and what is done about it.", cols) }
        let kept = Self.screen(Self.head + said("before", 120) + [row, ""] + said("behind", 120), 120)
        let narrow = Self.head + said("before", 90) + [row.prefix(89) + "…", ""] + said("behind", 90) + Self.box(90)
        let line = String(repeating: "─", count: 120)
        // The conversation became shorter meanwhile.
        let wide = Self.head + Self.note + Self.talk("new", 3, 120) + [line, "❯ look at this again", "  " + row, line, "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"]
        for height in [40, 14] {
            let made = composed(kept, 90, height, [Self.drawing(narrow, 1_000), Self.drawing(narrow, height)]).kept
            XCTAssertFalse(made.cut.isEmpty)
            let rows = composed(made, 120, height, [Self.drawing(wide, 1_000), Self.drawing(wide, height)]).rows
            XCTAssertEqual(Self.count("hangs by the path: shop-alpha", in: rows), 2, "\(height): the row and his draft")
        }
    }
    /// An old message that he has fetched back into his text box: the drawing has it there only. It stays where it stood, also
    /// in a stretch from the session's first rows to the next ones, of which the drawing has everything else; and it does not
    /// tell that the conversation is still there after his /clear.
    func testAnOldMessageThatStandsInHisTextBoxAgainStays() throws {
        let message = "❯ look at all of the lamps by the path once more", line = String(repeating: "─", count: 160)
        let typing = [line, message, line, "  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"]
        for height in [9, 14, 40] {
            var kept = Self.screen(Self.head + [message, ""] + Self.head + Self.note + Self.talk("new", 3, 160), 160)
            let whole = Self.head + Self.note + Self.talk("new", 3, 160) + typing
            var rows = composed(kept, 160, height, [Self.drawing(whole, 1_000), Self.drawing(whole, height)]).rows
            XCTAssertEqual(rows.count { $0.contains(message) }, 2, "\(height) rows: the message and his draft")
            XCTAssertEqual(Self.count("Claude Code v", in: rows), 1, "\(height) rows")
            XCTAssertEqual(Self.times("new", 3, in: rows), [1, 1, 1], "\(height) rows")
            kept = Self.screen(Self.head + Self.talk("early", 20, 160) + [message, ""], 160)
            let before = Self.head + Self.talk("early", 20, 160) + [message, ""] + Self.box(160)
            for codes in Self.wipes {
                rows = composed(kept, 160, height, [Self.drawing(before, 1_000), codes, Self.drawing(Self.head + typing, height)]).rows
                XCTAssertEqual(rows.count { $0.contains("early-") }, 0, "\(height) rows: his clear")
            }
        }
    }
    /// A very old Claude Code has its first rows and its text box in frames. His /clear at any moment of a size change clears
    /// there too; a conversation it made shorter itself, and one that goes on, stays.
    func testHisClearInAVeryOldClaudeCodeClears() throws {
        func framed(_ rows: [String], _ wide: Int) -> [String] {
            let line = String(repeating: "─", count: wide)
            return ["╭" + line + "╮"] + rows.map { "│" + $0.padding(toLength: wide, withPad: " ", startingAt: 0) + "│" } + ["╰" + line + "╯"]
        }
        let head = framed([" ✻ Welcome to Claude Code!", "", "   /help for help, /status for your current setup", "", "   cwd: /Users/someone/Projects/A Shop"], 52) + [""]
        // Its last row has both ends: a drawing with fewer than 40 letters is taken for one that stopped, and asked for again.
        let box = framed([" > "], 156) + ["  ? for shortcuts" + String(repeating: " ", count: 100) + "Bypassing Permissions"], old = Self.talk("early", 20, 160)
        let kept = BackendTerminalKeptScreen(cols: 160, rows: 40, screen: (head + old + box).joined(separator: "\r\n") + Self.back)
        let left = ["> /clear", "  ⎿  (no content)", ""], tips = [" Tips for getting started:", "", " 1. Run /init to create a CLAUDE.md file with instructions for Claude", " 2. Be as specific as you would with another engineer", ""]
        for codes in Self.wipes { for height in [9, 14, 40] { for moment in [Moment.inTheTall, .between, .inTheReal] {
            func at(_ now: [String]) -> [String] {
                let before = head + old + box, after = head + now + box
                func wiping(_ rows: Int) -> String { "\u{1b}[?2026h" + codes + after.suffix(rows - 1).joined(separator: "\r\n") + Self.back + "\u{1b}[?2026l" }
                switch moment {
                case .inTheTall: return composed(kept, 160, height, [wiping(1_000), Self.drawing(after, height)]).rows
                case .between: return composed(kept, 160, height, [Self.drawing(before, 1_000), codes, Self.drawing(after, height)]).rows
                default: return composed(kept, 160, height, [Self.drawing(before, 1_000), wiping(height)]).rows
                }
            }
            let here = "\(height) rows, \(moment), home \(codes.hasPrefix("\u{1b}[H") ? "first" : "last")"
            // What stands under the first rows must be in sight.
            for (what, now) in [("nothing", []), ("the command", left), ("tips", tips)] where now.isEmpty || height == 40 || moment == .inTheTall {
                let rows = at(now)
                XCTAssertEqual(rows.count { $0.contains("early-") }, 0, "his clear, \(what), \(here)")
                XCTAssertLessThanOrEqual(Self.count("Welcome to Claude Code!", in: rows), 1, here)
            }
            for (what, now) in [("made shorter", ["> /compact", "  ⎿  Compacted. ctrl+r to see full summary", ""]), ("goes on", Self.talk("new", 6, 160))] {
                XCTAssertFalse(Self.times("early", 20, in: at(now)).contains(0), "\(what), \(here)")
            }
        } } }
    }
    /// A page without a text box, two lines across it near its end and nothing below: its last rows are text too.
    func testLinesAcrossAPageWithoutATextBoxAreNoTextBox() throws {
        let line = String(repeating: "─", count: 120)
        let page = Self.head + ["⏺ The report of the first day, with its end between two lines.", "", line, "  The total of the first day is told here (total-0)", line, "  And a last word under it (total-1)"]
        let kept = BackendTerminalKeptScreen(cols: 120, rows: 70, screen: page.joined(separator: "\r\n"))
        let drawn = Self.head + Self.note + Self.talk("new", 3, 120) + Self.box(120)
        let rows = composed(kept, 120, 70, [Self.drawing(drawn, 1_000), Self.drawing(drawn, 70)]).rows
        XCTAssertEqual(Self.times("total", 2, in: rows), [1, 1])
        XCTAssertEqual(Self.times("new", 3, in: rows), [1, 1, 1])
        // The same in a pane that is not much higher than the page, and a page that ends with a table: its edges are lines too.
        func edge(_ a: String, _ b: String, _ c: String) -> String { a + String(repeating: "─", count: 12) + b + String(repeating: "─", count: 40) + c }
        func cells(_ a: String, _ b: String) -> String { "│ " + a.padding(toLength: 11, withPad: " ", startingAt: 0) + "│ " + b.padding(toLength: 39, withPad: " ", startingAt: 0) + "│" }
        let table = Self.head + ["⏺ The report of the first day, with a table at its end.", "", edge("┌", "┬", "┐"), cells("Morning", "eleven lamps were lit (total-0)"), edge("├", "┼", "┤"), cells("Evening", "nine lamps were lit (total-1)"), edge("└", "┴", "┘")]
        for (what, page) in [("two lines", page), ("a table", table)] { for height in [14, 24, 40, 70] {
            let kept = BackendTerminalKeptScreen(cols: 120, rows: height, screen: page.joined(separator: "\r\n"))
            let rows = composed(kept, 120, height, [Self.drawing(drawn, 1_000), Self.drawing(drawn, height)]).rows
            XCTAssertEqual(Self.times("total", 2, in: rows), [1, 1], "\(what), \(height) rows")
            XCTAssertEqual(Self.times("new", 3, in: rows), [1, 1, 1], "\(what), \(height) rows")
        } }
    }
    /// A narrow drawing holds rows cut at the edge. Such a row does not tell which of the old ones it is: they stay.
    func testARowCutAtTheEdgeTakesNoOtherRowAway() throws {
        let names = ["shop-alpha", "shop-beta"]
        for (height, cols) in [(40, 29), (9, 29), (40, 48)] {
            let old = names.flatMap { ["⏺ Wrote the report \($0)", ""] }
            let kept = Self.screen(Self.head + Self.talk("early", 5, 120) + old + Self.talk("late", 2, 120), 120)
            let rows = Self.head + Self.talk("early", 5, cols) + ["⏺ Wrote the report shop-…", ""] + Self.talk("late", 2, cols) + Self.box(cols)
            let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: height, tall: 1_000)
            _ = flow.begin(); _ = flow.received(Self.drawing(rows, 1_000)); _ = flow.received(Self.drawing(rows, height))
            let made = flow.compose()()
            let after = Self.text(.init(cols: cols, rows: height, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true))).joined().filter { $0 != " " }
            for name in names { XCTAssertTrue(after.contains("Wrotethereport" + name), "\(cols)x\(height): \(name)") }
        }
    }
    /// In a narrow pane Claude Code writes a table as a list and cuts its header's rows ("xhigh eff…").
    func testATableThatIsAListWhenNarrowStandsOnce() throws {
        func head(_ cols: Int) -> [String] {
            cols >= 60 ? ["▐▛███▛█   Claude Code v2.1.358", "▝▜██████▀  Opus 5.5 with xhigh effort · Usage Billing", ""]
                : ["           Claude Code v2.1.358", " ▐▛███▛█   Opus 5.5 with xhigh e…", "▝▜██████▀  Usage Billing", ""]
        }
        func lamps(_ name: String, _ cols: Int) -> [String] {
            func line(_ a: String, _ b: String, _ c: String) -> String { "  " + a + String(repeating: "─", count: 9) + b + String(repeating: "─", count: cols - 20) + c }
            func cell(_ a: String, _ b: String) -> String { "  │ " + a.padding(toLength: 8, withPad: " ", startingAt: 0) + "│ " + b.padding(toLength: cols - 21, withPad: " ", startingAt: 0) + "│" }
            return (1...6).flatMap { number -> [String] in
                let told = "It hung by the path all night and was looked at twice before the rain came down on it (\(name)-lamp-\(number - 1))"
                return Self.wrapped("⏺ Step \(number) of \(name) came before the lamps (\(name)-\(number - 1))", cols)
                    + ["⏺ Bash(look at \(name) \(number))", "  ⎿  value \(number * 31 + 7)", "     … +\(cols < 100 ? 9 : 7) lines (ctrl+o to expand)", ""]
                    + (cols >= 60 ? [line("┌", "┬", "┐"), cell("What", "Told in \(name)"), line("├", "┼", "┤"), cell("Lamp \(number)", told), line("└", "┴", "┘"), ""]
                        : ["  What: Lamp \(number)"] + Self.wrapped("  Told in \(name): " + told, cols))
            }
        }
        var saved = Self.screen(head(137) + lamps("old", 137), 137)
        saved.add(Self.more(head(137) + Self.note + lamps("now", 137), 137))
        for narrow in [37, 48] {
            func to(_ kept: BackendTerminalKeptScreen, _ cols: Int) throws -> BackendTerminalKeptScreen {
                let rows = head(cols) + Self.note + lamps("now", cols) + Self.box(cols), tall = try XCTUnwrap(BackendTerminalRedraw.tallRows(cols: cols, rows: 40))
                let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: 40, tall: tall)
                _ = flow.begin(); _ = flow.received(Self.drawing(rows, tall)); _ = flow.received(Self.drawing(rows, 40))
                let made = flow.compose()()
                return .init(cols: cols, rows: 40, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true))
            }
            var kept = try to(try to(saved, narrow), 137)
            let first = Self.text(kept).count
            XCTAssertLessThanOrEqual(first, Self.text(saved).count + 3, "\(narrow): the narrow header's own rows, once")
            for turn in 1...3 {
                kept = try to(try to(kept, narrow), 137)
                let rows = Self.text(kept), here = "\(narrow), turn \(turn)"
                XCTAssertEqual(rows.count, first, here + ": no row more")
                for name in ["old", "now", "old-lamp", "now-lamp"] { XCTAssertEqual(Self.times(name, 6, in: rows), .init(repeating: 1, count: 6), "\(here) \(name)") }
                XCTAssertEqual(Self.count("Told in now", in: rows), 6, here); XCTAssertEqual(Self.count("What:", in: rows), 0, here)
            }
        }
    }

    func testAMatchedHeaderNeverDiscardsAnOlderLongNumericAnswer() throws {
        for heading in ["A common heading for the retained archive", "Prompt cache (main):"] {
            func tree(_ reference: String) -> [String] {
                [heading] + (heading == "Prompt cache (main):" ? [] : [""])
                    + ["        The archived invoice reference was \(reference) and the agreed amount remains recorded for this customer.", ""]
            }
            let base = Self.screen(Self.head + tree("12345"), 160)
            let made = try redraw(base, 160, { _ in tree("67890") })
            XCTAssertTrue(made.measure.found, "the test reaches a matched page, not the unknown-page fallback")
            let replay = BackendTerminalProbe(cols: 160, rows: 40, scrollback: 10_000)
            replay.feed(made.kept.shown())
            for rows in [Self.text(made.kept), replay.history] {
                XCTAssertEqual(rows.filter { $0.contains("reference was 12345") }.count, 1)
                XCTAssertEqual(rows.filter { $0.contains("reference was 67890") }.count, 1)
            }
        }
    }

    // MARK: The log

    // MARK: Rows that stood twice (31 Dec)

    /// Nobody waited any more when the program drew at last; then it made its conversation shorter, so the next drawing does not
    /// have the older rows. Those stand once: which bytes were that late drawing is known.
    func testADrawingAfterTheRedrawGaveUpDoublesNothing() throws {
        let base = Self.screen(Self.head + Self.note + Self.talk("early", 20, 160), 160)
        for height in [40, 1_000] {
            let flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes, cols: 90, rows: 40, tall: 1_000)
            _ = flow.begin()
            while !flow.hasEnded { _ = flow.timedOut(step: flow.step) }
            let made = flow.compose()()
            XCTAssertNil(made.measure, "nothing was drawn")
            var shown = BackendTerminalKeptScreen(cols: 90, rows: 40, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true), bare: made.sheet.bare)
            shown.add(Self.drawing(Self.head + Self.note + Self.talk("early", 20, 90) + Self.box(90), height))
            shown.add(Self.more(Self.note + Self.talk("new", 3, 90), 90))
            // Also when that screen was written anew meanwhile (another size, a lot of output).
            var pressed = shown
            pressed.press(shown.render(), bare: shown.bareScreen(), count: shown.since.count)
            if height == 1_000 { XCTAssertNotNil(pressed.bare) }
            for late in [shown, pressed] {
                let rows = Self.text(try redraw(base, 90, { Self.note + Self.talk("new", 3, $0) }, shown: late).kept)
                XCTAssertEqual(Self.times("early", 20, in: rows), .init(repeating: 1, count: 20), "a drawing of \(height) rows")
                XCTAssertEqual(Self.times("new", 3, in: rows), .init(repeating: 1, count: 3), "a drawing of \(height) rows")
            }
        }
    }

    /// The program makes its conversation shorter exactly between its two drawings: a tool that both have stands once.
    func testAShorteningBetweenTheTwoDrawingsLeavesNoTitleTwice() throws {
        let start = Self.head + Self.note + Self.talk("early", 6, 160), base = Self.screen(start, 160)
        let first = start + Self.talk("ready", 1, 160) + Self.talk("mid", 12, 160) + Self.box(160), second = Self.head + Self.note + Self.talk("ready", 1, 160) + Self.box(160)
        let flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes, cols: 160, rows: 40, tall: 1_000)
        _ = flow.begin()
        _ = flow.received(Self.drawing(first, 1_000)); _ = flow.received(Self.drawing(second, 40))
        XCTAssertTrue(flow.hasEnded)
        let made = flow.compose()()
        let rows = Self.text(.init(cols: 160, rows: 40, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
        XCTAssertEqual(Self.times("ready", 1, in: rows), [1])
        XCTAssertEqual(Self.times("early", 6, in: rows), .init(repeating: 1, count: 6)); XCTAssertEqual(Self.times("mid", 12, in: rows), .init(repeating: 1, count: 12))
        XCTAssertEqual(Self.count("Claude Code v", in: rows), 1)
    }

    /// Long commands in a narrow pane, broken as Claude Code 2.1.355 breaks them (recorded 31 Dec): the conversation has more rows
    /// than the tall screen there, so the drawing begins in the middle of a command. Its row above then ends where the drawing
    /// goes on.
    func testALongCommandAtTheTopOfTheTallScreenStandsOnce() throws {
        func tool(_ number: Int, _ cols: Int) -> [String] {
            var rest = Substring("Bash(S=/private/tmp/work/a-folder-with-a-rather-long-name-of-its-own/scratchpad/steps/step.py; echo \"$S\" result long-\(number))")
            var rows = ["\u{23fa} " + rest.prefix(cols - 3)]
            rest = rest.dropFirst(cols - 3)
            while !rest.isEmpty { rows.append("      " + rest.prefix(cols - 7)); rest = rest.dropFirst(cols - 7) }
            return rows + ["  \u{23bf}  (No output)", ""]
        }
        for more in 0..<7 {
            let tree = { (cols: Int) in (0..<170).flatMap { tool($0, cols) } + (0..<more).map { "  row \($0) of the end" } + [""] }
            var kept = Self.screen(Self.head + tree(137), 137)
            let before = Self.text(kept).count { !$0.isEmpty }
            for cols in [37, 45, 137] {
                kept = try redraw(kept, cols, tree).kept
                XCTAssertEqual(Self.times("long", 170, in: Self.text(kept)), .init(repeating: 1, count: 170), "\(more), \(cols) columns")
            }
            XCTAssertEqual(Self.text(kept).count { !$0.isEmpty }, before, "\(more): wide again as it was")
        }
    }

    func testEveryRedrawLeavesOneLineOfNumbers() async throws {
        final class Lines: @unchecked Sendable { var log: [String] = []; var redraws: BackendTerminalRedraws! }
        let lines = Lines(), queue = DispatchQueue(label: "redraw-log-test")
        let kept = shortened(again: false), saved = kept.render(), cols = 160
        let rows = Self.head + newest(cols) + Self.box(cols)
        lines.redraws = BackendTerminalRedraws(queue: queue, actions: .init(
            snapshot: { _ in (0, saved) },
            resize: { _, _, rowsNow in queue.async { _ = lines.redraws.absorb(.data(id: "s", text: Self.drawing(rows, rowsNow)), sequence: 1) } },
            answer: { _, _ in }, forward: { _, _ in }, publish: { _, _, _ in }, measured: { line in queue.async { lines.log.append(line) } }))
        queue.sync { lines.redraws.begin("s", cols: cols, rows: 40, from: .init(cols: cols, rows: 40)) }
        let done = await lines.redraws.finished("s"); XCTAssertTrue(done)
        let log = queue.sync { lines.log }
        XCTAssertEqual(log.count, 1)
        XCTAssertNotNil(log.first?.wholeMatch(of: /terminal redraw: 160x40 old rows \d+, drawing \d+, kept above it \d+, taken away as copies 0, its words found/), log.first ?? "none")
    }
}
