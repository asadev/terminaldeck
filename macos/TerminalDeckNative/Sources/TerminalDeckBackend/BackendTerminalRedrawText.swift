import Foundation

// 26 Dec (Asad: "why am I losing the chats inside here? ... it just vanished"). Proven with his own conversation: Claude Code
// had made it shorter by itself, so it draws its header and then only what came after that. The header's words stand at the
// very top of the old screen, so everything between the header and the newest part counted as drawn again and was thrown
// away, on every redraw after a shortening. The rule since: a redraw takes a row away only when the drawing has it.

extension BackendTerminalRedraw {
    /// Which rows of the old screen stay above a fresh drawing.
    struct Staying: Sendable, Equatable {
        /// Oldest first, apart from each other.
        var rows: [Range<Int>] = []
        /// The drawing's first words are on the old screen.
        var found = false
        /// Rows older than the drawing that went because it has them too: copies an earlier size left.
        var copies = 0
        /// The letters of the rows that stay only because the drawing has them cut at its edge ("shop-…"): it does not say
        /// which rows those are. A later, wider drawing that has them whole takes them away again (`BackendTerminalKeptScreen.cut`).
        var cut: [[UInt32]] = []
        /// The row that the drawing goes on with in its middle: only its first letters stay (`place`).
        struct Part: Sendable, Equatable { var row: Int, letters: Int }
        var part: Part?
        var count: Int { rows.reduce(0) { $0 + $1.count } }
    }
    /// One redraw in numbers, for the app's log. Never text.
    struct Measure: Sendable, Equatable {
        var old = 0, drawing = 0, kept = 0, copies = 0
        var found = false
        var line: String { "old rows \(old), drawing \(drawing), kept above it \(kept), taken away as copies \(copies), its words \(found ? "found" : "not found")" }
    }

    /// `cut`: those of the redraws before this one. Of a row like it from before the last ones are meant.
    static func staying(_ old: Rows, above fresh: Rows, cut: [[UInt32]]) -> Staying {
        var gone = Set<Int>(), drawn = Set<Int>(), left: [[UInt32]] = []
        // Where rows of text were taken out: of the old text a whole row or what the narrow drawing had of it, of the drawing the whole one.
        var takenOld: [Int] = [], takenNew: [Int] = []
        // Rows with the same words from before those: the drawing's own are all accounted for, so it does not have these.
        var older = Set<Int>()
        let counts = Dictionary(grouping: cut, by: { $0 }).mapValues(\.count)
        // Not in the text box: what he is typing there can be the same words.
        func places(_ row: [UInt32], _ all: Rows) -> [Range<Int>] { all.places(of: row).filter { $0.upperBound <= all.box } }
        let beside = counts.reduce(into: [[UInt32]: [Range<Int>]]()) { $0[$1.key] = places($1.key, old).suffix($1.value) }
        // In the order they were cut, or the outcome could be another one each time.
        for row in cut.reduce(into: [[UInt32]](), { if !$0.contains($1) { $0.append($1) } }) {
            let all = places(row, old), here = all.suffix(counts[row] ?? 0), there = places(row, fresh), whole = min(here.count, there.count)
            // The drawing has it whole now: one of the other, and both are left out where the texts are laid beside each other,
            // or one like it from before would be taken for the drawn one. With the blank row under it.
            func withBlank(_ rows: Range<Int>, _ all: Rows) -> Range<Int> { rows.lowerBound..<(rows.upperBound < all.count && all.blank[rows.upperBound] ? rows.upperBound + 1 : rows.upperBound) }
            func take(_ rows: Range<Int>) { gone.formUnion(withBlank(rows, old)); takenOld += rows.filter { !old.isEmpty($0) } }
            func takeDrawn(_ rows: Range<Int>) { drawn.formUnion(withBlank(rows, fresh)); takenNew += rows.filter { !fresh.isEmpty($0) } }
            if whole > 0, let known = inOrder(row, beside, old, fresh) {
                // It is known which row of the old text each one of the drawing is, and whose the whole ones beside the cut ones are.
                let went = here.filter { known.whole[$0.lowerBound].map(known.drawn.values.contains) == true }
                for rows in went { take(rows) }
                for rows in there { if let at = known.drawn[rows.lowerBound], old.cut(at) != nil { take(at..<(at + 1)); takeDrawn(rows) } }
                for rows in all where !went.contains(rows) && !known.drawn.values.contains(rows.lowerBound) { older.formUnion(withBlank(rows, old)) }
                left += Array(repeating: row, count: here.count - went.count)
                continue
            }
            for rows in here.suffix(whole) { take(rows) }
            // And what the narrow drawing had of it. When one like it was printed at that width too, the old text has only the cut
            // form of that one: it goes as well, but only when every cut form is a row that the drawing has whole.
            let parts = (0..<old.count).filter { !gone.contains($0) && old.cut($0).map(row.starts) == true }
            let isAllDrawn = parts.count <= (0..<fresh.box).count { at in !drawn.contains(at) && fresh.cut(at) == nil && parts.contains { fresh.text(at).starts(with: old.cut($0) ?? []) } }
            let found = whole > 0 && isAllDrawn ? max(whole, min(parts.count, there.count)) : whole
            for at in parts.suffix(found) { take(at..<(at + 1)) }
            for rows in there.suffix(found) { takeDrawn(rows) }
            // Not the session's own first rows: they are in every drawing.
            if whole > 0, found == there.count, !there[0].overlaps(fresh.head) { for rows in all.dropLast(whole) { older.formUnion(withBlank(rows, old)) } }
            if whole == 0 { left += Array(repeating: row, count: here.count) } // else what is left of them is from before
        }
        let rows = (0..<old.count).filter { !gone.contains($0) }, some = gone.isEmpty ? old : old.only(rows)
        let known = drawn.isEmpty ? nil : fresh.only((0..<fresh.count).filter { !drawn.contains($0) })
        func standing(_ taken: [Int], _ gone: Set<Int>, _ all: Rows) -> [Int] {
            taken.map { row in all.starts[row] - gone.reduce(0) { $1 < row ? $0 + all.end($1) - all.starts[$1] : $0 } }
        }
        var out = staying(some, above: fresh, known: known, taken: .init(old: standing(takenOld, gone, old), fresh: standing(takenNew, drawn, fresh)),
                          older: Set(rows.indices.filter { older.contains(rows[$0]) }))
        out.rows = out.rows.flatMap { range in range.reduce(into: [Range<Int>]()) { all, at in
            if let last = all.last, last.upperBound == rows[at] { all[all.count - 1] = last.lowerBound..<(rows[at] + 1) } else { all.append(rows[at]..<(rows[at] + 1)) }
        } }
        out.part = out.part.map { .init(row: rows[$0.row], letters: $0.letters) }
        for row in left where out.cut.count(where: { $0 == row }) < left.count(where: { $0 == row }) { out.cut.append(row) }
        return out
    }
    /// Rows that read alike as far as a narrow drawing had them ("… report abou…") are told apart by their order, which is the same
    /// in the old text and in the drawing; the drawing has the last ones. `row`: one of those, whole; `whole`: the whole rows that
    /// stay beside their cut forms. Those stand in the order of their cut forms.
    /// `drawn`: for the drawing's row the one of the old text. `whole`: for a whole row its cut form. Nil when the order does not fit.
    private static func inOrder(_ row: [UInt32], _ whole: [[UInt32]: [Range<Int>]], _ old: Rows, _ fresh: Rows) -> (drawn: [Int: Int], whole: [Int: Int])? {
        let forms = (0..<old.box).filter { old.cut($0).map(row.starts) == true }, words = Set(forms.map { old.cut($0) ?? [] })
        guard !forms.isEmpty else { return nil }
        func isAlike(_ row: ArraySlice<UInt32>) -> Bool { words.contains { row.starts(with: $0) } }
        let kept = whole.flatMap { isAlike($0.key[...]) ? $0.value : [] }.sorted { $0.lowerBound < $1.lowerBound }
        // Two of them can begin at one place: a row that fills the pane exactly, and one that begins with all of it.
        guard kept.count <= forms.count, Set(kept.map(\.lowerBound)).count == kept.count else { return nil }
        let beside = Set(kept.flatMap { $0 }), mine = (0..<old.box).filter { !beside.contains($0) && isAlike(old.text($0)) }, theirs = (0..<fresh.box).filter { isAlike(fresh.text($0)) }
        let pairs = Array(zip(theirs, mine.dropFirst(max(0, mine.count - theirs.count))))
        func said(_ all: Rows, _ row: Int) -> ArraySlice<UInt32> { all.cut(row) ?? all.text(row) }
        guard pairs.allSatisfy({ there, here in said(fresh, there).starts(with: said(old, here)) || said(old, here).starts(with: said(fresh, there)) }) else { return nil }
        return (Dictionary(pairs) { first, _ in first }, Dictionary(zip(kept.map(\.lowerBound), forms)) { first, _ in first })
    }
    /// Rows that were taken out of both texts before they are laid beside each other: the places in `letters` they stood at.
    struct Taken {
        var old: [Int] = [], fresh: [Int] = []
        /// How many of them stood in these two parts. Right beside a part they count only when the other text has none there:
        /// what both have there is not between them.
        func count(_ a: Range<Int>, _ b: Range<Int>) -> (old: Int, fresh: Int) {
            func standing(_ all: [Int], _ part: Range<Int>, _ others: [Int], _ there: Range<Int>) -> Int {
                all.count { at in
                    if at == part.lowerBound { return !others.contains(there.lowerBound) }
                    if at == part.upperBound { return !others.contains(there.upperBound) }
                    return part.contains(at)
                }
            }
            return (standing(old, a, fresh, b), standing(fresh, b, old, a))
        }
    }
    /// `known`: the drawing without the rows that were found already (`taken`). `older`: rows that stay whatever it has.
    static func staying(_ old: Rows, above fresh: Rows, known: Rows? = nil, taken: Taken = .init(), older: Set<Int> = []) -> Staying {
        let place = place(of: fresh, in: old), text = Known(fresh)
        var out = Staying(found: place.found)
        var stays = [Bool](repeating: false, count: old.count)
        for row in copiesLeftOut(old, 0..<place.keep, text) { stays[row] = true }
        out.copies = place.keep - stays.count { $0 }
        if !fresh.letters.isEmpty {
            let missing = missing(old, place.keep..<old.count, known.map(Known.init) ?? text, taken, replacingReadout: place.found)
            for row in missing.rows { stays[row] = true }
            for (row, count) in Dictionary(grouping: missing.cut.map { Array(old.text($0)) }, by: { $0 }).mapValues(\.count) {
                // One like it that went already is the one the drawing has cut; then these are from before.
                let all = old.places(of: row), here = all.count { $0.allSatisfy { stays[$0] } }
                out.cut += Array(repeating: row, count: min(count, max(0, 2 * here - all.count)))
            }
        }
        for row in older { stays[row] = true }
        let moved = movedBelow(old, known ?? fresh)
        for row in moved.rows { stays[row] = false }
        for row in moved.cut where stays[row] && !out.cut.contains(where: { $0.elementsEqual(old.text(row)) }) { out.cut.append(Array(old.text(row))) }
        // The session's own first rows are in every drawing, cut or broken for its width. When none of those on the old screen was
        // found again, the last ones are the drawing's: else they stood in the middle of the text once more for each shortening.
        let heads = old.heads(like: fresh)
        if let last = heads.last, heads.allSatisfy({ $0.contains { stays[$0] } }) { for row in last { stays[row] = false } }
        // Only the row right above the drawing: with another one between them its end would be missing there. The blank rows
        // under it are in the drawing.
        if let part = place.part, stays[part.row], !((part.row + 1)..<old.count).contains(where: { stays[$0] && !old.blank[$0] }) {
            out.part = part
            for row in (part.row + 1)..<old.count { stays[row] = false }
        }
        out.rows = ranges(stays, in: old)
        return out
    }
    /// When Claude Code makes its conversation shorter it keeps its last messages, and draws them behind the note that says so; on the
    /// old screen they stand before that note. The drawing shows the session's own first rows and the note ("✻ …") right
    /// below them, so its conversation begins there now, and what follows in the very order it stood before the note is not said again.
    private static func movedBelow(_ old: Rows, _ fresh: Rows) -> (rows: [Int], cut: [Int]) {
        let head = fresh.head
        guard let name = head.first(where: { !fresh.isEmpty($0) }), fresh.text(name).starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) else { return ([], []) }
        let drawn = fresh.blocks(head.upperBound..<fresh.box), here = old.blocks(0..<old.box)
        // "… +23 lines (ctrl+o to expand)" can go on in the next row.
        func words(_ rows: Rows, _ block: Rows.Block) -> [ArraySlice<UInt32>] {
            let end = block.rows.first(where: rows.isMore) ?? block.rows.upperBound
            return (block.rows.lowerBound..<end).filter { !rows.isEmpty($0) && !rows.isStatus($0) }.map(rows.text)
        }
        func isSame(_ a: Int, _ b: Int) -> Bool {
            let one = words(old, here[a]), other = words(fresh, drawn[b])
            guard !one.isEmpty, !other.isEmpty else { return false }
            return one.count == 1 && other.count == 1 ? Rows.isCut(one[0], other[0]) : one.joined().elementsEqual(other.joined())
        }
        guard drawn.count > 1, fresh.letters[drawn[0].letters.lowerBound] == 0x273b, let note = here.indices.last(where: { isSame($0, 0) }), note > 0 else { return ([], []) }
        for count in stride(from: min(note, drawn.count - 1), through: 1, by: -1) where (1...count).reversed().allSatisfy({ isSame(note - count - 1 + $0, $0) }) {
            // Whole here and cut there: it stays, like every such row.
            let cut = (1...count).filter { drawn[$0].rows.count == 1 && fresh.cut(drawn[$0].rows.lowerBound) != nil && old.cut(here[note - count - 1 + $0].rows.lowerBound) == nil }.map { here[note - count - 1 + $0].rows }
            return ((here[note - count].rows.lowerBound..<here[note].rows.upperBound).filter { row in !cut.contains { $0.contains(row) } }, cut.map(\.lowerBound))
        }
        return ([], [])
    }
    /// The rows of a viewer that has been open for long which the session's saved screen has not. From where that screen begins it has
    /// all of the text, each row once: there only a paragraph with words that stand nowhere in it is the viewer's own. The whole rows
    /// that a narrow pane had beside their cut forms, and the session's first rows as they were cut, are copies.
    static func older(_ old: Rows, than screen: Rows) -> [Range<Int>] {
        let place = place(of: screen, in: old), staying = staying(old, above: screen)
        guard place.found else { return staying.rows }
        let known = Known(screen), heads = Set((0..<screen.box).filter { screen.text($0).starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) }.flatMap { row in
            old.heads(like: screen, at: row..<((row..<min(row + 4, screen.box)).first { screen.blank[$0] || row != $0 && screen.isMessage($0) } ?? min(row + 4, screen.box))).flatMap { $0 }
        })
        var stays = [Bool](repeating: false, count: old.count)
        for range in staying.rows { for row in range { stays[row] = true } }
        for block in old.blocks(place.keep..<old.count) where !block.rows.contains(where: { stays[$0] && !heads.contains($0) && known.has(old, $0) == false }) { for row in block.rows { stays[row] = false } }
        return ranges(stays, in: old)
    }
    /// What came after an older screen: the rows of `new` that this screen has not, and of those the ones that the drawing
    /// has not either, which stay.
    static func added(_ new: Rows, to before: Rows, above fresh: Rows) -> (rows: Int, stays: [Range<Int>]) {
        let fromHere = areNew(new, to: before), news = ranges(fromHere, in: new)
        guard !news.isEmpty else { return (0, []) }
        var stays = [Bool](repeating: false, count: new.count)
        for range in staying(new, above: fresh).rows { for row in range where fromHere[row] { stays[row] = true } }
        return (news.reduce(0) { $0 + $1.count }, ranges(stays, in: new))
    }
    /// The rows of `new` that `before` has not.
    static func news(_ new: Rows, to before: Rows) -> [Range<Int>] { ranges(areNew(new, to: before), in: new) }
    /// Some of these rows is text that the other one has not: no line about how far the program is, nor what it was cut to.
    static func hasOwn(_ rows: Rows, _ part: Range<Int>, than other: Rows) -> Bool {
        let known = Known(other)
        return part.contains { !rows.isStatus($0) && !rows.isMore($0) && rows.cut($0) == nil && known.has(rows, $0) == false }
    }
    private static func areNew(_ new: Rows, to before: Rows) -> [Bool] {
        var out = [Bool](repeating: false, count: new.count)
        for row in missing(new, 0..<new.count, Known(before)).rows { out[row] = true }
        return out
    }
    /// "… +23 lines" is no text of its own: it stays only under a row that stays. Where a stretch goes, one of the blank rows
    /// around it goes with it, or there would be more of them at every new size.
    private static func ranges(_ rows: [Bool], in old: Rows) -> [Range<Int>] {
        var out: [Range<Int>] = [], above = true, gone = false
        for row in 0..<rows.count {
            var stays = rows[row]
            if !old.isEmpty(row) { if old.isMore(row), !above { stays = false }; above = stays }
            if stays, gone, old.blank[row], let last = out.last, old.blank[last.upperBound - 1] { stays = false }
            guard stays else { if !old.blank[row] { gone = true }; continue }
            gone = false
            if let last = out.last, last.upperBound == row { out[out.count - 1] = last.lowerBound..<(row + 1) } else { out.append(row..<(row + 1)) }
        }
        return out
    }

    /// The history was wiped, and `now` is all that stands on the program's screen since. He cleared the conversation (/clear)
    /// when it begins as a session does, with the session's own first rows (in a low pane the last of those), and
    /// - none of the last text is there again: else the program wiped it for a drawing of its own;
    /// - no note and no answer comes first: else the program made the conversation shorter. After a clear only his next
    ///   message can come first;
    /// - nothing else stands there when the screen is full: it does not tell what is above it.
    /// A very old Claude Code ("Welcome to Claude Code!" in a frame) has other notes, not known here: under its first rows only
    /// what a /clear itself leaves may stand.
    /// `tall`: what stood on the tall screen before the wipe. The old text can have lost its first rows at its top.
    static func isCleared(_ old: Rows, now: Rows, tall: Rows?) -> Bool {
        let shown = (0..<now.box).filter { !now.isEmpty($0) }, head = now.head
        // An empty page is no /clear: the program can have stopped right behind its wipe.
        guard !shown.isEmpty else { return false }
        let first = head.filter { !now.isEmpty($0) }.map(now.text), below = shown.filter { !head.contains($0) }
        let same = [old, tall].compactMap { $0 }.first { other in
            guard !first.isEmpty, other.head.count >= first.count else { return false }
            return other.head.filter { !other.isEmpty($0) }.map(other.text).suffix(first.count).elementsEqual(first) { $0.elementsEqual($1) }
        }
        guard let name = first.first, name.starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) || now.frame != nil || same != nil else { return false }
        if now.isFull { guard now.box < now.count, below.isEmpty else { return false } }
        if now.frame != nil || same?.frame != nil, !now.isLeftByClear(below) { return false }
        if let next = below.first(where: { now.isMessage($0) && !now.isStatus($0) }),
           now.letters[now.starts[next]] != 0x276f || now.text(next).starts(with: "❯/compact".unicodeScalars.map(\.value)) { return false }
        // What he is typing is none of it: he can have fetched an old message back into his text box.
        let from = now.end(head.upperBound - 1), told = now.letters[from..<max(from, now.box < now.count ? now.starts[now.box] : now.letters.count)]
        return !(0..<old.box).reversed().lazy.filter { old.end($0) - old.starts[$0] >= Known.span && !old.isStatus($0) }.prefix(10).contains { row in
            let own = old.text(row)
            return told.indices.contains { told[$0] == own.first && told[$0...].starts(with: own) }
        }
    }

    // MARK: What the drawing has

    /// The words of some rows of a drawing.
    private struct Words {
        static let piece = 5
        private var whole = Set<UInt64>(), pieces = Set<UInt64>()
        /// The words of a table's rows, and what has a colon behind it, without that.
        private var cells = Set<UInt64>(), names = Set<UInt64>()
        /// `typed`: rows whose words do not count, but for the prompt's sign.
        init(_ rows: Rows, _ range: Range<Int>, without typed: Range<Int> = 0..<0) {
            for row in range { for word in rows.words(row) where word.count == 1 || !typed.contains(row) {
                if rows.barred[row] { cells.insert(hash(rows.letters, word)) }
                if let name = Self.name(rows, word) { names.insert(hash(rows.letters, name)) }
                whole.insert(hash(rows.letters, word))
                for piece in windows(rows.letters, word, Self.piece) { pieces.insert(piece) }
            } }
        }
        private static func name(_ rows: Rows, _ word: Range<Int>) -> Range<Int>? {
            word.count > 1 && rows.letters[word.upperBound - 1] == 0x3a ? word.lowerBound..<(word.upperBound - 1) : nil
        }
        /// In a narrow terminal a table is a list: its column's name "What" is "What:" there. And the dot between two parts of
        /// a row is gone where they stand in two rows. The row's words are all here as they are, but for that; a word that is
        /// cut or only alike does not count. Outside of `part` both texts are the same. `other`: it has a word in its other form.
        func shows(_ rows: Rows, _ row: Int, in part: Range<Int>) -> (all: Bool, other: Bool) {
            let own = rows.words(row)
            var other = false
            for word in own where word.overlaps(part) && !whole.contains(hash(rows.letters, word)) {
                let isDot = own.count > 1 && word.count == 1 && rows.letters[word.lowerBound] == 0xb7
                guard isDot || rows.barred[row] && names.contains(hash(rows.letters, word))
                        || Self.name(rows, word).map({ cells.contains(hash(rows.letters, $0)) }) == true else { return (false, false) }
                other = true
            }
            return (true, other)
        }
        /// A long word can be broken in two in a narrow table: half of its pieces are enough. Not for one with a
        /// number: "before-partial-0" and "after-partial-0" share most of theirs. In doubt its row stands twice rather than being lost.
        func has(_ rows: Rows, _ word: Range<Int>) -> Bool {
            if whole.contains(hash(rows.letters, word)) { return true }
            guard !rows.letters[word].contains(where: { (0x30...0x39).contains($0) }) else { return false }
            let own = windows(rows.letters, word, Self.piece)
            return !own.isEmpty && own.count(where: pieces.contains) * 2 >= own.count
        }
    }
    /// All of a drawing but what he is typing in its text box: that is no text of the conversation yet.
    private struct Known {
        static let span = 12
        let rows: Rows, words: Words
        private let typed: Range<Int>
        private var places: [UInt64: [Int]] = [:]
        init(_ rows: Rows) {
            let draft = rows.draft
            self.rows = rows; words = Words(rows, 0..<rows.count, without: draft)
            typed = draft.isEmpty ? 0..<0 : rows.starts[draft.lowerBound]..<rows.end(draft.upperBound - 1)
            for (at, key) in windows(rows.letters, 0..<rows.letters.count, Self.span).enumerated() { places[key, default: []].append(at) }
        }
        /// The drawing has this whole row; nil for a row too short to tell. A table's cells stand in another order at another width.
        func has(_ old: Rows, _ row: Int) -> Bool? {
            let all = old.starts[row]..<old.end(row)
            guard all.count >= Self.span else { return nil }
            let letters = old.letters[all]
            for at in places[hash(old.letters, all.lowerBound..<(all.lowerBound + Self.span))] ?? []
            where at + all.count <= rows.letters.count && !(at..<(at + all.count)).overlaps(typed) && rows.letters[at..<(at + all.count)].elementsEqual(letters) { return true }
            return old.barred[row] && old.words(row).allSatisfy { words.has(old, $0) }
        }
        /// What of this stretch is no copy; nil when the stretch is not the drawing's text. It is when three quarters of its
        /// rows are the drawing's own. In a long one a row cut again by the terminal (words broken at its ends) is then known by
        /// its words; one with a word or a number of its own stays. A longer stretch that was written for another width than it was read
        /// at has hardly a whole row left (words broken anywhere): nearly every row must consist of the drawing's words.
        func notCopied(_ old: Rows, _ stretch: [Int]) -> [Int]? {
            let has = stretch.map { self.has(old, $0) }, all = has.count { $0 != nil }, known = has.count { $0 == true }
            if known > 0, known * 4 >= all * 3 { return zip(stretch, has).filter { $1 != true && !(known >= 12 && consists(old, $0, anywhere: false)) }.map { $0.0 } }
            let written = stretch.filter { !old.isEmpty($0) }
            guard written.count >= 12 else { return nil }
            var own: [Int] = []
            for row in written where !consists(old, row, anywhere: true) {
                own.append(row)
                if own.count * 10 > written.count { return nil }
            }
            return own
        }
        /// The row has no word that the drawing has not; `anywhere`: every word can be a part of one, else the first and last.
        private func consists(_ old: Rows, _ row: Int, anywhere: Bool) -> Bool {
            let own = old.words(row)
            return own.enumerated().allSatisfy { at, word in
                words.has(old, word) || (anywhere || at == 0 || at == own.count - 1)
                    && !old.letters[word].contains { (0x30...0x39).contains($0) } && contains(old.letters[word])
            }
        }
        private func contains(_ part: ArraySlice<UInt32>) -> Bool {
            guard let first = part.first, part.count <= rows.letters.count else { return false }
            return (0...(rows.letters.count - part.count)).contains { rows.letters[$0] == first && !($0..<($0 + part.count)).overlaps(typed) && rows.letters[$0..<($0 + part.count)].elementsEqual(part) }
        }
    }
    private static func hash(_ letters: [UInt32], _ range: Range<Int>) -> UInt64 {
        var out: UInt64 = 0
        for index in range { out = out &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(letters[index]) &+ 1 }
        return out
    }
    /// The hash of every stretch of `span` letters.
    private static func windows(_ letters: [UInt32], _ range: Range<Int>, _ span: Int) -> [UInt64] {
        guard range.count >= span else { return [] }
        var top: UInt64 = 1
        for _ in 1..<span { top = top &* 0x9E37_79B9_7F4A_7C15 }
        var value = hash(letters, range.lowerBound..<(range.lowerBound + span)), out = [value]
        out.reserveCapacity(range.count - span + 1)
        for index in (range.lowerBound + span)..<max(range.upperBound, range.lowerBound + span) {
            value = (value &- (UInt64(letters[index - span]) &+ 1) &* top) &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(letters[index]) &+ 1
            out.append(value)
        }
        return out
    }

    // MARK: Above the drawing's place

    /// The rows above the drawing's place without the copies an earlier size left there (every session up to 0.23.7.18 has
    /// them). Only when the session begins as the drawing does, only in a stretch from such a beginning to the next one that
    /// is mostly the drawing's text, and there only the rows the drawing has.
    private static func copiesLeftOut(_ old: Rows, _ range: Range<Int>, _ text: Known) -> [Int] {
        guard let begins = (0..<text.rows.count).first(where: { !text.rows.isEmpty($0) }), let top = range.first(where: { !old.isEmpty($0) }) else { return Array(range) }
        let head = text.rows.letters[text.rows.starts[begins]..<text.rows.end(begins)]
        func isHead(_ row: Int) -> Bool { old.letters[old.starts[row]..<old.end(row)].elementsEqual(head) }
        guard head.count >= Known.span, isHead(top) else { return Array(range) }
        var out: [Int] = []
        let heads = range.filter(isHead) + [range.upperBound]
        for (first, next) in zip(heads, heads.dropFirst()) {
            out += text.notCopied(old, Array(first..<next)) ?? Array(first..<next)
        }
        return out
    }

    // MARK: From the drawing's place on

    /// The rows from the drawing's place on that it does not have. Both texts are laid beside each other, first by their
    /// blocks (a paragraph, a tool's row with its output), then between those by their letters: where the old one has
    /// something between two places they share and the drawing has not, that stays.
    /// `cut`: those of them that the drawing has cut at its edge.
    /// `taken`: rows that both have and that are in neither here. They count where a stretch is measured.
    private static func missing(_ old: Rows, _ range: Range<Int>, _ text: Known, _ taken: Taken = .init(), replacingReadout: Bool = false) -> (rows: [Int], cut: [Int]) {
        let fresh = text.rows, span = 48, freshHead = fresh.head
        // The program's own text box and the lines under it are drawn anew each time.
        let rows = range.lowerBound..<max(range.lowerBound, old.box), freshRows = 0..<fresh.box
        guard !rows.isEmpty else { return ([], []) }
        func start(_ row: Int, _ rows: Rows) -> Int { row < rows.count ? rows.starts[row] : rows.letters.count }
        let from = start(rows.lowerBound, old), to = start(rows.upperBound, old), end = start(freshRows.upperBound, fresh)
        let blocks = old.blocks(rows), drawnBlocks = fresh.blocks(freshRows)

        var shared: [(old: Range<Int>, fresh: Range<Int>)] = [], here = (old: from, fresh: 0), at = rows.lowerBound
        for pair in same(blocks, drawnBlocks, old, fresh).map({ (blocks[$0.old].letters, drawnBlocks[$0.fresh].letters) }) + [(to..<to, end..<end)] {
            // Between two blocks: stretches that each has exactly once there, in the order both have them.
            var keys: [(at: Int, key: UInt64)] = [], times: [UInt64: Int] = [:], places: [UInt64: Int] = [:]
            while at < rows.upperBound, old.starts[at] < pair.0.lowerBound || old.isEmpty(at) {
                let first = old.starts[at]
                if first >= here.old, first + span <= pair.0.lowerBound, !old.isEmpty(at) { keys.append((first, hash(old.letters, first..<(first + span)))) }
                at += 1
            }
            if !keys.isEmpty { for (at, key) in windows(fresh.letters, here.fresh..<pair.1.lowerBound, span).enumerated() { places[key] = places[key] == nil ? here.fresh + at : -1 } }
            for item in keys { times[item.key, default: 0] += 1 }
            shared += longestInOrder(keys.compactMap { item in
                guard times[item.key] == 1, let at = places[item.key], at >= 0,
                      old.letters[item.at..<(item.at + span)].elementsEqual(fresh.letters[at..<(at + span)]) else { return nil }
                return (item.at, at)
            }).map { ($0.old..<$0.old, $0.fresh..<$0.fresh) }
            shared.append(pair)
            here = (pair.0.upperBound, pair.1.upperBound)
        }

        let begin = Set(rows.map { old.starts[$0] } + [to])
        var out: [Int] = [], cut: [Int] = []
        here = (from, 0)
        lazy var heads = Set(old.heads(like: fresh).flatMap { $0 })
        /// These rows, and all of a paragraph or a tool that has a row of its own among them (of a tool its title): what it has in common
        /// with another one is its text too. A title that the drawing only cut is the drawing's. Only the program's own messages: other text can be
        /// a whole page with one changed row: of it only what is in `between`.
        func entire(_ stay: Set<Int>, _ between: [Int] = []) -> [Int] {
            stay + blocks.filter { block in
                block.rows.contains { row in
                    stay.contains(row) && !heads.contains(row) && old.starts[row] < block.title.upperBound
                        && (old.text(row).count >= Known.span || old.text(row).contains { (0x30...0x39).contains($0) })
                } && !(block.isTool && drawnBlocks.contains { $0.isTool && Rows.isCut(old.letters[block.title], fresh.letters[$0.title]) })
            }.flatMap { block in
                let sign = old.letters[old.starts[block.rows.lowerBound]], whole = sign == 0x23fa || sign == 0x25cf
                return block.rows.filter { (whole || between.contains($0)) && !stay.contains($0) && !heads.contains($0) && !old.isEmpty($0) && !old.isStatus($0) }
            }
        }
        for next in shared {
            defer { here = (next.old.upperBound, next.fresh.upperBound) }
            // From both sides as far as they are the same.
            var a = here.old, b = here.fresh, c = next.old.lowerBound, d = next.fresh.lowerBound
            while a < c, b < d, old.letters[a] == fresh.letters[b] { a += 1; b += 1 }
            while c > a, d > b, old.letters[c - 1] == fresh.letters[d - 1] { c -= 1; d -= 1 }
            guard a < c else {
                // The drawing has more in the middle of a word ("file3", "file13"): that is another word, and the row of this one is not there.
                if b < d, let row = old.rows(max(a, 1) - 1..<max(a, 1), in: rows).first, old.starts[row] < a, a < old.end(row), !old.begins[a] || d < fresh.letters.count && !fresh.begins[d],
                   !old.isStatus(row), !old.isMore(row), !old.isSummary(row), !old.barred[row] { out += entire([row]) }
                continue
            }
            // All of the drawing is used: what the old text has more begins at a row, not in the middle of one that only
            // begins like the row after the gap.
            if b == d, !begin.contains(a) || !begin.contains(c) {
                var back = 1
                while b - back >= here.fresh, a - back >= here.old, old.letters[c - back] == fresh.letters[b - back] {
                    if begin.contains(a - back), begin.contains(c - back) { a -= back; c -= back; b -= back; d -= back; break }
                    back += 1
                }
            }
            let between = old.rows(a..<c, in: rows), drawn = fresh.rows(b..<d, in: freshRows)
            guard let top = between.first, let bottom = between.last else { continue }
            // Only the identified cache-summary age is transient. Matching anchors and indentation alone
            // do not make a numeric answer disposable. Unknown numeric prose takes the preservation path.
            func readout(_ blocks: [Rows.Block], _ rows: Rows, _ part: [Int], change: Range<Int>) -> Bool {
                guard let first = part.first, let last = part.last, part.allSatisfy({ rows.indents[$0] >= 8 && !rows.barred[$0] && rows.cut($0) == nil }),
                      let block = blocks.first(where: { $0.rows.contains(first) && $0.rows.contains(last) }) else { return false }
                guard !block.isTool, !rows.isMessage(block.rows.lowerBound),
                      let heading = (block.rows.lowerBound...first).last(where: { !rows.isEmpty($0) && rows.indents[$0] < 8 }),
                      rows.text(heading).elementsEqual("Promptcache(main):".unicodeScalars.map(\.value)) else { return false }
                func digit(_ at: Int) -> Bool { (0x30...0x39).contains(rows.letters[at]) }
                var numberStart = change.lowerBound, numberEnd = change.upperBound
                // Common leading/trailing digits can sit outside the differing bytes (12 -> 13).
                while numberStart > block.letters.lowerBound, digit(numberStart - 1), change.lowerBound - numberStart < 16 { numberStart -= 1 }
                while numberEnd < block.letters.upperBound, digit(numberEnd), numberEnd - change.upperBound < 16 { numberEnd += 1 }
                let age = "lastactivity".unicodeScalars.map(\.value), unit = "secondsago".unicodeScalars.map(\.value)
                guard (1...16).contains(numberEnd - numberStart), numberStart >= age.count,
                      numberEnd + unit.count <= block.letters.upperBound,
                      rows.letters[(numberStart - age.count)..<numberStart].elementsEqual(age),
                      rows.letters[numberEnd..<(numberEnd + unit.count)].elementsEqual(unit) else { return false }
                // Identify the actual summary, not a sentence that merely mentions an activity age.
                var cursor = rows.end(heading)
                func number(_ maximum: Int) -> Bool {
                    let start = cursor
                    while cursor < numberStart, digit(cursor), cursor - start <= maximum { cursor += 1 }
                    return (1...maximum).contains(cursor - start)
                }
                func word(_ text: String) -> Bool {
                    let letters = text.unicodeScalars.map(\.value)
                    guard cursor + letters.count <= numberStart,
                          rows.letters[cursor..<(cursor + letters.count)].elementsEqual(letters) else { return false }
                    cursor += letters.count
                    return true
                }
                return number(16) && word("requestsand") && number(3) && word("percentofinputtokensfromcache")
            }
            if replacingReadout, (1...16).contains(c - a), (1...16).contains(d - b),
               a - here.old >= 16, b - here.fresh >= 16, next.old.lowerBound - c >= 16, next.fresh.lowerBound - d >= 16,
               old.letters[a..<c].allSatisfy({ (0x30...0x39).contains($0) }), fresh.letters[b..<d].allSatisfy({ (0x30...0x39).contains($0) }),
               readout(blocks, old, between, change: a..<c), readout(drawnBlocks, fresh, drawn, change: b..<d) { continue }
            let words = Words(fresh, (drawn.first ?? 0)..<(drawn.last.map { $0 + 1 } ?? 0))
            let lines = between.count { !old.isStatus($0) }
            // A stretch is no smaller because rows were taken out of it: "one line in place of another" is meant for a few lines only.
            let more = drawn.last.map { taken.count(old.starts[top]..<old.end(bottom), fresh.starts[drawn[0]]..<fresh.end($0)) } ?? (old: 0, fresh: 0)
            let drawnLines = drawn.count { !fresh.isStatus($0) } + more.fresh, replaced = lines + more.old <= 3 && drawnLines >= lines + more.old
            // A row that is cut at the edge is no newer wording of the whole one: its end would be lost. (The session's own first
            // rows are in every drawing.)
            let cutHere = drawn.filter { !freshHead.contains($0) }.compactMap(fresh.cut)
            // The first rows as they were at another width, where the drawing has its own.
            let hasHead = drawn.contains(where: freshHead.contains)
            var left = Set(between.filter { row in
                if old.isStatus(row) || old.isMore(row) || hasHead && heads.contains(row) { return false }
                // It was cut at the edge itself, and the drawing has more of it.
                if let part = old.cut(row), drawn.contains(where: { fresh.text($0).starts(with: part) && fresh.cut($0).map { $0.count > part.count } != false }) { return false }
                // What is behind the edge is not in the drawing, however much of its last word is ("item-10)", "item-1…").
                if old.cut(row) == nil, cutHere.contains(where: { old.text(row).starts(with: $0) }) { return true }
                let own = old.words(row), has = own.count { words.has(old, $0) }
                // One short line of the program's own in place of another: its newer wording ("Calling a tool 3 times… (ctrl+o to expand)",
                // "Called ... 5 times"), or a counter's. A message is never one: "Looked at step-1" is not an older "Looked at step-10".
                let isProgram = old.isSummary(row) || old.end(row) - old.starts[row] < Known.span && !blocks.contains { $0.rows.contains(row) && old.isMessage($0.rows.lowerBound) }
                return has < own.count && !(replaced && isProgram && old.end(row) - old.starts[row] <= 60 && has * 2 >= own.count)
            })
            guard !left.isEmpty else { continue }
            // A table that is a list there: of what stays here, the rows that the drawing shows in that form go.
            let before = out.count
            defer {
                let forms = between.map { words.shows(old, $0, in: a..<c) }, shown = forms.contains { $0.other } ? Set(zip(between, forms).filter { $1.all }.map { $0.0 }) : []
                if !shown.isEmpty {
                    let stay = Set(out[before...].filter { !old.isEmpty($0) && !shown.contains($0) })
                    // A table's edge or a blank row goes with the rows on both its sides.
                    func isLeft(_ row: Int) -> Bool {
                        guard old.isEmpty(row) else { return stay.contains(row) }
                        return stay.contains(stride(from: row, through: rows.lowerBound, by: -1).first { !old.isEmpty($0) } ?? -1)
                            || stay.contains((row..<rows.upperBound).first { !old.isEmpty($0) } ?? -1)
                    }
                    out.replaceSubrange(before..., with: out[before...].filter(isLeft))
                }
                // Each cut row of the drawing is one of them, the last ones first. One more like it only when its text stands
                // here once: then it is never lost when it goes.
                let parts = drawn.compactMap(fresh.cut)
                var open = parts
                if !parts.isEmpty { cut += Set(out[before...]).sorted(by: >).filter { row in
                    let own = old.text(row)
                    if let at = open.lastIndex(where: { own.starts(with: $0) }) { open.remove(at: at); return true }
                    return parts.contains { own.starts(with: $0) } && old.places(of: Array(own)).count == 1
                } }
            }
            // Another copy of what the drawing has elsewhere.
            if let own = text.notCopied(old, between.filter { !old.isStatus($0) }) {
                out += entire(Set(own.filter(left.contains)), between)
                continue
            }
            // A tool's output goes or stays with the tool's row: how much of it is shown is another matter at every width.
            for block in blocks where block.isTool && block.rows.lowerBound <= bottom && block.rows.upperBound > top && block.rows.contains(where: left.contains) {
                let isDrawn = drawnBlocks.contains { $0.isTool && $0.letters.upperBound > b && $0.letters.lowerBound < d && Rows.isCut(old.letters[block.title], fresh.letters[$0.title]) }
                for row in block.rows where !old.isEmpty(row) { if isDrawn { left.remove(row) } else if !old.isStatus(row) { left.insert(row) } }
            }
            guard !left.isEmpty else { continue }
            // A stretch of its own stays whole, with its blank rows and edges, but for whole rows at its ends that the drawing
            // has right here; else only what the drawing has not.
            guard left.count * 2 >= lines else { out += entire(left); continue }
            func isHere(_ row: Int) -> Bool {
                let own = old.letters[old.starts[row]..<old.end(row)]
                return !left.contains(row) && own.count >= Known.span && here.fresh + own.count <= next.fresh.lowerBound
                    && (here.fresh...(next.fresh.lowerBound - own.count)).contains { fresh.letters[$0] == own.first && fresh.letters[$0..<($0 + own.count)].elementsEqual(own) }
            }
            var first = between.first { !isHere($0) } ?? top, last = (between.last { !isHere($0) } ?? bottom) + 1
            while first > rows.lowerBound, old.isEmpty(first - 1) { first -= 1 }
            while last < rows.upperBound, old.isEmpty(last) { last += 1 }
            out += first..<last; out += entire(left)
        }
        return (out, cut)
    }
    /// The blocks that both have, in order: first those each has once, then between them as many letters as possible, the
    /// latest ones where there is a choice (both texts end alike).
    private static func same(_ a: [Rows.Block], _ b: [Rows.Block], _ old: Rows, _ fresh: Rows) -> [(old: Int, fresh: Int)] {
        let ka = a.map { hash(old.letters, $0.title) }, kb = b.map { hash(fresh.letters, $0.title) }
        func equal(_ i: Int, _ j: Int) -> Bool {
            // A tool that has only begun does not stand for one that is done.
            ka[i] == kb[j] && a[i].isTool == b[j].isTool && !(b[j].isRunning && !a[i].isRunning)
                && old.letters[a[i].title].elementsEqual(fresh.letters[b[j].title])
        }
        var once: [UInt64: Int] = [:], times: [UInt64: Int] = [:]
        for (at, key) in kb.enumerated() { once[key] = once[key] == nil ? at : -1 }
        for key in ka { times[key, default: 0] += 1 }
        let fixed = longestInOrder(ka.indices.compactMap { at in
            guard times[ka[at]] == 1, let there = once[ka[at]], there >= 0, equal(at, there) else { return nil }
            return (at, there)
        })
        var out: [(old: Int, fresh: Int)] = [], here = (old: 0, fresh: 0)
        for next in fixed + [(a.count, b.count)] {
            let theirs = Set(kb[here.fresh..<next.fresh]), mine = (here.old..<next.old).filter { theirs.contains(ka[$0]) }
            let ours = Set(mine.map { ka[$0] }), other = (here.fresh..<next.fresh).filter { ours.contains(kb[$0]) }
            let wide = other.count + 1
            if !mine.isEmpty, !other.isEmpty, mine.count * wide <= 8_000_000 {
                var best = [Int32](repeating: 0, count: (mine.count + 1) * wide)
                for i in 1...mine.count { for j in 1...other.count {
                    var most = max(best[(i - 1) * wide + j], best[i * wide + j - 1])
                    if equal(mine[i - 1], other[j - 1]) { most = max(most, best[(i - 1) * wide + j - 1] + Int32(a[mine[i - 1]].title.count)) }
                    best[i * wide + j] = most
                } }
                var i = mine.count, j = other.count, pairs: [(old: Int, fresh: Int)] = []
                while i > 0, j > 0 {
                    let all = best[i * wide + j]
                    if equal(mine[i - 1], other[j - 1]), all == best[(i - 1) * wide + j - 1] + Int32(a[mine[i - 1]].title.count) { i -= 1; j -= 1; pairs.append((mine[i], other[j])) }
                    else if all == best[i * wide + j - 1] { j -= 1 } else { i -= 1 }
                }
                out += pairs.reversed()
            }
            if next.old < a.count { out.append(next) }
            here = (next.old + 1, next.fresh + 1)
        }
        return out
    }
    /// The most pairs whose places grow in both.
    private static func longestInOrder(_ pairs: [(old: Int, fresh: Int)]) -> [(old: Int, fresh: Int)] {
        var ends: [Int] = [], before = [Int](repeating: -1, count: pairs.count)
        for (index, pair) in pairs.enumerated() {
            var low = 0, high = ends.count
            while low < high { let middle = (low + high) / 2; if pairs[ends[middle]].fresh < pair.fresh { low = middle + 1 } else { high = middle } }
            if low > 0 { before[index] = ends[low - 1] }
            if low == ends.count { ends.append(index) } else { ends[low] = index }
        }
        var out: [(old: Int, fresh: Int)] = [], at = ends.last ?? -1
        while at >= 0 { out.append(pairs[at]); at = before[at] }
        return out.reversed()
    }
}

extension BackendTerminalRedraw.Rows {
    /// A paragraph, or a tool's row with its output.
    struct Block {
        var rows: Range<Int>
        /// Places in `letters`: all of it, and what tells it from others (of a tool its own row, without the output).
        var letters: Range<Int>, title: Range<Int>
        var isTool = false
        /// A tool without any output yet.
        var isRunning = false
    }
    func blocks(_ range: Range<Int>) -> [Block] {
        var out: [Block] = [], apart = true
        for row in range {
            guard !isEmpty(row) else { apart = true; continue }
            let first = letters[starts[row]], end = end(row)
            // A tool's output is set in, also after a blank row of its own.
            let begins = first == 0x23fa || first == 0x25cf || first == 0x276f || apart && !(out.last?.isTool == true && indents[row] >= 4)
            apart = false
            guard !begins, var block = out.last else { out.append(.init(rows: row..<(row + 1), letters: starts[row]..<end, title: starts[row]..<end)); continue }
            if first == 0x23bf, !block.isTool { block.isTool = true; block.isRunning = true }
            block.rows = block.rows.lowerBound..<(row + 1); block.letters = block.letters.lowerBound..<end
            if !block.isTool { block.title = block.letters } else if !isStatus(row) { block.isRunning = false }
            out[out.count - 1] = block
        }
        return out
    }
    /// The rows in `range` that have some of these letters.
    func rows(_ part: Range<Int>, in range: Range<Int>) -> [Int] {
        var low = range.lowerBound, high = range.upperBound
        while low < high { let middle = (low + high) / 2; if end(middle) > part.lowerBound { high = middle } else { low = middle + 1 } }
        var out: [Int] = []
        while low < range.upperBound, starts[low] < part.upperBound { if !isEmpty(low) { out.append(low) }; low += 1 }
        return out
    }
    /// Some of the rows, as if there were no others.
    func only(_ rows: [Int]) -> Self {
        var letters: [UInt32] = [], starts: [Int] = [], begins: [Bool] = []
        for row in rows { starts.append(letters.count); letters += text(row); begins += self.begins[self.starts[row]..<end(row)] }
        return .init(letters: letters, starts: starts, begins: begins, ruled: rows.map { ruled[$0] }, barred: rows.map { barred[$0] },
                     indents: rows.map { indents[$0] }, blank: rows.map { blank[$0] })
    }
    /// What is left of a row that is cut at the edge ("…" at its end); nil for a whole row and for one with too little left.
    func cut(_ row: Int) -> ArraySlice<UInt32>? {
        let all = text(row)
        return all.count > 12 && all.last == 0x2026 ? all.dropLast() : nil
    }
    /// The rows that together are just these letters, each time they are there.
    func places(of wanted: [UInt32]) -> [Range<Int>] {
        (0..<count).compactMap { first in
            guard !isEmpty(first), starts[first] + wanted.count <= letters.count, letters[starts[first]] == wanted.first,
                  letters[starts[first]..<(starts[first] + wanted.count)].elementsEqual(wanted),
                  let last = (first..<count).first(where: { end($0) >= starts[first] + wanted.count }), end(last) == starts[first] + wanted.count else { return nil }
            return first..<(last + 1)
        }
    }
    /// The same tool's row, one of them cut shorter ("…").
    static func isCut(_ a: ArraySlice<UInt32>, _ b: ArraySlice<UInt32>) -> Bool {
        func open(_ text: ArraySlice<UInt32>) -> ArraySlice<UInt32>? { text.lastIndex(of: 0x2026).flatMap { text.endIndex - $0 <= 2 ? text[..<$0] : nil } }
        if let a = open(a), a.count >= 12, b.starts(with: a) { return true }
        if let b = open(b), b.count >= 12, a.starts(with: b) { return true }
        return a.elementsEqual(b)
    }
    /// The row's words, as places in `letters`.
    func words(_ row: Int) -> [Range<Int>] {
        var out: [Range<Int>] = [], first = starts[row]
        let end = end(row)
        guard first < end else { return [] }
        for index in (first + 1)..<max(end, first + 1) where begins[index] { out.append(first..<index); first = index }
        return out + [first..<end]
    }
    /// The letters of a row.
    func text(_ row: Int) -> ArraySlice<UInt32> { letters[starts[row]..<end(row)] }
    /// Something is written in the last rows: there can be more than the screen shows.
    var isFull: Bool { !blank.suffix(3).allSatisfy { $0 } }
    /// The row begins a message, a tool or a note of the conversation.
    func isMessage(_ row: Int) -> Bool { !isEmpty(row) && [0x23fa, 0x25cf, 0x276f, 0x273b].contains(letters[starts[row]]) }
    /// The frame a very old Claude Code has around its first rows, from edge to edge.
    var frame: Range<Int>? {
        let welcome = "WelcometoClaudeCode".unicodeScalars.map(\.value)
        guard let first = blank.firstIndex(of: false), first + 1 < count, ruled[first], text(first + 1).starts(with: welcome) || text(first + 1).dropFirst().starts(with: welcome),
              let last = ((first + 2)..<Swift.max(first + 2, Swift.min(first + 20, count))).first(where: { ruled[$0] }) else { return nil }
        return first..<(last + 1)
    }
    /// His command, its empty answer, and the tips a session begins with.
    func isLeftByClear(_ rows: [Int]) -> Bool {
        func begins(_ row: Int, _ words: String) -> Bool { text(row).starts(with: words.unicodeScalars.map(\.value)) }
        var tips = false
        return rows.allSatisfy { row in
            if begins(row, "Tipsforgettingstarted") { tips = true; return true }
            if tips, let first = text(row).first, (0x31...0x39).contains(first), text(row).dropFirst().first == 0x2e { return true }
            return begins(row, ">/clear") || begins(row, "⎿(nocontent)") || begins(row, "※Tip:")
        }
    }
    /// The session's own first rows (the program's name, the model, the folder): at most four, up to a blank one, or its frame.
    var head: Range<Int> {
        guard let first = blank.firstIndex(of: false), first < box else { return 0..<0 }
        if let frame, frame.upperBound <= box { return frame }
        return first..<((first..<Swift.min(first + 4, box)).first { blank[$0] || isMessage($0) } ?? Swift.min(first + 4, box))
    }
    /// The places where this text has the same first rows as that drawing, each as wide as it was then: a row can be cut at the edge
    /// ("with medium …") or in its middle ("/…/shop"), broken in two, or two of them be one. Another version, model or folder is not the same.
    func heads(like fresh: Self, at place: Range<Int>? = nil) -> [Range<Int>] {
        let head = (place ?? fresh.head).filter { !fresh.isEmpty($0) }
        guard let name = head.first, fresh.text(name).starts(with: "ClaudeCodev".unicodeScalars.map(\.value)) else { return [] }
        return (0..<box).compactMap { row in
            guard !isEmpty(row), Self.isCut(text(row), fresh.text(name)) else { return nil }
            let end = ((row + 1)..<Swift.min(row + 8, box)).first { blank[$0] || isMessage($0) } ?? Swift.min(row + 4, box)
            let all = letters[starts[row]..<self.end(end - 1)]
            func isHere(_ part: ArraySlice<UInt32>) -> Bool {
                part.isEmpty || part.count <= all.count && (all.startIndex...(all.endIndex - part.count)).contains { all[$0] == part.first && all[$0..<($0 + part.count)].elementsEqual(part) }
            }
            return head.dropFirst().allSatisfy { there in
                let own = fresh.text(there)
                if own.split(separator: 0x2026).allSatisfy(isHere) { return true }
                return (row..<end).contains { at in
                    let parts = text(at).split(separator: 0x2026)
                    return parts.reduce(0) { $0 + $1.count } >= 8 && text(at).contains(0x2026) && parts.allSatisfy { part in
                        own.indices.contains { own[$0] == part.first && own[$0...].starts(with: part) }
                    }
                }
            } ? row..<end : nil
        }
    }
    /// Where the program's text box begins: the second last line across the screen, near the end of what is written. Without
    /// one: all rows. Text can hold two such lines too, and a table has them at its end, so the "❯" he types behind must
    /// follow: a box taken for text can stand twice, text taken for a box is lost.
    var box: Int {
        let end = (blank.lastIndex(of: false) ?? -1) + 1, lines = (max(0, end - 40)..<end).filter { ruled[$0] }
        guard lines.count >= 2, let last = lines.last, last + 8 > (0..<count).last(where: { !isEmpty($0) }) ?? 0 else { return count }
        let box = lines[lines.count - 2]
        return isTyping(box + 1) ? box : count
    }
    /// What he is typing: the rows between the text box's two lines.
    var draft: Range<Int> {
        let box = box
        guard box < count, let last = ((box + 1)..<count).first(where: { ruled[$0] }) else { return 0..<0 }
        return (box + 1)..<last
    }
    /// The row begins with the prompt's sign: "❯", in a very old Claude Code ">" in a frame of its own (no row of a table, which
    /// has one above it).
    private func isTyping(_ row: Int) -> Bool {
        guard !isEmpty(row) else { return false }
        return letters[starts[row]] == 0x276f || letters[starts[row]] == 0x3e && barred[row] && !(row > 1 && barred[row - 2])
    }
    /// A line that sums up what tools did: it is not finished ("…") or can be opened.
    func isSummary(_ row: Int) -> Bool {
        let hint = "(ctrl+o".unicodeScalars.map(\.value), own = text(row)
        return own.contains(0x2026) || own.indices.contains { own[$0] == hint[0] && own[$0...].starts(with: hint) }
    }
    /// The line that says how much of a long output is not shown.
    func isMore(_ row: Int) -> Bool { letters[starts[row]..<end(row)].starts(with: [0x2026, 0x2b]) }
    /// A line that tells how far the program is, true for a moment only: "✻ Working… (12s)", its tip, "Running…".
    func isStatus(_ row: Int) -> Bool {
        let text = String(String.UnicodeScalarView(letters[starts[row]..<Swift.min(end(row), starts[row] + 60)].compactMap(Unicode.Scalar.init)))
        return text.first.map { "·✢✳✶✻✽*".contains($0) } == true && text.contains("…") || text.hasPrefix("⎿Tip:") || text.hasPrefix("⎿Running…")
    }
}
