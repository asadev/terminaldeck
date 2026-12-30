import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// The service's claim rules with the shared renewal (`/arrival/background/renew-all`): one holder per item, a lapse of
/// 180 seconds from the last renewal, and no new generation for a shared renewal.
private actor S26N6Service {
    private struct Row { let lease: BackendArrivalBackgroundLeaseV2; let since: Int64; var expiresAt: Int64 }
    private let time: ArriveRelBackgroundTime
    private var rows: [String: Row] = [:]
    private var generations: [String: Int64] = [:]
    private var fence: Int64 = 0
    private var cut: Set<String> = []
    private var hanging: Set<String> = []
    /// False = a service from before the shared renewal: it answers 404.
    private var shares: Bool
    private(set) var together = 0, single = 0, releases = 0
    init(time: ArriveRelBackgroundTime, shares: Bool = true) { self.time = time; self.shares = shares }
    func cutOff(_ device: String) { cut.insert(device) }
    func reconnect(_ device: String) { cut.remove(device) }
    func hang(_ device: String, _ on: Bool) { if on { hanging.insert(device) } else { hanging.remove(device) } }
    func takeAway(_ item: String) { rows[item] = nil }
    func expiry(_ item: String) -> Int64? { rows[item]?.expiresAt }

    func renewAll(_ device: String, _ body: CloudValue) async throws -> CloudValue {
        together += 1
        if cut.contains(device) { throw URLError(.notConnectedToInternet) }
        // No answer at all until the caller gives up.
        if hanging.contains(device) { try await time.sleep(100_000_000) }
        let id = body.raw["requestId"].string ?? ""
        guard shares else { throw ArrivalFailure.remote(status: 404, detail: .init(code: "not_found", retryable: false, requestId: id)) }
        let items = try (body.raw["leases"].elements ?? []).map { raw -> NativeRPCValue in
            let lease = try Self.lease(raw)
            let current = renew(lease)
            return .object([.init("itemId", .string(lease.itemId)), .init("generation", .string(String(generations[lease.itemId] ?? 0))),
                .init("current", .bool(current)), .init("expiresAt", current ? .number(Double(rows[lease.itemId]?.expiresAt ?? 0)) : .null)])
        }
        return CloudValue(.object([.init("v", .number(2)), .init("requestId", .string(id)), .init("renewAfterMs", .number(60_000)),
            .init("items", .array(items))]))
    }

    func wire(_ device: String, _ operation: ArrivalBackgroundOperation, _ body: CloudValue) throws -> CloudValue {
        if cut.contains(device) { throw URLError(.notConnectedToInternet) }
        if hanging.contains(device) { throw URLError(.timedOut) }
        let raw = body.raw, id = raw["requestId"].string ?? "", now = time.now
        let lease = operation == .claim ? nil : try Self.lease(raw["lease"])
        let item = lease?.itemId ?? raw["itemId"].string ?? "", generation = generations[item] ?? 0
        guard raw["generation"].string == String(generation) else {
            throw ArrivalFailure.remote(status: 409, detail: .init(code: "generation_changed", retryable: false, requestId: id,
                currentGeneration: try ArrivalCounter(generation)))
        }
        generations[item] = generation + 1
        var fields: [NativeRPCValue.Field] = [.init("v", .number(2)), .init("requestId", .string(id)),
            .init("generation", .string(String(generation + 1)))]
        guard let lease else {
            if let row = rows[item], row.expiresAt > now {
                fields += [.init("acquired", .bool(false)), .init("running", .object([.init("deviceId", .string(row.lease.deviceId)),
                    .init("deviceName", .string("The other Mac")), .init("since", .number(Double(row.since))),
                    .init("expiresAt", .number(Double(row.expiresAt)))]))]
                return CloudValue(.object(fields))
            }
            fence += 1
            let made = BackendArrivalBackgroundLeaseV2(leaseId: UUID().uuidString.lowercased(), itemId: item, deviceId: device,
                requestId: id, definitionHash: raw["definitionHash"].string ?? "", fence: String(fence))
            rows[item] = Row(lease: made, since: now, expiresAt: now + BackendArrivalBackgroundTimingV2.lapseMs)
            let receipt = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(made)).raw
            fields += [.init("acquired", .bool(true)), .init("lease", receipt), .init("since", .number(Double(now))),
                .init("expiresAt", .number(Double(now + BackendArrivalBackgroundTimingV2.lapseMs))),
                .init("renewAfterMs", .number(Double(BackendArrivalBackgroundTimingV2.renewMs)))]
            return CloudValue(.object(fields))
        }
        if operation == .release {
            releases += 1
            let mine = rows[item]?.lease == lease
            if mine { rows[item] = nil }
            fields.append(.init("released", .bool(mine)))
        } else {
            single += 1
            let current = renew(lease)
            fields += [.init("current", .bool(current)), .init("expiresAt", current ? .number(Double(rows[item]?.expiresAt ?? 0)) : .null),
                .init("renewAfterMs", .number(Double(BackendArrivalBackgroundTimingV2.renewMs)))]
        }
        return CloudValue(.object(fields))
    }

    private func renew(_ lease: BackendArrivalBackgroundLeaseV2) -> Bool {
        guard rows[lease.itemId]?.lease == lease, (rows[lease.itemId]?.expiresAt ?? 0) > time.now else { return false }
        rows[lease.itemId]?.expiresAt = time.now + BackendArrivalBackgroundTimingV2.lapseMs
        return true
    }
    private static func lease(_ raw: NativeRPCValue) throws -> BackendArrivalBackgroundLeaseV2 {
        try JSONDecoder().decode(BackendArrivalBackgroundLeaseV2.self, from: CloudWire.canonical(CloudValue(raw)))
    }
}

/// 429ab6821621: every routine and dev process asked the Cloud for itself every 30 seconds.
@Suite("S26 N6: one renewal for every background item of a Mac", .serialized)
struct S26N6SharedRenewalTests {
    private static let macA = "11111111-1111-4111-8111-111111111111", macB = "22222222-2222-4222-8222-222222222222"
    private static func claims(_ device: String, _ service: S26N6Service, _ time: ArriveRelBackgroundTime,
                               shared: Bool = true, notes: SealedNotes? = nil) -> BackendReleasedBackgroundClaims {
        let renewAll: BackendReleasedBackgroundClaims.RenewAll = { body in try await service.renewAll(device, body) }
        return BackendReleasedBackgroundClaims(deviceId: device, makeClient: {
            try BackendArrivalBackgroundAccountClient(deviceId: device, current: {}, wire: { operation, body in
                try await service.wire(device, operation, body)
            })
        }, renewAll: shared ? renewAll : nil, timing: time.timing, log: { notes?.add($0) })
    }
    private static func items(_ count: Int) -> [BackendReleasedBackgroundClaims.Item] {
        (0..<count).map { .init(itemId: "routine-" + String($0), definitionHash: String(repeating: "a", count: 64)) }
    }
    private static func settle() async { for _ in 0..<4 { await BackendRoutinesTestRig.settle() } }

    @Test func eightItemsShareOneRequestAMinuteAndStayHere() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), mac = Self.claims(Self.macA, service, time)
        await mac.want(Self.items(8), group: "routines")
        await Self.settle()
        for _ in 0..<60 { await time.advance(10_000) }
        let together = await service.together, single = await service.single
        #expect((9...11).contains(together), "ten minutes: about ten requests for all eight, not 160")
        #expect(single == 0)
        for item in Self.items(8) {
            let here = await mac.isHere(item.itemId), expiry = await service.expiry(item.itemId) ?? 0
            #expect(here)
            #expect(expiry > time.now)
        }
        // Given back at the end, each with its own release.
        await mac.stop()
        let releases = await service.releases
        #expect(releases == 8)
    }

    @Test func anOlderServiceIsAskedItemByItemAndNothingLapses() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time, shares: false), mac = Self.claims(Self.macA, service, time)
        await mac.want(Self.items(3), group: "routines")
        await Self.settle()
        for _ in 0..<60 {
            await time.advance(10_000)
            for item in Self.items(3) {
                let here = await mac.isHere(item.itemId), expiry = await service.expiry(item.itemId) ?? 0
                #expect(here)
                #expect(expiry > time.now)
            }
        }
        let together = await service.together, single = await service.single
        #expect(together == 1, "the missing route is asked once, not every minute")
        #expect(single >= 3 * 18)
        await mac.stop()
    }

    /// Mac A disappears in the ways a Mac does (offline, or its request hangs); B takes over. Looked at every second:
    /// the item is never here on both.
    @Test(arguments: [false, true]) func neverOnTwoMacsAtOnce(hangs: Bool) async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time)
        let a = Self.claims(Self.macA, service, time)
        // B is an app from before the shared renewal.
        let b = Self.claims(Self.macB, service, time, shared: false)
        let item = Self.items(1)
        await a.want(item, group: "routines"); await Self.settle()
        await b.want(item, group: "routines"); await Self.settle()
        await time.advance(125_000)
        if hangs { await service.hang(Self.macA, true) } else { await service.cutOff(Self.macA) }
        var taken = false
        for _ in 0..<400 where !taken {
            await time.advance(1_000)
            let onA = await a.isHere(item[0].itemId), onB = await b.isHere(item[0].itemId)
            #expect(!(onA && onB))
            taken = onB
        }
        #expect(taken, "B runs it within minutes")
        await b.stop()
        if hangs { await service.hang(Self.macA, false) }
        await a.stop()
    }

    /// The network fails quickly for a while, then a request hangs, and another item of this Mac is switched off while it
    /// hangs. That asked again at once and without a limit, so the item stayed here past its 180 seconds.
    @Test func aDropDuringALateHangNeverKeepsAnItemPastItsLapse() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), mac = Self.claims(Self.macA, service, time)
        await mac.want(Self.items(2), group: "routines")
        await Self.settle()
        let start = time.now
        await service.cutOff(Self.macA)
        for _ in 0..<149 { await time.advance(1_000) }
        await service.reconnect(Self.macA); await service.hang(Self.macA, true)
        for _ in 0..<16 { await time.advance(1_000) }
        #expect(time.now - start == 165_000)
        await mac.want([Self.items(2)[1]], group: "routines")
        await Self.settle()
        for _ in 0..<15 { await time.advance(1_000) }
        #expect(time.now - start == 180_000)
        let zero = await mac.isHere("routine-0"), one = await mac.isHere("routine-1")
        #expect(!zero && !one, "another Mac may take it from now on")
        await service.hang(Self.macA, false)
        await mac.stop()
    }

    /// 25 Dec, 17:58: the Cloud did not answer for two minutes; his routines stopped here and the first ones ran again only
    /// minutes after it answered (one question per lapse of 180 seconds).
    @Test(arguments: [true, false]) func anItemCutOffRunsHereAgainWithin30SecondsOfTheFirstAnswer(shared: Bool) async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), notes = SealedNotes()
        let mac = Self.claims(Self.macA, service, time, shared: shared, notes: notes)
        await mac.want(Self.items(2), group: "routines")
        await Self.settle()
        await service.cutOff(Self.macA)
        // The first claim after the stop fails too, and several after it: every wait is 30 seconds.
        for _ in 0..<400 { await time.advance(1_000) }
        for item in Self.items(2) { #expect(!(await mac.isHere(item.itemId))) }
        await service.reconnect(Self.macA)
        for _ in 0..<31 { await time.advance(1_000) }
        for item in Self.items(2) {
            #expect(await mac.isHere(item.itemId))
            #expect(notes.lines.filter { $0 == "background items: " + item.itemId + " runs here again." }.count == 1)
        }
        await mac.stop()
    }

    /// Both ask every 30 seconds after a cut: the claim still lets only one of them run it.
    @Test func twoMacsThatWereCutOffNeverRunItTogether() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), notesB = SealedNotes()
        let a = Self.claims(Self.macA, service, time), b = Self.claims(Self.macB, service, time, notes: notesB)
        let item = Self.items(1), id = item[0].itemId
        await a.want(item, group: "routines"); await Self.settle()
        await b.want(item, group: "routines"); await Self.settle()
        await service.cutOff(Self.macA); await service.cutOff(Self.macB)
        for _ in 0..<300 { await time.advance(1_000) }
        await service.reconnect(Self.macB); await service.reconnect(Self.macA)
        var ran = false
        for _ in 0..<400 {
            await time.advance(1_000)
            let onA = await a.isHere(id), onB = await b.isHere(id)
            #expect(!(onA && onB))
            ran = ran || onA || onB
        }
        #expect(ran)
        #expect(!notesB.lines.contains { $0.contains("runs here again") }, "it never ran on B before")
        await a.stop(); await b.stop()
    }

    @Test func aClaimThatIsGoneStopsOnlyItsOwnItem() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), mac = Self.claims(Self.macA, service, time)
        let b = Self.claims(Self.macB, service, time, shared: false)
        await mac.want(Self.items(2), group: "routines")
        await Self.settle()
        await service.takeAway("routine-0")
        await b.want([Self.items(1)[0]], group: "routines")
        await Self.settle()
        await time.advance(61_000)
        let zero = await mac.isHere("routine-0"), one = await mac.isHere("routine-1"), onB = await b.isHere("routine-0")
        #expect(!zero && one && onB)
        #expect(mac.states.state("routine-0") == .elsewhere("The other Mac"))
        await mac.stop(); await b.stop()
    }

    @Test func anItemIsDroppedAtOnceWhileTheSharedRequestHangs() async throws {
        let time = ArriveRelBackgroundTime(), service = S26N6Service(time: time), mac = Self.claims(Self.macA, service, time)
        await mac.want(Self.items(2), group: "routines")
        await Self.settle()
        await service.hang(Self.macA, true)
        await time.advance(60_000)
        await service.hang(Self.macA, false)
        // Time stands still here: this returns only because the hanging request is given up at once.
        await mac.want([Self.items(2)[1]], group: "routines")
        await Self.settle()
        let zero = await mac.isHere("routine-0"), one = await mac.isHere("routine-1"), expiry = await service.expiry("routine-1")
        #expect(!zero && one)
        #expect(expiry == time.now + BackendArrivalBackgroundTimingV2.lapseMs, "the other item asked again and was renewed")
        await mac.stop()
    }
}
