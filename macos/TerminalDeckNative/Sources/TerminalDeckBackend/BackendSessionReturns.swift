import Foundation
import TerminalDeckNativeCore

/// 27 Dec (Asad: "your session did not came back ... it should not happen again"): a wide `pkill` of another project
/// ended three open sessions, and they stayed ended. An AI session ended by something outside Terminal Deck starts
/// again by itself in its tab, in its conversation: at once while the app runs, at the next app start otherwise.
///
/// What it acts on is `NativeSessionRun`: an end this app saw, or one of a session it had seen running. A session the
/// app itself stops, closes or replaces is forgotten before its program is ended, so it never reaches this owner.
/// Once in ten minutes for each tab; a session that ends again so soon, or does not come up, stays ended and its page
/// offers "Continue this conversation". It listens to the session's end; nothing here asks on a timer.
public actor BackendSessionReturns {
    /// What the running app supplies.
    public struct Work: Sendable {
        /// False while the app quits, or while the session helper is gone or being replaced (that path brings the
        /// open sessions back itself).
        public let ready: @Sendable () async -> Bool
        /// Runs a start as the app's own owner (the hosted accounts are read for a named caller only).
        public let perform: @Sendable (_ start: @escaping @Sendable () async -> Void) async throws -> Void
        public let report: @Sendable (String) -> Void
        public init(ready: @escaping @Sendable () async -> Bool,
                    perform: @escaping @Sendable (_ start: @escaping @Sendable () async -> Void) async throws -> Void,
                    report: @escaping @Sendable (String) -> Void) {
            self.ready = ready; self.perform = perform; self.report = report
        }
    }
    /// How long an end waits before it is acted on. A helper that goes down ends its sessions a moment before the app
    /// hears that it is gone (up to 3 s), so an end is looked at again twice; after that, when the helper is back.
    public static let waits: [Duration] = [.seconds(1), .seconds(4), .seconds(10)]

    private let restore: BackendSessionRestoreCoordinator
    private let store: NativeStateStore
    private let clock: @Sendable () -> Double
    private let waits: [Duration]
    private var work: Work?
    private var underWay: [String: Task<Void, Never>] = [:]

    public init(restore: BackendSessionRestoreCoordinator, waits: [Duration] = BackendSessionReturns.waits,
                clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.restore = restore; store = restore.store; self.waits = waits; self.clock = clock
    }

    /// Once, after the saved tabs were restored. `listed`: the sessions there now, for an end between the app's first
    /// look at them and this moment.
    public func begin(_ work: Work, listed: [BackendSessionMeta]) async {
        guard self.work == nil else { return }
        self.work = work
        for session in listed { if let code = session.exitCode { await note(session.id, code: code) } }
        await look(atStart: true)
    }
    /// A session's program ended while the app runs.
    public func ended(_ id: String, code: Int) async {
        await note(id, code: code)
        consider(id, atStart: false)
    }
    /// The session helper answers again: ends that came while it was away are looked at now.
    public func look() async { await look(atStart: false) }

    private func look(atStart: Bool) async {
        do { for id in try await store.ledgerUndecidedEnds() { consider(id, atStart: atStart) } }
        catch { work?.report("session return: the saved sessions could not be read: " + error.localizedDescription) }
    }
    /// -1 says the helper lost the session, not how its program ended.
    private func note(_ id: String, code: Int) async {
        guard code >= 0 else { return }
        do { try await store.ledgerNoteEnd(id, code: code) }
        catch { work?.report("session return: the end of session \(id.prefix(8)) was not written down: " + error.localizedDescription) }
    }
    private func consider(_ id: String, atStart: Bool) {
        guard let work, underWay[id] == nil else { return }
        underWay[id] = Task {
            do { try await self.handle(id, work: work, atStart: atStart) }
            catch is CancellationError {}
            catch { work.report("session return: session \(id.prefix(8)) was not looked at: " + error.localizedDescription) }
            self.underWay[id] = nil
        }
    }
    /// Test seam: waits until nothing is under way.
    func settled() async { while let next = underWay.values.first { await next.value } }

    private func handle(_ id: String, work: Work, atStart: Bool) async throws {
        for wait in waits {
            try await Task.sleep(for: wait)
            guard await work.ready() else { continue }
            if try await decide(id, work: work, atStart: atStart) { return }
        }
        // Still away: the end stays undecided, and `look` or the next app start decides.
    }

    /// True when the end is dealt with.
    private func decide(_ id: String, work: Work, atStart: Bool) async throws -> Bool {
        // Closed, continued by hand or already decided meanwhile: nothing is left to do.
        guard var run = try await store.ledgerRun(id), run.state == .ended, let code = run.code else { return true }
        let saved = try await store.ledgerGet(id)
        guard NativeSessionReturn.endedFromOutside(code), saved.fields != nil else {
            run.state = .stays; try await store.ledgerSetRun(run); return true
        }
        let name = Self.name(saved, id: id), now = clock()
        func stays(_ why: String, triedAt: Double? = nil) async throws -> Bool {
            run.state = .stays; if let triedAt { run.returnedAt = triedAt }
            try await store.ledgerSetRun(run)
            work.report("session return: \(name) ended with exit code \(code) and stays ended: " + why); return true
        }
        if let elsewhere = BackendSessionRestoreCoordinator.carriedOnElsewhere(saved) { return try await stays(elsewhere) }
        guard NativeSessionReturn.continues(provider: saved["provider"].string ?? "", conversation: saved["agentSessionId"].string, chat: false) else {
            return try await stays("it has no conversation that can be continued by its exact id")
        }
        if atStart, await store.getPreferences()["restoreSessions"].bool == false { return try await stays("reopening sessions after a restart is switched off") }
        if let last = run.returnedAt, now - last < NativeSessionReturn.once {
            return try await stays("it was already started again \(max(0, Int((now - last) / 60_000))) min ago; its page continues the conversation")
        }
        let restore = restore, outcome = Outcome()
        try await work.perform {
            do { await outcome.set(.success(try await restore.continueEnded(id))) } catch { await outcome.set(.failure(error)) }
        }
        switch await outcome.value {
        case .success(let born):
            if var next = try await store.ledgerRun(born.id) { next.returnedAt = now; try await store.ledgerSetRun(next) }
            work.report("session return: \(name) ended with exit code \(code) and was started again in its conversation, as session \(born.id.prefix(8))")
            return true
        case .failure(let error as BackendSessionRestoreCoordinator.OpenAgain):
            work.report("session return: \(name) ended with exit code \(code); nothing to do: " + error.localizedDescription); return true
        case .failure(let error):
            // The helper went away or the app began to quit while it was starting: that is no failed resume.
            guard await work.ready() else { return false }
            guard try await store.ledgerRun(id) != nil else {
                work.report("session return: \(name) ended with exit code \(code) and was closed while it was starting again"); return true
            }
            return try await stays("it could not be started again (its page continues the conversation): \(error.localizedDescription)", triedAt: now)
        case nil: return false
        }
    }
    private actor Outcome {
        private(set) var value: Result<BackendSessionMeta, any Error>?
        func set(_ value: Result<BackendSessionMeta, any Error>) { self.value = value }
    }
    private static func name(_ saved: NativeRPCValue, id: String) -> String {
        (saved["title"].string ?? URL(fileURLWithPath: saved["cwd"].string ?? "").lastPathComponent) + " (\(id.prefix(8)))"
    }
}
