import Foundation
import TerminalDeckNativeCore

/// The Mac and its phones share the readable Hoot history held for one signed-in account.
public struct BackendHootElsewhereKeep: Sendable {
    public struct Revision: Equatable, Sendable {
        public let changedAt: Double
        public let eventCount: Int?
        public let listRead: Int

        public init(changedAt: Double, eventCount: Int?, listRead: Int) {
            self.changedAt = changedAt
            self.eventCount = eventCount
            self.listRead = listRead
        }
    }

    public enum Cursor: Equatable, Sendable {
        case newest, after(Int), before(Int)

        public var after: Int? { if case .after(let cursor) = self { return cursor }; return nil }
        public var before: Int? { if case .before(let cursor) = self { return cursor }; return nil }
    }

    public enum Applied: Equatable, Sendable {
        case kept(changed: Bool), restart, ignored
    }

    private struct Conversation: Sendable {
        var revision: Revision
        let gen: Int
        var first: Int
        var end: Int
        var total: Int
        var device: String
        // Older pages come in reverse order. Appending each chunk avoids copying all the newer events.
        var olderPages: [[HootChatEvent]] = []
        var newerPages: [[HootChatEvent]]
    }

    public private(set) var account: String?
    private var conversations: [String: Conversation] = [:]
    public init() {}

    public mutating func use(account: String?) {
        guard account != self.account else { return }
        self.account = account; conversations = [:]
    }

    public func refreshCursor(_ ref: String, revision: Revision, account: String) -> Cursor? {
        guard account == self.account else { return nil }
        guard let kept = conversations[ref] else { return .newest }
        guard kept.revision != revision || kept.end < kept.total else { return nil }
        // The list has an event count, but only a read page identifies the stream generation.
        // Probe once per list read, even if the count and last-use time stayed the same.
        return .after(kept.end)
    }

    public func olderCursor(_ ref: String, account: String) -> Cursor? {
        guard account == self.account, let kept = conversations[ref], kept.first > 0 else { return nil }
        return .before(kept.first)
    }

    public mutating func apply(_ page: BackendCloudSessionsRead.ChatPage, at cursor: Cursor, ref: String,
                               revision: Revision, device: String, account: String) -> Applied {
        guard account == self.account, page.first >= 0, page.total >= page.first,
              page.count >= 0, page.count <= page.total - page.first else { return .ignored }
        let end = page.first + page.count
        if cursor == .newest {
            guard end == page.total, page.count > 0 || page.total == 0 else { return .ignored }
            conversations[ref] = Conversation(revision: revision, gen: page.gen, first: page.first, end: end,
                                               total: page.total, device: device, newerPages: [page.events])
            return .kept(changed: true)
        }
        guard var kept = conversations.removeValue(forKey: ref) else { return .ignored }
        defer { conversations[ref] = kept }
        guard page.gen == kept.gen, page.total >= kept.end else { return .restart }
        switch cursor {
        case .before(let before):
            guard before == kept.first, end == before, page.count > 0 else { return .ignored }
            kept.first = page.first
            kept.olderPages.append(page.events)
            return .kept(changed: !page.events.isEmpty)
        case .after(let after):
            guard after == kept.end, page.first == after, page.count > 0 || end == page.total else { return .ignored }
            let changed = !page.events.isEmpty || kept.device != device
            kept.revision = revision
            kept.end = end
            kept.total = page.total
            kept.device = device
            if !page.events.isEmpty { kept.newerPages.append(page.events) }
            return .kept(changed: changed)
        case .newest: return .ignored
        }
    }

    @discardableResult
    public mutating func forget(except refs: Set<String>) -> Bool {
        let count = conversations.count
        conversations = conversations.filter { refs.contains($0.key) }
        return conversations.count != count
    }

    public func shown(_ refs: [String], account: String?) -> (events: [HootChatEvent], devices: [String: String]) {
        guard let account, account == self.account else { return ([], [:]) }
        var events: [HootChatEvent] = [], devices: [String: String] = [:], seen = Set<String>()
        for ref in refs {
            guard let kept = conversations[ref] else { continue }
            func add(_ page: [HootChatEvent]) {
                for event in page where seen.insert(event.id).inserted {
                    events.append(event); devices[event.conversationID] = kept.device
                }
            }
            for page in kept.olderPages.reversed() { add(page) }
            for page in kept.newerPages { add(page) }
        }
        return (events, devices)
    }
}
