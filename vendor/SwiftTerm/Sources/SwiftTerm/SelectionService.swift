//
//  SelectionService.swift
//  iOS
//
//  Created by Miguel de Icaza on 3/5/20.
//  Copyright © 2020 Miguel de Icaza. All rights reserved.
//

import Foundation

/**
 * Tracks the selection state in the terminal, the selection is determined by the `active`
 * property, and if that is true, then the `start` and `end` represents offsets within
 * the terminal's buffer.  They are guaranteed to be ordered.
 */
public class SelectionService: CustomDebugStringConvertible {
    var terminal: Terminal
    
    public init (terminal: Terminal)
    {
        self.terminal = terminal
        _active = false
        _pivot = Position(col: 0, row: 0)
        terminal.register (selection: self)
    }

    /**
     * Translates the selection when the terminal shifts lines in place: a
     * scroll region, a full scrollback that throws its first row away, or a
     * cleared history.  Rows outside `top...bottom` keep their position.
     *
     * Terminal Deck: an end that leaves the region stops at its edge.  Only
     * when no selected row is left does the selection end, and its text stays
     * available for Copy (`textToCopy`).
     */
    func adjustForInPlaceScroll (top: Int, bottom: Int, lines: Int)
    {
        lock.lock ()
        defer { lock.unlock () }
        guard _active, lines != 0 else {
            return
        }
        if let kept, kept.buffer !== terminal.displayBuffer {
            // The selection belongs to the other screen, whose rows did not move.
            return
        }

        let (first, last) = ordered ()
        guard first.row <= bottom && last.row >= top else {
            return
        }
        let firstMoves = first.row >= top
        let lastMoves = last.row <= bottom
        let gone = (lastMoves && last.row - lines < top) || (firstMoves && first.row - lines > bottom)
        if gone && !_dragging {
            endKeepingText ()
            return
        }

        let lastCol = max (0, terminal.cols - 1)
        func moved (_ position: Position) -> Position {
            guard position.row >= top && position.row <= bottom else {
                return position
            }
            let row = position.row - lines
            if row < top { return Position (col: 0, row: top) }
            if row > bottom { return Position (col: lastCol, row: bottom) }
            return Position (col: position.col, row: row)
        }

        let keptIsCurrent = isCurrent (kept)
        if firstMoves {
            kept?.firstRow -= lines
        }
        _start = moved (_start)
        _end = moved (_end)
        _pivot = _pivot.map (moved)
        wordSelectionAnchor = wordSelectionAnchor.map { (moved ($0.start), moved ($0.end)) }
        rowSelectionAnchor = rowSelectionAnchor.map { moved (Position (col: 0, row: $0)).row }
        if keptIsCurrent {
            kept?.start = _start
            kept?.end = _end
        }
        notify ()
    }

    /**
     * Rows were shifted only within a range of columns, which happens when
     * margin mode narrows the scrolled area (DECSLRM).  A selection cannot be
     * represented as partially shifted.
     *
     * Terminal Deck: when its text is kept, the comparison after the frame
     * decides (`frameDrawn`); without it, it is dropped.
     */
    func invalidateForColumnRestrictedScroll (top: Int, bottom: Int, left: Int, right: Int)
    {
        lock.lock ()
        defer { lock.unlock () }
        guard _active, kept == nil else {
            return
        }

        let (first, last) = ordered ()
        guard first.row <= bottom && last.row >= top else {
            return
        }
        // A single-row selection that sits entirely outside the margin columns
        // is unaffected; anything spanning rows crosses them by definition.
        if first.row == last.row && (last.col < left || first.col > right) {
            return
        }
        selectNone ()
    }

    // MARK: Terminal Deck: a selection outlives the output

    /// Output may arrive on another thread than the one that draws and handles
    /// the mouse, and it moves the selection (a full scrollback).  Everything
    /// below is read and written under this lock.
    private let lock = NSRecursiveLock ()

    /// The text that is highlighted, row by row, as it stood when output came.
    private final class KeptText {
        struct Row {
            let text: String
            let isWrapped: Bool
            let hasContent: Bool
            let startCol: Int
            let endCol: Int
            /// The line and its generation the text was last compared with.
            var line: BufferLine
            var generation: UInt64
            var stands: Bool
            /// Found erased while the selection was changed: the program is likely printing it again.
            var erasedAt: UInt64?
            var isBlank: Bool { !text.contains { $0 != " " } }
        }
        weak var buffer: Buffer?
        /// The selection these rows were taken for, moved along with it.
        var start, end: Position
        /// Where the first row stands now; below zero when it was thrown away.
        var firstRow: Int
        var rows: [Row]
        /// Taken while the program was in the middle of a synchronized frame.
        let midFrame: Bool

        init (buffer: Buffer, start: Position, end: Position, firstRow: Int, rows: [Row], midFrame: Bool) {
            self.buffer = buffer
            self.start = start
            self.end = end
            self.firstRow = firstRow
            self.rows = rows
            self.midFrame = midFrame
        }
    }
    private var kept: KeptText?
    /// What was highlighted when the program took the text away.
    private var remembered: String?
    /// Since when the highlighted text is no longer on the rows.
    private var missingSince: UInt64?

    /// How long the text may be away before the highlight goes: a program that
    /// erases its block and prints it again can be drawn half way.
    static let grace: UInt64 = 250_000_000
    /// A frame changes the screen, never old history: of a larger selection only
    /// the last rows are compared.
    static let comparedRows = 2_000
    /// Rows whose text had to be read, for the tests.
    private(set) var rowsRead = 0

    private var _dragging = false
    /// The pointer or finger is still selecting: nothing ends the selection now.
    public var dragging: Bool {
        get { lock.lock (); defer { lock.unlock () }; return _dragging }
        set { lock.lock (); defer { lock.unlock () }; _dragging = newValue }
    }

    /// There is something for Copy to take: a selection, or the text of one
    /// that the program's output has overwritten.
    public var hasTextToCopy: Bool {
        lock.lock ()
        defer { lock.unlock () }
        return _active || remembered != nil
    }

    /// Exactly what is, or was last, highlighted; nil when that is nothing.
    public var textToCopy: String? {
        lock.lock ()
        defer { lock.unlock () }
        guard _active || remembered != nil else {
            return nil
        }
        let text = getSelectedText ()
        return text.isEmpty ? nil : text
    }

    private func ordered () -> (first: Position, last: Position) {
        Position.compare (_start, _end) == .after ? (_end, _start) : (_start, _end)
    }

    /// The current range in one piece, for drawing.
    var range: (start: Position, end: Position)? {
        lock.lock ()
        defer { lock.unlock () }
        return _active ? (_start, _end) : nil
    }

    private func isCurrent (_ kept: KeptText?) -> Bool {
        guard let kept else { return false }
        return kept.start == _start && kept.end == _end
    }

    private func forgetText () {
        kept = nil
        remembered = nil
        missingSince = nil
    }

    private func readRow (_ row: Int, startCol: Int, endCol: Int, in buffer: Buffer) -> KeptText.Row {
        rowsRead += 1
        let line = buffer.lines [row]
        return KeptText.Row (
            text: terminal.translateBufferLineToString (buffer: buffer, line: row, start: startCol, end: endCol),
            isWrapped: line.isWrapped, hasContent: line.hasAnyContent (),
            startCol: startCol, endCol: endCol, line: line, generation: line.generation, stands: true)
    }

    /// Called before anything can change the text under the selection. Rows that
    /// were read before and did not change are not read again.
    func keepText () {
        lock.lock ()
        defer { lock.unlock () }
        let buffer = terminal.displayBuffer
        guard _active, !isCurrent (kept) else {
            return
        }
        let (first, last) = ordered ()
        let old = kept?.buffer === buffer ? kept : nil
        let now = DispatchTime.now ().uptimeNanoseconds
        kept = nil
        missingSince = nil
        guard first.row >= 0, first.row < buffer.lines.count else {
            return
        }
        var rows: [KeptText.Row] = []
        if first != last {
            let lastRow = min (last.row, buffer.lines.count - 1)
            rows.reserveCapacity (lastRow - first.row + 1)
            for row in first.row...lastRow {
                let startCol = row == first.row ? first.col : 0
                let endCol = row == lastRow ? last.col : -1
                var before: KeptText.Row?
                var hadText = false
                if let old, row >= old.firstRow, row - old.firstRow < old.rows.count {
                    let candidate = old.rows [row - old.firstRow]
                    hadText = !candidate.isBlank
                    if candidate.startCol == startCol && candidate.endCol == endCol {
                        before = candidate
                    }
                }
                let line = buffer.lines [row]
                if let before, before.stands, before.line === line, before.generation == line.generation {
                    rows.append (before)
                    continue
                }
                var current = readRow (row, startCol: startCol, endCol: endCol, in: buffer)
                if var before, current.isBlank, !before.isBlank, now < (before.erasedAt ?? now) + Self.grace {
                    before.erasedAt = before.erasedAt ?? now
                    before.stands = false
                    before.line = line
                    before.generation = line.generation
                    rows.append (before)
                } else {
                    if current.isBlank && hadText { current.erasedAt = now }
                    rows.append (current)
                }
            }
        }
        kept = KeptText (buffer: buffer, start: _start, end: _end, firstRow: first.row, rows: rows,
                         midFrame: terminal.synchronizedOutputActive)
    }

    /**
     * Called after a whole frame.  The selection stays while its text stands on
     * its rows; when most of it has been gone for `grace`, the highlight ends
     * and the text is remembered for Copy.
     *
     * Returns how many nanoseconds later it has to be looked at again, or nil.
     */
    func frameDrawn (now: UInt64 = DispatchTime.now ().uptimeNanoseconds) -> UInt64? {
        lock.lock ()
        defer { lock.unlock () }
        if let kept, kept.midFrame, _active, kept.buffer === terminal.displayBuffer {
            // What was read then may have been half a frame.
            self.kept = nil
            keepText ()
        }
        guard _active, let kept, isCurrent (kept) else {
            missingSince = nil
            return nil
        }
        let buffer = terminal.displayBuffer
        guard kept.buffer === buffer else {
            endKeepingText ()
            return nil
        }
        if stands (kept, in: buffer) {
            missingSince = nil
            return nil
        }
        if _dragging {
            return nil
        }
        let since = missingSince ?? now
        missingSince = since
        let missing = now >= since ? now - since : 0
        if missing >= Self.grace {
            endKeepingText ()
            return nil
        }
        return Self.grace - missing
    }

    /// At least half of the rows that have text still show it.
    private func stands (_ kept: KeptText, in buffer: Buffer) -> Bool {
        let count = kept.rows.count
        if count == 0 {
            return true
        }
        let from = max (0, count - Self.comparedRows)
        let lineCount = buffer.lines.count
        // The rows before `from` are history: there, or thrown away.
        var withText = from
        var standing = from - min (from, max (0, -kept.firstRow))
        var blankChanged = false
        for index in from..<count {
            let row = kept.firstRow + index
            var stands = false
            if row >= 0 && row < lineCount {
                let line = buffer.lines [row]
                if kept.rows [index].line === line && kept.rows [index].generation == line.generation {
                    stands = kept.rows [index].stands
                } else {
                    let before = kept.rows [index]
                    let current = readRow (row, startCol: before.startCol, endCol: before.endCol, in: buffer)
                    stands = current.text == before.text
                    if before.isBlank && before.erasedAt != nil && !current.isBlank {
                        // It was read while it was erased; this is the text that is highlighted.
                        kept.rows [index] = current
                        stands = true
                    } else {
                        kept.rows [index].line = line
                        kept.rows [index].generation = line.generation
                        kept.rows [index].stands = stands
                        if stands && !before.isBlank { kept.rows [index].erasedAt = nil }
                    }
                }
            }
            if kept.rows [index].isBlank {
                if !stands { blankChanged = true }
            } else {
                withText += 1
                if stands { standing += 1 }
            }
        }
        return withText == 0 ? !blankChanged : standing > 0 && standing * 2 >= withText
    }

    /// The highlight goes, the text stays available for Copy until the person
    /// clicks, selects again or types.
    func endKeepingText () {
        lock.lock ()
        defer { lock.unlock () }
        guard _active else {
            return
        }
        let text = getSelectedText ()
        forgetText ()
        remembered = text.isEmpty ? nil : text
        resetModes ()
        _dragging = false
        _active = false
        _pivot = nil
        notify ()
    }

    private func resetModes () {
        selectionMode = .character
        wordSelectionAnchor = nil
        rowSelectionAnchor = nil
        selectingRows = false
    }

    private var notificationPending = false
    /// Views are told on the main thread.
    private func notify () {
        if Thread.isMainThread {
            terminal.tdel?.selectionChanged (source: terminal)
            return
        }
        guard !notificationPending else {
            return
        }
        notificationPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock ()
            self.notificationPending = false
            self.lock.unlock ()
            self.terminal.tdel?.selectionChanged (source: self.terminal)
        }
    }

    /**
     * Controls whether the selection is active or not.   Changing the value will invoke the `selectionChanged`
     * method on the terminal's delegate if the state changes.
     */
    private var _active: Bool = false
    public var active: Bool {
        get {
            lock.lock ()
            defer { lock.unlock () }
            return _active
        }
        set(newValue) {
            lock.lock ()
            defer { lock.unlock () }
            let changed = _active != newValue
            _active = newValue
            // Set by the person's own click or key: nothing is remembered.
            if changed || !newValue {
                forgetText ()
            }
            if !newValue {
                _pivot = nil
            }
            if changed {
                notify ()
            }
        }
    }
    
    // This avoids the user visible cache
    private func setActiveAndNotify () {
        if !_active {
            forgetText ()
        }
        _active = true
        notify ()
    }

    /**
     * Whether any range is selected
     */
    public var hasSelectionRange: Bool { start != end }

    private var _start = Position(col: 0, row: 0)
    /**
     * Returns the selection starting point in buffer coordinates
     */
    public private(set) var start: Position {
        get { lock.lock (); defer { lock.unlock () }; return _start }
        set { lock.lock (); defer { lock.unlock () }; _start = newValue }
    }

    private var _pivot: Position?
    /**
     * Used to track the pivot point when selection in iOS-style selection
     */
    public var pivot: Position? {
        get { lock.lock (); defer { lock.unlock () }; return _pivot }
        set { lock.lock (); defer { lock.unlock () }; _pivot = newValue }
    }

    /**
     * When `selectWordOrExpression` seeds a selection (a double-click), the
     * selected range is recorded here so that a subsequent word-mode drag can
     * pivot around the whole seed word.  Without this, dragging *backwards*
     * past the seed word would leave `start` pinned at the seed word's start
     * and the seed word would be dropped from the selection.
     */
    var wordSelectionAnchor: (start: Position, end: Position)?

    /// The row that started a row selection. It stays fixed while the pointer
    /// moves across that row.
    var rowSelectionAnchor: Int?

    private var _end = Position(col: 0, row: 0)
    /**
     * Returns the selection ending point in buffer coordinates
     */
    public private(set) var end: Position {
        get { lock.lock (); defer { lock.unlock () }; return _end }
        set { lock.lock (); defer { lock.unlock () }; _end = newValue }
    }
    
    /// True if the selection spans more than one line
    public var isMultiLine: Bool {
        return start.row != end.row
    }
    
    /**
     * Starts the selection from the specific screen-relative location
     */
    public func startSelection (row: Int, col: Int)
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        setSoftStart(row: row, col: col)
        selectingRows = false
        selectionMode = .character
        wordSelectionAnchor = nil
        rowSelectionAnchor = nil
        setActiveAndNotify()
    }
        
    func clamp (_ buffer: Buffer, _ p: Position) -> Position {
        let maxRow = max(0, buffer.lines.count - 1)
        return Position(col: min(p.col, buffer.cols - 1), row: min(p.row, maxRow))
    }
    /**
     * Sets the selection, this is validated against the
     */
    public func setSelection (start: Position, end: Position) {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        let buffer = terminal.displayBuffer
        let sclamped = clamp (buffer, start)
        let eclamped = clamp (buffer, end)
        
        self.start = sclamped
        self.end = eclamped
        
        setActiveAndNotify()
    }
    
    /**
     * Starts selection, the range is determined by the last start position
     */
    public func startSelection ()
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        end = start
        selectingRows = false
        selectionMode = .character
        wordSelectionAnchor = nil
        rowSelectionAnchor = nil
        setActiveAndNotify()
    }
    
    /**
     * Sets the start and end positions but does not start selection
     * this lets us record the last position of mouse clicks so that
     * drag and shift+click operations know from where to start selection
     * from.
     *
     * The location is screen-relative
     */
    public func setSoftStart (row: Int, col: Int) {
        setSoftStart (bufferPosition: Position(col: col, row: row + terminal.displayBuffer.yDisp))
    }
    
    /**
     * Sets the start and end positions but does not start selection
     * this lets us record the last position of mouse clicks so that
     * drag and shift+click operations know from where to start selection
     * from.
     *
     * The locoation is buffer-relative
     */
    public func setSoftStart (bufferPosition: Position) {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        start = bufferPosition
        end = bufferPosition
        setActiveAndNotify()
    }
    
    /**
     * Extends the selection based on the user "shift" clicking. This has
     * slightly different semantics than a "drag" extension because we can
     * shift the start to be the last prior end point if the new extension
     * is before the current start point.
     *
     * The row is screen-relative
     */
    public func shiftExtend (row: Int, col: Int)
    {
        shiftExtend(bufferPosition: Position(
            col: col,
            row: row + terminal.displayBuffer.yDisp
        ))
    }
    
    /**
     * Extends the selection based on the user "shift" clicking. This has
     * slightly different semantics than a "drag" extension because we can
     * shift the start to be the last prior end point if the new extension
     * is before the current start point.
     *
     * The bufferPosition is buffer-relative
     */
    public func shiftExtend (bufferPosition newEnd: Position) {
        lock.lock ()
        defer { lock.unlock () }
        if selectionMode == .row {
            extendRowSelection(through: newEnd.row)
            setActiveAndNotify()
            return
        }

        var adjustedNewEnd = newEnd
        
        // If we're in word selection mode, extend to word boundaries
        if selectionMode == .word {
            let direction = Position.compare(newEnd, start) == .before ? -1 : 1
            adjustedNewEnd = extendToWordBoundary(position: newEnd, in: terminal.displayBuffer, direction: direction)
        }
        
        var shouldSwapStart = false
        if Position.compare (start, end) == .before {
            // start is before end, is the new end before Start
            if Position.compare (adjustedNewEnd, start) == .before {
                // yes, swap Start and End
                shouldSwapStart = true
            }
        } else if Position.compare (start, end) == .after {
            if Position.compare (adjustedNewEnd, start) == .after {
                // yes, swap Start and End
                shouldSwapStart = true
            }
        }
        if (shouldSwapStart) {
            start = end
        }
        end = adjustedNewEnd
        
        setActiveAndNotify()
    }
    
    /**
     * Implements the iOS selection around the pivot, that is, the handle that is being dragged
     * becomes the pivot point for start/end
     *
     * The row is screen-relative, for buffer relative use the `pivotExtend(bufferPosition:)` overload
     */
    public func pivotExtend (row: Int, col: Int) {
        let newPoint = Position  (col: col, row: row + terminal.displayBuffer.yDisp)

        return pivotExtend(bufferPosition: newPoint)
    }
    
    /**
     * Implements the iOS selection around the pivot, that is, the handle that is being dragged
     * becomes the pivot point for start/end
     *
     * The position is buffer-relative, for screen relative, use `pivotExtend(row:col:)`
     */
    public func pivotExtend (bufferPosition: Position) {
        lock.lock ()
        defer { lock.unlock () }
        guard let pivot = pivot else {
            return
        }

        if selectionMode == .row {
            setRowSelection(from: pivot.row, through: bufferPosition.row)
            setActiveAndNotify()
            return
        }
        
        var adjustedPosition = bufferPosition
        
        // If we're in word selection mode, extend to word boundaries
        if selectionMode == .word {
            let direction = Position.compare(bufferPosition, pivot) == .before ? -1 : 1
            adjustedPosition = extendToWordBoundary(position: bufferPosition, in: terminal.displayBuffer, direction: direction)
        }
        
        switch Position.compare (adjustedPosition, pivot) {
        case .after:
            start = pivot
            end = adjustedPosition
        case .before:
            start = adjustedPosition
            end = pivot
        case .equal:
            start = pivot
            end = pivot
        }
        
        setActiveAndNotify()
    }
    
    /**
     * Extends the selection by moving the end point to the new point.
     * The row is in screen coordinates
     */
    public func dragExtend (row: Int, col: Int)
    {
        dragExtend(bufferPosition: Position(col: col, row: row + terminal.displayBuffer.yDisp))
    }
    
    /**
     * Extends the selection by moving the end point to the new point.
     * The position is in buffer coordinates
     */
    public func dragExtend (bufferPosition: Position) {
        lock.lock ()
        defer { lock.unlock () }
        if selectionMode == .row {
            extendRowSelection(through: bufferPosition.row)
            setActiveAndNotify()
            return
        }

        // When the selection was seeded by a double-click (word mode), pivot the
        // drag around the whole seed word.  This keeps the seed word in the
        // selection when the drag goes *backwards* (to the left/up) past it, and
        // snaps both ends to word boundaries in either direction.
        if selectionMode == .word, let anchor = wordSelectionAnchor {
            let buffer = terminal.displayBuffer
            if Position.compare(bufferPosition, anchor.start) == .before {
                start = extendToWordBoundary(position: bufferPosition, in: buffer, direction: -1)
                end = anchor.end
            } else if Position.compare(bufferPosition, anchor.end) == .after {
                start = anchor.start
                end = extendToWordBoundary(position: bufferPosition, in: buffer, direction: 1)
            } else {
                // Still inside the seed word: keep the whole word selected.
                start = anchor.start
                end = anchor.end
            }
            setActiveAndNotify()
            return
        }

        var adjustedEnd = bufferPosition

        // If we're in word selection mode, extend to word boundaries
        if selectionMode == .word {
            let direction = Position.compare(bufferPosition, start) == .before ? -1 : 1
            adjustedEnd = extendToWordBoundary(position: bufferPosition, in: terminal.displayBuffer, direction: direction)
        }

        end = adjustedEnd
        setActiveAndNotify()
    }
    
    /**
     * Selects the entire buffer and triggers the selection
     */
    public func selectAll ()
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        start = Position(col: 0, row: 0)
        // Terminal Deck: what is there now, not the rows printed later.
        end = Position(col: terminal.cols-1, row: max (0, terminal.displayBuffer.lines.count - 1))
        setActiveAndNotify()
    }
    
    public var selectingRows: Bool = false
    
    /// Tracks the current selection mode to maintain consistency during extension
    public enum SelectionMode {
        case character
        case word
        case row
    }
    
    public var selectionMode: SelectionMode = .character
    
    /**
     * Selectss the specified row and triggers the selection
     */
    public func select(row: Int)
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        start = Position(col: 0, row: row)
        end = Position(col: terminal.cols-1, row: row)
        selectingRows = true
        selectionMode = .row
        wordSelectionAnchor = nil
        rowSelectionAnchor = row
        setActiveAndNotify()
    }

    private func extendRowSelection(through row: Int) {
        setRowSelection(from: rowSelectionAnchor ?? start.row, through: row)
    }

    private func setRowSelection(from anchorRow: Int, through targetRow: Int) {
        start = Position(col: 0, row: min(anchorRow, targetRow))
        end = Position(col: terminal.cols - 1, row: max(anchorRow, targetRow))
    }

    private func character (at position: Position, in buffer: Buffer) -> Character
    {
        let cell = buffer.getChar (atBufferRelative: position)
        return terminal.getCharacter (for: cell)
    }

    /**
     * Performs a simple "word" selection based on a function that determines inclussion into the group
     */
    func simpleScanSelection (from position: Position, in buffer: Buffer, includeFunc: (Character)-> Bool)
    {
        // Look backward
        var colScan = position.col
        var left = colScan
        while colScan >= 0 {
            let ch = character (at: Position (col: colScan, row: position.row), in: buffer)
            if !includeFunc (ch) {
                break
            }
            left = colScan
            colScan -= 1
        }
        
        // Look forward
        colScan = position.col
        var right = colScan
        let limit = terminal.cols
        while colScan < limit {
            let ch = character (at: Position (col: colScan, row: position.row), in: buffer)
            if !includeFunc (ch) {
                break
            }
            colScan += 1
            right = colScan
        }
        start = Position (col: left, row: position.row)
        end = Position(col: right, row: position.row)
    }
    
    /**
     * Performs a forward search for the `end` character, but this can extend across matching subexpressions
     * made of pais of parenthesis, braces and brackets.
     */
    func balancedSearchForward (from position: Position, in buffer: Buffer)
    {
        var startCol = position.col
        var wait: [Character] = []
        
        start = position
        
        let maxRow = buffer.rows + buffer.yDisp
        if position.row >= maxRow {
            return
        }
        for line in position.row..<maxRow {
            for col in startCol..<terminal.cols {
                let p =  Position(col: col, row: line)
                let ch = character (at: p, in: buffer)
                
                if ch == "(" {
                    wait.append (")")
                } else if ch == "[" {
                    wait.append ("]")
                } else if ch == "{" {
                    wait.append ("}")
                } else if let v = wait.last {
                    if v == ch {
                        wait.removeLast()
                        if wait.count == 0 {
                            end = Position(col: p.col+1, row: p.row)
                            return
                        }
                    }
                }
            }
            startCol = 0
        }
        start = position
        end = position
    }

    /**
     * Performs a forward search for the `end` character, but this can extend across matching subexpressions
     * made of pais of parenthesis, braces and brackets.
     */
    func balancedSearchBackward (from position: Position, in buffer: Buffer)
    {
        var startCol = position.col
        var wait: [Character] = []

        end = position
        
        for line in (0...position.row).reversed() {
            for col in (0...startCol).reversed() {
                let p =  Position(col: col, row: line)
                let ch = character (at: p, in: buffer)
                
                if ch == ")" {
                    wait.append ("(")
                } else if ch == "]" {
                    wait.append ("[")
                } else if ch == "}" {
                    wait.append ("{")
                } else if let v = wait.last {
                    if v == ch {
                        wait.removeLast()
                        if wait.count == 0 {
                            end = Position(col: end.col+1, row: end.row)
                            start = p
                            return
                        }
                    }
                }
            }
            startCol = terminal.cols-1
        }
        start = position
        end = position
    }

    let nullChar = Character(UnicodeScalar(0))
    
    /**
     * Extends a position to the nearest word boundary based on the character at that position
     */
    func extendToWordBoundary(position: Position, in buffer: Buffer, direction: Int) -> Position {
        let ch = character (at: position, in: buffer)
        var includeFunc: (Character) -> Bool
        
        switch ch {
        case Character(UnicodeScalar(0)):
            includeFunc = { ch in ch == Character(UnicodeScalar(0)) }
        case " ":
            includeFunc = { ch in ch == " " }
        case let ch where ch.isLetter || ch.isNumber:
            includeFunc = { ch in ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-" }
        default:
            return position
        }
        
        var result = position
        if direction < 0 {
            // Extend backward
            var col = position.col
            while col >= 0 {
                let testCh = character (at: Position(col: col, row: position.row), in: buffer)
                if !includeFunc(testCh) {
                    break
                }
                result.col = col
                col -= 1
            }
        } else {
            // Extend forward
            var col = position.col
            while col < terminal.cols {
                let testCh = character (at: Position(col: col, row: position.row), in: buffer)
                if !includeFunc(testCh) {
                    break
                }
                col += 1
                result.col = col
            }
        }
        
        return result
    }
    /**
     * Implements the behavior to select the word at the specified position or an expression
     * which is a balanced set parenthesis, braces or brackets
     */
    public func selectWordOrExpression (at uncheckedPosition: Position, in buffer: Buffer)
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
//        let position = Position(
//            col: max (min (uncheckedPosition.col, buffer.cols-1), 0),
//            row: max (min (uncheckedPosition.row, buffer.rows-1+buffer.yDisp), buffer.yDisp))
        let position = Position (col: (min (terminal.cols, max (uncheckedPosition.col, 0))),
                                 row: (max (uncheckedPosition.row, 0)))
        switch character (at: position, in: buffer) {
        case Character(UnicodeScalar(0)):
            simpleScanSelection (from: position, in: buffer) { ch in ch == nullChar }
        case " ":
            // Select all white space
            simpleScanSelection (from: position, in: buffer) { ch in ch == " " }
        case let ch where ch.isLetter || ch.isNumber:
            simpleScanSelection (from: position, in: buffer) { ch in ch.isLetter || ch.isNumber || ch == "." || ch == "_" || ch == "-" }
        case "{":
            fallthrough
        case "(":
            fallthrough
        case "[":
            balancedSearchForward (from: position, in: buffer)
        case ")":
            fallthrough
        case "]":
            fallthrough
        case "}":
            balancedSearchBackward(from: position, in: buffer)
        default:
            // For other characters, we just stop there
            start = position
            end = position
        }
        selectionMode = .word
        wordSelectionAnchor = (start, end)
        rowSelectionAnchor = nil
        selectingRows = false
        setActiveAndNotify()
    }

    /**
     * Clears the selection, and the text of one that output has overwritten
     */
    public func selectNone ()
    {
        lock.lock ()
        defer { lock.unlock () }
        forgetText ()
        if _active {
            resetModes ()
            _active = false
            _pivot = nil
            notify ()
        }
    }
    
    /// What was highlighted, also when output has changed the rows since.
    public func getSelectedText () -> String {
        lock.lock ()
        defer { lock.unlock () }
        if _active, let kept, isCurrent (kept) {
            let first = kept.firstRow
            let rows = kept.rows
            guard !rows.isEmpty else { return "" }
            return terminal.joinSelectedRows (first: first, last: first + rows.count - 1) { row in
                let row = rows [row - first]
                return Terminal.SelectedRow (text: row.text, isWrapped: row.isWrapped, hasContent: row.hasContent)
            }.reduce (into: "") { $0 += $1.toString () }
        }
        if !_active, let remembered {
            return remembered
        }
        let (first, last) = ordered ()
        return terminal.getDisplayText(start: first, end: last)
    }
    
    public var debugDescription: String {
        return "[Selection (active=\(active), start=\(start) end=\(end) hasSR=\(hasSelectionRange) pivot=\(pivot?.debugDescription ?? "nil")]"
    }
}
