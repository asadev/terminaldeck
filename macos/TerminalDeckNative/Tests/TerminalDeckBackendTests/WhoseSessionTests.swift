import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 26 Dec, his rule: a connected agent never types into, stops or renames a session he started himself, and it never
/// blocks his own order.
final class WhoseSessionTests: XCTestCase {
    typealias V = NativeRPCValue
    private func o(_ fields: [(String, V)]) -> V { BackendDeckCoreCatalogueRules.object(fields) }
    private func key(_ id: String = "lark", tiers: Set<BackendMCPTier> = [.read, .act, .alter]) -> BackendDeckCoreSecurityCaller {
        .init(kind: .key, tiers: tiers, keyID: id, keyName: "Lark", askFirst: false, agentDoor: true)
    }
    private func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WhoseSessionTests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }
    private struct Rig {
        let control: BackendDeckCoreSecurityControl, log: BackendDeckCoreSecurityActionLog
        let seen: BackendDeckCoreSecurityTestBox<[V]>, asks: BackendDeckCoreSecurityTestBox<Bool>, rows: BackendDeckCoreSecurityTestBox<[V]>
    }
    private func rig(_ directory: URL) async throws -> Rig {
        let seen = BackendDeckCoreSecurityTestBox<[V]>([]), asks = BackendDeckCoreSecurityTestBox(false), gate = BackendDeckCoreSecurityTestBox<BackendDeckCoreSecurityControl?>(nil)
        let rows = BackendDeckCoreSecurityTestBox<[V]>([o([("id", .string("his")), ("title", .string("Harvest")), ("tabKey", .string("tab-his"))])])
        func tool(_ id: String, tier: BackendMCPTier, raises: Bool = false, starts: Bool = false) throws -> BackendDeckCoreSecurityToolPolicy {
            let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"), description: "Fixture.",
                inputSchema: o([("type", .string("object")), ("properties", o([("sessionId", o([("type", .string("string"))]))]))]), tier: tier)
            return .init(tool: spec, summary: { _, _ in "Do " + id }, run: { args, context in
                if raises { _ = try await XCTUnwrap(gate.get()).prepareEffect(context: context, tool: id, arguments: args, tier: .act, sentence: "Change it", ownerMustAnswer: false) }
                if starts { context.noteStarted("own"); rows.edit { $0.append(BackendDeckCoreCatalogueRules.object([("id", .string("own")), ("title", .string("Mine")), ("tabKey", .string("tab-own"))])) } }
                seen.edit { $0.append(args) }
                return .init(value: .bool(true))
            })
        }
        let log = BackendDeckCoreSecurityActionLog(directory: directory.appendingPathComponent("actions"))
        let control = try BackendDeckCoreSecurityControl(log: log, consent: .init(ask: { _ in XCTFail("nothing asks"); return false }), policies: [
            tool("sessions.start", tier: .act, starts: true), tool("sessions.send", tier: .act), tool("sessions.rename", tier: .act),
            tool("sessions.stop", tier: .act), tool("sessions.chat", tier: .read, raises: true), tool("lead.answer", tier: .act)], checkArguments: { _, _ in })
        gate.set(control); addTeardownBlock { gate.set(nil) }
        await control.keepStarters(in: directory)
        await control.setKeySupport(.init(session: { id in rows.get().first { $0["id"].string == id || $0["tabKey"].string == id } }, waitsFor: { key, session in asks.get() && key == "lark" && session == "his" }))
        return .init(control: control, log: log, seen: seen, asks: asks, rows: rows)
    }

    func testAKeyLeavesHisSessionAloneUnlessHeAskedForIt() async throws {
        let rig = try await rig(try directory())
        for name in ["sessions_send", "sessions_rename", "sessions_stop"] {
            let refused = await rig.control.call(name: name, arguments: o([("sessionId", .string("his"))]), options: .init(caller: key()))
            XCTAssertEqual(refused.refusal, .notPermitted, name)
            XCTAssertTrue(refused.error?.contains("“Harvest” was not started by you") == true && refused.error?.contains("askedByOwner") == true, refused.error ?? "")
        }
        XCTAssertTrue(rig.seen.get().isEmpty)
        let asked = await rig.control.call(name: "sessions_rename", arguments: o([("sessionId", .string("his")), ("askedByOwner", .string("rename it to Orchard"))]), options: .init(caller: key()))
        XCTAssertTrue(asked.ok, asked.error ?? "")
        XCTAssertEqual(rig.seen.get(), [o([("sessionId", .string("his"))])], "the tool never sees the extra argument")
        let row = await rig.log.tail().last ?? .null
        XCTAssertTrue(row["detail"].string?.contains("the owner asked: rename it to Orchard") == true, row.compact)
    }

    /// A tool listed as reading that says something only inside its own work.
    func testAChatMessageIsHeldTheSameWayAndAnAnswerIsFree() async throws {
        let rig = try await rig(try directory())
        let say = o([("sessionId", .string("his")), ("do", .string("say"))])
        let refused = await rig.control.call(name: "sessions_chat", arguments: say, options: .init(caller: key()))
        XCTAssertFalse(refused.ok); XCTAssertTrue(rig.seen.get().isEmpty)
        rig.asks.set(true)
        let answer = await rig.control.call(name: "sessions_chat", arguments: say, options: .init(caller: key())); XCTAssertTrue(answer.ok, answer.error ?? "")
        let rename = await rig.control.call(name: "sessions_rename", arguments: o([("sessionId", .string("his"))]), options: .init(caller: key()))
        XCTAssertEqual(rename.refusal, .notPermitted, "an answer, not everything")
        let lead = await rig.control.call(name: "lead_answer", arguments: o([("sessionId", .string("his"))]), options: .init(caller: key())); XCTAssertTrue(lead.ok)
    }

    /// lead_ask delivers through this same gate as the same key, without askedByOwner.
    func testAskingALeadReachesASessionHeStarted() async throws {
        let rig = try await rig(try directory()), send = o([("sessionId", .string("his"))])
        let lead = await BackendAgentDoorTurn.$sendingTicket.withValue("t-1") {
            await rig.control.call(name: "sessions.send", arguments: send, options: .init(caller: key()))
        }
        XCTAssertTrue(lead.ok, lead.error ?? "")
        let stop = await BackendAgentDoorTurn.$sendingTicket.withValue("t-1") {
            await rig.control.call(name: "sessions.stop", arguments: send, options: .init(caller: key()))
        }
        XCTAssertEqual(stop.refusal, .notPermitted, "the message only")
        let plain = await rig.control.call(name: "sessions.send", arguments: send, options: .init(caller: key()))
        XCTAssertEqual(plain.refusal, .notPermitted)
        XCTAssertEqual(rig.seen.get().count, 1)
    }

    func testAPanelThatSendsOrWritesIntoHisChatIsHeldAndReadingItIsFree() async throws {
        let rig = try await rig(try directory())
        func chat(_ verb: String, _ direction: String?) -> V {
            o([("sessionId", .string("his")), ("do", .string(verb))] + (direction.map { [("direction", .string($0))] } ?? []))
        }
        for (verb, direction) in [("recovery", "retry"), ("recovery", "compact"), ("history", "insert"), ("history", "previous"), ("review", "insert"), ("voice", "listen")] {
            let refused = await rig.control.call(name: "sessions_chat", arguments: chat(verb, direction), options: .init(caller: key()))
            XCTAssertFalse(refused.ok, verb + " " + direction)
            XCTAssertTrue(refused.error?.contains("was not started by you") == true, refused.error ?? "")
        }
        XCTAssertTrue(rig.seen.get().isEmpty)
        for verb in ["recovery", "history", "review", "goals", "skills", "editor-context", "voice"] {
            XCTAssertNil(BackendDeckCoreSessionOwnership.target("sessions.chat", chat(verb, nil)), verb)
            XCTAssertNil(BackendDeckCoreSessionOwnership.target("sessions.chat", chat(verb, "read")), verb)
        }
        for verb in ["goals", "skills", "editor-context"] {
            XCTAssertEqual(BackendDeckCoreSessionOwnership.target("sessions.chat", chat(verb, "insert"))?.session, "his", verb)
        }
        XCTAssertNil(BackendDeckCoreSessionOwnership.target("sessions.chat", chat("review", "open")))
    }

    func testHootAndTheSessionsOfThisMacStayFree() async throws {
        let rig = try await rig(try directory())
        for caller in [BackendDeckCoreSecurityCaller.local, .init(kind: .session, tiers: [.read, .act, .alter], sessionID: "s1", machineID: "")] {
            let done = await rig.control.call(name: "sessions_send", arguments: o([("sessionId", .string("his"))]), options: .init(caller: caller))
            XCTAssertTrue(done.ok, done.error ?? "")
        }
    }

    func testItsOwnSessionStaysItsOwnAfterANewStartOfTheApp() async throws {
        let folder = try directory(), first = try await rig(folder)
        let made = await first.control.call(name: "sessions_start", arguments: o([("for", .string("Orchard cloud"))]), options: .init(caller: key())); XCTAssertTrue(made.ok, made.error ?? "")
        let row = await first.log.tail()[0]; XCTAssertTrue(row["detail"].string?.contains("for Orchard cloud") == true, row.compact)
        let own = await first.control.call(name: "sessions_send", arguments: o([("sessionId", .string("own"))]), options: .init(caller: key())); XCTAssertTrue(own.ok)

        let second = try await rig(folder)
        second.rows.edit { $0.append(BackendDeckCoreCatalogueRules.object([("id", .string("own-again")), ("title", .string("Mine")), ("tabKey", .string("tab-own"))])) }
        let again = await second.control.call(name: "sessions_stop", arguments: o([("sessionId", .string("own"))]), options: .init(caller: key())); XCTAssertTrue(again.ok, again.error ?? "")
        let back = await second.control.call(name: "sessions_stop", arguments: o([("sessionId", .string("own-again"))]), options: .init(caller: key()))
        XCTAssertTrue(back.ok, "the same tab under a new id: " + (back.error ?? ""))
        let other = await second.control.call(name: "sessions_stop", arguments: o([("sessionId", .string("own-again"))]), options: .init(caller: key("wren"))); XCTAssertEqual(other.refusal, .notPermitted)
    }

    func testAnUnreadableFileMeansHisAndIsSaid() throws {
        let folder = try directory(), file = folder.appendingPathComponent(BackendDeckCoreSecurityStarted.fileName)
        try Data("not json".utf8).write(to: file)
        let said = BackendDeckCoreSecurityTestBox<[String]>([]), started = BackendDeckCoreSecurityStarted()
        started.open(file) { line in said.edit { $0.append(line) } }
        XCTAssertEqual(said.get().count, 1); XCTAssertFalse(started.isBy("own", "key:lark"))
        started.note("own", starter: "copilot"); XCTAssertEqual(started.starter("own"), "copilot")
        started.note(BackendDeckCoreSecurityStarted.serverPrefix + "web", starter: "key:lark")
        XCTAssertTrue(started.isBy("web", "key:lark")); XCTAssertNil(started.starter("web"), "a server's pauses are nobody's news")
    }

    func testARefusalSaysWhenToGoOn() async throws {
        let tool = try BackendMCPTool(id: "sessions.list", wireName: "sessions_list", description: "Fixture.", inputSchema: o([("type", .string("object"))]), tier: .read)
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: try directory()), consent: .init(ask: { _ in false }),
            policies: [.init(tool: tool, summary: { _, _ in "List" }, run: { _, _ in .init(value: .null) })], budgets: .init(all: .init(limit: 1, windowMilliseconds: 60_000)), checkArguments: { _, _ in })
        _ = await control.call(name: "sessions_list", arguments: .object([]))
        let over = await control.call(name: "sessions_list", arguments: .object([]))
        XCTAssertEqual(over.refusal, .rateLimited)
        XCTAssertNotNil(over.error?.range(of: #"^too many tool calls in the last minute \(at most 1\); nothing was done\. Go on in \d+ seconds?\.$"#, options: .regularExpression), over.error ?? "")
    }
}
