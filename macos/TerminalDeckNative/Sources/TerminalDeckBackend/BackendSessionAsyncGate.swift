import Foundation

/// Serializes an owner's operations across awaits. Different keys (session switches) stay independent.
/// `limit`: how many may be inside at once (one, unless its owner says otherwise). The others wait in order.
final class BackendSessionAsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var inside: [String: Int] = [:]
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
    init(limit: Int = 1) { self.limit = max(1, limit) }
    var isBusy: Bool { lock.withLock { !inside.isEmpty } }
    func enter(_ key: String = "") async {
        await withCheckedContinuation { continuation in
            let acquired = lock.withLock { () -> Bool in
                let count = inside[key] ?? 0
                if count >= limit { waiting[key, default: []].append(continuation); return false }
                inside[key] = count + 1; return true
            }
            if acquired { continuation.resume() }
        }
    }
    /// Goes in when there is room now, without waiting.
    func enterIfFree(_ key: String = "") -> Bool {
        lock.withLock {
            let count = inside[key] ?? 0
            guard count < limit else { return false }
            inside[key] = count + 1; return true
        }
    }
    func leave(_ key: String = "") {
        let next = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard let count = inside[key] else { preconditionFailure("The session gate has no owner.") }
            guard var entrants = waiting[key] else { inside[key] = count > 1 ? count - 1 : nil; return nil }
            // The place goes straight to the one that waited longest.
            let next = entrants.removeFirst(); waiting[key] = entrants.isEmpty ? nil : entrants; return next
        }
        next?.resume()
    }
}
