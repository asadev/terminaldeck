import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 25 Dec: the list of saved passwords for the phones took about 200 entries a round and always had about 1,902 left: the
/// same entries went up again under new ids. Fixtures only: made-up values and a fake service.
@Suite("S28: the same entry for the phones has the same id in every round")
@MainActor
struct S28PhoneListIdsTests {
    /// An entry of an owner without words of its own: values inside values.
    private struct Nested: Codable {
        struct Inner: Codable { let id: String, name: String, avatar: String, createdAt: Double }
        let kind: String, profile: Inner, id: String, hash: String, bytes: Int, at: Int64, metadata: [String: String], list: [Inner]
    }
    private static func logins(_ range: Range<Int>) throws -> [CloudSecretRecord] {
        try range.map { n in
            let login = BackendCloudBrowserPassword(profileId: "fixture", origin: "https://site-\(n).example", username: "person-\(n)",
                                                    password: "fixture-word-\(n)", updatedAt: Double(1_700_000_000_000 + n))
            return try BackendCloudSecretsRecords.record(BackendCloudBrowserPasswordsDomain.source, login.identity, .browserPassword, login)
        }
    }
    private static func nested(_ count: Int, at: Int64 = 1) throws -> [CloudSecretRecord] {
        try (0..<count).map { n in
            let inner = Nested.Inner(id: "p-\(n)", name: "Profile \(n)", avatar: "blue", createdAt: Double(n))
            var metadata: [String: String] = [:]
            for key in 0..<6 { metadata["field-\(key)"] = "value-\(n)-\(key)" }
            return try BackendCloudSecretsRecords.record("signing", "nested-\(n)", .browserCookies,
                Nested(kind: "cookie", profile: inner, id: "c-\(n)", hash: "h-\(n)", bytes: n, at: at, metadata: metadata, list: [inner, inner]))
        }
    }
    /// The entries read from the stores anew, in another order, as each round (and each app start) reads them.
    private static func read(_ count: Int = 300) throws -> [CloudSecretRecord] {
        try (logins(0..<(count - 100)) + nested(100)).shuffled()
    }
    private static func sealer() throws -> CloudSecretsShelfSealer {
        try CloudSecretsShelfSealer.make(root: Data(repeating: 3, count: 32), sub: CloudSecretsFixtureServer.sub, epoch: 1)
    }
    private static func made(_ records: [CloudSecretRecord]) throws -> BackendCloudShelfSealed.Pieces {
        let items = BackendCloudShelfSealed.items(records, projectNames: [:])[.savedPasswords] ?? []
        return try BackendCloudShelfSealed.pieces(.savedPasswords, items: items, sealer: sealer(), putId: UUID().uuidString.lowercased(), madeAt: 1, madeBy: "Studio Mac")
    }

    @Test func twoRoundsOverTheSame300EntriesGiveTheSameIds() throws {
        let first = try Self.made(Self.read())
        #expect(first.values.count == 300)
        for _ in 0..<5 {
            let next = try Self.made(Self.read())
            let moved = zip(first.values, next.values).filter { $0.pieceId != $1.pieceId }.count
            #expect(moved == 0, "entries under a new id in the next round")
            #expect(next.fingerprint == first.fingerprint, "an unchanged list is not put again")
        }
    }

    /// 30 Dec: the browser's own data is on no list for the phones; his saved logins are.
    @Test func theBrowsersOwnDataIsNotOnTheListAndHisLoginsAre() throws {
        let logins = try Self.logins(0..<3), alone = try Self.made(logins).values.map(\.pieceId)
        let own = try (0..<50).map { try BackendCloudSecretsRecords.record(BackendCloudBrowserData.source, "cookie-\($0)", .browserCookies, ["data": "part \($0)"]) }
        #expect(try Self.made(own + logins).values.map(\.pieceId) == alone)
    }

    /// 31 Dec, T7, SV3 and SV3b: every kind that travels in parts no phone can read is not on its list.
    @Test(arguments: ["ai-app-settings", "browser-tabs", "deployment-history", "routine-report-history",
                      "agent-settings", "agent-launch-settings", "custom-cli-agents", "dashboard-layouts"]) func settingsThatTravelInPiecesAreNotOnTheList(source: String) throws {
        let logins = try Self.logins(0..<3), alone = try Self.made(logins).values.map(\.pieceId)
        let part = BackendCloudPortableSettingsStore.Part(version: .init(hash: "h", id: "fixture", at: 1), hash: "h", bytes: 2, index: 0, count: 1, body: Data("{}".utf8))
        let own = try BackendCloudSecretsRecords.record(source, "piece", .app, part)
        #expect(try Self.made([own] + logins).values.map(\.pieceId) == alone)
    }

    /// Two of his items with the same content show one line: always the same one of the two, whichever is read first.
    @Test func ofTwoEqualItemsTheSameOneIsAlwaysShown() throws {
        let value = WhatsAppKeyValue(key: "fixture-key", name: "Fixture agent")
        let pair = try ["wa-one", "wa-two"].map { try BackendCloudSecretsRecords.record("whatsapp", $0, .whatsapp, value) }
        let forward = try Self.made(pair), back = try Self.made(pair.reversed())
        #expect(forward.values.count == 1)
        #expect(forward.values.map(\.pieceId) == back.values.map(\.pieceId))
    }

    /// The expected ids were computed outside this app (Python: the format's own description in `CloudSecretsShelfSeal`),
    /// so every process, every start and every Mac arrives at the same ones.
    @Test func anotherProcessArrivesAtTheSameIds() throws {
        let ids = try Self.made(Self.logins(0..<300)).values.map(\.pieceId)
        #expect(ids.first == "5d34c987-fd94-4426-8081-1f6be91d7e09")
        #expect(CloudSecretsCrypto.hash(Data(ids.joined(separator: "\n").utf8)) == "862b44b36940d60e282fc58dcbbd0072191cacc4af824ac9b422ed64be3f83c5")
    }

    /// The whole loop: 1,900 entries, 200 a round, with the pieces of earlier rounds still on the service.
    /// `browsing`: one entry really changes before every round, as cookies do.
    @Test(arguments: [false, true]) func theListEndsAfterTenRoundsAndThenNothingIsSent(browsing: Bool) async throws {
        let service = S26N4Shelf(room: 4_000), feed = SealedMaterialBox(), notes = SealedNotes(), clock = SealedClock(), pace = SealedClock()
        let sealer = try Self.sealer()
        await service.fill(800)
        // Fifty calls of four entries fill a round's three minutes.
        let putter = BackendCloudShelfSealedPutter(send: { try await service.handle($0, $1, $2) }, file: nil,
                                                   elapsed: { pace.now }, rest: { _ in pace.now += 3_700 }, note: { _ in })
        let round = BackendCloudShelfSealedRound(putter: putter, material: { feed.material(sealer) }, note: { notes.add($0) }, clock: { clock.now })
        var rounds = 0
        while rounds < 20 {
            rounds += 1
            feed.set(records: try (Self.logins(0..<1_899) + Self.nested(1, at: browsing ? Int64(rounds) : 1)).shuffled(), failed: [:])
            let before = await service.offered
            _ = await round.run(throughSeq: "1", from: nil, atLaunch: rounds == 1, signal: ["1"])
            #expect(await service.offered - before <= 200)
            if await !service.named.isEmpty { break }
            clock.now += BackendCloudShelf.settleMs
        }
        #expect((10...11).contains(rounds))
        #expect(await service.named.count == 1_900)
        #expect(await service.stored.count == 1_900, "the pieces under old ids are gone with the list")
        #expect(notes.lines.last?.contains("saved passwords: put 1900") == true)
        let sent = await service.offered
        #expect(sent <= 1_900 + (browsing ? rounds : 0), "every entry went up once")
        guard !browsing else { return }
        // Nothing changed: nothing is sent, for a whole morning, also by an app that has just started.
        for turn in 0..<20 {
            feed.set(records: try (Self.logins(0..<1_899) + Self.nested(1)).shuffled(), failed: [:])
            clock.now += 600_000
            _ = await round.run(throughSeq: "2", from: nil, atLaunch: false, signal: [String(turn)])
        }
        #expect(notes.lines.last?.contains("saved passwords: unchanged") == true)
        #expect(await service.offered == sent)
    }

    /// A list that is already there and gets many new entries, while something else changes before every round: the
    /// change must not make the rest wait for a quiet moment that never comes.
    @Test func aLongListGoesOnWhileSomethingElseKeepsChanging() async throws {
        let service = S26N4Shelf(room: 4_000), feed = SealedMaterialBox(), notes = SealedNotes(), clock = SealedClock(), pace = SealedClock()
        let sealer = try Self.sealer()
        let putter = BackendCloudShelfSealedPutter(send: { try await service.handle($0, $1, $2) }, file: nil,
                                                   elapsed: { pace.now }, rest: { _ in pace.now += 3_700 }, note: { _ in })
        let round = BackendCloudShelfSealedRound(putter: putter, material: { feed.material(sealer) }, note: { notes.add($0) }, clock: { clock.now })
        feed.set(records: try Self.logins(0..<10) + Self.nested(1), failed: [:])
        _ = await round.run(throughSeq: "1", from: nil, atLaunch: true, signal: ["1"])
        #expect(await service.named.count == 11)
        // One quiet moment starts it; from then on something changes before every round.
        for turn in 0..<8 {
            feed.set(records: try Self.logins(0..<700) + Self.nested(1, at: Int64(max(2, turn))), failed: [:])
            clock.now += BackendCloudShelf.settleMs
            _ = await round.run(throughSeq: "1", from: nil, atLaunch: false, signal: ["2"])
        }
        #expect(await service.named.count == 701)
    }
}
