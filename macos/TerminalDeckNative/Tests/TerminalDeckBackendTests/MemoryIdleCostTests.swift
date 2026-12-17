import XCTest
import Foundation
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// After every memory change the
/// short-titles pass lists every note and asks for every seat's card. Each card was built again from its own file and
/// its template's three files (each read twice). These checks count the builds, so they do not depend on how busy the
/// Mac is.
final class MemoryIdleCostTests: XCTestCase {
    private func open() async throws -> (store: DeckMemoryStore, root: URL) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("MemoryIdleCost-" + UUID().uuidString + ".noindex")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        // The same spelling the store keeps, so paths compare equal.
        let root = base.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("memory")
        let store = try await DeckMemoryStore.open(root: root, dataRoot: base.appendingPathComponent("data"), embedder: nil, watch: false)
        return (store, root)
    }

    func testCardIsBuiltOnceUntilOneOfItsFilesChanges() async throws {
        let (store, root) = try await open()
        let seat = DeckMemoryOwner.role(project: nil, role: "ios")
        _ = try await store.ensureOwner(seat, name: "iOS", parent: nil)
        _ = try await store.saveCard(seat, text: "# iOS\n\n## Top rules\n- Keep it short\n")
        _ = try await store.card(seat)
        _ = try await store.owners()   // every seat's card once (Hoot's too)
        let cards = await store.cardBuilds, templates = await store.templateBuilds
        for _ in 0..<5 {
            _ = try await store.card(seat)
            _ = try await store.assembledCard(seat)
            _ = try await store.owners()
        }
        let cardsAgain = await store.cardBuilds, templatesAgain = await store.templateBuilds
        XCTAssertEqual(cardsAgain, cards, "asked again with no change: the kept card is used, no file is read")
        XCTAssertEqual(templatesAgain, templates, "asked again with no change: the kept template is used")

        // The seat's own file changed outside the app, in place: seen at the next ask.
        try "# iOS\n\n## Top rules\n- Keep it short\n- Ask before a release\n"
            .write(to: root.appendingPathComponent(seat.cardPath), atomically: false, encoding: .utf8)
        let own = try await store.card(seat)
        XCTAssertEqual(own.topRules, ["- Keep it short", "- Ask before a release"])
        let afterOwn = await store.cardBuilds
        XCTAssertEqual(afterOwn, cardsAgain + 1)

        // The category template's card changed (saved by replacing): the shared part is seen too.
        let shared = root.appendingPathComponent(DeckMemoryCategory.agent.templateFolder + "/card.md")
        try "# Agents\n\n## Top rules\n- A rule from the template\n".write(to: shared, atomically: true, encoding: .utf8)
        let assembled = try await store.assembledCard(seat)
        XCTAssertTrue(assembled.shared.contains("A rule from the template"))
        XCTAssertTrue(assembled.topRules.contains("- A rule from the template"))
        let template = try await store.template(.agent)
        XCTAssertTrue(template.card.contains("A rule from the template"))
        await store.close()
    }

    /// The same pass lists up to 5,000 notes; every note was parsed again (heading, label block, links, with the link
    /// patterns compiled again) for every list.
    func testNoteListParsesEachNoteOnceUntilItsFileChanges() async throws {
        let (store, _) = try await open()
        let added = try await store.addNote(.init(title: "Cached", body: "See [[Other note]] and [the guide](guide.md).", type: .decision, stamp: .hoot))
        _ = try await store.notes(.init())
        let parsed = await store.notePartsBuilt
        for _ in 0..<5 { _ = try await store.notes(.init()) }
        let listed = try await store.notes(.init()).first { $0.id == added.id }
        let parsedAgain = await store.notePartsBuilt
        XCTAssertEqual(parsedAgain, parsed, "listed again with no change: no note is parsed again")
        XCTAssertEqual(listed?.links, ["Other note", "guide.md"])
        XCTAssertNotEqual(listed?.shortTitleBy, .helper)

        // The file changed (the helper's short title written into its label block): seen at the next list, parsed once.
        _ = try await store.setShortTitle(noteID: added.id, short: "Cached note title", by: .helper)
        let changed = try await store.notes(.init()).first { $0.id == added.id }
        _ = try await store.notes(.init())
        XCTAssertEqual(changed?.shortTitleBy, .helper)
        XCTAssertNotNil(changed?.shortTitle)
        XCTAssertEqual(changed?.links, ["Other note", "guide.md"])
        let parsedAfter = await store.notePartsBuilt
        XCTAssertEqual(parsedAfter, parsedAgain + 1, "one parse for the one changed file")
        await store.close()
    }

    func testLinkPatternsAreCompiledOnce() {
        let pattern = #"\[\[([^\]\n]+?)\]\]"#
        let first = BackendMemoryParsing.regex(pattern)
        XCTAssertNotNil(first)
        XCTAssertTrue(first === BackendMemoryParsing.regex(pattern), "the second use gets the pattern compiled the first time")
        XCTAssertEqual(BackendMemoryParsing.noteLinks("[[A]] then [b](b.md) and [[A]] again"), ["A", "b.md"])
    }
}
