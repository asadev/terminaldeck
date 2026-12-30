import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// fix11 bin lane (23 Dec 2026, "bin is not working fine"): one test per finding. Scratch values and fake owners only;
/// no app, account service, keeper or real folder is opened.
@MainActor
@Suite("fix11: the Bin, the bin buttons, Put back and Bring back")
struct Fix11BinTests {
    typealias P = CloudBinPageFixture
    typealias Calls = CloudBinPageTests.Calls

    /// An owner that answers from fixed lists, or fails as told.
    struct Owner: CloudDeleteOwning {
        var marks: [CloudNotHereItem] = []
        var groups: [CloudBinGroup] = []
        var failure: CloudFailure?
        /// What "Put back all" says came back; nil = it stops with an error.
        var returns: [CloudDeleteItem]?
        func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup { throw CloudFailure.unavailable }
        func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] { [] }
        func notHere() throws -> [CloudNotHereItem] { if let failure { throw failure }; return marks }
        func binGroups() throws -> [CloudBinGroup] { if let failure { throw failure }; return groups }
        func putBackGroup(_ group: String) throws -> [CloudDeleteItem] {
            guard let returns else { throw CloudFailure.unavailable }
            return returns
        }
        func deleteForGood(_ items: [CloudDeleteItem]) throws {}
    }
    func ops(_ calls: Calls) -> NativeCloudDeleteOps { CloudBinPageTests().ops(calls) }

    // MARK: C08

    @Test func c08EverySavedPasswordKindWithABinHasARouteAndNoOwnerMeansNoButton() async throws {
        let fixture = try await B3Fixture.make(seed: [B3Fixture.record()])
        let sources = await fixture.graph.deleteSourceIds()
        let routes = await NativeCloudDeleteOwners.secretOwners(fixture.graph)
        await fixture.graph.seal()
        try fixture.cleanup()
        // The fixture's API-keys store keeps a sealed Bin: the page reaches it, through the graph, by its own route.
        #expect(sources.contains("api"))
        #expect(routes["secrets|api"] is NativeCloudSecretsDeleteRoute)
        // A project secret file in Saved passwords is its own store's item, never "secrets|project-files".
        let handle = BackendCloudContentsHandle(domain: CloudSecretsDomain.apiKey.rawValue, projectId: nil, relative: nil, home: nil,
                                                sourceId: BackendProjectSecretFilesRules.sourceId, recordId: "rec-1")
        let file = BackendCloudDeletePage.targets(kind: .passwords, name: ".env", handle: handle)
        #expect(file.map(BackendCloudDeletePage.route) == ["project-secret-files"])
        // A row whose route has no owner on this Mac shows no bin buttons and its press does nothing.
        let calls = Calls(), page = try P.page(ops: ops(calls))
        let rows = try #require(page.model?.items(.memory))
        page.selection = Set(rows.map(\.id))
        page.deleteOwnerRoutes = ["boot"]
        #expect(page.binChoice(for: rows) == nil)
        page.startDelete(rows, scope: .everywhere)
        #expect(page.pending.isEmpty)
        page.deleteOwnerRoutes = ["memory"]
        #expect(page.binChoice(for: rows)?.enabled == true)
    }

    // MARK: C09

    @Test func c09AProjectFileShowsNotOnThisMacWithBringBackOnItsOwnRowAndNoBinButtons() async throws {
        let now = P.now, path = "abc123/Docs/plan.png"
        let records = CloudSyncContents(thisDevice: P.F.mac, items: [
            .init(key: .init(domain: CloudBrainFilesFormat.domain(CloudProjectFoldersRules.inventoryRow), sourceId: "files/I26",
                             recordId: "file/" + CloudFileKind.projectFolders.sourceId + "/" + path, projectId: nil),
                  changes: [.init(deviceId: P.F.mac, at: now - 60_000)], standing: .inCloud)
        ], packs: [], held: [], refused: [])
        let built = try #require(BackendCloudContentsBuilder.build(contents: records, snapshot: P.F.snapshot(now: now), names: P.F.names, now: now))
        let row = try #require(built.model.items(.other).first)
        let item = CloudDeleteItem(id: path, kind: CloudFileKind.projectFolders.keeperKind, name: "plan.png", place: path)
        #expect(row.name == "plan.png" && row.deleteItems == [item])
        #expect(!row.canRemove, "the app has no delete button for project files")
        // A by-hand removal: the mark sits on that row, never a second row.
        let marked = BackendCloudDeletePage.applying([.init(item: item, mark: .notOnThisMac, at: now)], groups: [], to: built.model)
        #expect(marked.items(.other).count == 1 && marked.items(.other).first?.localMark == .notOnThisMac)
        let calls = Calls(), account = NativeCloudAccount()
        account.fixtureSnapshot(P.F.snapshot(now: now))
        let page = NativeCloudContentsModel(account: account, read: { .empty }, files: P.files, deletions: ops(calls))
        page.show(marked, handles: built.handles)
        page.chooseShelf(kind: .other)
        #expect(page.binChoice(for: []) == nil, "no greyed bin buttons that could never act")
        page.bringBack(marked.items(.other), to: .thisMac)
        await P.finish(page)
        #expect(await calls.brought.map { $0.0 } == [[item]])
        // What an AI removed everywhere is in the Bin with its own Put back.
        let group = CloudBinGroup(id: "ai", by: .ai, macName: "Mac mini", session: "Night work", at: now, items: [item, P.item()])
        #expect(BackendCloudDeletePage.canPutBackAlone(item, in: group))
    }

    // MARK: C10

    @Test func c10ClosingThePageMakesAWaitingPressInsteadOfCancellingIt() async throws {
        let calls = Calls(), page = try P.page(ops: ops(calls))
        let rows = try #require(page.model?.items(.memory))
        let gate = CloudFilesUITests.UndoGate()
        page.undoWait = { _ in await gate.wait() }
        page.startDelete(rows, scope: .everywhere)
        #expect(page.pending.count == 1)
        page.stop()
        #expect(page.pending.isEmpty)
        await P.finish(page)
        let removed = await calls.deleted
        #expect(removed.count == 1 && removed[0].0.count == rows.flatMap(\.deleteItems).count && removed[0].1 == .everywhere)
        // His own Undo still cancels.
        page.startDelete(rows, scope: .everywhere)
        let what = try #require(page.pending.keys.first)
        page.undo(what)
        page.stop()
        await P.finish(page)
        await gate.open()
        #expect(await calls.deleted.count == 1)
    }

    // MARK: C11

    @Test func c11EmptyBinWaitsBehindItsUndoLine() async throws {
        let calls = Calls(), group = P.group(count: 3)
        let page = try P.page(groups: [group], ops: ops(calls))
        let gate = CloudFilesUITests.UndoGate()
        page.undoWait = { seconds in #expect(seconds == 10); await gate.wait() }
        page.startEmptyBin()
        #expect(page.pending[.emptyBin] != nil)
        #expect(await calls.purged.isEmpty, "nothing is removed for good before the Undo time ends")
        page.undo(.emptyBin)
        page.startEmptyBin()
        let waiting = Array(page.pendingTasks.values)
        await gate.open()
        for task in waiting { await task.value }
        #expect(await calls.purged == [group.items])
        #expect(page.pending.isEmpty)
    }

    // MARK: C12

    actor Pressed {
        var calls: [(String, String)] = []
        func add(_ ref: String, _ action: String) { calls.append((ref, action)) }
    }
    @Test func c12AChatBinnedOnAnotherMacIsInThisMacsBinAndComesBack() async throws {
        let pressed = Pressed()
        let owner = BackendCloudChatsDeleteOwner(bin: { ref, _, action in await pressed.add(ref, action); return true }, file: nil,
            clock: { 2_000_000_000_000 },
            binned: { [BackendCloudChatsBinned(ref: "ref-b", name: "Launch plan", binnedAt: 1_999_999_000_000, byName: "MacBook Pro")] })
        let groups = try await owner.binGroups()
        let group = try #require(groups.first)
        #expect(groups.count == 1 && group.items.map(\.id) == ["ref-b"] && group.title == "Removed on MacBook Pro")
        #expect(group.items.first?.name == "Launch plan")
        let back = try await owner.putBackGroup(group.id)
        #expect(back.map(\.id) == ["ref-b"])
        #expect(await pressed.calls.map { $0.0 + " " + $0.1 } == ["ref-b restore"])
        // A chat this Mac binned itself is listed once, with this Mac's own group.
        let mine = CloudDeleteItem(id: "ref-b", kind: BackendCloudChatsDeleteOwner.kind, name: "Launch plan")
        _ = try await owner.deleteItems([mine], scope: .everywhere,
            by: .init(by: .person, mac: "m1", macName: "Mac mini", at: 2_000_000_000_000, group: "g1"))
        #expect(try await owner.binGroups().map(\.id) == ["g1"])

        // Review 1: the service's own answer (td-cloud-folders chats.ts binned()) names the device that pressed in
        // `binnedBy`, the chat's machine in `machineName`, and sends no `byAI`.
        struct Answer: Decodable { let chats: [BackendCloudChatsBinned]? }
        let wire = #"{"chats":[{"ref":"r","name":"n","binnedAt":1999999000000,"binnedBy":"MacBook Pro","machineName":"Mac mini","self":false,"removeAt":2}],"more":false}"#
        let rows = try JSONDecoder().decode(Answer.self, from: Data(wire.utf8)).chats ?? []
        #expect(rows.first?.byName == "MacBook Pro" && rows.first?.byAI == nil)
        let served = BackendCloudChatsDeleteOwner(bin: { _, _, _ in true }, file: nil, clock: { 2_000_000_000_000 }, binned: { rows })
        #expect(try await served.binGroups().map(\.title) == ["Removed on MacBook Pro"])
        // No `binnedBy` (binned before the service kept it): the chat's own machine names it.
        let older = #"{"chats":[{"ref":"r","name":"n","binnedAt":1999999000000,"binnedBy":null,"machineName":"Mac mini"}]}"#
        #expect(try JSONDecoder().decode(Answer.self, from: Data(older.utf8)).chats?.first?.byName == "Mac mini")

        // Review 2: the side panel's status line (a loop while it is shown) never asks the service; only the page does.
        let asked = Pressed()
        let quiet = BackendCloudChatsDeleteOwner(bin: { _, _, _ in true }, file: nil, clock: { 2_000_000_000_000 },
            binned: { await asked.add("binned", "read"); return rows })
        _ = await NativeCloudDeleteOwners.statusBinGroups([BackendCloudChatsDeleteOwner.kind: quiet])
        #expect(await asked.calls.isEmpty)
    }

    // MARK: C13

    @Test func c13PutBackAllNamesWhatStayedInTheBin() async throws {
        let first = CloudDeleteItem(id: "proj\nCLAUDE.md", kind: "boot", name: "CLAUDE.md")
        let second = CloudDeleteItem(id: "proj\nAGENTS.md", kind: "boot", name: "AGENTS.md")
        let group = CloudBinGroup(id: "g", by: .ai, macName: "Mac mini", at: P.now, items: [first, second])
        // An owner that skips what it cannot put back answers with nothing for both.
        let none = await NativeCloudDeleteOps.putBack(group.items, group: group.id, owner: Owner(returns: []))
        #expect(none.back.isEmpty && none.notBack == [first, second])
        let line = NativeCloudDeleteOps.putBackLine(back: none.back, notBack: none.notBack)
        #expect(line.contains("CLAUDE.md") && line.contains("AGENTS.md") && line != "Put back from the Bin.")
        // An owner that stops with an error: what is still in its Bin did not come back.
        let left = CloudBinGroup(id: "g", by: .ai, macName: "Mac mini", at: P.now, items: [second])
        let some = await NativeCloudDeleteOps.putBack(group.items, group: group.id, owner: Owner(groups: [left], returns: nil))
        #expect(some.back == [first] && some.notBack == [second])
        #expect(NativeCloudDeleteOps.putBackLine(back: some.back, notBack: some.notBack).hasPrefix("Put back 1 of 2."))
        #expect(NativeCloudDeleteOps.putBackLine(back: [first, second], notBack: []) == "Put back from the Bin.")
    }

    // MARK: D02

    @Test func d02OneKindThatCannotAnswerLeavesEveryOtherKindsMarksAndBin() async throws {
        let mark = CloudNotHereItem(item: P.item(), mark: .notOnThisMac, at: P.now)
        let group = P.group(count: 2)
        let read = await NativeCloudDeleteOps.readOwners([
            "memory": Owner(marks: [mark], groups: [group]),
            "boot": Owner(failure: .unavailable),
            "secrets|api": Owner(failure: .secretsLocked)
        ], includeBin: true)
        #expect(read.marks == [mark])
        #expect(read.groups.map(\.id) == [group.id])
        #expect(read.refusedRoutes == ["boot", "secrets|api"])
        #expect(read.unchecked == ["boot"], "saved passwords not open yet are a state, not a failure")
        #expect(read.ownerRoutes == ["memory", "boot", "secrets|api"])
        #expect(NativeCloudContentsModel.uncheckedLine(read.unchecked) == "Instruction files could not be checked just now. Try again.")
        #expect(NativeCloudContentsModel.uncheckedLine([]) == nil)
    }
}
