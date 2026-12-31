import Foundation
import XCTest
@testable import TerminalDeckBackend

/// 31 Dec (Asad: "even some times on mac app same line showes twice"). A made-up program that prints and draws as Claude Code
/// does; every message has words of its own, so it is known how often each must stand in the text.
final class Clo31DoubledRowsTests: XCTestCase {
    // MARK: The program

    private enum Said: Equatable {
        case say(String), tool(String, String)
        /// A row the program cuts at the pane's edge ("… about item-1…").
        case edge(String)
        case note
        static func wrapped(_ text: String, _ cols: Int) -> [String] {
            let words = text.split(separator: " ").flatMap { word -> [Substring] in
                var out: [Substring] = [], rest = word
                while rest.count > cols - 5 { out.append(rest.prefix(cols - 5)); rest = rest.dropFirst(cols - 5) }
                return out + [rest]
            }
            var rows = [""]
            for word in words {
                if rows[rows.count - 1].count + word.count + 1 > cols - 4 { rows.append(" ") }
                rows[rows.count - 1] += (rows[rows.count - 1].isEmpty ? "" : " ") + word
            }
            return rows
        }
        static func cut(_ row: String, _ cols: Int) -> String { row.count <= cols ? row : row.prefix(cols - 1) + "…" }
        func rows(_ cols: Int) -> [String] {
            let rows: [String] = switch self {
            case .say(let words): Self.wrapped("⏺ " + words, cols) + [""]
            case .tool(let title, let out): Self.wrapped("⏺ Bash(\(title))", cols) + ["  ⎿  \(out)", "     … +23 lines (ctrl+o to expand)", ""]
            case .edge(let row): [Self.cut("⏺ " + row, cols), ""]
            case .note: ["✻ Conversation compacted (ctrl+o for history)", ""]
            }
            // Never a row wider than the pane.
            return rows.flatMap { row -> [String] in
                guard row.count > cols else { return [row] }
                return [String(row.prefix(cols - 1)), "     " + row.dropFirst(cols - 1)]
            }
        }
    }
    private static let head = ["▐▛███▜▌   Claude Code v2.1.355", "▝▜█████▛▘  Opus with medium effort · Max", "  ▘▘ ▝▝    ~/Projects/A Shop With A Long Name", ""]
    private static let back = "\r\n\u{1b}[2C\u{1b}[3A"
    private static func box(_ cols: Int) -> [String] {
        let line = String(repeating: "─", count: cols)
        return [line, "❯ ", line, String("  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt".prefix(cols))]
    }
    private static func page(_ talk: [Said], _ cols: Int) -> [String] { head.map { Said.cut($0, cols) } + talk.flatMap { $0.rows(cols) } + box(cols) }
    private static func drawing(_ talk: [Said], _ cols: Int, _ rows: Int) -> String {
        "\u{1b}[?2026h\u{1b}[H" + String(repeating: "\u{1b}[2K\u{1b}[1B", count: rows) + "\u{1b}[H" + page(talk, cols).suffix(rows - 1).joined(separator: "\r\n") + back + "\u{1b}[?2026l"
    }
    private static func more(_ talk: [Said], _ cols: Int) -> String {
        "\u{1b}[?2026h\u{1b}[1A\r\u{1b}[J" + (talk.flatMap { $0.rows(cols) } + box(cols)).joined(separator: "\r\n") + back + "\u{1b}[?2026l"
    }
    private static func screen(_ talk: [Said], _ cols: Int, _ rows: Int = 40) -> BackendTerminalKeptScreen {
        .init(cols: cols, rows: rows, screen: page(talk, cols).joined(separator: "\r\n") + back)
    }
    private static func step(_ name: String) -> Said { .tool("S=/private/tmp/work/a-folder/scratchpad; python3 -I \"$S/step.py\" \(name))", "result of \(name))") }
    private static func told(_ name: String) -> Said { .say("Sentence \(name)) says what was found in this step and what is done about it, long enough to be cut.") }

    /// One new size, both drawings of it.
    private func size(_ kept: BackendTerminalKeptScreen, _ cols: Int, _ rows: Int, _ talk: [Said]) -> BackendTerminalKeptScreen {
        let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: rows, tall: 1_000)
        _ = flow.begin()
        _ = flow.received(Self.drawing(talk, cols, 1_000)); _ = flow.received(Self.drawing(talk, cols, rows))
        XCTAssertTrue(flow.hasEnded && flow.drewTall && flow.drewReal)
        let made = flow.compose()()
        return .init(cols: cols, rows: rows, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true), cut: made.sheet.cut)
    }
    private static func text(_ kept: BackendTerminalKeptScreen) -> String {
        let probe = BackendTerminalProbe(cols: kept.cols, rows: kept.rows, scrollback: 10_000); probe.feed(kept.render())
        return probe.history.joined().filter { $0 != " " }
    }
    private static func count(_ words: String, _ text: String) -> Int { text.components(separatedBy: words.filter { $0 != " " }).count - 1 }

    // MARK: The program's conversation changes between its two drawings

    /// A session host with the program in it. `between`: what the conversation is from its second drawing on.
    private final class Rig: @unchecked Sendable {
        let queue = DispatchQueue(label: "clo31-doubled")
        var redraws: BackendTerminalRedraws!
        var talk: [Said], between: [Said]?, answers = Int.max
        /// What it prints, instead of its first drawing that does not come.
        var instead: [Said] = []
        private(set) var sizes: [String] = [], screens = 0, sequence: UInt64 = 0
        init(_ talk: [Said], cols: Int, between: [Said]?, times: BackendTerminalRedrawFlow.Times = .init()) {
            self.talk = talk; self.between = between
            let saved = Clo31DoubledRowsTests.screen(talk, cols).screen
            redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { _ in (0, saved) },
                resize: { [self] _, cols, rows in queue.async { [self] in
                    sizes.append("\(cols)x\(rows)")
                    guard sizes.count <= answers else {
                        if sizes.count == answers + 1, !instead.isEmpty { sequence += 1; _ = redraws.absorb(.data(id: "s", text: Clo31DoubledRowsTests.more(instead, cols)), sequence: sequence) }
                        return
                    }
                    if rows < 900, let next = self.between { self.talk = next; self.between = nil }
                    sequence += 1
                    _ = redraws.absorb(.data(id: "s", text: Clo31DoubledRowsTests.drawing(self.talk, cols, rows)), sequence: sequence)
                } },
                answer: { _, _ in }, forward: { _, _ in },
                publish: { [self] _, _, screen in if screen != nil { screens += 1 } }), times: times)
        }
        func size(_ cols: Int, _ rows: Int, from: BackendTerminalSize) async -> String {
            queue.sync { redraws.begin("s", cols: cols, rows: rows, from: from) }
            _ = await redraws.finished("s")
            return queue.sync { redraws.keptScreen("s") }.map(Clo31DoubledRowsTests.text) ?? ""
        }
    }

    /// The program makes its conversation shorter exactly between its two drawings, in a pane that shows only its last rows. Those
    /// could as well be the same command run again, so the program is asked for both once more, before anybody sees anything.
    func testAShorteningBetweenTheDrawingsOfALowPaneLeavesNothingTwice() async {
        let early = (0..<6).map { Self.step("early-\($0)") }, mid = (0..<12).map { Self.step("mid-\($0)") }, ready = [Self.step("ready-0")]
        for rows in [9, 12, 14] {
            let rig = Rig(early + ready + mid, cols: 160, between: [.note] + ready)
            let text = await rig.size(160, rows, from: .init(cols: 160, rows: 40))
            for step in early + ready + mid { if case .tool(let title, let out) = step { XCTAssertEqual(Self.count("Bash(\(title))", text), 1, "\(rows) rows: \(title)"); XCTAssertEqual(Self.count(out, text), 1, "\(rows) rows: \(out)") } }
            XCTAssertEqual(Self.count("Claude Code v", text), 1, "\(rows) rows")
            XCTAssertEqual(rig.queue.sync { rig.screens }, 1, "his terminal is written once")
            XCTAssertEqual(rig.queue.sync { rig.sizes }, ["160x1000", "160x\(rows)", "160x1000", "160x\(rows)"])
        }
    }
    /// The same last rows, and this time it really ran the command again: both stay.
    func testACommandReallyRunAgainBetweenTheDrawingsStandsTwice() async {
        let mid = (0..<12).map { Self.step("mid-\($0)") }, ready = [Self.step("ready-0")]
        for rows in [9, 14] {
            let rig = Rig(ready + mid, cols: 160, between: ready + mid + ready)
            let text = await rig.size(160, rows, from: .init(cols: 160, rows: 40))
            XCTAssertEqual(Self.count("step.py\" ready-0)", text), 2, "\(rows) rows")
            for number in 0..<12 { XCTAssertEqual(Self.count("step.py\" mid-\(number))", text), 1, "\(rows) rows") }
        }
    }
    /// More was printed in between than the pane shows: nothing of it is missing, and the drawings are not put on top of each other.
    func testMoreThanThePaneShowsBetweenTheDrawingsIsAllThereOnce() async {
        let first = (0..<8).map { Self.step("first-\($0)") }, more = (0..<4).map { Self.told("more-\($0)") }
        let rig = Rig(first, cols: 100, between: first + more)
        let text = await rig.size(60, 9, from: .init(cols: 100, rows: 40))
        for number in 0..<8 { XCTAssertEqual(Self.count("step.py\" first-\(number))", text), 1) }
        for number in 0..<4 { XCTAssertEqual(Self.count("Sentence more-\(number))", text), 1) }
    }
    /// It does not answer when it is asked once more: what it drew the first time is shown, soon.
    func testAProgramThatIsAskedOnceMoreAndIsSilentKeepsWhatItDrew() async {
        let mid = (0..<12).map { Self.step("mid-\($0)") }
        let rig = Rig(mid, cols: 160, between: mid + (0..<3).map { Self.step("new-\($0)") }, times: .init(hold: 200, tall: 100, real: 100, nudge: 100))
        rig.answers = 2
        let text = await rig.size(160, 9, from: .init(cols: 160, rows: 40))
        for number in 0..<12 { XCTAssertEqual(Self.count("step.py\" mid-\(number))", text), 1) }
        XCTAssertGreaterThan(Self.count("result of new-2)", text), 0)
    }
    /// Asked once more it does not draw but goes on printing, or draws only the tall screen: what is shown after the longest wait has
    /// that text already, and it stands once when the time runs out too.
    func testWhatItPrintsWhileItIsAskedOnceMoreIsShownAtOnce() async throws {
        let mid = (0..<12).map { Self.step("mid-\($0)") }, new = (0..<3).map { Self.step("new-\($0)") }, then = (0..<2).map { Self.told("then-\($0)") }
        for answers in [2, 3] {
            let rig = Rig(mid, cols: 160, between: mid + new, times: .init(hold: 200, tall: 1_500, real: 1_500, nudge: 1_500))
            rig.answers = answers
            if answers == 2 { rig.instead = then }
            var text = await rig.size(160, 9, from: .init(cols: 160, rows: 40))
            XCTAssertTrue(rig.queue.sync { rig.redraws.isRunning("s") }, "its time has not run out yet")
            for turn in ["shown", "in the end"] {
                for number in 0..<12 { XCTAssertEqual(Self.count("step.py\" mid-\(number))", text), 1, "\(answers), \(turn): mid-\(number)") }
                if answers == 2 { for number in 0..<2 { XCTAssertEqual(Self.count("Sentence then-\(number))", text), 1, "\(turn): then-\(number)") } }
                else { for number in 0..<3 { XCTAssertEqual(Self.count("step.py\" new-\(number))", text), 1, "\(turn): new-\(number)") } }
                for _ in 0..<500 where rig.queue.sync(execute: { rig.redraws.isRunning("s") }) { try await Task.sleep(for: .milliseconds(10)) }
                text = rig.queue.sync { rig.redraws.keptScreen("s") }.map(Self.text) ?? ""
            }
        }
    }
    /// An ordinary new size asks for nothing more, also while the program goes on printing.
    func testNothingIsAskedTwiceWhenTheDrawingsFit() async {
        let talk = (0..<12).map { Self.step("mid-\($0)") }
        for next in [nil, talk + [Self.told("new-0")]] {
            let rig = Rig(talk, cols: 160, between: next)
            _ = await rig.size(90, 30, from: .init(cols: 160, rows: 40))
            XCTAssertEqual(rig.queue.sync { rig.sizes }, ["90x1000", "90x30"])
        }
    }

    // MARK: Rows that read alike

    /// A narrow pane cuts the row, the conversation becomes shorter, and one with the same words is said again: wide again both stand.
    func testAnOlderRowWithTheSameWordsStaysAfterAShortening() {
        let row = Said.edge("Wrote the long report about shop-alpha"), words = "Wrote the long report about shop-alpha"
        for rows in [9, 24, 40] {
            let before = [Self.told("one-0"), row, Self.told("two-0")], after = [.note, Self.told("three-0"), row, Self.told("four-0")]
            var kept = size(Self.screen(before, 120), 29, rows, before)
            kept.add(Self.more(after, 29))
            kept = size(kept, 82, rows, after); kept = size(kept, 120, 40, after)
            XCTAssertEqual(Self.count(words, Self.text(kept)), 2, "\(rows) rows")
        }
    }
    /// Many such rows, some of them said while the pane was narrow already: each stands once when it is wide again.
    func testRowsThatReadAlikeWhenNarrowStandOnceWhenWide() {
        func row(_ number: Int) -> Said { .edge("Wrote the long report about item-\(number))") }
        let first = (0..<6).flatMap { [row($0), Self.told("first-\($0)")] }, then = (6..<9).flatMap { [row($0), Self.told("then-\($0)")] }
        for rows in [9, 24] {
            var kept = size(Self.screen(first, 120), 29, rows, first)
            kept.add(Self.more(then, 29))
            for cols in [37, 120, 29, 120] { kept = size(kept, cols, rows, first + then) }
            let text = Self.text(kept)
            for number in 0..<9 { XCTAssertEqual(Self.count("about item-\(number))", text), 1, "\(rows) rows: \(number)") }
            XCTAssertEqual(Self.count("…⏺", text), 0, "no cut one is left")
        }
    }
    /// "item-10)" is not "item-1…": the number is behind the edge, and the conversation is shorter when the pane is wide again.
    func testTheEndOfARowThatWasCutIsNotLost() {
        let rows = (10..<14).map { Said.edge("Wrote the long report about item-\($0))") }
        var kept = size(Self.screen([Self.told("one-0")] + rows, 120), 37, 24, [Self.told("one-0")] + rows)
        kept = size(kept, 120, 40, [.note, Self.told("two-0")])
        for number in 10..<14 { XCTAssertGreaterThan(Self.count("about item-\(number))", Self.text(kept)), 0, "\(number)") }
    }
    /// Sentences that differ in a number only: the older one keeps all of its rows, those it shares with the newer one too.
    func testAParagraphKeepsTheRowsItSharesWithAnotherOne() {
        let old = (10..<16).map { Self.told("number-\($0)") }, new = (20..<23).map { Self.told("number-\($0)") }
        for (from, to) in [(37, 48), (120, 29), (29, 120), (48, 82)] {
            var kept = Self.screen(old, from)
            kept.add(Self.more([.note] + new, from))
            kept = size(kept, to, 24, [.note] + new); kept = size(kept, 120, 40, [.note] + new)
            let text = Self.text(kept)
            for number in Array(10..<16) + Array(20..<23) {
                XCTAssertEqual(Self.count("Sentence number-\(number)) says what was found in this step and what is done about it, long enough to be cut.", text), 1, "\(from) to \(to): \(number)")
            }
        }
    }

    /// Names that share most of their letters, and the number too: the older ones, that the drawing does not have, stay (from the
    /// Windows engine's test, which lost "before-partial-0" beside "after-partial-0").
    func testStepsWithSimilarNamesAreNotTakenForEachOther() {
        let names: [([String], [String])] = [
            ((0..<4).map { "before-partial-\($0))" }, (0..<3).map { "after-partial-\($0))" }),
            (["step-1)", "step-2)"], ["step-10)", "step-21)", "step-12)"]), (["step-10)", "step-11)"], ["step-1)", "step-0)"]),
            (["Sources/file2.swift)", "Sources/file3.swift)"], ["Sources/file12.swift)", "Sources/file13.swift)"]), (["Sources/file12.swift)"], ["Sources/file2.swift)", "Sources/file1.swift)"]),
            (["3 of 10)", "4 of 10)"], ["13 of 10)", "14 of 10)"]), (["13 of 10)"], ["3 of 10)", "1 of 10)"]),
        ]
        let kinds: [(String) -> Said] = [
            { .tool("S=/private/tmp/work/a-folder/scratchpad; python3 -I \"$S/step.py\" \($0)", "(No output)") }, { .say("Looked at \($0)") },
            { .say("Sentence \($0) says what was found in this step and what is done about it, long enough to be cut.") },
        ]
        for (at, name) in names.enumerated() { for (kind, make) in kinds.enumerated() { for (from, to) in [(160, 120), (120, 120), (120, 37), (37, 120), (48, 64)] { for noted in [true, false] {
            let old = name.0.map(make), new = name.1.map(make)
            var kept = Self.screen(old, from)
            if noted { kept.add(Self.more([.note] + new, from)) }
            kept = size(kept, to, 40, [.note] + new); kept = size(kept, 160, 24, [.note] + new)
            let text = Self.text(kept)
            for one in name.0 + name.1 {
                let words: String = switch make(one) { case .tool(let title, _): "step.py\" " + title.components(separatedBy: "step.py\" ")[1]; case .say(let said): "⏺ " + said; default: "" }
                XCTAssertGreaterThanOrEqual(Self.count(words, text), 1, "\(at), kind \(kind), \(from) to \(to), noted \(noted): \(one) is lost")
                XCTAssertLessThanOrEqual(Self.count(words, text), 1, "\(at), kind \(kind), \(from) to \(to), noted \(noted): \(one) twice")
            }
        } } } }
    }

    // MARK: What a shortening leaves

    /// The session's own first rows are cut in a narrow pane; they stand once at every width, however often it became shorter.
    func testTheFirstRowsStandOnceAfterShorteningsAtAnotherWidth() {
        var kept = Self.screen([Self.told("one-0"), Self.step("one-1")], 120), talk: [Said] = []
        for (turn, cols) in [37, 82, 29, 120].enumerated() {
            talk = [.note, Self.told("turn-\(turn)")]
            kept.add(Self.more(talk, kept.cols))
            kept = size(kept, cols, 24, talk)
            XCTAssertEqual(Self.count("Claude Code v", Self.text(kept)), 1, "\(cols) columns, turn \(turn)")
        }
        for turn in 0..<4 { XCTAssertEqual(Self.count("Sentence turn-\(turn))", Self.text(kept)), 1, "\(turn)") }
    }
    /// Claude Code keeps its last messages when it makes its conversation shorter, and draws them behind the note (its own records of
    /// December 2026 name them). On the old screen they stand before it.
    func testMessagesThatAShorteningKeepsStandOnce() {
        let old = (0..<8).map { Self.step("old-\($0)") }, last = [Self.told("last-0"), Self.step("last-1"), .edge("Wrote the long report about item-7)")], new = [Self.told("new-0")]
        for (from, cols) in [(120, 120), (120, 60), (120, 29), (48, 120)] {
            var kept = Self.screen(old + last, from)
            kept.add(Self.more([.note], from)); kept.add(Self.more(new, from))
            for next in [cols, 120] { kept = size(kept, next, 24, [.note] + last + new) }
            let text = Self.text(kept), here = "\(from) to \(cols)"
            for words in ["Sentence last-0)", "step.py\" last-1)", "result of last-1)", "about item-7)", "Sentence new-0)", "Claude Code v", "Conversation compacted"] { XCTAssertEqual(Self.count(words, text), 1, "\(here): \(words)") }
            for number in 0..<8 { XCTAssertEqual(Self.count("step.py\" old-\(number))", text), 1, "\(here): \(number)") }
        }
    }
    /// Said twice before the shortening and once after it: only the ones the program kept are moved.
    func testWhatWasReallySaidTwiceStaysAfterAShortening() {
        let again = Self.told("again-0"), old = [again, Self.step("old-0"), again, Self.step("old-1")]
        var kept = Self.screen(old, 120)
        kept.add(Self.more([.note], 120))
        kept = size(kept, 60, 24, [.note, Self.step("old-1")]); kept = size(kept, 120, 40, [.note, Self.step("old-1")])
        XCTAssertEqual(Self.count("Sentence again-0)", Self.text(kept)), 2)
        XCTAssertEqual(Self.count("result of old-1)", Self.text(kept)), 1)
    }

    /// This Mac's own terminal holds more than the saved screen in a very long session, and writes its older rows above it: only those,
    /// not the rows it had twice while it was narrow.
    func testALongTerminalAddsNoCopiesAboveTheSavedScreen() {
        func row(_ number: Int) -> Said { .edge("Wrote the long report about item-\(number))") }
        let long = (0..<1_050).map { Self.step("run-\($0)") }, last = (0..<4).flatMap { [Self.told("last-\($0)"), row($0)] }, new = (4..<8).flatMap { [row($0), Self.told("new-\($0)")] }
        var kept = Self.screen(long + last, 120)
        let viewer = BackendTerminalProbe(cols: 120, rows: 40, scrollback: 20_000); viewer.feed(kept.screen)
        func give(_ cols: Int, _ talk: [Said]) {
            kept = size(kept, cols, 40, talk)
            let screen = kept.render(), older = BackendTerminalRedraw.older(in: viewer.terminal, than: screen, cols: cols, rows: 40)
            viewer.feed(BackendTerminalRedraw.clear); viewer.resize(cols: cols, rows: 40); viewer.feed(BackendTerminalRedraw.text(of: screen, under: older, rows: 40))
        }
        for text in [Self.more([.note], 120), Self.more(new, 120)] { kept.add(text); viewer.feed(text) }
        for cols in [37, 120] { give(cols, [.note] + last.suffix(2) + new) }
        // Shorter once more, first seen in the narrow pane.
        let then = [Self.told("then-0"), row(8)]
        kept.add(Self.more([.note] + then, 120)); viewer.feed(Self.more([.note] + then, 120))
        for cols in [37, 65, 37, 120] { give(cols, [.note] + then) }
        let text = viewer.history.joined().filter { $0 != " " }
        for number in stride(from: 0, to: 1_050, by: 7) { XCTAssertEqual(Self.count("step.py\" run-\(number))", text), 1, "\(number)") }
        for number in 0..<4 { XCTAssertEqual(Self.count("about item-\(number))", text), 1, "\(number)"); XCTAssertEqual(Self.count("Sentence last-\(number))", text), 1, "\(number)") }
        for number in 4..<8 { XCTAssertEqual(Self.count("about item-\(number))", text), 1, "\(number)"); XCTAssertEqual(Self.count("Sentence new-\(number))", text), 1, "\(number)") }
        XCTAssertEqual(Self.count("about item-8)", text), 1); XCTAssertEqual(Self.count("Sentence then-0)", text), 1)
        XCTAssertLessThanOrEqual(Self.count("Claude Code v", text), 2, "where the session began, and where its conversation begins now")
        XCTAssertGreaterThan(viewer.history.count, 4_100)
    }

    // MARK: Nothing here may stop the app

    /// A row that fills a narrow pane exactly two or three times, and another one that begins with all of it: both are found at the same
    /// place of the old text, which was one key twice in a dictionary and ended the whole app.
    func testARowOfExactlyTwoOrThreePanesAndOneThatBeginsWithIt() {
        for (cols, panes) in [(29, 2), (29, 3), (37, 2), (37, 3)] {
            let whole = String(("Wrote the long report about the lamps by the path and the rain that came down on them all night " + String(repeating: "x", count: 40)).prefix(cols * panes - 2))
            let short = Said.edge(whole), long = Said.edge(whole + " and more of it")
            for talk in [[short, Self.told("one-0"), long], [long, Self.told("one-0"), short], [short, long, short, Self.told("one-0"), long]] {
                var kept = Self.screen(talk, 160)
                for next in [cols, 160, cols, cols + 8, 160] { kept = size(kept, next, 24, talk) }
                let text = Self.text(kept)
                XCTAssertGreaterThanOrEqual(Self.count(whole, text), talk.count(where: { $0 != Self.told("one-0") }), "\(cols) times \(panes): every row is there")
                XCTAssertGreaterThanOrEqual(Self.count("and more of it", text), talk.count(where: { $0 == long }))
                XCTAssertEqual(Self.count("Sentence one-0)", text), 1)
            }
        }
    }
    /// His own status line under the text box can read like the session's first row.
    func testAStatusLineThatReadsLikeTheFirstRow() {
        let talk = [Self.told("one-0"), Self.told("one-1")], line = "⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"
        func own(_ text: String) -> String { text.replacingOccurrences(of: line, with: "Claude Code v2.1.355") }
        for later in [talk, [.note, talk[1]]] {
            let flow = BackendTerminalRedrawFlow(base: .init(cols: 120, rows: 40, screen: own(Self.screen(talk, 120).screen)), current: nil, modes: .init(), cols: 100, rows: 40, tall: 1_000)
            _ = flow.begin()
            _ = flow.received(own(Self.drawing(talk, 100, 1_000))); _ = flow.received(own(Self.drawing(later, 100, 40)))
            let made = flow.compose()()
            let text = Self.text(.init(cols: 100, rows: 40, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true)))
            for number in 0..<2 { XCTAssertEqual(Self.count("Sentence one-\(number))", text), 1) }
        }
    }

    // MARK: Many conversations

    /// Random ones with narrow and wide panes, shortenings and new text: at the end every message stands once.
    func testRandomTripsNeitherDoubleNorLoseAMessage() {
        struct Dice: RandomNumberGenerator {
            var state: UInt64
            mutating func next() -> UInt64 {
                state &+= 0x9E37_79B9_7F4A_7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                return z ^ (z >> 31)
            }
        }
        for seed in 0..<40 {
            var dice = Dice(state: UInt64(seed + 1) &* 0xD6E8_FEB8_6659_FD93), number = 0, all: [Said] = []
            func said(_ count: Int) -> [Said] {
                let new = (0..<count).map { _ -> Said in number += 1; return Bool.random(using: &dice) ? Self.told("number-\(number)") : Self.step("run-\(number)") }
                all += new
                return new
            }
            var talk = said(Int.random(in: 4...12, using: &dice)), kept = Self.screen(talk, 120)
            for _ in 0..<4 {
                if Int.random(in: 0..<3, using: &dice) == 0 {
                    talk = [.note] + talk.filter { $0 != .note }.suffix(Int.random(in: 0...2, using: &dice)); kept.add(Self.more([.note], kept.cols))
                }
                let new = said(Int.random(in: 1...3, using: &dice))
                talk += new; kept.add(Self.more(new, kept.cols))
                kept = size(kept, [29, 37, 48, 64, 82].randomElement(using: &dice)!, [9, 14, 24, 40].randomElement(using: &dice)!, talk)
            }
            let text = Self.text(size(kept, 120, 40, talk))
            for one in all { switch one {
            case .say(let words): XCTAssertEqual(Self.count(words, text), 1, "run \(seed): \(words.prefix(24))")
            case .tool(let title, let out): XCTAssertEqual(Self.count("Bash(\(title))", text), 1, "run \(seed): \(title.suffix(8))"); XCTAssertEqual(Self.count(out, text), 1, "run \(seed): \(out)")
            case .edge, .note: break
            } }
            XCTAssertEqual(Self.count("Claude Code v", text), 1, "run \(seed)")
        }
    }
}
