import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Lane n4 (25 Dec): the list of saved passwords for the phones that never got through. Fixtures only: made-up values and
/// a fake service.
@Suite("n4: a list for the phones the service has no room for comes to its end")
@MainActor
struct S26N4PhoneListTests {
    private func keys(_ count: Int) -> [CloudSecretRecord] {
        (0..<count).map { CloudSecretRecord(sourceId: "api", recordId: "fixture-" + String($0), domain: CloudSecretsDomain.apiKey.rawValue,
            payload: .init(CloudSecretsEverywhereTests.apiValue("Fixture " + String($0), key: "fixture-key-" + String($0)))) }
    }
    private func shelf(_ service: S26N4Shelf) throws -> (round: BackendCloudShelfSealedRound, feed: SealedMaterialBox, notes: SealedNotes, clock: SealedClock) {
        let sealer = try CloudSecretsShelfSealer.make(root: Data(repeating: 3, count: 32), sub: CloudSecretsFixtureServer.sub, epoch: 1)
        let feed = SealedMaterialBox(), notes = SealedNotes(), clock = SealedClock()
        let putter = BackendCloudShelfSealedPutter(send: { try await service.handle($0, $1, $2) }, file: nil, rest: { _ in }, note: { _ in })
        return (BackendCloudShelfSealedRound(putter: putter, material: { feed.material(sealer) }, note: { notes.add($0) }, clock: { clock.now }), feed, notes, clock)
    }

    /// 25 Dec: a phone could show only a key file's path and size, and thousands of them filled the list.
    @Test func keyFilesAreNotInThePhonesListAndNeverHoldItBack() async throws {
        var records = try (0..<2_100).map { n in
            try BackendCloudSecretsRecords.record("key-files", "fixture-file-" + String(n), .project, BackendCloudLooseKeyFiles.File(
                path: try PortablePath(anchor: .home, segments: ["fixture", "key-" + String(n) + ".pem"]),
                sha256: String(repeating: "a", count: 64), bytes: Int64(n + 1), count: 1, mode: 384, ssh: nil))
        }
        records.append(try BackendCloudSecretsRecords.record("servers", "fixture-server", .server,
            BackendCloudSecretsServerValue(credential: .password("fixture-server-password"))))
        records.append(try BackendCloudSecretsRecords.record("whatsapp", "wa-fixture", .whatsapp,
            WhatsAppKeyValue(key: "fixture-whatsapp-key", name: "Fixture agent")))
        let items = try #require(BackendCloudShelfSealed.items(records, projectNames: [:])[.savedPasswords])
        #expect(items.compactMap { $0.password?.purpose }.sorted() == ["Server", "WhatsApp key"])
        // Key files that cannot be read now say nothing about this list: it goes up, and nothing is carried or retried.
        let service = S26N4Shelf(room: 100)
        let (round, feed, notes, _) = try shelf(service)
        feed.set(records: records, failed: ["key-files": "could not be read"])
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(notes.lines.last == "cloud shelf: sealed: saved passwords: put 2; secret files: put 0")
        #expect(await round.retryAt == nil)
    }

    /// His Mac's log, 24 and 25 Dec: 183 rounds, "144 sent, 1852 left", and the sum never fell. A service without room
    /// takes nothing and says so in its answer; the Mac counted the pieces as sent and began again every 4 minutes.
    @Test func aFullRoomIsFreedByTheListOfWhatIsThereAndTheRestFollows() async throws {
        let service = S26N4Shelf(room: 12)
        let (round, feed, notes, clock) = try shelf(service)
        await service.fill(9)                                                        // left over from lists never put
        feed.set(records: keys(8), failed: [:])
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(notes.lines.last == "cloud shelf: sealed: saved passwords: put 3, 5 follow (not taken: shelf_full); secret files: put 0")
        #expect(await service.stored.count == 3)                                     // the left-over pieces are gone, by the service's own rule
        clock.now += BackendCloudShelf.settleMs
        #expect(await round.retryDue())
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["1"])
        #expect(notes.lines.last?.contains("saved passwords: put 8") == true)
        #expect(await service.named.count == 8)
        // And then it is quiet: nothing is sent again.
        let sent = await service.offered
        #expect(sent <= 12)
        clock.now += 600_000
        _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["2"])
        #expect(notes.lines.last?.contains("saved passwords: unchanged") == true)
        #expect(await service.offered == sent)
        #expect(await round.retryAt == nil)
    }

    /// Every piece refused for another reason than room: no empty list replaces the one his phones have.
    @Test func whenNothingIsTakenTheListOnHisPhonesStays() async throws {
        let service = S26N4Shelf(room: 100)
        let (round, feed, notes, clock) = try shelf(service)
        feed.set(records: keys(3), failed: [:])
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(await service.named.count == 3)
        await service.refuseEverything()
        feed.set(records: (10..<14).map { CloudSecretRecord(sourceId: "api", recordId: "fixture-" + String($0), domain: CloudSecretsDomain.apiKey.rawValue,
            payload: .init(CloudSecretsEverywhereTests.apiValue("Fixture " + String($0), key: "fixture-key-" + String($0)))) }, failed: [:])
        clock.now += 600_000
        _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["2"])
        clock.now += BackendCloudShelf.settleMs
        _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["2"])
        #expect(notes.lines.last?.contains("saved passwords: not taken, the list on your phones stays (not taken: bad_piece)") == true)
        #expect(await service.named.count == 3)
    }

    @Test func anEntryTheServiceNeverTakesIsLeftOutAndNotSentAgainAllDay() async throws {
        let service = S26N4Shelf(room: 100)
        let (round, feed, notes, clock) = try shelf(service)
        await service.refuseFirstPieceAlways()
        feed.set(records: keys(6), failed: [:])
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(notes.lines.last?.contains("saved passwords: put 5, 1 left out") == true)
        let sent = await service.offered
        for turn in 2..<6 {
            clock.now += 600_000
            _ = await round.run(throughSeq: "1", from: nil, atLaunch: false, signal: [String(turn)])
        }
        #expect(await service.offered == sent)
        #expect(await service.named.count == 5)
        // A changed list is tried: the entry that goes is on his phones.
        feed.set(records: keys(7), failed: [:])
        clock.now += 600_000
        _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["a"])
        clock.now += BackendCloudShelf.settleMs
        _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: ["a"])
        #expect(await service.named.count == 6)
    }
}

/// The service's sealed shelf with its room: a piece that does not fit is refused INSIDE a 200 answer (`refused`), and a
/// put list lets go of every piece it does not name (the service `pieces`, `commit`).
actor S26N4Shelf {
    private let room: Int
    private(set) var stored: Set<String> = []
    private(set) var named: Set<String> = []
    /// Pieces offered so far, taken or not.
    private(set) var offered = 0
    private var refusesFirst = false, never: String?, refusesAll = false
    init(room: Int) { self.room = room }
    func fill(_ count: Int) { for n in 0..<count { stored.insert("left-over-" + String(n)) } }
    func refuseFirstPieceAlways() { refusesFirst = true }
    func refuseEverything() { refusesAll = true }
    func handle(_ method: String, _ path: String, _ body: Data) throws -> (status: Int, data: Data) {
        let raw = try NativeRPCValue.parseJSON(body)
        let passwords = raw["kind"].string == CloudSecretsShelfSeal.Kind.savedPasswords.rawValue
        switch path {
        case "/shelf/sealed/missing":
            let ids = (raw["pieceIds"].elements ?? []).compactMap(\.string)
            return (200, try JSONEncoder().encode(["missing": ids.filter { !stored.contains($0) }]))
        case "/shelf/sealed/pieces":
            var refused: [[String: String]] = []
            for piece in raw["pieces"].elements ?? [] {
                guard let id = piece["pieceId"].string else { return (400, Data()) }
                offered += 1
                if refusesFirst, never == nil { never = id }
                if refusesAll || id == never { refused.append(["pieceId": id, "code": "bad_piece"]) }
                else if stored.count >= room { refused.append(["pieceId": id, "code": "shelf_full"]) }
                else { stored.insert(id) }
            }
            return (200, try JSONEncoder().encode(["refused": refused]))
        case "/shelf/sealed/index":
            let ids = Set((raw["valueIds"].elements ?? []).compactMap(\.string))
            guard ids.isSubset(of: stored) else { return (409, Data(#"{"error":{"code":"pieces_missing"}}"#.utf8)) }
            if passwords { stored = ids; named = ids }
            return (200, Data(#"{"accepted":true,"asOf":1}"#.utf8))
        default:
            return (404, Data())
        }
    }
}
