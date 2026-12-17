import Foundation
import Darwin
import TerminalDeckNativeCore

/// 15 Dec (the smoothness work's later list): handing a session to another AI read the last 64 MB of its record
/// (`DeckMemoryFlowTranscripts.readNew` from nothing) at every switch. The hand-over uses the newest part: the first
/// message carries the newest messages that fit `budget` (and everything since the person's last message), and the
/// record the new AI may read holds the conversation that was read. So the record is now read from its END, a chunk at
/// a time, until it holds `reach` of conversation and nothing older could change the first message, or `readCap` was
/// read. A chat under both limits is read whole and handed over exactly as before; a bigger one gets the same first
/// message (only its count of earlier messages, which its record holds, is smaller) and a record of its newest part.
extension BackendSessionAIHandover {
    /// At most this much of a record is read, from its end (it was 64 MB).
    static let readCap: Int64 = 16 * 1024 * 1024
    static let readChunk = 1024 * 1024
    /// Conversation (UTF-8 bytes) the record keeps at least: twenty times the first message's budget.
    static let reach = 1_000_000

    struct Tail: Sendable { var pieces: [DeckMemoryFlowPiece]; var bytesRead: Int64; var earlierTranscript: String? = nil }

    /// Enough is in hand: `reach` of conversation, the person's last message among it (so it is their last one), and the
    /// first message's room used up before the oldest turn in hand (so no older turn would go in).
    static func enough(_ turns: [Turn], reach: Int = reach, budget: Int = budget) -> Bool {
        turns.reduce(0) { $0 + $1.text.utf8.count } >= reach && turns.contains(where: \.fromPerson)
            && carried(turns, budget: budget).count < turns.count
    }

    /// The newest part of a Claude Code or Codex record, read from its end a chunk at a time; `enough` is asked after each
    /// chunk with everything found so far, oldest first. The pieces are exactly what a forward read of the same stretch
    /// gives (`readNew`): whole lines only, so a line (and any character in it) cut by a chunk edge waits for the chunk
    /// holding its start; the line the stretch starts inside of is left out, unless it is the file's first; a half-written
    /// last line is left out; the size is taken once, so what is added meanwhile waits, and a file cut short meanwhile fails the handover. Gemini's own reader already keeps to the last 8 MB of its record.
    static func readTail(_ target: DeckMemoryFlowRecordTarget, cap: Int64 = readCap, chunk: Int = readChunk,
                         enough: ([DeckMemoryFlowPiece]) -> Bool) throws -> Tail {
        let canonical = NativeTranscriptPaths.canonical(target.path)
        guard target.roots.contains(where: { NativeTranscriptPaths.isDescendant(canonical, of: NativeTranscriptPaths.canonical($0)) }) else {
            throw NativeRPCError(code: "access-denied", message: "That conversation record is outside the session's own account folder.")
        }
        if target.provider == "gemini" {
            let file = URL(fileURLWithPath: canonical)
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let maximum = DeckMemoryFlowTranscripts.geminiMaximumBytes
            if size > maximum, file.pathExtension == "json" {
                return Tail(pieces: [], bytesRead: 0, earlierTranscript: canonical)
            }
            let read = try DeckMemoryFlowTranscripts.readNew(target, record: nil)
            guard !read.useTurnSignal, read.bytesRead == Int64(min(size, maximum)) else {
                throw NativeRPCError(code: "unavailable", message: "The conversation record could not be read.")
            }
            return Tail(pieces: read.pieces, bytesRead: read.bytesRead, earlierTranscript: size > maximum ? canonical : nil)
        }
        let descriptor = Darwin.open(canonical, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if descriptor < 0 {
            throw NativeRPCError(code: "unavailable", message: "The conversation record could not be opened (\(errno)).")
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw NativeRPCError(code: "unavailable", message: "The conversation record is not a plain file.")
        }
        let size = Int64(info.st_size), floor = max(0, size - max(0, cap)), step = Int64(max(1, chunk))
        let longest = DeckMemoryFlowTranscripts.maximumLineBytes
        typealias Line = (pieces: [DeckMemoryFlowPiece], shape: String?)
        func line(_ bytes: Data, at offset: Int64) -> Line? {
            guard !bytes.isEmpty, bytes.count <= longest else { return nil }
            var shape: String?, pieces: [DeckMemoryFlowPiece] = []
            DeckMemoryFlowTranscripts.parse(bytes, target: target, lineOffset: offset, family: &shape, into: &pieces)
            return pieces.isEmpty && shape == nil ? nil : (pieces, shape)
        }
        // Newest chunk first; inside one, oldest line first. A Codex file keeps the message shape of its oldest line read.
        var chunks: [[Line]] = []
        func found() -> [DeckMemoryFlowPiece] {
            let lines = chunks.reversed().joined()
            let family = lines.first { $0.shape != nil }?.shape
            return lines.flatMap { $0.shape == nil || $0.shape == family ? $0.pieces : [] }
        }
        // `head`: the bytes from `start` to the first line end after it (all of them while no line end was read: the
        // half-written last line). `ended`: a line end follows it. `overlong`: the line being gathered is over the cap.
        var start = size, bytesRead: Int64 = 0, head = Data(), ended = false, overlong = false
        while start > floor {
            let from = max(floor, start - step), want = Int(start - from)
            var buffer = Data(count: want)
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                var done = 0
                while done < want {
                    let count = pread(descriptor, base + done, want - done, off_t(from) + off_t(done))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    done += count
                }
                return done
            }
            guard got == want else {
                throw NativeRPCError(code: "unavailable", message: "The conversation record could not be read in full.")
            }
            bytesRead += Int64(got); start = from
            let ends = lineEnds(buffer)
            if let first = ends.first, let last = ends.last {
                var lines: [Line] = []
                for (end, next) in zip(ends, ends.dropFirst()) {
                    if let one = line(buffer.subdata(in: (end + 1)..<next), at: from + Int64(end + 1)) { lines.append(one) }
                }
                if ended, !overlong {
                    var whole = buffer.subdata(in: (last + 1)..<want); whole.append(head)
                    if let one = line(whole, at: from + Int64(last + 1)) { lines.append(one) }
                }
                chunks.append(lines)
                head = buffer.subdata(in: 0..<first); ended = true; overlong = false
            } else if !overlong {
                buffer.append(head); head = buffer
            }
            // A line longer than the cap is never a chat message: what is held of it goes.
            if head.count > longest { head = Data(); overlong = true }
            if start > floor, enough(found()) { break }
        }
        // The file's own first line; a stretch that starts inside a line leaves that line out, as `readNew` does.
        if start == 0, ended, !overlong, let one = line(head, at: 0) { chunks.append([one]) }
        return Tail(pieces: found(), bytesRead: bytesRead, earlierTranscript: start > 0 ? canonical : nil)
    }

    /// Where each line ends in `bytes`, in order.
    static func lineEnds(_ bytes: Data) -> [Int] {
        bytes.withUnsafeBytes { raw -> [Int] in
            guard let base = raw.baseAddress else { return [] }
            var ends: [Int] = [], at = 0
            while at < raw.count, let hit = memchr(base + at, 0x0A, raw.count - at) {
                let index = base.distance(to: UnsafeRawPointer(hit))
                ends.append(index); at = index + 1
            }
            return ends
        }
    }
}
