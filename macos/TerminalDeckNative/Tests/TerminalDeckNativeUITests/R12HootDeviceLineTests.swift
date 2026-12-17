import Foundation
import XCTest
import TerminalDeckNativeCore
import TerminalDeckBackend
@testable import TerminalDeckNative

/// Review R2 (12 Dec, decided): the top Hoot page still shows his other devices' Hoot history in time order, but each
/// block from another device opens with one grey line naming it, and New chat on this Mac is a clean page.
@MainActor final class R12HootDeviceLineTests: XCTestCase {
    private func event(_ conversation: String, _ turn: String, _ sequence: Int, _ kind: HootChatKind, _ text: String, at: Double) -> HootChatEvent {
        HootChatEvent(conversationID: conversation, turnID: turn, sequence: sequence, provider: .claude,
                      record: .text(kind, id: "m\(sequence)", text), at: at)
    }
    private func page(_ events: [HootChatEvent]) -> NativeRPCValue {
        .object([.init("conversationId", .string("this-mac")), .init("sequence", .number(Double(events.count))),
                 .init("events", .array(events.map(\.wireValue))), .init("hasMore", .bool(false))])
    }
    private let mini: [(String, String, Int, HootChatKind, String, Double)] = [("mini-conv", "t1", 1, .user, "Old mini question", 100.0), ("mini-conv", "t1", 2, .message, "Old mini answer", 110),
                        ("mini-conv", "t2", 3, .user, "Mini later question", 1_010), ("mini-conv", "t2", 4, .message, "Mini later answer", 1_020)]
    private var miniEvents: [HootChatEvent] { mini.map { event($0.0, $0.1, $0.2, $0.3, $0.4, at: $0.5) } }

    func testOtherDeviceBlocksAreNamedAndNewChatIsACleanPage() {
        // No New chat yet: everything in time order; each other-device block opens with its device's name, once.
        let ongoing = NativeHootChatModel(fixture: page([event("this-mac", "l1", 1, .user, "Here on this Mac", at: 500),
                                                          event("this-mac", "l1", 2, .message, "Answer here", at: 510)]))
        ongoing.showCloudHoot(miniEvents, devices: ["mini-conv": "Jules's Mac mini"])
        XCTAssertEqual(ongoing.rows.compactMap { $0.value["text"].string },
                       ["Old mini question", "Old mini answer", "Here on this Mac", "Answer here", "Mini later question", "Mini later answer"])
        XCTAssertEqual(ongoing.rows.map { $0.value["fromDevice"].string }, ["Jules's Mac mini", nil, nil, nil, "Jules's Mac mini", nil])

        // New chat on this Mac (the store's own newChat marker): the earlier other-device history stays out of it.
        let fresh = NativeHootChatModel(fixture: page([HootChatEvent(conversationID: "this-mac", turnID: "", sequence: 1, provider: .claude,
                                                                     record: .init(.session, value: .object([.init("newChat", .bool(true))])), at: 1_000)]))
        fresh.showCloudHoot(Array(miniEvents.prefix(2)), devices: ["mini-conv": "Jules's Mac mini"])
        XCTAssertTrue(fresh.rows.isEmpty, "New chat shows a clean page")
        fresh.showCloudHoot(miniEvents, devices: ["mini-conv": "Jules's Mac mini"])
        XCTAssertEqual(fresh.rows.compactMap { $0.value["text"].string }, ["Mini later question", "Mini later answer"])
        XCTAssertEqual(fresh.rows.first?.value["fromDevice"].string, "Jules's Mac mini")
        // Sending is unchanged: the other device's rows carry no local sequence (no rewind, fork or handoff target).
        XCTAssertTrue(fresh.rows.allSatisfy { $0.sequence == 0 })
    }
}
