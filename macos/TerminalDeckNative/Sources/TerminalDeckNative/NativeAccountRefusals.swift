import Foundation
import Observation
import TerminalDeckNativeCore

/// The accounts whose provider turned the last chat away (31 Dec): Settings › Coding AIs read only the sign-in kept on
/// this Mac, so an account with an ended plan stayed green. Fed by every chat's own answers, never by a check of its own.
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
