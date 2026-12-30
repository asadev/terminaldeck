import Foundation

/// A session's history first, then its live output — and nothing shown until the
/// history is in (`terminal-backfill.ts`).
///
/// The screen subscribes to `session:data` *before* it asks for `session:scrollback`,
/// so nothing printed in between is lost. Chunks that arrive while the read is in
/// flight are held and written after the history, which is the order they happened
/// in. Over the native bridge the events and the read travel on different
/// connections, so a held chunk may already be at the end of the history it
/// follows; those are dropped instead of printed twice (the engine's scrollback is
/// the very chunks it pushes, joined, so a chunk that was in time for the read is
/// exactly at its end).
///
/// 25 Dec (the newest lines shown twice in a tab opened on a printing shell, Codex or Gemini session): the history
/// is a freshly drawn screen since 27 Oct, so no chunk is ever "at its end". It now comes with the number of the last
/// output in it (`release(backlog:through:)`), and so do the chunks that are on their way meanwhile
/// (`BackendTerminalNumbering`): what is in the history already is dropped by number, held or still to arrive.
///
/// Pure: the caller writes what this hands back and runs the clock
/// (`holdLimit`) that releases the screen if the read never answers.
public struct TerminalBackfill: Sendable {
    /// The longest a screen may be held, whatever is still arriving (`HOLD_LIMIT_MS`).
    public static let holdLimit: TimeInterval = 2

    public private(set) var isHolding = true
    private var held: [(text: String, sequence: UInt64?)] = []
    /// The history holds everything up to this number; nil once output after it has come (or the history had none).
    private var through: UInt64?
    /// The newest number seen. A chunk without one is older than the first with one, or newer than all of them.
    private var newest: UInt64 = 0
    /// The beginning of an escape sequence that a dropped chunk ended in: the next chunk may finish it.
    private var unfinished: [UInt8] = []

    public init() {}

    /// One live chunk. Returns what to write now, or nil while it is held or when the history has it already.
    public mutating func push(_ chunk: String, sequence: UInt64? = nil) -> String? {
        guard isHolding else {
            guard through != nil else { return chunk }
            let now = sift(chunk, sequence)
            return now.isEmpty ? nil : now
        }
        held.append((chunk, sequence))
        return nil
    }

    /// A chunk without what the history has of it.
    private mutating func sift(_ chunk: String, _ sequence: UInt64?) -> String {
        guard let through else { return chunk }
        newest = max(newest, sequence ?? 0)
        if sequence.map({ $0 <= through }) ?? (newest < through) {
            let found = Self.questions(in: unfinished + Array(chunk.utf8))
            unfinished = found.unfinished
            return found.asked
        }
        self.through = nil
        defer { unfinished = [] }
        return String(decoding: unfinished, as: UTF8.self) + chunk
    }

    /// What is held so far is in a whole screen that has just arrived.
    public mutating func forgetHeld() { held.removeAll() }

    /// What to write once the hold ends: the history, then what arrived live
    /// while it was being read. Kept apart because only the second is the
    /// program speaking now — an old query in the history must not be answered.
    public struct Release: Equatable, Sendable {
        public let history: String
        public let live: String
        /// Both, in the order they are written.
        public var text: String { history + live }
    }

    /// The history is here (nil when the read failed or the hold ran out).
    /// Returns what to write, in order — or nil when already released, because
    /// every call after the first does nothing. `through`: the number of the last output in the history, when known.
    public mutating func release(backlog: String?, through: UInt64? = nil) -> Release? {
        guard isHolding else { return nil }
        isHolding = false
        let history = backlog ?? "", waited = held
        held.removeAll()
        guard backlog != nil, let through else {
            return Release(history: history, live: Self.unseen(waited.map(\.text), after: history).joined())
        }
        self.through = through
        var live = ""
        for chunk in waited { live += sift(chunk.text, chunk.sequence) }
        return Release(history: history, live: live)
    }

    /// What a program asked of its terminal in output that is not written again (where the cursor is, its colours, a
    /// copy to the clipboard): it draws nothing, is not in a drawn screen, and the program waits for the answer (Codex
    /// ends when nobody tells it the cursor's place). `unfinished`: the escape sequence the bytes end in the middle of.
    static func questions(in bytes: [UInt8]) -> (asked: String, unfinished: [UInt8]) {
        var asked: [UInt8] = [], at = 0
        while at < bytes.count {
            guard bytes[at] == 0x1b else { at += 1; continue }
            guard at + 1 < bytes.count else { return (String(decoding: asked, as: UTF8.self), Array(bytes[at...])) }
            var end = at + 2, isQuestion = false, complete = true
            switch bytes[at + 1] {
            case UInt8(ascii: "["):
                while end < bytes.count, (0x20...0x3f).contains(bytes[end]) { end += 1 }
                complete = end < bytes.count
                if complete, (0x40...0x7e).contains(bytes[end]) {
                    isQuestion = asks(control: bytes[(at + 2)..<end], final: bytes[end]); end += 1
                }
            case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
                while end < bytes.count, bytes[end] != 0x07, bytes[end] != 0x1b { end += 1 }
                // Its end is one bell, or an escape and a backslash; any other escape begins something new.
                complete = end < bytes.count && (bytes[end] == 0x07 || end + 1 < bytes.count)
                if complete {
                    isQuestion = asks(string: bytes[(at + 2)..<end], kind: bytes[at + 1])
                    if bytes[end] == 0x07 { end += 1 } else if bytes[end + 1] == UInt8(ascii: "\\") { end += 2 } else { isQuestion = false }
                }
            case 0x20...0x2f:
                while end < bytes.count, (0x20...0x2f).contains(bytes[end]) { end += 1 }
                complete = end < bytes.count
                end += 1
            case 0x1b: end = at + 1
            default: break
            }
            guard complete else { return (String(decoding: asked, as: UTF8.self), Array(bytes[at...])) }
            if isQuestion { asked += bytes[at..<end] }
            at = end
        }
        return (String(decoding: asked, as: UTF8.self), [])
    }
    private static func asks(control: ArraySlice<UInt8>, final: UInt8) -> Bool {
        let text = String(decoding: control, as: UTF8.self)
        switch final {
        case UInt8(ascii: "n"): return !text.hasPrefix(">")                 // status, the cursor's place
        case UInt8(ascii: "c"): return !text.hasPrefix("?")                 // what terminal it is
        case UInt8(ascii: "p"): return text.hasSuffix("$")                  // whether a mode is on
        case UInt8(ascii: "q"): return text.hasPrefix(">")                  // the terminal's name
        case UInt8(ascii: "u"): return text == "?"                          // the keyboard mode
        case UInt8(ascii: "t"): return ["11", "13", "14", "15", "16", "18", "19", "20", "21"].contains(text.prefix { $0 != ";" })
        default: return false
        }
    }
    private static func asks(string: ArraySlice<UInt8>, kind: UInt8) -> Bool {
        if kind == UInt8(ascii: "P") { return string.starts(with: "+q".utf8) || string.starts(with: "$q".utf8) }
        guard kind == UInt8(ascii: "]"), let number = Int(String(decoding: string.prefix { $0 != UInt8(ascii: ";") }, as: UTF8.self)) else { return false }
        return number == 52 || (number == 4 || (10...19).contains(number)) && string.last == UInt8(ascii: "?")
    }

    /// The held chunks that the history does not already end with.
    static func unseen(_ held: [String], after history: String) -> [String] {
        guard !held.isEmpty, !history.isEmpty else { return held }
        let tail = history.utf8
        var joined: [UInt8] = []
        var covered = 0
        for (index, chunk) in held.enumerated() {
            joined.append(contentsOf: chunk.utf8)
            if joined.count > tail.count { break }
            if tail.suffix(joined.count).elementsEqual(joined) { covered = index + 1 }
        }
        return Array(held.dropFirst(covered))
    }
}

/// What is drawn over a session once it has ended (`endedNotice` for `exited`).
public struct TerminalEndNotice: Equatable, Sendable {
    public let title: String
    public let detail: String
    public let actionLabel: String

    public static func exited(code: Int?) -> TerminalEndNotice {
        let said: String
        if let code, code != 0 {
            said = "The program running here exited with status \(code)."
        } else {
            said = "The program running here finished."
        }
        let detail = said + " What it printed is still above — nothing typed now goes anywhere."
        return TerminalEndNotice(title: "This session has ended", detail: detail, actionLabel: "Start another session here")
    }

    /// The line written into the terminal when the process exits (as the web pane does).
    public static let exitLine = "\r\n\u{1b}[2m[process exited]\u{1b}[0m\r\n"
}
