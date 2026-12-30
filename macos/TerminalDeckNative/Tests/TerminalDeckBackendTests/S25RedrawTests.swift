import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec, 14:19: a Claude Code terminal that had ended before the app started was given a new size; the app waited
/// 30 s for a program that is not there ("unanswered after 30077 ms").
final class S25RedrawTests: XCTestCase {
    private final class Host: @unchecked Sendable {
        let queue = DispatchQueue(label: "s25-redraw")
        var redraws: BackendTerminalRedraws!
        var sizes: [String] = [], marks: [String] = [], log: [String] = []
        init(over: Bool) {
            let text = (0..<80).map { "line \($0)" }.joined(separator: "\r\n")
            redraws = BackendTerminalRedraws(queue: queue, actions: .init(
                snapshot: { _ in (0, text) },
                resize: { [self] _, cols, rows in queue.sync { sizes.append("\(cols)x\(rows)") } }, // an ended session: taken, nothing drawn
                answer: { _, _ in }, forward: { _, _ in },
                publish: { [self] _, text, _ in
                    guard let mark = BackendTerminalRedraw.readMark(text) else { return }
                    let probe = BackendTerminalProbe(cols: mark.cols, rows: mark.rows, scrollback: 1_000); probe.feed(mark.rest)
                    marks.append("\(mark.cols)x\(mark.rows) \(mark.screen) \(probe.rows.contains { $0.contains("line 79") })")
                },
                log: { [self] in log.append($0) },
                over: { _ in over }))
        }
        func settled(_ seconds: Double) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if queue.sync(execute: { !redraws.isRunning("s") }) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
    }

    func testAnEndedSessionGetsItsTextAtTheNewSizeWithoutWaiting() async {
        let host = Host(over: true)
        for cols in [70, 100] { // the first size after the app's start, and a later one
            host.queue.sync { host.redraws.begin("s", cols: cols, rows: 30, from: .init(cols: 90, rows: 30)) }
            let settled = await host.settled(5); XCTAssertTrue(settled, "it does not wait 30 s for an answer")
        }
        host.queue.sync {
            XCTAssertEqual(host.marks.last, "100x30 true true", "his text, at the size asked for")
            XCTAssertFalse(host.sizes.contains { $0.hasSuffix("x1000") }, "it is not asked to draw a tall screen")
            XCTAssertFalse(host.redraws.isOwed("s"), "nothing is tried again")
            XCTAssertFalse(host.log.contains { $0.contains("unanswered") })
        }
    }

    func testARunningSessionIsStillAsked() async {
        let host = Host(over: false)
        host.queue.sync { host.redraws.begin("s", cols: 70, rows: 30, from: .init(cols: 90, rows: 30)) }
        let end = Date().addingTimeInterval(5)
        while Date() < end, host.queue.sync(execute: { host.sizes.isEmpty }) { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(host.queue.sync { host.sizes.first }, "70x1000")
        host.queue.sync { _ = host.redraws.absorb(.removed(id: "s", reason: .stopped), sequence: 1) }
        _ = await host.settled(5)
    }
}
