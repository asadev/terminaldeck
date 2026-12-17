import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 14 Dec (Asad, 12 Dec: "Hoot should be one everywhere, same chat"; 14 Dec: on the phone Hoot was an empty page while
/// the Mac's Hoot page showed his conversation): a phone's Hoot page carries the other devices' Hoot conversations from
/// the Cloud with this Mac's, chosen and ordered as the Mac's own Hoot page shows them (`NativeHootChatModel.rows`).
@Suite("Hoot on a phone: the same conversation as the Mac's Hoot page")
struct HootPhoneOneChatTests {
    private static func event(_ conversation: String, _ turn: String, _ sequence: Int, _ record: HootChatRecord, at: Double) -> HootChatEvent {
        HootChatEvent(conversationID: conversation, turnID: turn, sequence: sequence, provider: .claude, record: record, at: at)
    }
    /// This Mac: a New chat at 1000, then one asked and answered turn at 3000.
    static let own: [HootChatEvent] = [
        event("mac", "", 1, .init(.session, value: .object([.init("newChat", .bool(true))])), at: 1000),
        event("mac", "t2", 2, .text(.user, id: "t2", "asked here"), at: 3000),
        event("mac", "t2", 3, .text(.message, id: "m2", "answered here"), at: 3100),
        event("mac", "t2", 4, .init(.completed), at: 3200)]
    /// Another Mac, from the Cloud: one turn before this Mac's New chat, one between, a background turn, a newer turn.
    static let elsewhere: [HootChatEvent] = [
        event("mini", "u0", 1, .text(.user, id: "u0", "before the New chat"), at: 500),
        event("mini", "u1", 2, .text(.user, id: "u1", "asked there"), at: 2000),
        event("mini", "u1", 3, .init(.toolCall, id: "tool", value: .object([.init("name", .string("Read"))])), at: 2050),
        event("mini", "u1", 4, .text(.message, id: "a1", "answered there"), at: 2100),
        event("mini", "u1", 5, .init(.completed), at: 2150),
        event("mini", "bg:x", 6, .text(.message, id: "b", "background line"), at: 2200),
        event("mini", "u3", 7, .text(.user, id: "u3", "asked there later"), at: 4000),
        event("mini", "u3", 8, .text(.message, id: "a3", "answered there later"), at: 4100),
        // A copy of a row this conversation already has is never shown twice.
        event("mac", "t2", 3, .text(.message, id: "m2", "answered here"), at: 3100)]
    static var snapshot: NativeRPCValue {
        .object([.init("conversationId", .string("mac")), .init("events", .array(own.map(\.wireValue)))])
    }

    @Test func thePhoneGetsTheMacsHootPageInTheSameOrder() throws {
        let frame = try BackendINT2HootPhone.page(Self.snapshot, before: nil, elsewhere: BackendINT2HootPhone.elsewhereRows(Self.elsewhere))
        let rows = frame.value["events"].elements ?? []
        #expect(rows.map { $0["value"]["text"].string ?? $0["kind"].string ?? "" } ==
                ["session", "asked there", "answered there", "completed", "asked here", "answered here", "completed", "asked there later", "answered there later"],
                "by time; only messages and turn ends; nothing from before the New chat, of a background turn or seen twice")
        // A phone takes one conversation per page, every event numbered apart and in order.
        #expect(rows.allSatisfy { $0["conversationId"].string == "mac" })
        #expect(rows.compactMap { $0["sequence"].number } == (1...9).map { Double($0) })
        #expect(Set(rows.compactMap { $0["id"].string }).count == rows.count)
        #expect(frame.value["conversationId"].string == "mac" && frame.value["total"].number == 9 && frame.value["first"].number == 0)
        // Another device's rows are marked as its own and offer no Rewind or Fork; this Mac's keep their own ids.
        let theirs = rows.filter { $0["turnId"].string?.hasPrefix("cloud-hoot:mini:") == true }
        #expect(theirs.count == 5)
        #expect(theirs.allSatisfy { $0["messageId"].string?.hasPrefix("cloud-hoot:mini:") == true && $0["value"]["historyActions"]["rewind"].bool == false && $0["value"]["historyActions"]["fork"].bool == false })
        #expect(rows.filter { $0["turnId"].string == "t2" }.compactMap { $0["messageId"].string } == ["t2", "m2", ""])
    }

    @Test func withNothingElsewhereThisMacsPageIsExactlyAsBefore() throws {
        let plain = try BackendINT2HootPhone.page(Self.snapshot, before: nil)
        let empty = try BackendINT2HootPhone.page(Self.snapshot, before: nil, elsewhere: [])
        #expect(plain.value == empty.value)
        #expect((plain.value["events"].elements ?? []).compactMap { $0["sequence"].number } == [1, 2, 3, 4])
        // Only rows this conversation already has, or from before its New chat: nothing is renumbered.
        let none = BackendINT2HootPhone.elsewhereRows([Self.elsewhere[0], Self.elsewhere[8]])
        #expect(try BackendINT2HootPhone.page(Self.snapshot, before: nil, elsewhere: none).value == plain.value)
    }

    @Test func aPageReadBackUsesTheSameMergedList() throws {
        let rows = BackendINT2HootPhone.elsewhereRows(Self.elsewhere)
        let older = try BackendINT2HootPhone.page(Self.snapshot, before: 4, elsewhere: rows)
        #expect(older.value["older"].bool == true && older.value["first"].number == 0)
        #expect((older.value["events"].elements ?? []).compactMap { $0["value"]["text"].string } == ["asked there", "answered there"])
    }

    // MARK: What the Mac keeps between reads (review H1; the hotspot cost)

    private typealias Revision = BackendHootElsewhereKeep.Revision

    private static func page(_ gen: Int, _ first: Int, _ total: Int, events: [HootChatEvent]) -> BackendCloudSessionsRead.ChatPage {
        .init(gen: gen, total: total, first: first, count: events.count, events: events)
    }

    @Test func aKeptReadNeverAnswersForAnotherAccount() {
        var keep = BackendHootElsewhereKeep()
        let rev = Revision(changedAt: 10, eventCount: 1, listRead: 1)
        let page = Self.page(1, 0, 1, events: [Self.elsewhere[0]])
        keep.use(account: "A")
        #expect(keep.apply(page, at: .newest, ref: "ref", revision: rev, device: "Mac mini", account: "A") == .kept(changed: true))
        #expect(keep.shown(["ref"], account: "A").events.count == 1)
        #expect(keep.shown(["ref"], account: "B").events.isEmpty)
        keep.use(account: "B")
        #expect(keep.shown(["ref"], account: "B").events.isEmpty)
        #expect(keep.refreshCursor("ref", revision: rev, account: "B") == .newest)
        #expect(keep.apply(page, at: .newest, ref: "ref", revision: rev, device: "Mac mini", account: "A") == .ignored)
        #expect(keep.shown(["ref"], account: "B").events.isEmpty)
        keep.use(account: nil)
        #expect(keep.shown(["ref"], account: nil).events.isEmpty)
    }

    @Test func lateAppendAndSameCountReplacementRefreshUnchangedLastUse() async throws {
        let first = try JSONDecoder().decode(BackendCloudSessionsRead.Row.self,
            from: Data(#"{"ref":"ref","lastUsedAt":10,"events":1}"#.utf8))
        let later = try JSONDecoder().decode(BackendCloudSessionsRead.Row.self,
            from: Data(#"{"ref":"ref","lastUsedAt":10,"events":2}"#.utf8))
        #expect(later.readEventCount == 2)
        var keep = BackendHootElsewhereKeep()
        keep.use(account: "A")
        let before = Revision(changedAt: first.lastUsedAt ?? 0, eventCount: first.readEventCount, listRead: 1)
        let after = Revision(changedAt: later.lastUsedAt ?? 0, eventCount: later.readEventCount, listRead: 1)
        let initial = Self.page(4, 0, 1, events: [Self.elsewhere[0]])
        _ = keep.apply(initial, at: .newest, ref: first.ref, revision: before, device: "Mac mini", account: "A")
        #expect(keep.refreshCursor(first.ref, revision: before, account: "A") == nil)
        let cursor = try #require(keep.refreshCursor(later.ref, revision: after, account: "A"))
        #expect(cursor == .after(1))

        let lateEvent = Self.elsewhere[1]
        let reply = NativeRPCValue.object([
            .init("gen", .number(4)), .init("total", .number(2)), .init("first", .number(1)),
            .init("count", .number(1)), .init("events", .array([lateEvent.wireValue]))
        ])
        let read = await BackendCloudSessionsRead.chatRead({ _, path, _ in
            #expect(path == "/chats/read?session=ref&after=1&limit=200")
            return (200, Data(reply.compact.utf8))
        }, ref: later.ref, after: cursor.after)
        guard case .page(let append) = read else { Issue.record("Expected the late append page"); return }
        #expect(keep.apply(append, at: cursor, ref: later.ref, revision: after, device: "Mac mini", account: "A") == .kept(changed: true))
        #expect(keep.shown([later.ref], account: "A").events == [Self.elsewhere[0], lateEvent])

        let sameCount = Revision(changedAt: 10, eventCount: 2, listRead: 2)
        #expect(keep.refreshCursor(later.ref, revision: sameCount, account: "A") == .after(2))
        let changedGeneration = Self.page(5, 2, 2, events: [])
        #expect(keep.apply(changedGeneration, at: .after(2), ref: later.ref, revision: sameCount,
                           device: "Mac mini", account: "A") == .restart)
        let replacement = Self.page(5, 0, 2, events: Array(Self.elsewhere.suffix(2)))
        _ = keep.apply(replacement, at: .newest, ref: later.ref, revision: sameCount, device: "Mac mini", account: "A")
        #expect(keep.shown([later.ref], account: "A").events == replacement.events)
        let forgot = keep.forget(except: [])
        #expect(forgot)
        #expect(keep.shown([later.ref], account: "A").events.isEmpty)
    }

    @Test func newestPageShowsBeforeBackfillAndRateLimitKeepsTheOlderCursor() async throws {
        var keep = BackendHootElsewhereKeep()
        keep.use(account: "A")
        let ref = "long-hoot", total = 25_000, start = 24_800
        let revision = Revision(changedAt: 10, eventCount: total, listRead: 1)
        let newest = BackendCloudSessionsRead.ChatPage(gen: 3, total: total, first: start, count: 200,
                                                      events: [Self.elsewhere[2]])
        #expect(keep.refreshCursor(ref, revision: revision, account: "A") == .newest)
        _ = keep.apply(newest, at: .newest, ref: ref, revision: revision, device: "Mac mini", account: "A")
        #expect(keep.shown([ref], account: "A").events == newest.events)
        let older = BackendCloudSessionsRead.ChatPage(gen: 3, total: total, first: start - 200, count: 200,
                                                     events: [Self.elsewhere[1]])
        _ = keep.apply(older, at: .before(start), ref: ref, revision: revision, device: "Mac mini", account: "A")
        let cursor = try #require(keep.olderCursor(ref, account: "A"))
        #expect(cursor == .before(24_600))
        let limited = await BackendCloudSessionsRead.chatRead({ _, path, _ in
            #expect(path == "/chats/read?session=long-hoot&before=24600&limit=200")
            return (429, Data(#"{"error":{"code":"rate_limited","retryAfterMs":1234}}"#.utf8))
        }, ref: ref, before: cursor.before)
        guard case .wait(let delay) = limited else { Issue.record("Expected the service wait"); return }
        #expect(delay == .milliseconds(1234))
        #expect(keep.olderCursor(ref, account: "A") == cursor)
        #expect(keep.shown([ref], account: "A").events == older.events + newest.events)
        let resumed = BackendCloudSessionsRead.ChatPage(gen: 3, total: total, first: 24_400, count: 200,
                                                       events: [Self.elsewhere[0]])
        _ = keep.apply(resumed, at: cursor, ref: ref, revision: revision, device: "Mac mini", account: "A")
        #expect(keep.shown([ref], account: "A").events == resumed.events + older.events + newest.events)
        #expect(keep.olderCursor(ref, account: "A") == .before(24_400))
    }
}
