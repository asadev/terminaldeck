import Foundation
import TerminalDeckNativeCore

/// What one command printed, as plain text: colour and cursor codes removed, a progress line kept in its last state.
/// The beginning and the end of a very long output are kept, never more than about 5 MB. It is held in memory only and
/// passes the shared masker when it is answered, so a secret is judged with the text around it.
struct BackendCommandOutput: Sendable {
    static let headBytes = 1_048_576, tailBytes = 3_145_728, longestLine = 65_536
    /// Up to this many bytes in one answer; a longer output shows its beginning and its end.
    static let answerBytes = 200_000, answerHead = 60_000

    private enum Mode: Sendable { case text, escape, control, string, stringEscape }
    private var mode = Mode.text
    private var line: [UInt8] = []
    private var returned = false
    private var head: [UInt8] = []
    private var tail: [UInt8] = []
    private(set) var total = 0

    mutating func append(_ text: String) { for byte in text.utf8 { take(byte) } }
    /// The last line has no line end when the command stops.
    mutating func finish() { if !line.isEmpty { store(line); line.removeAll() }; returned = false; mode = .text }

    /// Whether the end of both is the same, as far back as both go. `kept` may begin in the middle of a line.
    func endsLike(_ kept: BackendCommandOutput) -> Bool {
        var mine = self, other = kept
        mine.finish(); other.finish()
        let a = mine.tail.isEmpty ? mine.head : mine.tail, b = other.tail.isEmpty ? other.head : other.tail
        let whole = b.firstIndex(of: 0x0a).map { b[($0 + 1)...] } ?? b[...]
        let count = min(a.count, whole.count)
        return a.suffix(count).elementsEqual(whole.suffix(count))
    }

    private mutating func take(_ byte: UInt8) {
        switch mode {
        case .text: break
        case .escape:
            switch byte {
            case 0x5b: mode = .control                                   // ESC [
            case 0x5d, 0x50, 0x58, 0x5e, 0x5f: mode = .string            // ESC ] P X ^ _
            case 0x20...0x2f: break                                       // ESC ( B and the like: one more byte
            default: mode = .text
            }
            return
        case .control:
            if (0x40...0x7e).contains(byte) { mode = .text }
            return
        case .string:
            if byte == 0x07 { mode = .text } else if byte == 0x1b { mode = .stringEscape }
            return
        case .stringEscape:
            mode = byte == 0x5c ? .text : .string
            return
        }
        switch byte {
        case 0x1b: mode = .escape
        case 0x0a: line.append(byte); store(line); line.removeAll(keepingCapacity: true); returned = false
        case 0x0d: returned = true
        case 0x08:
            while let last = line.popLast(), last & 0xc0 == 0x80 {}
        case 0x09, 0x20...0x7e, 0x80...0xff:
            // Text after a bare carriage return is written over the line (a progress bar).
            if returned { line.removeAll(keepingCapacity: true); returned = false }
            line.append(byte)
            if line.count >= Self.longestLine { store(line); line.removeAll(keepingCapacity: true) }
        default: break
        }
    }
    private mutating func store(_ bytes: [UInt8]) {
        total += bytes.count
        // The beginning ends at a whole line and never grows again once the end has started.
        if tail.isEmpty, head.count + bytes.count <= Self.headBytes { head += bytes; return }
        tail += bytes
        if tail.count > Self.tailBytes + Self.headBytes {
            var cut = tail.count - Self.tailBytes
            while cut < tail.count, tail[cut - 1] != 0x0a, cut < tail.count - Self.tailBytes / 2 { cut += 1 }
            tail.removeFirst(cut)
        }
    }

    struct Part: Equatable, Sendable { var from: Int; var to: Int; var text: String }
    struct Answer: Equatable, Sendable {
        var parts: [Part]
        /// Where the next call goes on to read what was printed after this answer.
        var next: Int
        var total: Int
        /// The part between the beginning and the end that this answer leaves out.
        var omitted: Range<Int>?
        /// The part that is no longer held at all.
        var gone: Range<Int>?
        /// Printed without a line end so far (a question, a progress bar).
        var unfinished: String
    }
    private var kept: Range<Int>? { let start = total - tail.count; return start > head.count ? head.count..<start : nil }

    /// From `offset` on, or without one the whole output, a long one as its beginning and its end.
    func answer(from offset: Int? = nil) -> Answer {
        let gone = kept, unfinished = Self.masked(line)
        func answer(_ parts: [Part], next: Int, omitted: Range<Int>? = nil) -> Answer {
            .init(parts: parts.filter { $0.to > $0.from }, next: next, total: total, omitted: omitted, gone: gone, unfinished: unfinished)
        }
        if let offset {
            var from = max(0, min(offset, total))
            if let gone, gone.contains(from) { from = gone.upperBound }
            let end = gone.map { from < $0.lowerBound ? $0.lowerBound : total } ?? total
            let part = part(from, min(from + Self.answerBytes, end), limit: end)
            return answer([part], next: gone?.lowerBound == part.to ? gone!.upperBound : part.to)
        }
        if total <= Self.answerBytes { return answer([part(0, total, limit: total)], next: total) }
        let first = part(0, Self.answerHead, limit: head.count)
        var start = max(first.to, total - (Self.answerBytes - Self.answerHead))
        if let gone { start = max(start, gone.upperBound) }
        let last = part(lineStart(start, before: total), total, limit: total)
        return answer([first, last], next: total, omitted: first.to < last.from ? first.to..<last.from : nil)
    }
    private func byte(_ at: Int) -> UInt8 { at < head.count ? head[at] : tail[at - (total - tail.count)] }
    /// Held bytes of one side only (never across the part that is gone).
    private func bytes(_ from: Int, _ to: Int) -> [UInt8] {
        guard from < to else { return [] }
        let base = total - tail.count
        if to <= head.count { return Array(head[from..<to]) }
        if from >= base { return Array(tail[(from - base)..<(to - base)]) }
        return Array(head[from...]) + Array(tail[..<(to - base)])
    }
    /// The first line start at or after `at`, or the nearest place between two words or letters in a very long line.
    private func lineStart(_ at: Int, before end: Int) -> Int {
        guard at > 0, at < end else { return at }
        var cursor = at
        while cursor < min(end, at + 8_192) { if byte(cursor - 1) == 0x0a { return cursor }; cursor += 1 }
        cursor = at
        while cursor < min(end, at + 8_192) { if byte(cursor - 1) == 0x20 { return cursor }; cursor += 1 }
        cursor = at
        while cursor < end, byte(cursor) & 0xc0 == 0x80 { cursor += 1 }
        return cursor
    }
    private func lineEnd(_ at: Int, after start: Int) -> Int {
        var cursor = at
        while cursor > max(start, at - 8_192) { if byte(cursor - 1) == 0x0a { return cursor }; cursor -= 1 }
        cursor = at
        while cursor > max(start, at - 8_192) { if byte(cursor - 1) == 0x20 { return cursor }; cursor -= 1 }
        cursor = at
        while cursor > start, byte(cursor) & 0xc0 == 0x80 { cursor -= 1 }
        return cursor > start ? cursor : at
    }
    private func part(_ from: Int, _ to: Int, limit: Int) -> Part {
        let end = to < limit ? lineEnd(to, after: from) : limit
        // What stands before this part decides whether it begins inside a private key.
        var before = max(0, from - 16_384)
        if let gone = kept, from >= gone.upperBound { before = max(before, gone.upperBound) }
        return .init(from: from, to: end, text: Self.masked(bytes(from, end), before: bytes(before, from)))
    }

    private static let keyBegin = "-----BEGIN ", keyEnd = "-----END ", hiddenKey = "[private key hidden]"
    /// The shared masker, and a private key block of which only a piece is in this part.
    static func masked(_ bytes: [UInt8], before: [UInt8] = []) -> String {
        guard !bytes.isEmpty else { return "" }
        var text = String(decoding: bytes, as: UTF8.self), prefix = ""
        if openKey(String(decoding: before, as: UTF8.self)) != nil {
            guard let end = text.range(of: keyEnd) else { return hiddenKey + "\n" }
            let line = text[end.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
            prefix = hiddenKey; text = String(text[line...])
        }
        if let open = openKey(text) { text = String(text[..<open]) + hiddenKey + "\n" }
        return BackendDeckCoreSecurityActionLog.hideSecrets(prefix + text)
    }
    private static func openKey(_ text: String) -> String.Index? {
        guard let begin = text.range(of: keyBegin, options: .backwards), text[begin.upperBound...].range(of: keyEnd) == nil,
              text[begin.upperBound...].prefix(60).contains("PRIVATE KEY") else { return nil }
        return begin.lowerBound
    }
}
