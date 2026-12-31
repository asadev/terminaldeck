import Foundation

/// An AI provider that turns an ACCOUNT away (31 Dec): the plan ended, the credit ran out, or the sign-in is no longer
/// accepted. The sign-in kept on this Mac still reads as signed in then, so only a chat's own answer tells. A usage
/// limit is not one of these: it names its own end and passes by itself.
public enum AccountRefusal {
    public static let plan = "Claude refused this account, usually because its plan has ended or a payment is due. Renew it at claude.ai under Settings › Billing, or choose another account."
    public static let credit = "This account has run out of credit. Add credit with its provider, or choose another account."
    public static let signIn = "This account’s sign-in is no longer accepted. Sign in again in Settings › Coding AIs, or choose another account."

    /// The one plain line for a chat's error text; nil when the text is about anything else.
    public static func line(_ text: String) -> String? {
        guard text.utf8.count < 2_000 else { return nil }
        let said = text.lowercased().replacingOccurrences(of: "’", with: "'")
        func has(_ parts: String...) -> Bool { parts.contains { said.contains($0) } }
        if has("can't use your claude subscription", "plan has ended or a payment is past due") { return plan }
        if has("credit balance is too low", "insufficient_quota", "exceeded your current quota") { return credit }
        if has("please run /login", "oauth token has expired", "oauth token has been revoked", "invalid api key") { return signIn }
        return nil
    }

    public struct Verdict: Equatable, Sendable {
        /// nil: the account answered.
        public let refusal: String?
        public let at: Double
        public init(refusal: String?, at: Double) { self.refusal = refusal; self.at = at }
    }

    /// What the newest finished turn of a chat says about its account; nil while a turn runs or when it failed for
    /// another reason. Read from the end, so a long chat costs no more than its last turn.
    public static func verdict(_ snapshot: NativeRPCValue) -> Verdict? {
        var turn: String?, completedAt: Double?, answered = false
        for event in (snapshot["events"].elements ?? []).reversed() {
            let kind = event["kind"].string ?? ""
            if turn == nil {
                switch kind {
                case "completed", "error": turn = event["turnId"].string ?? ""
                case "session": continue
                default: return nil
                }
            }
            guard event["turnId"].string == turn else { if kind == "session" { continue }; break }
            switch kind {
            case "error":
                guard let line = line(event["value"]["text"].string ?? "") else { return nil }
                return .init(refusal: line, at: event["at"].number ?? 0)
            case "completed": completedAt = completedAt ?? event["at"].number
            case "message": answered = true
            case "user": return answered ? completedAt.map { .init(refusal: nil, at: $0) } : nil
            default: continue
            }
        }
        return answered ? completedAt.map { .init(refusal: nil, at: $0) } : nil
    }

    /// An AI in a terminal finished a turn (its own Stop report): with an answer in it, its account works. A turn the
    /// provider refused ends as another report (StopFailure), or as an error text where the AI has no such report.
    public static func answered(event: String, payload: NativeRPCValue, at: Double) -> Verdict? {
        guard event == "Stop" || event == "AfterAgent" else { return nil }
        let said = (payload["last_assistant_message"].string ?? payload["prompt_response"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !said.isEmpty, said != "[no response text]", !said.hasPrefix("API Error"), line(said) == nil else { return nil }
        return .init(refusal: nil, at: at)
    }
}

/// Which accounts are refused now: set by a chat's refusal, gone with that account's next good answer, in a chat or a terminal.
public struct AccountRefusalLedger: Equatable, Sendable {
    public struct Refusal: Equatable, Sendable {
        public let line: String
        public let at: Double
        public init(line: String, at: Double) { self.line = line; self.at = at }
    }
    public private(set) var refused: [String: Refusal]
    /// Answers from before this moment were judged by the run that saw them.
    private let since: Double
    private var newest: [String: Double] = [:]
    /// Each answer counts once, for the account the chat used then: a chat moved to another account repeats its old rows.
    private var judged: [String: Double] = [:]

    public init(refused: [String: Refusal] = [:], since: Double) { self.refused = refused; self.since = since }

    /// True when what Settings shows for the account changed.
    public mutating func note(chat: String, account: String, _ verdict: AccountRefusal.Verdict) -> Bool {
        guard verdict.at >= since, verdict.at > judged[chat] ?? 0 else { return false }
        judged[chat] = verdict.at
        guard verdict.at > max(newest[account] ?? 0, refused[account]?.at ?? 0) else { return false }
        newest[account] = verdict.at
        let before = refused[account]
        refused[account] = verdict.refusal.map { .init(line: $0, at: verdict.at) }
        return refused[account] != before
    }
    /// The account was signed in again or signed out: what was said about it before no longer counts.
    public mutating func forget(_ account: String) -> Bool { refused.removeValue(forKey: account) != nil }
}
