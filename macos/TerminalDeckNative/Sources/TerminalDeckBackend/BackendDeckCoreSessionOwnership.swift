import Foundation
import TerminalDeckNativeCore

/// Who started which session (26 Dec, his rule: "a connected agent never types into, stops or renames a session that
/// Asad started himself"). What an access key started is also kept in a file, so it is still its own after an update of
/// the app. A session nobody noted here counts as his.
final class BackendDeckCoreSecurityStarted: @unchecked Sendable {
    static let fileName = "session-starters.json", maximum = 2_000
    /// A development server's session: its starter may stop it, but its pauses are not news of a finished turn.
    static let serverPrefix = "server:"
    private let lock = NSLock()
    private var entries: [String: String] = [:]
    private var times: [String: Double] = [:]
    private var file: URL?
    private var report: @Sendable (String) -> Void = { _ in }

    func starter(_ id: String) -> String? { lock.withLock { entries[id] } }
    func isBy(_ id: String, _ starter: String) -> Bool {
        lock.withLock { entries[id] == starter || entries[Self.serverPrefix + id] == starter }
    }
    func note(_ id: String, starter: String) {
        guard !id.isEmpty else { return }
        lock.withLock {
            guard entries[id] != starter else { return }
            let kept = Self.isKept(starter) || entries[id].map(Self.isKept) == true
            entries[id] = starter; times[id] = Date().timeIntervalSince1970 * 1_000
            if kept { save() }
        }
    }
    func copilotSessions() -> [String] { lock.withLock { entries.filter { $0.value == "copilot" }.map(\.key) } }

    /// Read once at the start. What this run already noted wins over the file.
    func open(_ file: URL, report: @escaping @Sendable (String) -> Void) {
        lock.withLock {
            self.file = file; self.report = report
            do {
                guard let saved = try BackendDeckCoreEventsSupport.read(file) else { return }
                for field in saved["sessions"].fields ?? [] where entries[field.key] == nil {
                    guard let starter = field.value["starter"].string, Self.isKept(starter) else { continue }
                    entries[field.key] = starter; times[field.key] = field.value["at"].number ?? 0
                }
            } catch { report("[deck-control] could not read who started which session, so those count as the owner's: \(error.localizedDescription)") }
        }
    }
    private static func isKept(_ starter: String) -> Bool { starter.hasPrefix("key:") }
    private func save() {
        guard let file else { return }
        var kept = entries.filter { Self.isKept($0.value) }.map { (id: $0.key, starter: $0.value, at: times[$0.key] ?? 0) }
        kept.sort { $0.at == $1.at ? $0.id < $1.id : $0.at > $1.at }
        for old in kept.dropFirst(Self.maximum) { entries[old.id] = nil; times[old.id] = nil }
        let rows = kept.prefix(Self.maximum).map {
            NativeRPCValue.Field($0.id, BackendDeckCoreEventsSupport.object([("starter", .string($0.starter)), ("at", .number($0.at))]))
        }
        do { try BackendDeckCoreEventsSupport.write(BackendDeckCoreEventsSupport.object([("v", .number(1)), ("sessions", .object(rows))]), file: file) }
        catch { report("[deck-control] could not save who started which session: \(error.localizedDescription)") }
    }
}

/// The sessions one running call started.
final class BackendDeckCoreNotedSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var noted: [String] = []
    func add(_ id: String) { lock.withLock { noted.append(id) } }
    var ids: [String] { lock.withLock { noted } }
}

/// Two short arguments only access keys see: `askedByOwner` (his own order for a session the key did not start) and
/// `for` (which piece of work a call belongs to). The gate takes them off before the tool sees its arguments, so no
/// tool and no other caller's list changes.
enum BackendDeckCoreKeyArguments {
    static let asked = "askedByOwner", label = "for", longest = 300
    static let labelled: Set<String> = ["sessions.start", "devices.open", "devices.open_app", "browser.open", "commands.run"]

    static func names(_ tool: String) -> [String] {
        (BackendDeckCoreSessionOwnership.guarded.contains(tool) ? [asked] : []) + (labelled.contains(tool) ? [label] : [])
    }
    static func field(_ name: String) -> NativeRPCValue {
        BackendDeckCoreCatalogueRules.object([("type", .string("string")), ("description", .string(name == asked
            ? "Only for a session you did not start, and only when its owner asked for this: a few words of what they asked for. It is written into the activity log."
            : "Optional: which work this is for, in a few words (for example “Island cloud”). The owner sees it in the activity log and beside what you use."))])
    }
    static func added(to schema: NativeRPCValue, tool: String) -> NativeRPCValue {
        let own = schema["properties"], missing = names(tool).filter { !own.has($0) }
        guard !missing.isEmpty else { return schema }
        return schema.setting("properties", missing.reduce(own.fields == nil ? .object([]) : own) { $0.setting($1, field($1)) })
    }
    /// The tool's own arguments, and what the key said beside them.
    static func split(_ args: NativeRPCValue, tool: BackendMCPTool) -> (args: NativeRPCValue, asked: String?, label: String?) {
        var rest = args, said: [String: String] = [:]
        for name in names(tool.id) where !tool.inputSchema["properties"].has(name) {
            if let words = words(args[name]) { said[name] = words }
            rest = rest.removing(name)
        }
        return (rest, said[asked], said[label])
    }
    static func words(_ value: NativeRPCValue) -> String? {
        let text = (value.string ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? nil : String(text.prefix(longest))
    }
}

/// Which calls type into, stop, rename, archive or delete a session, and which session that is.
enum BackendDeckCoreSessionOwnership {
    /// Looked at when the lanes were joined, and free: commands.run with an id only reads the key's own commands, a phone
    /// or a browser window beside a session is not its chat, and Terminal Deck's own window is only looked at.
    static let guarded: Set<String> = ["sessions.send", "sessions.keys", "sessions.stop", "sessions.rename", "sessions.account",
        "sessions.chat", "sessions.chat_rewind", "sessions.chat_organize", "sessions.chat_provider", "sessions.chat_terminal",
        "sessions.chat_feature", "sessions.conversations", "chats.queue", "machines.session", "window.buttons"]
    private static let does: [String: Set<String>] = [
        "sessions.chat": ["say", "stop", "stop-job", "children", "answer", "options", "mention", "draft", "attachments",
            "recovery", "history", "review", "goals", "skills", "editor-context", "voice"],
        "sessions.chat_organize": ["archive"], "sessions.chat_feature": ["stop"],
        "sessions.conversations": ["say", "stop", "answer", "delete", "finish", "keep", "resume"],
        "machines.session": ["send", "keys", "stop", "rename", "set", "switch-login"]]
    /// The panels of a chat that also send, or write into its message field: only these directions do. Stepping through
    /// `history` puts an earlier message into the field, exactly like `insert`; `listen` writes what the Mac hears into it.
    private static let panelWrites: [String: Set<String>] = ["recovery": ["retry", "compact"], "history": ["insert", "previous", "next"],
        "review": ["insert"], "goals": ["insert"], "skills": ["insert"], "editor-context": ["insert"],
        "voice": ["listen"]]
    /// A session that asked the key something may be answered by it without more.
    static let answers: Set<String> = ["sessions.send", "sessions.keys", "sessions.chat", "sessions.conversations", "chats.queue"]

    struct Target: Equatable, Sendable { let session: String; let machine: String? }
    static func target(_ tool: String, _ args: NativeRPCValue) -> Target? {
        guard guarded.contains(tool) else { return nil }
        if tool == "window.buttons" {
            guard ["close-session", "close-tab"].contains(args["action"].string ?? "") else { return nil }
            return args["id"].string.flatMap { $0.isEmpty ? nil : .init(session: $0, machine: nil) }
        }
        if let verbs = does[tool], !verbs.contains(args["do"].string ?? "") { return nil }
        if tool == "sessions.chat", let writes = panelWrites[args["do"].string ?? ""], !writes.contains(args["direction"].string ?? "read") { return nil }
        guard let session = args["sessionId"].string ?? args["conversationId"].string, !session.isEmpty, session != "hoot" else { return nil }
        return .init(session: session, machine: tool == "machines.session" ? args["machineId"].string ?? "" : nil)
    }
    static func refusal(title: String?) -> String {
        let name = title.flatMap { $0.isEmpty ? nil : "“" + String($0.prefix(80)) + "”" } ?? "This session"
        return "\(name) was not started by you, so it was left as it is: if its owner asked you for this, call again with askedByOwner and a few words of what they asked for."
    }
}
