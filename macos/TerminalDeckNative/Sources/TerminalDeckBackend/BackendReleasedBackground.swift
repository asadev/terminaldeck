import Foundation
import TerminalDeckNativeCore

/// BACKGROUND ITEMS ON THE RELEASED PATH (sign in and everything comes, 27 Nov: "If I reset my Mac Mini, install Terminal
/// Deck again and just sign in, everything ... should also start working exactly the same way"). His routines (row I28)
/// and dev processes (row I29) travel as files on the Cloud folder's owner; THIS owner decides which of his Macs runs each
/// one, through the one account-wide claim that exists: the service's `/arrival/background/claim` (with renew and
/// release), spoken by the existing signed client (`BackendArrivalBackgroundAccountClient`). One Mac at a time: the Mac
/// holding claims renews all of them with one request a minute (with an older service: each one every 30 seconds); a Mac
/// that is gone stops renewing, its claims lapse after three minutes, and the next Mac that asks takes them and runs the
/// items. No button, no question, no setting.
///
/// A fresh no-support reply allows an explicitly requested routine to run locally. Unattended starts need a lease
/// even during migration, since a second Mac can get the first lease while older clients still see no support.
public final class BackendReleasedBackgroundStates: @unchecked Sendable {
    public enum State: Equatable, Sendable {
        /// Not answered yet (just listed, or asking).
        case asking
        /// This Mac holds the claim: the item runs here.
        case here
        /// Another Mac of the account runs it.
        case elsewhere(String)
        /// The item can run in local compatibility mode.
        case local(String)
    }
    private let lock = NSLock()
    private var values: [String: State] = [:]
    private var scheduleTakeovers: [String: String] = [:]
    private var routinesStopped = false
    public init() {}
    public func state(_ itemId: String) -> State? { lock.withLock { values[itemId] } }
    func set(_ itemId: String, _ state: State?, scheduleTakeover: String? = nil) {
        lock.withLock {
            values[itemId] = state
            scheduleTakeovers[itemId] = scheduleTakeover
        }
    }
    fileprivate func scheduleTakeover(_ itemId: String) -> String? {
        lock.withLock { scheduleTakeovers[itemId] }
    }
    fileprivate var canInstallRoutineGate: Bool { lock.withLock { !routinesStopped } }
    fileprivate func stopRoutines() {
        lock.withLock {
            routinesStopped = true
            for id in values.keys.filter({ $0.hasPrefix("routine-") }) { values[id] = .asking }
            scheduleTakeovers.removeAll()
        }
    }
    /// The first positive claim response applies to the whole account, including routines between checks.
    fileprivate func disarmLocalRoutines() -> String? {
        lock.withLock {
            let ids = values.keys.filter { id in
                guard id.hasPrefix("routine-"), case .local = values[id] else { return false }
                return true
            }
            for id in ids { values[id] = .asking }
            return ids.first
        }
    }
    /// The plain line an item shows while it does not run here; nil = it runs here.
    public func problem(_ itemId: String) -> String? {
        switch state(itemId) {
        case .here, .local: return nil
        case .elsewhere(let name): return "Runs on " + name + ". It starts here by itself if that Mac is gone."
        case .asking, nil: return "Checking which of your Macs runs it."
        }
    }
}

public actor BackendReleasedBackgroundClaims {
    public struct Item: Equatable, Sendable {
        public let itemId: String
        public let definitionHash: String
        /// Used by dev processes to keep their existing local fallback while a claim cannot be asked.
        public let ranHere: Bool
        public init(itemId: String, definitionHash: String, ranHere: Bool = false) {
            self.itemId = itemId; self.definitionHash = definitionHash; self.ranHere = ranHere
        }
        /// The claim follows the definition; whether it ran here never restarts the claim.
        public static func == (a: Item, b: Item) -> Bool { a.itemId == b.itemId && a.definitionHash == b.definitionHash }
    }
    public typealias MakeClient = @Sendable () throws -> any BackendArrivalBackgroundClaimsV2
    /// Sends one renewal for every lease of this Mac. Nil = each item renews by itself.
    public typealias RenewAll = @Sendable (CloudValue) async throws -> CloudValue
    public typealias Changed = @Sendable (_ itemId: String, _ here: Bool) async -> Void

    public nonisolated let states = BackendReleasedBackgroundStates()
    private let deviceId: String
    private let makeClient: MakeClient
    private let renewAll: RenewAll?
    private let timing: BackendArrivalBackgroundTimingV2
    private let log: @Sendable (String) -> Void
    private let claimSupportFile: URL?
    private var supportsClaims: Bool
    private var changed: Changed?
    private var wanted: [String: [Item]] = [:]
    private var loops: [String: (item: Item, task: Task<Void, Never>)] = [:]
    private var held: [String: (lease: BackendArrivalBackgroundLeaseV2, client: any BackendArrivalBackgroundClaimsV2)] = [:]
    private var generations: [String: String] = [:]
    /// When the last acknowledged renewal of each held item was SENT (this Mac's clock, sleep included).
    private var acknowledged: [String: Int64] = [:]
    private var renewing: Task<Renewal, Never>?
    private var renewAllPace = BackendReleasedBackgroundRenewAll.paceMs
    private var oneByOneUntil: Int64 = .min
    private var ranHere: [String: Bool] = [:]
    /// Items that stopped here because the Cloud did not answer: asked every 30 seconds until it answers.
    private var cutOff: Set<String> = []
    private var routineRetrySleeps: [String: Task<Void, Error>] = [:]
    private var routineRecheckGeneration: UInt64 = 0
    private var routineStartGeneration: UInt64 = 0
    private var routineStartChecks: [String: [(UInt64, CheckedContinuation<String?, Never>)]] = [:]
    private var stopped = false
    static let routineCapabilityRecheckMs: Int64 = 15 * 60_000

    public init(deviceId: String, makeClient: @escaping MakeClient, renewAll: RenewAll? = nil,
                timing: BackendArrivalBackgroundTimingV2 = .live, claimSupportFile: URL? = nil, log: @escaping @Sendable (String) -> Void) {
        self.deviceId = deviceId; self.makeClient = makeClient; self.renewAll = renewAll; self.timing = timing; self.log = log
        self.claimSupportFile = claimSupportFile
        self.supportsClaims = claimSupportFile.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }
    public func onChange(_ changed: Changed?) { self.changed = changed }

    /// The current items of one owner (`routines`, `dev`). A new item is claimed; a changed definition is claimed again;
    /// an item gone from the list stops and its claim is given back.
    public func want(_ items: [Item], group: String) async {
        guard !stopped else { return }
        let before = Set((wanted[group] ?? []).map(\.itemId))
        wanted[group] = items
        let now = Set(items.map(\.itemId))
        for item in items { ranHere[item.itemId] = item.ranHere }
        for id in before.subtracting(now) { await drop(id); ranHere[id] = nil; cutOff.remove(id) }
        for item in items {
            if let loop = loops[item.itemId], loop.item == item { continue }
            await drop(item.itemId)
            states.set(item.itemId, .asking)
            let task: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                await self.run(item)
            }
            loops[item.itemId] = (item: item, task: task)
        }
    }
    public func isHere(_ itemId: String) -> Bool { held[itemId] != nil }

    /// Wake routines waiting to retry a refusal or a failed request. An in-flight claim or renewal keeps its owner.
    public func recheckWaitingRoutines() {
        routineRecheckGeneration &+= 1
        for sleep in routineRetrySleeps.values { sleep.cancel() }
    }

    /// Compatibility permits the next start only after this item's claim loop checks again.
    fileprivate func confirmRoutineStart(_ itemId: String) async -> String? {
        guard !stopped, loops[itemId] != nil else { return "Checking which of your Macs runs it." }
        guard case .local = states.state(itemId) else { return states.problem(itemId) }
        routineStartGeneration &+= 1
        let generation = routineStartGeneration
        return await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                routineStartChecks[itemId, default: []].append((generation, reply))
                routineRetrySleeps[itemId]?.cancel()
            }
        } onCancel: {
            Task { await self.cancelRoutineStartCheck(itemId, generation: generation) }
        }
    }

    private func cancelRoutineStartCheck(_ itemId: String, generation: UInt64) {
        guard let index = routineStartChecks[itemId]?.firstIndex(where: { $0.0 == generation }),
              let reply = routineStartChecks[itemId]?.remove(at: index).1 else { return }
        if routineStartChecks[itemId]?.isEmpty == true { routineStartChecks[itemId] = nil }
        reply.resume(returning: "Superseded by a newer trigger before ownership was confirmed.")
    }

    private func finishRoutineStartChecks(_ itemId: String, through generation: UInt64 = .max) {
        guard let pending = routineStartChecks.removeValue(forKey: itemId) else { return }
        let problem = states.problem(itemId)
        for (requested, reply) in pending {
            if requested <= generation { reply.resume(returning: problem) }
            else { routineStartChecks[itemId, default: []].append((requested, reply)) }
        }
    }

    private func waitToRecheckRoutine(_ itemId: String, after delay: Int64, since generation: UInt64) async {
        // A reconnect during the request or owner reload has already ended this backoff.
        guard generation == routineRecheckGeneration, routineStartChecks[itemId] == nil else { return }
        let sleep = timing.sleep
        let retry = Task { try await sleep(delay) }
        routineRetrySleeps[itemId] = retry
        defer { routineRetrySleeps[itemId] = nil }
        await withTaskCancellationHandler {
            _ = await retry.result
        } onCancel: {
            retry.cancel()
        }
    }

    public func stop() async {
        stopped = true
        // A retained routine gate must block starts while leases are being released.
        states.stopRoutines()
        for id in Array(loops.keys) { await drop(id) }
    }

    private func drop(_ itemId: String) async {
        guard let loop = loops.removeValue(forKey: itemId) else { return }
        loop.task.cancel()
        // A shared renewal under way never holds up an item that is dropped; the other items ask again at once.
        if held[itemId] != nil { renewing?.cancel() }
        await loop.task.value
        states.set(itemId, nil)
        finishRoutineStartChecks(itemId)
        if let mine = held.removeValue(forKey: itemId) {
            await changed?(itemId, false)
            // Given back so another Mac can take it at once (best effort; otherwise it lapses by itself).
            _ = try? await mine.client.release(mine.lease, requestId: Self.uuid(), generation: generations[itemId] ?? "0")
        }
    }

    private static func uuid() -> String { UUID().uuidString.lowercased() }
    private static func conflict(_ error: Error) -> String? {
        guard case ArrivalFailure.remote(409, let detail) = error, detail.code == "generation_changed",
              let generation = detail.currentGeneration else { return nil }
        return String(generation.value)
    }
    /// Non-nil = there is no claim to be had for this account (the service's own switch is off, or a free account):
    /// the reason, in plain words.
    private static func noClaims(_ error: Error, isRoutine: Bool) -> String? {
        if case ArrivalFailure.remote(let status, let detail) = error {
            if status == 404 && (!isRoutine || detail.code == "not_found") {
                return "the Cloud service has no claim support for this account (" + detail.code + ")"
            }
            if detail.code == "storage_not_entitled" { return "this account has no Cloud storage plan (" + detail.code + ")" }
            return nil
        }
        if (error as? ArrivalFailure) == .featureDisabled { return "the Cloud service has no claim support for this account (featureDisabled)" }
        return nil
    }
    /// The Cloud itself said something about the claim. No answer, or a service in trouble (5xx), is not an answer.
    private static func answered(_ error: Error) -> Bool {
        if case ArrivalFailure.remote(let status, _) = error { return status < 500 }
        return false
    }
    private static func reason(_ error: Error) -> String {
        if case ArrivalFailure.remote(_, let detail) = error { return "the Cloud service answered " + detail.code }
        return "the Cloud service could not be asked (" + String(describing: error) + ")"
    }

    private func set(_ item: Item, _ state: BackendReleasedBackgroundStates.State) async {
        guard loops[item.itemId]?.item == item else { return }
        let wasHere = held[item.itemId] != nil, previous = states.state(item.itemId)
        states.set(item.itemId, state)
        // Not here (any more): the owner reloads, so the listed item says why it does not run here.
        if wasHere { held[item.itemId] = nil }
        if wasHere || previous != state { await changed?(item.itemId, false) }
    }
    private func acquired(_ item: Item, lease: BackendArrivalBackgroundLeaseV2, client: any BackendArrivalBackgroundClaimsV2,
                          scheduleTakeover: String?) async -> Bool {
        guard loops[item.itemId]?.item == item, !stopped else { return false }
        held[item.itemId] = (lease, client)
        states.set(item.itemId, .here, scheduleTakeover: scheduleTakeover)
        await changed?(item.itemId, true)
        return true
    }
    private func generation(_ id: String) -> String { generations[id] ?? "0" }
    private func ran(_ id: String) -> Bool { ranHere[id] ?? false }
    private func state(_ id: String) -> BackendReleasedBackgroundStates.State? { states.state(id) }
    private func remember(_ id: String, _ value: String) { generations[id] = value }

    private func noteClaimSupport() async {
        guard !supportsClaims else { return }
        supportsClaims = true
        let disarmed = states.disarmLocalRoutines()
        recheckWaitingRoutines()
        if let file = claimSupportFile {
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file, options: .atomic)
            } catch { log("background items: could not save the account's claim support on this Mac.") }
        }
        // One routine notification reloads the whole engine.
        if let disarmed { await changed?(disarmed, false) }
    }

    /// One item's life on this Mac: claim, renew while it is here, or wait for the other Mac's claim to lapse.
    private func run(_ item: Item) async {
        var client: (any BackendArrivalBackgroundClaimsV2)?
        let isRoutine = item.itemId.hasPrefix("routine-")
        while !Task.isCancelled {
            let recheckGeneration = routineRecheckGeneration, startGeneration = routineStartGeneration
            do {
                if client == nil { client = try makeClient() }
                guard let claims = client else { return }
                let requestedGeneration = generation(item.itemId), asked = timing.now()
                let answer = try await claims.claim(itemId: item.itemId, deviceId: deviceId, requestId: Self.uuid(),
                    definitionHash: item.definitionHash, generation: requestedGeneration)
                await noteClaimSupport()
                switch answer {
                case .acquired(let lease, _, _, let renewAfter, let next):
                    remember(item.itemId, next)
                    // A generation survives expiry and release. A later lease cannot prove which old due
                    // times were run, even if this device never received a busy reply.
                    let takeover = isRoutine && requestedGeneration != "0" ? lease.leaseId : nil
                    guard await acquired(item, lease: lease, client: claims, scheduleTakeover: takeover) else { return }
                    if cutOff.remove(item.itemId) != nil { log("background items: " + item.itemId + " runs here again.") }
                    finishRoutineStartChecks(item.itemId)
                    try await hold(item, lease: lease, client: claims, renewAfter: renewAfter, asked: asked)
                    await set(item, .asking)
                case .busy(let running, let next):
                    remember(item.itemId, next)
                    cutOff.remove(item.itemId)
                    await set(item, .elsewhere(running.deviceName))
                    finishRoutineStartChecks(item.itemId)
                    // The other Mac renews well before its claim lapses; asking again just after the lapse finds out
                    // whether it is gone.
                    let left = running.expiresAt - timing.wall()
                    let wait = min(BackendArrivalBackgroundTimingV2.lapseMs, max(BackendArrivalBackgroundTimingV2.renewMs, left)) + 1_000
                    try await timing.sleep(wait)
                }
            } catch is CancellationError {
                return
            } catch {
                if Task.isCancelled { return }
                if let current = Self.conflict(error) {
                    remember(item.itemId, current)
                    await noteClaimSupport()
                    continue
                }
                client = nil // A refused or failed client has given up its authority; the next try makes a fresh one.
                if (!isRoutine || !supportsClaims), let reason = Self.noClaims(error, isRoutine: isRoutine) {
                    if state(item.itemId) != .local(reason) {
                        let mode = isRoutine ? " can run here on request: " : " runs on this Mac as before: "
                        log("background items: " + item.itemId + mode + reason + ".")
                    }
                    await set(item, .local(reason))
                    guard isRoutine else { return }
                    finishRoutineStartChecks(item.itemId, through: startGeneration)
                    await waitToRecheckRoutine(item.itemId, after: Self.routineCapabilityRecheckMs, since: recheckGeneration)
                    continue
                }
                let reason = Self.reason(error)
                if !isRoutine && ran(item.itemId) {
                    if state(item.itemId) != .local(reason) {
                        log("background items: " + item.itemId + " keeps running on this Mac as before: " + reason + ".")
                    }
                    await set(item, .local(reason))
                } else {
                    // One line per stop, not one every 30 seconds.
                    if !cutOff.contains(item.itemId), state(item.itemId) == nil || state(item.itemId) == .asking {
                        log("background items: " + item.itemId + " waits for a claim before it starts here: " + reason + ".")
                    }
                    await set(item, .asking)
                }
                // Asked again after one lapse (the claim of a Mac that is gone has lapsed by then). An item that stopped
                // here for want of an answer asks every 30 seconds until the Cloud answers; the claim still decides.
                if Self.answered(error) { cutOff.remove(item.itemId) }
                let wait = cutOff.contains(item.itemId) ? BackendArrivalBackgroundTimingV2.renewMs : BackendArrivalBackgroundTimingV2.lapseMs
                if isRoutine {
                    finishRoutineStartChecks(item.itemId)
                    await waitToRecheckRoutine(item.itemId, after: wait, since: recheckGeneration)
                } else {
                    try? await timing.sleep(wait)
                }
            }
        }
    }

    /// Keeps the claim renewed. Returns when the claim is no longer this Mac's (the service says so, or no renewal was
    /// acknowledged in time to stay inside the lapse). `asked` = when the claim was sent.
    private func hold(_ item: Item, lease: BackendArrivalBackgroundLeaseV2, client: any BackendArrivalBackgroundClaimsV2,
                      renewAfter: Int64, asked: Int64) async throws {
        let id = item.itemId
        acknowledged[id] = asked
        defer { acknowledged[id] = nil }
        var pause: Int64?
        let limit = BackendArrivalBackgroundTimingV2.lapseMs - BackendArrivalBackgroundTimingV2.stopMarginMs
        while true {
            let together = renewAll != nil && timing.now() >= oneByOneUntil, last = acknowledged[id] ?? asked
            let wait = pause ?? (last + (together ? renewAllPace : renewAfter) - timing.now())
            pause = nil
            if wait > 0 { try await timing.sleep(wait) }
            try Task.checkCancellation()
            // A newer loop of this item took over: this one ends and asks nothing any more.
            guard held[id]?.lease == lease else { throw CancellationError() }
            if together {
                // Found out while it waited that the service has no shared renewal.
                if timing.now() < oneByOneUntil { continue }
                // Another item's request renewed this one too while it waited.
                if (acknowledged[id] ?? last) > last { continue }
                switch await renewTogether() {
                case .answered(let lost):
                    if lost.contains(lease.leaseId) {
                        log("background items: " + id + " now runs on another Mac.")
                        return
                    }
                case .again, .oneByOne:
                    // Asked again at once, but only when that answer, at its latest moment, still comes inside the lapse.
                    if timing.now() - (acknowledged[id] ?? last) + BackendReleasedBackgroundRenewAll.answerMs >= limit {
                        cutOff.insert(id)
                        log("background items: " + id + " stopped here: its claim could not be renewed in time.")
                        return
                    }
                    pause = 0
                case .failed(let reason):
                    // The next try, answered at its latest moment, must still end inside the lapse.
                    if timing.now() - (acknowledged[id] ?? last) + renewAfter + BackendReleasedBackgroundRenewAll.answerMs >= limit {
                        cutOff.insert(id)
                        log("background items: " + id + " stopped here: its claim could not be renewed (" + reason + ").")
                        return
                    }
                    pause = renewAfter
                }
                continue
            }
            do {
                let seen = try await client.renew(lease, requestId: Self.uuid(), generation: generation(id))
                remember(id, seen.generation)
                guard seen.current else {
                    log("background items: " + id + " now runs on another Mac.")
                    return
                }
                acknowledged[id] = timing.now()
            } catch is CancellationError { throw CancellationError() }
            catch {
                // Another Mac's claim moved the item's generation on: renew again at once with the current one.
                if let current = Self.conflict(error) { remember(id, current); pause = 0; continue }
                if timing.now() - (acknowledged[id] ?? last) + renewAfter >= limit {
                    cutOff.insert(id)
                    log("background items: " + id + " stopped here: its claim could not be renewed (" + Self.reason(error) + ").")
                    return
                }
                pause = renewAfter
            }
        }
    }

    private enum Renewal: Sendable {
        /// The leases this Mac no longer holds; every other one that was asked is renewed.
        case answered(lost: Set<String>)
        /// The service has no shared renewal: each item renews by itself for a while.
        case oneByOne
        /// Ended by an item that was dropped here; nothing is known about the others.
        case again
        case failed(String)
    }

    /// One request for all held items. Items that come due while it is under way wait for the same answer.
    private func renewTogether() async -> Renewal {
        if let renewing { return await renewing.value }
        let task = Task { await self.askRenewal() }
        renewing = task
        return await task.value
    }

    private func askRenewal() async -> Renewal {
        defer { renewing = nil }
        guard let renewAll else { return .oneByOne }
        // The lapse counts from the moment of sending: the service lengthens a claim after that, never before.
        let sent = timing.now(), requestId = Self.uuid()
        let leases = held.values.map { $0.lease }.filter { acknowledged[$0.itemId] != nil }
            .sorted { (acknowledged[$0.itemId] ?? 0) < (acknowledged[$1.itemId] ?? 0) }
            .prefix(BackendReleasedBackgroundRenewAll.maximumItems)
        guard !leases.isEmpty else { return .again }
        do {
            let body = try BackendReleasedBackgroundRenewAll.body(Array(leases), requestId: requestId)
            let answer = try await firstAnswer { try await renewAll(body) }
            guard let answer else { return .again }
            let seen = try BackendReleasedBackgroundRenewAll.read(answer.raw, requestId: requestId, leases: Array(leases))
            renewAllPace = seen.pace
            var lost: Set<String> = []
            for (lease, item) in zip(leases, seen.items) {
                // A claim that ended or changed here meanwhile takes nothing from this answer.
                guard held[lease.itemId]?.lease == lease, acknowledged[lease.itemId] != nil else { continue }
                if (Int64(item.generation) ?? 0) > (Int64(generation(lease.itemId)) ?? 0) { remember(lease.itemId, item.generation) }
                if item.current { acknowledged[lease.itemId] = sent } else { lost.insert(lease.leaseId) }
            }
            return .answered(lost: lost)
        } catch let error where Self.needsOneByOne(error) {
            oneByOneUntil = timing.now() + BackendReleasedBackgroundRenewAll.askAgainMs
            return .oneByOne
        } catch { return .failed(Self.reason(error)) }
    }
    /// An older service (404), or an answer this app cannot read: every item asks by itself, as before.
    private static func needsOneByOne(_ error: Error) -> Bool {
        if case ArrivalFailure.remote(let status, _) = error { return status == 404 }
        return (error as? ArrivalFailure) == .invalidWire || error is DecodingError
    }

    /// The request's answer, or a time-out after `answerMs`, whichever is first. Nil = this renewal was cancelled.
    private func firstAnswer(_ request: @escaping @Sendable () async throws -> CloudValue) async throws -> CloudValue? {
        let (answers, first) = AsyncStream<Result<CloudValue, any Error>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let sleep = timing.sleep
        let call = Task {
            do { first.yield(.success(try await request())) } catch { first.yield(.failure(error)) }
        }
        let clock = Task {
            do { try await sleep(BackendReleasedBackgroundRenewAll.answerMs) } catch { return }
            first.yield(.failure(URLError(.timedOut)))
        }
        defer { call.cancel(); clock.cancel(); first.finish() }
        for await answer in answers { return try answer.get() }
        return nil
    }
}

/// The shared renewal's numbers and wire (`POST /arrival/background/renew-all`).
enum BackendReleasedBackgroundRenewAll {
    /// One request a minute: two of them fit well inside the 180-second lapse, and after a failed one the next follows
    /// after 30 seconds. The lapse itself is unchanged, so a Mac that is gone gives its items up as quickly as before.
    static let paceMs: Int64 = 60_000
    /// A renewal without an answer by then counts as failed, so a hanging request cannot outlive the lapse.
    static let answerMs: Int64 = 20_000
    /// How long a service without this route is spared the question.
    static let askAgainMs: Int64 = 3_600_000
    static let maximumItems = 1000

    static func body(_ leases: [BackendArrivalBackgroundLeaseV2], requestId: String) throws -> CloudValue {
        let receipts = try leases.map { try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical($0)).raw }
        return CloudValue(.object([.init("requestId", .string(requestId)), .init("leases", .array(receipts))]))
    }
    /// Exactly the asked items in the asked order; anything else is not an answer to this request.
    static func read(_ raw: NativeRPCValue, requestId: String, leases: [BackendArrivalBackgroundLeaseV2]) throws
        -> (pace: Int64, items: [(generation: String, current: Bool)]) {
        guard raw["v"].number == 2, raw["requestId"].string == requestId,
              let items = raw["items"].elements, items.count == leases.count else { throw ArrivalFailure.invalidWire }
        let pace = try BackendArrivalBackgroundWireV2.time(raw["renewAfterMs"])
        let seen = try zip(leases, items).map { lease, item -> (generation: String, current: Bool) in
            guard item["itemId"].string == lease.itemId, let current = item["current"].bool else { throw ArrivalFailure.invalidWire }
            return (try BackendArrivalBackgroundWireV2.generation(item), current)
        }
        // The service may ask for a quicker pace, never for one too slow to try twice inside the lapse.
        return (min(paceMs, max(BackendArrivalBackgroundTimingV2.renewMs, pace)), seen)
    }
}

/// The engine's reloads supply the routine definitions. The claims owner handles ownership checks for those definitions.
public final class BackendReleasedRoutinesGate: BackendRoutinesClaimGate, @unchecked Sendable {
    private let claims: BackendReleasedBackgroundClaims
    private let lock = NSLock()
    private var last: ([String: String], Set<String>)?
    public init(claims: BackendReleasedBackgroundClaims) { self.claims = claims }
    var canInstall: Bool { claims.states.canInstallRoutineGate }
    public func wanted(_ routines: [String: String], ranHere: Set<String>) {
        let changed = lock.withLock { () -> Bool in
            if let last, last.0 == routines, last.1 == ranHere { return false }
            last = (routines, ranHere)
            return true
        }
        guard changed else { return }
        let items = routines.keys.sorted().map {
            BackendReleasedBackgroundClaims.Item(itemId: CloudRoutinesRules.itemId($0), definitionHash: routines[$0] ?? "",
                ranHere: ranHere.contains($0))
        }
        let claims = claims
        Task { await claims.want(items, group: "routines") }
    }
    public func problem(_ id: String) -> String? { claims.states.problem(CloudRoutinesRules.itemId(id)) }
    public func scheduleTakeover(_ id: String) -> String? {
        claims.states.scheduleTakeover(CloudRoutinesRules.itemId(id))
    }
    public func ownsScheduleOnPeer(_ id: String) -> Bool {
        if case .elsewhere = claims.states.state(CloudRoutinesRules.itemId(id)) { return true }
        return false
    }
    public func automaticProblem(_ id: String) -> String? {
        switch claims.states.state(CloudRoutinesRules.itemId(id)) {
        case .here: return nil
        case .local: return "Waiting for this Mac to hold the Cloud claim before running automatically."
        default: return problem(id)
        }
    }
    public func startCheck(_ id: String, requiresLease: Bool) -> (@Sendable () async -> String?)? {
        let itemId = CloudRoutinesRules.itemId(id), claims = claims
        guard case .local = claims.states.state(itemId) else { return nil }
        return {
            if let problem = await claims.confirmRoutineStart(itemId) { return problem }
            guard !requiresLease || claims.states.state(itemId) == .here else {
                return "Waiting for this Mac to hold the Cloud claim before running automatically."
            }
            return nil
        }
    }
}

/// Dev processes while they travel (row I29): the definitions in `<data>/dev-processes` are claimed; the Mac holding a
/// claim starts the project's dev server, unless it is the Mac that wrote the definition (there he starts it by hand,
/// as before). A definition whose project is not on this Mac yet is listed and waits.
public actor BackendReleasedDevProcesses {
    public typealias Start = @Sendable (_ folder: String) async throws -> NativeRPCValue
    public typealias Folder = @Sendable (_ projectId: String) async -> String?
    public let folder: URL
    private let deviceId: String
    private let claims: BackendReleasedBackgroundClaims
    private let start: Start
    private let projectFolder: Folder
    private let log: @Sendable (String) -> Void
    private var definitions: [String: CloudDevProcessRules.Definition] = [:]
    private var started: Set<String> = []
    private var watcher: DeckMemoryWatcher?
    /// The folder's own file events (an arrived or removed definition), never a timer.
    public func watch() {
        guard watcher == nil else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        watcher = DeckMemoryWatcher(root: folder.resolvingSymlinksInPath().path) { [weak self] _, _ in Task { await self?.refresh() } }
    }
    public func stop() { watcher?.stop(); watcher = nil }
    public init(folder: URL, deviceId: String, claims: BackendReleasedBackgroundClaims, projectFolder: @escaping Folder,
                start: @escaping Start, log: @escaping @Sendable (String) -> Void) {
        self.folder = folder; self.deviceId = deviceId; self.claims = claims; self.projectFolder = projectFolder
        self.start = start; self.log = log
    }

    /// Written when he starts a project's dev server on this Mac (once; an existing definition is kept).
    public func noteStartedByHand(projectId: String, name: String) {
        let file = folder.appendingPathComponent(CloudDevProcessRules.fileName(projectId: projectId))
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try CloudDevProcessRules.encode(.init(projectId: projectId, name: name, device: deviceId)).write(to: file, options: .atomic)
        } catch { log("dev processes: the dev server of " + name + " could not be remembered for your other Macs.") }
    }

    /// Reads the definitions on this Mac's disk and hands them to the claims (after a look of the folder's owner).
    public func refresh() async {
        var found: [String: CloudDevProcessRules.Definition] = [:]
        var items: [BackendReleasedBackgroundClaims.Item] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names.sorted() where CloudDevProcessRules.refusal(name) == nil {
            guard let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path),
                  let value = CloudDevProcessRules.read(data) else { continue }
            let id = CloudDevProcessRules.itemId(projectKey: String(name.dropLast(5)))
            found[id] = value
            items.append(.init(itemId: id, definitionHash: BackendCloudBrainMemoryHash.bytes(data),
                ranHere: value.device.lowercased() == deviceId.lowercased()))
        }
        definitions = found
        await claims.want(items, group: "dev")
        for id in found.keys.sorted() { if await claims.isHere(id) { await claimed(id, here: true) } }
    }

    /// Told by the claims when this Mac takes or loses an item's claim.
    public func claimed(_ itemId: String, here: Bool) async {
        guard itemId.hasPrefix("dev-") else { return }
        guard here else { started.remove(itemId); return }
        guard let definition = definitions[itemId], !started.contains(itemId) else { return }
        guard definition.device.lowercased() != deviceId.lowercased() else { return }
        guard let path = await projectFolder(definition.projectId) else {
            log("dev processes: " + definition.name + " runs here once its project is on this Mac.")
            return
        }
        do {
            let state = try await start(path)
            started.insert(itemId)
            log("dev processes: " + definition.name + " started on this Mac (" + (state["status"].string ?? "starting") + ").")
        } catch { log("dev processes: " + definition.name + " could not start on this Mac: " + error.localizedDescription) }
    }
    public func isStarted(_ itemId: String) -> Bool { started.contains(itemId) }
}

/// The ONE order in which the Cloud setup (`NativeCloudBrainRegistration.Running.enableBackground`) wires routines and
/// dev processes to the claims. Review 7D, M1: the claims' change handler is attached BEFORE the routines gate is set
/// (setting it disarms every routine until its claim is answered, and with the service's V2 off that answer comes back
/// at once), and the engine is reloaded once after the dev processes exist, so no answer is ever lost.
/// A failed retry restores the previous gate, which may be holding routines while Cloud is reconfigured.
public enum BackendReleasedBackgroundWiring {
    private actor DevSlot {
        var dev: BackendReleasedDevProcesses?
        func set(_ value: BackendReleasedDevProcesses?) { dev = value }
    }
    public static func stop(claims: BackendReleasedBackgroundClaims?, routines: BackendRoutinesEngine?,
                            keepRoutinesGated: Bool) async {
        await claims?.stop()
        if !keepRoutinesGated { await routines?.setClaimGate(nil) }
    }
    public static func wire(claims: BackendReleasedBackgroundClaims, routines: BackendRoutinesEngine?,
                            routineFiles: @Sendable () async throws -> Void,
                            dev: @Sendable () async throws -> BackendReleasedDevProcesses?) async throws -> BackendReleasedDevProcesses? {
        let slot = DevSlot()
        await claims.onChange { itemId, here in
            if itemId.hasPrefix("routine-") { await routines?.reload() } else { await slot.dev?.claimed(itemId, here: here) }
        }
        let gate = BackendReleasedRoutinesGate(claims: claims)
        var previousGate: (any BackendRoutinesClaimGate)?
        do {
            if let routines {
                try await routineFiles()
                previousGate = try await routines.installClaimGate(gate)
            }
            let made = try await dev()
            await slot.set(made)
            await routines?.reload()
            await made?.watch()
            await made?.refresh()
            return made
        } catch {
            await claims.stop()
            await routines?.restoreClaimGate(previousGate, replacing: gate)
            throw error
        }
    }
}
