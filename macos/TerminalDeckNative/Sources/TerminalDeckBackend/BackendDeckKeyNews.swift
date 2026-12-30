import Foundation
import TerminalDeckNativeCore

/// News for one access key that is not about a session or a task (26 Dec 2026): a browser page the person gave back,
/// and work that went on by itself (`BackendDeckWorkNews.swift` has those names). It goes through the same queue as everything
/// `notifications_wait` answers. A new kind: add its name to `kinds` and post it with `BackendDeckCoreEventsComposition.publishNews`.
public enum BackendDeckKeyNews {
    public static let kinds: Set<String> = [BackendBrowserHandoverNews.kind, callFinished, deviceReady, deviceFailed, serverReady, serverFailed, serverStopped]

    public static func valid(_ event: NativeRPCValue) -> Bool { kinds.contains(event["type"].string ?? "") }

    public static func event(kind: String, fields: [(String, NativeRPCValue)], suggestedTool: String? = nil, note: String) -> NativeRPCValue {
        var rows: [(String, NativeRPCValue)] = [("id", .string(kind + "-" + UUID().uuidString.lowercased())), ("type", .string(kind)),
                                                ("at", .number(Date().timeIntervalSince1970 * 1_000))]
        rows += fields
        if let suggestedTool { rows.append(("suggestedTool", .string(suggestedTool))) }
        rows.append(("note", .string(note)))
        return BackendDeckCoreEventsSupport.object(rows)
    }
}

extension BackendDeckCoreEventsComposition {
    /// False when the key is gone or takes no notifications.
    @discardableResult public func publishNews(keyId: String, event: NativeRPCValue) async -> Bool {
        guard BackendDeckKeyNews.valid(event) else { return false }
        return await hub.enqueue(keyId: keyId, event: event)
    }
}
