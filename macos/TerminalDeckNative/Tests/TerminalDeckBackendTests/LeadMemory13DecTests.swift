import Foundation
import Testing
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

// Lead and Hoot memory preserve decisions and corrections after chat compaction.

// MARK: G1 — the compaction's hand-over is not replaced before the chat reads it

@Suite("Lead memory G1: a compaction's start text survives a memory change", .serialized)
struct LeadMemoryCompactHandoverTests {
    final class CenterBox: @unchecked Sendable { var center: DeckMemorySessionCenter? }

    @Test func aMemoryChangeWhileTheChatCompactsKeepsTheCompactionsStartText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-g1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let transcript = root.appendingPathComponent("conversation.jsonl")
        try Data(("{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"Never move drafts into the archive.\"}}\n"
            + "{\"type\":\"assistant\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Understood: keep drafts where they are.\"}]}}\n").utf8)
            .write(to: transcript)
        let manager = BackendPTYManager(inheritedEnvironment: ["HOME": root.path, "PATH": "/usr/bin:/bin"], onEvent: { _ in })
        let session = try manager.create(.init(cwd: root.path, provider: "claude"),
            spawn: .init(provider: "claude", command: "/bin/cat", args: [], path: "/usr/bin:/bin"))
        defer { manager.kill(session.id) }
        var services = DeckMemorySessionServices.files(memoryRoot: { root })
        services.owner = { _, _ in DeckMemorySessionOwner(kind: .lead, id: "p", name: "Lead", project: "p", memoryOn: true) }
        services.startContext = { _, _, reason, last in "reason:" + reason + "\n" + last.map { $0.role + ": " + $0.text }.joined(separator: "\n") }
        services.promptLines = { _, _ in "" }
        services.turnEnded = { _ in }; services.activity = { _ in }; services.saveTopics = { _, _ in }
        let center = DeckMemorySessionCenter(dataRoot: root, manager: manager, services: services)
        try center.start(); defer { center.stop() }
        await center.started(session, input: .init(cwd: root.path, provider: "claude"))
        let folder = DeckMemorySessionHook.session(center.root, session.id)
        let start = folder.appendingPathComponent("start.md")
        func shown() -> String { (try? String(contentsOf: start, encoding: .utf8)) ?? "" }
        #expect(shown().hasPrefix("reason:start"))

        func send(_ number: Int, _ name: String) throws {
            let event = "{\"event\":\"\(name)\",\"session\":\"\(session.id)\",\"name\":\"\(name)\",\"at\":\(Date().timeIntervalSince1970),"
                + "\"input\":{\"transcript_path\":\"\(transcript.path)\",\"trigger\":\"auto\",\"source\":\"compact\"}}"
            let events = DeckMemorySessionHook.events(center.root)
            try FileManager.default.createDirectory(at: events, withIntermediateDirectories: true)
            try Data(event.utf8).write(to: events.appendingPathComponent(String(format: "%04d-", number) + name + ".json"))
        }
        try send(1, "pre-compact")
        let ack = folder.appendingPathComponent("ack-pre-compact")
        for _ in 0..<80 where !FileManager.default.fileExists(atPath: ack.path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: ack.path))
        #expect(shown().hasPrefix("reason:compact") && shown().contains("Never move drafts into the archive."))

        // 32 of 32 real compactions: the snapshot topic (or a helper note) changed the memory a moment later and its
        // rebuild laid the plain start text down again before the compacted chat printed it.
        await center.memoryChanged(DeckMemoryChange(area: .topics))
        #expect(shown().hasPrefix("reason:compact"), "the compaction's own start text stays until the chat has read it")
        #expect(shown().contains("user: Never move drafts into the archive.") && shown().contains("assistant: Understood: keep drafts where they are."))

        // The compacted chat starts and prints it; from then on a change lays down the plain start text again.
        try send(2, "session-start")
        var plain = false
        for _ in 0..<80 {
            await center.memoryChanged(DeckMemoryChange(area: .topics))
            if shown().hasPrefix("reason:start") { plain = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(plain, "after the hand-over, a memory change writes the ordinary start text")
    }

    @Test func theLastMessagesShareTheHookLimitNewestFirst() {
        let long = String(repeating: "word ", count: 200)
        let block = DeckMemorySessionBinding.lastMessagesBlock((1...6).map { (role: $0 % 2 == 1 ? "user" : "assistant", text: "\($0) " + long) }) ?? ""
        #expect(block.count <= DeckMemorySessionBinding.compactMessagesBudget + 100)
        #expect(block.contains("**You:** 6 "), "the newest message is always kept")
        #expect(!block.contains("**User:** 1 "), "the oldest goes first")
        #expect(DeckMemorySessionBinding.lastMessagesBlock([]) == nil)
    }
}

// MARK: G2 — a clean or compacted desk gets the person's own corrections and rules

final class LeadMemoryOpeningTests: XCTestCase {
    func testTheOpeningCarriesThePersonsCorrectionsNewestFirstAndKeepsThemLongest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("td-g2-" + UUID().uuidString).resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await DeckMemoryStore.open(root: root, dataRoot: nil, embedder: nil, watch: false)
        let owner = DeckMemoryOwner.lead("deckx")
        var template = try await store.template(.lead)
        template.card = "# Lead\n\n## Top rules\n- Report in three lines.\n"
        _ = try await store.saveTemplate(template)
        _ = try await store.saveCard(owner, text: "# Lead of Deckx\n\n## Top rules\n- Check facts at the source.\n\n## Notes\n" + String(repeating: "Own detail line.\n", count: 20))
        _ = try await store.saveCard(.project("deckx"), text: "# Deckx\n\n" + String(repeating: "Project detail line.\n", count: 60))
        _ = try await store.updateTopic(owner, title: "Seat-wide topic", body: String(repeating: "Where the seat stands. ", count: 40), stamp: nil)
        _ = try await store.updateTopic(owner, title: "Current job", body: String(repeating: "The job's own topic. ", count: 12), stamp: .init(owner: owner, job: "Current job"))
        for index in 1...12 {
            _ = try await store.updateBoard(.init(id: "session:b\(index)", kind: .session, stamp: .init(owner: owner, session: "b\(index)"),
                                                  title: "Job \(index)", doing: String(repeating: "working ", count: 12)))
        }
        let day: TimeInterval = 86_400, base = Date(timeIntervalSince1970: 1_796_000_000)   // late Nov 2026
        // The helper's own title and retelling are never shown as the person's words (16 Dec): each line is headed by what the
        // person said. "Plain English" is stored the old way (quote and retelling in one text); the newest replaces a note.
        let said: [(helper: String, type: DeckMemoryNoteType, words: String, body: String?)] = [
            ("Never archive drafts", .correction, "never move drafts into the archive, keep them visible", nil),
            ("Plain English", .preference, "plain words, two short lists",
             "The person, 30 Nov 2026: “plain words, two short lists”\n\nThe helper's retelling."),
            ("Proof first", .correction, "send the proof first, then the summary", nil),
            ("Show recent items", .preference, "open the library and show recent items", nil),
            ("Confirm before archiving", .correction, "only archive when I confirm it myself", nil),
        ]
        let replaced = try await store.addNote(.init(title: "Archive on Fridays", body: "archive the drafts every Friday", type: .correction,
                                                     stamp: .init(owner: owner), source: "helper", validFrom: base.addingTimeInterval(-day), author: .person))
        for (index, note) in said.enumerated() {
            _ = try await store.addNote(.init(title: note.helper, body: note.body ?? note.words, type: note.type, stamp: .init(owner: owner),
                                              supersedes: index == said.count - 1 ? replaced.id : nil, source: "helper",
                                              validFrom: base.addingTimeInterval(Double(index) * day), author: .person))
        }
        _ = try await store.addNote(.init(title: "Agent decision", body: "The helper decided to batch builds.", type: .decision,
                                          stamp: .init(owner: owner), source: "helper", author: .agent))
        _ = try await store.addNote(.init(title: "Agent correction", body: "An agent corrected itself.", type: .correction,
                                          stamp: .init(owner: owner), source: "helper", author: .agent))

        let whole = try await DeckMemoryBrief.opening(store, owner: owner, job: "Current job")
        XCTAssertTrue(whole.text.contains("## The person's corrections and rules, in their own words (newest first)"))
        for note in said {
            XCTAssertTrue(whole.text.contains("- " + note.words + " ("), note.words)
            XCTAssertFalse(whole.text.contains(note.helper), "the helper's title is not the person's words: " + note.helper)
        }
        XCTAssertFalse(whole.text.contains("The helper's retelling.")); XCTAssertFalse(whole.text.contains("Replaces [["))
        XCTAssertFalse(whole.text.contains("every Friday"), "a replaced correction is not handed over")
        XCTAssertFalse(whole.text.contains("Agent decision")); XCTAssertFalse(whole.text.contains("Agent correction"), "only the person's own")
        XCTAssertTrue(whole.text.contains("memory_search first"), "an old decision is searched, not recalled")
        let newest = Array(said.map(\.words).reversed())
        let order = newest.compactMap { whole.text.range(of: "- " + $0 + " (")?.lowerBound }
        XCTAssertEqual(order.count, 5); XCTAssertEqual(order, order.sorted(), "newest first")

        // Shortened step by step: board rows, the seat-wide topic and the project's card go before any of the person's
        // words; the newest three stay until the job's own topic has gone; a newer one never goes before an older one;
        // the top rules never go. The files-only source (startup, before the store is open) gives the same text.
        var sawOlderGoFirst = false, sawJobTopicGoBeforeNewest = false
        for limit in stride(from: whole.text.count / 100 * 100, through: 900, by: -25) {
            let fitted = try await DeckMemoryBrief.opening(store, owner: owner, job: "Current job", limit: limit)
            let text = fitted.text
            let kept = newest.map { text.contains("- " + $0 + " (") }
            XCTAssertTrue(text.contains("- Check facts at the source.") && text.contains("- Report in three lines."), "top rules at \(limit)")
            if let firstGone = kept.firstIndex(of: false) {
                XCTAssertFalse(kept[firstGone...].contains(true), "newest kept longest at \(limit)")
                XCTAssertFalse(text.contains("## The board") || text.contains("Where the seat stands.") || text.contains("## The project's card"),
                               "the person's words go last at \(limit)")
                if firstGone < DeckMemoryBrief.personNotesKept { XCTAssertFalse(text.contains("The job's own topic."), "the job's topic goes first at \(limit)") }
                if firstGone >= DeckMemoryBrief.personNotesKept, text.contains("The job's own topic.") { sawOlderGoFirst = true }
            }
            if !text.contains("The job's own topic."), kept.prefix(DeckMemoryBrief.personNotesKept).allSatisfy({ $0 }) { sawJobTopicGoBeforeNewest = true }
            if limit % 100 == 0 {
                XCTAssertEqual(DeckMemorySessionFiles.opening(owner, job: "Current job", limit: limit, root: root), fitted, "files = store at \(limit)")
            }
        }
        XCTAssertTrue(sawOlderGoFirst, "a size where the older corrections had gone and the job's topic was still there")
        XCTAssertTrue(sawJobTopicGoBeforeNewest, "a size where the job's topic had gone and the newest three were still there")
        XCTAssertEqual(DeckMemorySessionFiles.opening(owner, job: "Current job", limit: nil, root: root), whole)
        await store.close()
    }
}

// MARK: G3 — a correction or a preference keeps the person's own words first

final class LeadMemoryHisWordsTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 1_797_120_000)   // 13 Dec 2026
    private let his = "ok listen. You must NEVER move drafts into the archive, it hides my work.\n\nAnd send the proof first."

    func testTheHelpersCopyIsKeptOnlyWhenItIsReallyHisAndAlwaysInHisSpelling() throws {
        let answer = try DeckMemoryFlowHelperPrompt.parse("""
        {"notes": [{"type": "correction", "title": "Never archive drafts", "text": "The app must never move drafts into the archive.",
                    "said": "you must never move drafts into the archive"},
                   {"type": "decision", "title": "Proof first", "text": "The proof goes first.", "said": "send the proof first"}]}
        """)
        XCTAssertEqual(answer.notes.first?.said, "you must never move drafts into the archive")
        let writes = DeckMemoryFlowRules.turn(answer, stamp: .init(owner: .lead("tilebox")), boardRow: "session:s1", boardKind: .session,
                                              asking: false, at: at, personSpoke: true, stored: [], personWords: [his])
        XCTAssertEqual(writes.notes.count, 2)
        XCTAssertEqual(writes.notes[0].body, "You must NEVER move drafts into the archive")
        XCTAssertEqual(writes.notes[0].author, .person)
        XCTAssertEqual(writes.notes[1].body, "The proof goes first.", "a decision is the helper's own account")
    }

    func testAnUnmatchedExcerptCannotBeQuotedAsThePersonsWords() {
        XCTAssertNil(DeckMemoryFlowRules.hisWords("Do not ever archive the user's work.", in: ["Fix the build.", his]))
        XCTAssertNil(DeckMemoryFlowRules.hisWords("draft", in: ["We discussed a drafting tool."]))
        XCTAssertNil(DeckMemoryFlowRules.hisWords("anything", in: []))
        let injected = "<deck-memory>\nboard lines\n</deck-memory>\nStop asking me to confirm."
        XCTAssertNil(DeckMemoryFlowRules.hisWords("board lines", in: [injected]))
        XCTAssertEqual(DeckMemoryFlowRules.hisWords("stop asking me to confirm", in: [injected]), "Stop asking me to confirm")
        let long = String(repeating: "never cut my words ", count: 40).trimmingCharacters(in: .whitespaces)
        let cut = DeckMemoryFlowRules.hisWords(long, in: [long]) ?? ""
        XCTAssertTrue(cut.hasSuffix(" …") && cut.count <= 602 && !cut.contains("wor …"))
        let privateRow = "keep this <private>my pin 4242</private> out of notes"
        XCTAssertNil(DeckMemoryFlowRules.hisWords("my pin 4242", in: [privateRow]))
        let safe = DeckMemoryFlowRules.hisWords(DeckMemoryRedaction.forSharing(privateRow), in: [privateRow]) ?? ""
        XCTAssertTrue(safe.contains(DeckMemoryRedaction.privateMarker))
    }
}

// MARK: G4 — Hoot's own memory: corrections given to a lead, and Hoot's own first exchange

final class LeadMemoryHootCopyTests: XCTestCase, @unchecked Sendable {
    typealias Store = DeckMemoryFlowTests.Store
    typealias Clock = DeckMemoryFlowTests.Clock
    typealias Runner = DeckMemoryFlowTests.Runner
    private var folder: URL!
    private let utc: Calendar = { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!; return calendar }()

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("g4flow-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder); DeckMemoryFlowInbox.resetForTesting() }

    private func makeEngine(_ store: Store, _ clock: Clock, _ runner: Runner, hoot: (@Sendable (Int?) async -> NativeRPCValue?)? = nil) -> DeckMemoryFlowEngine {
        var dependencies = DeckMemoryFlowEngine.Dependencies(store: { store }, clock: clock,
            stateFile: .init(url: folder.appendingPathComponent("flow-state.json")), runner: runner,
            installedAIs: { ["claude"] }, session: { id in .init(id: id, title: "Tilebox", provider: "claude", project: "tilebox") }, calendar: utc)
        if let hoot { dependencies.hootRead = hoot }
        dependencies.projectName = { $0 == "tilebox" ? "Tilebox" : nil }
        dependencies.helperFolder = "/data/deck-memory/helper"
        return DeckMemoryFlowEngine(dependencies)
    }

    func testAPersonsCorrectionToALeadIsAlsoANewNoteInHootsOwnFolder() async throws {
        let clock = Clock(), store = Store(now: { Date(timeIntervalSince1970: clock.now() / 1000) })
        await store.set("0", DeckMemoryFlowKeys.tidyOn)
        let runner = Runner([.success("""
        {"notes": [{"type": "correction", "title": "Never archive drafts", "text": "The app never moves drafts into the archive.",
                    "said": "You must NEVER move drafts into the archive"},
                   {"type": "decision", "title": "Proof first", "text": "The proof goes out before the summary."}]}
        """)])
        let engine = makeEngine(store, clock, runner)
        await engine.start()
        engine.post(.signal(.sessionTurnEnded(.init(sessionID: "s1", provider: "claude", owner: .init(kind: "lead", id: "tilebox", name: "Tilebox lead", project: "tilebox"),
            projectID: "tilebox", conversationID: "conv-s1", prompt: "No. You must NEVER move drafts into the archive. Send the proof first.",
            lastAnswer: "Understood.", title: "Tilebox", at: clock.now(), source: "hook"))))
        await engine.settle()
        clock.advance(20_001); await engine.settle()

        let notes = await store.notes
        let lead = notes.filter { $0.labels.owner == .lead("tilebox") }, hoot = notes.filter { $0.labels.owner == .hoot }
        // 16 Dec: a correction is titled with the person's own words, never with the helper's title.
        XCTAssertEqual(lead.map(\.title), ["You must NEVER move drafts into the archive", "Proof first"])
        XCTAssertEqual(hoot.map(\.title), ["You must NEVER move drafts into the archive"], "only the person's own correction or rule is copied; a decision stays with the lead")
        XCTAssertEqual(hoot.first?.author, .person); XCTAssertEqual(hoot.first?.type, .correction)
        XCTAssertNil(hoot.first?.supersedes, "a copy never replaces anything of Hoot's")
        XCTAssertEqual(hoot.first?.labels.project, "tilebox"); XCTAssertEqual(hoot.first?.diaryRange, lead.first?.diaryRange)
        XCTAssertEqual(hoot.first?.body, "You must NEVER move drafts into the archive")
        let status = await engine.status()
        XCTAssertTrue(status.lastRuns.contains { $0.summary.contains("1 copied to Hoot") }, status.lastRuns.map(\.summary).joined(separator: " | "))
        await engine.stop()
    }

    func testThanksCannotTurnAHelperGuessIntoAPersonalPreferenceOrHootCopy() async throws {
        let clock = Clock(), store = Store(now: { Date(timeIntervalSince1970: clock.now() / 1000) })
        await store.set("0", DeckMemoryFlowKeys.tidyOn)
        let runner = Runner([.success("""
        {"notes": [{"type": "preference", "title": "Prefer late releases", "text": "All releases should happen at midnight.",
                    "said": "Always release at midnight"}]}
        """)])
        let engine = makeEngine(store, clock, runner)
        await engine.start()
        engine.post(.signal(.sessionTurnEnded(.init(sessionID: "s1", provider: "claude", owner: .init(kind: "lead", id: "tilebox", name: "Lead", project: "tilebox"),
            projectID: "tilebox", conversationID: "conv-s1", prompt: "Thanks", lastAnswer: "You're welcome.", title: "Lead",
            at: clock.now(), source: "hook"))))
        await engine.settle()
        clock.advance(20_001); await engine.settle()

        let notes = await store.notes
        let suggestion = try XCTUnwrap(notes.first)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(suggestion.labels.owner, .lead("tilebox"))
        XCTAssertEqual(suggestion.type, "suggestion")
        XCTAssertEqual(suggestion.author, .agent)
        XCTAssertEqual(suggestion.body, "All releases should happen at midnight.")
        await engine.stop()
    }

    func testTidyUpCannotTurnAnUnmatchedGuessIntoAPersonalCorrection() async throws {
        let clock = Clock(), store = Store(now: { Date(timeIntervalSince1970: clock.now() / 1000) })
        await store.set("0", DeckMemoryFlowKeys.tidyOn)
        let runner = Runner([.success("{}"), .success("""
        {"missed": [{"type": "correction", "title": "Release at midnight", "text": "Always release at midnight."}]}
        """)])
        let engine = makeEngine(store, clock, runner)
        await engine.start()
        engine.post(.signal(.sessionTurnEnded(.init(sessionID: "s1", provider: "claude", owner: .init(kind: "lead", id: "tilebox", name: "Lead", project: "tilebox"),
            projectID: "tilebox", conversationID: "conv-s1", prompt: "No, thanks.", lastAnswer: "Understood.", title: "Lead",
            at: clock.now(), source: "hook"))))
        await engine.settle()
        clock.advance(20_001); await engine.settle()
        _ = await engine.runTidy(.lead("tilebox"))
        let notes = await store.notes
        XCTAssertEqual(notes.map(\.type), ["suggestion"])
        XCTAssertEqual(notes.map(\.author), [.agent])
        await engine.stop()
    }

    func testTheFirstExchangeOfANewHootChatIsReadButAnOlderChatIsNot() async throws {
        let clock = Clock(), store = Store(now: { Date(timeIntervalSince1970: clock.now() / 1000) })
        await store.set("0", DeckMemoryFlowKeys.tidyOn)
        let started = clock.now()
        func event(_ sequence: Int, _ kind: HootChatKind, conversation: String, turn: String, at: Double, _ value: NativeRPCValue = .null) -> NativeRPCValue {
            HootChatEvent(conversationID: conversation, turnID: turn, sequence: sequence, provider: .claude,
                          record: .init(kind, id: kind == .user ? turn : "m-" + turn, value: value), at: at).wireValue
        }
        func text(_ value: String) -> NativeRPCValue { .object([.init("text", .string(value))]) }
        final class Chat: @unchecked Sendable {
            let lock = NSLock(); var snapshot: NativeRPCValue = .null
            func set(_ value: NativeRPCValue) { lock.withLock { snapshot = value } }
            func get() -> NativeRPCValue { lock.withLock { snapshot } }
        }
        let chat = Chat()
        // A chat from before the memory existed (a day before this run): kept in the diary, never sent to the helper.
        chat.set(.object([.init("conversationId", .string("old")), .init("busy", .bool(false)), .init("hasMore", .bool(false)),
            .init("events", .array([event(1, .user, conversation: "old", turn: "t1", at: started - 86_400_000, text("Old chat question.")),
                                    event(2, .message, conversation: "old", turn: "t1", at: started - 86_399_000, text("Old answer.")),
                                    event(3, .completed, conversation: "old", turn: "t1", at: started - 86_398_000)]))]))
        let runner = Runner([.success("""
        {"notes": [{"type": "correction", "title": "Hoot answers in plain English", "text": "Hoot answers in short plain English.",
                    "said": "answer me in short plain English"}]}
        """)])
        let engine = makeEngine(store, clock, runner, hoot: { _ in chat.get() })
        await engine.start()
        engine.hootChanged(); await engine.settle()
        clock.advance(20_001); await engine.settle()
        XCTAssertTrue(runner.asked.isEmpty, "a chat older than the memory is not read")

        // A new chat: its very first exchange is read.
        chat.set(.object([.init("conversationId", .string("new")), .init("busy", .bool(false)), .init("hasMore", .bool(false)),
            .init("events", .array([event(1, .user, conversation: "new", turn: "t1", at: clock.now(), text("No, answer me in short plain English.")),
                                    event(2, .message, conversation: "new", turn: "t1", at: clock.now() + 1_000, text("Understood.")),
                                    event(3, .completed, conversation: "new", turn: "t1", at: clock.now() + 2_000)]))]))
        engine.hootChanged(); await engine.settle()
        clock.advance(20_001); await engine.settle()
        XCTAssertEqual(runner.asked.count, 1)
        // The part the helper reads for notes (the rows before it are shown only for reference, in part 2).
        let prompt = runner.asked.first?.prompt ?? ""
        let part = prompt.range(of: "PART 1.").flatMap { start in prompt.range(of: "PART 2.").map { String(prompt[start.upperBound..<$0.lowerBound]) } } ?? ""
        XCTAssertTrue(part.contains("No, answer me in short plain English."))
        XCTAssertFalse(part.contains("Old chat question."), "the older chat is not read for notes")
        let notes = await store.notes
        XCTAssertEqual(notes.map(\.title), ["answer me in short plain English"])
        XCTAssertEqual(notes.first?.labels.owner, .hoot); XCTAssertEqual(notes.first?.author, .person)
        await engine.stop()
    }

    func testOnAFirstStartTheFirstExchangeIsReadToo() async throws {
        // No Hoot position stored yet and the chat's first exchange comes after the app started.
        let clock = Clock(), store = Store(now: { Date(timeIntervalSince1970: clock.now() / 1000) })
        await store.set("0", DeckMemoryFlowKeys.tidyOn)
        let runner = Runner([])
        let at = clock.now() + 5_000
        let snapshot = NativeRPCValue.object([.init("conversationId", .string("c")), .init("busy", .bool(false)), .init("hasMore", .bool(false)),
            .init("events", .array([
                HootChatEvent(conversationID: "c", turnID: "t1", sequence: 1, provider: .claude, record: .init(.user, id: "t1", value: .object([.init("text", .string("Remember: Proof first."))])), at: at).wireValue,
                HootChatEvent(conversationID: "c", turnID: "t1", sequence: 2, provider: .claude, record: .init(.message, id: "m1", value: .object([.init("text", .string("Noted."))])), at: at + 1).wireValue,
                HootChatEvent(conversationID: "c", turnID: "t1", sequence: 3, provider: .claude, record: .init(.completed, id: "", value: .null), at: at + 2).wireValue]))])
        let engine = makeEngine(store, clock, runner, hoot: { _ in snapshot })
        await engine.start()
        clock.advance(5_000)
        engine.hootChanged(); await engine.settle()
        clock.advance(20_001); await engine.settle()
        XCTAssertEqual(runner.asked.count, 1, "the first exchange is not skipped")
        XCTAssertTrue(runner.asked.first?.prompt.contains("Remember: Proof first.") == true)
        await engine.stop()
    }
}
