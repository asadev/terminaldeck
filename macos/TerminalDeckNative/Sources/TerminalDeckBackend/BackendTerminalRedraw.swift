import Foundation
import SwiftTerm

// 24 Dec (Asad: "Everything is drawing differently when the size is when I open something in left or right ... And
// when I close it, in any situation, it's not perfect"; his recording: doubled tables at two widths, words walking
// down the screen like stairs).
//
// Proven with a recorded Claude Code in its scrolling view (its rows live in the terminal's own scrollback):
// - It breaks every line itself, for the width it had. A terminal can only cut those rows again for another width:
//   tables lose their right edge, words split.
// - After a new size it clears and draws the visible rows only. The rows the terminal pushed up while re-wrapping
//   stay above as a second copy, once for every size a panel's animation passes through.
// - It clears a row with `CSI 2 K`; SwiftTerm keeps that row's "continues the row above" mark, so the next, wider
//   size glues rows that never belonged together (the stairs).
//
// Claude Code draws as much of the conversation as the screen has rows, though. So a new size is given in two steps:
// the new width on a very tall screen, for which it draws up to 1,000 rows of the conversation at that width, then
// the real size. What it drew replaces the same stretch of the old text; what the drawing does not have stays as it was
// (`BackendTerminalRedrawText`).

public enum BackendTerminalRedraw {
    /// The largest screen a session's keeper gives a program (`BackendPTYManager.validateDimensions`).
    static let mostRows = 1_000, mostCells = 250_000

    /// The tall screen for this width, or nil when it would show no more than the real one.
    public static func tallRows(cols: Int, rows: Int) -> Int? {
        guard cols > 0 else { return nil }
        let tall = min(mostRows, mostCells / cols)
        return tall > rows ? tall : nil
    }

    // MARK: The program's answer to a new size

    /// Splits what a program prints into plain text and its whole drawings of the screen. A drawing goes to the top,
    /// clears every row, goes to the top again and writes the rows. Claude Code puts it between the marks of a
    /// synchronized frame only when its terminal told it a name at its start; a session started while no terminal page
    /// was open never got that answer and sends the same bytes without marks (24 Dec, evening). Its end is then its own
    /// last step, the cursor going back up into the text box, or a quiet moment (`quiet`). Too early an end does no harm:
    /// output keeps its order, so what still comes is written where it belongs.
    struct Splitter: Sendable {
        enum Piece: Sendable, Equatable {
            case text(String)
            /// `clears`: how many rows it cleared, 0 for a synchronized frame that is no whole drawing.
            case drawing(String, clears: Int)
            /// It cleared the rows and went on with its small updates (a counter, a spinner) without writing them:
            /// the program takes its screen for drawn. Left out; shown, it would be an empty page with one number.
            case nothing
        }
        private enum Inside { case none, marked, bare }
        private var inside = Inside.none
        private var pending = ""
        /// An unfinished sequence at the end of the last chunk.
        private var tail = ""
        private var homes = 0, clears = 0
        private var wiped = false

        /// A drawing has begun and its end is not here yet.
        var isDrawing: Bool { inside != .none }
        /// The rows are cleared, and what it wrote since is less than this: he would see an empty page.
        private func isEmpty(_ enough: Int) -> Bool {
            inside != .none && (clears > 0 || wiped) && BackendTerminalRedraw.letters(in: pending, atMost: enough) < enough
        }
        /// What is held back at the moment, and nothing is any more. A drawing with less than `enough` letters is dropped.
        mutating func rest(enough: Int = 0) -> String { defer { self = .init() }; return isEmpty(enough) ? "" : pending + tail }
        /// Nothing came for a moment. `long`: for so long that a drawing of another shape is let go too. Never one that
        /// has only cleared the screen so far, or written less than `enough` letters: the program is stopped in the middle.
        mutating func quiet(long: Bool, enough: Int = 0) -> [Piece] {
            guard inside == .bare && homes > 1 || long && inside != .none, !isEmpty(enough) else { return [] }
            let piece = Piece.drawing(pending, clears: clears), cut = tail
            self = .init(); tail = cut
            return [piece]
        }

        mutating func feed(_ chunk: String) -> [Piece] {
            let text = Array((tail + chunk).utf8)
            tail = ""
            var out: [Piece] = [], index = 0, from = 0, home = -1
            func part(_ start: Int, _ end: Int) -> String { String(decoding: text[start..<end], as: UTF8.self) }
            func say(_ words: String) { if !words.isEmpty { out.append(.text(words)) } }
            while index < text.count {
                guard text[index] == 0x1b else { index += 1; continue }
                var end = index + 1
                if end < text.count, text[end] == 0x5b {
                    end += 1
                    while end < text.count, (0x20...0x3f).contains(text[end]) { end += 1 }
                }
                guard end < text.count else {
                    if text.count - index > 32 { index = text.count; continue }
                    if inside == .none, home >= 0, home + 3 == index { index = home } // the next chunk tells whether it is a drawing
                    break
                }
                let code = part(index, end + 1), start = index
                index = end + 1
                switch inside {
                case .none:
                    if code == "\u{1b}[?2026h" {
                        say(part(from, start)); from = start; inside = .marked; homes = 0; clears = 0; wiped = false
                    } else if code == "\u{1b}[H" {
                        home = start
                        if index == text.count { index = start; end = text.count; break } // is it a drawing? the next chunk tells
                    } else if code == "\u{1b}[2K", home >= 0, home + 3 == start {
                        say(part(from, home)); from = home; inside = .bare; homes = 1; clears = 1; wiped = false
                    }
                case .marked, .bare:
                    switch code {
                    case "\u{1b}[H", "\u{1b}[1;1H": homes += 1
                    case "\u{1b}[2K" where inside == .bare && homes > 1
                        && (start >= from + 3 ? part(start - 3, start) == "\u{1b}[H" : start == from && pending.hasSuffix("\u{1b}[H")):
                        // It begins again, for another size, and never finished the one before: that one is gone.
                        pending = "\u{1b}[H"; from = start; homes = 1; clears = 1
                    case "\u{1b}[2K": if homes == 1 { clears += 1 }
                    case "\u{1b}[2J": wiped = true
                    case "\u{1b}[?2026l" where inside == .marked:
                        pending += part(from, index)
                        out.append(clears > 0 && isEmpty(BackendTerminalRedraw.few) ? .nothing : .drawing(pending, clears: homes > 0 && wiped ? .max : clears))
                        pending = ""; from = index; inside = .none; home = -1
                    default:
                        if inside == .bare, homes > 1, code.hasPrefix("\u{1b}["), code.hasSuffix("A") {
                            pending += part(from, index)
                            out.append(isEmpty(BackendTerminalRedraw.few) ? .nothing : .drawing(pending, clears: clears))
                            pending = ""; from = index; inside = .none; home = -1
                        }
                    }
                }
                if end == text.count { break }
            }
            tail = part(min(index, text.count), text.count)
            let left = part(from, max(from, min(index, text.count)))
            if inside == .none { say(left) } else { pending += left }
            return out
        }
    }

    /// To the top and the first row cleared: how a drawing of the whole screen begins. Runs on all output.
    static func beginsDrawing(_ text: String) -> Bool { has("\u{1b}[H\u{1b}[2K", in: text) }
    /// At most six bytes held across a read boundary; ordinary output is still only searched once, not parsed here.
    static func drawingPrefix(_ text: String) -> Int {
        let head: StaticString = "\u{1b}[H\u{1b}[2K"
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return 0 }
            for length in stride(from: min(head.utf8CodeUnitCount - 1, bytes.count), through: 1, by: -1) {
                if memcmp(base + bytes.count - length, head.utf8Start, length) == 0 { return length }
            }
            return 0
        }
    }
    /// It wipes the terminal's history.
    static func wipes(_ text: String) -> Bool { has("\u{1b}[3J", in: text) }
    /// It asks to be told when its terminal is looked at, or no longer. Runs on all output.
    static func asksForFocus(_ text: String) -> Bool { has("\u{1b}[?1004", in: text) }
    /// The cursor stands in Claude Code's text box: that is what this terminal shows now. Nil: there is no text box.
    public static func isInTextBox(_ terminal: Terminal) -> Bool? {
        let rows = rows(of: terminal)
        return rows.draft.isEmpty ? nil : rows.draft.contains(rows.count - terminal.rows + terminal.buffer.y)
    }
    private static func has(_ start: StaticString, in text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in bytes.count >= start.utf8CodeUnitCount && memmem(bytes.baseAddress!, bytes.count, start.utf8Start, start.utf8CodeUnitCount) != nil }
    }

    /// Fewer letters than this on a whole screen is no page to show while a better one is known.
    static let few = 40
    /// The letters a program wrote, without its sequences, spaces and box drawing; it stops counting at `most`.
    static func letters(in text: String, atMost most: Int) -> Int {
        var text = text
        return text.withUTF8 { bytes in
            var count = 0, index = 0
            while index < bytes.count, count < most {
                let byte = bytes[index]
                index += 1
                if byte == 0x1b, index < bytes.count {
                    let kind = bytes[index]
                    index += 1
                    if kind == 0x5b { while index < bytes.count, !(0x40...0x7e).contains(bytes[index]) { index += 1 }; index += 1 }
                    else if kind == 0x5d || kind == 0x50 { while index < bytes.count, bytes[index] != 0x07, bytes[index] != 0x1b { index += 1 } }
                } else if byte > 0x20, byte < 0x7f { count += 1 }
                else if byte >= 0xc2, !(byte == 0xe2 && index < bytes.count && (0x94...0x96).contains(bytes[index])) { count += 1 }
            }
            return count
        }
    }

    // MARK: What a terminal holds

    /// A terminal's rows, oldest first, as the letters they show: spaces and box drawing are left out, so the same
    /// text reads the same at every width.
    public struct Rows: Sendable {
        /// The letters of all rows, and where each row's begin.
        let letters: [UInt32]
        let starts: [Int]
        /// This letter is the first of a word.
        let begins: [Bool]
        /// The row is a line across the screen; it has a table's upright lines.
        let ruled: [Bool], barred: [Bool]
        /// How many empty cells the row begins with; it has nothing at all, not even a line of a table.
        let indents: [Int], blank: [Bool]
        var count: Int { starts.count }
        func end(_ row: Int) -> Int { row + 1 < starts.count ? starts[row + 1] : letters.count }
        func isEmpty(_ row: Int) -> Bool { end(row) == starts[row] }

        /// How many letters follow the beginning of this row (`row`: as the terminal counts its rows).
        public func lettersAfter(row: Int) -> Int { letters.count - (row < 0 ? 0 : row < starts.count ? starts[row] : letters.count) }
        /// The last row that has at least this many letters from its beginning to the end.
        public func row(lettersAfter wanted: Int) -> Int { max(0, (starts.lastIndex { letters.count - $0 >= wanted }) ?? 0) }
    }

    public static func rows(of terminal: Terminal) -> Rows {
        var letters: [UInt32] = [], starts: [Int] = [], begins: [Bool] = [], ruled: [Bool] = [], barred: [Bool] = [], indents: [Int] = [], blank: [Bool] = []
        let cols = terminal.getDims().cols
        var index = terminal.buffer.totalLinesTrimmed
        while let line = terminal.getScrollInvariantLine(row: index) {
            index += 1
            starts.append(letters.count)
            var word = false, across = 0, upright = 0, indent = cols
            for column in 0..<min(cols, line.count) {
                guard let scalar = terminal.getCharacter(for: line[column]).unicodeScalars.first?.value else { continue }
                if indent == cols, scalar > 0x20, scalar != 0xa0 { indent = column }
                if scalar <= 0x20 || scalar == 0xa0 || (0x2500...0x259f).contains(scalar) {
                    // The empty half of a wide letter ends no word.
                    if scalar != 0 || column == 0 || line[column - 1].width != 2 { word = false }
                    if scalar == 0x2500 { across += 1 } else if scalar == 0x2502 { upright += 1 }
                    continue
                }
                letters.append(scalar); begins.append(!word); word = true
            }
            ruled.append(across >= 10 && upright == 0 && starts[starts.count - 1] == letters.count); barred.append(upright > 1)
            indents.append(indent); blank.append(indent == cols)
        }
        return Rows(letters: letters, starts: starts, begins: begins, ruled: ruled, barred: barred, indents: indents, blank: blank)
    }

    /// Where the fresh drawing begins on the old screen: how many of the old rows are above that. Both end with the same
    /// text, so the drawing's length says where to look, and its first words where exactly. It says nothing about the rows
    /// below: the program can have left some out (`staying`).
    /// `found`: the drawing's words are on the old screen; without them the cut is only where its length says.
    /// `part`: the last row above it ends with the very words that the drawing begins with, for this many letters it has more:
    /// the tall screen ends in the middle of that row (a long command in a narrow pane is several rows there, one here).
    static func place(of fresh: Rows, in old: Rows) -> (keep: Int, found: Bool, part: Staying.Part?) {
        let total = fresh.letters.count
        guard total > 0 else { return (old.count, false, nil) }
        var found = false, exact = false
        var cut = max(0, old.letters.count - total)
        // Its first rows, one by one, until one's words are found (a table's cells read in another order at another width).
        search: for row in 0..<min(40, fresh.count) where !fresh.isEmpty(row) {
            let before = fresh.starts[row]
            let key = Array(fresh.letters[before..<min(before + 48, total)])
            guard key.count >= 16 || row == 0 else { break }
            let wanted = total - before
            // A little new text can have come in between; a stretch that is on the old screen twice is longer.
            let latest = old.letters.count - min(wanted - wanted / 10, old.letters.count)
            // Commands that only differ at their end begin with the same words: the place where all of the paragraph is the same is
            // meant, and of places alike the one that the drawing's length says.
            var best: Int?, alike = 0
            let end = ((row + 1)..<fresh.count).first { fresh.blank[$0] || fresh.isMessage($0) }.map { fresh.starts[$0] } ?? total
            let farthest = max(0, old.letters.count - wanted * 3 - 20_000)
            for start in stride(from: min(latest, old.letters.count - key.count), through: farthest, by: -1)
            where old.letters[start] == key[0] && old.letters[start..<(start + key.count)].elementsEqual(key) {
                var same = key.count
                while start + same < old.letters.count, before + same < end, old.letters[start + same] == fresh.letters[before + same] { same += 1 }
                if let known = best, same < alike || same == alike && abs(old.letters.count - known - wanted) <= abs(old.letters.count - start - wanted) { continue }
                best = start; alike = same
            }
            guard let best else { continue }
            cut = max(0, best - before); found = true; exact = before == 0
            // Rows above the match can read differently at another width (Claude Code's header shortens the folder's
            // path to fit): the drawing begins where its own first row stands on the old screen.
            if row > 0, let top = (0..<row).first(where: { !fresh.isEmpty($0) }) {
                let first = fresh.letters[fresh.starts[top]..<fresh.end(top)]
                if first.count >= 12, let same = (0..<old.count).last(where: {
                    old.starts[$0] < best && old.starts[$0] + before + 400 >= best && Rows.isCut(old.text($0), first)
                }) { cut = old.starts[same] }
            }
            break search
        }
        guard cut > 0 else { return (0, found, nil) }
        // A row the cut goes through stays: a few words twice rather than any lost.
        var keep = (0..<old.count).first { old.starts[$0] >= cut && !old.isEmpty($0) } ?? old.count
        // Only near it: then the cut goes through no paragraph, whose rows are compared together.
        if !exact { while keep > 0, keep < old.count, !old.blank[keep - 1], !old.isMessage(keep) { keep -= 1 } }
        // Rows without letters just above it (a table's edge, a blank row) stay too, but for those the drawing begins with.
        var edges = (0..<fresh.count).first { !fresh.isEmpty($0) } ?? 0
        while edges > 0, keep > 0, old.isEmpty(keep - 1) { keep -= 1; edges -= 1 }
        // The words after the cut stand in the drawing right below it: without them the row and the drawing read as the whole.
        if exact, let last = (0..<keep).last(where: { !old.isEmpty($0) }), old.starts[last] < cut, cut < old.end(last), !old.barred[last],
           fresh.letters.starts(with: old.letters[cut..<old.end(last)]) { return (keep, found, .init(row: last, letters: cut - old.starts[last])) }
        return (keep, found, nil)
    }
    static func text(of terminal: Terminal, rows: [Range<Int>], width: Int, part: Staying.Part? = nil) -> String {
        rows.reduce(into: "") { $0 += text(of: terminal, from: $1.lowerBound, first: $1.upperBound, width: width, part: part) }
    }
    /// The cells of a row up to its letter number `letters` (`rows(of:)` counts them).
    private static func cells(_ line: BufferLine, letters: Int, terminal: Terminal) -> Int {
        var left = letters
        for column in 0..<min(line.count, terminal.getDims().cols) {
            guard let scalar = terminal.getCharacter(for: line[column]).unicodeScalars.first?.value,
                  scalar > 0x20, scalar != 0xa0, !(0x2500...0x259f).contains(scalar) else { continue }
            left -= 1
            if left == 0 { return column + max(1, Int(line[column].width)) }
        }
        return line.count
    }
    /// The bytes that write a terminal's first `count` rows (`from`: without those above it) on another one: a row the
    /// next one continues runs on into it, every other row ends with a line break. Colours, styles and links are kept.
    /// A coloured bar with nothing written at its end (his own messages in Claude Code) ends at `width`, so it does not
    /// run on into empty rows.
    /// `part`: of this row only its first letters.
    static func text(of terminal: Terminal, from: Int = 0, first count: Int, width: Int, part: Staying.Part? = nil) -> String {
        var out = ""
        let cols = terminal.getDims().cols, top = terminal.buffer.totalLinesTrimmed
        var offset = from
        while offset < count, let first = terminal.getScrollInvariantLine(row: top + offset) {
            var line = [first]
            while offset + line.count < count, let next = terminal.getScrollInvariantLine(row: top + offset + line.count), next.isWrapped { line.append(next) }
            offset += line.count
            let written = line.lastIndex { Self.writtenLength($0, terminal: terminal) > 0 }
                .map { $0 * cols + Self.writtenLength(line[$0], terminal: terminal) } ?? 0
            var left = max(written, min(width, (line.count - 1) * cols + BackendTerminalRemount.paintedLength(line[line.count - 1], terminal: terminal)))
            if let part, part.row == offset - 1 { left = min(left, (line.count - 1) * cols + cells(line[line.count - 1], letters: part.letters, terminal: terminal)) }
            for row in line where left > 0 {
                out += BackendTerminalRemount.cells(row, terminal: terminal, links: true, through: min(left, cols))
                left -= cols
            }
            out += "\u{1b}[0m\r\n"
        }
        return out
    }
    /// Cells up to the last character of a row.
    private static func writtenLength(_ line: BufferLine, terminal: Terminal) -> Int {
        var index = min(line.count, terminal.getDims().cols) - 1
        while index >= 0 {
            let character = terminal.getCharacter(for: line[index])
            if character != "\0", character != " " { return index + 1 }
            index -= 1
        }
        return 0
    }

    // MARK: Putting it together

    /// What the program printed after each of the two sizes.
    public struct Drawing: Sendable {
        public var cols: Int, rows: Int, tall: Int
        public var onTall = "", onReal = ""
        public init(cols: Int, rows: Int, tall: Int) { self.cols = cols; self.rows = rows; self.tall = tall }

        /// Where the drawing for the real size begins: what came before it was still for the tall screen.
        var realFrame: String.Index {
            guard let top = onReal.range(of: "\u{1b}[H\u{1b}[2") else { return onReal.startIndex }
            return onReal.range(of: "\u{1b}[?2026h", options: .backwards, range: onReal.startIndex..<top.lowerBound)?.lowerBound ?? top.lowerBound
        }

        /// A program that wipes the screen for its drawings and sends no marks: all it printed came as text (`onTall`). The
        /// last wipe begins the drawing for the real size. True when there was one before that, for the tall screen.
        mutating func splitAtWipe() -> Bool {
            guard var start = onTall.range(of: wipe, options: .backwards)?.lowerBound else { return false }
            for code in ["\u{1b}[2J", "\u{1b}[H"] where onTall[..<start].hasSuffix(code) { start = onTall.index(start, offsetBy: -code.count) }
            onReal = String(onTall[start...]); onTall = String(onTall[..<start])
            return BackendTerminalRedraw.wipes(onTall)
        }
        /// He cleared the conversation at one of the two sizes: what stands on each since its last wipe tells. `before`: it
        /// was wiped at an earlier size, that this drawing followed. Any other wipe is left out: it takes away the program's own
        /// drawing only, not what is written above that. A wipe with nothing behind it tells nothing by itself: when the real
        /// drawing came (`drewReal`), that one tells.
        mutating func leaveOutWipes(_ last: Rows, before: Bool, drewTall: Bool, drewReal: Bool) -> Bool {
            let (cleared, inReal) = isCleared(last, before: before, drewTall: drewTall, drewReal: drewReal)
            if !inReal { leaveOutWipes() }
            return cleared
        }
        /// All it printed came as text, and behind the last wipe of it is something: that is its page.
        var drewBehindWipe: Bool { onTall.range(of: wipe, options: .backwards).map { !Self.isAlone($0, in: onTall) } == true }
        /// Nothing is written behind this wipe.
        private static func isAlone(_ wiped: Range<String.Index>, in text: String) -> Bool { BackendTerminalRedraw.letters(in: String(text[wiped.upperBound...]), atMost: 1) == 0 }
        private func isCleared(_ last: Rows, before: Bool, drewTall: Bool, drewReal: Bool) -> (Bool, inReal: Bool) {
            func rows(_ sheet: Sheet) -> Rows { BackendTerminalRedraw.rows(of: sheet.terminal) }
            let frame = realFrame, first = self.onTall + self.onReal[..<frame], second = String(self.onReal[frame...])
            let screen = Sheet(cols: cols, rows: tall), wiped = first.range(of: wipe, options: .backwards)
            let above = BackendTerminalRedraw.withoutClear(first[..<(wiped?.lowerBound ?? first.endIndex)])
            let alone = drewReal && wiped.map { Self.isAlone($0, in: first) } == true
            screen.terminal.feed(text: String(above))
            let tall = rows(screen), known = tall.isFull ? nil : tall
            screen.terminal.feed(text: String(first[above.endIndex...]))
            if !alone, wiped != nil || before && drewTall, BackendTerminalRedraw.isCleared(last, now: rows(screen), tall: known) { return (true, false) }
            guard alone || before && !drewTall || BackendTerminalRedraw.wipes(second) else { return (false, false) }
            let real = Sheet(cols: cols, rows: self.rows)
            real.terminal.feed(text: second)
            let cleared = BackendTerminalRedraw.isCleared(last, now: rows(real), tall: known)
            return (cleared, cleared)
        }
        private mutating func leaveOutWipes() {
            // One with nothing behind it goes, and what the program drew before it stays: it can be nowhere else.
            while let last = onTall.range(of: wipe, options: .backwards), Self.isAlone(last, in: onTall) {
                onTall = String(BackendTerminalRedraw.withoutClear(onTall[..<last.lowerBound]))
            }
            // What was printed before the last one is known from elsewhere; here it would be pushed up and stand twice.
            if let last = onTall.range(of: wipe, options: .backwards), BackendTerminalRedraw.clearsScreen(last, in: onTall[...]) {
                onTall = "\u{1b}[H\u{1b}[2J" + onTall[last.upperBound...]
            }
            onTall = onTall.replacingOccurrences(of: wipe, with: ""); onReal = onReal.replacingOccurrences(of: wipe, with: "")
        }

        /// The program made its conversation shorter between its two drawings. Its own first rows tell: they stand at the top of
        /// the second one, so that is all of its conversation, and the first one had more than that. In a
        /// pane too low for them the second drawing looks like the end of any text: then nothing can tell.
        var isShortened: Bool {
            let first = Sheet(cols: cols, rows: tall), second = Sheet(cols: cols, rows: rows), frame = realFrame
            second.terminal.feed(text: String(onReal[frame...]))
            let below = BackendTerminalRedraw.rows(of: second.terminal)
            guard below.count <= rows, let name = below.head.first(where: { !below.isEmpty($0) }), below.frame != nil || below.text(name).starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) else { return false }
            first.terminal.feed(text: onTall + onReal[..<frame])
            let above = BackendTerminalRedraw.rows(of: first.terminal), end = (above.blank.lastIndex(of: false) ?? -1) + 1
            let begin = (0..<min(end, above.box)).last { above.text($0).elementsEqual(below.text(name)) }
            return begin.map { end - $0 > rows || BackendTerminalRedraw.hasOwn(above, $0..<above.box, than: below) } ?? above.isFull
        }

        /// The row of the tall screen that is the last one of the real screen: where the program's second drawing is
        /// the same text as its first. (Its own count of its rows includes an empty one at the end, and rows it
        /// printed in between.) Read once, before `write`.
        public private(set) var bottom = 0
        /// The second drawing does not go on from the first one: its first row, or one with rows of the first one below it, is not where
        /// that one has it, or a new row stands elsewhere there. The program can have made its conversation shorter in between, or printed
        /// more than the pane shows, a command it had run before among it. The two drawings cannot tell which.
        private(set) var isDoubtful = false
        /// Everything below the matched real page is empty or a transient status on the helper's layout.
        private(set) var removesHelperTail = false
        public mutating func findBottom() {
            let first = Sheet(cols: cols, rows: tall), second = Sheet(cols: cols, rows: rows)
            first.terminal.feed(text: onTall + onReal[..<realFrame])
            second.terminal.feed(text: String(onReal[realFrame...]))
            let above = BackendTerminalRedraw.rows(of: first.terminal), below = BackendTerminalRedraw.rows(of: second.terminal)
            let top = max(0, above.count - tall)
            let used = (top..<above.count).last { !above.isEmpty($0) }.map { $0 - top } ?? 0
            let lastText = (top..<above.count).last { !above.isEmpty($0) && !above.isStatus($0) }
            var best = (matches: 0, told: 0, bottom: used)
            func look(_ candidate: Int) {
                // Its text tells before the text box, which ends every screen: new rows above that moved it down.
                var matches = 0, told = 0
                // Its first row lands on the screen's top row, also when it draws a row more than fits.
                for here in 0..<below.count where !below.isEmpty(here) {
                    let there = top + candidate - rows + 1 + here
                    guard there >= top, there < above.count else { continue }
                    if above.letters[above.starts[there]..<above.end(there)].elementsEqual(below.letters[below.starts[here]..<below.end(here)]) { matches += 1; if here < below.box { told += 1 } }
                }
                // Of places alike the lower one: it covers no text of the first drawing.
                if (told, matches) > (best.told, best.matches) || told > 0 && told == best.told && candidate > best.bottom { best = (matches, told, candidate) }
            }
            let near = max(0, used - 4)
            for candidate in near...(used + rows) { look(candidate) }
            // A spinner can have addressed a row near the bottom of the temporary tall screen. Its blank
            // padding is not conversation history. When the usual end has no good match, find the real
            // page above it. At most 1,000 candidates, only on a completed redraw, never on live text.
            if !below.letters.isEmpty, best.matches < max(1, (0..<below.count).count(where: { !below.isEmpty($0) }) / 2) {
                // Never move above unknown text: a shorter conversation can share its old header.
                for candidate in min(near, max(0, (lastText ?? top) - top))..<near { look(candidate) }
            }
            // A drawing shorter than the screen starts at its top: nothing goes up into the history.
            bottom = best.bottom
            // One that has more rows than fit has its own beginning: `write` puts it in the place of the first one.
            isDoubtful = below.isFull && below.count <= rows && !goesOn(below, from: above, at: top + bottom - rows + 1)
            let belowPage = min(above.count, top + bottom + 1)
            removesHelperTail = best.matches > 0 && (belowPage..<above.count).allSatisfy { above.blank[$0] || above.isStatus($0) }
            if below.letters.isEmpty,
               let lastText,
               top + used - lastText >= rows,
               ((lastText + 1)..<above.count).allSatisfy({ above.blank[$0] || above.isStatus($0) }) {
                // No real page yet: its last readable text is known, even when a helper spinner far below
                // it was the last paint. Unknown text never qualifies for this trim.
                bottom = lastText - top + 1; removesHelperTail = true
            }
        }
    }

    /// The second drawing (its first row stands at `start` of the first one) goes on from the first: what it covers there stands in it
    /// too, and new rows only follow.
    private static func goesOn(_ below: Rows, from above: Rows, at start: Int) -> Bool {
        if below.head.contains(where: { below.text($0).starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) }) { return true } // all of its conversation
        let told = (0..<below.box).filter { !below.isEmpty($0) && !below.isStatus($0) }, box = above.box
        func isThere(_ row: Int) -> Bool { start + row >= 0 && start + row < above.count && above.text(start + row).elementsEqual(below.text(row)) }
        guard let first = told.first else { return true }
        guard isThere(first) else { return false }
        // The end of one paragraph can read like that of another: a row or two in common above new ones say little.
        let same = told.count(where: isThere)
        if same < 3, same < told.count { return false }
        // A short row in place of another one is a counter.
        for row in told where !isThere(row) && below.text(row).count >= 12 {
            // The row he sees being written has become longer.
            if (0..<box).contains(start + row), !above.isEmpty(start + row), !above.isStatus(start + row), !below.text(row).starts(with: above.text(start + row)) { return false }
            // The same words again, elsewhere.
            if !below.isMore(row), (0..<box).contains(where: { above.text($0).elementsEqual(below.text(row)) }) { return false }
        }
        return true
    }

    /// Wipes a terminal's history.
    static let wipe = "\u{1b}[3J"
    /// What stands before a wipe, but for the clearing of the screen that belongs to it.
    private static func withoutClear(_ text: Substring) -> Substring {
        var text = text
        for code in ["\u{1b}[2J", "\u{1b}[H", "\u{1b}[2J"] where text.hasSuffix(code) { text.removeLast(code.count) }
        return text
    }
    /// The screen is cleared too, just before or just after the wipe.
    private static func clearsScreen(_ wiped: Range<String.Index>, in text: Substring) -> Bool {
        let before = text[..<wiped.lowerBound], after = text[wiped.upperBound...]
        return before[withoutClear(before).endIndex...].contains("\u{1b}[2J") || after.hasPrefix("\u{1b}[2J") || after.hasPrefix("\u{1b}[H\u{1b}[2J")
    }
    /// Writes what the program printed, but keeps what it wiped. After a wipe it draws all of its conversation again: of
    /// that only the rows that are not here yet are added, or the same text would stand here once for each such drawing.
    static func feed(_ text: String, keepingTextOf terminal: Terminal) {
        var parts: [String] = [], from = text.startIndex, at = from
        while let wiped = text.range(of: wipe, range: at..<text.endIndex) {
            at = wiped.upperBound
            if clearsScreen(wiped, in: text[...]) { parts.append(String(withoutClear(text[from..<wiped.lowerBound]))); from = at }
        }
        parts.append(String(text[from...]))
        parts = parts.map { $0.replacingOccurrences(of: wipe, with: "") }
        terminal.feed(text: parts[0])
        for part in parts.dropFirst() {
            let drawn = Sheet(cols: terminal.cols, rows: terminal.rows, scrollback: 12_000), here = rows(of: terminal)
            drawn.terminal.feed(text: part)
            let new = news(rows(of: drawn.terminal), to: here)
            guard !new.isEmpty else { continue }
            let all = Self.text(of: terminal, first: here.box, width: terminal.cols) + "\r\n" + Self.text(of: drawn.terminal, rows: new, width: terminal.cols)
            terminal.feed(text: clear + all)
        }
    }
    /// Writes what the program printed (`width`: at so many columns, when that is more), but a drawing of its whole screen only
    /// as far as its text is not here yet: what it wrote behind one belongs to it. Another one of the same size goes over the one
    /// before, as on every screen.
    static func feed(_ texts: [(text: String, width: Int)], onceOnly terminal: Terminal) {
        var splitter = Splitter(), drawn: (sheet: Sheet, clears: Int)?
        func take() {
            guard let sheet = drawn?.sheet else { return }
            drawn = nil
            let here = rows(of: terminal), new = news(rows(of: sheet.terminal), to: here)
            guard !new.isEmpty else { return }
            let all = text(of: terminal, first: here.box, width: terminal.cols) + "\r\n" + text(of: sheet.terminal, rows: new, width: terminal.cols)
            terminal.feed(text: clear + all)
        }
        func write(_ piece: Splitter.Piece) {
            switch piece {
            case .drawing(let words, let clears) where clears > 2 && clears != .max:
                if drawn.map({ abs($0.clears - clears) > 1 }) ?? true {
                    take()
                    drawn = (Sheet(cols: terminal.cols, rows: clears > terminal.rows + 1 ? clears : terminal.rows, scrollback: 12_000), clears)
                }
                drawn?.sheet.terminal.feed(text: words)
            case .drawing(let words, _), .text(let words): (drawn?.sheet.terminal ?? terminal).feed(text: words)
            case .nothing: break
            }
        }
        for (words, width) in texts {
            for one in [terminal, drawn?.sheet.terminal].compactMap({ $0 }) where one.cols < width { one.resize(cols: width, rows: one.rows) }
            splitter.feed(words).forEach(write)
        }
        splitter.quiet(long: true).forEach(write)
        write(.text(splitter.rest()))
        take()
    }
    /// Clears the terminal, its history included, and leaves its modes (keys, mouse, paste) alone.
    public static let clear = "\u{1b}[r\u{1b}[0m\u{1b}[H\u{1b}[2J\u{1b}[3J"

    /// Writes the older rows and the drawing on a cleared terminal. `feed` writes to that same terminal.
    public static func write(_ drawing: Drawing, under older: String, on terminal: Terminal, feed: (String) -> Void) {
        let frame = drawing.realFrame
        let real = Sheet(cols: drawing.cols, rows: drawing.rows)
        real.terminal.feed(text: String(drawing.onReal[frame...]))
        if !real.terminal.isCurrentBufferAlternate, real.terminal.getScrollInvariantLine(row: real.terminal.buffer.totalLinesTrimmed + drawing.rows) != nil {
            // This redraw printed more than fits on screen. Writing it over the tall drawing only erases its
            // visible tail; its beginning has already scrolled out and would be kept a second time. Compose
            // the two explicit drawings first, then write the real one's exact cursor/layout once.
            let tall = Sheet(cols: drawing.cols, rows: drawing.tall)
            tall.terminal.feed(text: drawing.onTall + drawing.onReal[..<frame])
            let stays = staying(rows(of: tall.terminal), above: rows(of: real.terminal))
            let extra = text(of: tall.terminal, rows: stays.rows, width: drawing.cols, part: stays.part)
            terminal.resize(cols: drawing.cols, rows: drawing.rows)
            feed(clear + older + extra + BackendTerminalRemount.render(real.terminal, modes: .init(), links: true))
            return
        }
        terminal.resize(cols: drawing.cols, rows: drawing.tall)
        if !older.isEmpty { feed(older + String(repeating: "\n", count: drawing.tall - 1) + "\r") }
        feed(drawing.onTall + drawing.onReal[..<frame])
        if drawing.removesHelperTail, drawing.bottom + 1 < drawing.tall {
            // SwiftTerm correctly preserves painted rows below the cursor on shrink. A helper-only spinner
            // there would therefore preserve all its blank padding too. Only this proven empty/status tail
            // may go; any unknown text below the match still stays.
            feed("\u{1b}[\(drawing.bottom + 2);1H\u{1b}[J")
        }
        // SwiftTerm drops the rows under the cursor when a screen gets shorter, and Claude Code's cursor is in its
        // text box with its status rows below: the cursor goes to the bottom of the drawing first. The redraw that
        // follows places it again.
        let bottom = min(drawing.bottom, drawing.tall - 1)
        feed("\u{1b}[\(bottom + 1);1H" + String(repeating: "\n", count: drawing.bottom - bottom))
        terminal.resize(cols: drawing.cols, rows: drawing.rows)
        feed(String(drawing.onReal[frame...]))
    }

    /// The rows the drawing leaves on a terminal of its own.
    public static func rows(of drawing: Drawing) -> Rows {
        let sheet = Sheet(cols: drawing.cols, rows: drawing.rows)
        write(drawing, under: "", on: sheet.terminal) { sheet.terminal.feed(text: $0) }
        return rows(of: sheet.terminal)
    }

    /// A terminal nobody sees. What it answers to a program's questions is kept, not sent.
    final class Sheet: TerminalDelegate {
        private(set) var terminal: Terminal!
        private(set) var answers: [UInt8] = []
        /// `BackendTerminalKeptScreen.cut` of what it holds, and `BackendTerminalKeptScreen.bare`.
        var cut: [[UInt32]] = [], bare: String?
        /// `Drawing.isDoubtful` of what it is made of.
        var isDoubtful = false
        init(cols: Int, rows: Int, scrollback: Int = 4_000) {
            terminal = Terminal(delegate: self, options: TerminalOptions(cols: cols, rows: rows, termName: "xterm-256color", scrollback: scrollback))
        }
        func send(source: Terminal, data: ArraySlice<UInt8>) { answers += data }
        /// Only a real screen knows how large a character is.
        func windowCommand(source: Terminal, command: Terminal.WindowManipulationCommand) -> [UInt8]? {
            switch command {
            case .reportCellSizeInPixels, .reportSizeOfScreenInPixels, .reportTextAreaPixelDimension, .reportTerminalWindowPixelDimension: return []
            default: return nil
            }
        }
        var isBlank: Bool {
            terminal.buffer.yDisp == 0 && (0..<terminal.rows).allSatisfy {
                terminal.getLine(row: $0).map { BackendTerminalRemount.paintedLength($0, terminal: terminal) == 0 } ?? true
            }
        }
        func takeAnswers() -> [UInt8] { defer { answers = [] }; return answers }
        /// Its visible rows hold next to nothing, though there is text above them.
        var isEmptied: Bool {
            guard !terminal.isCurrentBufferAlternate else { return false }
            let rows = BackendTerminalRedraw.rows(of: terminal), visible = rows.lettersAfter(row: rows.count - terminal.rows)
            return visible < BackendTerminalRedraw.few && rows.letters.count > visible
        }
        /// The same text with the last of it in view: a program cleared its screen and wrote nothing (or a word) since.
        func readable() -> Sheet {
            guard isEmptied else { return self }
            let rows = BackendTerminalRedraw.rows(of: terminal)
            let sheet = Sheet(cols: terminal.cols, rows: terminal.rows)
            sheet.cut = cut
            sheet.terminal.feed(text: BackendTerminalRedraw.text(of: terminal, first: ((0..<rows.count).last { !rows.isEmpty($0) } ?? 0) + 1, width: terminal.cols))
            return sheet
        }
    }

    // MARK: What the viewers are told

    /// Written in front of what this Mac's own terminal is sent when the session has a new size: the size from here
    /// on, and whether the whole screen follows. Every terminal skips a private sequence like this one.
    static let markHead = "\u{1b}]7724;td-size;"
    public static func mark(cols: Int, rows: Int, screen: Bool) -> String { "\(markHead)\(cols);\(rows);\(screen ? 1 : 0)\u{07}" }

    /// The mark at the beginning of a chunk, and what follows it.
    public static func readMark(_ chunk: String) -> (cols: Int, rows: Int, screen: Bool, rest: String)? {
        guard chunk.hasPrefix(markHead), let end = chunk.firstIndex(of: "\u{07}") else { return nil }
        let fields = chunk[chunk.index(chunk.startIndex, offsetBy: markHead.count)..<end].split(separator: ";").compactMap { Int($0) }
        guard fields.count == 3, fields[0] > 0, fields[1] > 0 else { return nil }
        return (fields[0], fields[1], fields[2] == 1, String(chunk[chunk.index(after: end)...]))
    }

    /// A session's saved screen as another device is sent it. One that has the session open already (`again`) may write
    /// it under what it shows (the web version does): it begins with a full reset, which every terminal follows.
    static func history(_ screen: String, again: Bool) -> String { again ? "\u{1b}c" + screen : screen }

    /// The rows of `terminal` that this whole screen does not have, as bytes to write above it: a
    /// viewer that has been open for long can hold more history than the session's own saved screen.
    public static func older(in terminal: Terminal, than screen: String, cols: Int, rows: Int) -> String {
        let sheet = Sheet(cols: cols, rows: rows)
        sheet.terminal.feed(text: screen)
        return text(of: terminal, rows: older(Self.rows(of: terminal), than: Self.rows(of: sheet.terminal)), width: cols)
    }
    /// `screen` (what follows a mark) with those older rows above it. They are written after the screen's own clearing,
    /// which wipes the history too, and pushed up out of sight, so the screen still begins at the top row.
    public static func text(of screen: String, under older: String, rows: Int) -> String {
        guard !older.isEmpty else { return screen }
        let rest = screen.hasPrefix(clear) ? String(screen.dropFirst(clear.count)) : screen
        return clear + older + String(repeating: "\n", count: max(0, rows - 1)) + "\u{1b}[H" + rest
    }
}

/// One session getting a new size, from the tall screen to its finished saved screen. It takes the program's drawings
/// out of its output; everything else (`live`) may be shown meanwhile. Its owner calls it on one queue, in the order
/// things happen, gives the sizes it asks for and keeps the time; only what `compose` returns may run elsewhere.
final class BackendTerminalRedrawFlow: @unchecked Sendable {
    enum Action: Equatable {
        case none
        /// Give the program this size and call `timedOut` after `wait` ms unless something else came first.
        case give(cols: Int, rows: Int, wait: Int)
        /// All that comes is here.
        case end
    }
    /// Milliseconds. Claude Code draws in 5 to 50; these are for a program that is busy or stopped for a moment.
    struct Times: Sendable {
        /// Nobody waits longer than this for a screen: then the plain result is shown and the clean one follows.
        var hold = 1_000
        var tall = 20_000, real = 10_000
        /// 26 Dec (his log: after an app start "drawn too late after 20 s", "made good after 25 s", each time): the first tall
        /// size went unanswered although the program answers every later one at once. After this long it is given a tall
        /// screen one row lower, which it hears of anew. A program that is only slow keeps all of `tall` to draw.
        var nudge = 3_000
        /// Without marks: this long after the last piece a drawing is taken as complete.
        var quiet = 150
        /// The same for a drawing of a shape not known here: nothing is held back longer.
        var long = 1_000
        /// A slow session lets the next one begin after this.
        var turn = 4_000
        /// A session that answered too late is asked again, once it prints again.
        var again = [5_000, 30_000, 120_000]
        /// A size that did not reach the program is given again after these; the last one repeats.
        var lost = [1_000, 2_000, 5_000, 10_000, 30_000]
        /// The session host can still carry out a call nobody waits for any more, after a newer one: the program's size
        /// is looked at again after these.
        var late = [5_000, 20_000, 60_000, 180_000]
    }

    private enum Phase { case waiting, tall, real, ended }
    private var phase = Phase.waiting
    private let times: Times
    /// The clean screen from before the change, and the one shown now when that is another (an earlier try failed).
    let base: BackendTerminalKeptScreen
    private let current: BackendTerminalKeptScreen?
    private(set) var modes: BackendTerminalModes
    private var drawing: BackendTerminalRedraw.Drawing
    private var splitter = BackendTerminalRedraw.Splitter()
    /// Answers what the program asks of its terminal while nothing is shown (Claude Code asks after every new size).
    private var asked: BackendTerminalRedraw.Sheet
    /// All it printed but its drawings.
    private var printed = ""
    /// What came in after both drawings: written after the finished screen.
    private(set) var late = ""
    private(set) var drewTall = false, drewReal = false
    /// It cleared the screen and wrote next to nothing until its time ran out: its rows can still come, or never.
    private(set) var stopped = false
    /// The program wiped its history: his /clear, or only for a drawing of its own (`BackendTerminalRedraw.isCleared`).
    private var cleared = false
    /// It did so before it was given the size of this try: what it drew then is not here any more.
    private var clearedBefore = false
    /// Another size that came before this one was drawn.
    private var wanted: (cols: Int, rows: Int, tall: Int)?
    /// Tells a timer of an earlier step from this one's.
    private(set) var step = 0
    /// Counts what came in, for the quiet moment.
    private(set) var pieces = 0

    var cols: Int { drawing.cols }
    var rows: Int { drawing.rows }
    var isWaiting: Bool { phase == .waiting }
    var hasEnded: Bool { phase == .ended }
    var isDrawing: Bool { phase != .ended && splitter.isDrawing }

    init(base: BackendTerminalKeptScreen, current: BackendTerminalKeptScreen?, modes: BackendTerminalModes, cols: Int, rows: Int, tall: Int, times: Times = .init()) {
        self.base = base; self.current = current; self.modes = modes; self.times = times
        drawing = .init(cols: cols, rows: rows, tall: tall)
        asked = .init(cols: cols, rows: rows, scrollback: 0)
    }

    /// A whole drawing arrived without a requested resize. It has the same replacement boundary as a managed
    /// drawing, without asking the program to draw again. A late tall drawing still asks for the real size.
    static func capturing(_ base: BackendTerminalKeptScreen, times: Times) -> BackendTerminalRedrawFlow {
        let flow = BackendTerminalRedrawFlow(base: base, current: nil, modes: base.open().modes,
            cols: base.cols, rows: base.rows, tall: BackendTerminalRedraw.tallRows(cols: base.cols, rows: base.rows) ?? base.rows, times: times)
        flow.phase = .real
        return flow
    }

    func begin() -> Action {
        phase = .tall; step += 1; nudged = times.nudge >= times.tall
        return .give(cols: drawing.cols, rows: drawing.tall, wait: min(times.nudge, times.tall))
    }
    /// Before `begin`, when the program is asked once more: what came after the drawings of the try before was written for those and is in
    /// the next ones. Only its end can be the beginning of something. What it asked of its terminal is answered.
    func skip(_ text: String) -> [UInt8] {
        modes.scan(Array(text.utf8))
        for part in splitter.feed(text) { switch part { case .text(let text), .drawing(let text, _): asked.terminal.feed(text: text); case .nothing: break } }
        return asked.takeAnswers()
    }
    /// All it printed, when it drew nothing.
    var undrawn: String { printed + late }
    /// The tall size was given a second time, one row lower (`Times.nudge`).
    private var nudged = false

    /// The program printed this. `answer`: what a terminal answers to it, to be typed into the session when no
    /// terminal shows `live`.
    func received(_ text: String) -> (action: Action, answer: [UInt8], live: String) {
        if phase == .ended { late += text; return (.none, [], text) }
        modes.scan(Array(text.utf8)); pieces += 1
        let taken = take(splitter.feed(text))
        return (taken.action, asked.takeAnswers(), taken.live)
    }
    /// Nothing came for `quiet` ms, or for `long` ones.
    func quiet(pieces seen: Int, long: Bool) -> (action: Action, live: String) {
        guard seen == pieces, phase != .ended else { return (.none, "") }
        guard splitter.isDrawing else { return (.none, "") }
        return take(splitter.quiet(long: long, enough: enough))
    }

    /// How much a drawing without an end must have written to be taken for one: half of what the same rows had on the
    /// tall screen; without that, a few lines (or all there was, in a short session).
    private var enough: Int {
        if phase == .real, drewTall {
            var lines = 0
            let end = drawing.onTall.utf8.reversed().prefix { if $0 == 0x0a { lines += 1 }; return lines < drawing.rows }.count
            return BackendTerminalRedraw.letters(in: String(decoding: drawing.onTall.utf8.suffix(end), as: UTF8.self), atMost: .max) / 2
        }
        if cleared { return 0 }
        var known = 0
        for text in [base.screen] + base.since where known < 120 { known += BackendTerminalRedraw.letters(in: text, atMost: 120 - known) }
        return known
    }

    private func take(_ parts: [BackendTerminalRedraw.Splitter.Piece]) -> (action: Action, live: String) {
        var action = Action.none, live = ""
        for part in parts {
            // What comes after the last drawing goes to the terminals, which answer it themselves.
            if phase != .ended { switch part { case .text(let text), .drawing(let text, _): asked.terminal.feed(text: text); case .nothing: break } }
            switch part {
            case .nothing: // no use waiting for the rest: the next size makes it draw, or the next try
                if phase == .waiting || phase == .ended { continue }
                if wanted != nil { action = restart() } else if phase == .tall { action = giveReal() } else { stopped = true; end(); action = .end }
            case .text(let text):
                // A provisional real-size view does not have the tall helper's layout. Its cursor updates
                // stay with that drawing until the real page replaces it; ordinary text is still retained.
                if !drewTall || phase == .ended { live += text }
                plain(text)
            case .drawing(let text, let clears):
                if phase == .ended { live += text; late += text; continue }
                // Rows cleared tell which size it is for; a wiped screen does not say, so the last size given counts.
                let whole = clears > 0 && phase != .waiting
                let forTall = whole && (clears == .max ? phase == .tall : clears >= drawing.tall - 1)
                let forReal = whole && !forTall && phase == .real && clears >= drawing.rows - 1
                guard forTall || forReal else {
                    // One for an earlier size, late: the program draws again for this one. Shown, it would be a copy.
                    if clears > 2, clears != .max { continue }
                    if !drewTall { live += text }
                    plain(text); continue
                }
                if wanted != nil {
                    if BackendTerminalRedraw.wipes(text) { cleared = true }
                    action = restart(); continue
                }
                // A wipe in a frame of its own: its rows are still to come, and only they tell what it was for (`Drawing.isCleared`).
                if forReal, BackendTerminalRedraw.wipes(text), BackendTerminalRedraw.letters(in: text, atMost: 1) == 0 {
                    plain(["\u{1b}[?2026h", "\u{1b}[?2026l"].reduce(text) { $0.replacingOccurrences(of: $1, with: "") }); continue
                }
                if forTall {
                    drawing.onTall += text; drewTall = true
                    action = giveReal()
                } else {
                    drawing.onReal = text; drewReal = true
                    end(); action = .end
                }
            }
        }
        return (action, live)
    }
    private func plain(_ text: String) {
        // In order: what comes before the drawing for the real size was still written on the tall screen.
        if phase == .ended { late += text; return }
        drawing.onTall += text; printed += text
        if BackendTerminalRedraw.wipes(text) { cleared = true }
    }

    func timedOut(step timed: Int) -> Action {
        guard timed == step else { return .none }
        if wanted != nil { return restart() }
        switch phase {
        case .tall where !nudged:
            nudged = true; step += 1
            if !splitter.isDrawing, drawing.tall - 1 > drawing.rows { drawing.tall -= 1 }
            return .give(cols: drawing.cols, rows: drawing.tall, wait: times.tall - times.nudge)
        case .tall: return giveReal()
        case .real: end(); return .end
        case .waiting, .ended: return .none
        }
    }

    private func giveReal() -> Action {
        phase = .real; step += 1
        return .give(cols: drawing.cols, rows: drawing.rows, wait: times.real)
    }
    private func end() { phase = .ended; step += 1 }

    /// Another size before this one was finished: from the beginning for that size, as soon as the program has drawn
    /// for the one it was given last (or its time ran out), so a drawing is never taken for another size's. False once
    /// it has ended: the new size is then a change of its own.
    func change(cols: Int, rows: Int, tall: Int) -> Bool {
        switch phase {
        case .ended: return false
        case .waiting: fresh(cols, rows, tall)
        // Only the height is another: the program has this very tall screen already and would not draw for it again.
        case .tall where cols == drawing.cols && tall == drawing.tall:
            wanted = nil; drawing.rows = rows; asked.terminal.resize(cols: cols, rows: rows)
        case .tall, .real: wanted = (cols, rows, tall)
        }
        return true
    }
    private func fresh(_ cols: Int, _ rows: Int, _ tall: Int) {
        if BackendTerminalRedraw.wipes(drawing.onTall) || BackendTerminalRedraw.wipes(drawing.onReal) { cleared = true }
        drewTall = false; drewReal = false; clearedBefore = cleared
        drawing = .init(cols: cols, rows: rows, tall: tall)
        asked = .init(cols: cols, rows: rows, scrollback: 0)
    }
    private func restart() -> Action {
        guard let next = wanted else { return .none }
        wanted = nil
        fresh(next.cols, next.rows, next.tall)
        return begin()
    }

    /// The program ended, or took the whole screen for itself: what is here is all there is. Gives what was held back
    /// of a drawing that never became whole; nil when it had ended already.
    func stop() -> String? {
        guard phase != .ended else { return nil }
        let rest = splitter.rest(enough: modes.alternate == true ? 0 : enough)
        if let next = wanted { wanted = nil; fresh(next.cols, next.rows, next.tall) }
        plain(rest); end()
        return rest
    }
    /// Once it has ended: what was still held back (the beginning of something newer, or of a drawing that stopped).
    /// A drawing that stopped after clearing the screen is left out: the text from before stays, and it is asked again.
    func takeRest() -> String {
        let held = splitter.isDrawing && !drewReal
        let rest = splitter.rest(enough: held ? enough : 0)
        if held, rest.isEmpty { stopped = true }
        late += rest
        return rest
    }

    /// Makes the screen from what is here so far, away from the queue. No old copy can be in it: a drawing replaces its
    /// stretch of the text from before the change, whichever size it was for. `measure`: nil when nothing was drawn.
    func compose() -> @Sendable () -> Made {
        let base = base, current = current, printed = printed, modes = modes
        let before = clearedBefore, wiped = cleared || BackendTerminalRedraw.wipes(drawing.onTall) || BackendTerminalRedraw.wipes(drawing.onReal)
        var drewTall = drewTall, drewReal = drewReal
        var drawn = drawing
        if wiped, !drewTall, !drewReal, drawn.drewBehindWipe { (drewTall, drewReal) = (drawn.splitAtWipe(), true) }
        return { [drawing = drawn, drewTall, drewReal] in
            guard drewTall || drewReal else {
                var sheet = (current ?? base).open().sheet
                sheet.terminal.resize(cols: drawing.cols, rows: drawing.rows)
                BackendTerminalRedraw.feed(printed, keepingTextOf: sheet.terminal)
                if sheet.isEmptied {
                    // What it printed since is no page: his last text without it.
                    sheet = (current ?? base).open().sheet
                    sheet.terminal.resize(cols: drawing.cols, rows: drawing.rows)
                }
                sheet = sheet.readable()
                sheet.bare = current?.bareScreen(adding: printed)
                return (sheet, modes, nil, nil)
            }
            var drawing = drawing, cleared = false
            if wiped {
                cleared = drawing.leaveOutWipes(BackendTerminalRedraw.rows(of: (current ?? base).open().sheet.terminal), before: before, drewTall: drewTall, drewReal: drewReal)
            }
            func put(_ drawing: BackendTerminalRedraw.Drawing, on base: BackendTerminalKeptScreen, _ current: BackendTerminalKeptScreen?, _ printed: String,
                     drewTall: Bool, drewReal: Bool) -> Made {
                Self.put(drawing, on: base, current: current, printed: printed, modes: modes, cleared: cleared, drewTall: drewTall, drewReal: drewReal)
            }
            var made: Made?
            if !drewTall || !drewReal || cleared || !drawing.isShortened {
                let one = put(drawing, on: base, current, printed, drewTall: drewTall, drewReal: drewReal)
                guard drewTall, drewReal, !cleared, one.sheet.isDoubtful else { return one }
                made = one
            }
            // The second drawing is of another, shorter conversation: the first one is text from before it like any other, and
            // what the second has of that (a tool with its title) goes, the rest stays. Put on top of each other it stood twice.
            var first = drawing, second = BackendTerminalRedraw.Drawing(cols: drawing.cols, rows: drawing.rows, tall: drawing.rows)
            let frame = drawing.realFrame
            first.onTall += drawing.onReal[..<frame]; first.onReal = ""; second.onReal = String(drawing.onReal[frame...])
            let tall = put(first, on: base, current, printed, drewTall: true, drewReal: false).sheet
            let shown = BackendTerminalKeptScreen(cols: drawing.cols, rows: drawing.rows,
                                                  screen: BackendTerminalRemount.render(tall.terminal, modes: modes, links: true), cut: tall.cut)
            // For another pair of drawings: what the second one had is in the first of those.
            if let made { return (made.sheet, made.modes, made.measure, shown) }
            return put(second, on: shown, nil, "", drewTall: false, drewReal: true)
        }
    }
    /// `again`: the two drawings do not tell how they belong together (`Drawing.isDoubtful`); the screen to start from when the program
    /// is asked for both once more. All of the conversation it has by then is in the first of them.
    typealias Made = (sheet: BackendTerminalRedraw.Sheet, modes: BackendTerminalModes, measure: BackendTerminalRedraw.Measure?, again: BackendTerminalKeptScreen?)
    /// A drawing on the text from before it. `cleared`: he cleared the conversation in it.
    private static func put(_ drawing: BackendTerminalRedraw.Drawing, on base: BackendTerminalKeptScreen, current: BackendTerminalKeptScreen?, printed: String,
                            modes: BackendTerminalModes, cleared: Bool, drewTall: Bool, drewReal: Bool) -> Made {
        var drawing = drawing
        if !drewTall { drawing.tall = drawing.rows }
        drawing.findBottom()
        let fresh = BackendTerminalRedraw.rows(of: drawing)
        let sheet = base.open().sheet, terminal = sheet.terminal!
        let old = BackendTerminalRedraw.rows(of: terminal)
        var older = "", cut: [[UInt32]] = [], measure = BackendTerminalRedraw.Measure(old: old.count, drawing: fresh.count)
        /// `whole`: something else follows these rows, not the drawing itself.
        func keep(_ rows: BackendTerminalRedraw.Rows, of terminal: Terminal, whole: Bool = false) {
            let staying = BackendTerminalRedraw.staying(rows, above: fresh, cut: base.cut)
            cut = staying.cut
            older = BackendTerminalRedraw.text(of: terminal, rows: staying.rows, width: drawing.cols, part: whole ? nil : staying.part)
            measure.old = rows.count
            measure.kept = staying.count; measure.copies = staying.copies; measure.found = staying.found
        }
        // What came after that screen, before this redraw and while it waited: the program can have made its
        // conversation shorter since, so not all of it is in the drawing. After his /clear only what is newer than that.
        // When it cleared in one of its drawings, that drawing has all of it.
        if cleared ? BackendTerminalRedraw.wipes(printed) : current != nil || BackendTerminalRedraw.letters(in: printed, atMost: 1) > 0 {
            // With room for more rows than a session keeps: in a long one the oldest rows would fall out here, and it
            // would no longer have all of the older screen. Without the copies that the program's own late drawings put there.
            let bare = cleared ? nil : current?.withoutCopies(scrollback: 12_000, adding: printed, width: drawing.cols)
            let later = (bare ?? (current ?? base).open(scrollback: 12_000).sheet).terminal!
            // Never narrower: that would cut the rows it has.
            if later.cols < drawing.cols { later.resize(cols: drawing.cols, rows: later.rows) }
            if cleared { later.feed(text: printed) } else if bare == nil { BackendTerminalRedraw.feed(printed, keepingTextOf: later) }
            let laterRows = BackendTerminalRedraw.rows(of: later)
            if !cleared, BackendTerminalRedraw.added(old, to: laterRows, above: fresh).rows == 0 {
                // It still has all of the older screen: only it is asked. The older one does not know the newest part,
                // and a tool there with the same title as one in the drawing would be taken for that newer one.
                keep(laterRows, of: later)
            } else {
                let before = cleared ? BackendTerminalRedraw.rows(of: BackendTerminalRedraw.Sheet(cols: drawing.cols, rows: drawing.rows).terminal) : old
                let added = BackendTerminalRedraw.added(laterRows, to: before, above: fresh)
                if !cleared { keep(old, of: terminal, whole: !added.stays.isEmpty) }
                older += BackendTerminalRedraw.text(of: later, rows: added.stays, width: drawing.cols)
                measure.old += added.rows; measure.kept += added.stays.reduce(0) { $0 + $1.count }
            }
        } else if !cleared {
            keep(old, of: terminal)
        }
        terminal.feed(text: BackendTerminalRedraw.clear)
        terminal.resize(cols: drawing.cols, rows: drawing.rows)
        BackendTerminalRedraw.write(drawing, under: older, on: terminal) { terminal.feed(text: $0) }
        sheet.cut = cut; sheet.isDoubtful = drawing.isDoubtful
        return (drewReal || cleared ? sheet : sheet.readable(), modes, measure, nil)
    }
}

/// A session's clean saved screen, kept by the app: the bytes of the finished screen and what was printed since. The
/// session host's own copy cannot be used for this: an older host cuts its rows again at every new size.
struct BackendTerminalKeptScreen: Sendable {
    static let mostSince = 1_500_000
    var cols: Int, rows: Int
    var screen: String
    private(set) var since: [String] = []
    private(set) var sinceBytes = 0
    /// The letters of the older rows that a narrow drawing had only cut at its edge (`BackendTerminalRedraw.Staying`).
    var cut: [[UInt32]] = []
    /// `screen` without the copies that late drawings left in it; nil: there are none.
    private(set) var bare: String?

    init(cols: Int, rows: Int, screen: String, since: String = "", cut: [[UInt32]] = [], bare: String? = nil) {
        self.cols = cols; self.rows = rows; self.screen = screen; self.cut = cut; self.bare = bare
        if !since.isEmpty { add(since) }
    }
    mutating func add(_ text: String) { since.append(text); sinceBytes += text.utf8.count }

    /// It as a terminal, and the modes the program has on.
    func open(scrollback: Int = 4_000) -> (sheet: BackendTerminalRedraw.Sheet, modes: BackendTerminalModes) {
        let sheet = BackendTerminalRedraw.Sheet(cols: cols, rows: rows, scrollback: scrollback)
        var modes = BackendTerminalModes()
        sheet.cut = cut
        for text in [screen] + since { sheet.terminal.feed(text: text); modes.scan(Array(text.utf8)) }
        return (sheet, modes)
    }
    /// The same text with `printed` (written at `width` columns) behind it, for a redraw that asks what of it stays. A drawing
    /// the program sent when nobody waited for it any more was written under rows it has as well, so they stand twice in the
    /// screen it shows. Which bytes are such a drawing is known, not guessed: only what it has and this screen has not is added
    /// here. Nil: it is just what `open` gives.
    func withoutCopies(scrollback: Int, adding printed: String = "", width: Int = 0) -> BackendTerminalRedraw.Sheet? {
        let text = since.joined()
        // His /clear takes what stands above it, as ever.
        guard bare != nil || BackendTerminalRedraw.beginsDrawing(text), !BackendTerminalRedraw.wipes(text), !BackendTerminalRedraw.wipes(printed) else { return nil }
        let sheet = BackendTerminalRedraw.Sheet(cols: cols, rows: rows, scrollback: scrollback)
        sheet.terminal.feed(text: bare ?? screen)
        BackendTerminalRedraw.feed([(text, 0), (printed, width)], onceOnly: sheet.terminal)
        return sheet
    }
    /// `bare` of the screen that is made of this one, all that was printed in it. It ends as that one does, with the program's
    /// text box and the cursor in it, for what is printed next; nil without them: then the copies stay.
    func bareScreen(adding printed: String = "") -> String? {
        guard let sheet = withoutCopies(scrollback: 4_000, adding: printed) else { return nil }
        let whole = open().sheet
        whole.terminal.feed(text: printed)
        let kept = BackendTerminalRedraw.rows(of: sheet.terminal), shown = BackendTerminalRedraw.rows(of: whole.terminal), cursor = whole.terminal.getCursorLocation()
        let end = (shown.blank.lastIndex(of: false) ?? -1) + 1, at = shown.count - whole.terminal.rows + cursor.y
        guard shown.box < end, (shown.box..<end).contains(at) else { return nil }
        // Without a box of its own its text ends with the screen's empty rows.
        let above = kept.box < kept.count ? kept.box : min(kept.count, (kept.blank.lastIndex(of: false) ?? -1) + 2)
        return BackendTerminalRedraw.text(of: sheet.terminal, first: above, width: cols)
            + BackendTerminalRedraw.text(of: whole.terminal, from: shown.box, first: end, width: cols)
            + "\u{1b}[\(end - at)A" + (cursor.x > 0 ? "\u{1b}[\(cursor.x)C" : "")
    }
    func render() -> String {
        guard !since.isEmpty else { return screen }
        let (sheet, modes) = open()
        return BackendTerminalRemount.render(sheet.terminal, modes: modes, links: true)
    }
    /// It for a viewer that opens the session now: never an empty page while there is text above it.
    func shown() -> String {
        guard !since.isEmpty else { return screen }
        let (sheet, modes) = open()
        return BackendTerminalRemount.render(sheet.readable().terminal, modes: modes, links: true)
    }
    /// The same screen after `pressed` (the first `count` pieces of what was printed) was written into it.
    mutating func press(_ pressed: String, bare: String?, count: Int) {
        screen = pressed; self.bare = bare; since.removeFirst(min(count, since.count))
        sinceBytes = since.reduce(0) { $0 + $1.utf8.count }
    }
}
