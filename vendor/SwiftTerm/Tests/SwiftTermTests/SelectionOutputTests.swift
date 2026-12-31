// Terminal Deck: a selection stays while the program prints, and Copy always takes what was highlighted.
#if os(macOS)
import AppKit
import XCTest
@testable import SwiftTerm

@MainActor
final class SelectionOutputTests: XCTestCase {
    private let esc = "\u{1b}["

    private func makeView(rows: Int = 10, scrollback: Int = 100) -> TerminalView {
        let view = TerminalView(frame: .init(x: 0, y: 0, width: 700, height: 400), font: nil,
                                options: TerminalOptions(cols: 80, rows: rows, scrollback: scrollback))
        view.getTerminal().resize(cols: 80, rows: rows)
        XCTAssertTrue(view.allowMouseReporting, "The default, with which output used to end a selection")
        return view
    }

    /// Draws the frame and lets the time pass in which text may come back.
    private func settle(_ view: TerminalView) {
        view.updateDisplay()
        let now = DispatchTime.now().uptimeNanoseconds
        _ = view.selection.frameDrawn(now: now)
        _ = view.selection.frameDrawn(now: now + 2 * SelectionService.grace)
    }

    private func select(_ view: TerminalView, _ from: (Int, Int), _ to: (Int, Int)) {
        view.selection.setSelection(start: Position(col: from.0, row: from.1), end: Position(col: to.0, row: to.1))
    }

    private func mouse(_ type: NSEvent.EventType, _ view: TerminalView, col: Int, row: Int, clicks: Int = 1) -> NSEvent {
        let cell = view.cellDimension!
        let point = NSPoint(x: (CGFloat(col) + 0.5) * cell.width, y: view.frame.height - (CGFloat(row) + 0.5) * cell.height)
        return NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                  context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    private func key(_ characters: String, code: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
    }

    func testOutputOnOtherRowsKeepsTheSelection() {
        let view = makeView()
        view.feed(text: "first line\r\nsecond line\r\nstatus 0")
        select(view, (0, 1), (6, 1))
        for tick in 1...30 {
            view.feed(text: "\r\(esc)2Kstatus \(tick)")
            settle(view)
        }
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "second")
    }

    func testTheSameTextPrintedAgainKeepsTheSelection() {
        let view = makeView()
        let block = "● The answer is here\r\n  and goes on\r\n> prompt"
        view.feed(text: block)
        select(view, (2, 0), (13, 1))
        let text = view.selection.textToCopy
        XCTAssertEqual(text, "The answer is here\n  and goes on")
        for _ in 0..<5 {
            // Erased from the bottom up and printed again, in pieces, and drawn in the middle of it.
            view.feed(text: "\r\(esc)2K\(esc)1A\(esc)2K\(esc)1A\(esc)2K")
            view.updateDisplay()
            XCTAssertTrue(view.selection.active, "Half a frame does not end it")
            view.feed(text: block)
            settle(view)
            XCTAssertTrue(view.selection.active)
        }
        XCTAssertEqual(view.selection.textToCopy, text)
        XCTAssertEqual(view.selection.start, Position(col: 2, row: 0))
    }

    func testNewLinesPushTheTextUp() {
        let view = makeView()
        view.feed(text: "keep this one\r\n")
        select(view, (0, 0), (9, 0))
        for line in 0..<50 { view.feed(text: "line \(line)\r\n") }
        settle(view)
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "keep this")
        XCTAssertEqual(view.getTerminal().getText(start: view.selection.start, end: view.selection.end), "keep this")
    }

    func testAFullHistoryMovesTheSelectionWithItsText() {
        let view = makeView(rows: 10, scrollback: 20)
        for line in 0..<60 { view.feed(text: "row \(line)\r\n") }
        let terminal = view.getTerminal()
        XCTAssertTrue(terminal.buffer.lines.isFull)
        let row = terminal.buffer.lines.count - 4
        select(view, (0, row), (6, row + 1))
        let text = view.selection.textToCopy
        XCTAssertEqual(text, "row 57\nrow 58")
        for line in 60..<70 { view.feed(text: "row \(line)\r\n") }
        settle(view)
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.selection.start.row, row - 10)
        XCTAssertEqual(terminal.getText(start: view.selection.start, end: view.selection.end), text)
        // Thrown away for good: no highlight, but Copy still has it.
        for line in 70..<120 { view.feed(text: "row \(line)\r\n") }
        settle(view)
        XCTAssertFalse(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, text)
    }

    func testLinesPrintedAboveAFixedFooterMoveASelectionInTheFooter() {
        let view = makeView(rows: 10)
        view.feed(text: "\(esc)1;8r\(esc)10;1Hfooter text\(esc)8;1H")
        select(view, (0, 9), (6, 9))
        for _ in 0..<3 { view.feed(text: "more\r\n") }
        settle(view)
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.getTerminal().getText(start: view.selection.start, end: view.selection.end), "footer")
    }

    func testOutputDuringADragKeepsItsStart() {
        let view = makeView(rows: 10, scrollback: 10)
        for line in 0..<40 { view.feed(text: "word\(line) tail\r\n") }
        // Screen row 3 is "word34".
        view.mouseDown(with: mouse(.leftMouseDown, view, col: 0, row: 3))
        view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 0, row: 3))
        view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 6, row: 3))
        XCTAssertEqual(view.selection.textToCopy, "word34")
        view.feed(text: "\r\(esc)2Knew\r\n")
        settle(view)
        XCTAssertTrue(view.selection.active)
        // The text moved one row up; the pointer goes one row below it.
        view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 6, row: 3))
        XCTAssertEqual(view.selection.textToCopy, "word34 tail\nword35")
        view.feed(text: "\(esc)2J")
        settle(view)
        XCTAssertTrue(view.selection.active, "Nothing ends it while the button is down")
        view.mouseUp(with: mouse(.leftMouseUp, view, col: 6, row: 3))
        XCTAssertEqual(view.selection.textToCopy, "word34 tail\nword35", "What copy on select takes")
        settle(view)
        XCTAssertFalse(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "word34 tail\nword35")
    }

    func testADragWhileTheProgramHasErasedItsBlockKeepsTheText() {
        for frame in [("", ""), ("\(esc)?2026h", "\(esc)?2026l")] {
            let view = makeView()
            view.feed(text: "first row\r\nsecond row\r\nthird row")
            view.mouseDown(with: mouse(.leftMouseDown, view, col: 0, row: 0))
            view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 0, row: 0))
            view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 5, row: 2))
            view.feed(text: frame.0 + "\r\(esc)2K\(esc)1A\(esc)2K\(esc)1A")
            view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 6, row: 2))
            view.feed(text: "\(esc)2K")
            view.feed(text: "first row\r\nsecond row\r\nthird row" + frame.1)
            view.mouseUp(with: mouse(.leftMouseUp, view, col: 6, row: 2))
            settle(view)
            XCTAssertTrue(view.selection.active)
            XCTAssertEqual(view.selection.textToCopy, "first row\nsecond row\nthird ")
        }
    }

    func testChangedTextIsStillCopied() {
        let view = makeView()
        view.feed(text: "old words\r\nother")
        select(view, (0, 0), (9, 0))
        view.feed(text: "\(esc)1;1H\(esc)2Knew words")
        XCTAssertEqual(view.selection.textToCopy, "old words")
        settle(view)
        XCTAssertFalse(view.selection.active)
        XCTAssertTrue(view.selection.hasTextToCopy)
        XCTAssertEqual(view.selection.textToCopy, "old words")
        view.feed(text: "\(esc)2J")
        settle(view)
        XCTAssertEqual(view.selection.textToCopy, "old words")
    }

    func testAStatusLineInsideTheSelectionDoesNotEndIt() {
        let view = makeView()
        view.feed(text: "one\r\ntwo\r\nworking 1s")
        select(view, (0, 0), (10, 2))
        view.feed(text: "\r\(esc)2Kworking 2s")
        settle(view)
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "one\ntwo\nworking 1s")
    }

    func testTheFullScreenViewAndAResetKeepTheTextForCopy() {
        for change in ["\(esc)?1049h", "\u{1b}c", "\(esc)H\(esc)2J\(esc)3J"] {
            let view = makeView()
            view.feed(text: "chosen text\r\n")
            select(view, (0, 0), (6, 0))
            view.feed(text: change)
            settle(view)
            XCTAssertFalse(view.selection.active, change.debugDescription)
            XCTAssertEqual(view.selection.textToCopy, "chosen", change.debugDescription)
        }
    }

    func testAnotherSizeKeepsTheTextForCopy() {
        let view = makeView()
        view.setFrameSize(.init(width: view.frame.width, height: view.frame.height + 1))
        view.feed(text: "chosen text\r\n")
        select(view, (0, 0), (6, 0))
        view.setFrameSize(.init(width: view.frame.width, height: view.frame.height - 60))
        settle(view)
        XCTAssertTrue(view.selection.active, "Another height leaves the text where it is")
        view.setFrameSize(.init(width: view.frame.width - 100, height: view.frame.height))
        XCTAssertFalse(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "chosen")
    }

    func testAClickAKeyAndPastingEndIt() {
        let endings: [(String, (TerminalView) -> Void)] = [
            ("click", { $0.mouseDown(with: self.mouse(.leftMouseDown, $0, col: 20, row: 5)) }),
            ("key", { $0.keyDown(with: self.key("a", code: 0)) }),
            ("escape", { $0.keyDown(with: self.key("\u{1b}", code: 53)) }),
            ("paste", { $0.send(txt: "pasted") }),
        ]
        for (name, end) in endings {
            for overwritten in [false, true] {
                let view = makeView()
                view.feed(text: "some text\r\n")
                select(view, (0, 0), (4, 0))
                if overwritten {
                    view.feed(text: "\(esc)2J")
                    settle(view)
                    XCTAssertEqual(view.selection.textToCopy, "some")
                }
                end(view)
                XCTAssertFalse(view.selection.active, name)
                XCTAssertFalse(view.selection.hasTextToCopy, name)
                XCTAssertNil(view.selection.textToCopy, name)
            }
        }
    }

    /// A program that asks for every key (keyboard flag 8) is told about Command itself, before Command-C copies.
    func testCommandAloneAndReleasedKeysKeepIt() {
        final class Program: TerminalViewDelegate {
            var got = 0
            func send(source: TerminalView, data: ArraySlice<UInt8>) { got += 1 }
            func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
            func setTerminalTitle(source: TerminalView, title: String) {}
            func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
            func scrolled(source: TerminalView, position: Double) {}
            func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
            func bell(source: TerminalView) {}
            func clipboardCopy(source: TerminalView, content: Data) {}
            func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
            func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        }
        func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, _ text: String, _ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                             characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        }
        let view = makeView(), program = Program()
        view.terminalDelegate = program
        view.feed(text: "some text\r\n\(esc)>11u")   // 1 + 2 + 8: every key, releases too
        select(view, (0, 0), (4, 0))
        view.flagsChanged(with: event(.flagsChanged, .command, "", 55))
        view.keyUp(with: event(.keyUp, .command, "c", 8))
        view.flagsChanged(with: event(.flagsChanged, [], "", 55))
        view.flagsChanged(with: event(.flagsChanged, .shift, "", 56))
        view.flagsChanged(with: event(.flagsChanged, [], "", 56))
        view.keyUp(with: event(.keyUp, [], "a", 0))
        XCTAssertEqual(program.got, 6, "The program is still told about each of them")
        XCTAssertTrue(view.selection.active)
        XCTAssertEqual(view.selection.textToCopy, "some")
        view.keyDown(with: event(.keyDown, [], "a", 0))
        XCTAssertNil(view.selection.textToCopy, "Typing still ends it")

        // The text he scrolled up to stays in view when Command goes down.
        view.feed(text: (0..<200).map { "line \($0)" }.joined(separator: "\r\n"))
        view.scrollTo(row: 3)
        XCTAssertEqual(view.terminal.displayBuffer.yDisp, 3)
        view.flagsChanged(with: event(.flagsChanged, .command, "", 55))
        view.keyUp(with: event(.keyUp, .command, "c", 8))
        view.flagsChanged(with: event(.flagsChanged, [], "", 55))
        XCTAssertEqual(view.terminal.displayBuffer.yDisp, 3)
        view.keyDown(with: event(.keyDown, [], "a", 0))
        XCTAssertGreaterThan(view.terminal.displayBuffer.yDisp, 3, "Typing goes back to the prompt")
    }

    func testAClickInAProgramWithTheMouseEndsIt() {
        let view = makeView()
        view.feed(text: "some text\r\n")
        select(view, (0, 0), (4, 0))
        view.feed(text: "\(esc)?1000h\(esc)?1006h")
        settle(view)
        XCTAssertTrue(view.selection.active)
        view.mouseDown(with: mouse(.leftMouseDown, view, col: 20, row: 5))
        XCTAssertNil(view.selection.textToCopy)
    }

    func testANewSelectionReplacesTheRememberedText() {
        let view = makeView()
        view.feed(text: "alpha\r\nbeta")
        select(view, (0, 0), (5, 0))
        view.feed(text: "\(esc)1;1H\(esc)2Kgamma")
        settle(view)
        XCTAssertEqual(view.selection.textToCopy, "alpha")
        select(view, (0, 0), (5, 0))
        view.feed(text: "\(esc)5;1Hx")
        XCTAssertEqual(view.selection.textToCopy, "gamma")
    }

    func testWrappedLinesStayJoinedAndNothingIsNeverCopied() {
        let view = makeView()
        let long = String(repeating: "abcdefgh ", count: 15) + "end"
        view.feed(text: long + "\r\n\r\nafter\r\n")
        select(view, (0, 0), (5, 3))
        let before = view.selection.textToCopy
        XCTAssertEqual(before, long + "\n\nafter")
        view.feed(text: "tick")
        XCTAssertEqual(view.selection.textToCopy, before, "The noted rows join as the rows themselves do")
        select(view, (0, 7), (5, 8))
        view.feed(text: "tick")
        XCTAssertNil(view.selection.textToCopy)
    }

    func testSelectAllStaysCheap() {
        let view = makeView(rows: 40, scrollback: 10_000)
        let line = String(repeating: "word ", count: 14)
        for row in 0..<12_000 { view.feed(text: "\(row) \(line)\r\n") }
        view.selection.selectAll()
        let all = view.selection.getSelectedText()
        let started = Date()
        view.feed(text: "x")
        let once = Date().timeIntervalSince(started)
        XCTAssertTrue(view.selection.textToCopy == all)
        let read = view.selection.rowsRead
        let printing = Date()
        for row in 0..<600 {
            view.feed(text: "\r\nmore \(row)")
            _ = view.selection.frameDrawn()
        }
        let seconds = Date().timeIntervalSince(printing)
        print("Select All: noted once in \(Int(once * 1000)) ms; 600 frames in \(Int(seconds * 1000)) ms, \(view.selection.rowsRead - read) rows read")
        XCTAssertTrue(view.selection.active, "Most of it still stands")
        XCTAssertLessThan(view.selection.rowsRead - read, 600 * 3, "Only changed rows are read")
        XCTAssertLessThan(seconds, 6, "Under 10 ms a frame, unoptimized")
        XCTAssertTrue(view.selection.textToCopy == all)
    }

    func testAStatusLineTenTimesASecond() {
        let view = makeView()
        view.feed(text: "the text he wants\r\n\r\n* Working 0")
        view.mouseDown(with: mouse(.leftMouseDown, view, col: 4, row: 0))
        view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 4, row: 0))
        view.mouseDragged(with: mouse(.leftMouseDragged, view, col: 8, row: 0))
        view.mouseUp(with: mouse(.leftMouseUp, view, col: 8, row: 0))
        for tick in 1...20 {
            view.feed(text: "\r\(esc)2K\(esc)1A\(esc)2K\r\n* Working \(tick)")
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            XCTAssertTrue(view.selection.active, "tick \(tick)")
        }
        XCTAssertEqual(view.selection.textToCopy, "text")
    }

    func testOutputFromAnotherThread() {
        let view = makeView(rows: 10, scrollback: 50)
        for row in 0..<80 { view.feed(text: "row \(row)\r\n") }
        // Only the service: drawing reads the rows too, and is not under test here.
        let terminal = view.getTerminal(), selection = view.selection!
        let done = expectation(description: "printed")
        DispatchQueue.global().async {
            for row in 0..<3_000 {
                selection.adjustForInPlaceScroll(top: 0, bottom: 59, lines: row % 2 == 0 ? 1 : -1)
            }
            done.fulfill()
        }
        for step in 0..<3_000 {
            if step % 50 == 0 { selection.startSelection(row: 5, col: 0) }
            selection.dragExtend(bufferPosition: Position(col: step % 80, row: 30 + step % 20))
            _ = selection.hasTextToCopy
            if let range = selection.range { XCTAssertTrue(range.end.row >= 0 && range.end.row < terminal.buffer.lines.count) }
        }
        wait(for: [done], timeout: 20)
        XCTAssertTrue(selection.active)
    }
}
#endif
