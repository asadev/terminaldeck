import Foundation
import TerminalDeckNativeCore

/// The answer of a call that took longer than its caller could wait (26 Dec: until now it was thrown away). It is kept
/// under a ticket, the key hears through `notifications_wait` when it is there, and it is given once, within an hour.
/// In memory only: an answer can hold anything, and after a restart of the app the call itself is gone too.
public actor BackendDeckCoreLateAnswers {
    public static let keptSeconds: Double = 3_600, most = 60
    public enum Found: Sendable { case answer(BackendDeckCoreSecurityCallResult), working(tool: String), unknown }
    private struct Entry { let key: String; let tool: String; let at: Double; var result: BackendDeckCoreSecurityCallResult?; var endedAt: Double? }
    private var entries: [String: Entry] = [:]
    private let now: @Sendable () -> Double
    private var news: (@Sendable (_ keyID: String, NativeRPCValue) async -> Void)?
    public init(now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }) { self.now = now }
    public func setNews(_ news: @escaping @Sendable (String, NativeRPCValue) async -> Void) { self.news = news }

    public nonisolated static func ticket() -> String { "call-" + UUID().uuidString.lowercased().prefix(8) }
    /// The ticket a call asks for: tools_look with a ticket, also through tools_run where the list does not show it.
    static func asked(_ tool: String?, _ arguments: NativeRPCValue) -> String? {
        var arguments = arguments
        if tool == "tools.run" {
            guard let target = try? BackendDeckCoreCatalogueRunTarget.parse(arguments),
                  [BackendDeckCoreCatalogueDescribe.lookID, BackendDeckCoreCatalogueDescribe.lookWire].contains(target.name) else { return nil }
            arguments = target.arguments
        } else if tool != BackendDeckCoreCatalogueDescribe.lookID { return nil }
        guard arguments["name"].isNullish, let ticket = arguments["ticket"].string, !ticket.isEmpty else { return nil }
        return ticket
    }
    /// "Still running" for a caller that gets the answer later.
    static func stillRunning(_ ticket: String, tool: String, seconds: Double?, caller: BackendDeckCoreSecurityCaller) -> NativeRPCValue {
        let how = caller.isFullControlKey || caller.compactList ? "tools_look with ticket \(ticket)" : "tools_run with name tools_look and arguments {\"ticket\": \"\(ticket)\"}"
        return BackendDeckCoreEventsSupport.object([("stillRunning", .bool(true)), ("tool", .string(tool)), ("ticket", .string(ticket)),
            ("note", .string("\(tool) is still working\(seconds.map { " after \(Int($0)) seconds" } ?? ""); it was not cancelled and goes on by itself. Do not repeat it and do not keep asking: notifications_wait answers with call.finished as soon as it is done, and \(how) then gives its answer, once, within the hour."))])
    }
    func open(_ ticket: String, key: String, tool: String) {
        prune()
        // The call may have ended in the same moment.
        if entries[ticket] == nil { entries[ticket] = Entry(key: key, tool: tool, at: now(), result: nil, endedAt: nil) }
    }
    func finish(_ ticket: String, key: String, tool: String, result: BackendDeckCoreSecurityCallResult?) async {
        let ended = result ?? .init(ok: false, value: .null, error: "the call could not be authenticated for this exchange", refusal: nil, row: .null)
        entries[ticket] = Entry(key: key, tool: tool, at: entries[ticket]?.at ?? now(), result: ended, endedAt: now())
        prune()
        await news?(key, BackendDeckKeyNews.event(kind: BackendDeckKeyNews.callFinished,
            fields: [("callTicket", .string(ticket)), ("tool", .string(tool)), ("ok", .bool(ended.ok))], suggestedTool: BackendDeckCoreCatalogueDescribe.lookWire,
            note: "\(tool) has \(ended.ok ? "finished" : "ended with an error"). Its answer: tools_look with ticket \(ticket), once, within the hour."))
    }
    func take(_ ticket: String, key: String) -> Found {
        prune()
        guard let entry = entries[ticket], entry.key == key else { return .unknown }
        guard let result = entry.result else { return .working(tool: entry.tool) }
        entries[ticket] = nil
        return .answer(result)
    }
    private func prune() {
        let time = now()
        entries = entries.filter { $0.value.endedAt.map { time - $0 < Self.keptSeconds } ?? true }
        let ended = entries.filter { $0.value.endedAt != nil }.sorted { ($0.value.endedAt ?? 0) < ($1.value.endedAt ?? 0) }
        for old in ended.prefix(max(0, ended.count - Self.most)) { entries[old.key] = nil }
    }
}
