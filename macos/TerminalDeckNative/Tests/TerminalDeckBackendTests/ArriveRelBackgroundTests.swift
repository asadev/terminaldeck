import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// A fixture clock for the claim owner: `sleep` waits until the test moves time on.
final class ArriveRelBackgroundTime: @unchecked Sendable {
    private let lock = NSLock()
    private var instant: Int64 = 1_800_000_000_000
    private var sleepers: [UUID: (Int64, CheckedContinuation<Void, Error>)] = [:]
    var now: Int64 { lock.withLock { instant } }
    var timing: BackendArrivalBackgroundTimingV2 {
        .init(now: { [self] in now }, wall: { [self] in now }, sleep: { [self] ms in try await sleep(ms) })
    }
    func sleep(_ ms: Int64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    sleepers[id] = (instant + max(0, ms), c)
                    return false
                }
                if cancelled { c.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let c = lock.withLock { sleepers.removeValue(forKey: id)?.1 }
            c?.resume(throwing: CancellationError())
        }
    }
    func advance(_ ms: Int64) async {
        let target = now + ms
        while true {
            let due: [CheckedContinuation<Void, Error>] = lock.withLock {
                guard let next = sleepers.values.map(\.0).filter({ $0 <= target }).min() else { return [] }
                instant = max(instant, next)
                let ids = sleepers.filter { $0.value.0 <= instant }.map(\.key)
                return ids.compactMap { sleepers.removeValue(forKey: $0)?.1 }
            }
            if due.isEmpty { break }
            for c in due { c.resume() }
            await BackendRoutinesTestRig.settle()
        }
        lock.withLock { instant = target }
        await BackendRoutinesTestRig.settle()
    }
}

/// The claim fixture allows one claim per account item, tracks each item's mutation generation and expires a claim after
/// 180 seconds. A claim reports busy while another device holds it.
actor ArriveRelClaimService {
    private struct Row { let lease: BackendArrivalBackgroundLeaseV2; let since: Int64; var expiresAt: Int64 }
    private let time: ArriveRelBackgroundTime
    private let names: [String: String]
    private var rows: [String: Row] = [:]
    private var generations: [String: Int64] = [:]
    private var fence: Int64 = 0
    private var cut: [String: URLError.Code] = [:]
    private var refusal: (Int, String)?
    private(set) var claims: [String] = []
    init(time: ArriveRelBackgroundTime, names: [String: String]) { self.time = time; self.names = names }
    func cutOff(_ device: String, error: URLError.Code = .notConnectedToInternet) { cut[device] = error }
    func reconnect(_ device: String) { cut[device] = nil }
    func refuse(_ status: Int, _ code: String) { refusal = (status, code) }
    func enableClaims() { refusal = nil }
    func holder(_ item: String) -> String? { rows[item].flatMap { $0.expiresAt > time.now ? $0.lease.deviceId : nil } }

    func wire(_ device: String, _ operation: ArrivalBackgroundOperation, _ body: CloudValue) throws -> CloudValue {
        if let error = cut[device] { throw URLError(error) }
        let raw = body.raw, id = raw["requestId"].string ?? ""
        if let refusal { throw ArrivalFailure.remote(status: refusal.0, detail: .init(code: refusal.1, retryable: false, requestId: id)) }
        let now = time.now
        let item: String
        let lease: BackendArrivalBackgroundLeaseV2?
        switch operation {
        case .claim:
            item = raw["itemId"].string ?? ""; lease = nil
            claims.append(device + " " + item)
        default:
            lease = try JSONDecoder().decode(BackendArrivalBackgroundLeaseV2.self, from: CloudWire.canonical(CloudValue(raw["lease"])))
            item = lease?.itemId ?? ""
        }
        let current = generations[item] ?? 0
        if operation != .isCurrent {
            guard raw["generation"].string == String(current) else {
                throw ArrivalFailure.remote(status: 409, detail: .init(code: "generation_changed", retryable: false, requestId: id,
                    currentGeneration: try ArrivalCounter(current)))
            }
        }
        let next = String(current + 1)
        generations[item] = current + 1
        func object(_ fields: [(String, NativeRPCValue)]) -> CloudValue {
            CloudValue(.object([.init("v", .number(2)), .init("requestId", .string(id)), .init("generation", .string(next))]
                + fields.map { .init($0.0, $0.1) }))
        }
        switch operation {
        case .claim:
            if let row = rows[item], row.expiresAt > now {
                return object([("acquired", .bool(false)), ("running", .object([.init("deviceId", .string(row.lease.deviceId)),
                    .init("deviceName", .string(names[row.lease.deviceId] ?? "Another Mac")), .init("since", .number(Double(row.since))),
                    .init("expiresAt", .number(Double(row.expiresAt)))]))])
            }
            fence += 1
            let made = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(), itemId: item, deviceId: device,
                requestId: id, definitionHash: raw["definitionHash"].string ?? "", fence: String(fence))
            rows[item] = Row(lease: made, since: now, expiresAt: now + BackendArrivalBackgroundTimingV2.lapseMs)
            let receipt = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(made))
            return object([("acquired", .bool(true)), ("lease", receipt.raw), ("since", .number(Double(now))),
                ("expiresAt", .number(Double(now + BackendArrivalBackgroundTimingV2.lapseMs))),
                ("renewAfterMs", .number(Double(BackendArrivalBackgroundTimingV2.renewMs)))])
        case .renew, .isCurrent:
            if var row = rows[item], row.lease == lease, row.expiresAt > now {
                if operation == .renew { row.expiresAt = now + BackendArrivalBackgroundTimingV2.lapseMs; rows[item] = row }
                return object([("current", .bool(true)), ("expiresAt", .number(Double(row.expiresAt))),
                    ("renewAfterMs", .number(Double(BackendArrivalBackgroundTimingV2.renewMs)))])
            }
            return object([("current", .bool(false)), ("expiresAt", .null), ("renewAfterMs", .number(Double(BackendArrivalBackgroundTimingV2.renewMs)))])
        case .release:
            let mine = rows[item]?.lease == lease
            if mine { rows[item] = nil }
            return object([("released", .bool(mine))])
        }
    }
}

final class ArriveRelLines: @unchecked Sendable {
    private let lock = NSLock(); private var values: [String] = []
    func add(_ line: String) { lock.withLock { values.append(line) } }
    var all: [String] { lock.withLock { values } }
}

/// Sign in and everything comes (27 Nov), the released Cloud path only: Mac A has a routine and a dev process; a clean
/// Mac B signs in; B's disk then has both definitions (rows I28 and I29 on the Cloud folder's owner); while A holds the
/// one account-wide claim B lists them and starts nothing; once A is gone and its claim has lapsed, B claims and starts
/// them. The claim is the service's `/arrival/background/claim`, spoken by the real signed client
/// (`BackendArrivalBackgroundAccountClient`) to a fixture of the service. Scratch stores only, fixture clocks only.
@Suite("Arrive on the released path — routines and dev processes come and run on one Mac", .serialized)
struct ArriveRelBackgroundTests {
    static func owner(_ kind: CloudFileKind, device: String, folder: URL, state: URL, f: CloudFolderFixture) async throws -> BackendCloudFolder {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let clock = f.clock
        let owner = try BackendCloudFolder(deviceId: device, folder: folder, stateRoot: state, kind: kind,
            everyMacUnderstands: { true }, freeDisk: { 500_000_000_000 }, now: { clock.ms })
        await owner.setDeleteRuleAnnounced { _ in false }
        try await owner.markCloudRead()
        return owner
    }
    static func claims(_ device: String, service: ArriveRelClaimService, time: ArriveRelBackgroundTime,
                       lines: ArriveRelLines, claimSupportFile: URL? = nil) -> BackendReleasedBackgroundClaims {
        BackendReleasedBackgroundClaims(deviceId: device, makeClient: {
            try BackendArrivalBackgroundAccountClient(deviceId: device, current: {}, wire: { operation, body in
                try await service.wire(device, operation, body)
            })
        }, timing: time.timing, claimSupportFile: claimSupportFile, log: { lines.add($0) })
    }
    actor Starts { var folders: [String] = []; func add(_ folder: String) { folders.append(folder) } }

    @Test func aRoutineAndADevProcessArriveAndRunOnOneMacAtATime() async throws {
        let f = try CloudFolderFixture(); defer { f.close() }
        let rigA = try await BackendRoutinesTestRig.make(), rigB = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let service = ArriveRelClaimService(time: time, names: [f.deviceA: "Mac mini", f.deviceB: "MacBook"])
        let projectId = "project-" + UUID().uuidString.lowercased()
        let projectB = f.base.appendingPathComponent("b/home/Shop", isDirectory: true).path

        // Mac A: one routine (the routines folder also holds a stray note, which never travels) and one dev process
        // (written when he started the project's dev server there).
        try rigA.write("nightly")
        try Data("not a routine".utf8).write(to: rigA.store.directory.appendingPathComponent("notes.txt"))
        let devFolderA = f.base.appendingPathComponent("a/data/dev-processes", isDirectory: true)
        let devFolderB = f.base.appendingPathComponent("b/data/dev-processes", isDirectory: true)
        let claimsA = Self.claims(f.deviceA, service: service, time: time, lines: lines)
        let startsA = Starts(), startsB = Starts()
        let devA = BackendReleasedDevProcesses(folder: devFolderA, deviceId: f.deviceA, claims: claimsA,
            projectFolder: { _ in "/Users/a/Shop" }, start: { path in await startsA.add(path); return .object([.init("status", .string("starting"))]) },
            log: { lines.add($0) })
        await devA.noteStartedByHand(projectId: projectId, name: "Shop")
        await rigA.engine.setClaimGate(BackendReleasedRoutinesGate(claims: claimsA))
        await claimsA.onChange { id, here in if id.hasPrefix("routine-") { await rigA.engine.reload() } else { await devA.claimed(id, here: here) } }
        await rigA.engine.reload(); await devA.refresh()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let routineItem = CloudRoutinesRules.itemId("nightly")
        let devItem = CloudDevProcessRules.itemId(projectKey: CloudProjectFoldersRules.key(projectId: projectId))
        let aHoldsRoutine = await claimsA.isHere(routineItem), aHoldsDev = await claimsA.isHere(devItem)
        #expect(aHoldsRoutine && aHoldsDev, "A holds both claims")
        let ranOnA = await rigA.engine.runNow("nightly")
        #expect(ranOnA.started, "A runs its routine as before")
        let startedOnA = await startsA.folders
        #expect(startedOnA.isEmpty, "A started its dev server by hand; nothing starts it twice there")

        // Mac B is clean, then signs in: the routine and dev process files travel (rows I28 and I29).
        let routineFile = rigB.store.directory.appendingPathComponent("nightly.md")
        #expect(!FileManager.default.fileExists(atPath: routineFile.path))
        let routinesA = try await Self.owner(.routines, device: f.deviceA, folder: rigA.store.directory, state: f.base.appendingPathComponent("a/state/routines"), f: f)
        let routinesB = try await Self.owner(.routines, device: f.deviceB, folder: rigB.store.directory, state: f.base.appendingPathComponent("b/state/routines"), f: f)
        let devFilesA = try await Self.owner(.devProcesses, device: f.deviceA, folder: devFolderA, state: f.base.appendingPathComponent("a/state/dev"), f: f)
        let devFilesB = try await Self.owner(.devProcesses, device: f.deviceB, folder: devFolderB, state: f.base.appendingPathComponent("b/state/dev"), f: f)
        try await f.settle(routinesA); try await f.settle(devFilesA)
        var routineCursor: String?, devCursor: String?
        let sentRoutines = try await f.send(routinesA, device: f.deviceA, to: routinesB, cursor: &routineCursor)
        let sentDev = try await f.send(devFilesA, device: f.deviceA, to: devFilesB, cursor: &devCursor)
        #expect(sentRoutines.allSatisfy { $0.domain == "routines" } && sentDev.allSatisfy { $0.domain == "dev-processes" })
        try await routinesB.look(); try await devFilesB.look()

        // B's disk has both definitions, byte for byte; the stray note stayed on A.
        #expect(try Data(contentsOf: routineFile) == Data(contentsOf: rigA.store.directory.appendingPathComponent("nightly.md")))
        #expect(!FileManager.default.fileExists(atPath: rigB.store.directory.appendingPathComponent("notes.txt").path))
        let devName = CloudDevProcessRules.fileName(projectId: projectId)
        let arrived = try #require(CloudDevProcessRules.read(try Data(contentsOf: devFolderB.appendingPathComponent(devName))))
        #expect(arrived.projectId == projectId && arrived.name == "Shop" && arrived.device == f.deviceA)

        // While A holds the claims, B lists them and starts nothing.
        let claimsB = Self.claims(f.deviceB, service: service, time: time, lines: lines)
        let devB = BackendReleasedDevProcesses(folder: devFolderB, deviceId: f.deviceB, claims: claimsB,
            projectFolder: { $0 == projectId ? projectB : nil }, start: { path in await startsB.add(path); return .object([.init("status", .string("starting"))]) },
            log: { lines.add($0) })
        await rigB.engine.setClaimGate(BackendReleasedRoutinesGate(claims: claimsB))
        await claimsB.onChange { id, here in if id.hasPrefix("routine-") { await rigB.engine.reload() } else { await devB.claimed(id, here: here) } }
        await rigB.engine.reload(); await devB.refresh()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let listedOnB = await rigB.engine.list().map(\.id)
        #expect(listedOnB == ["nightly"], "listed on B")
        let refusedOnB = await rigB.engine.runNow("nightly")
        #expect(!refusedOnB.started && (refusedOnB.reason ?? "").contains("Runs on Mac mini"))
        let startedEarly = await startsB.folders, bHoldsDevEarly = await claimsB.isHere(devItem)
        #expect(startedEarly.isEmpty && !bHoldsDevEarly)
        // A keeps renewing: minutes later B still does not run them.
        await time.advance(5 * 60_000)
        let holdersLater = (await service.holder(routineItem), await service.holder(devItem))
        #expect(holdersLater.0 == f.deviceA && holdersLater.1 == f.deviceA)
        let refusedLater = await rigB.engine.runNow("nightly"), startedLater = await startsB.folders
        #expect(!refusedLater.started && startedLater.isEmpty)

        // A is gone (no more renewals). After its claim lapses, B claims and starts both.
        await service.cutOff(f.deviceA)
        await time.advance(BackendArrivalBackgroundTimingV2.lapseMs + 60_000)
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let holdersAfter = (await service.holder(routineItem), await service.holder(devItem))
        #expect(holdersAfter.0 == f.deviceB && holdersAfter.1 == f.deviceB)
        let bHoldsRoutine = await claimsB.isHere(routineItem), bHoldsDev = await claimsB.isHere(devItem)
        #expect(bHoldsRoutine && bHoldsDev)
        let ranOnB = await rigB.engine.runNow("nightly")
        #expect(ranOnB.started, "B runs the routine now")
        let startedOnB = await startsB.folders
        #expect(startedOnB == [projectB], "B starts the dev server in ITS folder of the project")
        // ... and A, which can no longer renew, has stopped holding them.
        let aStillRoutine = await claimsA.isHere(routineItem), aStillDev = await claimsA.isHere(devItem)
        #expect(!aStillRoutine && !aStillDev)

        await claimsA.stop(); await claimsB.stop()
        await rigA.clean(); await rigB.clean()
    }

    /// When the claim endpoint is unavailable or the account lacks access, the routine runs locally and logs the reason once.
    @Test(arguments: [(404, "not_found"), (403, "storage_not_entitled")])
    func aServiceWithoutClaimSupportLetsTheRoutineRunHere(_ status: Int, _ code: String) async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [:])
        await service.refuse(status, code)
        let claims = Self.claims(device, service: service, time: time, lines: lines)
        try rig.write("nightly")
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: claims))
        await claims.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let listed = await rig.engine.list().map(\.id)
        #expect(listed == ["nightly"])
        let result = await rig.engine.runNow("nightly")
        #expect(result.started, "it runs here as today")
        let named = lines.all.filter { $0.contains("routine-nightly can run here on request") && $0.contains(code) }
        #expect(named.count == 1)
        // The run reaches the runner asynchronously; under a full parallel run it is read only after it settles.
        await BackendRoutinesTestRig.settle()
        let calls = await rig.runner.calls
        #expect(calls.count == 1, "runner calls: \(calls.count)")
        await claims.stop(); await rig.clean()
    }

    @Test(arguments: [false, true])
    func unchangedRoutineRechecksUnsupportedClaimsOnReconnectOrAfterFifteenMinutes(_ reconnect: Bool) async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [peer: "Mac mini"])
        await service.refuse(404, "not_found")
        let local = Self.claims(device, service: service, time: time, lines: lines)
        let remote = Self.claims(peer, service: service, time: time, lines: lines)
        try rig.write("nightly")
        let routine = CloudRoutinesRules.itemId("nightly")
        let bytes = try Data(contentsOf: rig.store.directory.appendingPathComponent("nightly.md"))
        let hash = BackendCloudBrainMemoryHash.bytes(bytes)

        await local.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: local))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let compatible = await rig.engine.runNow("nightly")
        #expect(compatible.started)

        await service.enableClaims()
        await remote.want([.init(itemId: routine, definitionHash: hash)], group: "routines")
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let holder = await service.holder(routine)
        #expect(holder == peer)
        let delay: Int64 = 15 * 60_000
        await time.advance(reconnect ? 1_000 : delay - 1)
        let before = await service.claims
        #expect(!before.contains(device + " " + routine))

        // No file edit or engine reload prompts the next claim.
        if reconnect { await local.recheckWaitingRoutines() }
        else { await time.advance(1) }
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(local.states.state(routine) == .elsewhere("Mac mini"))
        let refused = await rig.engine.runNow("nightly")
        #expect(!refused.started)
        let calls = await rig.runner.calls
        #expect(calls.count == 1)
        await local.stop(); await remote.stop(); await rig.clean()
    }

    @Test func legacyRoutineStaysBlockedWhenAnotherMacTakesTheFirstClaim() async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [peer: "Mac mini"])
        await service.refuse(404, "not_found")
        let local = Self.claims(device, service: service, time: time, lines: lines)
        let remote = Self.claims(peer, service: service, time: time, lines: lines)
        try rig.write("nightly", when: "schedule every 5m")
        let routine = CloudRoutinesRules.itemId("nightly")
        let hash = BackendCloudBrainMemoryHash.bytes(try Data(contentsOf: rig.store.directory.appendingPathComponent("nightly.md")))
        await local.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: local))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        guard case .local = local.states.state(routine) else { Issue.record("Expected legacy compatibility before cutover"); return }
        await rig.clock.advance(5 * 60_000)
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect((await rig.runner.calls).isEmpty)
        #expect(await rig.engine.get("nightly")?.reason == "Waiting for this Mac to hold the Cloud claim before running automatically.")

        await service.enableClaims()
        await remote.want([.init(itemId: routine, definitionHash: hash)], group: "routines")
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(await service.holder(routine) == peer)
        await rig.clock.advance(5 * 60_000)
        #expect((await service.claims).allSatisfy { !$0.hasPrefix(device + " ") })
        #expect((await rig.runner.calls).isEmpty)
        // The routine's clock is already past the trigger; wake the separate claim loop explicitly.
        await local.recheckWaitingRoutines()
        for _ in 0..<30 where local.states.state(routine) != .elsewhere("Mac mini") {
            await BackendRoutinesTestRig.settle()
        }
        #expect(local.states.state(routine) == .elsewhere("Mac mini"))
        #expect((await rig.runner.calls).isEmpty)
        await local.stop(); await remote.stop(); await rig.clean()
    }

    @Test func unsupportedClaimsKeepReplayCursorsUntilTheMacOwnsTheRoutine() async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [:])
        await service.refuse(404, "not_found")
        let local = Self.claims(device, service: service, time: time, lines: lines)
        try rig.write("catchup", when: "schedule every 5m", extra: "catch-up: replay\nmax-catch-up: 2")
        let item = CloudRoutinesRules.itemId("catchup")
        await local.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: local))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let waiting = try #require(await rig.engine.get("catchup"))
        #expect(waiting.state == "unarmed")
        let row = ROUTINESRoutine.list(.parse("[\(waiting.wire.compact)]"), projects: []).first
        #expect(row?.description == "Waiting for this Mac to hold the Cloud claim before running automatically.")
        let cursor = rig.runtime.get("catchup").scheduleCursors
        #expect(!cursor.isEmpty)
        await rig.clock.advance(20 * 60_000)
        #expect((await rig.runner.calls).isEmpty)
        #expect(rig.runtime.get("catchup").scheduleCursors == cursor)
        await service.enableClaims()
        await local.recheckWaitingRoutines()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(local.states.state(item) == .here)
        await rig.clock.advance(0)
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect((await rig.runner.calls).count == 2)
        await local.stop(); await rig.clean()
    }

    private func setUpMorningRoutine(_ rig: BackendRoutinesTestRig, claims: BackendReleasedBackgroundClaims) async throws -> Double {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let day = Date(timeIntervalSince1970: rig.clock.now / 1_000)
        let due = try #require(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day)).timeIntervalSince1970 * 1_000
        rig.clock.jump(due - 5 * 60_000 - rig.clock.now)
        try rig.write("morning", when: "schedule 09:00", extra: "catch-up: replay")
        try await rig.engine.start()
        _ = try await BackendReleasedBackgroundWiring.wire(claims: claims, routines: rig.engine, routineFiles: {}, dev: { nil })
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(await rig.engine.get("morning")?.nextDueAt == due)
        return due
    }

    @Test func takeoverAfterClaimTimeoutsSkipsTheOccurrenceAlreadyRunByThePeer() async throws {
        let rigA = try await BackendRoutinesTestRig.make(), rigB = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [a: "Mac mini"])
        let claimsA = Self.claims(a, service: service, time: time, lines: lines)
        let claimsB = Self.claims(b, service: service, time: time, lines: lines)
        let item = CloudRoutinesRules.itemId("morning")
        await service.cutOff(b, error: .timedOut)
        let due = try await setUpMorningRoutine(rigA, claims: claimsA)
        #expect(try await setUpMorningRoutine(rigB, claims: claimsB) == due)
        #expect(await service.holder(item) == a)
        #expect(claimsB.states.state(item) == .asking)
        #expect(lines.all.contains { $0.contains("routine-morning waits for a claim") && $0.contains("-1001") })

        await time.advance(5 * 60_000)
        await rigA.clock.advance(5 * 60_000)
        await rigB.clock.advance(5 * 60_000)
        #expect((await rigA.runner.calls).map(\.cause) == [.schedule(dueAt: due, missed: 0)])
        await service.cutOff(a)

        await rigB.clock.advance(10 * 60_000)
        await time.advance(10 * 60_000)
        #expect(await service.holder(item) == nil)
        #expect(!rigB.runtime.get("morning").schedulesCoveredByPeer)
        #expect(await rigB.engine.get("morning")?.nextDueAt == due)
        await service.reconnect(b)
        await claimsB.recheckWaitingRoutines()
        for _ in 0..<30 where claimsB.states.state(item) != .here { await BackendRoutinesTestRig.settle() }
        await BackendRoutinesTestRig.settle()
        #expect(await service.holder(item) == b)
        await rigB.clock.advance(0)
        #expect((await rigB.runner.calls).isEmpty, "B never observed busy and must still skip A's 09:00 occurrence")
        let next = try #require(await rigB.engine.get("morning")?.nextDueAt)
        #expect(next > rigB.clock.now)
        await rigB.clock.advance(next - rigB.clock.now)
        #expect((await rigB.runner.calls).map(\.cause) == [.schedule(dueAt: next, missed: 0)])
        await claimsA.stop()
        await claimsB.stop()
        await rigA.clean()
        await rigB.clean()
    }

    @Test func unrelatedSyncChoiceKeepsRoutinesGatedDuringCloudReconfiguration() async throws {
        let rigA = try await BackendRoutinesTestRig.make(), rigB = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [a: "Mac mini"])
        let claimsA = Self.claims(a, service: service, time: time, lines: lines)
        let claimsB = Self.claims(b, service: service, time: time, lines: lines)
        let item = CloudRoutinesRules.itemId("morning")
        let due = try await setUpMorningRoutine(rigA, claims: claimsA)
        #expect(try await setUpMorningRoutine(rigB, claims: claimsB) == due)
        #expect(claimsB.states.state(item) == .elsewhere("Mac mini"))

        await time.advance(5 * 60_000)
        await rigA.clock.advance(5 * 60_000)
        #expect((await rigA.runner.calls).map(\.cause) == [.schedule(dueAt: due, missed: 0)])
        await time.advance(5 * 60_000)
        await rigB.clock.advance(10 * 60_000)
        #expect(rigB.runtime.get("morning").schedulesCoveredByPeer)
        #expect(await rigB.engine.get("morning")?.nextDueAt == due)

        // An unrelated Keep in sync switch pauses the Cloud owners before setting them up again.
        await BackendReleasedBackgroundWiring.stop(claims: claimsB, routines: rigB.engine, keepRoutinesGated: true)
        await rigB.clock.advance(0)
        #expect((await rigB.runner.calls).isEmpty, "The old 09:00 deadline must stay blocked during teardown")
        #expect(await service.holder(item) == a)

        let failed = Self.claims(b, service: service, time: time, lines: lines)
        await #expect(throws: SetupFailed.self) {
            _ = try await BackendReleasedBackgroundWiring.wire(claims: failed, routines: rigB.engine, routineFiles: {}, dev: {
                throw SetupFailed()
            })
        }
        await rigB.clock.advance(0)
        #expect((await rigB.runner.calls).isEmpty, "A failed Cloud setup must leave scheduled starts blocked")

        let restarted = Self.claims(b, service: service, time: time, lines: lines)
        _ = try await BackendReleasedBackgroundWiring.wire(claims: restarted, routines: rigB.engine, routineFiles: {
            await rigB.clock.advance(0)
            #expect((await rigB.runner.calls).isEmpty)
        }, dev: { nil })
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(restarted.states.state(item) == .elsewhere("Mac mini"))

        // Deliberately going local advances the peer-covered deadline before arming a local timer.
        await BackendReleasedBackgroundWiring.stop(claims: restarted, routines: rigB.engine, keepRoutinesGated: false)
        await rigB.clock.advance(0)
        #expect((await rigB.runner.calls).isEmpty)
        #expect((await rigB.engine.get("morning")?.nextDueAt ?? 0) > rigB.clock.now)
        await claimsA.stop()
        await rigA.clean()
        await rigB.clean()
    }

    @Test(arguments: [false, true], [false, true])
    func takeoverSkipsSchedulesCoveredByThePeer(replay: Bool, beforeDue: Bool) async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [peer: "Mac mini"])
        let local = Self.claims(device, service: service, time: time, lines: lines)
        let remote = Self.claims(peer, service: service, time: time, lines: lines)
        try rig.write("takeover", when: "schedule every 5m", extra: replay ? "catch-up: replay" : "")
        let item = CloudRoutinesRules.itemId("takeover")
        let definition = try Data(contentsOf: rig.store.directory.appendingPathComponent("takeover.md"))
        let hash = BackendCloudBrainMemoryHash.bytes(definition)
        await remote.want([.init(itemId: item, definitionHash: hash)], group: "routines")
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        await local.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: local))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(local.states.state(item) == .elsewhere("Mac mini"))
        let reopened = BackendRoutinesRuntimeState(file: rig.runtime.fileURL, now: { rig.clock.now }, debounceMs: 0)
        #expect(reopened.get("takeover").schedulesCoveredByPeer)
        let due = try #require(await rig.engine.get("takeover")?.nextDueAt)
        await rig.clock.advance(beforeDue ? 3 * 60_000 : 5 * 60_000 + 1_000)
        #expect((await rig.runner.calls).isEmpty)

        await remote.stop()
        await time.advance(BackendArrivalBackgroundTimingV2.lapseMs + 1_000)
        await local.recheckWaitingRoutines()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(local.states.state(item) == .here)
        await rig.clock.advance(0)
        #expect((await rig.runner.calls).isEmpty)
        #expect(!rig.runtime.get("takeover").schedulesCoveredByPeer)
        let next = try #require(await rig.engine.get("takeover")?.nextDueAt)
        #expect(next == (beforeDue ? due : due + 5 * 60_000))
        await rig.clock.advance(max(0, next - rig.clock.now))
        #expect((await rig.runner.calls).count == 1)
        await local.stop(); await rig.clean()
    }

    @Test func routineWithRunHistoryWaitsAfterBusyThenTimeoutWhilePeerRenews() async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [peer: "Mac mini"])
        let local = Self.claims(device, service: service, time: time, lines: lines)
        let remote = Self.claims(peer, service: service, time: time, lines: lines)
        try rig.write("nightly")
        let routine = CloudRoutinesRules.itemId("nightly")
        let bytes = try Data(contentsOf: rig.store.directory.appendingPathComponent("nightly.md"))
        let hash = BackendCloudBrainMemoryHash.bytes(bytes)
        let earlier = rig.clock.now - 600_000
        rig.runtime.update("nightly", change: { $0.runs = [earlier] }, immediate: true)

        await remote.want([.init(itemId: routine, definitionHash: hash)], group: "routines")
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        await local.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: local))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(local.states.state(routine) == .elsewhere("Mac mini"))

        await service.cutOff(device, error: .timedOut)
        // The contender checks again after the original expiry while the peer renews.
        await time.advance(BackendArrivalBackgroundTimingV2.lapseMs + 1_000)
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let holder = await service.holder(routine)
        #expect(holder == peer)
        #expect(local.states.state(routine) == .asking)
        let result = await rig.engine.runNow("nightly")
        #expect(!result.started)
        let calls = await rig.runner.calls
        #expect(calls.isEmpty)
        await local.stop(); await remote.stop(); await rig.clean()
    }

    @Test func routineWaitsAfterAnAccountThatHadClaimsReturnsUnsupportedOnRestart() async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [:])
        let marker = rig.directory.appendingPathComponent("background-claims-supported")
        let first = Self.claims(device, service: service, time: time, lines: lines, claimSupportFile: marker)
        try rig.write("nightly")
        let routine = CloudRoutinesRules.itemId("nightly")

        await first.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: first))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(first.states.state(routine) == .here)
        await first.stop()

        await service.refuse(404, "not_found")
        let reopened = Self.claims(device, service: service, time: time, lines: lines, claimSupportFile: marker)
        await reopened.onChange { _, _ in await rig.engine.reload() }
        await rig.engine.setClaimGate(BackendReleasedRoutinesGate(claims: reopened))
        await rig.engine.reload()
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        #expect(reopened.states.state(routine) == .asking)
        let result = await rig.engine.runNow("nightly")
        #expect(!result.started)
        await reopened.stop(); await rig.clean()
    }

    struct SetupFailed: Error {}

    /// Review 7D, M1 and S2, through the wiring the Cloud setup itself calls (`BackendReleasedBackgroundWiring.wire`,
    /// from `NativeCloudBrainRegistration.Running.enableBackground`), in its production order: the engine is already
    /// running, the service's V2 is off (404, answered at once), and the dev-process folder takes a while to set up.
    /// The routine runs on this Mac right after setup, with no edit and no hand reload. A first setup that fails takes
    /// the gate off again (the routine keeps running as before, not "Checking which of your Macs runs it."), and the
    /// retry succeeds.
    @Test func withTheServiceV2OffRoutinesRunHereRightAfterSetupAndAFailedSetupIsRetried() async throws {
        let rig = try await BackendRoutinesTestRig.make()
        let time = ArriveRelBackgroundTime(), lines = ArriveRelLines()
        let device = UUID().uuidString.lowercased()
        let service = ArriveRelClaimService(time: time, names: [:])
        await service.refuse(404, "not_found")
        try rig.write("nightly")
        try await rig.engine.start()
        let devFolder = rig.directory.appendingPathComponent("dev-processes", isDirectory: true)

        // S2: the first setup fails while making the dev-process folder, the network down at that moment (so no claim
        // can be asked either).
        let offline = UUID().uuidString.lowercased()
        await service.cutOff(offline)
        let first = Self.claims(offline, service: service, time: time, lines: lines)
        await #expect(throws: SetupFailed.self) {
            _ = try await BackendReleasedBackgroundWiring.wire(claims: first, routines: rig.engine, routineFiles: {}, dev: {
                for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
                throw SetupFailed()
            })
        }
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let afterFailure = await rig.engine.runNow("nightly")
        #expect(afterFailure.started, "after a failed setup the routine still runs here: \(afterFailure.reason ?? "")")

        // The retry, with the dev-process folder slow to set up: the "run here" answer comes back meanwhile.
        let claims = Self.claims(device, service: service, time: time, lines: lines)
        let dev = try await BackendReleasedBackgroundWiring.wire(claims: claims, routines: rig.engine, routineFiles: {}, dev: {
            for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
            return BackendReleasedDevProcesses(folder: devFolder, deviceId: device, claims: claims, projectFolder: { _ in nil },
                start: { _ in .object([]) }, log: { lines.add($0) })
        })
        #expect(dev != nil)
        for _ in 0..<4 { await BackendRoutinesTestRig.settle() }
        let result = await rig.engine.runNow("nightly")
        #expect(result.started, "it runs here as today, right after setup: \(result.reason ?? "")")
        await dev?.stop(); await claims.stop(); await rig.clean()
    }

    @Test func onlyRoutineAndDevProcessFilesTravel() {
        #expect(CloudRoutinesRules.refusal("nightly.md") == nil)
        let key = CloudProjectFoldersRules.key(projectId: "p-1")
        #expect(CloudDevProcessRules.refusal(key + ".json") == nil)
        for refused in ["notes.txt", "Nightly.md", "sub/nightly.md", ".nightly.md", "nightly.md.part", "-x.md"] {
            #expect(CloudRoutinesRules.refusal(refused) != nil, "\(refused)")
        }
        for refused in ["p123.json", key + ".txt", "x/" + key + ".json", key] {
            #expect(CloudDevProcessRules.refusal(refused) != nil, "\(refused)")
        }
        #expect(CloudFileKind.routines.domain == "routines" && CloudFileKind.devProcesses.domain == "dev-processes")
        #expect(CloudSyncKind.agents.rows == ["I10", "I28"] && CloudSyncKind.projects.rows == ["I11", "I29"])
    }
}
