import Foundation
import Observation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The accounts whose provider turned the last chat away (31 Dec): Settings › Coding AIs read only the sign-in kept on
/// this Mac, so an account with an ended plan stayed green. Fed by every chat's own answers and by the turns an AI in a
/// terminal reports as finished, never by a check of its own.
@MainActor
@Observable
final class NativeAccountRefusals {
    static let shared = NativeAccountRefusals()
    private(set) var ledger = AccountRefusalLedger(since: Date().timeIntervalSince1970 * 1000)
    @ObservationIgnored private var store: NativeStateStore?
    /// Beside the other facts about an account in state.json, which stay on this Mac.
    private static let prefix = "refused:"

    subscript(_ account: String) -> AccountRefusalLedger.Refusal? { ledger.refused[account] }

    func use(_ store: NativeStateStore) async {
        self.store = store
        var saved: [String: AccountRefusalLedger.Refusal] = [:]
        for fact in await store.getState()["accountLimits"].fields ?? [] where fact.key.hasPrefix(Self.prefix) {
            guard let line = fact.value["line"].string, let at = fact.value["refusedAt"].number else { continue }
            saved[String(fact.key.dropFirst(Self.prefix.count))] = .init(line: line, at: at)
        }
        ledger = AccountRefusalLedger(refused: saved, since: Date().timeIntervalSince1970 * 1000)
    }

    func note(chat: String, account: String, _ verdict: AccountRefusal.Verdict) {
        var next = ledger
        let changed = next.note(chat: chat, account: account, verdict)
        guard next != ledger else { return }
        ledger = next
        if changed { save(account) }
    }

    /// A terminal's finished turn clears its account. Which account that is, is asked only while one is refused.
    func note(_ event: BackendSessionHookEvent, account: @Sendable (String) async -> BackendAccountSessionReading) async {
        guard !ledger.refused.isEmpty, let session = event.sessionID,
              let verdict = AccountRefusal.answered(event: event.event, payload: event.payload, at: event.receivedAt.timeIntervalSince1970 * 1000) else { return }
        let reading = await account(session)
        guard reading.reason == nil, reading.provider == event.provider, let id = reading.profileId else { return }
        note(chat: session, account: id, verdict)
    }

    func forget(_ account: String) {
        guard ledger.refused[account] != nil, ledger.forget(account) else { return }
        save(account)
    }

    private func save(_ account: String) {
        guard let store else { return }
        let key = Self.prefix + account, refusal = ledger.refused[account]
        Task {
            do {
                if let refusal {
                    _ = try await store.setAccountLimit(key, patch: .object([.init("line", .string(refusal.line)), .init("refusedAt", .number(refusal.at))]))
                } else { try await store.forgetAccountLimit(key) }
            } catch { NSLog("[accounts] an account's refusal could not be saved: %@", error.localizedDescription) }
        }
    }
}
