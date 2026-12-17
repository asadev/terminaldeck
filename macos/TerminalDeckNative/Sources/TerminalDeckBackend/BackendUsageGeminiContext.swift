import Foundation
import TerminalDeckNativeCore

extension BackendUsageService {
    /// Gemini rewrites JSON sessions and older releases append JSONL. Read the last actual reply's input count,
    /// never the sum of billed turns. Known Gemini models use the CLI's documented 1,048,576-token window.
    /// 12 Dec (R7): a conversation of any length is read from its end in growing steps (at most 8 MiB),
    /// so a long one keeps its reading; nothing found answers null (no reading), never an older figure.
    static func geminiContext(target: BackendTaskTranscriptTarget, now: Double) throws -> NativeRPCValue {
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int) ?? 0
        guard size > 0 else { return .null }
        var found: (message: NativeRPCValue, modified: Double)?
        for amount in [256 * 1024, 1024 * 1024, 8 * 1024 * 1024] {
            let tail = try BackendUsageIO.tail(path: target.path, roots: target.roots, bytes: amount)
            if let last = geminiLastReply(tail.0, json: target.path.hasSuffix(".json")) { found = (last, tail.1); break }
            if amount >= size { break }
        }
        guard let (last, modified) = found else { return .null }
        let tokens = last["tokens"]["input"].number.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        let model = last["model"].string
        let knownWindows: Set<String> = ["gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite",
            "gemini-3-pro-preview", "gemini-3-flash-preview", "gemini-3.1-pro-preview", "gemini-3.1-flash-lite-preview"]
        let window: Double? = model.flatMap { knownWindows.contains($0) ? 1_048_576 : nil }
        let percent = tokens.flatMap { count in window.map { count / $0 * 100 } }
        let at = BackendUsageIO.timestamp(last["timestamp"])
        return BackendUsageIO.object([
            ("provider", .string("gemini")), ("state", .string(tokens == nil ? "not-reported" : "ok")),
            ("tokens", BackendUsageIO.number(tokens)), ("window", BackendUsageIO.number(window)),
            ("percent", BackendUsageIO.number(percent)), ("windowBasis", window == nil ? .null : .string("model")),
            ("model", BackendUsageIO.string(model)), ("modelLabel", .null),
            ("source", BackendUsageIO.object([("sessionId", .string(URL(fileURLWithPath: target.path).deletingPathExtension().lastPathComponent)), ("chosen", .string("named"))])),
            ("reportedAt", .number(at > 0 ? at : modified)), ("observedAt", .number(now))
        ])
    }

    /// The newest `gemini` message in a tail that starts at a line boundary. JSONL: one message per line.
    /// JSON: raw newlines never sit inside a JSON string, so the tail starts between tokens; the last complete
    /// objects whose container opened before the tail are the newest messages (the whole record when it fits).
    static func geminiLastReply(_ text: String, json: Bool) -> NativeRPCValue? {
        guard json else {
            return text.split(separator: "\n").reversed().lazy.compactMap { try? NativeRPCValue.parseJSON(Data($0.utf8)) }
                .first { $0["type"].string == "gemini" }
        }
        let bytes = Array(text.utf8)
        var opens: [(byte: UInt8, at: Int)] = [], outermost: [Range<Int>] = [], inString = false, escaped = false
        for (index, byte) in bytes.enumerated() {
            if inString {
                if escaped { escaped = false } else if byte == 0x5c { escaped = true } else if byte == 0x22 { inString = false }
                continue
            }
            switch byte {
            case 0x22: inString = true
            case 0x7b, 0x5b: opens.append((byte, index))
            case 0x7d, 0x5d:
                guard let open = opens.popLast() else { continue }   // closes a container that opened before the tail
                guard open.byte == (byte == 0x7d ? 0x7b : 0x5b) else { opens.removeAll(); continue }
                if byte == 0x7d, opens.isEmpty { outermost.append(open.at..<(index + 1)) }
            default: break
            }
        }
        for range in outermost.reversed() {
            guard let value = try? NativeRPCValue.parseJSON(Data(bytes[range]), maximumBytes: bytes.count) else { continue }
            if let messages = value["messages"].elements { return messages.last { $0["type"].string == "gemini" } }
            if value["type"].string == "gemini" { return value }
        }
        return nil
    }
}
