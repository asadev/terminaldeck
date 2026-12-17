import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class BackendAgentDoorToolsTests: XCTestCase, @unchecked Sendable {
    private typealias S = AgentDoorTestSupport
    private var ask: NativeRPCValue {
        S.object([("project", .string("Moss Lab")), ("message", .string("Please report the latest decision.")), ("requestId", .string("request-one"))])
    }
    func testRetriedAskDeliversOnceAndReturnsSameTicket() async throws {
        let calls = AgentDoorTestCalls()
        let deps = S.dependencies(call: { name, args, context, _ in
            await calls.append(name, args.setting("marked", .string(BackendAgentDoorTurn.mark(args["text"].string ?? ""))), context.caller.keyID)
            return S.object([("sentAt", .number(10_000))])
        })
        let first = try await S.run("lead.ask", ask, deps: deps)
        let retry = try await S.run("lead.ask", ask.setting("message", .string("Changed retry text")), deps: deps)
        XCTAssertEqual(first["ticket"], retry["ticket"])
        XCTAssertEqual(retry["alreadySent"], .bool(true))
        let sent = await calls.values
        XCTAssertEqual(sent.count, 1); XCTAssertEqual(sent.first?.0, "sessions.send")
        XCTAssertEqual(sent.first?.1["sessionId"], .string("lead-session"))
        XCTAssertEqual(sent.first?.2, "test-agent")
        XCTAssertEqual(sent.first?.1["marked"], .string("[Lead request " + (first["ticket"].string ?? "") + "] Please report the latest decision."))
    }
    func testConcurrentRetriesShareOneSend() async throws {
        let barrier = AgentDoorTestBarrier(), calls = AgentDoorTestCalls()
        let deps = S.dependencies(call: { name, args, _, _ in
            await calls.append(name, args); await barrier.hold()
            return S.object([("sentAt", .number(10_000))])
        })
        let args = ask
        let first = Task { try await S.run("lead.ask", args, deps: deps) }
        await barrier.waitForEntry()
        let second = Task { try await S.run("lead.ask", args, deps: deps) }
        await barrier.release()
        let a = try await first.value, b = try await second.value
        XCTAssertEqual(a["ticket"], b["ticket"])
        let count = await calls.values.count; XCTAssertEqual(count, 1)
    }
    func testRetryAfterRestartNeverResends() async throws {
        let directory = try S.directory(self), calls = AgentDoorTestCalls()
        let send: @Sendable (String, NativeRPCValue, BackendDeckCoreSecurityCallContext, BackendMCPCancellation) async throws -> NativeRPCValue = { name, args, _, _ in
            await calls.append(name, args); return S.object([("sentAt", .number(10_000))])
        }
        let first = try await S.run("lead.ask", ask, deps: S.dependencies(tickets: .init(directory: directory), call: send))
        let second = try await S.run("lead.ask", ask, deps: S.dependencies(tickets: .init(directory: directory), call: send))
        XCTAssertEqual(first["ticket"], second["ticket"])
        let count = await calls.values.count; XCTAssertEqual(count, 1)
    }
    func testLegacyReservationsMigrateAndReceiptsUpdateWithoutRewritingTheLedger() async throws {
        let directory = try S.directory(self)
        let file = directory.appendingPathComponent(BackendAgentDoorTickets.fileName)
        let legacy = BackendAgentDoorTickets.Ticket(id: "legacy-ticket", owner: "key:test-agent", requestID: "café",
            projectName: "Moss Lab", leadName: "Marble", sessionID: "lead-session", sentAt: 10_000)
        let original = try S.object([("v", .number(1)), ("tickets", .array([legacy.wire.removing("hasTurnMarker")]))]).encodedJSON()
        try original.write(to: file)
        let tickets = BackendAgentDoorTickets(directory: directory)
        let reused = try await tickets.ask(owner: legacy.owner, requestID: "cafe\u{301}", prepare: {
            XCTFail("A migrated request must never send again")
            return legacy
        }, send: { $0.sentAt })
        XCTAssertEqual(reused.0, legacy)
        XCTAssertTrue(reused.reused)

        let fresh = BackendAgentDoorTickets.Ticket(id: "t-new", owner: legacy.owner, requestID: "request-two",
            projectName: legacy.projectName, leadName: legacy.leadName, sessionID: legacy.sessionID, sentAt: 10_001)
        let result = try await tickets.ask(owner: fresh.owner, requestID: fresh.requestID, prepare: { fresh }, send: { _ in 10_002 })
        let restarted = BackendAgentDoorTickets(directory: directory)
        let restored = try await restarted.ticket(owner: fresh.owner, id: fresh.id)
        let active = try await restarted.newestConfirmed(owner: fresh.owner, sessions: [fresh.sessionID, "unrelated"])
        XCTAssertEqual(restored, result.0)
        XCTAssertEqual(restored?.delivery, "sent")
        XCTAssertEqual(restored?.sentAt, 10_002)
        XCTAssertEqual(active, [result.0])
        XCTAssertEqual(try Data(contentsOf: file), original)
        let database = directory.appendingPathComponent("lead-asks.sqlite")
        let attributes = try FileManager.default.attributesOfItem(atPath: database.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testUnconfirmedSendStaysReservedAcrossRestart() async throws {
        let directory = try S.directory(self), calls = AgentDoorTestCalls()
        let deps = S.dependencies(tickets: .init(directory: directory), call: { name, args, _, _ in
            await calls.append(name, args)
            throw NativeRPCError(code: "disconnected", message: "Lost the receipt after typing")
        })
        let first = try await S.run("lead.ask", ask, deps: deps)
        XCTAssertEqual(first["delivery"], .string("unknown"))
        let restarted = S.dependencies(tickets: .init(directory: directory), call: { name, args, _, _ in
            await calls.append(name, args); return .null
        })
        let retry = try await S.run("lead.ask", ask, deps: restarted)
        XCTAssertEqual(first["ticket"], retry["ticket"])
        let count = await calls.values.count; XCTAssertEqual(count, 1)
    }
    func testProjectNamesAndAuthoritativeLeadSeatResolveWithoutGuessingWorkers() throws {
        let project = PROJProject(id: "moss-lab", name: "Moss Lab", lead: "agent:marble", leadName: "Marble")
        let worker = BackendAgentDoorTools.Session(id: "worker", title: "Worker", projectID: project.id, createdAt: 100)
        let lead = BackendAgentDoorTools.Session(id: "lead", title: "Lead", projectID: project.id, createdAt: 1, leadProjectID: project.id)
        let resolved = try BackendAgentDoorTools.resolve(project: " moss   LAB ", projects: [project], running: [lead, worker])
        XCTAssertEqual(resolved.sessionID, "lead")
        XCTAssertThrowsError(try BackendAgentDoorTools.resolve(project: project.id, projects: [project], running: [lead]))
        XCTAssertThrowsError(try BackendAgentDoorTools.resolve(project: project.name, projects: [project], running: [worker]))
    }
    func testExactLeadProjectNameWinsOverNormalizedNamesAndAnEarlierSlug() throws {
        let projects = [
            PROJProject(id: "atlas", name: "Atlas Archive", lead: "session:old"),
            PROJProject(id: "other-atlas", name: "ATLAS", lead: "session:other"),
            PROJProject(id: "z-atlas", name: "Atlas", lead: "session:current")
        ]
        let running: [BackendAgentDoorTools.Session] = [
            .init(id: "old", title: "Old lead", projectID: "atlas"),
            .init(id: "other", title: "Other lead", projectID: "other-atlas"),
            .init(id: "current", title: "Current lead", projectID: "z-atlas")
        ]
        let result = try BackendAgentDoorTools.resolve(project: "Atlas", projects: projects, running: running)
        XCTAssertEqual(result.sessionID, "current")
        XCTAssertThrowsError(try BackendAgentDoorTools.resolve(project: "atlas", projects: projects, running: running))
    }

    func testTwoQuestionsUseTheirOwnAnswersAndLaterPagesKeepTheFirstSnapshot() async throws {
        let directory = try S.directory(self)
        let tickets = BackendAgentDoorTickets(directory: directory)
        let first = S.ticket()
        let second = BackendAgentDoorTickets.Ticket(id: "t-second", owner: first.owner, requestID: "second",
            projectName: first.projectName, leadName: first.leadName, sessionID: first.sessionID, sentAt: 10_002, hasTurnMarker: true)
        for ticket in [first, second] {
            _ = try await tickets.ask(owner: ticket.owner, requestID: ticket.requestID, prepare: { ticket }, send: { $0.sentAt })
        }
        let text = String(repeating: "A🙂", count: 1_200)
        func message(_ role: String, _ text: String, _ at: Double) -> NativeRPCValue {
            S.object([("role", .string(role)), ("text", .string(text)), ("at", .number(at))])
        }
        let record = [message("you", "From Duet (your connected agent): [Lead request t-test] First?", 10_000),
            message("agent", text, 10_001), message("you", "[Lead request t-second] Second?", 10_002),
            message("agent", "Second answer", 10_003), message("you", "Unrelated question", 10_004),
            message("agent", "Unrelated answer", 10_005)]
        let deps = S.dependencies(tickets: tickets, inspect: { ticket, saved, _ in
            saved ?? BackendAgentDoorTurn.transcript(record, ticket: ticket, status: .null, completedAt: nil, exited: false)
        })
        var args = S.object([("ticket", .string(first.id))])
        let page = try await S.run("lead.answer", args, deps: deps)
        XCTAssertEqual(page["status"], .string("answered"))
        XCTAssertEqual(page["more"], .bool(true))
        var joined = try XCTUnwrap(page["reply"].string)
        args = args.setting("offset", page["nextOffset"])

        let restarted = S.dependencies(tickets: .init(directory: directory), inspect: { _, saved, _ in
            saved ?? .init(.unconfirmed)
        })
        repeat {
            let page = try await S.run("lead.answer", args, deps: restarted)
            XCTAssertEqual(page["status"], .string("answered"))
            let reply = try XCTUnwrap(page["reply"].string)
            XCTAssertLessThanOrEqual(reply.utf8.count, BackendAgentDoorTools.replyPage)
            XCTAssertFalse(reply.contains("�"))
            joined += reply
            if page["more"].bool != true { break }
            args = args.setting("offset", page["nextOffset"])
        } while true
        XCTAssertEqual(joined, text)
        let secondPage = try await S.run("lead.answer", S.object([("ticket", .string(second.id))]), deps: deps)
        XCTAssertEqual(secondPage["reply"], .string("Second answer"))
    }

    func testUnconfirmedDeliveryNeverReadsAnotherTurn() async throws {
        let tickets = BackendAgentDoorTickets(directory: nil)
        _ = try await tickets.ask(owner: "key:test-agent", requestID: "request-one", prepare: { S.ticket() }, send: { _ in
            throw NativeRPCError(code: "disconnected", message: "No delivery receipt")
        })
        let deps = S.dependencies(tickets: tickets, inspect: { _, _, _ in
            XCTFail("An unconfirmed send must never read a session answer")
            return .init(.finished, reply: "Unrelated answer")
        })
        let page = try await S.run("lead.answer", S.object([("ticket", .string("t-test"))]), deps: deps)
        XCTAssertEqual(page["status"], .string("unconfirmed"))
        XCTAssertNil(page["reply"].string)
    }

    func testTerminalStatusDoesNotFreezeAnEmptyOrInterimAnswer() {
        let ticket = S.ticket()
        let opener = S.object([("role", .string("user")), ("text", .string("[Lead request \(ticket.id)] Report")), ("at", .number(10_000))])
        let interim = S.object([("role", .string("agent")), ("text", .string("Checking…")), ("at", .number(10_100))])
        let final = S.object([("role", .string("agent")), ("text", .string("Finished the report.")), ("at", .number(10_300))])
        let status = S.object([("status", .string("completed")), ("at", .number(10_200))])
        XCTAssertEqual(BackendAgentDoorTurn.transcript([opener], ticket: ticket, status: status, completedAt: nil, exited: false, now: 14_000).state, .working)
        XCTAssertEqual(BackendAgentDoorTurn.transcript([opener, interim], ticket: ticket, status: status, completedAt: nil, exited: false, now: 10_250).state, .working)
        let done = BackendAgentDoorTurn.transcript([opener, interim, final], ticket: ticket, status: status, completedAt: nil, exited: false, now: 14_000)
        XCTAssertEqual(done.state, .finished)
        XCTAssertEqual(done.reply, "Finished the report.")
    }

    func testLaterPromptWithoutMatchingMarkerCannotEstablishTurn() {
        let rows = [S.object([("role", .string("you")), ("text", .string("Another question")), ("at", .number(10_010))]),
                    S.object([("role", .string("agent")), ("text", .string("Another answer")), ("at", .number(10_011))])]
        let turn = BackendAgentDoorTurn.transcript(rows, ticket: S.ticket(), status: .null, completedAt: 10_019, exited: false)
        XCTAssertEqual(turn.state, .unconfirmed)
        XCTAssertNil(turn.reply)
    }

    func testChatUsesTurnIDForCompletionAndAnswer() {
        func event(_ kind: String, _ id: String, _ text: String = "") -> NativeRPCValue {
            S.object([("kind", .string(kind)), ("turnId", .string(id)), ("value", S.object([("text", .string(text))]))])
        }
        let events = [event("user", "a", "[Lead request t-test] First?"), event("message", "a", "First answer"),
                      event("user", "b", "Second?"), event("message", "b", "Second answer"), event("completed", "b")]
        let snapshot = S.object([("events", .array(events)), ("pending", .array([.bool(true)]))])
        XCTAssertEqual(BackendAgentDoorTurn.chat(snapshot, ticket: S.ticket()).state, .unconfirmed)
        let finished = snapshot.setting("events", .array(events + [event("completed", "a")]))
        XCTAssertEqual(BackendAgentDoorTurn.chat(finished, ticket: S.ticket()), .init(.finished, reply: "First answer"))
    }

    func testTellStampsProjectAndLeadAndKeysReadWithIndependentCursors() async throws {
        let inbox = BackendAgentDoorInbox(directory: nil), deps = S.dependencies(inbox: inbox)
        let session = S.context(.init(kind: .session, tiers: [.read, .act], sessionID: "lead-session"))
        let posted = try await S.run("agent.tell", S.object([("text", .string("The decision is saved."))]), deps: deps, context: session)
        XCTAssertEqual(posted["from"], .string("Marble")); XCTAssertEqual(posted["project"], .string("Moss Lab"))
        let a = try await S.run("inbox.read", .object([]), deps: deps)
        let b = try await S.run("inbox.read", .object([]), deps: deps, context: S.context(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "second-agent")))
        XCTAssertEqual(a, b); XCTAssertEqual(a["messages"].elements?.count, 1)
        let next = try await S.run("inbox.read", S.object([("cursor", a["nextCursor"])]), deps: deps)
        XCTAssertEqual(next["messages"], .array([]))
        do {
            _ = try await S.run("agent.tell", S.object([("text", .string("Spoof")), ("project", .string("DIY"))]), deps: deps, context: session)
            XCTFail("Caller-selected stamps must be rejected")
        } catch {}
    }
    func testInboxRequiresFullControlAndFiltersProjectsAndRecipientsBeforePaging() async throws {
        let directory = try S.directory(self), inbox = BackendAgentDoorInbox(directory: directory)
        let deps = S.dependencies(inbox: inbox)
        _ = try await inbox.post(project: "Other", from: "Other lead", text: "Other project", at: 1, projectID: "other")
        _ = try await inbox.post(project: "Moss Lab", from: "Marble", text: "For a different key", at: 2, projectID: S.project.id, recipientKeyID: "other-key")
        _ = try await inbox.post(project: "Moss Lab", from: "Marble", text: "Allowed project", at: 3, projectID: S.project.id)
        _ = try await inbox.post(project: nil, from: "Hoot", text: "Owner-wide broadcast", at: 4)
        for tiers in [Set<BackendMCPTier>([.read]), Set<BackendMCPTier>([.read, .act])] {
            do {
                _ = try await S.run("inbox.read", .object([]), deps: deps, context: S.context(.init(kind: .key, tiers: tiers, keyID: "test-agent")))
                XCTFail("An ordinary key read the privileged inbox")
            } catch {}
        }
        let scoped = S.context(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "test-agent", folders: S.project.folders))
        let page = try await S.run("inbox.read", S.object([("limit", .number(1))]), deps: deps, context: scoped)
        XCTAssertEqual(page["messages"].elements?.map { $0["text"].string }, ["Allowed project"])
        XCTAssertEqual(page["nextCursor"], .number(3)); XCTAssertEqual(page["more"], .bool(false))
        let owner = try await S.run("inbox.read", .object([]), deps: deps)
        XCTAssertEqual(owner["messages"].elements?.count, 3)
        XCTAssertFalse(owner.compact.contains("recipientKeyID")); XCTAssertFalse(owner.compact.contains("projectID"))
        let restarted = S.dependencies(inbox: .init(directory: directory))
        let restored = try await S.run("inbox.read", S.object([("limit", .number(1))]), deps: restarted, context: scoped)
        XCTAssertEqual(restored, page)
    }
    func testInboxRedactsStoredAndLegacyTextAndBoundsTheSanitizedPage() async throws {
        let inbox = BackendAgentDoorInbox(directory: nil), deps = S.dependencies(inbox: inbox)
        let raw = "Decision <private>private words</private> api_key=sk-" +
            "test-abcdefghijklmnopqrstuvwxyz0123456789 /Users/example/secret.txt project:hidden"
        _ = try await S.run("agent.tell", S.object([("text", .string(raw))]), deps: deps, context: S.context(.local))
        _ = try await inbox.post(project: nil, from: "Hoot", text: raw, at: 1)
        _ = try await inbox.post(project: String(repeating: "/a ", count: 1300), from: String(repeating: "a\u{0301}", count: 1300), text: String(repeating: "/a ", count: 1300), at: 2)
        var cursor: NativeRPCValue = .number(0), seen = 0
        repeat {
            let page = try await S.run("inbox.read", S.object([("cursor", cursor)]), deps: deps)
            let text = page.compact
            for secret in ["private words", "abcdefghijklmnopqrstuvwxyz0123456789", "/Users/example", "project:hidden"] { XCTAssertFalse(text.contains(secret), secret) }
            XCTAssertLessThanOrEqual((page["messages"].compact.utf8.count), BackendAgentDoorTools.inboxPageCharacters + 2)
            seen += page["messages"].elements?.count ?? 0
            cursor = page["nextCursor"]
            if page["more"].bool != true { break }
        } while seen < 10
        XCTAssertEqual(seen, 3)
    }
    func testTellUsesAuthenticatedFolderInsteadOfAClaimedProjectOrLead() async throws {
        let other = PROJProject(id: "other", name: "Other", folders: ["/test/other"], lead: "session:other-real-lead", leadName: "Other lead")
        var deps = S.dependencies()
        deps.projects = { [S.project, other] }
        deps.sessions = { [.init(id: "worker", title: "Worker", projectID: other.id, leadProjectID: other.id)] }
        let caller = S.context(.init(kind: .session, tiers: [.read, .act], sessionID: "worker", projectRoot: "/test/moss/subfolder"))
        let posted = try await S.run("agent.tell", S.object([("text", .string("Update"))]), deps: deps, context: caller)
        XCTAssertEqual(posted["project"], .string("Moss Lab")); XCTAssertEqual(posted["from"], .string("Worker"))
        deps.sessions = { [.init(id: "lead-session", title: "Lead in a worktree", projectID: PROJProjects.independentID)] }
        let lead = try await S.run("agent.tell", S.object([("text", .string("Lead update"))]), deps: deps,
            context: S.context(.init(kind: .session, tiers: [.read, .act], sessionID: "lead-session", projectRoot: "/outside-the-registered-folder")))
        XCTAssertEqual(lead["project"], .string("Moss Lab")); XCTAssertEqual(lead["from"], .string("Marble"))
        let root = try S.directory(self), actual = root.appendingPathComponent("actual"), link = root.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: actual, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: actual)
        let project = PROJProject(id: "canonical", name: "Canonical", folders: [actual.path])
        XCTAssertEqual(BackendAgentProjectAccess.project(cwd: link.path, projects: [project])?.id, project.id)
        XCTAssertNil(BackendAgentProjectAccess.project(cwd: root.appendingPathComponent("actual-elsewhere").path, projects: [project]))
    }
    func testSavedAgentLeadUsesDirectorySeatRegardlessOfAccountAndWorktree() async throws {
        let project = PROJProject(id: "moss-lab", name: "Moss Lab", folders: ["/test/moss"], lead: "agent:marble", leadName: "Marble")
        let seat = S.object([("key", .string(AGTSeat.lead(projectID: project.id).key)), ("kind", .string("lead")), ("project", .string(project.id))])
        for account in [NativeRPCValue.string("account-main"), .null] {
            for folder in ["/test/moss", "/outside-the-registered-folder"] {
                let row = S.object([("id", .string("saved-lead")), ("title", .string("Worktree session")),
                    ("cwd", .string(folder)), ("projectId", .string("caller-claim")), ("profileId", account), ("seat", seat)])
                let session = try XCTUnwrap(BackendAgentDoorTools.Session(directoryRow: row, projects: [project]))
                XCTAssertEqual(session.profileID, account.string)
                var deps = S.dependencies()
                deps.projects = { [project] }; deps.sessions = { [session] }
                let posted = try await S.run("agent.tell", S.object([("text", .string("Lead update"))]), deps: deps,
                    context: S.context(.init(kind: .session, tiers: [.read, .act], sessionID: session.id, projectRoot: folder)))
                XCTAssertEqual(posted["from"], .string("Marble")); XCTAssertEqual(posted["project"], .string(project.name))
                let scoped = S.context(.init(kind: .key, tiers: [.read, .act, .alter], keyID: "test-agent", folders: project.folders))
                let page = try await S.run("inbox.read", .object([]), deps: deps, context: scoped)
                XCTAssertEqual(page["messages"].elements?.map { $0["text"].string }, ["Lead update"])
                XCTAssertEqual(try BackendAgentDoorTools.resolve(project: project.name, projects: [project], running: [session]).sessionID, session.id)

                // Neither a caller's project claim nor its account supplies the missing owner seat.
                let plain = try XCTUnwrap(BackendAgentDoorTools.Session(directoryRow: row.removing("seat").setting("profileId", .string("marble")), projects: [project]))
                XCTAssertNil(plain.leadProjectID)
                XCTAssertThrowsError(try BackendAgentDoorTools.resolve(project: project.name, projects: [project], running: [plain]))
                deps.sessions = { [plain] }
                let ordinary = try await S.run("agent.tell", S.object([("text", .string("Worker update"))]), deps: deps,
                    context: S.context(.init(kind: .session, tiers: [.read, .act], sessionID: plain.id, projectRoot: folder)))
                XCTAssertEqual(ordinary["from"], .string("Worktree session"))
                XCTAssertEqual(ordinary["project"], folder == "/test/moss" ? .string(project.name) : .null)
                let mismatched = row.setting("seat", seat.setting("key", .string("lead:another-project")))
                XCTAssertNil(BackendAgentDoorTools.Session(directoryRow: mismatched, projects: [project])?.leadProjectID)
            }
        }
    }
    func testCallerAudienceAndTicketOwnershipAreEnforced() async throws {
        let deps = S.dependencies()
        let session = S.context(.init(kind: .session, tiers: [.read, .act], sessionID: "lead-session"))
        for (name, args, caller) in [("lead.ask", ask, session), ("inbox.read", NativeRPCValue.object([]), session),
                                    ("agent.tell", S.object([("text", .string("No spoofing"))]), S.context())] {
            do { _ = try await S.run(name, args, deps: deps, context: caller); XCTFail("Wrong audience accepted") } catch {}
        }
        let asked = try await S.run("lead.ask", ask, deps: deps)
        do {
            _ = try await S.run("lead.answer", S.object([("ticket", asked["ticket"])]), deps: deps,
                context: S.context(.init(kind: .key, tiers: [.read], keyID: "different-agent")))
            XCTFail("Another key read the ticket")
        } catch {}
    }
    func testTitlesDescriptionsHintsAndOrdinarySessionGrant() throws {
        let metadata = try BackendAgentDoorTools.metadata()
        XCTAssertEqual(Set(metadata.map(\.id)), Set(BackendAgentDoorTools.ids))
        for row in metadata {
            XCTAssertFalse(row.title.isEmpty); XCTAssertTrue(row.description.hasPrefix("Use this"))
            let annotations = row.advertisedValue["annotations"]
            XCTAssertEqual(annotations["readOnlyHint"], .bool(row.tier == .read))
            XCTAssertEqual(annotations["destructiveHint"], .bool(false))
        }
        XCTAssertTrue(BackendOrdinarySessionToolGrant.names.contains("agent.tell"))
        XCTAssertEqual(metadata.first { $0.id == "lead.ask" }?.inputSchema["required"].elements?.compactMap(\.string), ["project", "message", "requestId"])
    }
    func testReadOnlyKeyCannotAskAndNoOwnerPromptIsCreated() async throws {
        let directory = try S.directory(self), calls = AgentDoorTestCalls()
        let deps = S.dependencies(call: { name, args, _, _ in await calls.append(name, args); return .null })
        let consent = BackendDeckCoreSecurityConsentBroker(ask: { _ in
            await calls.append("owner-prompt", .null); return false
        })
        let bundle = try BackendAgentDoorTools.bundle(deps)
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: directory), consent: consent, policies: bundle.policies)
        let readOnly = await control.call(name: "lead_ask", arguments: ask,
            options: .init(caller: .init(kind: .key, tiers: [.read], keyID: "read-only")))
        XCTAssertFalse(readOnly.ok)
        let allowed = await control.call(name: "lead_ask", arguments: ask,
            options: .init(caller: .init(kind: .key, tiers: [.read, .act, .alter], keyID: "test-agent", askFirst: false, agentDoor: true)))
        XCTAssertTrue(allowed.ok)
        let sent = await calls.values
        XCTAssertEqual(sent.map(\.0), ["sessions.send"])
    }
}
