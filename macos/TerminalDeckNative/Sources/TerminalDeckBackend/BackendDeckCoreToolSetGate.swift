import Foundation
import TerminalDeckNativeCore

/// 27 Dec: the tools door opens in the middle of the app's start, while tools are still being registered. An AI app keeps
/// the first list it gets for its whole conversation, so a list or a call that comes that early waits here until every
/// part has reported, or until the limit. Once open it stays open: a later call does not wait.
public final class BackendDeckCoreToolSetGate: @unchecked Sendable {
    public enum Part: String, CaseIterable, Sendable { case app = "the app's own tools", cloud = "the Cloud tools" }
    private let limit: Double, afterApp: Double
    private let lock = NSLock()
    /// `without`: parts that could not be read; the door no longer waits for them, and the log line names them.
    private var missing = Set(Part.allCases), without: Set<Part> = [], opened = false, saidShort = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// Calls to a tool that is already registered: they need the app's own part only, never the network.
    private var appWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var timers: [Task<Void, Never>] = []
    private var count: (@Sendable () async -> Int)?, report: (@Sendable (String) -> Void)?
    private var began: ContinuousClock.Instant?
    private var opening: [@Sendable () -> Void] = []

    /// `limit`: the longest the door stays closed after it began. `afterApp`: the longest the Cloud (the network) may
    /// keep it closed once the app's own tools are all there. 31 Dec: 10, was 20. In every start on record the Cloud
    /// tools came 1 to 3 seconds after the app's own; only a dead network took the whole time, and a list waited for it.
    public init(limit: Double = 45, afterApp: Double = 10) { self.limit = limit; self.afterApp = afterApp }
    deinit { timers.forEach { $0.cancel() } }
    public var isOpen: Bool { lock.withLock { opened } }

    /// Runs once, when the door opens (at once if it is open).
    public func onOpen(_ run: @escaping @Sendable () -> Void) {
        let now = lock.withLock { () -> Bool in if !opened { opening.append(run) }; return opened }
        if now { run() }
    }
    /// The door answers from now on; `count` is only for the log line.
    public func begin(count: @escaping @Sendable () async -> Int, report: @escaping @Sendable (String) -> Void) {
        let first = lock.withLock { () -> Bool in
            guard began == nil else { return false }
            began = .now; self.count = count; self.report = report; return true
        }
        guard first else { return }
        if isOpen { say("all") } else { arm(limit) }
    }
    /// All tools of this part are registered (or this start has none of them).
    public func finished(_ part: Part) { settle(part, there: true) }
    /// This part cannot be read now: the door opens without it as soon as the other one is there.
    public func missed(_ part: Part) { settle(part, there: false) }
    private func settle(_ part: Part, there: Bool) {
        let (done, whole, ready) = lock.withLock { () -> (Bool, Bool, [CheckedContinuation<Void, Never>]) in
            guard !opened, missing.contains(part) else { return (false, false, []) }
            if there { missing.remove(part); without.remove(part) } else { without.insert(part) }
            guard part == .app else { return (missing.isSubset(of: without), missing.isEmpty, []) }
            defer { appWaiters.removeAll() }
            return (missing.isSubset(of: without), missing.isEmpty, Array(appWaiters.values))
        }
        ready.forEach { $0.resume() }
        if done { open(whole ? "all" : "short") } else if part == .app, there { arm(afterApp) }
    }
    /// Reads the Cloud part: once more after a moment when there was no answer (Wi-Fi not up yet, a busy service), and
    /// then without it, so an offline start does not keep this Mac's own sessions waiting. `read` is true when the
    /// account is known and its tools are registered; signed out or without Cloud is known too.
    public func settleCloud(retryAfter: Double = 3, read: @Sendable () async -> Bool) async {
        if await read() { return finished(.cloud) }
        try? await Task.sleep(for: .seconds(retryAfter))
        if await read() { finished(.cloud) } else { missed(.cloud) }
    }
    /// Returns when the door is open, the caller has gone, or `seconds` (what the caller can still wait) are over.
    public func wait(atMost seconds: Double? = nil, cancellation: BackendMCPCancellation) async {
        await hold(forApp: false, atMost: seconds, cancellation: cancellation)
        if !isOpen, !cancellation.isCancelled { say("short") }
    }
    /// The same for the app's own tools alone: the Cloud (the network) is not waited for.
    public func waitForApp(atMost seconds: Double? = nil, cancellation: BackendMCPCancellation) async {
        await hold(forApp: true, atMost: seconds, cancellation: cancellation)
    }
    /// Before a call runs: a tool that is there is called as soon as the app's own part is there; one that is not there
    /// yet, and an answer that is itself a list of tools, waits for the whole set.
    public func waitForCall(to name: String, arguments: NativeRPCValue, in control: BackendDeckCoreSecurityControl,
                            atMost seconds: Double? = nil, cancellation: BackendMCPCancellation) async {
        guard !isOpen else { return }
        let arrived = ContinuousClock.now
        await waitForApp(atMost: seconds, cancellation: cancellation)
        guard !isOpen, !cancellation.isCancelled, await !Self.isThere(name, arguments: arguments, in: control) else { return }
        let gone = arrived.duration(to: .now).components
        await wait(atMost: seconds.map { $0 - Double(gone.seconds) - Double(gone.attoseconds) / 1e18 }, cancellation: cancellation)
    }
    private static func isThere(_ name: String, arguments: NativeRPCValue, in control: BackendDeckCoreSecurityControl) async -> Bool {
        typealias Describe = BackendDeckCoreCatalogueDescribe
        guard let outer = await control.policy(named: name)?.tool.id, outer != Describe.id else { return false }
        guard [Describe.runID, Describe.lookID].contains(outer) else { return true }
        guard let target = try? BackendDeckCoreCatalogueRunTarget.parse(arguments) else { return true } // refused as it is
        guard let inner = await control.policy(named: target.name)?.tool.id else { return false }
        return inner != Describe.id
    }
    private func hold(forApp: Bool, atMost seconds: Double?, cancellation: BackendMCPCancellation) async {
        let id = UUID()
        var watch: UUID?, timer: Task<Void, Never>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waits = lock.withLock { () -> Bool in
                guard !opened, !forApp || missing.contains(.app) && !without.contains(.app) else { return false }
                if forApp { appWaiters[id] = continuation } else { waiters[id] = continuation }
                return true
            }
            guard waits else { continuation.resume(); return }
            watch = cancellation.observe { [weak self] in self?.release(id) }
            if let seconds {
                timer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(max(0, seconds)))
                    guard !Task.isCancelled else { return }
                    self?.release(id)
                }
            }
        }
        timer?.cancel()
        if let watch { cancellation.removeObserver(watch) }
    }

    private func release(_ id: UUID) {
        lock.withLock { waiters.removeValue(forKey: id) ?? appWaiters.removeValue(forKey: id) }?.resume()
    }
    private func arm(_ seconds: Double) {
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.open("short")
        }
        lock.withLock { timers.append(timer) }
    }
    private func open(_ how: String) {
        let taken = lock.withLock { () -> ([CheckedContinuation<Void, Never>], [Task<Void, Never>], [@Sendable () -> Void])? in
            guard !opened else { return nil }
            opened = true
            defer { waiters.removeAll(); appWaiters.removeAll(); timers.removeAll(); opening.removeAll() }
            return (Array(waiters.values) + Array(appWaiters.values), timers, opening)
        }
        guard let (waiting, running, told) = taken else { return }
        running.forEach { $0.cancel() }
        say(how)
        waiting.forEach { $0.resume() }
        told.forEach { $0() }
    }
    /// One line when the set is whole; at most one when an answer went out before that, with what was missing.
    private func say(_ how: String) {
        let facts = lock.withLock { () -> (String, ContinuousClock.Instant, @Sendable () async -> Int, @Sendable (String) -> Void)? in
            guard let began, let count, let report else { return nil }
            if how == "short" { guard !saidShort else { return nil }; saidShort = true }
            return (missing.map(\.rawValue).sorted().joined(separator: " and "), began, count, report)
        }
        guard let (left, began, count, report) = facts else { return }
        let took = began.duration(to: .now), seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        Task {
            let words = String(format: "%.1f s after the tools door began", seconds)
            report(how == "all" ? "tools door: all \(await count()) tools are registered, \(words)."
                : "tools door: answered with \(await count()) tools, \(words); still not registered: \(left).")
        }
    }
}
