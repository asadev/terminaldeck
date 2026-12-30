import Foundation

/// How the program of an open tab last ran, as this app itself saw it (27 Dec: three sessions ended from outside and
/// did not come back, because an ended session the helper still lists counted as open). Kept by tab in state.json
/// (`sessionRuns`), beside the saved tabs and never inside them, so an older app reads its list as before.
public struct NativeSessionRun: Equatable, Sendable {
    public enum State: String, Sendable {
        case running
        /// It ended while this app watched it, or between two of its runs. Nothing was decided about it yet.
        case ended
        /// Looked at: it stays ended until the person continues it.
        case stays
        /// It had ended before this app ever saw it run. Nothing brings it back by itself.
        case before
    }
    public var sessionID: String
    public var state: State
    public var code: Int?
    /// When the tab was last started again by itself (ms since 1970), kept over that start.
    public var returnedAt: Double?

    public init(sessionID: String, state: State, code: Int? = nil, returnedAt: Double? = nil) {
        self.sessionID = sessionID; self.state = state; self.code = code; self.returnedAt = returnedAt
    }
    /// nil for a record this version cannot read: the tab then counts as never seen running, so nothing comes back on a guess.
    public init?(_ raw: NativeRPCValue) {
        guard let id = raw["id"].string, let state = raw["state"].string.flatMap(State.init(rawValue:)) else { return nil }
        self.init(sessionID: id, state: state, code: raw["code"].number.flatMap { Int(exactly: $0) }, returnedAt: raw["returnedAt"].number)
    }
    public var wireValue: NativeRPCValue {
        var fields: [NativeRPCValue.Field] = [.init("id", .string(sessionID)), .init("state", .string(state.rawValue))]
        if let code { fields.append(.init("code", .number(Double(code)))) }
        if let returnedAt { fields.append(.init("returnedAt", .number(returnedAt))) }
        return .object(fields)
    }
}

/// Which ended sessions go on, by themselves or with the button on their page. One rule for both.
public enum NativeSessionReturn {
    /// 128 + SIGHUP, SIGKILL, SIGTERM: something ended the program. Not 130 (Ctrl-C), which is the person's own key.
    public static let outsideSignals: Set<Int> = [129, 137, 143]
    /// A session is started again by itself once in this time; ending again so soon, it stays ended.
    public static let once: Double = 10 * 60_000
    public static func endedFromOutside(_ code: Int?) -> Bool { code.map(outsideSignals.contains) ?? false }
    /// Only an AI in a terminal that can open one exact conversation again. A shell's code is its last command's.
    public static func continues(provider: String, conversation: String?, chat: Bool) -> Bool {
        !chat && ["claude", "codex"].contains(provider) && conversation?.isEmpty == false
    }
}
