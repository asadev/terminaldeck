import Foundation
import XCTest
@testable import TerminalDeckBackend

/// Invented byte stream, no AI process or user session. The whole page is taller than the owning screen.
final class Recording31RedrawTests: XCTestCase {
    static let esc = "\u{1b}["
    static let heading = "Prompt cache (main):"
    static func page(_ cols: Int, _ counter: Int) -> [String] {
        var out = ["Usage page", heading]
        let words = "1005 requests and 99 percent of input tokens from cache with three misses last activity \(counter) seconds ago likely cause idle past the one hour limit and six expected rebuilds after a compaction or a tool result clearing".split(separator: " ")
        var line = ""
        for word in words {
            if line.count + word.count + 1 > cols - 28 { out.append("                         " + line); line = "" }
            line += (line.isEmpty ? "" : " ") + word
        }
        out.append("                         " + line)
        out += (0..<72).map { "Usage detail row \($0): a distinct value for this row" }
        return out + ["Plugin footprint", "Spin \(counter)", "Page end"]
    }
    static func draw(_ cols: Int, _ rows: Int, _ counter: Int, marks: Bool = true) -> String {
        (marks ? esc + "?2026h" : "") + esc + "H" + String(repeating: esc + "2K" + esc + "1B", count: rows)
            + esc + "H" + page(cols, counter).joined(separator: "\r\n") + "\r\n" + esc + "2A" + (marks ? esc + "?2026l" : "")
    }
    static func initial() -> BackendTerminalKeptScreen {
        .init(cols: 65, rows: 36, screen: "Earlier answer stays\r\n" + page(65, 0).joined(separator: "\r\n") + "\r\n" + esc + "2A")
    }
    static func text(_ kept: BackendTerminalKeptScreen, phone: Bool) -> [String] {
        let probe = BackendTerminalProbe(cols: kept.cols, rows: kept.rows, scrollback: 12_000)
        probe.feed(phone ? kept.shown() : kept.render())
        var rows = probe.history
        while rows.last?.isEmpty == true { rows.removeLast() }
        return rows
    }
    private func assertPage(_ kept: BackendTerminalKeptScreen, _ counter: Int, line: UInt = #line) {
        for phone in [false, true] {
            let rows = Self.text(kept, phone: phone), words = rows.joined().filter { !$0.isWhitespace }
            XCTAssertEqual(rows.filter { $0.contains(Self.heading) }.count, 1, "phone=\(phone)", line: line)
            XCTAssertEqual(rows.filter { $0.contains("Earlier answer stays") }.count, 1, line: line)
            XCTAssertFalse(rows.contains(""), "no helper-screen bands", line: line)
            for n in 0..<72 { XCTAssertEqual(words.components(separatedBy: "Usagedetailrow\(n):").count - 1, 1, line: line) }
            XCTAssertEqual(rows.filter { $0 == "Spin \(counter)" }.count, 1, line: line)
            XCTAssertEqual(rows.filter { $0.contains("Plugin footprint") }.count, 1, line: line)
            XCTAssertEqual(words.components(separatedBy: "1005requestsand99percentofinputtokensfromcachewiththreemisseslastactivity").count - 1, 1,
                "the paragraph does not leave an old wrap above the page", line: line)
        }
    }
    func testHeightThenWidthReprintsReplaceAnOverflowingPage() {
        var kept = Self.initial()
        assertPage(kept, 0)
        for (n, size) in [(65,57), (65,61), (65,36), (140,36), (65,36), (140,36)].enumerated() {
            let (cols, rows) = size, tall = BackendTerminalRedraw.tallRows(cols: cols, rows: rows)!
            let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes, cols: cols, rows: rows, tall: tall)
            _ = flow.begin()
            _ = flow.received(Self.draw(cols, tall, n + 1))
            _ = flow.received(Self.draw(cols, rows, n + 1))
            let made = flow.compose()()
            kept = .init(cols: cols, rows: rows, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes, links: true))
            assertPage(kept, n + 1)
            XCTAssertEqual(Self.text(kept, phone: true).joined().filter { !$0.isWhitespace },
                (["Earlier answer stays"] + Self.page(cols, n + 1)).joined().filter { !$0.isWhitespace }, "no fragments of the previous paragraph")
        }
    }

    func testAnIdentifiedCacheAgeUpdatesAcrossSharedDigitsAndDifferentWraps() {
        var kept = Self.initial()
        for (counter, cols) in [(12, 140), (13, 65), (100, 140), (101, 65)] {
            let flow = BackendTerminalRedrawFlow(base: kept, current: nil, modes: kept.open().modes,
                cols: cols, rows: 36, tall: 1000)
            _ = flow.begin()
            _ = flow.received(Self.draw(cols, 1000, counter))
            _ = flow.received(Self.draw(cols, 36, counter))
            let made = flow.compose()()
            kept = .init(cols: cols, rows: 36, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes))
            assertPage(kept, counter)
        }
    }

    private final class Rig: @unchecked Sendable {
        let queue = DispatchQueue(label: "recording31-fixture")
        var redraws: BackendTerminalRedraws!
        var mac: [String] = [], sizes: [BackendTerminalSize] = []
        var sequence: UInt64 = 0
        var revision = 1
        var realDelay = 0
        init(times: BackendTerminalRedrawFlow.Times = .init()) {
            let saved = Self.saved
            redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { _ in (0, saved) },
                resize: { [self] _, cols, rows in queue.async { [self] in
                    sizes.append(.init(cols: cols, rows: rows))
                    let text = Recording31RedrawTests.draw(cols, rows, revision)
                    if realDelay > 0, rows < 1000 {
                        queue.asyncAfter(deadline: .now() + .milliseconds(realDelay)) { [self] in prints(text) }
                    } else { prints(text) }
                } },
                answer: { _, _ in },
                forward: { [self] event, _ in if case .data(_, let text) = event { mac.append(text) } },
                publish: { [self] _, text, _ in mac.append(text) }), times: times)
        }
        static var saved: String { Recording31RedrawTests.initial().screen }
        func prints(_ text: String) {
            sequence += 1
            if !redraws.absorb(.data(id: "fixture", text: text), sequence: sequence) { mac.append(text) }
        }
        func start() async {
            queue.sync { redraws.begin("fixture", cols: 65, rows: 36, from: .init(cols: 65, rows: 36)) }
            _ = await redraws.finished("fixture")
        }
        func screen() -> BackendTerminalKeptScreen { queue.sync { redraws.keptScreen("fixture")! } }
        func local() -> [String] {
            let probe = BackendTerminalProbe(cols: 65, rows: 36, scrollback: 12_000)
            probe.feed(Self.saved)
            for chunk in queue.sync(execute: { mac }) {
                if let mark = BackendTerminalRedraw.readMark(chunk) {
                    if mark.screen { probe.feed(BackendTerminalRedraw.clear) }
                    probe.resize(cols: mark.cols, rows: mark.rows); probe.feed(mark.rest)
                } else { probe.feed(chunk) }
            }
            var rows = probe.history
            while rows.last?.isEmpty == true { rows.removeLast() }
            return rows
        }
    }
    func testLateWholePageAndItsSpinnerReplaceBeforeAnyViewerReadsThem() async {
        for marked in [true, false] {
            let rig = Rig()
            await rig.start()
            let before = rig.queue.sync { rig.sizes.count }
            let bytes = Self.draw(65, 36, 9, marks: marked)
            // Split even the home/erase start across reads, as well as the body and closing frame.
            for byte in bytes.utf8 { rig.queue.sync { rig.prints(String(decoding: [byte], as: UTF8.self)) } }
            rig.queue.sync { rig.prints("\r" + Self.esc + "2KSpin 10") }
            _ = await rig.redraws.finished("fixture")
            let kept = rig.screen(), phone = Self.text(kept, phone: true)
            assertPage(kept, 10)
            XCTAssertEqual(rig.local(), phone, "the Mac gets the replacement, too")
            XCTAssertEqual(rig.queue.sync { rig.sizes.count }, before, "a real-size live redraw needs no new PTY size")
            XCTAssertFalse(phone.contains { $0.contains("Spin 9") || $0.contains("Spin 1") && $0 != "Spin 10" })
            XCTAssertTrue(phone.contains("Plugin footprint"), "spinner did not overwrite its neighbour")
        }
    }

    func testALateTallPageIsGivenTheRealSizeBeforeUpdatesResume() async {
        let rig = Rig(); await rig.start()
        let before = rig.queue.sync { rig.sizes.count }
        rig.queue.sync { rig.prints(Self.draw(65, 1000, 9)) }
        _ = await rig.redraws.finished("fixture")
        assertPage(rig.screen(), 1)
        XCTAssertEqual(rig.queue.sync { Array(rig.sizes.dropFirst(before)) }, [.init(cols: 65, rows: 36)])
        XCTAssertEqual(rig.local(), Self.text(rig.screen(), phone: true))
    }

    func testANewOwnerDuringLiveCaptureFinishesAtTheNewOwnersWidth() async {
        let rig = Rig(); await rig.start()
        rig.queue.sync {
            rig.prints(Self.draw(65, 36, 9))
            // The paint queue cannot deliver its captured flow back until this owner change is recorded.
            rig.revision = 10
            rig.redraws.begin("fixture", cols: 140, rows: 36, from: .init(cols: 65, rows: 36))
        }
        _ = await rig.redraws.finished("fixture")
        let kept = rig.screen()
        XCTAssertEqual(kept.cols, 140); XCTAssertEqual(kept.rows, 36)
        assertPage(kept, 10)
        XCTAssertEqual(rig.local(), Self.text(kept, phone: true))
    }

    func testALateTallPageKeepsTheRealDeadlineWhileTheProgramIsBusy() async throws {
        var times = BackendTerminalRedrawFlow.Times(); times.long = 20; times.real = 1000
        let rig = Rig(times: times); await rig.start()
        rig.queue.sync { rig.realDelay = 200; rig.prints(Self.draw(65, 1000, 9)) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertTrue(rig.queue.sync { rig.redraws.isRunning("fixture") }, "the live-frame quiet cap must not end an active managed real-size draw")
        _ = await rig.redraws.finished("fixture")
        assertPage(rig.screen(), 1)
        XCTAssertEqual(rig.local(), Self.text(rig.screen(), phone: true))
    }

    func testUnknownTextAbsentFromTheNextPageIsKept() {
        let base = BackendTerminalKeptScreen(cols: 65, rows: 36, screen: "An earlier unique answer must remain.\r\nA different page with no common identity.\r\n        An earlier numeric answer was 12345 and must remain.\r\n")
        let flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes, cols: 65, rows: 36, tall: 1000)
        _ = flow.begin(); _ = flow.received(Self.draw(65, 1000, 1)); _ = flow.received(Self.draw(65, 36, 1))
        let made = flow.compose()(), rows = BackendTerminalProbe(cols: 65, rows: 36)
        rows.feed(BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes))
        XCTAssertEqual(rows.history.filter { $0.contains("An earlier unique answer must remain.") }.count, 1)
        XCTAssertEqual(rows.history.filter { $0.contains("A different page with no common identity.") }.count, 1)
        XCTAssertEqual(rows.history.filter { $0.contains("An earlier numeric answer was 12345 and must remain.") }.count, 1)
    }

    func testATallHelperSpinnerLeavesNoBlankBand() {
        for overflow in [true, false] {
        let base = Self.initial(), flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes, cols: 65, rows: 36, tall: 1000)
        _ = flow.begin()
        _ = flow.received(Self.draw(65, 1000, 1))
        _ = flow.received(Self.esc + "990;1H* Unravelling…")
        let real = overflow ? Self.draw(65, 36, 2) : Self.esc + "?2026h" + Self.esc + "H"
            + String(repeating: Self.esc + "2K" + Self.esc + "1B", count: 36) + Self.esc + "H"
            + Self.page(65, 2).suffix(35).joined(separator: "\r\n") + "\r\n" + Self.esc + "2A" + Self.esc + "?2026l"
        _ = flow.received(real)
        let made = flow.compose()()
        let kept = BackendTerminalKeptScreen(cols: 65, rows: 36, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes))
        assertPage(kept, 2)
        XCTAssertFalse(Self.text(kept, phone: true).contains { $0.contains("Unravelling") }, "the helper layout is not the finished page")
        }
    }

    func testHelperUpdatesWaitForTheRealLayoutEvenAfterAProvisionalScreen() {
        let base = Self.initial(), flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes, cols: 65, rows: 36, tall: 1000)
        _ = flow.begin(); _ = flow.received(Self.draw(65, 1000, 1))
        XCTAssertTrue(flow.received(Self.esc + "990;1H* Unravelling…").live.isEmpty, "never forward helper coordinates into the provisional real-size screen")
        let provisional = flow.compose()()
        let kept = BackendTerminalKeptScreen(cols: 65, rows: 36, screen: BackendTerminalRemount.render(provisional.sheet.terminal, modes: provisional.modes))
        assertPage(kept, 1)
        XCTAssertFalse(Self.text(kept, phone: true).contains { $0.contains("Unravelling") })
        // The real repaint and an immediate update in a single read still keep the right ordering.
        _ = flow.received(Self.draw(65, 36, 2) + "\r" + Self.esc + "2KSpin 3")
        let made = flow.compose()()
        var finished = BackendTerminalKeptScreen(cols: 65, rows: 36, screen: BackendTerminalRemount.render(made.sheet.terminal, modes: made.modes))
        finished.add(flow.late)
        assertPage(finished, 3)
    }
}
