import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// s54 (26 Dec 2026, his Mac mini, 84 % of a core on the main thread): the work of one look at the phones' copy. These tests
/// count what is asked and read, never how long it takes.
@Suite("Cloud shelf: a look reads only what changed")
struct CloudShelfS54LoadTests {
    typealias Shelf = BackendCloudShelf
    typealias Kind = BackendCloudContents.Kind

    actor Asked {
        private(set) var ids: [String] = []
        func note(_ id: String) { ids.append(id) }
        func clear() { ids = [] }
    }

    /// 600 notes, 300 of them without a text here: a changed text is read once, a known one never.
    @Test func aLookReadsOnlyTheTextsThatChanged() async throws {
        let ids = (0..<600).map { "memory|\(1_000 + $0)" }
        func items(_ changed: Set<String> = []) -> [BackendCloudContents.Item] {
            ids.map { CloudShelfTests.item($0, .memory, "Note " + $0.suffix(4), at: changed.contains($0) ? 2_000_000_000_000 : 1_700_000_000_000, text: true) }
        }
        let here = Set(ids.prefix(300)), asked = Asked()
        func look(_ items: [BackendCloudContents.Item], known: [String: Shelf.TextFact]) async -> Shelf.Ready {
            let byId = Shelf.ItemsById(items)
            return await Shelf.ready(entries: Shelf.entries(model: .init(devices: [], counts: [:], items: items, activity: [])), known: known, files: [:]) { id in
                await asked.note(id)
                guard let item = byId[id], here.contains(item.id) else { return nil }
                return "text of " + item.id
            }
        }
        let first = await look(items(), known: [:])
        #expect(await asked.ids.count == 600, "each once")
        #expect(first.facts.count == 300)
        #expect(first.lists[.memory]?.whole == 600)
        #expect(first.lists[.memory]?.rows.filter { $0.textHash != nil }.count == 300, "one without a text is still listed")
        // The same rows and the same view as before this change.
        let texts = Dictionary(uniqueKeysWithValues: here.map { ($0, "text of " + $0) })
        let before = CloudShelfTests.rows(items(), texts: texts)[.memory] ?? []
        #expect(first.lists[.memory]?.rows == Shelf.fitting(before))
        #expect(first.lists[.memory]?.fingerprint == Shelf.fingerprint(Shelf.fitting(before)))

        await asked.clear()
        let second = await look(items(), known: first.facts)
        #expect(await asked.ids.count == 300, "only those that had no text: their file may be here by now")
        #expect(await Set(asked.ids).isDisjoint(with: here))
        #expect(second.facts == first.facts)
        #expect(second.lists[.memory]?.fingerprint == first.lists[.memory]?.fingerprint)

        await asked.clear()
        let third = await look(items([ids[7]]), known: first.facts)
        #expect(await asked.ids.filter { here.contains($0) } == [ids[7]], "the one that changed is read again")
        #expect(third.lists[.memory]?.fingerprint != first.lists[.memory]?.fingerprint)
        let hash = try #require(third.lists[.memory]?.rows.first { $0.key == ids[7] }?.textHash)
        #expect(third.sources[hash]?.item == ids[7])
    }

    @Test func anItemIsFoundByItsIdAndTheFirstOfTwoCounts() {
        let one = CloudShelfTests.item("memory|a", .memory, "First"), two = CloudShelfTests.item("memory|a", .memory, "Second")
        let items = Shelf.ItemsById([one, two, CloudShelfTests.item("memory|b", .memory, "Other")])
        #expect(items["memory|a"]?.name == "First")
        #expect(items["memory|b"]?.name == "Other")
        #expect(items["memory|c"] == nil)
    }
}
