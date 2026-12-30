import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private final class BriefingClock: @unchecked Sendable {
  private let lock = NSLock()
  private var date = Date(timeIntervalSince1970: 1_800_000_000)
  func now() -> Date { lock.withLock { date } }
  func set(_ next: Date) { lock.withLock { date = next } }
}

/// Only scratch stores, no model, watchers, global DeckMemory installation or running app.
final class DeckMemoryBriefingTests: XCTestCase {
  private let base = Date(timeIntervalSince1970: 1_800_000_000)
  private var folders: [URL] = []
  private var stores: [DeckMemoryStore] = []

  override func tearDown() async throws {
    for store in stores { await store.close() }
    for folder in folders { try? FileManager.default.removeItem(at: folder) }
    stores = []; folders = []
  }

  private func fixture() async throws -> (DeckMemoryStore, BriefingClock) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("td-briefing-test-" + UUID().uuidString)
    folders.append(folder)
    let clock = BriefingClock()
    let store = try await DeckMemoryStore.open(root: folder.appendingPathComponent("Memory"), dataRoot: folder,
                          embedder: nil, watch: false, now: { clock.now() })
    stores.append(store)
    try await store.ensureOwner(.project("orchard"), name: "Orchard")
    try await store.ensureOwner(.lead("orchard"), name: "Mira")
    try await store.ensureOwner(.role(project: "orchard", role: "testing"), name: "Testing")
    try await store.ensureOwner(.project("harbour"), name: "Harbour")
    try await store.ensureOwner(.lead("harbour"), name: "Noor")
    try await store.ensureOwner(.project("quiet"), name: "Quiet garden")
    return (store, clock)
  }

  @discardableResult
  private func note(_ store: DeckMemoryStore, _ title: String, body: String = "A useful outcome.",
           type: DeckMemoryNoteType = .decision, owner: DeckMemoryOwner = .lead("orchard"),
           at: Double = 10, author: DeckMemoryAuthor = .lead, original: Double? = nil) async throws -> DeckMemoryNote {
    let note = try await store.addNote(.init(title: title, body: body, type: type, stamp: .init(owner: owner),
                        date: base.addingTimeInterval(original ?? at), author: author))
    try await store.briefingFixtureNoteDate(note.id, at: base.addingTimeInterval(at))
    return note
  }

  private func answer(_ store: DeckMemoryStore, project: String? = nil, since: Date? = nil,
            more: String? = nil, at: Double = 100, only: String? = nil) async throws -> DeckMemoryBriefing.Answer {
    try await DeckMemoryBriefing.build(store, project: project, since: since, more: more,
                     now: base.addingTimeInterval(at), only: only)
  }

  func testNoArgumentsBriefsEveryProjectLeadTopicsBoardAndNewestKinds() async throws {
    let (store, clock) = try await fixture()
    clock.set(base.addingTimeInterval(20))
    try await store.updateTopic(.lead("orchard"), title: "Where the launch stands", body: "The final checks are next.")
    try await store.updateBoard(.init(id: "session:internal-worker", kind: .session,
                    stamp: .init(owner: .role(project: "orchard", role: "testing")),
                    title: "Launch checks", doing: "Checking the release", lastResult: "The first checks passed", state: .reported))
    try await note(store, "Launch order", at: 30)
    try await note(store, "Checks finished", type: .result, at: 31)
    try await note(store, "Choose the date", type: .openItem, at: 32)
    try await note(store, "Keep it brief", body: "Only tell me once the whole job is completed.", type: .correction, at: 33, author: .person)
    // An AI's purported correction must never become the person's own words.
    try await note(store, "Invented personal rule", type: .correction, at: 34, author: .agent)
    let result = try await answer(store)
    for expected in ["Orchard · lead: Mira", "Harbour · lead: Noor", "Quiet garden", "Where the launch stands",
            "Launch checks", "Testing", "reported", "Launch order", "Checks finished", "Choose the date",
            "Only tell me once the whole job is completed."] {
      XCTAssertTrue(result.text.contains(expected), expected)
    }
    XCTAssertFalse(result.text.contains("Invented personal rule"))
    XCTAssertNotNil(DeckMemoryFiles.date(result.next))
    XCTAssertTrue(result.text.contains(result.next))
    XCTAssertNil(result.more)
  }

  func testProjectNameReturnsItsCardRulesFullTopicsAndLastNotesByType() async throws {
    let (store, clock) = try await fixture()
    try await store.saveCard(.project("orchard"), text: "# Orchard\n\nA shared place to plan the harvest.")
    try await store.saveCard(.lead("orchard"), text: "# Mira\n\n## Top rules\n- Finish the ordered work.")
    let full = String(repeating: "A detail of the current work. ", count: 150) + "The last topic sentence."
    clock.set(base.addingTimeInterval(10))
    try await store.updateTopic(.lead("orchard"), title: "Harvest", body: full)
    try await note(store, "Newest decision", at: 25)
    try await note(store, "Earlier decision", at: 20)
    try await note(store, "Latest result", type: .result, at: 30)
    try await note(store, "Harbour secret work", owner: .lead("harbour"), at: 35)
    let result = try await answer(store, project: "oRcHaRd")
    for expected in ["lead: Mira", "A shared place", "Finish the ordered work.", "The last topic sentence.",
            "Decisions", "Results", "Newest decision", "Earlier decision", "Latest result"] {
      XCTAssertTrue(result.text.contains(expected), expected)
    }
    let newer = try XCTUnwrap(result.text.range(of: "Newest decision"))
    let older = try XCTUnwrap(result.text.range(of: "Earlier decision"))
    XCTAssertLessThan(newer.lowerBound, older.lowerBound)
    XCTAssertFalse(result.text.contains("Harbour secret work"))
  }

  func testExactProjectNameWinsOverARenamedProjectSlug() async throws {
    let (store, _) = try await fixture()
    try await store.ensureOwner(.project("atlas"), name: "Atlas")
    try await store.ensureOwner(.project("z-atlas"), name: "Garden")
    try await note(store, "Current Atlas decision", owner: .project("z-atlas"))
    try await note(store, "Archived project decision", owner: .project("atlas"))
    let renamed = [PROJProject(id: "atlas", name: "Atlas Archive"), PROJProject(id: "z-atlas", name: "Atlas")]

    try await PROJRegisteredProjects.$scoped.withValue(renamed) {
      let result = try await answer(store, project: "Atlas")
      XCTAssertTrue(result.text.contains("Current Atlas decision"))
      XCTAssertFalse(result.text.contains("Archived project decision"))
      let normalized = try await answer(store, project: "ATLAS")
      XCTAssertTrue(normalized.text.contains("Current Atlas decision"))
      XCTAssertFalse(normalized.text.contains("Archived project decision"))
      do {
        _ = try await answer(store, project: "Atlas", only: "atlas")
        XCTFail("A scoped session must resolve the same name before testing access")
      } catch let error as NativeRPCError { XCTAssertEqual(error.code, "not-permitted") }
    }
  }

  func testLegacyPersonalNoteBriefingQuotesOnlyTheStoredExcerpt() async throws {
    let (store, _) = try await fixture()
    let words = "Check the result before reporting."
    let summary = "The helper thinks every job needs two reviews."
    let note = try await store.addNote(.init(title: "Check results", body: "The person, 13 Dec 2026: “" + words + "”\n\n" + summary,
                           type: .correction, stamp: .init(owner: .lead("orchard")), source: "helper", date: base, author: .person))
    try await store.briefingFixtureNoteDate(note.id, at: base.addingTimeInterval(10))
    let briefing = try await answer(store, project: "Orchard")
    XCTAssertTrue(briefing.text.contains("“" + words + "”"))
    XCTAssertFalse(briefing.text.contains(summary))
  }

  func testPersonalQuoteOmitsTheStoreGeneratedReplacementLink() async throws {
    let (store, _) = try await fixture()
    let old = try await note(store, "Old rule", type: .correction, author: .person)
    let words = "Review the final diff before publishing."
    let replacement = try await store.addNote(.init(title: "New rule", body: words, type: .correction,
      stamp: .init(owner: .lead("orchard")), supersedes: old.id, source: "helper", date: base.addingTimeInterval(20), author: .person))
    XCTAssertTrue(replacement.body.contains("Replaces [["))
    XCTAssertEqual(DeckMemoryBrief.personWords(replacement), words)
  }

  func testSinceReturnsOnlyNewerNotesTopicsBoardAndEditedBackdatedNotes() async throws {
    let (store, clock) = try await fixture()
    try await note(store, "Old decision", at: 10)
    try await note(store, "Exactly at the cursor", at: 49)
    let first = try await answer(store, at: 50)
    let cursor = try XCTUnwrap(DeckMemoryFiles.date(first.next))
    try await note(store, "New decision", at: 60)
    try await note(store, "Edited older note", body: "The decision changed today.", at: 61, original: 5)
    try await note(store, "New correction", body: "Finish the work before reporting.", type: .correction, at: 62, author: .person)
    try await note(store, "Too new for this window", at: 100)
    clock.set(base.addingTimeInterval(63))
    try await store.updateTopic(.lead("orchard"), title: "New topic", body: "Work moved on.")
    try await store.updateBoard(.init(id: "task:internal", kind: .task, stamp: .init(owner: .lead("orchard")),
                    title: "New work", doing: "Finishing the harvest"))
    let result = try await answer(store, since: cursor)
    for expected in ["New decision", "Edited older note", "New correction", "Finish the work before reporting.", "New topic", "New work"] {
      XCTAssertTrue(result.text.contains(expected), expected)
    }
    for absent in ["Old decision", "Exactly at the cursor", "Too new for this window"] { XCTAssertFalse(result.text.contains(absent), absent) }
    XCTAssertEqual(DeckMemoryFiles.date(result.next), base.addingTimeInterval(99))
    let empty = try await answer(store, since: try XCTUnwrap(DeckMemoryFiles.date(result.next)))
    XCTAssertTrue(empty.text.contains("Nothing changed"))
    XCTAssertEqual(empty.next, result.next)
  }

  func testSinceIncludesArchivesAndTopicClosuresUsingFileChangeTime() async throws {
    let (store, clock) = try await fixture()
    let old = try await note(store, "The withdrawn decision", at: 10)
    clock.set(base.addingTimeInterval(10))
    let topic = try await store.updateTopic(.lead("orchard"), title: "Completed harvest", body: "It is done.")
    try await store.archiveNote(id: old.id, reason: "archived")
    try await store.briefingFixtureNoteDate(old.id, at: base.addingTimeInterval(60))
    try await store.setTopic(.lead("orchard"), id: topic.id, open: false)
    try await store.briefingFixtureTopicTime(topic.owner, id: topic.id, at: base.addingTimeInterval(61))
    let result = try await answer(store, since: base.addingTimeInterval(49))
    XCTAssertTrue(result.text.contains("The withdrawn decision"))
    XCTAssertTrue(result.text.contains("archived"))
    XCTAssertTrue(result.text.contains("Completed harvest"))
    XCTAssertTrue(result.text.contains("closed"))
  }

  func testBoardOnlyArchivesAppearInOrderAndUseTheirArchiveDate() async throws {
    let (store, clock) = try await fixture()
    let owner = DeckMemoryStamp(owner: .lead("orchard"))
    clock.set(base.addingTimeInterval(10))
    try await store.updateBoard(.init(id: "single", kind: .task, stamp: owner, title: "Archived individually"))
    try await store.updateBoard(.init(id: "batch", kind: .session, stamp: owner, title: "Archived in batch"))
    let first = try await answer(store, at: 50)
    let since = try XCTUnwrap(DeckMemoryFiles.date(first.next))

    clock.set(base.addingTimeInterval(86_400))
    _ = try await store.archiveBoardRow(id: "single")
    clock.set(base.addingTimeInterval(86_500))
    try await store.writeBoard([], archive: ["batch"])
    let between = try await answer(store, since: since, at: 86_450)
    XCTAssertTrue(between.text.contains("Archived individually"))
    XCTAssertFalse(between.text.contains("Archived in batch"))

    let result = try await answer(store, since: since, at: 87_000)
    let single = try XCTUnwrap(result.text.range(of: "Archived individually"))
    let batch = try XCTUnwrap(result.text.range(of: "Archived in batch"))
    XCTAssertLessThan(batch.lowerBound, single.lowerBound)
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_GB_POSIX")
    format.dateFormat = "d MMM"
    let archiveDay = format.string(from: base.addingTimeInterval(86_400))
    XCTAssertTrue(result.text.contains("Archived individually (task, " + archiveDay + ")"))
    XCTAssertEqual(result.text.components(separatedBy: "(finished, off the board)").count - 1, 2)
  }

  func testCapAndMoreKeepEveryCharacterOfOversizedTopicAndStableNext() async throws {
    let (store, clock) = try await fixture()
    clock.set(base.addingTimeInterval(10))
    let body = "START-OF-LONG-TOPIC " + String(repeating: "🍎", count: 45_000) + " END-OF-LONG-TOPIC"
    try await store.updateTopic(.lead("orchard"), title: "Long topic", body: body)
    var page = try await answer(store, project: "Orchard")
    let next = page.next
    XCTAssertNotNil(page.more)
    var all = page.text, count = 1
    while let more = page.more, count < 10 {
      XCTAssertLessThanOrEqual(page.text.count, DeckMemoryBriefing.limit)
      page = try await answer(store, project: "Orchard", more: more, at: 110)
      XCTAssertEqual(page.next, next)
      all += page.text; count += 1
    }
    XCTAssertNil(page.more)
    XCTAssertLessThanOrEqual(page.text.count, DeckMemoryBriefing.limit)
    XCTAssertGreaterThan(count, 1)
    XCTAssertTrue(all.contains("START-OF-LONG-TOPIC"))
    XCTAssertTrue(all.contains("END-OF-LONG-TOPIC"))
    XCTAssertEqual(all.filter { $0 == "🍎" }.count, 45_000)
  }

  func testMoreRetainsSnapshotWhenStoreChangesBetweenPages() async throws {
    let (store, clock) = try await fixture()
    clock.set(base.addingTimeInterval(10))
    try await store.updateTopic(.lead("orchard"), title: "Long topic",
                  body: String(repeating: "before ", count: 6_000) + " ORIGINAL-END")
    let first = try await answer(store, project: "Orchard")
    var cursor = try XCTUnwrap(first.more)
    clock.set(base.addingTimeInterval(105))
    try await store.updateTopic(.lead("orchard"), title: "Long topic", body: "REPLACED-TOPIC")
    var rest = ""
    for _ in 0..<10 {
      let page = try await answer(store, project: "Orchard", more: cursor, at: 110)
      rest += page.text
      guard let more = page.more else { break }
      cursor = more
    }
    XCTAssertTrue(rest.contains("ORIGINAL-END"))
    XCTAssertFalse(rest.contains("REPLACED-TOPIC"))
  }

  func testRegistryNameWinsOverAnArchivedIDWithoutAMemoryCard() async throws {
    let (store, _) = try await fixture()
    try await note(store, "Archived orchard plan")
    let projects = [
      PROJProject(id: "orchard", name: "Orchard Archive", folders: []),
      PROJProject(id: "new-orchard", name: "Orchard", folders: [], lead: "agent:mira", leadName: "Mira")
    ]
    try await PROJRegisteredProjects.$scoped.withValue(projects) {
      let current = try await answer(store, project: "Orchard")
      XCTAssertTrue(current.text.contains("Nothing is kept in memory"))
      XCTAssertFalse(current.text.contains("Archived orchard plan"))
      let archived = try await answer(store, project: "Orchard Archive")
      XCTAssertTrue(archived.text.contains("Archived orchard plan"))
    }
  }

  func testProviderLaunchLabelCannotSelectAnotherProjectsBriefing() async throws {
    let (store, _) = try await fixture()
    try await note(store, "Orchard work log")
    try await note(store, "Harbour private plans", owner: .lead("harbour"))
    let root = try XCTUnwrap(folders.last)
    let orchard = root.appendingPathComponent("orchard")
    let alias = root.appendingPathComponent("alias")
    try FileManager.default.createDirectory(at: orchard, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: orchard)
    let projects = [
      PROJProject(id: "orchard", name: "Orchard", folders: [orchard.path]),
      PROJProject(id: "harbour", name: "Harbour", folders: [root.appendingPathComponent("harbour").path],
                  lead: "agent:noor", leadName: "Noor")
    ]
    let choice = try BackendAgentStartSelection(arguments: .object([.init("provider", .string("codex"))]), agents: [])
    let input = try choice.input(folder: alias.path, projectID: "harbour", specs: BackendTaskPersistence(directory: root))
    let session = BackendSessionMeta(id: "briefing-session", input: input,
                  spawn: .init(provider: "codex", command: "/bin/cat", args: [], path: "/usr/bin:/bin"))
    XCTAssertEqual(session.projectId, "harbour")
    let owners = BackendAGTMemoryOwners(projects: { projects }, agents: { [] }, taskAgent: { _ in nil })
    let owner = await owners.owner(input, session: session)
    XCTAssertEqual(owner.kind, .plain)
    XCTAssertEqual(owner.project, "orchard")

    let center = DeckMemoryCenter()
    let access = BackendDeckToolsAppAccess(
      caller: { _ in .init(kind: .session, sessionID: session.id) }, knownFolder: { _, path in path },
      session: { _, _ in .object([.init("cwd", .string(session.cwd)), .init("projectId", .string("harbour"))]) },
      runnableProject: { _, path in path }, rpc: { _ in throw NativeRPCError.invalidArguments("Unexpected RPC") },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let context = BackendMCPCallContext(sessionID: session.id, machineID: "", projectRoot: session.cwd,
                  attended: false, allowedTools: [DeckMemoryBriefing.wireName], allowedTiers: [.read], cancellation: .init())

    try await PROJRegisteredProjects.$scoped.withValue(projects) {
      for useResolver in [true, false] {
        if useResolver {
          // A cached owner from an older launch can still carry the misleading project label.
          center.setSessionResolver { _ in DeckMemorySessionBinding.stamp(session, owner: .init(kind: .plain, project: "harbour")) }
        } else {
          center.setSessionResolver(nil)
        }
        let caller = try await DeckMemoryTools.caller(access, context, memoryCenter: center)
        XCTAssertFalse(caller.seesAll)
        XCTAssertEqual(caller.stamp.project, "orchard")
        let only = try XCTUnwrap(caller.stamp.project)
        let briefing = try await answer(store, only: only)
        XCTAssertTrue(briefing.text.contains("Orchard work log"))
        XCTAssertFalse(briefing.text.contains("Harbour private plans"))
      }
    }
  }

  func testSessionScopeCannotReadOtherProjectOrReuseAllProjectsContinuation() async throws {
    let (store, clock) = try await fixture()
    clock.set(base.addingTimeInterval(10))
    try await store.updateTopic(.lead("harbour"), title: "Harbour plans", body: String(repeating: "Other work. ", count: 3_000))
    let mine = try await answer(store, only: "orchard")
    XCTAssertFalse(mine.text.contains("Harbour"))
    XCTAssertTrue(mine.text.contains("Orchard"))
    let since = try await answer(store, since: base.addingTimeInterval(5), only: "orchard")
    XCTAssertFalse(since.text.contains("Harbour plans"))
    do {
      _ = try await answer(store, project: "Harbour", only: "orchard")
      XCTFail("A session must not select another project")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "not-permitted") }
    let all = try await answer(store, project: "Harbour")
    let more = try XCTUnwrap(all.more)
    do {
      _ = try await answer(store, project: "Harbour", more: more, only: "orchard")
      XCTFail("A continuation must not widen a session's scope")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "bad-argument") }
    let absent = try await answer(store, only: "absent")
    XCTAssertFalse(absent.text.contains("Harbour"))
    XCTAssertFalse(absent.text.contains("Orchard"))
  }

  func testNoPathsEntityIDsSizesOrPrivatePartsInReadableText() async throws {
    let (store, clock) = try await fixture()
    let uuid = "12345678-1234-1234-1234-123456789abc"
    let files = #"/Users/example/Work/report.md src/main.swift C:\Work\report.md ./notes/latest.md file:///tmp/test.md"#
    let raw = files + " session:" + uuid + " n-20261216-abcd1234 42 KB [Review](src/review.md)\n<private>Do not share this paragraph.</private>"
    try await store.saveCard(.project("orchard"), text: "# Orchard\n" + raw)
    clock.set(base.addingTimeInterval(10))
    try await store.updateTopic(.lead("orchard"), title: "Progress " + uuid, body: raw)
    try await note(store, "The decision " + uuid, body: raw)
    try await store.updateBoard(.init(id: "session:" + uuid, kind: .session, stamp: .init(owner: .lead("orchard"), session: uuid),
                    title: "Work " + uuid, doing: raw))
    let result = try await answer(store, project: "Orchard")
    for forbidden in ["/Users/", "src/", "C:\\", "./notes/", "file://", uuid, "n-20261216-abcd1234", "42 KB", "Do not share this paragraph."] {
      XCTAssertFalse(result.text.contains(forbidden), forbidden)
    }
    XCTAssertTrue(result.text.contains("Review"))
    XCTAssertFalse(result.text.contains("session:"))
  }

  func testCompletedSecondWatermarkDefersCurrentSecondWithoutLosingIt() async throws {
    let (store, _) = try await fixture()
    try await note(store, "Saved after the first read", at: 50)
    let first = try await answer(store, at: 50.9)
    XCTAssertFalse(first.text.contains("Saved after the first read"))
    XCTAssertEqual(DeckMemoryFiles.date(first.next), base.addingTimeInterval(49))
    let second = try await answer(store, since: try XCTUnwrap(DeckMemoryFiles.date(first.next)), at: 52)
    XCTAssertTrue(second.text.contains("Saved after the first read"))
  }

  func testMalformedExpiredAndFutureCursorsFailClearly() async throws {
    let (store, clock) = try await fixture()
    do {
      _ = try await answer(store, more: "not-a-continuation")
      XCTFail("Malformed cursor must fail")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "bad-argument") }
    do {
      _ = try await answer(store, since: base.addingTimeInterval(200))
      XCTFail("Future cursor must fail")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "bad-argument") }
    clock.set(base.addingTimeInterval(10))
    try await store.updateTopic(.lead("orchard"), title: "Long topic", body: String(repeating: "detail ", count: 5_000))
    let page = try await answer(store, project: "Orchard")
    do {
      _ = try await answer(store, project: "Orchard", more: try XCTUnwrap(page.more), at: 1_100)
      XCTFail("Expired cursor must request a fresh briefing")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "bad-argument") }
  }

  func testPlainTextReplyKeepsBriefingAndCursorsWithoutStructuredOverride() {
    let text = "Project briefing\nMira is finishing the harvest.\nMore: continuation\nNext: next-check"
    let answer = DeckMemoryBriefing.Answer(text: text, next: "next-check", more: "continuation")
    let reply = DeckMemoryBriefing.reply(answer)
    XCTAssertNil(reply.structuredContent, "Cursor-only structured content would replace the briefing in mcpPolicy")
    XCTAssertEqual(reply.content.first?["text"].string, text)
    XCTAssertFalse(reply.isError)
  }

  func testReadMetadataAndSessionGrantExposeTheSameOneTool() throws {
    struct Unused: Error {}
    let access = BackendDeckToolsAppAccess(
      caller: { _ in throw Unused() }, knownFolder: { _, _ in throw Unused() }, session: { _, _ in throw Unused() },
      runnableProject: { _, _ in throw Unused() }, rpc: { _ in throw Unused() },
      authorize: { _, _, _, _, _, _ in throw Unused() }, record: { _, _, _, _ in throw Unused() })
    let tools = try DeckMemoryBriefing.definitions(access: access)
    XCTAssertEqual(tools.count, 1)
    let tool = try XCTUnwrap(tools.first)
    XCTAssertEqual(tool.id, "memory.briefing")
    XCTAssertEqual(tool.wireName, "memory_briefing")
    XCTAssertEqual(tool.tier, .read)
    XCTAssertFalse(tool.title.isEmpty)
    XCTAssertTrue(tool.description.hasPrefix("Call first in any conversation about the person's projects"))
    XCTAssertEqual(tool.advertisedValue["annotations"]["readOnlyHint"], .bool(true))
    XCTAssertTrue(BackendUIGMemoryDiscovery.showsTool(tool))
    // Since 16 Dec the briefing belongs to a key that stands in for Hoot (release grant "agent-door").
    XCTAssertFalse(tool.visible(to: nil, caller: .init(kind: .key, tiers: [.read])))
    XCTAssertTrue(tool.visible(to: nil, caller: .init(kind: .key, tiers: [.read, .act, .alter], keyID: "door", askFirst: false, agentDoor: true)))
    XCTAssertTrue(tool.visible(to: nil, caller: .local))
    XCTAssertTrue(DeckMemoryTools.sessionToolNames.contains(tool.wireName))
    XCTAssertTrue(BackendOrdinarySessionToolGrant.names.contains(tool.wireName))
    XCTAssertTrue(BackendHootChatCLI.readOnlyDeckTools.contains(tool.wireName))
    XCTAssertLessThan(BackendDeckCoreCatalogueRules.estimateTokens(tool.advertisedValue.compact), 600)
    try BackendDeckCoreCatalogueSchema.check(schema: tool.inputSchema, arguments: .object([]))
    for name in ["project", "since", "more"] { XCTAssertEqual(tool.inputSchema["properties"][name]["type"], .string("string")) }
  }
}

private extension DeckMemoryStore {
  // The file's timestamp normally supplies `updated`. Deterministic fixture dates
  // cover backdated notes and the topic-close case without sleeps or file watchers.
  func briefingFixtureNoteDate(_ id: String, at: Date) throws {
    try db.run("UPDATE notes SET updated = ? WHERE id = ?", [.date(at), .text(id)])
  }
  func briefingFixtureTopicTime(_ owner: DeckMemoryOwner, id: String, at: Date) throws {
    try db.run("UPDATE topics SET mtime = ? WHERE owner = ? AND id = ?", [.date(at), .text(owner.key), .text(id)])
  }
}
