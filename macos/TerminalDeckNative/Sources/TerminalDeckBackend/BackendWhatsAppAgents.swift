import Foundation
import Darwin
import TerminalDeckNativeCore

/// The WhatsApp agents engine (DESIGN-WHATSAPP.md second version): the profiles, their keys, where each is received,
/// which computer reads it, and one `BackendWhatsAppLink` per agent this computer reads. What the screens and the tools
/// call (`WhatsAppAgentsControlling`). One engine per app; never two polls of one agent from one app.
public actor BackendWhatsAppAgents: WhatsAppAgentsControlling {
    /// A computer that has been off this long gives its Hoot and agent receivers to one that is on (design section 5).
    public static let takeOverAfter: TimeInterval = 10 * 60
    /// The reader decision is looked at again this often (take-over, a key that arrived, a session that ended).
    public static let lookEvery: TimeInterval = 60

    private let transport: any WhatsAppTransport
    private let settings: any WhatsAppSettingsPort
    private let keys: any WhatsAppKeyKeeping
    private let presence: any WhatsAppPresencePort
    private let receivers: any WhatsAppReceiverPort
    private let clock: BackendWhatsAppLink.Clock
    /// A key removed in the app goes everywhere through the saved passwords' delete rule; false = not handled there
    /// (saved passwords off) and the key is removed here only.
    private let removeEverywhere: @Sendable (_ id: String) async -> Bool

    private var links: [String: BackendWhatsAppLink] = [:]
    private var linkTokens: [String: UUID] = [:]
    private var retiring: [String: [UUID: Task<Void, Error>]] = [:]
    private var arrivalMoving: Set<String> = []
    private var arrivalDraining: Set<String> = []
    private var editing: Set<String> = []
    private var sendActions: [String: [UUID: Task<Void, Error>]] = [:]
    private var linkWriteFailures: [String: Error] = [:]
    private var reconcileWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeArrivalRows: Set<String> = []
    private var observationToken = UUID()
    private var settingsSubscription: NativeRPCSubscription?
    private var subscriptionDrains: [UUID: Task<Void, Never>] = [:]
    private var arrivalReaderLifetime = CloudArrivalWriteLifetime()
    private var arrivalMover: BackendCloudSessionMove?
    private var arrivalBoundAuthority: BackendArrivalW4AI.Authority?
    private var bindingArrival = false
    private var failedArrivals: [String: (version: String, ids: Set<String>)] = [:]
    private struct ReaderAuthority {
        let token = UUID()
        let authority: BackendArrivalW4AI.Authority
    }
    private var readerAuthorities: [String: ReaderAuthority] = [:]
    @TaskLocal public static var arrivalCallerScope: BackendArrivalB10Scope?

    /// Binds the already retained owners after account admission. Old/free local use needs neither.
    /// A binding cannot replace a live account or a second settings writer.
    public func arrivalBind(move: BackendCloudSessionMove, kinds: BackendCloudKinds,
        authority: BackendArrivalW4AI.Authority) async throws {
        try await authority.check()
        guard !bindingArrival, activeArrivalRows.isEmpty else { throw BackendArrivalAppChats.Failure.ownerConflict }
        bindingArrival = true
        defer { bindingArrival = false }
        let retired: Bool
        if let old = arrivalBoundAuthority {
            do { try old.checkSynchronous(); retired = false }
            catch { if Task.isCancelled { throw CancellationError() }; retired = true }
        } else { retired = false }
        guard retired || (arrivalMoving.isEmpty && (arrivalMover == nil || arrivalMover === move)) else {
            throw BackendArrivalAppChats.Failure.ownerConflict
        }
        if retired {
            try await arrivalDrainStoppedReaders()
            for id in arrivalMoving {
                let stages = retiring[id] ?? [:]
                for stage in stages.values { try await stage.value }
            }
            arrivalMoving = []
            arrivalDraining = []
            failedArrivals = [:]
        }
        let owner = try arrivalSettingsOwner()
        try await owner.arrivalBind(kinds: kinds, authority: authority)
        try await move.arrivalBind(authority: authority)
        try await authority.check()
        arrivalMover = move
        arrivalBoundAuthority = authority
    }

    private func requireEditable(_ id: String) throws {
        guard !arrivalMoving.contains(id) else {
            throw BackendArrivalAppChats.Failure.ownerConflict
        }
    }
    private func beginEdit(_ id: String) throws {
        try requireEditable(id)
        guard editing.insert(id).inserted else { throw BackendArrivalAppChats.Failure.ownerConflict }
    }
    private func endEdit(_ id: String) { editing.remove(id) }

    private var changed: (@Sendable ([WhatsAppAgentProfile]) -> Void)?
    private var ticking: Task<Void, Never>?
    private var started = false
    /// Tells the saved passwords a key was added or replaced here, so it travels at once.
    private var keysChanged: (@Sendable () -> Void)?
    public func setKeysChanged(_ handler: (@Sendable () -> Void)?) { keysChanged = handler }

    public init(transport: any WhatsAppTransport, settings: any WhatsAppSettingsPort, keys: any WhatsAppKeyKeeping,
                presence: any WhatsAppPresencePort, receivers: any WhatsAppReceiverPort,
                removeEverywhere: @escaping @Sendable (String) async -> Bool = { _ in false }) {
        self.init(transport: transport, settings: settings, keys: keys, presence: presence, receivers: receivers, clock: .live, removeEverywhere: removeEverywhere)
    }
    init(transport: any WhatsAppTransport, settings: any WhatsAppSettingsPort, keys: any WhatsAppKeyKeeping,
         presence: any WhatsAppPresencePort, receivers: any WhatsAppReceiverPort, clock: BackendWhatsAppLink.Clock,
         removeEverywhere: @escaping @Sendable (String) async -> Bool = { _ in false }) {
        self.transport = transport; self.settings = settings; self.keys = keys; self.presence = presence
        self.receivers = receivers; self.clock = clock; self.removeEverywhere = removeEverywhere
    }

    /// Starts following the settings and reading the agents this computer reads. Safe to call twice.
    public func start() async {
        guard !started else { return }
        started = true
        if !arrivalReaderLifetime.isActive { arrivalReaderLifetime = CloudArrivalWriteLifetime() }
        let token = UUID()
        observationToken = token
        let changed: @Sendable () -> Void = { [weak self] in Task { await self?.settingsChanged(token) } }
        if let owner = settings as? BackendWhatsAppSettingsStore {
            let subscription = await owner.arrivalObserve(changed)
            guard started, observationToken == token else { await subscription.cancelAndWait(); return }
            settingsSubscription = subscription
        } else { await settings.observe(changed) }
        guard started, observationToken == token else { return }
        let every = Self.lookEvery, clock = clock
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                await clock.sleep(every)
                guard !Task.isCancelled else { return }
                await self?.reconcile()
            }
        }
        await reconcile()
    }
    public func stop() {
        arrivalReaderLifetime.invalidate()
        observationToken = UUID()
        if let subscription = settingsSubscription {
            settingsSubscription = nil
            let token = UUID()
            subscriptionDrains[token] = Task { await subscription.cancelAndWait() }
        }
        ticking?.cancel(); ticking = nil
        for id in Array(links.keys) { _ = retireLink(id) }
        started = false
    }

    private func settingsChanged(_ token: UUID) async {
        guard started, observationToken == token else { return }
        await reconcile()
    }

    /// The same settings owner supplied at engine installation. No parallel receiver/store is made.
    public func arrivalSettingsOwner() throws -> BackendWhatsAppSettingsStore {
        guard let owner = settings as? BackendWhatsAppSettingsStore else { throw BackendArrivalB6Unavailable.originalRevision }
        return owner
    }
    /// Compatibility with S8: the enabled assembly installs the exact W4 authority around its call.
    public func withArrivalSessionMove(_ record: BackendArrivalAppChats.Record,
        operation: @escaping @Sendable (String) async throws -> Void) async throws {
        try record.validate()
        guard let authority = BackendArrivalW4AI.mutationAuthority else {
            throw BackendArrivalB6Unavailable.readerDrain
        }
        try await arrivalWithMove(record, authority: authority, arrived: operation)
    }

    /// G23. The real mover keeps its durable transaction open until the alias and settings read back.
    /// Only links belonging to this session are drained; no session or unrelated reader is stopped.
    public func arrivalWithMove(_ record: BackendArrivalAppChats.Record,
        authority: BackendArrivalW4AI.Authority,
        arrived: @escaping @Sendable (String) async throws -> Void) async throws {
        try record.validate()
        try await authority.check()
        guard let row = record.identity.row else {
            throw BackendArrivalAppChats.Failure.invalidRecord
        }
        guard !bindingArrival, let mover = arrivalMover else { throw BackendArrivalB6Unavailable.sessionMoveOwnership }
        if let scope = Self.arrivalCallerScope {
            guard scope.subject == authority.subject else { throw BackendArrivalAppChats.Failure.ownerConflict }
            // Narrow reads are selected by the real source owner before this method is reached.
            try scope.withCurrentGrant {}
        }
        let ids = Set(record.identity.whatsapp.map(\.record.id))
        let retry = failedArrivals[row.id]
        let retryIDs = retry?.version == record.versionId && retry?.ids == ids ? ids : Set<String>()
        guard !activeArrivalRows.contains(row.id),
            ids.subtracting(retryIDs).isDisjoint(with: arrivalMoving), ids.isDisjoint(with: editing) else {
            throw BackendArrivalAppChats.Failure.ownerConflict
        }
        activeArrivalRows.insert(row.id)
        defer { activeArrivalRows.remove(row.id) }
        let owner = try arrivalSettingsOwner()
        let readerLifetime = arrivalReaderLifetime
        try readerLifetime.check()
        try await owner.arrivalRequireBinding(authority)
        let attached = try await owner.arrivalSessionRecords(row.id, authority: authority)
        guard Set(attached.map(\.id)).isSubset(of: ids) else {
            throw BackendArrivalAppChats.Failure.incompleteInventory
        }
        // Reserve before the first drain suspension, including the zero-agent transaction.
        guard ids.subtracting(retryIDs).isDisjoint(with: arrivalMoving), ids.isDisjoint(with: editing) else {
            throw BackendArrivalAppChats.Failure.ownerConflict
        }
        failedArrivals[row.id] = nil
        arrivalMoving.formUnion(ids)
        arrivalDraining.formUnion(ids)
        do {
            try await authority.call {
                try await mover.arrivalWithWhatsAppMove(record, authority: authority, readerLifetime: readerLifetime) { localID in
                    try await self.arrivalDrain(ids)
                    try await authority.check()
                    let attached = try await owner.arrivalSessionRecords(row.id, authority: authority)
                    guard Set(attached.map(\.id)).isSubset(of: ids) else {
                        throw BackendArrivalAppChats.Failure.incompleteInventory
                    }
                    // Read settings only AFTER pending poll/watch/send writes have drained.
                    let retained = try await mover.arrivalRetainedOriginals(for: row.id)
                    var originals: [BackendWhatsAppSettingsStore.Original] = []
                    for item in record.identity.whatsapp {
                        if let saved = retained?.first(where: { $0.record.id == item.record.id }) {
                            originals.append(saved)
                        } else {
                            let original = try await owner.arrivalOriginal(item.record.id, authority: authority)
                            // A current choice is authoritative; a chat's clock cannot replace it.
                            originals.append(original)
                        }
                    }
                    try await mover.arrivalRetain(originals, for: row.id, authority: authority)
                    try await arrived(localID)
                    try await self.arrivalFinish(originals, row: row, localID: localID,
                        authority: authority, owner: owner)
                }
            }
            arrivalDraining.subtract(ids)
            let moved = try await owner.arrivalSessionRecords(row.id, authority: authority)
            for current in moved where ids.contains(current.id) && current.readerID == authority.deviceId &&
                current.cloudSessionID == row.id {
                readerAuthorities[current.id] = ReaderAuthority(authority: authority)
            }
            arrivalMoving.subtract(ids)
            try readerLifetime.check()
            await reconcile()
        } catch {
            // Failed/cancelled ownership stays stopped locally. A later verified retry may resume it;
            // an ordinary tick must not create a reader from an uncertain alias.
            let originalError = error
            do { try await arrivalDrain(ids) }
            catch {
                failedArrivals[row.id] = (record.versionId, ids)
                throw error
            }
            arrivalDraining.subtract(ids)
            failedArrivals[row.id] = (record.versionId, ids)
            throw originalError
        }
    }

    private func arrivalDrain(_ ids: Set<String>) async throws {
        if reconciling {
            await withCheckedContinuation { reconcileWaiters.append($0) }
        }
        for id in ids.sorted() {
            let actions = sendActions[id] ?? [:]
            for action in actions.values { action.cancel() }
            for action in actions.values { _ = await action.result }
            _ = retireLink(id)
            let stages = retiring[id] ?? [:]
            for (token, stage) in stages {
                try await stage.value
                retiring[id]?[token] = nil
            }
            if let failure = linkWriteFailures[id] { throw failure }
        }
        arrivalDraining.subtract(ids)
        try Task.checkCancellation()
    }

    private func arrivalFinish(_ originals: [BackendWhatsAppSettingsStore.Original],
        row: BackendArrivalAppChats.SessionRow, localID: String,
        authority: BackendArrivalW4AI.Authority, owner: BackendWhatsAppSettingsStore) async throws {
        let me = await presence.thisComputer()
        guard me.id == authority.deviceId else { throw BackendArrivalAppChats.Failure.ownerConflict }
        for original in originals {
            let before = original.record
            // His later receiver/removal choice survives; no old snapshot moves it back.
            guard before.cloudSessionID == row.id, !before.removed else { continue }
            switch before.receiver {
            case .session: break
            case .nowhere where before.endedSession: break
            default: continue
            }
            var moved = before
            let name: String
            if case .session(_, let kept) = before.receiver { name = kept.isEmpty ? row.name : kept }
            else { name = row.name }
            moved.receiver = .session(id: localID, name: name)
            moved.readerID = me.id
            moved.readerName = me.name
            moved.takenOver = false
            moved.endedSession = false
            // No key is imported here. G24 fences the actual keeper and both W3/W4 attachments
            // at settings commit; keys continue to travel through their existing sealed owner.
            let effective = try await owner.arrivalMove(moved, expecting: original, keys: keys, authority: authority)
            let checked = try await owner.arrivalReadBack(before.id)
            guard checked == effective else { throw BackendArrivalAppChats.Failure.ownerVerification }
        }
        try await authority.check()
    }

    // MARK: Records

    private func live() async -> [WhatsAppAgentRecord] {
        await settings.records().filter { !$0.removed }.sorted { ($0.addedAt, $0.id) < ($1.addedAt, $1.id) }
    }
    func record(_ id: String) async -> WhatsAppAgentRecord? { await settings.records().first { $0.id == id } }
    private func change(_ id: String, _ edit: (inout WhatsAppAgentRecord) -> Void) async throws {
        try requireEditable(id)
        guard var record = await record(id), !record.removed else { throw WhatsAppProblem.notFound }
        try requireEditable(id)
        edit(&record)
        try await settings.save(record)
    }

    // MARK: WhatsAppAgentsControlling

    public func agents() async -> [WhatsAppAgentProfile] {
        let me = await presence.thisComputer()
        var output: [WhatsAppAgentProfile] = []
        for record in await live() {
            let state: WhatsAppAgentState = record.refused ? .refused : record.creator != nil ? .connected : .waiting
            var reader: String?
            if let id = record.readerID { reader = id == me.id ? me.name : (await presence.name(id) ?? record.readerName) }
            output.append(.init(id: record.id, name: record.name, state: state, receiver: record.receiver,
                                answeringComputerName: record.receiver == .nowhere ? nil : reader,
                                answeredHere: record.readerID == me.id && record.receiver != .nowhere, takenOver: record.takenOver,
                                lastMessageAt: record.lastMessageAt.map { Date(timeIntervalSince1970: $0 / 1000) }, sending: record.isSending))
        }
        return output
    }
    public func observe(_ changed: (@Sendable ([WhatsAppAgentProfile]) -> Void)?) { self.changed = changed }

    private func checked(_ key: String) async throws -> String {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WhatsAppAgentIDs.plausibleKey(clean) else { throw WhatsAppProblem.keyRefused }
        switch await transport.check(key: clean) {
        case .accepted: return clean
        case .refused: throw WhatsAppProblem.keyRefused
        case .unreachable: throw WhatsAppProblem.unreachable
        }
    }
    static func cleanName(_ name: String, taken: [String]) -> String {
        let line = name.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? WhatsAppAgentsLimits.defaultName(taken: taken) : String(line.prefix(WhatsAppAgentsLimits.maximumNameLength))
    }

    @discardableResult public func add(name: String, key: String) async throws -> WhatsAppAgentProfile {
        let existing = await live()
        // The same key added twice is the same agent: the one row it already has. Looked at BEFORE the check, because
        // WhatsApp's key check replaces a reader already running for that key (one reader per agent).
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        for record in existing where (try? await keys.key(record.id)) == typed {
            if let profile = await agents().first(where: { $0.id == record.id }) { return profile }
        }
        let clean = try await checked(key)
        let me = await presence.thisComputer()
        let id = WhatsAppAgentIDs.make()
        // The first agent he adds is received by Hoot; later ones wait for him to choose.
        let receiver: WhatsAppReceiver = existing.isEmpty ? .hoot : .nowhere
        let record = WhatsAppAgentRecord(id: id, name: Self.cleanName(name, taken: existing.map(\.name)), receiver: receiver,
                                         readerID: receiver == .nowhere ? nil : me.id, readerName: receiver == .nowhere ? nil : me.name,
                                         addedAt: clock.now().timeIntervalSince1970 * 1000)
        var keyed = record; keyed.keyID = WhatsAppAgentIDs.fingerprint(clean)
        do { try await keys.setKey(clean, for: id) } catch { throw WhatsAppProblem.notReady }
        try await settings.save(keyed)
        keysChanged?()
        await reconcile()
        return await agents().first { $0.id == id } ?? .init(id: id, name: record.name, state: .waiting, receiver: receiver)
    }
    public func rename(_ id: String, to name: String) async throws {
        try beginEdit(id); defer { endEdit(id) }
        let taken = await live().filter { $0.id != id }.map(\.name)
        try await change(id) { $0.name = Self.cleanName(name, taken: taken) }
        await tell()
    }
    public func replaceKey(_ id: String, key: String) async throws {
        try beginEdit(id); defer { endEdit(id) }
        guard await record(id) != nil else { throw WhatsAppProblem.notFound }
        // This computer stops reading it first: the check replaces any reader of that key. Another computer reading the
        // old key is not touched (a new key is another reader); one reading this very key gets a 409 and re-reads.
        await stopLink(id)
        let clean: String
        do { clean = try await checked(key) } catch { await reconcile(); throw error }
        do { try await keys.setKey(clean, for: id) } catch { throw WhatsAppProblem.notReady }
        // A new key may be another agent: its creator and head are learned again; nothing of its backlog is answered.
        // A new key: its own fingerprint; sender and position start fresh (every computer drops the old reader).
        let print = WhatsAppAgentIDs.fingerprint(clean)
        try await change(id) { $0.refused = false; $0.offset = nil; $0.creator = nil; $0.lastMessageAt = nil; $0.keyID = print }
        linkWriteFailures[id] = nil
        keysChanged?()
        await reconcile()
    }
    public func remove(_ id: String) async throws {
        try beginEdit(id); defer { endEdit(id) }
        await stopLink(id)
        try await change(id) { $0.removed = true; $0.receiver = .nowhere; $0.readerID = nil }
        if !(await removeEverywhere(id)) { _ = try? await keys.remove(id, expecting: nil) }
        await tell()
    }
    public func setReceiver(_ id: String, _ receiver: WhatsAppReceiver) async throws {
        try beginEdit(id); defer { endEdit(id) }
        let me = await presence.thisComputer()
        // A session's Cloud id travels with the record, so the agent follows the session if it moves to another computer.
        var cloud: String?
        if case .session(let sessionID, _) = receiver { cloud = await receivers.cloudSessionID(sessionID) }
        try await change(id) { record in
            record.receiver = receiver
            record.cloudSessionID = cloud
            // Moving the receiver moves the reader: the computer where he attached it (a session's own computer).
            record.readerID = receiver == .nowhere ? nil : me.id
            record.readerName = receiver == .nowhere ? nil : me.name
            record.takenOver = false; record.endedSession = false
            // Attaching turns the switch on.
            record.sending = true
        }
        await stopLink(id)
        // A failed position write makes arrivalDrain throw after settling the reader.
        // Consume those settled retirements before replacing it from the durable position.
        for (token, stage) in retiring[id] ?? [:] {
            _ = await stage.result
            retiring[id]?[token] = nil
        }
        linkWriteFailures[id] = nil
        await reconcile()
    }
    public func setSending(_ on: Bool, for agentID: String) async throws {
        try beginEdit(agentID); defer { endEdit(agentID) }
        try await change(agentID) { $0.sending = on }
        await tell()
    }
    public func off(_ receiver: WhatsAppReceiver) async throws {
        for record in await live() where record.receiver.sameTarget(receiver) { try await setReceiver(record.id, .nowhere) }
    }

    // MARK: Sessions and tools

    /// A session that ended or was closed: its WhatsApp agents go to "Nowhere"; the next message is answered once.
    public func sessionEnded(_ sessionID: String) async {
        for record in await live() where record.receiver.sameTarget(.session(id: sessionID, name: "")) {
            // A session that closed because it moved is not ended (the taker rewrites the record).
            if await leaving(record) { continue }
            try? await change(record.id) { $0.receiver = .nowhere; $0.endedSession = true }
        }
        await reconcile()
    }

    /// "Switch to this Mac" succeeded HERE (DESIGN-WHATSAPP.md section 5, "a session that moves takes its WhatsApp agent
    /// with it"): every WhatsApp agent at that session (found by its Cloud id, also after an old computer sent it Nowhere
    /// as ended) is received by the session here and read by this computer. Its position, creator, key fingerprint and
    /// switch are carried unchanged; nothing is asked. A key that has not arrived yet is read as soon as it is here.
    public func sessionArrived(cloudSessionID: String, sessionID: String, name: String? = nil) async {
        guard !cloudSessionID.isEmpty, !sessionID.isEmpty else { return }
        let me = await presence.thisComputer()
        for record in await live() where record.cloudSessionID == cloudSessionID {
            guard !arrivalMoving.contains(record.id) else { continue }
            let kept: String
            switch record.receiver {
            case .session(_, let old): kept = old.isEmpty ? (name ?? "") : old
            case .nowhere where record.endedSession: kept = name ?? ""
            default: continue                                   // he chose another place meanwhile: his choice stands
            }
            if record.receiver.sameTarget(.session(id: sessionID, name: "")), record.readerID == me.id, !record.endedSession { continue }
            try? await change(record.id) { moved in
                moved.receiver = .session(id: sessionID, name: kept)
                moved.readerID = me.id; moved.readerName = me.name
                moved.takenOver = false; moved.endedSession = false
            }
            await stopLink(record.id)
        }
        await reconcile()
    }

    /// True while the record's session is moving away from this computer (or was handed over from here).
    private func leaving(_ record: WhatsAppAgentRecord) async -> Bool {
        guard case .session = record.receiver, let cloud = record.cloudSessionID, !cloud.isEmpty else { return false }
        return await receivers.leaving(cloudSessionID: cloud)
    }
    /// The WhatsApp agents attached to this session (the tools' "the calling session is the attached one").
    public func attached(sessionID: String) async -> [String] {
        await live().filter { $0.receiver.sameTarget(.session(id: sessionID, name: "")) }.map(\.id)
    }
    /// True when a tool call carrying `sessionID` comes from the place this WhatsApp agent is received (its session, or
    /// Hoot's or the agent's lasting conversation for it): then `whatsapp.receive` and `whatsapp.send` do not ask.
    public func isFrom(sessionID: String, agent id: String) async -> Bool {
        guard !sessionID.isEmpty, let record = await record(id), !record.removed else { return false }
        if record.receiver.sameTarget(.session(id: sessionID, name: "")) { return true }
        guard let target = await links[id]?.currentTarget else { return false }
        if target.sessionID == sessionID { return true }
        return await receivers.isToolSession(target, sessionID)
    }

    /// One text to him on that WhatsApp agent (`whatsapp.send`). Only ever to its creator.
    public func send(_ id: String, text: String) async throws {
        try requireEditable(id)
        let token = UUID()
        let task = Task { try await self.sendNow(id, text: text) }
        sendActions[id, default: [:]][token] = task
        defer { sendActions[id]?[token] = nil }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
    private func sendNow(_ id: String, text: String) async throws {
        try requireEditable(id)
        guard let record = await record(id), !record.removed else { throw WhatsAppProblem.notFound }
        guard let creator = record.creator else {
            throw WhatsAppProblem("He has not written to this WhatsApp agent yet, and WhatsApp only lets an agent answer its creator.")
        }
        guard !record.refused, let key = try? await keys.key(id) else { throw WhatsAppProblem.keyRefused }
        if let link = links[id] { await link.send(text, to: creator); await link.flushed(); return }
        // Read by another computer: one send from here, in pieces, one after another.
        for piece in WhatsAppText.split(WhatsAppText.format(text)) {
            try Task.checkCancellation()
            try requireEditable(id)
            switch await transport.send(key: key, to: creator, text: piece) {
            case .sent: continue
            case .keyRefused: throw WhatsAppProblem.keyRefused
            case .backOff: throw WhatsAppProblem("WhatsApp asked to slow down. Try again in a minute.")
            case .notCreator, .failed: throw WhatsAppProblem("WhatsApp did not take this message.")
            }
        }
    }

    // MARK: One reader per agent

    /// Whether THIS computer reads the agent now, taking it over from a computer that has been off for 10 minutes.
    func decide(_ record: WhatsAppAgentRecord, me: WhatsAppComputer) async -> Bool {
        if let owner = readerAuthorities[record.id] {
            do { try owner.authority.checkSynchronous() } catch { return false }
        }
        guard !arrivalMoving.contains(record.id), !record.removed, !record.refused, record.receiver != .nowhere || record.endedSession else { return false }
        if record.readerID == me.id { return true }
        guard record.receiver.canMoveComputer else { return false }
        let off: Bool
        if let reader = record.readerID {
            guard let seen = await presence.lastSeen(reader) else { return false }
            off = clock.now().timeIntervalSince(seen) > Self.takeOverAfter
        } else { off = true }
        guard off else { return false }
        try? await change(record.id) { $0.readerID = me.id; $0.readerName = me.name; $0.takenOver = true }
        return true
    }

    private var reconciling = false, again = false
    /// One decision at a time: a change arriving meanwhile runs one more pass after it (never two passes at once).
    func reconcile() async {
        if reconciling { again = true; return }
        reconciling = true
        repeat { again = false; await pass() } while again
        reconciling = false
        let waiters = reconcileWaiters; reconcileWaiters = []
        for waiter in waiters { waiter.resume() }
    }
    private func pass() async {
        let lifetime = arrivalReaderLifetime
        let me = await presence.thisComputer()
        var wanted: Set<String> = []
        for record in await live() {
            guard await decide(record, me: me) else { continue }
            // A session receiver read here without its Cloud id yet (attached before it was known): learned now.
            if case .session(let sessionID, _) = record.receiver, record.cloudSessionID == nil, record.readerID == me.id,
               let cloud = await receivers.cloudSessionID(sessionID) {
                try? await change(record.id) { $0.cloudSessionID = cloud }
            }
            // Fault 1: only with the key this record belongs to (a replaced key that has not arrived here: not yet).
            guard let key = try? await keys.key(record.id) else { continue }
            let print = WhatsAppAgentIDs.fingerprint(key)
            guard record.keyID == print else { continue }
            guard lifetime.isActive, lifetime === arrivalReaderLifetime,
                !arrivalMoving.contains(record.id) else { continue }
            wanted.insert(record.id)
            if let running = links[record.id], running.keyID != print { await stopLink(record.id) }
            guard lifetime.isActive, lifetime === arrivalReaderLifetime,
                !arrivalMoving.contains(record.id) else { continue }
            if links[record.id] == nil, retiring[record.id]?.isEmpty != false {
                let id = record.id, meID = me.id
                let token = UUID()
                linkTokens[id] = token
                let link = BackendWhatsAppLink(agentID: id, key: key, transport: transport, receivers: receivers, clock: clock,
                    read: { [weak self] in await self?.readerRecord(id) },
                    update: { [weak self] edit in await self?.linkChange(id, keyID: print, edit) },
                    stopped: { [weak self] why in await self?.linkStopped(id, token: token, why) },
                    stillReader: { [weak self] in
                        // Fault 2: messages are handled only while the record still names THIS computer with this key.
                        return await self?.mayRead(id, me: meID, keyID: print) == true
                    },
                    holding: { [weak self] in
                        guard let self, let record = await self.record(id) else { return false }
                        return await self.leaving(record)
                    })
                links[id] = link
                await link.start()
            }
        }
        guard lifetime.isActive, lifetime === arrivalReaderLifetime else { return }
        for id in Array(links.keys) where !wanted.contains(id) && !arrivalMoving.contains(id) { await stopLink(id) }
        await tell()
    }
    /// A link's write is dropped once the record belongs to another key (fault 1: an old reader never writes the old
    /// agent's sender or position back).
    private func linkChange(_ id: String, keyID: String, _ edit: @Sendable (inout WhatsAppAgentRecord) -> Void) async {
        guard !arrivalMoving.contains(id) || arrivalDraining.contains(id),
            let current = await record(id), current.keyID == keyID else { return }
        // Security (aabe9266c): while this computer is giving the session away, its reader writes nothing. Decided HERE,
        // at the moment of writing (also for a batch begun before the move): a late save of the old copy would undo the
        // new computer's claim. A cancelled move ends this at once (the journal says cancelled).
        if await leaving(current) { return }
        if arrivalDraining.contains(id) {
            var updated = current
            edit(&updated)
            do { try await settings.save(updated) } catch { linkWriteFailures[id] = error }
        } else {
            do { try await change(id, edit) } catch { linkWriteFailures[id] = error }
        }
        await tell()
    }
    /// The link stopped (no longer the reader, or the key refused): the settings decide again.
    private func linkStopped(_ id: String, token: UUID, _ why: BackendWhatsAppLink.StopReason) async {
        guard linkTokens[id] == token, !arrivalMoving.contains(id) else { return }
        // A link calls stopped from its own poll. Joining that task HERE would wait on itself.
        _ = retireLink(id, resume: true)
    }
    private func retireLink(_ id: String, resume: Bool = false) -> Task<Void, Error>? {
        guard let link = links.removeValue(forKey: id) else { return nil }
        linkTokens[id] = nil
        let token = UUID()
        let stage = Task<Void, Error> { [weak self] in
            try await link.arrivalDrain()
            await self?.retiredLink(id, token: token, resume: resume)
        }
        retiring[id, default: [:]][token] = stage
        return stage
    }
    private func retiredLink(_ id: String, token: UUID, resume: Bool) async {
        retiring[id]?[token] = nil
        if resume, started, !arrivalMoving.contains(id), !editing.contains(id) { await reconcile() }
    }
    private func stopLink(_ id: String) async {
        if let stage = retireLink(id) { _ = await stage.result }
    }
    /// Attachment stop first revokes its Authority, then joins only those retired reader stages.
    /// A late stop cannot remove a newer active reader, even on the same account.
    public func arrivalDrainStoppedReaders() async throws {
        if !started {
            let subscriptions = subscriptionDrains
            for (token, stage) in subscriptions { await stage.value; subscriptionDrains[token] = nil }
            let stages = retiring.values.flatMap { Array($0.values) }
            for stage in stages { try await stage.value }
        }
        for (id, owner) in readerAuthorities {
            do { try owner.authority.checkSynchronous(); continue } catch {}
            _ = retireLink(id)
            let stages = retiring[id] ?? [:]
            for stage in stages.values { try await stage.value }
            if readerAuthorities[id]?.token == owner.token { readerAuthorities[id] = nil }
        }
    }
    private func readerRecord(_ id: String) async -> WhatsAppAgentRecord? {
        guard linkWriteFailures[id] == nil else { return nil }
        let token = readerAuthorities[id]?.token
        if let owner = readerAuthorities[id] {
            do { try owner.authority.checkSynchronous() } catch { return nil }
        }
        let value = await record(id)
        guard readerAuthorities[id]?.token == token else { return nil }
        if let owner = readerAuthorities[id] {
            do { try owner.authority.checkSynchronous() } catch { return nil }
        }
        return value
    }
    private func mayRead(_ id: String, me: String, keyID: String) async -> Bool {
        guard !arrivalMoving.contains(id), let current = await readerRecord(id) else { return false }
        return !arrivalMoving.contains(id) && !current.removed && current.readerID == me && current.keyID == keyID
    }
    private func tell() async {
        guard let changed else { return }
        changed(await agents())
    }
    /// Test seam: the link reading this agent here, if any.
    func link(_ id: String) -> BackendWhatsAppLink? { links[id] }
    /// Test seam: the agents read here now.
    func readHere() -> [String] { links.keys.sorted() }
}

/// The synced settings door on the app settings file: one setting `whatsapp.agent.<id>` per agent (a JSON text, newest
/// change wins on every computer). Every key of the settings file travels unless it names this device (15 Nov rule).
public actor BackendWhatsAppSettingsStore: WhatsAppSettingsPort {
    public static let prefix = "whatsapp.agent."
    private let store: BackendAppSettingsStore
    private var subscription: NativeRPCSubscription?
    /// Metadata is read from the SAME per-account settings graph used by BackendCloudKinds.
    /// The value is stored in the move journal before any alias/reader rewrite, not re-authored as chat data.
    public struct Original: Codable, Equatable, Sendable {
        public let record: WhatsAppAgentRecord
        public let versionID: String
        public let parents: [String]
        public let author: String
        public let stamp: CloudBrainMergeStamp
        public let heads: [String]
    }
    private var originalStore: CloudBrainAgentsStore?
    private var originalSubject: String?
    private var originalLifetime: CloudArrivalWriteLifetime?
    private var originalDevice: String?
    private var originalAuthority: BackendArrivalW4AI.Authority?

    public init(store: BackendAppSettingsStore) { self.store = store }

    public func arrivalBind(kinds: BackendCloudKinds, authority: BackendArrivalW4AI.Authority) throws {
        try authority.checkSynchronous()
        // Verify the explicit authenticated subject against the account-isolated store's validated
        // location. No account/revision identity is generated from a filesystem path.
        let retired: Bool
        if let old = originalAuthority {
            do { try old.checkSynchronous(); retired = false }
            catch { if Task.isCancelled { throw CancellationError() }; retired = true }
        } else { retired = false }
        guard kinds.settings != nil,
            kinds.store.file.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == authority.subject,
            retired || originalStore == nil || (originalStore === kinds.store && originalSubject == authority.subject &&
                originalLifetime === authority.lifetime) else { throw BackendArrivalAppChats.Failure.ownerConflict }
        originalStore = kinds.store
        originalSubject = authority.subject
        originalLifetime = authority.lifetime
        originalDevice = authority.deviceId
        originalAuthority = authority
    }

    public func arrivalRequireBinding(_ authority: BackendArrivalW4AI.Authority) throws {
        try authority.checkSynchronous()
        guard originalStore != nil, originalSubject == authority.subject,
            originalDevice == authority.deviceId, originalLifetime === authority.lifetime else {
            throw BackendArrivalB6Unavailable.originalRevision
        }
    }

    public func arrivalSessionRecords(_ cloudSessionID: String,
        authority: BackendArrivalW4AI.Authority) async throws -> [WhatsAppAgentRecord] {
        try arrivalRequireBinding(authority)
        return try await Self.sessionRecords(cloudSessionID, store: store)
    }
    private static func sessionRecords(_ cloudSessionID: String,
        store: isolated BackendAppSettingsStore) throws -> [WhatsAppAgentRecord] {
        // get() may recover a broken file as empty for the ordinary Settings screen. A move must
        // read the actual supported file and distinguish genuine zero from damage/missing root.
        let file = store.directory.appendingPathComponent("settings.json")
        let raw = try NativeRPCValue.parseJSON(Data(contentsOf: file))
        guard raw["version"].number == Double(BackendAppSettingsStore.version),
            let fields = raw["values"].fields else { throw BackendArrivalAppChats.Failure.incompleteInventory }
        var result: [WhatsAppAgentRecord] = []
        for field in fields where field.key.hasPrefix(prefix) {
            guard let text = field.value.string,
                let record = try? JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(text.utf8)),
                WhatsAppAgentIDs.valid(record.id), field.key == prefix + record.id else {
                throw BackendArrivalAppChats.Failure.incompleteInventory
            }
            if record.cloudSessionID == cloudSessionID && !record.removed { result.append(record) }
        }
        return result
    }

    public func arrivalOriginal(_ id: String, authority: BackendArrivalW4AI.Authority) async throws -> Original {
        try arrivalRequireBinding(authority)
        guard let originals = originalStore else { throw BackendArrivalB6Unavailable.originalRevision }
        return try await Self.original(id, store: store, originals: originals)
    }

    private static func original(_ id: String, store: isolated BackendAppSettingsStore,
        originals: CloudBrainAgentsStore) throws -> Original {
        let current = try diskRead(id, store: store)
        let key = try CloudBrainRecordKey(domain: BackendCloudKindsSettings.domain,
            entity: BackendCloudKindsSettings.appKind.entity(prefix + id))
        guard let view = try originals.view(key, table: CloudBrainMergeTables.setting), view.exists,
            let text = view.fields["value"]?.string,
            let stamp = view.stamps["value"],
            let node = try originals.graph(key).nodes[stamp.op],
            node.time == stamp.time,
            try JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(text.utf8)) == current else {
            // Legacy current values with no retained original are unknown provenance, not historical revisions.
            throw BackendArrivalB6Unavailable.originalRevision
        }
        return Original(record: current, versionID: node.opId, parents: node.parents,
            author: node.device, stamp: stamp, heads: view.heads)
    }

    @discardableResult
    public func arrivalMove(_ record: WhatsAppAgentRecord, expecting: Original,
        keys: any WhatsAppKeyKeeping, authority: BackendArrivalW4AI.Authority) async throws -> WhatsAppAgentRecord {
        try arrivalRequireBinding(authority)
        guard record.id == expecting.record.id, record.offset == expecting.record.offset,
            record.creator == expecting.record.creator, record.keyID == expecting.record.keyID,
            record.sending == expecting.record.sending, record.cloudSessionID == expecting.record.cloudSessionID,
            let originals = originalStore else { throw BackendArrivalAppChats.Failure.ownerConflict }
        return try await Self.move(record, expecting: expecting, store: store, originals: originals,
            keys: keys, authority: authority)
    }

    private static func move(_ record: WhatsAppAgentRecord, expecting: Original,
        store: isolated BackendAppSettingsStore, originals: CloudBrainAgentsStore,
        keys: any WhatsAppKeyKeeping, authority: BackendArrivalW4AI.Authority) throws -> WhatsAppAgentRecord {
        try keys.arrivalWithKeyMutation {
            try authority.withMutation {
                try BackendCloudSessionMove.withCurrentArrivalMutation {
                    let key = try CloudBrainRecordKey(domain: BackendCloudKindsSettings.domain,
                        entity: BackendCloudKindsSettings.appKind.entity(prefix + record.id))
                    let graph = try originals.graph(key)
                    guard let node = graph.nodes[expecting.versionID], node.parents == expecting.parents,
                        node.device == expecting.author, node.time == expecting.stamp.time,
                        expecting.stamp.op == expecting.versionID else { throw BackendArrivalAppChats.Failure.ownerConflict }
                    let current = try diskRead(record.id, store: store)
                    if current.receiver.sameTarget(record.receiver), current.readerID == record.readerID,
                        current.cloudSessionID == record.cloudSessionID, current.keyID == record.keyID,
                        current.creator == record.creator,
                        expecting.record.offset == nil || (current.offset ?? -1) >= (expecting.record.offset ?? 0) {
                        // Crash after settings commit: keep the current cursor/sending choice. The retained
                        // graph must link it to the saved original; retry never rewinds or authors twice.
                        let observed = try original(record.id, store: store, originals: originals)
                        guard observed.versionID == expecting.versionID || graph.isAncestor(expecting.versionID, of: observed.versionID) else {
                            throw BackendArrivalAppChats.Failure.ownerConflict
                        }
                        return current
                    }
                    guard try original(record.id, store: store, originals: originals) == expecting else {
                        throw BackendArrivalAppChats.Failure.ownerConflict
                    }
                    // The mover has fsynced the exact original before reaching this actual settings writer.
                    // Graph receive/capture has its own private lock; this actor does not claim to
                    // reserve it across the file commit. That owner boundary remains explicit.
                    try save(record, expecting: expecting.record, store: store, authority: authority,
                        originals: originals, device: authority.deviceId)
                    return try diskRead(record.id, store: store)
                }
            }
        }
    }

    public func records() async -> [WhatsAppAgentRecord] {
        let all = await store.get()["values"].fields ?? []
        return all.compactMap { field in
            guard field.key.hasPrefix(Self.prefix), let text = field.value.string,
                  let record = try? JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(text.utf8)),
                  Self.prefix + record.id == field.key, WhatsAppAgentIDs.valid(record.id) else { return nil }
            return record
        }
    }
    public func save(_ record: WhatsAppAgentRecord) async throws {
        // Enter the SAME settings actor before taking either fence. The isolated helper has no
        // await between the guard and patch/readback, including receiver writes made by W3.
        let active = originalLifetime?.isActive == true
        let originals = active ? originalStore : nil
        let device = active ? originalDevice : nil
        let authority = BackendArrivalW4AI.mutationAuthority
        if let authority, let lifetime = originalLifetime {
            guard authority.lifetime === lifetime, authority.subject == originalSubject else {
                throw BackendArrivalAppChats.Failure.ownerConflict
            }
        }
        if active, let lifetime = originalLifetime {
            if let current = CloudArrivalWriteLifetime.current, current !== lifetime {
                throw BackendArrivalAppChats.Failure.ownerConflict
            }
            try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
                try await Self.save(record, expecting: nil, store: store, authority: authority,
                    originals: originals, device: device)
            }
        } else {
            try await Self.save(record, expecting: nil, store: store, authority: authority)
        }
    }

    public func arrivalCompareAndSave(_ record: WhatsAppAgentRecord, expecting: WhatsAppAgentRecord,
                                     authority: BackendArrivalW4AI.Authority) async throws {
        try await authority.check()
        if originalStore != nil { try arrivalRequireBinding(authority) }
        try await Self.save(record, expecting: expecting, store: store, authority: authority,
            originals: originalStore, device: originalDevice)
    }

    public func arrivalReadBack(_ id: String) async throws -> WhatsAppAgentRecord {
        try await Self.diskRead(id, store: store)
    }

    /// The exact record may already have arrived through the real settings merge. A chat timestamp
    /// is not the setting's original revision: a different unversioned record must wait for it.
    public func arrivalWinningRecord(_ incoming: WhatsAppAgentRecord, modifiedAt: Int64) async throws -> WhatsAppAgentRecord {
        guard modifiedAt >= 0 else { throw BackendArrivalAppChats.Failure.invalidRecord }
        let current = try await Self.read(incoming.id, store: store)
        if let originals = originalStore {
            try originalLifetime?.check()
            let original = try await Self.original(incoming.id, store: store, originals: originals)
            // The graph has already applied ancestry-before-clock. Never merge using modifiedAt.
            return original.record
        }
        guard current == incoming else { throw BackendArrivalB6Unavailable.originalRevision }
        return current
    }

    private static func read(_ id: String, store: isolated BackendAppSettingsStore) throws -> WhatsAppAgentRecord {
        guard WhatsAppAgentIDs.valid(id), let text = store.get()["values"][prefix + id].string else {
            throw WhatsAppProblem.notFound
        }
        let record = try JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(text.utf8))
        guard record.id == id else { throw BackendArrivalAppChats.Failure.invalidRecord }
        return record
    }
    private static func diskRead(_ id: String, store: isolated BackendAppSettingsStore) throws -> WhatsAppAgentRecord {
        let file = store.directory.appendingPathComponent("settings.json")
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw BackendArrivalAppChats.Failure.ownerVerification }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw BackendArrivalAppChats.Failure.ownerVerification }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let bytes = try handle.readToEnd(),
            let text = try NativeRPCValue.parseJSON(bytes)["values"][prefix + id].string else {
            throw BackendArrivalAppChats.Failure.ownerVerification
        }
        let record = try JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(text.utf8))
        guard record.id == id else { throw BackendArrivalAppChats.Failure.ownerVerification }
        let directoryFD = Darwin.open(store.directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw BackendArrivalAppChats.Failure.ownerVerification }
        defer { Darwin.close(directoryFD) }
        guard Darwin.fsync(directoryFD) == 0 else { throw BackendArrivalAppChats.Failure.ownerVerification }
        return record
    }
    private static func save(_ record: WhatsAppAgentRecord, expecting: WhatsAppAgentRecord?,
        store: isolated BackendAppSettingsStore, authority: BackendArrivalW4AI.Authority?,
        originals: CloudBrainAgentsStore? = nil, device: String? = nil) throws {
        guard WhatsAppAgentIDs.valid(record.id) else { throw BackendArrivalAppChats.Failure.invalidRecord }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text: String
        if let existing = store.get()["values"][prefix + record.id].string,
            let decoded = try? JSONDecoder().decode(WhatsAppAgentRecord.self, from: Data(existing.utf8)), decoded == record {
            // Preserve the original representation of an unchanged setting; encoder key order is not an edit.
            text = existing
        } else { text = String(decoding: try encoder.encode(record), as: UTF8.self) }
        guard text.utf16.count <= BackendAppSettingsStore.maxStringLength else { throw WhatsAppProblem("That name is too long.") }
        let captureOriginal: Bool
        if let originals {
            if !store.get()["values"].has(prefix + record.id) {
                captureOriginal = true
            } else if let current = try? original(record.id, store: store, originals: originals),
                current.record.id == record.id {
                captureOriginal = true
            } else {
                // An existing value without a same-account original can belong to another account.
                // Only the retained settings/origins owner can admit it; a local save is no migration proof.
                if authority != nil { throw BackendArrivalB6Unavailable.originalRevision }
                captureOriginal = false
            }
        } else { captureOriginal = false }
        let write = {
            if let expecting {
                guard try diskRead(record.id, store: store) == expecting else { throw BackendArrivalAppChats.Failure.ownerConflict }
            }
            _ = try store.patch(.object([.init(prefix + record.id, .string(text))]))
            guard try diskRead(record.id, store: store) == record else { throw BackendArrivalAppChats.Failure.ownerVerification }
            if captureOriginal, let originals, let device {
                let key = try CloudBrainRecordKey(domain: BackendCloudKindsSettings.domain,
                    entity: BackendCloudKindsSettings.appKind.entity(prefix + record.id))
                // The settings graph's normalized author clock and ancestry create this LOCAL edit.
                // No chat timestamp, path-derived identity or reconstructed imported author is used.
                _ = try originals.capture(key, local: .object([.init("key", .string(prefix + record.id)),
                    .init("value", .string(text))]), table: CloudBrainMergeTables.setting,
                    opId: UUID().uuidString.lowercased(), device: device)
                guard try original(record.id, store: store, originals: originals).record == record else {
                    throw BackendArrivalAppChats.Failure.ownerVerification
                }
            }
        }
        if let authority {
            if let current = CloudArrivalWriteLifetime.current, current !== authority.lifetime {
                throw CancellationError()
            }
            if let keys = BackendArrivalW3Keys.mutationAuthority {
                guard keys.account === authority.lifetime else { throw BackendArrivalAppChats.Failure.ownerConflict }
                // W3 acquires the account ONCE; W4's already-held path adds its own attachment.
                try BackendArrivalW3Keys.withCurrentOwnerMutation {
                    try authority.withAttachmentMutation(under: keys.account) {
                        try CloudArrivalWriteLifetime.$current.withValue(nil, operation: write)
                    }
                }
            } else {
                try authority.withMutation {
                    try CloudArrivalWriteLifetime.$current.withValue(nil, operation: write)
                }
            }
        } else {
            try BackendArrivalW3Keys.withCurrentOwnerMutation(write)
        }
    }
    func arrivalObserve(_ changed: @escaping @Sendable () -> Void) async -> NativeRPCSubscription {
        await store.observeSnapshot { _ in changed() }
    }
    public func observe(_ changed: @escaping @Sendable () -> Void) async {
        await subscription?.cancelAndWait()
        subscription = await arrivalObserve(changed)
    }
}
