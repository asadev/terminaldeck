import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// "See what is in your Cloud": the sync store's one local read, from a fixture store with items of two devices,
/// one going up, one not sent, one waiting here, a held device and a refused pack.
final class CloudSyncContentsTests: XCTestCase, @unchecked Sendable {
    let mac = "33333333-3333-4333-8333-333333333333"
    let other = "44444444-4444-4444-8444-444444444444"
    let stranger = "55555555-5555-4555-8555-555555555555"
    var roots: [URL] = []
    override func tearDown() {
        for root in roots { try? FileManager.default.removeItem(at: root) }
        roots = []
        super.tearDown()
    }
    func store() throws -> CloudSyncStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudContents-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: "11111111-1111-4111-8111-111111111111"))
    }
    func op(_ record: String, device: String, time: Int64, parents: [String] = [], part: Int64? = nil) throws -> CloudOperation {
        let id = UUID().uuidString.lowercased()
        let payload = CloudValue(.object([.init("bytes", .string("2048")), .init("text", .string("fixture"))]))
        return .init(v: 1, opId: id, originDevice: device, domain: "memory", entityId: record + (part.map { "-\($0)" } ?? ""), revision: id,
                     parents: parents, kind: .put, projectId: "fixture-project", source: .init(sourceId: "memory/I01", recordId: record, offset: part),
                     createdAt: time, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(payload)))
    }

    func testContentsFromAFixtureStore() throws {
        let s = try store()
        // From the other device: two parts of one version of "file/notes.md", applied here at feed position 5.
        let a1 = try op("file/notes.md", device: other, time: 1_000, part: 0), a2 = try op("file/notes.md", device: other, time: 1_000, part: 1)
        try s.finishApply(id: "segment-5", seq: CloudSequence(5), digest: "d5", operations: [a1, a2], committedAt: 1_100)
        // This Mac changed it later and that went up (position 6, committed 2_100).
        let mine = try op("file/notes.md", device: mac, time: 2_000, parents: [a1.opId], part: 0)
        _ = try s.enqueue([mine])
        try s.finishApply(id: "segment-6", seq: CloudSequence(6), digest: "d6", operations: [mine], committedAt: 2_100)
        // Going up now.
        let going = try op("file/plan.md", device: mac, time: 3_000)
        _ = try s.enqueue([going])
        // Refused on the send side.
        let refused = try op("file/big.md", device: mac, time: 3_500)
        _ = try s.enqueue([refused])
        try s.execute("UPDATE outbox SET state='parked' WHERE opId=?", [Data(refused.opId.utf8)])
        try s.execute("INSERT INTO parked_sends(opId,reason,parkedAt) VALUES (?,?,CAST(? AS INTEGER))",
                      [Data(refused.opId.utf8), Data("This edit is larger than one upload can carry; it is kept here.".utf8), Data("3600".utf8)])
        // From the other device, kept here but not used yet.
        let waiting = try op("file/todo.md", device: other, time: 4_000)
        try s.execute("INSERT INTO parked_ops(opId,domain,entityId,sourceId,projectId,bytes,origin,reason,conflict,attempts,nextAt,parkedAt) VALUES (?,?,?,?,?,?,?,?,0,0,0,4100)",
                      [Data(waiting.opId.utf8), Data("memory".utf8), Data(waiting.entityId.utf8), Data("memory/I01".utf8), Data("fixture-project".utf8),
                       try CloudSyncCanonical.encode(waiting), Data("{}".utf8), Data("Its project is not on this Mac yet.".utf8)])
        try s.hold(deviceId: stranger, seq: CloudSequence(7), storageClass: .brain, domains: ["memory"], operations: 2)
        try s.recordRefused(seq: CloudSequence(8), storageClass: .brain, deviceId: other, reason: "signature")

        let contents = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(contents.thisDevice, mac)
        XCTAssertEqual(contents.queued, 1)
        let byRecord = Dictionary(uniqueKeysWithValues: contents.items.map { ($0.key.recordId, $0) })
        XCTAssertEqual(Set(byRecord.keys), ["file/notes.md", "file/plan.md", "file/big.md", "file/todo.md"])
        // Two versions, newest first; the two parts of one version count once; times are the service's commit times.
        let notes = try XCTUnwrap(byRecord["file/notes.md"])
        XCTAssertEqual(notes.changes, [.init(deviceId: mac, at: 2_100), .init(deviceId: other, at: 1_100)])
        XCTAssertEqual(notes.standing, .inCloud)
        XCTAssertEqual(notes.bytes, 2048)
        XCTAssertEqual(byRecord["file/plan.md"]?.standing, .sending)
        XCTAssertEqual(byRecord["file/big.md"]?.standing, .notSent)
        XCTAssertEqual(byRecord["file/big.md"]?.reason, "This edit is larger than one upload can carry; it is kept here.")
        XCTAssertEqual(byRecord["file/todo.md"]?.standing, .waitingHere)
        XCTAssertEqual(contents.notSent.map(\.count), [1])
        // Packs: the other device's arrived here (its arrival time was recorded); this Mac's own has none.
        XCTAssertEqual(contents.packs.count, 2)
        let theirs = try XCTUnwrap(contents.packs.first { $0.deviceId == other })
        XCTAssertNotNil(theirs.arrivedAt)
        XCTAssertEqual(theirs.count, ["memory": 1])
        XCTAssertEqual(theirs.keys.map(\.recordId), ["file/notes.md"])
        XCTAssertNil(contents.packs.first { $0.deviceId == mac }?.arrivedAt)
        XCTAssertEqual(contents.refused.count, 1)
        // The held device is the engine's list, passed through.
        let held = CloudHeldDevice(deviceId: stranger, firstHeldSeq: CloudSequence(7), firstHeldSecretsSeq: nil, packs: 1, operations: 2, byDomain: [], firstSeenAt: 4_200, counting: false)
        XCTAssertEqual(try s.contents(thisDevice: mac, held: [held]).held, [held])
    }

    private func op(_ record: String, domain: String, time: Int64, payload: CloudValue? = nil) throws -> CloudOperation {
        let base = try op(record, device: mac, time: time)
        let body = payload ?? base.payload
        return .init(v: 1, opId: base.opId, originDevice: mac, domain: domain, entityId: base.opId, revision: base.opId, parents: [], kind: .put,
                     projectId: nil, source: .init(sourceId: domain + "/source", recordId: record), createdAt: time, payload: body,
                     payloadHash: CloudSyncBytes.hash(try CloudSyncCanonical.encode(body)))
    }

    /// 15 Dec (SYNC-DRAIN.md, Part 2): the window was one for the whole store. 13,500 queued AI files and the ones just sent
    /// filled it, so agents, tasks, projects, settings, artifacts and notes were not read and the phone showed 0 of each.
    func testALongQueueOfOneKindNeverHidesTheOthers() throws {
        let s = try store()
        var position: UInt64 = 0
        func sent(_ operation: CloudOperation) throws {
            position += 1
            try s.finishApply(id: "segment-\(position)", seq: CloudSequence(position), digest: "d\(position)", operations: [operation], committedAt: operation.createdAt)
        }
        // His agents, a task and a note: the oldest records. Then AI files, sent and still going up, far more than the window.
        for n in 0..<3 { try sent(try op("agent:\(n)", domain: "agents", time: Int64(1_000 + n))) }
        try sent(try op("task:1", domain: "tasks", time: 1_100))
        try sent(try op("file/note.md", domain: "brain/memory/i01", time: 1_200))
        for n in 0..<20 { try sent(try op("file/sent-\(n).md", domain: "brain/files/i09", time: Int64(2_000 + n))) }
        for n in 0..<20 { _ = try s.enqueue([try op("file/going-\(n).md", domain: "brain/files/i09", time: Int64(3_000 + n))]) }
        // One of the sent files has a newer version going up: it is not settled.
        _ = try s.enqueue([try op("file/sent-19.md", domain: "brain/files/i09", time: 4_000)])

        let contents = try s.contents(thisDevice: mac, held: [], limit: 5)
        func count(_ domain: String, _ standing: CloudSyncContents.Standing) -> Int { contents.items.filter { $0.key.domain == domain && $0.standing == standing }.count }
        XCTAssertEqual(count("agents", .inCloud), 3)
        XCTAssertEqual(count("tasks", .inCloud), 1)
        XCTAssertEqual(count("brain/memory/i01", .inCloud), 1)
        XCTAssertEqual(count("brain/files/i09", .inCloud), 4, "the newest five that were sent, without the one being replaced")
        XCTAssertEqual(contents.items.first { $0.key.recordId == "file/sent-19.md" }?.standing, .sending)
        XCTAssertEqual(contents.items.first { $0.key.recordId == "file/sent-19.md" }?.changes.map(\.at), [4_000, 2_019])
        XCTAssertEqual(contents.queued, 21, "the number is the whole queue, not the window")
        XCTAssertTrue(contents.wasRead)
        XCTAssertFalse(CloudSyncContents.empty.wasRead)
    }

    /// 15 Dec: his AI files are many and each change is a record, so this kind is read further back; a table of which only
    /// totals are shown is not read far; every other kind has the caller's window.
    func testEachKindIsReadAsFarBackAsItNeeds() {
        XCTAssertEqual(CloudSyncStore.contentsWindow(CloudBootFilesFormat.domain, limit: 20_000), 100_000)
        XCTAssertEqual(CloudSyncStore.contentsWindow("agents", limit: 20_000), 20_000)
        XCTAssertEqual(CloudSyncStore.contentsWindow("brain/memory/i01", limit: 20_000), 20_000)
        XCTAssertEqual(CloudSyncStore.contentsWindow("brain/memory/i02", limit: 20_000), 1_000)
        XCTAssertEqual(CloudSyncStore.contentsWindow(CloudBootFilesFormat.domain, limit: 5), 5)
        XCTAssertEqual(CloudSyncStore.contentsWindow("agents", limit: -1), 0)
    }

    /// The fields are taken inside SQLite. A settled record without its content, a size as a number, and one damaged record
    /// between good ones: the good ones are all listed, only the damaged one is left out.
    func testFieldsAreReadWithoutTheContentAndOneDamagedRecordHidesNothing() throws {
        let s = try store()
        let number = try op("file/a.md", domain: "brain/memory/i01", time: 1_000, payload: CloudValue(.object([.init("bytes", .number(77))])))
        let plain = try op("file/b \"quoted\" ü.md", domain: "brain/memory/i01", time: 1_001), bad = try op("file/c.md", domain: "brain/memory/i01", time: 1_002)
        let bare = try op("file/d.md", domain: "brain/memory/i01", time: 1_003)
        for (n, operation) in [number, plain, bad, bare].enumerated() {
            try s.finishApply(id: "segment-\(n + 1)", seq: CloudSequence(UInt64(n + 1)), digest: "d\(n)", operations: [operation], committedAt: nil)
        }
        try s.execute("UPDATE records SET bytes=? WHERE opId=?", [try CloudSyncCanonical.encode(CloudSyncStore.skeleton(bare)), Data(bare.opId.utf8)])
        let whole = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(whole.items.map(\.key.recordId), ["file/d.md", "file/c.md", "file/b \"quoted\" ü.md", "file/a.md"])
        XCTAssertEqual(whole.items.map(\.bytes), [nil, 2048, 2048, 77])
        XCTAssertEqual(whole.items.map(\.seq), [CloudSequence(4), CloudSequence(3), CloudSequence(2), CloudSequence(1)])
        // The damaged one. A new record is added too, so the answer is read again and not the kept one.
        try s.execute("UPDATE records SET bytes=? WHERE opId=?", [Data("{not json".utf8), Data(bad.opId.utf8)])
        try s.finishApply(id: "segment-9", seq: CloudSequence(9), digest: "d9", operations: [try op("file/e.md", domain: "brain/memory/i01", time: 1_004)], committedAt: nil)
        s.contentsMemo.forgetSettled()
        let after = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(after.items.map(\.key.recordId), ["file/e.md", "file/d.md", "file/b \"quoted\" ü.md", "file/a.md"])
        XCTAssertEqual(after.items.last?.bytes, 77)
    }

    /// While nothing moves the same answer is given again; whatever moves an item's standing is seen at the next read.
    func testTheKeptAnswerIsDroppedWhenAnythingMoves() throws {
        let s = try store()
        let file = try op("file/a.md", domain: "brain/files/i09", time: 1_000)
        _ = try s.enqueue([file])
        XCTAssertEqual(try s.contents(thisDevice: mac, held: []).items.map(\.standing), [.sending])
        XCTAssertEqual(try s.contents(thisDevice: mac, held: []).items.map(\.standing), [.sending])
        try s.execute("UPDATE outbox SET state='parked' WHERE opId=?", [Data(file.opId.utf8)])
        XCTAssertEqual(try s.contents(thisDevice: mac, held: []).items.map(\.standing), [.notSent])
        try s.execute("UPDATE outbox SET state='queued' WHERE opId=?", [Data(file.opId.utf8)])
        XCTAssertEqual(try s.contents(thisDevice: mac, held: []).items.map(\.standing), [.sending])
        try s.finishApply(id: "segment-1", seq: CloudSequence(1), digest: "d1", operations: [file], committedAt: 1_500)
        let sent = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(sent.items.map(\.standing), [.inCloud])
        XCTAssertEqual(sent.items.first?.seq, CloudSequence(1))
        // Waiting devices are never taken from the kept answer.
        let held = CloudHeldDevice(deviceId: stranger, firstHeldSeq: CloudSequence(7), firstHeldSecretsSeq: nil, packs: 1, operations: 2, byDomain: [], firstSeenAt: 4_200, counting: false)
        XCTAssertEqual(try s.contents(thisDevice: mac, held: [held]).held, [held])
    }

    /// 31 Dec (the open page's load): a change opens the records it added, never all of them again, and the answer is the one a
    /// fresh read gives. A kind's newest records come without looking at its older ones.
    func testAChangeOpensOnlyItsOwnRecords() throws {
        let s = try store()
        var position: UInt64 = 0
        func sent(_ operation: CloudOperation) throws {
            position += 1
            try s.finishApply(id: "segment-\(position)", seq: CloudSequence(position), digest: "d\(position)", operations: [operation], committedAt: operation.createdAt)
        }
        for n in 0..<40 { try sent(try op("file/f\(n).md", domain: "brain/files/i09", time: Int64(1_000 + n))) }
        for n in 0..<10 { try sent(try op("agent:\(n)", domain: "agents", time: Int64(2_000 + n))) }
        let going = try op("file/going.md", domain: "brain/files/i09", time: 3_000)
        _ = try s.enqueue([going])
        _ = try s.contents(thisDevice: mac, held: [])
        let first = s.contentsMemo.opened
        XCTAssertEqual(first, 51)
        // One more arrives, one goes up, one waits behind: only these are opened.
        try sent(try op("file/f3.md", domain: "brain/files/i09", time: 4_000))
        try s.finishApply(id: "segment-60", seq: CloudSequence(60), digest: "d60", operations: [going], committedAt: 3_100)
        _ = try s.enqueue([try op("file/f7.md", domain: "brain/files/i09", time: 5_000)])
        let kept = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(s.contentsMemo.opened, first + 3)
        XCTAssertEqual(kept.items.first { $0.key.recordId == "file/going.md" }?.standing, .inCloud)
        XCTAssertEqual(kept.items.first { $0.key.recordId == "file/f7.md" }?.standing, .sending)
        // After a pause everything is read anew: the same answer.
        s.contentsMemo.forgetSettled()
        try sent(try op("agent:11", domain: "agents", time: 6_000))
        let fresh = try s.contents(thisDevice: mac, held: [])
        XCTAssertEqual(fresh.items.filter { $0.key.recordId != "agent:11" }, kept.items)
        XCTAssertTrue(String(decoding: try s.rows("EXPLAIN QUERY PLAN SELECT e.opId FROM record_entities e INDEXED BY record_entities_newest WHERE e.domain=? ORDER BY e.rowid DESC LIMIT 5",
            [Data("agents".utf8)]).flatMap { $0 }.reduce(Data(), +), as: UTF8.self).contains("record_entities_newest"))
        XCTAssertFalse(String(decoding: try s.rows("EXPLAIN QUERY PLAN SELECT e.opId FROM record_entities e INDEXED BY record_entities_newest WHERE e.domain=? ORDER BY e.rowid DESC LIMIT 5",
            [Data("agents".utf8)]).flatMap { $0 }.reduce(Data(), +), as: UTF8.self).contains("TEMP B-TREE"))
    }

    func testAnEmptyStoreKnowsNothingAndTheArrivalIsRecordedOnce() throws {
        let s = try store()
        let contents = try s.contents(thisDevice: mac, held: [])
        XCTAssertTrue(contents.items.isEmpty)
        XCTAssertTrue(contents.packs.isEmpty)
        try s.noteArrival(CloudSequence(3), at: 10)
        try s.noteArrival(CloudSequence(3), at: 20)
        XCTAssertEqual(try s.rows("SELECT arrivedAt FROM pack_arrivals").map { String(decoding: $0[0], as: UTF8.self) }, ["10"])
    }
}
