import Foundation

public enum ChatRenderedContent {
    /// The phone and agent read the same projected message as the Mac, after deltas
    /// have been joined. A raw delta is never treated as a complete visual fence.
    public static func messages(_ events: [NativeRPCValue]) -> NativeRPCValue {
        let decoded = events.compactMap { try? HootChatEvent(wire: $0) }
        return .array(HootChatProjection.rows(decoded).compactMap { row in
            guard [.user, .message, .textDelta].contains(row.kind), let text = row.value["text"].string else { return nil }
            return .object([.init("rowId", .string(row.id)), .init("sequence", .number(Double(row.sequence))),
                .init("text", .string(text)), .init("blocks", ChatMarkdown.renderedBlocks(text, streaming: row.kind == .textDelta))])
        })
    }
    /// A large reply keeps its event identity in the bounded phone frame. New
    /// clients fetch the complete immutable source; older ones retain a real prefix.
    public static func phoneEvent(_ value: NativeRPCValue) -> NativeRPCValue {
        guard let event = try? HootChatEvent(wire: value), [.user, .message, .textDelta].contains(event.record.kind),
              let text = event.record.value["text"].string,
              (text.utf8.count > 32_768 || (text.contains("![") && !ChatMarkdownImages.references(text).isEmpty)),
              let row = HootChatProjection.rows([event]).first(where: { [.user, .message, .textDelta].contains($0.kind) }) else { return value }
        let preview = text.utf8.count > 32_768 ? String(decoding: text.utf8.prefix(8_192), as: UTF8.self) : text
        let source = NativeRPCValue.object([.init("type", .string("richMessage")), .init("rowId", .string(row.id)),
            .init("bytes", .number(Double(text.utf8.count))), .init("revision", .number(Double(event.sequence)))])
        return value.setting("value", event.record.value.setting("text", .string(preview)).setting("richSource", source))
    }

    static let phoneResultLimit = 16_384, phoneResultText = 8_192
    /// A tool's long result (a file it read, a command's output) as its beginning: one event larger than a phone's frame
    /// cut the page there, and nothing before it could be loaded. The conversation itself is untouched, and so is the
    /// Cloud's readable copy (it has no such frame). Other events pass unchanged.
    public static func phoneToolResult(_ value: NativeRPCValue) -> NativeRPCValue {
        guard value["kind"].string == HootChatKind.toolResult.rawValue else { return value }
        func size(_ part: NativeRPCValue) -> Int { (try? part.encodedJSON().count) ?? Int.max }
        guard size(value) > phoneResultLimit else { return value }
        func beginning(_ text: String, _ bytes: Int) -> String {
            text.utf8.count > bytes ? String(decoding: text.utf8.prefix(bytes), as: UTF8.self) + "\n…" : text
        }
        func shorter(_ part: NativeRPCValue, depth: Int = 0) -> NativeRPCValue {
            switch part {
            case .string(let text): return .string(beginning(text, phoneResultText / 2))
            case .array(let items) where depth < 16: return .array(items.map { shorter($0, depth: depth + 1) })
            case .object(let fields) where depth < 16: 
                // Half a picture is no picture: its bytes go whole or not at all.
                return .object(fields.map { field in
                    if field.key == "data", let bytes = field.value.string, bytes.utf8.count > phoneResultText / 2 { return .init(field.key, .string("")) }
                    return .init(field.key, shorter(field.value, depth: depth + 1))
                })
            default: return part
            }
        }
        // `details` repeats the output in the AI's own shape; no phone reads it.
        var body = value["value"].removing("details")
        for key in ["output", "error"] where size(body[key]) > phoneResultText {
            if let text = body[key].string { body = body.setting(key, .string(beginning(text, phoneResultText))); continue }
            let kept = shorter(body[key])
            body = body.setting(key, size(kept) <= phoneResultLimit ? kept
                : .string(beginning((try? String(decoding: kept.encodedJSON(), as: UTF8.self)) ?? "", phoneResultText)))
        }
        return value.setting("value", body)
    }

    public static func phoneMessages(_ events: [NativeRPCValue]) -> NativeRPCValue {
        let all = messages(events).elements ?? []
        func visuals(_ blocks: [NativeRPCValue]) -> [NativeRPCValue] {
            blocks.flatMap { block -> [NativeRPCValue] in
                if ["visual", "svg", "mermaid", "math"].contains(block["type"].string ?? "") { return [block] }
                let children = block["children"].elements ?? []
                let items = (block["items"].elements ?? []).flatMap { $0.elements ?? [] }
                return visuals(children + items)
            }
        }
        return .array(all.compactMap { message in
            let blocks = visuals(message["blocks"].elements ?? [])
            guard !blocks.isEmpty else { return nil }
            return .object([.init("rowId", message["rowId"]), .init("sequence", message["sequence"]), .init("blocks", .array(blocks))])
        })
    }
    public static func snapshot(_ value: NativeRPCValue) -> NativeRPCValue {
        value.setting("renderedMessages", messages(value["events"].elements ?? []))
    }
}
