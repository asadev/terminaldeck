import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 15 Dec (MacBook, 0.23.6.12 hang report; notes/review-20261212/final2/SYNC-WRITES.md, part 15): the Cloud page's model held the
/// main thread for 6.4 s. Half of it was `keepApart` comparing every same-named row with every other one, and `looksLikeCode`
/// compiling its patterns for every row. The page must show exactly the same rows as before.
@Suite("Cloud page: the same rows, built without holding the app")
struct CloudContentsSmoothTests {
    /// The rule as it was before (the reference): every row compared with every other row of its group.
    static func keepApartAsBefore(_ items: inout [BackendCloudContents.Item], handles: [String: BackendCloudContentsHandle]) {
        var groups: [String: [Int]] = [:]
        for (index, item) in items.enumerated() where !BackendCloudNoteIdentity.isBin(item.state) {
            groups[item.kind.rawValue + "|" + item.name + "|" + (item.place ?? ""), default: []].append(index)
        }
        for indexes in groups.values where indexes.count > 1 {
            let folders = indexes.map { index -> [String] in
                let relative = handles[items[index].id]?.relative ?? ""
                return relative.split(separator: "/").dropLast().map(String.init)
                    .filter { !looksLikeCodeAsBefore($0) && BackendCloudContentsBuilder.safePiece($0) }
            }
            for (position, index) in indexes.enumerated() {
                let mine = folders[position]
                let others = folders.enumerated().filter { $0.offset != position }.map(\.element)
                let differing = mine.reversed().first { part in others.allSatisfy { !$0.contains(part) } }
                let said = differing.flatMap { BackendCloudContentsWords.seatWords($0) ?? BackendCloudContentsWords.plain($0) }
                    ?? (items[index].changedAt > 0 ? BackendCloudContentsWords.time(items[index].changedAt) : nil)
                if let said { items[index].place = [items[index].place, said].compactMap { $0 }.joined(separator: " · ") }
            }
        }
    }
    static func looksLikeCodeAsBefore(_ text: String) -> Bool {
        BackendCloudContentsWords.codePatternSources.contains { text.range(of: $0, options: .regularExpression) != nil }
            || BackendCloudContentsWords.hasKeyRun(text)
    }

    /// Many skills of one name in many folders (as `.claude/skills/*/SKILL.md` in every project), some folders shared, some
    /// repeated inside one path, some code-like, some unreadable: the same places as the rule before.
    @Test func keepApartGivesTheSamePlacesAsBefore() {
        var items: [BackendCloudContents.Item] = [], handles: [String: BackendCloudContentsHandle] = [:]
        let folders = ["release", "tester", "review", "0123456789abcdef0123", "skills", "a b", "night", "release"]
        for n in 0..<600 {
            let id = "row-\(n)"
            items.append(.init(id: id, kind: .instructionFiles, name: "SKILL.md", place: n % 3 == 0 ? "Paperfold" : "Terminal Deck", changedBy: "Mac",
                               changedAt: n % 5 == 0 ? 0 : Int64(1_750_000_000_000 + n), presence: [], onDevices: [], history: [], bytes: nil,
                               entries: nil, note: nil, isText: true))
            let path = [folders[n % folders.count], folders[(n / 8) % folders.count], "skill-\(n % 40)", "SKILL.md"].joined(separator: "/")
            handles[id] = .init(domain: "brain/files/i09", projectId: nil, relative: path, home: nil)
        }
        var before = items, now = items
        Self.keepApartAsBefore(&before, handles: handles)
        BackendCloudContentsBuilder.keepApart(&now, handles: handles)
        #expect(now.map(\.place) == before.map(\.place))
        #expect(now.map(\.place) != items.map(\.place), "the rows were told apart")
    }

    @Test func looksLikeCodeAnswersAsBefore() {
        let samples = ["release", "0123456789ab", "0123456789a", "28bee9fb-5657-4d7d-aaf0-3ad65ff00df7", "ABCD EFGH IJKL MNOP",
                       "ABCD EFGH IJKL", String(repeating: "a", count: 28), String(repeating: "a", count: 27), "", "Open items · Terminal Deck"]
        for text in samples { #expect(BackendCloudContentsWords.looksLikeCode(text) == Self.looksLikeCodeAsBefore(text), "\(text)") }
        #expect(BackendCloudContentsWords.codePatterns.count == BackendCloudContentsWords.codePatternSources.count)
    }
}
