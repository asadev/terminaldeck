import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 24 Dec (Asad: "Everything is drawing differently when the size is when I open something in left or right ... And
/// when I close it, in any situation, it's not perfect"): a Claude Code session whose terminal gets narrower and wide
/// again shows its conversation once, clean, at every width, on this Mac and in the saved screen a phone is sent.
final class TerminalRedrawTests: XCTestCase {
    private var segments: [(cols: Int, rows: Int, text: String)] { TerminalRedrawFixture.segments }

    /// A session host with a program in it: `draws` is what the program prints for a size.
    private final class Rig: @unchecked Sendable {
        let queue = DispatchQueue(label: "redraw-test")
        var redraws: BackendTerminalRedraws!
        var saved: String?
        let draws: @Sendable (_ cols: Int, _ rows: Int) -> [String]
        private(set) var sizes: [String] = [], toMac: [String] = [], screens = 0, typed: [UInt8] = [], log: [String] = []
        private var sequence: UInt64 = 0
        /// Milliseconds the program needs before it looks at its size and draws for it; nil: it never does.
        var needs: Int?
        private var size = (cols: 0, rows: 0), busy = false
        /// On the queue: a call that fails for this size (POSIX 60), and what the program is made to have instead.
        var fails: (_ rows: Int) -> Bool = { _ in false }
        var has: BackendTerminalSize?
        private(set) var refused = 0
        /// Milliseconds its saved screen takes to come.
        var slow: UInt32 = 0

        init(saved: String?, needs: Int? = 0, times: BackendTerminalRedrawFlow.Times = .init(), draws: @escaping @Sendable (Int, Int) -> [String]) {
            self.saved = saved; self.draws = draws; self.needs = needs
            redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { [self] _ in usleep(slow * 1_000); return queue.sync { self.saved.map { (sequence, $0) } } },
                resize: { [self] _, cols, rows in
                    try queue.sync {
                        if fails(rows) { refused += 1; throw BackendHOSTFailure.io(60) }
                        sizes.append("\(cols)x\(rows)"); has = .init(cols: cols, rows: rows)
                    }
                    queue.sync { if needs == 0 { queue.async { for piece in self.draws(cols, rows) { self.prints(piece) } } } else { slowly(cols, rows) } }
                },
                answer: { [self] _, bytes in queue.async { self.typed += bytes } },
                forward: { [self] event, _ in if case .data(_, let text) = event { toMac.append(text) } },
                publish: { [self] _, text, screen in toMac.append(text); if screen != nil { screens += 1 } },
                log: { [self] in log.append($0) },
                actual: { [self] _ in queue.sync { has } }), times: times) // held on purpose: a late check can come after the test
        }
        /// As a busy program does: it hears that its size changed, and draws later for the size it has then.
        private func slowly(_ cols: Int, _ rows: Int) {
            guard size != (cols, rows) else { return }
            size = (cols, rows)
            guard let needs, !busy else { return }
            busy = true
            queue.asyncAfter(deadline: .now() + .milliseconds(needs)) { [self] in
                busy = false
                for piece in draws(size.cols, size.rows) { prints(piece) }
            }
        }
        /// Waits until nothing is on its way any more.
        func settled(_ seconds: Double = 20) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if queue.sync(execute: { !redraws.isRunning("s") }) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        /// On the queue.
        func prints(_ text: String) {
            sequence += 1
            if !redraws.absorb(.data(id: "s", text: text), sequence: sequence) { toMac.append(text) }
        }
        func resize(_ cols: Int, _ rows: Int, from: BackendTerminalSize? = nil) { queue.sync { redraws.begin("s", cols: cols, rows: rows, from: from) } }
        func done() async -> Bool { await redraws.finished("s") }
        func kept() -> [String]? {
            queue.sync { redraws.keptScreen("s") }.map { let probe = BackendTerminalProbe(cols: $0.cols, rows: $0.rows, scrollback: 10_000); probe.feed($0.render()); return TerminalRedrawTests.text(probe) }
        }
        /// This Mac's terminal: every size mark is taken, everything else is written.
        func mac(cols: Int, rows: Int, showing: String) -> BackendTerminalProbe {
            let probe = BackendTerminalProbe(cols: cols, rows: rows, scrollback: 10_000); probe.feed(showing)
            for text in queue.sync(execute: { toMac }) {
                if let mark = BackendTerminalRedraw.readMark(text) {
                    if mark.screen { probe.feed(BackendTerminalRedraw.clear) }
                    probe.resize(cols: mark.cols, rows: mark.rows); probe.feed(mark.rest)
                } else { probe.feed(text) }
            }
            return probe
        }
    }
    /// The whole history and screen, without the blank rows at the end.
    static func text(_ probe: BackendTerminalProbe) -> [String] {
        var rows = probe.history; while rows.last?.isEmpty == true { rows.removeLast() }; return rows
    }
    private static func count(_ words: String, in rows: [String]) -> Int { rows.filter { $0.contains(words) }.count }

    /// `marks`: false is what Claude Code sends when no terminal told it a name at its start.
    private func recorded(pieces: Int = .max, marks: Bool = true) -> @Sendable (Int, Int) -> [String] {
        let segments = segments
        return { cols, rows in
            guard var drawn = segments.dropFirst().first(where: { $0.cols == cols && $0.rows == rows })?.text else { return [] }
            if !marks { for mark in ["\u{1b}[?2026h", "\u{1b}[?2026l", "\u{1b}[16t", "\u{1b}[c"] { drawn = drawn.replacingOccurrences(of: mark, with: "") } }
            guard pieces < drawn.count else { return [drawn] }
            var rest = Substring(drawn), out: [String] = []
            while !rest.isEmpty { out.append(String(rest.prefix(pieces))); rest = rest.dropFirst(pieces) }
            return out
        }
    }

    // MARK: Clean both ways

    func testNarrowAndWideAgainShowsTheSameLinesOnce() async throws {
        let first = segments[0]
        for (marks, pieces) in [(true, Int.max), (true, 700), (true, 3), (false, .max), (false, 700), (false, 3)] { // however the output is cut into chunks
            let before = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); before.feed(first.text)
            let wide = Self.text(before)
            let rig = Rig(saved: first.text, draws: recorded(pieces: pieces, marks: marks))
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let narrowed = await rig.done(); XCTAssertTrue(narrowed)
            let narrow = Self.text(rig.mac(cols: 100, rows: 30, showing: first.text))
            for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: narrow), 1, words + "\n" + narrow.joined(separator: "\n")) }
            XCTAssertEqual(Self.count("Front page", in: narrow), 2, "two answers, two tables")
            XCTAssertEqual(narrow, rig.kept(), "the saved screen the phones are sent is the same")

            rig.resize(100, 30)
            let widened = await rig.done(); XCTAssertTrue(widened)
            XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: first.text)), wide, "wide again: every line as it was")
            XCTAssertEqual(rig.kept(), wide)
            XCTAssertEqual(rig.sizes, ["70x1000", "70x30", "100x1000", "100x30"])
            XCTAssertEqual(rig.screens, 2, "the other viewers: one saved screen per change")
            XCTAssertEqual(rig.log, [], "nobody waited")
        }
    }

    /// The first size after a session started or was brought back: nothing is known of the size it had, and its page is
    /// wider or narrower than its start. Each text stands once before any panel is touched.
    func testTheFirstSizeAfterAStartIsCleanToo() async {
        let clean = Rig(saved: segments[0].text, draws: recorded())
        clean.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await clean.done()
        let started = clean.queue.sync { clean.redraws.keptScreen("s")!.render() } // as it stands at 70 columns
        for marks in [true, false] {
            for (saved, cols) in [(started, 100), (segments[0].text, 70), (started, 70)] {
                let rig = Rig(saved: saved, draws: recorded(pieces: 700, marks: marks))
                for next in [cols, cols == 70 ? 100 : 70, cols] {
                    rig.resize(next, 30)
                    let done = await rig.done(); XCTAssertTrue(done)
                    for rows in [Self.text(rig.mac(cols: 100, rows: 30, showing: "")), rig.kept() ?? []] {
                        for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: rows), 1, "\(cols), \(next), marks \(marks): \(words)") }
                    }
                }
            }
        }
    }

    /// A session that already has copies in it, from the app before this one, is cleaned at its next size; text the
    /// drawing does not have stays.
    func testCopiesFromBeforeAreTakenAway() async {
        let probe = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000)
        probe.feed(segments[0].text); probe.resize(cols: 70, rows: 30)
        probe.feed(segments[1].text + segments[2].text) // 0.23.7.18: the drawing for the tall screen came out as it was
        probe.resize(cols: 100, rows: 30); probe.feed(segments[3].text + segments[4].text)
        let copies = Self.text(probe); XCTAssertEqual(Self.count("first question", in: copies), 3)
        let rig = Rig(saved: copies.joined(separator: "\r\n"), draws: recorded(marks: false))
        rig.resize(70, 30); _ = await rig.done()
        for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: rig.kept() ?? []), 1, words) }

        let once = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); once.feed(segments[0].text)
        let now = Self.text(once), earlier = (0..<60).map { "earlier answer number \($0), long gone" }
        let shorter = Rig(saved: ([now[0]] + earlier + now).joined(separator: "\r\n"), draws: recorded(marks: false))
        shorter.resize(70, 30); _ = await shorter.done()
        XCTAssertEqual(Self.count("long gone", in: shorter.kept() ?? []), 60)
        XCTAssertEqual(Self.count("second question", in: shorter.kept() ?? []), 1)
    }

    /// What it replaces: the program's own redraw in a terminal that re-wrapped its text leaves the old copy above.
    func testWithoutItTheOldCopyStays() {
        let probe = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000)
        probe.feed(segments[0].text); probe.resize(cols: 70, rows: 30); probe.feed(segments[2].text)
        XCTAssertGreaterThan(Self.text(probe).count, 72)
    }

    // MARK: A program that answers late (24 Dec, evening)

    /// A tenth of the real times, so 10, 150, 400 and 1,200 ms stand for 0.1, 1.5, 4 and 12 s.
    private static let quick = BackendTerminalRedrawFlow.Times(hold: 100, tall: 2_000, real: 2_000, quiet: 15, long: 100, turn: 400, again: [300, 600])

    /// At no moment does anyone see a second copy.
    private func assertNeverTwice(_ rig: Rig, _ showing: String, _ what: String, line: UInt = #line) {
        let probe = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); probe.feed(showing)
        for text in rig.queue.sync(execute: { rig.toMac }) {
            if let mark = BackendTerminalRedraw.readMark(text) {
                if mark.screen { probe.feed(BackendTerminalRedraw.clear) }
                probe.resize(cols: mark.cols, rows: mark.rows); probe.feed(mark.rest)
            } else { probe.feed(text) }
            let rows = Self.text(probe)
            for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: rows), 1, what + ": " + words, line: line) }
        }
    }

    func testASlowProgramIsShownAtOnceAndMadeGoodByItself() async {
        let first = segments[0].text
        let clean = Rig(saved: first, draws: recorded())
        clean.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await clean.done()
        let narrow = Self.text(clean.mac(cols: 100, rows: 30, showing: first))
        for marks in [true, false] {
            for needs in [10, 150, 400, 1_200] {
                let what = "\(needs) ms, marks \(marks)"
                let rig = Rig(saved: first, needs: needs, times: Self.quick, draws: recorded(pieces: 700, marks: marks))
                rig.resize(70, 30, from: .init(cols: 100, rows: 30))
                let shown = await rig.done(); XCTAssertTrue(shown, what)
                if needs >= 400 {
                    XCTAssertTrue(rig.queue.sync { rig.redraws.isRunning("s") }, what + ": shown before the program answered")
                    XCTAssertEqual(rig.queue.sync { rig.toMac.compactMap(BackendTerminalRedraw.readMark).last?.cols }, 70, what)
                    // Typing shows meanwhile.
                    rig.queue.sync { rig.prints("typed"); XCTAssertEqual(rig.toMac.last, "typed", what) }
                }
                let settled = await rig.settled(); XCTAssertTrue(settled, what)
                assertNeverTwice(rig, first, what)
                XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: first)), narrow, what)
                XCTAssertEqual(rig.kept(), narrow, what + ": the phones too")
                XCTAssertEqual(rig.sizes, ["70x1000", "70x30"], what)
                XCTAssertFalse(rig.queue.sync { rig.redraws.isOwed("s") }, what)
                if needs >= 400 {
                    XCTAssertEqual(rig.screens, 2, what)
                    XCTAssertEqual(rig.log.count, 2, what)
                    XCTAssertTrue(rig.log.first?.hasPrefix("terminal redraw: 70x30 not drawn after ") == true, what)
                    XCTAssertTrue(rig.log.last?.hasPrefix("terminal redraw: 70x30 made good after ") == true, what)
                }
            }
        }
    }

    /// Open, close and open again while the answer to the first is still on its way.
    func testOpenCloseOpenWhileTheAnswerIsOnItsWay() async {
        let first = segments[0].text
        for (marks, needs) in [(true, 150), (false, 150), (true, 400), (false, 400)] {
            let what = "\(needs) ms, marks \(marks)"
            let rig = Rig(saved: first, needs: needs, times: Self.quick, draws: recorded(pieces: 700, marks: marks))
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            for cols in [100, 70, 100] {
                try? await Task.sleep(for: .milliseconds(130))
                rig.resize(cols, 30)
                rig.queue.sync { rig.prints("") }
            }
            let settled = await rig.settled(); XCTAssertTrue(settled, what)
            assertNeverTwice(rig, first, what)
            let before = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); before.feed(first)
            XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: first)), Self.text(before), what)
            XCTAssertEqual(rig.kept(), Self.text(before), what)
            XCTAssertEqual(rig.sizes.last, "100x30", what)
        }
    }

    /// Only the height changes again while the drawing for the tall screen is on its way: that drawing is for this size
    /// too. The same tall size again would change nothing for the program, which then draws nothing.
    func testAnotherHeightWhileTheTallDrawingIsOnItsWay() async {
        let first = segments[0].text
        let clean = Rig(saved: first, draws: recorded())
        clean.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await clean.done()
        for marks in [true, false] {
            let rig = Rig(saved: first, needs: 150, times: Self.quick, draws: recorded(pieces: 700, marks: marks))
            rig.resize(70, 20, from: .init(cols: 100, rows: 30))
            try? await Task.sleep(for: .milliseconds(50))
            rig.resize(70, 30)
            let settled = await rig.settled(); XCTAssertTrue(settled)
            XCTAssertEqual(rig.sizes, ["70x1000", "70x30"], "marks \(marks)")
            XCTAssertEqual(rig.kept(), clean.kept(), "marks \(marks)")
        }
    }

    /// So late that everything had given up: the copy its drawing leaves is taken away by the next try.
    func testAnAnswerAfterEverythingGaveUpIsMadeGoodToo() async {
        let first = segments[0].text
        var times = Self.quick; times.tall = 200; times.real = 200
        let rig = Rig(saved: first, needs: 700, times: times, draws: recorded(pieces: 700, marks: false))
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        _ = await rig.settled()
        XCTAssertTrue(rig.queue.sync { rig.redraws.isOwed("s") })
        rig.queue.sync { rig.needs = 20 }
        let end = Date().addingTimeInterval(10)
        while Date() < end, rig.queue.sync(execute: { rig.redraws.isOwed("s") }) { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(rig.queue.sync { rig.redraws.isOwed("s") })
        let rows = Self.text(rig.mac(cols: 100, rows: 30, showing: first))
        for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: rows), 1, words) }
        XCTAssertEqual(rows, rig.kept())
        XCTAssertTrue(rig.log.last?.contains("made good") == true)
    }

    /// 26 Dec (his log after each app start: "drawn too late after 20154 ms", "made good after 25252 ms"): the first tall
    /// size goes unanswered, everything after it is answered at once. The real times: clean after about 3 s, not 25.
    func testAnUnansweredFirstTallSizeIsGivenAgainSoon() async {
        XCTAssertLessThanOrEqual(BackendTerminalRedrawFlow.Times().nudge, 3_000)
        let first = segments[0].text, narrow = await narrowed(first)
        for marks in [true, false] {
            let answers = recorded(marks: marks)
            let rig = Rig(saved: first, times: Self.nudged) { cols, rows in rows == 1_000 ? [] : answers(cols, rows == 999 ? 1_000 : rows) }
            let start = Date()
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let settled = await rig.settled(); XCTAssertTrue(settled)
            XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "a tenth of the real times; it was 2.5")
            XCTAssertFalse(rig.queue.sync { rig.redraws.isOwed("s") }, "nothing is asked again later")
            XCTAssertEqual(rig.sizes, ["70x1000", "70x999", "70x30"])
            assertNeverTwice(rig, first, "marks \(marks)")
            XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: first)), narrow)
            XCTAssertEqual(rig.kept(), narrow)
        }
    }
    /// A tenth of the real times.
    private static let nudged = BackendTerminalRedrawFlow.Times(hold: 100, tall: 2_000, real: 1_000, nudge: 300, quiet: 15, long: 100, turn: 400, again: [500, 3_000, 12_000])
    private func narrowed(_ first: String) async -> [String] {
        let clean = Rig(saved: first, draws: recorded())
        clean.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await clean.done()
        return Self.text(clean.mac(cols: 100, rows: 30, showing: first))
    }
    /// A program that needs 4 or 12 s keeps all its time: the second tall size disturbs nothing.
    func testAProgramSlowerThanTheSecondTallSizeEndsCleanToo() async {
        let first = segments[0].text, narrow = await narrowed(first)
        for (marks, needs) in [(true, 290), (false, 310), (true, 400), (false, 400), (true, 1_200), (false, 1_200)] {
            let what = "\(needs) ms, marks \(marks)", answers = recorded(pieces: 700, marks: marks)
            let rig = Rig(saved: first, needs: needs, times: Self.nudged) { cols, rows in answers(cols, rows == 999 ? 1_000 : rows) }
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let settled = await rig.settled(); XCTAssertTrue(settled, what)
            assertNeverTwice(rig, first, what)
            XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: first)), narrow, what)
            XCTAssertEqual(rig.kept(), narrow, what)
            XCTAssertFalse(rig.queue.sync { rig.redraws.isOwed("s") }, what)
        }
    }

    /// One that never answers: its text once, what it prints shows, and it is not asked again and again.
    func testAProgramThatNeverAnswersIsNotAskedForEver() async {
        let first = segments[0].text
        var times = Self.quick; times.tall = 200; times.real = 200; times.again = [50, 50]
        let rig = Rig(saved: first, needs: nil, times: times, draws: recorded())
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        let shown = await rig.done(); XCTAssertTrue(shown)
        _ = await rig.settled()
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(rig.sizes, ["70x1000", "70x30"], "silent: it is left alone")
        for number in 0..<60 { rig.queue.sync { rig.prints(number == 0 ? "\r\n\r\n\r\n\r\nBUSY" : ".") }; try? await Task.sleep(for: .milliseconds(50)) }
        _ = await rig.settled()
        XCTAssertLessThanOrEqual(rig.sizes.count, 6, "\(rig.sizes)")
        assertNeverTwice(rig, first, "never")
        XCTAssertEqual(Self.count("BUSY", in: rig.kept() ?? []), 1)
        XCTAssertEqual(rig.log.filter { $0.contains("not drawn") }.count, 1); XCTAssertFalse(rig.log.contains { $0.contains("made good") })
    }

    /// Several sessions are not redrawn at the same moment, and a silent one does not hold up the others.
    func testSessionsAreRedrawnOneAfterAnother() async {
        let first = segments[0].text, draw = recorded(marks: false), queue = DispatchQueue(label: "redraw-line")
        final class Host: @unchecked Sendable { var redraws: BackendTerminalRedraws!; var open: Set<String> = [], most = 0, order: [String] = [] }
        let host = Host()
        host.redraws = BackendTerminalRedraws(queue: queue, actions: .init(
            snapshot: { _ in (0, first) },
            resize: { id, cols, rows in
                queue.async {
                    if rows > 30 { host.open.insert(id); host.order.append(id) } else { host.open.remove(id) }
                    host.most = max(host.most, host.open.subtracting(["silent"]).count)
                    guard id != "silent" else { return }
                    queue.asyncAfter(deadline: .now() + .milliseconds(20)) { for text in draw(cols, rows) { _ = host.redraws.absorb(.data(id: id, text: text), sequence: 1) } }
                }
            }, answer: { _, _ in }, forward: { _, _ in }, publish: { _, _, _ in }), times: Self.quick)
        let ids = ["silent", "a", "b", "c", "d"]
        queue.sync { for id in ids { host.redraws.begin(id, cols: 70, rows: 30, from: .init(cols: 100, rows: 30)) } }
        let end = Date().addingTimeInterval(10)
        while Date() < end, queue.sync(execute: { ids.dropFirst().contains { host.redraws.isRunning($0) } }) { try? await Task.sleep(for: .milliseconds(10)) }
        queue.sync {
            XCTAssertEqual(host.most, 1)
            XCTAssertEqual(Set(host.order), Set(ids))
            for id in ids.dropFirst() { XCTAssertFalse(host.redraws.isRunning(id)); XCTAssertFalse(host.redraws.isOwed(id)) }
        }
        while queue.sync(execute: { host.redraws.isRunning("silent") }) { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Unmarked output that is no drawing goes out as it came, and a drawing comes out whole however it is cut.
    func testADrawingIsToldFromOtherOutput() {
        let drawn = recorded(marks: false)(70, 1_000)[0]
        for size in [1, 2, 7, 4_096, Int.max] {
            var splitter = BackendTerminalRedraw.Splitter(), text = "", drawings: [Int] = []
            var rest = Substring("before\u{1b}[H\u{1b}[3mtop\u{1b}[2K" + drawn + "after")
            while !rest.isEmpty {
                for piece in splitter.feed(String(rest.prefix(size))) { if case .text(let words) = piece { text += words } else if case .drawing(_, let clears) = piece { drawings.append(clears) } }
                rest = rest.dropFirst(size)
            }
            text += splitter.rest()
            XCTAssertEqual(drawings, [1_000], "\(size)"); XCTAssertTrue(text.hasPrefix("before\u{1b}[H\u{1b}[3mtop\u{1b}[2K"), "\(size)"); XCTAssertTrue(text.hasSuffix("after"), "\(size)")
        }
    }

    // MARK: A size that got lost (24 Dec, 20:12: 65 columns in a room for 147)

    private static let hurry = { () -> BackendTerminalRedrawFlow.Times in var times = quick; times.lost = [40, 80, 120, 160, 200]; times.late = [300, 700]; return times }()
    private func until(_ seconds: Double = 10, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if done() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }
    private func assertOnce(_ rig: Rig, _ cols: Int, line: UInt = #line) {
        XCTAssertEqual(rig.queue.sync { rig.has }, .init(cols: cols, rows: 30), line: line)
        XCTAssertEqual(rig.queue.sync { rig.redraws.keptScreen("s")?.cols }, cols, line: line)
        for rows in [Self.text(rig.mac(cols: 100, rows: 30, showing: segments[0].text)), rig.kept() ?? []] {
            for words in ["first question", "second question", "Claude Code v"] { XCTAssertEqual(Self.count(words, in: rows), 1, words, line: line) }
        }
    }

    func testASizeThatCouldNotBeGivenIsGivenAgain() async {
        for onlyReal in [false, true] { // every call, or only the one for the real size: then the program is left on the tall one
            let rig = Rig(saved: segments[0].text, times: Self.hurry, draws: recorded(marks: false))
            var left = onlyReal ? 2 : 4
            rig.queue.sync { rig.fails = { rows in guard left > 0, !onlyReal || rows == 30 else { return false }; left -= 1; return true } }
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let good = await until { rig.queue.sync { rig.refused > 0 && !rig.redraws.isLost("s") && !rig.redraws.isRunning("s") } }
            XCTAssertTrue(good); assertOnce(rig, 70)
            XCTAssertEqual(rig.queue.sync { rig.log.filter { $0.contains("could not be given") } }, ["terminal redraw: 70x30 could not be given (POSIX status 60), tried again in 40 ms", "terminal redraw: 70x30 could not be given (POSIX status 60), tried again in 80 ms"])
        }
    }

    func testALostSizeIsGivenAtOnceWhenItIsLookedAt() async {
        var times = Self.hurry; times.lost = [60_000]
        let rig = Rig(saved: segments[0].text, times: times, draws: recorded())
        rig.queue.sync { rig.fails = { _ in true } }
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        let lost = await until { rig.queue.sync { rig.redraws.isLost("s") } }; XCTAssertTrue(lost)
        XCTAssertNil(rig.queue.sync { rig.has })
        rig.queue.sync { rig.fails = { _ in false }; rig.redraws.looked("s") }
        let good = await until { rig.queue.sync { !rig.redraws.isLost("s") && !rig.redraws.isRunning("s") } }
        XCTAssertTrue(good); assertOnce(rig, 70)
    }

    /// Every call was answered well and the program has another size all the same.
    func testAProgramWithAnotherSizeIsGivenItsOwn() async {
        let rig = Rig(saved: segments[0].text, times: Self.hurry, draws: recorded())
        rig.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await rig.settled()
        rig.queue.sync { rig.has = .init(cols: 65, rows: 38); rig.redraws.looked("s") }
        let good = await until { rig.queue.sync { rig.has?.cols == 70 && rig.has?.rows == 30 && !rig.redraws.isRunning("s") && !rig.redraws.isLost("s") } }
        XCTAssertTrue(good); assertOnce(rig, 70)
        XCTAssertEqual(rig.queue.sync { rig.log.last { $0.contains("given again") } }, "terminal redraw: 70x30 given, the program has 65x38; given again")
        // Not readable: nothing happens.
        let count = rig.queue.sync { rig.has = nil; rig.redraws.looked("s"); return rig.sizes.count }
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(rig.queue.sync { rig.sizes.count }, count)
    }

    /// Something else keeps its hand on the size: it is not fought for ever.
    func testASizeThatNeverHoldsIsLeftAfterAFewTries() async {
        let rig = Rig(saved: segments[0].text, times: Self.hurry, draws: recorded())
        rig.queue.sync { rig.redraws.gave("s", .init(cols: 70, rows: 30), error: nil) }
        final class Hand: @unchecked Sendable { var on = true }
        let hand = Hand(), holder = Task { while hand.on { rig.queue.sync { rig.has = .init(cols: 65, rows: 38) }; try? await Task.sleep(for: .milliseconds(1)) } }
        rig.queue.sync { rig.has = .init(cols: 65, rows: 38); rig.redraws.looked("s") }
        try? await Task.sleep(for: .milliseconds(1_500))
        let tries = rig.queue.sync { rig.sizes.count }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(rig.queue.sync { rig.sizes.count }, tries); XCTAssertLessThanOrEqual(tries, 6)
        XCTAssertFalse(rig.queue.sync { rig.sizes.contains("70x1000") }, "not a program that is redrawn: the size alone")
        hand.on = false; await holder.value
    }

    /// The host carries out a call nobody waited for any more, after the newer size: the newer one stays.
    func testACallCarriedOutLateDoesNotWin() async {
        for late in [BackendTerminalSize(cols: 70, rows: 30), .init(cols: 70, rows: 1_000), .init(cols: 100, rows: 1_000)] {
            let rig = Rig(saved: segments[0].text, times: Self.hurry, draws: recorded())
            rig.queue.sync { rig.fails = { _ in true } }
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let lost = await until { rig.queue.sync { rig.redraws.isLost("s") } }; XCTAssertTrue(lost)
            rig.queue.sync { rig.fails = { _ in false } }
            rig.resize(100, 30); _ = await rig.settled()
            assertOnce(rig, 100)
            rig.queue.sync { rig.has = late }
            let good = await until { rig.queue.sync { rig.has == .init(cols: 100, rows: 30) && !rig.redraws.isRunning("s") } }
            XCTAssertTrue(good, "by itself, nobody looked"); assertOnce(rig, 100)
            XCTAssertTrue(rig.sizes.contains(late.rows == 1_000 && late.cols == 100 ? "100x999" : "100x1000"))
            XCTAssertTrue(rig.log.contains("terminal redraw: 100x30 given, the program has \(late.cols)x\(late.rows); given again"))
        }
    }

    /// Its drawing for a size nobody gave now tells at once, before any clock: the copy is gone again.
    func testADrawingNobodyAskedForIsLookedInto() async {
        var times = Self.hurry; times.late = [60_000]
        let rig = Rig(saved: segments[0].text, times: times, draws: recorded(marks: false))
        rig.resize(100, 30, from: .init(cols: 70, rows: 30)); _ = await rig.settled()
        let late = recorded(marks: false)(70, 1_000)
        rig.queue.sync { rig.has = .init(cols: 70, rows: 1_000); for text in late { rig.prints(text) } }
        let good = await until(2) { rig.queue.sync { rig.has == .init(cols: 100, rows: 30) && !rig.redraws.isRunning("s") && !rig.redraws.isLost("s") } }
        XCTAssertTrue(good); assertOnce(rig, 100)
    }

    /// The call for the new size hangs, with a clean screen kept or without one: after `hold` he sees his text, and what is printed.
    func testAHangingCallDoesNotFreezeTheScreen() async {
        for saved in [segments[0].text, nil] {
            let queue = DispatchQueue(label: "redraw-freeze")
            final class Host: @unchecked Sendable { var redraws: BackendTerminalRedraws!; var out: [String] = [], hangs = true }
            let host = Host()
            host.redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { _ in if saved == nil { usleep(700_000) }; return (0, saved ?? "") },
                resize: { _, _, _ in usleep(700_000); throw BackendHOSTFailure.io(60) },
                answer: { _, _ in }, forward: { event, _ in if case .data(_, let text) = event { host.out.append(text) } },
                publish: { _, text, _ in host.out.append(text) }), times: Self.hurry)
            queue.sync {
                host.redraws.begin("s", cols: 70, rows: 30, from: nil)
                if !host.redraws.absorb(.data(id: "s", text: "typed"), sequence: 1) { host.out.append("typed") }
            }
            try? await Task.sleep(for: .milliseconds(450))
            let out = queue.sync { host.out }
            XCTAssertEqual(out.compactMap(BackendTerminalRedraw.readMark).first?.cols, 70, "saved \(saved != nil)")
            XCTAssertEqual(out.joined().components(separatedBy: "typed").count, 2, "shown once")
            _ = queue.sync { host.redraws.absorb(.removed(id: "s", reason: .stopped), sequence: 2) }
        }
    }

    func testANewerSizeReplacesOneThatWaits() async {
        var times = Self.hurry; times.lost = [300]
        let rig = Rig(saved: segments[0].text, times: times, draws: recorded())
        rig.queue.sync { rig.fails = { _ in true } }
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        let lost = await until { rig.queue.sync { rig.redraws.isLost("s") } }; XCTAssertTrue(lost)
        rig.queue.sync { rig.fails = { _ in false } }
        rig.resize(100, 30); _ = await rig.settled()
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(rig.queue.sync { rig.sizes }, ["100x1000", "100x30"]); assertOnce(rig, 100)
    }

    func testASessionThatEndsIsNotGivenItsSizeAnyMore() async {
        for event in [BackendSessionEvent.exit(id: "s", exitCode: 0), .removed(id: "s", reason: .stopped)] {
            let rig = Rig(saved: segments[0].text, times: Self.hurry, draws: recorded())
            rig.queue.sync { rig.fails = { _ in true } }
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let lost = await until { rig.queue.sync { rig.redraws.isLost("s") && !rig.redraws.isRunning("s") } }; XCTAssertTrue(lost)
            let before = rig.queue.sync { _ = rig.redraws.absorb(event, sequence: 99); return rig.refused }
            try? await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(rig.queue.sync { rig.refused }, before); XCTAssertFalse(rig.queue.sync { rig.redraws.isLost("s") })
        }
    }

    /// The calls for one session hang; the other gets its screen meanwhile, and an old size never lands after a newer one.
    func testAHangingSessionHoldsUpNoOtherAndKeepsItsOrder() async {
        let first = segments[0].text, draw = recorded(marks: false), queue = DispatchQueue(label: "redraw-hang")
        final class Host: @unchecked Sendable { var redraws: BackendTerminalRedraws!; var landed: [String] = [] }
        let host = Host()
        host.redraws = BackendTerminalRedraws(queue: queue, actions: .init(
            snapshot: { id in id == "bare" ? nil : (0, first) },
            resize: { id, cols, rows in
                if id != "good" { usleep(cols == 65 ? 600_000 : 1_000) }
                queue.async {
                    host.landed.append("\(id) \(cols)x\(rows)")
                    if id == "good" { for text in draw(cols, rows) { _ = host.redraws.absorb(.data(id: id, text: text), sequence: 1) } }
                }
            }, answer: { _, _ in }, forward: { _, _ in }, publish: { _, _, _ in }), times: Self.hurry)
        let start = Date()
        queue.sync {
            host.redraws.begin("bare", cols: 65, rows: 38, from: nil) // no saved screen: the size alone, and its run is over at once
            host.redraws.begin("good", cols: 70, rows: 30, from: .init(cols: 100, rows: 30))
        }
        let good = await until { queue.sync { host.redraws.keptScreen("good") != nil && !host.redraws.isRunning("good") } }
        XCTAssertTrue(good); XCTAssertLessThan(Date().timeIntervalSince(start), 0.55)
        queue.sync { host.redraws.begin("bare", cols: 147, rows: 37, from: nil) }
        let both = await until { queue.sync { host.landed.filter { $0.hasPrefix("bare") }.count == 2 } }; XCTAssertTrue(both)
        XCTAssertEqual(queue.sync { host.landed.filter { $0.hasPrefix("bare") } }, ["bare 65x38", "bare 147x37"])
    }

    // MARK: Nothing lost

    func testWhatIsPrintedMeanwhileArrivesOnceAndInOrder() async {
        let drawn = recorded()
        let rig = Rig(saved: segments[0].text, draws: { cols, rows in drawn(cols, rows) + (rows == 30 ? ["\r\nLATE-1 ", "LATE-2 "] : []) })
        rig.queue.sync { rig.redraws.begin("s", cols: 70, rows: 30, from: .init(cols: 100, rows: 30)) }
        _ = await rig.done()
        rig.queue.sync { rig.prints("LATE-3") }
        for rows in [Self.text(rig.mac(cols: 100, rows: 30, showing: segments[0].text)), rig.kept() ?? []] {
            XCTAssertEqual(rows.filter { $0.contains("LATE") }.count, 1); XCTAssertTrue(rows.contains { $0.contains("LATE-1 LATE-2 LATE-3") })
        }
    }

    /// A program that draws nothing for a new size keeps all of its text.
    func testAProgramThatDoesNotDrawKeepsItsText() async {
        let lines = (0..<80).map { "line \($0)" }
        var times = Self.quick; times.tall = 200; times.real = 200
        let rig = Rig(saved: lines.joined(separator: "\r\n"), times: times, draws: { _, rows in rows == 30 ? ["\r\nmore"] : [] })
        rig.resize(60, 30, from: .init(cols: 100, rows: 30))
        _ = await rig.done()
        let settled = await rig.settled(); XCTAssertTrue(settled)
        XCTAssertEqual(Self.text(rig.mac(cols: 100, rows: 30, showing: lines.joined(separator: "\r\n"))), lines + ["more"])
    }

    func testTwoQuickMovesEndWithOneScreenForTheLastSize() async {
        let rig = Rig(saved: segments[0].text, draws: recorded())
        rig.queue.sync {
            rig.redraws.begin("s", cols: 70, rows: 30, from: .init(cols: 100, rows: 30))
            rig.redraws.begin("s", cols: 100, rows: 30, from: nil)
            rig.redraws.begin("s", cols: 70, rows: 30, from: nil)
        }
        let clean = await rig.done(); XCTAssertTrue(clean)
        XCTAssertEqual(rig.sizes, ["70x1000", "70x30"]); XCTAssertEqual(rig.screens, 1)
        XCTAssertEqual(Self.count("first question", in: rig.kept() ?? []), 1)
    }

    /// The program ended in the middle of it: its text and its end both arrive, the end last.
    func testAProgramThatEndsMeanwhile() async {
        let rig = Rig(saved: segments[0].text, draws: { _, _ in [] })
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        let waiting = rig.queue.sync { rig.redraws.absorb(.exit(id: "s", exitCode: 0), sequence: 99) }
        XCTAssertTrue(waiting, "the end waits for the screen")
        _ = await rig.done()
        XCTAssertEqual(Self.count("second question", in: Self.text(rig.mac(cols: 100, rows: 30, showing: segments[0].text))), 1)
    }

    // MARK: Never an empty page (24 Dec: a session opened on the iPhone showed a cursor and one running number)

    /// What the recorded program writes for a size up to where all rows are cleared, and the rows after that.
    private func cut(_ cols: Int, _ rows: Int, marks: Bool) -> (clearing: String, drawing: String) {
        let drawn = recorded(marks: marks)(cols, rows).joined()
        let end = drawn.range(of: "\u{1b}[H", options: .backwards)!.upperBound
        return (String(drawn[..<end]), String(drawn[end...]))
    }
    /// One second of a counter, as it prints it: down from the cursor and back up.
    private static func counter(_ second: Int) -> String { "\u{1b}[2D\u{1b}[11B\r\u{1b}[31C\u{1b}[4A\(second)\u{1b}[4B\r\u{1b}[2C\u{1b}[11A" }
    /// The fewest rows with text this Mac's terminal had at any moment, and those a device that opens it then is sent.
    private func fewestRows(_ rig: Rig, _ cols: Int, _ rows: Int, showing: String, _ what: String = "", line: UInt = #line) {
        let probe = BackendTerminalProbe(cols: cols, rows: rows, scrollback: 10_000); probe.feed(showing)
        func filled(_ probe: BackendTerminalProbe) -> Int { probe.rows.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count }
        for (index, text) in rig.queue.sync(execute: { rig.toMac }).enumerated() {
            if let mark = BackendTerminalRedraw.readMark(text) {
                if mark.screen { probe.feed(BackendTerminalRedraw.clear) }
                probe.resize(cols: mark.cols, rows: mark.rows); probe.feed(mark.rest)
            } else { probe.feed(text) }
            XCTAssertGreaterThan(filled(probe), 12, "after piece \(index) \(what)", line: line)
        }
        guard let screen = rig.queue.sync(execute: { rig.redraws.keptScreen("s") }) else { return XCTFail("no screen", line: line) }
        let phone = BackendTerminalProbe(cols: screen.cols, rows: screen.rows, scrollback: 10_000); phone.feed(screen.shown())
        XCTAssertGreaterThan(filled(phone), 12, "a phone \(what)", line: line)
    }

    /// It clears its screen for the new size and draws nothing: at the first step, or only at the second.
    func testAClearedScreenIsNeverShown() async {
        for marks in [true, false] {
            for tallToo in [true, false] {
                var times = Self.quick; times.hold = 100; times.long = 60; times.tall = 400; times.real = 400; times.again = [60_000]
                let clearing = [1_000: cut(70, 1_000, marks: marks).clearing, 30: cut(70, 30, marks: marks).clearing], whole = recorded(marks: marks)
                let rig = Rig(saved: segments[0].text, times: times, draws: { cols, rows in
                    rows == 30 || tallToo ? [clearing[rows]!, Self.counter(20)] : whole(cols, rows)
                })
                rig.resize(70, 30, from: .init(cols: 100, rows: 30))
                let start = Date(), clean = await rig.done()
                XCTAssertTrue(clean); XCTAssertLessThan(Date().timeIntervalSince(start), 2, "nobody waits for it")
                fewestRows(rig, 100, 30, showing: segments[0].text, "marks \(marks) tall \(tallToo)")
                let settled = await rig.settled(); XCTAssertTrue(settled)
                rig.queue.sync { for second in 21...36 { rig.prints(Self.counter(second)) } }
                fewestRows(rig, 100, 30, showing: segments[0].text, "marks \(marks) tall \(tallToo)")
                XCTAssertEqual(Self.count("second question", in: rig.kept() ?? []), 1)
            }
        }
    }

    /// It stops after clearing and goes on much later: his text meanwhile, then the finished screen by itself.
    func testADrawingThatStopsInTheMiddleIsFinishedLater() async {
        for marks in [true, false] {
            var times = Self.quick; times.hold = 100; times.long = 60; times.tall = 3_000; times.real = 3_000
            let real = cut(70, 30, marks: marks), whole = recorded(marks: marks)
            let rig = Rig(saved: segments[0].text, times: times, draws: { cols, rows in rows == 30 ? [real.clearing + String(real.drawing.prefix(90))] : whole(cols, rows) })
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let clean = await rig.done(); XCTAssertTrue(clean)
            XCTAssertTrue(rig.queue.sync { rig.redraws.isRunning("s") }, "it is waited for")
            fewestRows(rig, 100, 30, showing: segments[0].text)
            rig.queue.sync { rig.prints(String(real.drawing.dropFirst(90))) }
            let settled = await rig.settled(2); XCTAssertTrue(settled)
            fewestRows(rig, 100, 30, showing: segments[0].text)
            let finished = Rig(saved: segments[0].text, draws: whole)
            finished.resize(70, 30, from: .init(cols: 100, rows: 30)); _ = await finished.done()
            XCTAssertEqual(rig.kept(), finished.kept(), "the same screen as without the stop")
        }
    }

    /// The session host's saved screen takes longer than anyone should wait: a device that opens the session is
    /// answered when it is there, with text, not with the host's screen in the middle of a redraw.
    func testASavedScreenThatComesLateIsWaitedFor() async {
        var times = Self.quick; times.hold = 60; times.tall = 400; times.real = 400; times.again = [60_000]
        let clearing = [1_000: cut(70, 1_000, marks: false).clearing, 30: cut(70, 30, marks: false).clearing]
        let rig = Rig(saved: segments[0].text, times: times, draws: { _, rows in [clearing[rows]!] })
        rig.slow = 300
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        let clean = await rig.done()
        XCTAssertTrue(clean, "it has a screen of its size"); XCTAssertNotNil(rig.kept())
        fewestRows(rig, 100, 30, showing: segments[0].text)
        let settled = await rig.settled(); XCTAssertTrue(settled)
        fewestRows(rig, 100, 30, showing: segments[0].text)
    }

    /// The screen as it is kept was just cleared: a device that opens it now is sent the last text.
    func testADeviceThatOpensAClearedScreenSeesItsText() {
        let real = cut(100, 30, marks: false)
        var kept = BackendTerminalKeptScreen(cols: 100, rows: 30, screen: segments[0].text)
        XCTAssertEqual(kept.shown(), kept.render())
        kept.add(real.clearing + Self.counter(36))
        let probe = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); probe.feed(kept.shown())
        XCTAssertGreaterThan(probe.rows.filter { !$0.isEmpty }.count, 12)
        // Finished, or a program with the whole screen to itself: exactly what it has.
        kept = .init(cols: 100, rows: 30, screen: segments[0].text, since: real.clearing + real.drawing)
        XCTAssertEqual(kept.shown(), kept.render())
        kept = .init(cols: 100, rows: 30, screen: segments[0].text, since: "\u{1b}[?1049h\u{1b}[2J\u{1b}[Hvim")
        XCTAssertEqual(kept.shown(), kept.render())
    }

    func testADrawingWithoutWordsIsNotTakenForOne() {
        let clearing = "\u{1b}[H" + String(repeating: "\u{1b}[2K\u{1b}[1B", count: 30) + "\u{1b}[H", rows = "one row of words, long enough to be told from a counter\r\n"
        var splitter = BackendTerminalRedraw.Splitter()
        XCTAssertEqual(splitter.feed(clearing + "\u{1b}[31mno"), [])
        XCTAssertEqual(splitter.quiet(long: true, enough: 10), []); XCTAssertTrue(splitter.isDrawing)
        XCTAssertEqual(splitter.feed(rows), [])
        XCTAssertEqual(splitter.quiet(long: false, enough: 10), [.drawing(clearing + "\u{1b}[31mno" + rows, clears: 30)])
        // Another size's drawing begins before this one had its rows; also when the chunk ends between the two.
        for cut in [0, 3] {
            splitter = .init()
            XCTAssertEqual(splitter.feed(clearing + String(clearing.prefix(cut))), [])
            XCTAssertEqual(splitter.feed(clearing.dropFirst(cut) + rows + "\u{1b}[3A"), [.drawing(clearing + rows + "\u{1b}[3A", clears: 30)])
        }
        // Its small updates begin instead of the rows (his iPhone, 24 Dec: an empty page, "20" ... "36").
        splitter = .init()
        XCTAssertEqual(splitter.feed(clearing + Self.counter(20) + Self.counter(21)).first, .nothing); XCTAssertFalse(splitter.isDrawing)
        splitter = .init()
        XCTAssertEqual(splitter.feed("\u{1b}[?2026h" + clearing + "20\u{1b}[?2026lx"), [.nothing, .text("x")])
        splitter = .init(); _ = splitter.feed(clearing + "36")
        XCTAssertEqual(splitter.rest(enough: 10), "")
        XCTAssertEqual(BackendTerminalRedraw.letters(in: "\u{1b}[31mab \u{1b}]0;title\u{07}│─é中", atMost: 99), 4)
        XCTAssertEqual(BackendTerminalRedraw.letters(in: "abcdef", atMost: 3), 3)
    }

    // MARK: Who never gets the tall screen

    func testAFullScreenProgramAndAnEmptySessionGetTheSizeAlone() async {
        for saved in ["\u{1b}[?1049h\u{1b}[Hvim", "", nil] as [String?] {
            let rig = Rig(saved: saved, draws: { _, _ in ["drawn"] })
            rig.resize(70, 30, from: .init(cols: 100, rows: 30))
            let clean = await rig.done(); XCTAssertFalse(clean)
            rig.queue.sync {}
            XCTAssertEqual(rig.sizes, ["70x30"]); XCTAssertEqual(rig.screens, 0)
            XCTAssertEqual(rig.queue.sync { rig.toMac }, [BackendTerminalRedraw.mark(cols: 70, rows: 30, screen: false), "drawn"])
        }
    }

    func testTheTallScreenStaysInsideTheHostsLimits() {
        XCTAssertEqual(BackendTerminalRedraw.tallRows(cols: 190, rows: 48), 1_000)
        XCTAssertEqual(BackendTerminalRedraw.tallRows(cols: 500, rows: 48), 500)
        XCTAssertNil(BackendTerminalRedraw.tallRows(cols: 1_000, rows: 250))
    }

    /// A size that changes nothing brings no drawing: this Mac's terminal hears it at once instead of waiting.
    func testASizeThatChangesNothingIsAnsweredAtOnce() async {
        let rig = Rig(saved: segments[0].text, draws: recorded())
        rig.queue.sync { rig.redraws.answer("s", cols: 100, rows: 30) }
        XCTAssertEqual(rig.queue.sync { rig.toMac }, [BackendTerminalRedraw.mark(cols: 100, rows: 30, screen: false)], "no clean screen yet: go on with your own text")
        rig.resize(70, 30, from: .init(cols: 100, rows: 30))
        rig.queue.sync { rig.redraws.answer("s", cols: 70, rows: 30) }
        XCTAssertEqual(rig.queue.sync { rig.toMac.count }, 1, "a redraw is under way: it answers itself")
        _ = await rig.done()
        rig.queue.sync { rig.redraws.answer("s", cols: 70, rows: 30) }
        let sent = rig.queue.sync { rig.toMac }
        XCTAssertEqual(sent.count, 3)
        let shown = [sent[1], sent[2]].map { text in
            let mark = BackendTerminalRedraw.readMark(text), probe = BackendTerminalProbe(cols: 70, rows: 30, scrollback: 10_000)
            XCTAssertEqual(mark?.cols, 70); XCTAssertEqual(mark?.rows, 30); XCTAssertEqual(mark?.screen, true)
            probe.feed(mark?.rest ?? ""); return Self.text(probe)
        }
        XCTAssertEqual(shown[0], shown[1], "the clean screen it has for that size")
        XCTAssertEqual(rig.screens, 1, "the other viewers have it already")
        XCTAssertEqual(rig.sizes, ["70x1000", "70x30"])
    }

    /// A device that has the session open is sent it afresh: the reset in front makes any terminal show it once.
    func testAFreshScreenReplacesWhatADeviceShows() {
        let screen = segments[0].text
        XCTAssertEqual(BackendTerminalRedraw.history(screen, again: false), screen, "a first open is as it was")
        let once = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); once.feed(screen)
        let device = BackendTerminalProbe(cols: 100, rows: 30, scrollback: 10_000); device.feed(screen)
        device.feed(BackendTerminalRedraw.history(screen, again: true))
        XCTAssertEqual(Self.text(device), Self.text(once)); XCTAssertEqual(device.rows, once.rows)
    }

    // MARK: The terminal itself (vendor/SwiftTerm)

    /// A lower window and back (a panel below, the phone's keyboard): no row is lost and none comes twice.
    func testALowerScreenAndBackKeepsEveryRow() {
        let probe = BackendTerminalProbe(cols: 40, rows: 30, scrollback: 1_000)
        probe.feed((0..<30).map { "row \($0)" }.joined(separator: "\r\n") + "\u{1b}[20;1H")
        let before = Self.text(probe)
        for _ in 0..<4 { probe.resize(cols: 40, rows: 12); XCTAssertEqual(Self.text(probe), before); probe.resize(cols: 40, rows: 30); XCTAssertEqual(Self.text(probe), before) }
    }

    /// The stairs: a cleared row does not go on belonging to the row above it.
    func testAClearedRowIsNotGluedToTheOneAbove() {
        let probe = BackendTerminalProbe(cols: 10, rows: 5)
        probe.feed("0123456789abcdef\u{1b}[2K\rnew row")
        probe.resize(cols: 30, rows: 5)
        XCTAssertEqual(Array(probe.rows.prefix(2)), ["0123456789", "new row"])
    }

    // MARK: Through the session manager

    /// A program that draws as Claude Code does, on a real pty: its rows are broken at its own width, and a new size
    /// makes it draw as many of them as the screen has rows.
    static let program = #"""
    $| = 1;
    sub draw { my ($r, $c) = split / /, `stty size`; chomp $c; my @l;
        for my $n (1..40) { my $t = "answer $n " . ("word$n " x 20); push @l, substr($t, 0, $c - 1, "") while length $t; }
        my $o = "\e[?2026h"; my $n = @l < $r ? @l : $r; @l = @l[@l - $n .. $#l];
        if ($_[0]) { $o .= "\e[H" . join("\r\n", map { "\e[2K" . ($l[$_] // "") } 0..$r-1) . "\e[$n;1H" } else { $o .= join("\r\n", @l) }
        print $o . "\e[?2026l"; }
    $SIG{WINCH} = sub { draw(1) }; draw(0);
    sleep 1 while 1;
    """#

    func testTheManagerGivesAClaudeSessionACleanScreenAtEverySize() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("redraw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("draws.pl")
        try Self.program.write(to: script, atomically: true, encoding: .utf8)
        let seen = Seen()
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { if case .data(_, let text) = $0 { seen.add(text) } })
        manager.enableCleanRedraws()
        addTeardownBlock { manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2_000) }
        let id = try manager.create(.init(cwd: folder.path, provider: "claude"),
                                    spawn: .init(provider: "claude", command: "/usr/bin/perl", args: [script.path], path: "/usr/bin:/bin")).id
        try await TerminalHandoffTests.wait { (manager.scrollbackText(id) ?? "").contains("answer 40") }
        for (cols, rows) in [(90, 30), (60, 30), (90, 30), (90, 14), (90, 30)] {
            try manager.resize(id, cols: cols, rows: rows)
            _ = await manager.cleanScreen(id)
            let mark = try XCTUnwrap(seen.all.compactMap(BackendTerminalRedraw.readMark).last)
            XCTAssertEqual(mark.cols, cols); XCTAssertEqual(mark.rows, rows); XCTAssertTrue(mark.screen)
            for screen in [mark.rest, try XCTUnwrap(manager.remount(id))] { // this Mac's terminal; whoever opens it now
                let probe = BackendTerminalProbe(cols: cols, rows: rows); probe.feed(screen)
                let text = Self.text(probe)
                XCTAssertEqual((1...40).filter { n in Self.count("answer \(n) ", in: text) != 1 }, [], "\(cols)x\(rows)\n" + text.joined(separator: "\n"))
            }
        }
        // The program's own terminal says which size it has, and a size changed behind the app's back is put right.
        let pid = try XCTUnwrap(manager.pidOf(id))
        XCTAssertEqual(BackendPTYManager.terminalSize(ofProgram: pid), .init(cols: 90, rows: 30))
        XCTAssertNil(BackendPTYManager.terminalSize(ofProgram: 1))
        // The same size again, one another device owns, one that is refused: each is answered without a drawing.
        func answered(_ cols: Int, _ rows: Int) throws -> Bool {
            let before = seen.all.count
            try? manager.resize(id, cols: cols, rows: rows)
            manager.answerSize(id, cols: cols, rows: rows)
            return seen.all.dropFirst(before).compactMap(BackendTerminalRedraw.readMark).contains { $0.cols == cols && $0.rows == rows }
        }
        XCTAssertTrue(try answered(90, 30))
        XCTAssertTrue(try answered(5_000, 30))
        _ = try manager.setViewerSizes(id, [.init(viewer: "phone", size: .init(cols: 45, rows: 30), name: "Phone", platform: "ios")], user: "phone")
        _ = await manager.cleanScreen(id)
        XCTAssertTrue(try answered(80, 30))
        XCTAssertFalse(seen.all.contains { $0.hasPrefix("\u{1b}[?2026h\u{1b}[H") }, "no drawing for a size in between was shown")
    }

    // MARK: Claude Code in a plain terminal (31 Dec)

    /// As above, with a text box; it asks for the focus while it runs, and ends at a "q".
    private static let byHand = #"""
    $| = 1;
    sub draw { my ($r, $c) = split / /, `stty size`; chomp $c; my @l;
        for my $n (1..40) { my $t = "answer $n " . ("word$n " x 20); push @l, substr($t, 0, $c - 1, "") while length $t; }
        push @l, "\xe2\x94\x80" x $c, "\xe2\x9d\xaf ", "\xe2\x94\x80" x $c, "  status";
        my $k = $r - 1; my $n = @l < $k ? @l : $k; @l = @l[@l - $n .. $#l];
        print "\e[?2026h" . ($_[0] ? "\e[H" . ("\e[2K\e[1B" x $r) . "\e[H" : "") . join("\r\n", @l) . "\r\n\e[2C\e[3A\e[?2026l"; }
    system("stty -echo"); print "\e[?1004h"; $SIG{WINCH} = sub { draw(1) }; draw(0);
    while (1) { my $n = sysread(STDIN, my $b, 1); next unless defined $n; last if !$n || $b eq "q"; }
    print "\e[3B\e[?1004l\r\n";
    """#

    func testClaudeCodeStartedByHandInAPlainTerminalIsCleanToo() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("redraw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("draws.pl")
        try Self.byHand.write(to: script, atomically: true, encoding: .utf8)
        let seen = Seen()
        let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { if case .data(_, let text) = $0 { seen.add(text) } })
        manager.enableCleanRedraws()
        addTeardownBlock { manager.beginShutdown(); _ = await manager.drain(timeoutMilliseconds: 2_000) }
        let id = try manager.create(.init(cwd: folder.path, provider: "shell"), spawn: .init(provider: "shell", command: "/bin/sh",
            args: ["-c", "echo ready; read go; /usr/bin/perl '\(script.path)'; while read line; do echo \"shell $line\"; done"], path: "/usr/bin:/bin")).id
        let pid = try XCTUnwrap(manager.pidOf(id))
        func sized(_ cols: Int, _ rows: Int) async throws -> (cols: Int, rows: Int, screen: Bool, rest: String)? {
            try manager.resize(id, cols: cols, rows: rows)
            _ = await manager.cleanScreen(id)
            try await TerminalHandoffTests.wait { BackendPTYManager.terminalSize(ofProgram: pid) == .init(cols: cols, rows: rows) }
            return seen.all.compactMap(BackendTerminalRedraw.readMark).last
        }
        func assertOnce(_ screen: String, _ cols: Int, _ rows: Int, line: UInt = #line) {
            let probe = BackendTerminalProbe(cols: cols, rows: rows); probe.feed(screen)
            let text = Self.text(probe)
            XCTAssertEqual((1...40).filter { n in Self.count("answer \(n) ", in: text) != 1 }, [], "\(cols)x\(rows)\n" + text.joined(separator: "\n"), line: line)
        }
        try await TerminalHandoffTests.wait { (manager.scrollbackText(id) ?? "").contains("ready") }
        // The shell itself: its size alone, as ever.
        for (cols, rows) in [(80, 24), (90, 24)] {
            let mark = try await sized(cols, rows)
            XCTAssertNotEqual(mark?.screen, true)
        }
        try manager.write(id, data: "go\n")
        try await TerminalHandoffTests.wait { (manager.scrollbackText(id) ?? "").contains("answer 40") }
        for (cols, rows) in [(60, 30), (90, 30), (60, 30), (90, 30)] {
            let found = try await sized(cols, rows), mark = try XCTUnwrap(found)
            XCTAssertEqual(mark.cols, cols); XCTAssertEqual(mark.rows, rows); XCTAssertTrue(mark.screen)
            assertOnce(mark.rest, cols, rows); assertOnce(manager.remount(id), cols, rows)
        }
        // It ended: the shell is asked for no drawing, and what it left stays clean.
        try manager.write(id, data: "q\n")
        try await Task.sleep(for: .milliseconds(300))
        let begun = ContinuousClock.now
        _ = try await sized(70, 30)
        XCTAssertLessThan(ContinuousClock.now - begun, .seconds(1), "nobody waits for a drawing")
        assertOnce(manager.remount(id), 70, 30)
        try manager.write(id, data: "here\n")
        try await TerminalHandoffTests.wait { manager.remount(id).contains("shell here") }
    }

    /// A terminal of the Servers page: Claude Code on that server.
    private final class ServerShell: BackendServersShell, @unchecked Sendable {
        private let lock = NSLock()
        private var listener: (@Sendable (String) -> Void)?, given: [String] = []
        var sizes: [String] { lock.withLock { given } }
        func onData(_ listener: @escaping @Sendable (String) -> Void) -> BackendServersUnsubscribe { lock.withLock { self.listener = listener }; return {} }
        func onClose(_ listener: @escaping @Sendable () -> Void) -> BackendServersUnsubscribe { {} }
        func write(_ data: String) {}
        func close() {}
        var draws = false
        func resize(_ size: BackendServersTerminalSize) {
            lock.withLock { given.append("\(size.cols)x\(size.rows)") }
            if draws { say(Self.drawing(size.cols, size.rows, again: true)) }
        }
        func say(_ text: String) { lock.withLock { listener }?(text) }
        static func drawing(_ cols: Int, _ rows: Int, again: Bool) -> String {
            let line = String(repeating: "\u{2500}", count: cols)
            var all: [String] = []
            for number in 1...40 {
                var rest = Substring("answer \(number) " + String(repeating: "word\(number) ", count: 20))
                while !rest.isEmpty { all.append(String(rest.prefix(cols - 1))); rest = rest.dropFirst(cols - 1) }
            }
            all += [line, "\u{276f} ", line, "  status"]
            return "\u{1b}[?2026h" + (again ? "\u{1b}[H" + String(repeating: "\u{1b}[2K\u{1b}[1B", count: rows) + "\u{1b}[H" : "")
                + all.suffix(rows - 1).joined(separator: "\r\n") + "\r\n\u{1b}[2C\u{1b}[3A\u{1b}[?2026l"
        }
    }
    func testClaudeCodeInATerminalOnAServerIsCleanToo() async throws {
        let shell = ServerShell(), screen = BackendServersShadowScreen(cols: 90, rows: 30), events = BackendServersShellEvents(), redraws = BackendServersShellRedraws()
        redraws.add("a", shell: shell, screen: screen, events: events)
        _ = shell.onData { redraws.received("a", $0, screen: screen) }
        let seen = Seen(), reading = Task { for await event in events.stream { if case .data(let text) = event { seen.add(text) } } }
        defer { reading.cancel() }
        // Its shell: the size at once, and nothing else.
        shell.say("ready $ ")
        redraws.resize("a", .init(cols: 80, rows: 30), shell: shell, screen: screen)
        XCTAssertEqual(shell.sizes, ["80x30"])
        shell.say("\u{1b}[?1004h" + ServerShell.drawing(80, 30, again: false)); shell.draws = true
        for cols in [60, 90, 60] {
            redraws.resize("a", .init(cols: cols, rows: 30), shell: shell, screen: screen)
            try await TerminalHandoffTests.wait { seen.all.compactMap(BackendTerminalRedraw.readMark).last.map { $0.cols == cols && $0.screen } == true }
            let mark = try XCTUnwrap(seen.all.compactMap(BackendTerminalRedraw.readMark).last)
            let probe = BackendTerminalProbe(cols: cols, rows: 30); probe.feed(mark.rest)
            let text = Self.text(probe)
            XCTAssertEqual((1...40).filter { n in Self.count("answer \(n) ", in: text) != 1 }, [], "\(cols)\n" + text.joined(separator: "\n"))
        }
        XCTAssertEqual(Array(shell.sizes.dropFirst()), ["60x1000", "60x30", "90x1000", "90x30", "60x1000", "60x30"])
    }

    /// What tells it, as Claude Code 2.1.355 was recorded on 31 Dec: the focus is asked for and the cursor is in the text box.
    /// Behind its end, or when its ssh connection broke, the cursor is in the shell's line under the box.
    func testOnlyTheTextBoxWithTheCursorInItIsClaudeCode() {
        let line = String(repeating: "\u{2500}", count: 60), page = ["\u{23fa} All steps are done.", "", line, "\u{276f} ", line, "  bypass permissions on"].joined(separator: "\r\n")
        func isClaude(_ text: String, knew: Bool = false) -> Bool {
            let sheet = BackendTerminalRedraw.Sheet(cols: 60, rows: 20)
            var modes = BackendTerminalModes()
            sheet.terminal.feed(text: text); modes.scan(Array(text.utf8))
            return BackendTerminalRedraws.isClaude(sheet.terminal, modes, knew: knew)
        }
        let focus = "\u{1b}[?1004h", back = "\r\n\u{1b}[2C\u{1b}[3A"
        XCTAssertTrue(isClaude(focus + page + back))
        XCTAssertFalse(isClaude(page + back), "a page with such a box, shown by something else")
        XCTAssertFalse(isClaude(focus + page + back + "\u{1b}[3B\u{1b}[?1004l\r\nbash-3.2$ ", knew: true))
        XCTAssertFalse(isClaude(focus + page + back + "\u{1b}[3B\r\nConnection closed.\r\nbash-3.2$ ", knew: true))
        XCTAssertFalse(isClaude(focus + "fish> "))
        XCTAssertTrue(isClaude(focus + "Do you want to proceed?\r\n \u{276f} 1. Yes\r\n   2. No", knew: true), "its question instead of the box")
        XCTAssertFalse(isClaude(focus + "Do you want to proceed?\r\n \u{276f} 1. Yes\r\n   2. No"))
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var texts: [String] = []
        func add(_ text: String) { lock.withLock { texts.append(text) } }
        var all: [String] { lock.withLock { texts } }
    }
}
