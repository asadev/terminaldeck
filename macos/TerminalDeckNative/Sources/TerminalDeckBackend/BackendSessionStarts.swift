import Foundation
import TerminalDeckNativeCore

/// The gates one start holds, outermost first. It leaves all of them while it waits for something that can take long
/// and enters them again in the same order, so two starts can never wait for each other.
struct BackendSessionHeldGates: Sendable {
    private let gates: [BackendSessionAsyncGate]
    init(_ gates: [BackendSessionAsyncGate] = []) { self.gates = gates }
    func adding(_ gate: BackendSessionAsyncGate) -> BackendSessionHeldGates { .init(gates + [gate]) }
    func leave() { for gate in gates.reversed() { gate.leave() } }
    func enter() async { for gate in gates { await gate.enter() } }
}

/// The starts under way (25 Dec, 9a224e38106b: a New session waited up to a minute for another chat to finish starting).
/// A start waits only for an earlier one that touches the same thing: its tab, its conversation, or a login about to be
/// renewed. It only ever waits for earlier ones, so no two wait for each other.
final class BackendSessionStarts: @unchecked Sendable {
    /// Chats whose AI starts at the same moment; the next ones wait in order. Terminals do not count. Each one asked of
    /// the session host also holds one of its 16 connections until its AI has answered.
    static let chatsAtOnce = 4

    struct Claim: Sendable {
        var tab: String?
        var conversation: String?
        let replaces: String?
        /// The session it replaces has no tab key: when that one was made. It may be the very chat still starting.
        let replacedAt: Double?
        let provider: String
        let folder: String
        /// Continues whatever conversation is the folder's last one, so any start there can matter to it.
        let continuesFolder: Bool

        init(_ input: BackendCreateSessionInput, provider: String, live: [BackendSessionMeta]) {
            let replaced = input.replaces.flatMap { id in live.first { $0.id == id } }
            let key = [input.tabKey, replaced?.tabKey].compactMap { $0 }.first { !$0.isEmpty }
            let resumes = input.resume == true && input.pickConversation != true
            let named = resumes ? input.resumeConversationId.flatMap { $0.isEmpty ? nil : $0 } : nil
            tab = key; conversation = named; replaces = input.replaces
            replacedAt = key == nil ? replaced?.createdAt : nil
            self.provider = provider; folder = NativeTranscriptPaths.canonical(input.cwd)
            continuesFolder = resumes && BackendCreateSessionInput.chatProviders.contains(provider) && (named == nil || provider == "gemini")
        }
        func waits(for earlier: Claim, begun: Double) -> Bool {
            if let tab, tab == earlier.tab { return true }
            if let replaces, replaces == earlier.replaces { return true }
            if let replacedAt, replacedAt >= begun, earlier.tab == nil, folder == earlier.folder { return true }
            guard provider == earlier.provider else { return false }
            if let conversation, conversation == earlier.conversation { return true }
            return folder == earlier.folder && (continuesFolder || (earlier.continuesFolder && conversation != nil))
        }
    }
    final class Start: @unchecked Sendable {
        fileprivate var claim: Claim
        fileprivate let begun = (Date().timeIntervalSince1970 * 1000).rounded(.down)
        fileprivate var login: String?
        fileprivate var ended: Set<String> = []
        fileprivate var over = false
        fileprivate var waiting: [CheckedContinuation<Void, Never>] = []
        fileprivate init(_ claim: Claim) { self.claim = claim }
    }

    /// One start's place while it is prepared, as often as that takes: its claim and its place among the chats are kept
    /// between two tries. Used by one try at a time.
    final class Turn: @unchecked Sendable {
        fileprivate var start: Start?
        fileprivate var hasSlot = false
        fileprivate init() {}
    }
    /// Thrown by a start that has to wait. What it reserved so far (login, seat, tools) is good for 60 seconds only, so it
    /// is given back on the way out; `inTurn` waits without it and has the start prepared again.
    struct Wait: Error {
        fileprivate let earlier: [Start]
        fileprivate let chat: Bool
    }

    let chatSlots = BackendSessionAsyncGate(limit: BackendSessionStarts.chatsAtOnce)
    private let lock = NSLock()
    private var starts: [Start] = []

    /// Any start under way (a quit lets them settle first).
    var current: Start? { lock.withLock { starts.first } }
    /// Runs `attempt` until it did not have to wait. `held`: the caller's gates, left while it waits.
    func inTurn<T: Sendable>(leaving held: BackendSessionHeldGates = .init(), _ attempt: @Sendable (Turn) async throws -> T) async throws -> T {
        let turn = Turn()
        defer { finish(turn) }
        while true {
            do { return try await attempt(turn) }
            catch let wait as Wait {
                held.leave()
                // Never waits for another start with a chat's place in hand: that start may be waiting for one.
                leaveSlot(turn)
                for other in wait.earlier { await finished(other) }
                if wait.chat { await chatSlots.enter(); turn.hasSlot = true }
                await held.enter()
                try Task.checkCancellation()
            }
        }
    }
    /// Takes the start's place (once per turn). Throws `Wait` when an earlier start goes first, or when it is a chat and
    /// as many as may are starting their AI now.
    func begin(_ turn: Turn, _ claim: @autoclosure () -> Claim, chat: Bool) throws {
        if turn.start == nil {
            let made = claim()
            let earlier = lock.withLock { () -> [Start] in
                let start = Start(made), earlier = starts.filter { made.waits(for: $0.claim, begun: $0.begun) }
                starts.append(start); turn.start = start
                return earlier
            }
            if !earlier.isEmpty { throw Wait(earlier: earlier, chat: chat) }
        }
        guard chat, !turn.hasSlot else { return }
        turn.hasSlot = chatSlots.enterIfFree()
        if !turn.hasSlot { throw Wait(earlier: [], chat: true) }
    }
    /// The tab key and conversation the launch settled on. `login`: the login it is about to renew; throws `Wait` when
    /// other starts are renewing the same one already. Each login is waited for once, so no two wait for each other.
    func settle(_ turn: Turn, tab: String?, conversation: String?, login: String?, chat: Bool) throws {
        guard let start = turn.start else { return }
        let earlier = lock.withLock { () -> [Start] in
            start.claim.tab = tab ?? start.claim.tab; start.claim.conversation = conversation ?? start.claim.conversation
            guard start.login != login else { return [] }
            let earlier = login == nil ? [] : starts.filter { $0 !== start && $0.login == login }
            start.login = login
            return earlier
        }
        if !earlier.isEmpty { throw Wait(earlier: earlier, chat: chat) }
    }
    /// A session's end was cleaned up: a start that is about to bind that session must not.
    func noteEnded(_ id: String) { lock.withLock { for start in starts { start.ended.insert(id) } } }
    func ended(_ turn: Turn, _ id: String) -> Bool { lock.withLock { turn.start?.ended.contains(id) == true } }
    private func leaveSlot(_ turn: Turn) {
        if turn.hasSlot { turn.hasSlot = false; chatSlots.leave() }
    }
    private func finish(_ turn: Turn) {
        leaveSlot(turn)
        guard let start = turn.start else { return }
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            starts.removeAll { $0 === start }
            start.over = true
            defer { start.waiting = [] }
            return start.waiting
        }
        for waiter in waiting { waiter.resume() }
    }
    func finished(_ start: Start) async {
        await withCheckedContinuation { continuation in
            let over = lock.withLock { () -> Bool in
                if !start.over { start.waiting.append(continuation) }
                return start.over
            }
            if over { continuation.resume() }
        }
    }

    /// The Codex login folder whose login this start may renew (nil: none is due). A renewal uses the login's one-time
    /// renewal key up, so two starts at once could sign the account out. A login that is still good is not waited for.
    /// Claude renews under its own lock and the app's seats; Gemini's renewal key can be used again.
    static func renewingLogin(provider: String, environment: [String: String], now: Date = Date()) -> String? {
        guard provider == "codex", environment[BackendAPIAccountRecord.referenceVariable] == nil else { return nil }
        let folder = [environment["CODEX_HOME"], ProcessInfo.processInfo.environment["CODEX_HOME"]].compactMap { $0 }.first { !$0.isEmpty }
            ?? NSHomeDirectory() + "/.codex"
        let file = URL(fileURLWithPath: folder).appendingPathComponent("auth.json")
        let saved = (try? BackendAccountFiles.boundedRead(file, maximum: 256 * 1024)).flatMap { try? NativeRPCValue.parseJSON($0) }
        guard renewalDue(saved, now: now) else { return nil }
        return NativeTranscriptPaths.canonical(folder)
    }
    /// Codex renews when its access token ends or its last renewal is eight days old. Not readable here: taken as due.
    static func renewalDue(_ saved: NativeRPCValue?, now: Date) -> Bool {
        guard let saved, saved.fields != nil else { return true }
        guard saved["tokens"].fields != nil else { return false } // an API key: nothing to renew
        guard let token = saved["tokens"]["access_token"].string, let ends = expiry(token), ends > now.timeIntervalSince1970 + 900 else { return true }
        guard let text = saved["last_refresh"].string, let last = date(text) else { return true }
        return now.timeIntervalSince(last) > 7.5 * 86_400
    }
    private static func expiry(_ token: String) -> Double? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var body = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        return Data(base64Encoded: body).flatMap { try? NativeRPCValue.parseJSON($0) }?["exp"].number
    }
    /// Codex writes nanoseconds, which the system's reader does not take: the seconds are enough.
    private static func date(_ text: String) -> Date? { ISO8601DateFormatter().date(from: String(text.prefix(19)) + "Z") }
}
