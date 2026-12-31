import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// An access key limited to some folders uses the memory of the projects in them, and nothing else of it.
/// A key without that limit (the person's own assistant) keeps the whole memory.
/// Only a scratch store, no model, watchers, global DeckMemory installation or running app.
final class DeckMemoryKeyFoldersTests: XCTestCase {
    private let projects = [PROJProject(id: "orchard", name: "Orchard Plans", folders: ["/work/orchard"]),
                            PROJProject(id: "harbour", name: "Harbour", folders: ["/work/harbour"]),
                            PROJProject(id: "split", name: "Split", folders: ["/work/orchard/split", "/private-work/split"])]
    private let context = BackendMCPCallContext(sessionID: "", machineID: "", projectRoot: nil, attended: false,
                                                allowedTools: [], allowedTiers: [.read, .act, .alter], cancellation: .init())

    private func access(_ folders: [String]?) -> BackendDeckToolsAppAccess {
        BackendDeckToolsAppAccess(
            caller: { _ in .init(kind: .key, keyName: "Lark", keyID: "lark", folders: folders) }, knownFolder: { _, path in path },
            session: { _, _ in .null }, runnableProject: { _, path in path }, rpc: { _ in throw NativeRPCError.invalidArguments("Unexpected RPC") },
            authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    }
    private func caller(_ folders: [String]?) async throws -> DeckMemoryTools.Caller {
        try await PROJRegisteredProjects.$scoped.withValue(projects) { try await DeckMemoryTools.caller(access(folders), context) }
    }
    private func args(_ fields: [(String, NativeRPCValue)]) -> NativeRPCValue { BackendDeckToolsAppKit.object(fields) }
    private func refused(_ what: String, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail(what + " must be refused") }
        catch let error as NativeRPCError { XCTAssertTrue(["not-permitted", "bad-argument"].contains(error.code), what + ": " + error.code) }
        catch { XCTFail(what + ": \(error)") }
    }

    func testTheFoldersOfTheKeyDecideWhichProjectsItSees() async throws {
        let whole = try await caller(nil)
        XCTAssertTrue(whole.seesAll); XCTAssertNil(whole.projects); XCTAssertEqual(whole.stamp.owner, .hoot)
        let one = try await caller(["/work/orchard"])
        XCTAssertFalse(one.seesAll)
        XCTAssertEqual(one.projects, ["orchard"], "a project with a folder outside the key's is not the key's")
        XCTAssertEqual(one.stamp.owner, .project("orchard"))
        let both = try await caller(["/work"])
        XCTAssertEqual(both.projects, ["orchard", "harbour"])
        await refused("a key whose folders hold no whole project") { _ = try await self.caller(["/work/orchard/src"]) }
        await refused("a key with an empty list") { _ = try await self.caller([]) }
        // Only a key carries the limit; every other caller is judged by its own rules.
        XCTAssertNil(BackendDeckToolsAppCaller(kind: .session, sessionID: "s", folders: ["/work"]).folders)

        XCTAssertEqual(try DeckMemoryTools.seat(args([]), one, reading: true), .project("orchard"))
        XCTAssertEqual(try DeckMemoryTools.seat(args([("seat", .string("lead:orchard"))]), one, reading: false), .lead("orchard"))
        for named in ["hoot", "lead:harbour", "role:design", "role:harbour/ios", "project:split"] {
            XCTAssertThrowsError(try DeckMemoryTools.seat(args([("seat", .string(named))]), one, reading: true), named)
        }
        XCTAssertThrowsError(try DeckMemoryTools.seat(args([]), both, reading: true), "a key with two projects says which one")
        XCTAssertEqual(try DeckMemoryTools.seat(args([]), whole, reading: true), .hoot)
        XCTAssertEqual(try DeckMemoryTools.seat(args([("seat", .string("lead:harbour"))]), whole, reading: true), .lead("harbour"))
    }

    func testOnlyTheKeysOwnProjectsComeBack() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-key-memory-test-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try await DeckMemoryStore.open(root: folder.appendingPathComponent("Memory"), dataRoot: folder, embedder: nil, watch: false, now: { Date() })
        do { try await onlyItsOwn(store) } catch { await store.close(); throw error }
        await store.close()
    }

    private func onlyItsOwn(_ store: DeckMemoryStore) async throws {
        let one = try await caller(["/work/orchard"]), whole = try await caller(nil), limited = access(["/work/orchard"])
        var ids: [String: String] = [:]
        for owner in [DeckMemoryOwner.hoot, .lead("orchard"), .lead("harbour")] {
            ids[owner.key] = try await store.addNote(.init(title: "Lantern plan of " + owner.key, body: "The lantern text of " + owner.key, type: .decision, stamp: .init(owner: owner))).id
            try await store.updateBoard(.init(id: "session:" + owner.key, kind: .session, stamp: .init(owner: owner), title: "Work of " + owner.key, doing: "Lantern"))
        }
        // One conversation that was moved from one project to the other.
        var said: [String: Int64] = [:]
        for (project, text) in [("harbour", "The harbour lantern"), ("orchard", "The orchard lantern")] {
            said[project] = try await store.appendDiary(.init(stamp: .init(owner: .project(project), project: project), role: .user, text: text, conversation: "moved")).id
        }
        func run(_ id: String, _ fields: [(String, NativeRPCValue)], _ who: DeckMemoryTools.Caller) async throws -> String {
            try await DeckMemoryTools.run(id, args: self.args(fields), caller: who, access: limited, context: self.context, memory: store).compact
        }
        func number(_ project: String) -> NativeRPCValue { .number(Double(said[project] ?? 0)) }

        // Search
        let query = DeckMemorySearchQuery("lantern", mode: .words, limit: 20)
        let mine = try await DeckMemoryTools.find(query, for: one, in: store).hits
        XCTAssertFalse(mine.isEmpty)
        XCTAssertTrue(mine.allSatisfy { one.holds($0.labels) && $0.context == nil }, "\(mine.map(\.ref))")
        let all = try await DeckMemoryTools.find(query, for: whole, in: store).hits
        XCTAssertTrue(all.contains { $0.labels.owner == .hoot } && all.contains { $0.labels.owner == .lead("harbour") }, "a key without a limit keeps the whole memory")

        // Board
        let rows = try await run("memory.board.read", [], one)
        XCTAssertTrue(rows.contains("Work of lead:orchard")); XCTAssertFalse(rows.contains("Work of hoot")); XCTAssertFalse(rows.contains("Work of lead:harbour"))
        await refused("another project's board") { _ = try await run("memory.board.read", [("project", .string("harbour"))], one) }
        let everyRow = try await run("memory.board.read", [], whole)
        XCTAssertTrue(everyRow.contains("Work of hoot") && everyRow.contains("Work of lead:harbour"))

        // Diary: the moment and every line around it
        let moment = try await run("memory.diary.read", [("id", number("orchard"))], one)
        XCTAssertTrue(moment.contains("The orchard lantern")); XCTAssertFalse(moment.contains("The harbour lantern"))
        await refused("another project's moment") { _ = try await run("memory.diary.read", [("id", number("harbour"))], one) }
        let wholeMoment = try await run("memory.diary.read", [("id", number("orchard"))], whole)
        XCTAssertTrue(wholeMoment.contains("The harbour lantern"))

        // Cards, playbooks, notes and what a key without a seat does not keep
        for id in ["memory.card.read", "playbook.read"] {
            await refused(id) { _ = try await run(id, [("seat", .string("hoot"))], one) }
            await refused(id) { _ = try await run(id, [("seat", .string("lead:harbour"))], one) }
        }
        let book = try await run("playbook.read", [("seat", .string("lead:orchard"))], one)
        XCTAssertTrue(book.contains("lead:orchard"), "an empty playbook does not fall back to Hoot's: " + book)
        await refused("archiving another project's note") {
            _ = try await run("memory.note.archive", [("id", .string(ids["lead:harbour"] ?? "")), ("reason", .string("test"))], one)
        }
        await refused("a note into Hoot's memory") {
            _ = try await run("memory.note.add", [("seat", .string("hoot")), ("title", .string("t")), ("text", .string("x"))], one)
        }
        await refused("a topic of its own") { _ = try await run("memory.topic.update", [("title", .string("t")), ("text", .string("x"))], one) }
        let added = try await run("memory.note.add", [("title", .string("From the key")), ("text", .string("A new line."))], one)
        XCTAssertTrue(added.contains("From the key"))

        // The Memory area's own controls
        func area(_ id: String, _ fields: [(String, NativeRPCValue)], _ who: DeckMemoryTools.Caller) async throws {
            try await DeckMemoryProfileTools.check(id, args: self.args(fields), caller: who, memory: store)
        }
        try await area("memory.notes.list", [("seat", .string("lead:orchard"))], one)
        try await area("memory.note.edit", [("id", .string(ids["lead:orchard"] ?? ""))], one)
        await refused("another project's notes") { try await area("memory.notes.list", [("seat", .string("lead:harbour"))], one) }
        await refused("editing another project's note") { try await area("memory.note.edit", [("id", .string(ids["lead:harbour"] ?? ""))], one) }
        for id in ["memory.template.read", "memory.template.save", "memory.board.remove", "memory.question.answer", "memory.flow.switch", "memory.folder"] {
            await refused(id) { try await area(id, [("id", .string("x"))], one) }
        }
        for id in DeckMemoryProfileTools.toolIDs { try await area(id, [], whole) }
    }

    func testTheBriefingAndTheHelperStayInsideTheFolders() async throws {
        let one = try await caller(["/work/orchard"]), both = try await caller(["/work"])
        try await PROJRegisteredProjects.$scoped.withValue(projects) {
            XCTAssertEqual(try DeckMemoryBriefing.keyProject(nil, one), "orchard")
            XCTAssertEqual(try DeckMemoryBriefing.keyProject("orchard plans", both), "orchard")
            XCTAssertEqual(try DeckMemoryBriefing.keyProject("harbour", both), "harbour")
            XCTAssertThrowsError(try DeckMemoryBriefing.keyProject("Harbour", one))
            XCTAssertThrowsError(try DeckMemoryBriefing.keyProject(nil, both), "two projects: it says which one")

            func key(_ folders: [String]?) -> BackendDeckCoreSecurityCaller { .init(kind: .key, tiers: [.read, .act, .alter], keyID: "lark", folders: folders) }
            let limited = key(["/work/orchard"])
            XCTAssertNoThrow(try DeckMemoryFlowTools.check(limited, tool: DeckMemoryFlowTools.runHelper, owner: "lead:orchard"))
            XCTAssertThrowsError(try DeckMemoryFlowTools.check(limited, tool: DeckMemoryFlowTools.runHelper, owner: nil), "left out it would be Hoot's")
            XCTAssertThrowsError(try DeckMemoryFlowTools.check(limited, tool: DeckMemoryFlowTools.runTidy, owner: "lead:harbour"))
            for tool in [DeckMemoryFlowTools.status, DeckMemoryFlowTools.readChecklist, DeckMemoryFlowTools.addToChecklist] {
                XCTAssertThrowsError(try DeckMemoryFlowTools.check(limited, tool: tool, owner: nil), tool)
            }
            for tool in DeckMemoryFlowTools.ids { XCTAssertNoThrow(try DeckMemoryFlowTools.check(key(nil), tool: tool, owner: nil), tool) }
        }
    }
}
