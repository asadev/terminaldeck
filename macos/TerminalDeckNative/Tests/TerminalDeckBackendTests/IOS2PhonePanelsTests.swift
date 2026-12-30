import Foundation
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// IOS2: the Mac's Agents, Connected tasks and Docker pages on the owner's phone
/// (macos/round7/IOS2.md §2). The tools are faked at the port; the panel registry,
/// the wire protocol and (last test) the real remote host are real.
private typealias V = NativeRPCValue

private actor IOS2Calls {
    var calls: [(tool: String, args: V, tier: BackendMCPTier)] = []
    func add(_ tool: String, _ args: V, _ tier: BackendMCPTier) { calls.append((tool, args, tier)) }
    func tools() -> [String] { calls.map(\.tool) }
    func last(_ tool: String) -> (args: V, tier: BackendMCPTier)? { calls.last { $0.tool == tool }.map { ($0.args, $0.tier) } }
}

private func port(level: BackendINT2PhoneAccessLevel = .full, calls: IOS2Calls,
                  answer: @escaping @Sendable (String, V) throws -> V) -> BackendIOS2PanelPort {
    .init(call: { tool, args, _, _, tier in await calls.add(tool, args, tier); return try answer(tool, args) },
          level: { _, _ in level }, device: { _, _, _ in "phone-1" })
}
private let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "phone-1")
private func request(_ scope: String? = nil) -> BackendRemotePanelRequest { .init(path: "", scope: scope, query: nil) }
private func json(_ text: String) -> V { try! V.parseJSON(Data(text.utf8)) }
private func titles(_ value: V) -> [String] { (value["rows"].elements ?? []).compactMap { $0["title"].string } }
private func actionIDs(_ row: V) -> [String] { (row["actions"].elements ?? []).compactMap { $0["id"].string } }

private let directory = json(#"""
{"agents":[
 {"id":"@hoot","kind":"hoot","name":"Hoot","role":"","icon":"sf:bird","project":"","projectName":"","provider":"claude","status":"live","statusLabel":"Ready","live":null,"activity":"Ready","reportsTo":null,"machine":"This Mac"},
 {"id":"critic","kind":"profile","profileId":"critic","name":"Critic","role":"Reviews changes","icon":"emoji:🦉","project":"/p/web","projectName":"imatch-web","provider":"codex","model":"gpt-5","status":"active","statusLabel":"Working","live":"working","activity":"Reading","taskTitle":"Check login","reportsTo":"inspector","machine":"This Mac"},
 {"id":"inspector","kind":"profile","profileId":"inspector","name":"Inspector","role":"Lead","icon":"sf:checkmark.seal","project":"/p/web","projectName":"imatch-web","provider":"claude","status":"active","statusLabel":"Ready","live":null,"activity":"Ready for work","reportsTo":"@hoot","machine":"This Mac"}],
 "groups":[{"title":"Every project","agents":["@hoot"]},{"title":"imatch-web","folder":"/p/web","agents":["inspector","critic"]}],
 "total":3,"notices":[]}
"""#)

@Suite("IOS2 phone pages")
struct IOS2PhonePanelsTests {
    @Test func theProtocolCarriesThePagesAndMoreClaims() {
        // Older phones may still ask for "approvals": the frame parses, but no Mac page answers it.
        #expect(BackendRemotePanelRegistry.Domain(rawValue: "approvals") == nil)
        for panel in ["agents", "connected-tasks", "docker"] {
            guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(#"{"t":"panel.read","panel":"\#(panel)","scope":"agent:critic"}"#) else {
                Issue.record("panel.read \(panel) was refused"); continue
            }
            #expect(message["panel"].string == panel)
            #expect(BackendRemotePanelRegistry.Domain(rawValue: panel) != nil)
        }
        // A newer phone claims 26 names (22 old ones first); all are kept now (old Macs keep 24).
        let claims = (0..<30).map { "cap\($0)" }
        let hello = V.object([.init("t", .string("hello")), .init("protocol", .number(1)), .init("token", .string("x")),
                              .init("device", .object([.init("name", .string("Phone")), .init("platform", .string("ios"))])),
                              .init("capabilities", .array(claims.map(V.string)))])
        guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(hello) else { Issue.record("hello refused"); return }
        #expect(message["capabilities"].elements?.count == 30)
        #expect(BackendRemoteProtocol.limits["MAX_CLIENT_CAPABILITIES"] == 48)
    }

    @Test func agentsListGroupsByProjectWithIconsBadgesAndAProfileLink() async throws {
        let calls = IOS2Calls()
        let provider = BackendIOS2PhonePanels.agents(port: port(calls: calls) { _, _ in directory })
        let value = try await provider.read(request(), rpc)
        #expect(titles(value) == ["Hoot", "Inspector", "Critic"])
        let critic = try #require(value["rows"].elements?.last)
        #expect(critic["group"].string == "imatch-web" && critic["icon"].string == "emoji:🦉" && critic["badge"].string == "Task agent")
        #expect(critic["status"].string == "ok" && critic["open"].string == "agent:critic" && critic["value"].string == "Working")
        let facts = (critic["facts"].elements ?? []).map { ($0["label"].string ?? "") + "=" + ($0["value"].string ?? "") }
        #expect(facts.contains("Reports to=Inspector") && facts.contains("Coding AI=Codex · gpt-5") && facts.contains("Doing now=Reading · Check login"))
        #expect(value["view"] == .missing)
        #expect(await calls.last("agents.directory")?.args["group"].string == "project")
        let byManager = try await provider.read(request("group:reportsTo"), rpc)
        #expect(byManager["view"].string == "group:reportsTo")
        #expect(await calls.last("agents.directory")?.args["group"].string == "reportsTo")
    }

    @Test func aProfileOffersEditingOnlyToAFullPhoneAndForTaskAgents() async throws {
        let profile = directory["agents"].elements![1].setting("reportsToName", .string("Inspector"))
            .setting("reports", .array([])).setting("recentTasks", .array([json(#"{"id":"t1","title":"Check login","state":"done","updatedAt":1}"#)]))
            .setting("settings", json(#"{"effort":"high","permissionMode":"plan","allowedTools":["Read"]}"#))
        let answer: @Sendable (String, V) throws -> V = { tool, args in
            tool == "agents.profile" ? (args["id"].string == "@hoot" ? directory["agents"].elements![0] : profile) : directory
        }
        let calls = IOS2Calls()
        let full = BackendIOS2PhonePanels.agents(port: port(calls: calls, answer: answer))
        let page = try await full.read(request("agent:critic"), rpc)
        #expect(page["view"].string == "agent:critic" && page["title"].string == "Critic")
        let header = try #require(page["rows"].elements?.first)
        #expect(actionIDs(header) == ["edit", "reports", "icon"])
        let reports = try #require(header["actions"].elements?[1]["fields"].elements?.first)
        #expect(reports["choices"].elements?.compactMap(\.string) == ["", "@hoot", "inspector"])
        #expect(reports["choiceLabels"]["inspector"].string == "Inspector" && reports["choiceLabels"][""].string == "Independent")
        #expect(titles(page).contains("Check login"))
        // Look access: same page, no buttons. Hoot: never editable.
        let look = BackendIOS2PhonePanels.agents(port: port(level: .look, calls: IOS2Calls(), answer: answer))
        #expect(actionIDs(try #require(try await look.read(request("agent:critic"), rpc)["rows"].elements?.first)).isEmpty)
        #expect(actionIDs(try #require(try await full.read(request("agent:@hoot"), rpc)["rows"].elements?.first)).isEmpty)
        // Changes go to the Mac's own tools at the alter tier.
        guard let act = full.act else { Issue.record("no act"); return }
        let panel = request("agent:critic")
        let saved = try await act(.init(panel: panel, action: "edit", id: "critic", fields: ["name": "Critic", "role": "Reviews", "model": "", "effort": "low"]), rpc)
        #expect(saved["notice"].string == "Saved.")
        let edit = try #require(await calls.last("agents.edit_profile"))
        #expect(edit.tier == .alter && edit.args["fields"]["role"].string == "Reviews" && edit.args["fields"]["model"] == .null)
        _ = try await act(.init(panel: panel, action: "reports", id: "critic", fields: ["reportsTo": ""]), rpc)
        #expect(await calls.last("agents.set_reports_to")?.args["reportsTo"] == .null)
        await #expect(throws: NativeRPCError.self) {
            _ = try await act(.init(panel: panel, action: "edit", id: "critic", fields: ["instructions": "x"]), rpc)
        }
        await #expect(throws: NativeRPCError.self) {
            _ = try await act(.init(panel: panel, action: "icon", id: "inspector", fields: ["icon": "sf:star"]), rpc)
        }
    }

    @Test func orgChartIsIndentedDepthFirst() async throws {
        let chart = json(#"{"trees":[{"id":"@hoot","name":"Hoot","role":"","icon":"sf:bird","status":"Ready","reports":[{"id":"inspector","name":"Inspector","role":"Lead","icon":"sf:checkmark.seal","status":"Ready","reports":[{"id":"critic","name":"Critic","role":"","icon":"emoji:🦉","status":"Working","reports":[]}]}]}],"independent":[{"id":"solo","name":"Solo","kind":"profile","icon":"sf:person"}]}"#)
        let value = try await BackendIOS2PhonePanels.agents(port: port(calls: IOS2Calls()) { _, _ in chart }).read(request("org"), rpc)
        let rows = value["rows"].elements ?? []
        #expect(rows.map { $0["title"].string ?? "" } == ["Hoot", "Inspector", "Critic", "Solo"])
        #expect(rows.map { Int($0["level"].number ?? -1) } == [0, 1, 2, 0])
        #expect(rows.map { $0["group"].string ?? "" } == ["Hoot's team", "Hoot's team", "Hoot's team", "Independent"])
    }

    @Test func connectedTasksListOpenAndChangeThroughTheSameTools() async throws {
        let systems = json(#"{"systems":[{"id":"sys-1","name":"iLoop","changes":"ask","enabled":true,"statuses":["todo","doing","done"],"doneStatus":"done"}]}"#)
        let list = json(#"{"readAt":"2026-10-09T10:00:00Z","tasks":[{"id":"42","title":"Call the landlord","status":"todo","dueDate":"2020-01-01","board":"Leads","assignee":{"id":"u1","name":"Asad"},"assignedToMe":true},{"id":"43","title":"Send listing","status":"done","raisedByMe":true}]}"#)
        let detail = json(#"{"id":"42","title":"Call the landlord","status":"todo","dueDate":"2020-01-01","assignee":{"id":"u1","name":"Asad"},"description":"Line one\nLine two","people":[{"id":"u1","name":"Asad"},{"id":"u2","name":"Sara"}],"subtasks":[{"title":"Find number","done":true}],"checklists":[{"title":"Before","items":[{"title":"Read notes","done":false}]}],"comments":[{"by":"Sara","at":"2026-10-08","body":"Done?"}],"activity":[{"text":"status: open → todo","by":"Asad","at":"2026-10-07"}],"handoff":null}"#)
        let calls = IOS2Calls()
        let answer: @Sendable (String, V) throws -> V = { tool, _ in
            switch tool { case "connected_tasks.systems": systems; case "connected_tasks.list": list; case "connected_tasks.get": detail
            case "agents.directory": directory; default: .object([]) }
        }
        let provider = BackendIOS2PhonePanels.connectedTasks(port: port(calls: calls, answer: answer))
        let page = try await provider.read(request("pile:assigned_to_me"), rpc)
        #expect(page["title"].string == "iLoop" && titles(page) == ["Call the landlord", "Send listing"])
        let first = try #require(page["rows"].elements?.first)
        #expect(first["status"].string == "warn" && first["badge"].string == "Assigned to you" && first["open"].string == "task:sys-1|42")
        #expect(page["scopes"].elements?.first { $0["on"].bool == true }?["id"].string == "pile:assigned_to_me")
        #expect(await calls.last("connected_tasks.list")?.args["pile"].string == "assigned_to_me")
        let task = try await provider.read(request("task:sys-1|42"), rpc)
        let header = try #require(task["rows"].elements?.first)
        #expect(actionIDs(header) == ["status", "due", "assignee", "comment", "hand"])
        #expect(header["body"].string == "Line one\nLine two")
        let groups = Set((task["rows"].elements ?? []).compactMap { $0["group"].string })
        #expect(groups == ["Subtasks", "Checklist: Before", "Comments", "Activity"])
        guard let act = provider.act else { Issue.record("no act"); return }
        _ = try await act(.init(panel: request("task:sys-1|42"), action: "status", id: "42", fields: ["status": "doing"]), rpc)
        let update = try #require(await calls.last("connected_tasks.update"))
        #expect(update.tier == .alter && update.args["status"].string == "doing" && update.args["system"].string == "sys-1" && update.args["task"].string == "42")
        _ = try await act(.init(panel: request("task:sys-1|42"), action: "hand", id: "42", fields: ["agent": "critic", "mark_done": "yes"]), rpc)
        #expect(await calls.last("connected_tasks.hand_to_agent")?.args["mark_done"].bool == true)
        await #expect(throws: NativeRPCError.self) {
            _ = try await act(.init(panel: request("task:sys-1|42"), action: "due", id: "42", fields: ["due_date": "next week"]), rpc)
        }
        // Read only on the Mac: the page shows, no buttons, and says why.
        let offSystems = json(#"{"systems":[{"id":"sys-1","name":"iLoop","changes":"off","enabled":true,"statuses":[]}]}"#)
        let off = BackendIOS2PhonePanels.connectedTasks(port: port(calls: IOS2Calls()) { tool, args in
            tool == "connected_tasks.systems" ? offSystems : try answer(tool, args)
        })
        let offPage = try await off.read(request("task:sys-1|42"), rpc)
        #expect(actionIDs(try #require(offPage["rows"].elements?.first)).isEmpty && offPage["note"].string?.contains("read only") == true)
        let none = BackendIOS2PhonePanels.connectedTasks(port: port(calls: IOS2Calls()) { _, _ in json(#"{"systems":[]}"#) })
        #expect(try await none.read(request(), rpc)["note"].string?.contains("Connect one on the Mac") == true)
    }

    @Test func openedConnectedTaskKeepsItsSystemAfterReorderAndRejectsRemoval() async throws {
        let calls = IOS2Calls()
        let first = json(#"{"id":"sys|one","name":"First","statuses":["todo"],"changes":"ask"}"#)
        let second = json(#"{"id":"other","name":"Other","statuses":["todo"],"changes":"ask"}"#)
        func provider(_ systems: [V]) -> BackendRemotePanelProvider {
            BackendIOS2PhonePanels.connectedTasks(port: port(calls: calls) { tool, _ in
                switch tool {
                case "connected_tasks.systems": .object([.init("systems", .array(systems))])
                case "connected_tasks.list": json(#"{"readAt":"now","tasks":[{"id":"42","title":"Task","status":"todo"}]}"#)
                case "connected_tasks.get": json(#"{"id":"42","title":"Task","status":"todo"}"#)
                default: .object([])
                }
            })
        }
        let page = try await provider([first, second]).read(request(), rpc)
        let scope = try #require(page["rows"].elements?.first?["open"].string)
        #expect(scope == "task:sys%7Cone|42")
        let change = BackendRemotePanelActionRequest(panel: request(scope), action: "status", id: "42", fields: ["status": "todo"])
        let reordered = provider([second, first])
        _ = try await reordered.act?(change, rpc)
        #expect(await calls.last("connected_tasks.update")?.args["system"].string == "sys|one")
        let removed = provider([second])
        await #expect(throws: NativeRPCError.self) { _ = try await removed.act?(change, rpc) }
        #expect(await calls.last("connected_tasks.update")?.args["system"].string == "sys|one")
    }

    @Test func dockerIsReadOnlyEverywhereAndOpensServersAndContainers() async throws {
        let servers = json(#"{"servers":[{"id":"s1","name":"iMatch production","address":"178.104.99.108","username":"admin","sshAlias":"imza-server","lookOnly":true}]}"#)
        let containers = json(#"{"containers":[{"id":"abc123","name":"coolify-sentinel","image":"sentinel:1","state":"running","status":"Up 2 days","labels":{"com.docker.compose.project":"coolify"},"ports":[{"privatePort":80,"publicPort":8080,"type":"tcp"}]}]}"#)
        let inspect = json(#"{"id":"abc123","name":"coolify-sentinel","image":"sentinel:1","state":"running","status":"Up 2 days","created":1760000000,"ports":[],"mounts":[{"destination":"/data"}],"environment":[{"name":"TOKEN","value":"••••"}]}"#)
        let calls = IOS2Calls()
        let provider = BackendIOS2PhonePanels.docker(port: port(calls: calls) { tool, _ in
            switch tool {
            case "servers.look": servers; case "docker.containers.list": containers; case "docker.containers.inspect": inspect
            case "docker.status": json(#"{"available":true,"version":"29.3.1"}"#)
            case "docker.logs": json(#"{"records":[{"source":"stdout","text":"ready\n"},{"source":"stdout","text":"listening\n"}]}"#)
            default: .object([])
            }
        })
        #expect(provider.act == nil)
        let list = try await provider.read(request(), rpc)
        #expect(titles(list) == ["This Mac", "iMatch production"])
        let server = try #require(list["rows"].elements?.last)
        #expect(server["badge"].string == "Look only" && server["open"].string == "server:s1" && server["detail"].string == "imza-server")
        let tab = try await provider.read(request("server:s1"), rpc)
        #expect(tab["title"].string == "iMatch production · Docker 29.3.1" && tab["note"].string?.contains("Read only on the phone") == true)
        let row = try #require(tab["rows"].elements?.first)
        #expect(row["group"].string == "coolify" && row["status"].string == "ok" && row["open"].string == "container:s1|abc123" && actionIDs(row).isEmpty)
        #expect((tab["scopes"].elements ?? []).count == 5)
        let container = try await provider.read(request("container:s1|abc123"), rpc)
        let logs = try #require(container["rows"].elements?.last)
        #expect(logs["body"].string == "ready\nlistening\n" || logs["body"].string == "ready\nlistening")
        #expect((container["rows"].elements?.first?["facts"].elements ?? []).contains { $0["value"].string == "1 (values hidden)" })
        #expect(await calls.tools().allSatisfy { !BackendDockerMCP.changes(tool: $0) || $0 == "servers.look" })
    }

    @Test func dockerReadsArePermittedOnlyForAPhonesReads() {
        let phone = BackendDeckCoreSecurityCaller(kind: .remote, tiers: [.read], deviceID: "phone-1")
        #expect(BackendDockerMCPServerApproval.ownerPhoneRead(phone, changing: false))
        #expect(!BackendDockerMCPServerApproval.ownerPhoneRead(phone, changing: true))
        #expect(!BackendDockerMCPServerApproval.ownerPhoneRead(.init(kind: .remote, tiers: [.read], deviceID: nil), changing: false))
        #expect(!BackendDockerMCPServerApproval.ownerPhoneRead(.init(kind: .key, tiers: [.read], deviceID: "x"), changing: false))
    }

    @Test func aLongPageIsTrimmedToFitThePhoneAndSaysSo() {
        let rows = (0..<200).map { n in V.object([.init("id", .string("r\(n)")), .init("title", .string("Row \(n)")),
                                                  .init("body", .string(String(repeating: "x", count: 2_000)))]) }
        let value = BackendIOS2PhonePanels.payload(request("task:0|1"), rows: rows)
        #expect(((try? value.encodedJSON().count) ?? .max) <= BackendIOS2PhonePanels.byteBudget)
        #expect(value["rows"].elements?.first?["id"].string == "r0" && value["note"].string?.contains("Shortened") == true)
    }

    @Test func choiceNamesTravelWithTheIDsOnTheExistingTaskForm() {
        // The shared form helper keeps ids in `choices` (older phones) and adds `choiceLabels`.
        let field = BackendIOS2PhonePanels.field("agent", "Agent", choices: [("a1", "Critic")])
        #expect(field["choices"].elements == [.string("a1")] && field["choiceLabels"]["a1"].string == "Critic")
    }
}

/// The real remote host: the Mac has no Approvals page any more (nothing ever waited there), so a
/// phone that claims `panels.approvals` is not offered it and falls back to Hoot's own questions.
@Suite("IOS2 approvals over the real host", .serialized)
struct IOS2ApprovalsHostTests {
    private actor Wire {
        var frames: [V] = []
        func receive(_ text: String) throws { frames.append(try V.parseJSON(Data(text.utf8))) }
        func rows(_ type: String) -> [V] { frames.filter { $0["t"].string == type } }
    }

    @Test func claimedPhoneIsNotOfferedTheApprovalsPage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("IOS2-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let trust = BackendRemoteTrustStore(directory: dir.appendingPathComponent("remote"))
        try await trust.open()
        let offer = try await trust.createPairingOffer()
        let device = try await trust.redeem(offer.token, name: "Phone", address: "fixture", publicKey: nil)
        try await trust.approve(device.device.id, kind: .mine)
        try await trust.setPhoneAccess(device.device.id, level: .full)
        let clock = INT2PhoneHostClock()
        let host = BackendRemoteHost(trust: trust, manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }), state: NativeStateStore(),
            home: dir.path, hostName: "Fixture", appVersion: "test", privateRoots: [], sleep: { try await clock.sleep($0) }, clock: { clock.now() })
        let deviceID = device.device.id
        let port = BackendIOS2PanelPort(call: { _, _, _, _, _ in .null },
            level: { _, _ in await trust.phoneAccess(deviceID) ?? .look },
            device: { _, _, _ in
                guard let current = BackendINT2PhonePanelCaller.current else { throw NativeRPCError(code: "access-denied", message: "no connection") }
                return current.deviceID
            })
        let panels = BackendRemotePanelRegistry()
        try await panels.register(.agents, provider: BackendIOS2PhonePanels.agents(port: port))
        try await host.register(try await panels.feature())
        try await host.start()
        defer { Task { await host.stop(); await trust.close() } }

        func connect(_ claims: [String]) async throws -> (UUID, Wire) {
            let wire = Wire()
            let timer = clock.scheduled.value() + 1
            guard let id = await host.accept(.init(address: "fixture", send: { try await wire.receive($0) }, close: { _, _ in })) else {
                throw NativeRPCError(code: "fixture", message: "rejected")
            }
            await clock.scheduled.wait(timer)
            let hello = V.object([.init("t", .string("hello")), .init("protocol", .number(1)), .init("token", .string(device.credential)),
                .init("device", .object([.init("name", .string("Phone")), .init("platform", .string("ios"))])),
                .init("capabilities", .array(claims.map(V.string)))])
            await host.receive(id, text: String(decoding: try hello.encodedJSON(), as: UTF8.self))
            try await waitFor { await wire.rows("welcome").count == 1 }
            return (id, wire)
        }
        let claims = ["github", "devices", "settings", "watch", "device.access", "hoot.events", "link.open"]
            + ["artifacts", "store", "readiness", "mcp", "tasks", "goals", "memory", "plugins", "staysfixed", "settings", "ai-apps",
               "simulators", "github", "hooks", "servers", "agents", "approvals", "connected-tasks", "docker"].map { "panels." + $0 }
        let (id, wire) = try await connect(claims)
        let offered = await wire.rows("welcome").first?["capabilities"].elements ?? []
        #expect(offered.contains(.string("panels.agents")) && !offered.contains(.string("panels.approvals")))
        await host.receive(id, text: #"{"t":"panel.read","panel":"approvals"}"#)
        try await waitFor { await wire.frames.count > 1 }
        #expect(await wire.rows("panel.rows").isEmpty)
    }

    private func waitFor(_ predicate: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<300 { if await predicate() { return }; try await Task.sleep(for: .milliseconds(10)) }
        throw NativeRPCError(code: "fixture-timeout", message: "The host did not answer.")
    }
}

/// 14 Nov phone faults (seen on both test phones against the real Mac): (1) a raw refusal sentence as the Tasks page's
/// "Independent" section; (2) a project page's Agents card saying "Idle" for a session the session lists call Working.
@Suite("Phone panel faults 14 Nov")
struct PhonePanelFaultsTests {
    static let independent = "/Users/someone/Terminal Deck/Independent"
    static let grantSentence = "That project is outside this caller's current project grant. Choose a granted folder or ask the owner to grant access."
    static func reach(_ kind: BackendRemoteDeviceKind, _ folders: [String]) -> BackendRemoteDeviceReach {
        .init(kind: kind, unrestricted: false, folders: folders, accounts: nil, drivesWindows: false)
    }
    static func context(_ kind: BackendRemoteDeviceKind, _ folders: [String]) -> BackendRemoteHostContext {
        BackendRemoteHostContext(connectionID: UUID(), deviceID: "phone-1", kind: kind, address: "fixture", peerPublicKey: nil,
            claimedCapabilities: ["panels"], reach: reach(kind, folders), phoneAccess: .full)
    }
    static func read(_ panel: String, path: String? = nil, scope: String? = nil) throws -> BackendRemoteClientMessage {
        var fields: [V.Field] = [.init("t", .string("panel.read")), .init("panel", .string(panel))]
        if let path { fields.append(.init("path", .string(path))) }
        if let scope { fields.append(.init("scope", .string(scope))) }
        guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(.object(fields)) else {
            throw NativeRPCError(code: "fixture", message: "panel.read refused by the parser")
        }
        return message
    }
    /// No row, section, note or notice of an answer carries a refusal sentence.
    fileprivate static func carriesNoRefusal(_ answer: V) -> Bool {
        let text = String(decoding: (try? answer.encodedJSON()) ?? Data(), as: UTF8.self)
        return !["outside this caller", "this caller", "not granted", "was not granted", "belongs to an owner-approved", "did not negotiate"]
            .contains { text.localizedCaseInsensitiveContains($0) }
    }

    @Test("his own device (as paired: unrestricted, .mine, Full or no level) reads Independent's tasks; nothing else is added")
    func ownDeviceReadsIndependent() {
        let home = "/Users/someone"
        // The reach a real own device gets (BackendRemoteTrustStore.reach): unrestricted, its offered folders.
        let real = BackendRemoteHostContext(connectionID: UUID(), deviceID: "phone-1", kind: .mine, address: "relay", peerPublicKey: nil,
            claimedCapabilities: ["panels"], reach: .init(kind: .mine, unrestricted: true, folders: [home, Self.independent], accounts: nil, drivesWindows: true),
            phoneAccess: nil)
        #expect(real.reach.unrestricted)
        for level in [BackendINT2PhoneAccessLevel.full, nil] {
            let place = BackendINT2PhonePanelScope.defaultTaskFolder(kind: real.kind, level: level, domain: "tasks", defaultFolder: Self.independent)
            #expect(place == Self.independent)
            let own = BackendDeckCoreSecurityCaller(kind: .remote, tiers: [.read], deviceID: "phone-1", tasks: true, folders: nil, defaultTaskFolder: place)
            #expect(BackendCompositionAuthority.defaultTaskPlace(Self.independent, caller: own), "Independent's tasks: read like an open project's")
            // A session folder such as his home is NOT newly readable, nor anything else beside Independent.
            #expect(!BackendCompositionAuthority.defaultTaskPlace(home, caller: own))
            #expect(!BackendCompositionAuthority.defaultTaskPlace(home + "/Projects/Secret", caller: own))
            #expect(!BackendCompositionAuthority.defaultTaskPlace(home + "/Terminal Deck", caller: own))
        }
        // Only Tasks; only his own device at Full; only the Mac's own default folder.
        for domain in ["goals", "agents", "connected-tasks", "staysfixed", "settings"] {
            #expect(BackendINT2PhonePanelScope.defaultTaskFolder(kind: .mine, level: .full, domain: domain, defaultFolder: Self.independent) == nil, "\(domain)")
        }
        #expect(BackendINT2PhonePanelScope.defaultTaskFolder(kind: .mine, level: .work, domain: "tasks", defaultFolder: Self.independent) == nil, "below Full")
        #expect(BackendINT2PhonePanelScope.defaultTaskFolder(kind: .mine, level: .look, domain: "tasks", defaultFolder: Self.independent) == nil)
        #expect(BackendINT2PhonePanelScope.defaultTaskFolder(kind: .guest, level: .full, domain: "tasks", defaultFolder: Self.independent) == nil, "a guest, even at Full")
        #expect(BackendINT2PhonePanelScope.defaultTaskFolder(kind: .mine, level: .full, domain: "tasks", defaultFolder: nil) == nil, "no default folder offered")
        let guest = BackendDeckCoreSecurityCaller(kind: .remote, tiers: [.read], deviceID: "guest-1", tasks: true, folders: ["/Projects/Shared", Self.independent])
        #expect(!BackendCompositionAuthority.defaultTaskPlace(Self.independent, caller: guest), "a guest: the project grant decides, as today")
        let gone = BackendDeckCoreSecurityCaller(kind: .remote, tiers: [], deviceID: "phone-1", defaultTaskFolder: Self.independent)
        #expect(!BackendCompositionAuthority.defaultTaskPlace(Self.independent, caller: gone), "access gone: nothing")
        // App keys, AI sessions and the app itself never carry it, whatever is passed.
        for kind in [BackendDeckCoreSecurityCaller.Kind.key, .session, .local] {
            let other = BackendDeckCoreSecurityCaller(kind: kind, tiers: [.read], defaultTaskFolder: Self.independent)
            #expect(other.defaultTaskFolder == nil && !BackendCompositionAuthority.defaultTaskPlace(Self.independent, caller: other), "\(kind)")
        }
    }

    @Test("a guest's refused Tasks read is an empty section: no refusal text, no error") func guestGetsNoSection() async throws {
        let registry = BackendRemotePanelRegistry()
        try await registry.register(.tasks, provider: .init(read: { _, _ in throw NativeRPCError(code: "access-denied", message: Self.grantSentence) }))
        let answer = try await registry.handle(try Self.read("tasks", path: Self.independent), context: Self.context(.guest, ["/Projects/Shared", Self.independent]))
        #expect(answer.kind == .panelRows)
        #expect(answer.value["path"].string == Self.independent && answer.value["rows"].elements?.isEmpty == true)
        #expect(answer.value["note"] == .missing)
        #expect(Self.carriesNoRefusal(answer.value))
        // Outside its folders entirely: the same, an empty answer.
        let outside = try await registry.handle(try Self.read("tasks", path: "/Projects/Other"), context: Self.context(.guest, ["/Projects/Shared"]))
        #expect(outside.value["rows"].elements?.isEmpty == true && Self.carriesNoRefusal(outside.value))
        // A failure that is not a refusal still says why (the phone's Try again): a missing tool, a tool's plain failure
        // (its code kept through the panel door, `panel-failed` when it has none) and an older phone's "did not negotiate".
        for code in ["panel-unavailable", "panel-failed", "unavailable", "invalid-arguments"] {
            let broken = BackendRemotePanelRegistry()
            try await broken.register(.tasks, provider: .init(read: { _, _ in throw NativeRPCError(code: code, message: "The task store could not be read.") }))
            await #expect(throws: NativeRPCError.self, "\(code)") { _ = try await broken.handle(try Self.read("tasks", path: "/Projects/Shared"), context: Self.context(.guest, ["/Projects/Shared"])) }
        }
        #expect(!BackendRemotePanelRegistry.isRefusal(NativeRPCError(code: "panel-failed", message: "x")))
        #expect(!BackendRemotePanelRegistry.isRefusal(NativeRPCError(code: "unavailable", message: "This device did not negotiate panels.")))
    }

    @Test("no panel row can carry a refusal sentence: a refused read through every panel builder") func refusalNeverARow() async throws {
        let refusal = NativeRPCError(code: "access-denied", message: Self.grantSentence)
        let refusingPort = BackendIOS2PanelPort(call: { _, _, _, _, _ in throw refusal }, level: { _, _ in .full }, device: { _, _, _ in "phone-1" })
        let registry = BackendRemotePanelRegistry()
        try await registry.register(.agents, provider: BackendIOS2PhonePanels.agents(port: refusingPort))
        try await registry.register(.connectedTasks, provider: BackendIOS2PhonePanels.connectedTasks(port: refusingPort))
        try await registry.register(.docker, provider: BackendIOS2PhonePanels.docker(port: refusingPort))
        // The INT2 builders (Tasks, Goals, Stays Fixed, Simulators, Settings, Hooks, Servers) and every other domain throw
        // their tool's refusal as it is; the registry is where each one meets the device.
        let served: [BackendRemotePanelRegistry.Domain] = [.agents, .connectedTasks, .docker]
        let projectPages: [BackendRemotePanelRegistry.Domain] = [.tasks, .goals, .staysfixed, .artifacts, .memory, .github]
        for domain in BackendRemotePanelRegistry.Domain.allCases where !served.contains(domain) {
            try await registry.register(domain, provider: .init(scope: projectPages.contains(domain) ? .project : .machine,
                read: { _, _ in throw refusal }))
        }
        let mine = Self.context(.mine, ["/Projects/Deck", Self.independent])
        for domain in BackendRemotePanelRegistry.Domain.allCases {
            for scope in [nil, "agent:critic", "org", "pile:all", "server:local", "container:local|abc"] {
                let answer = try await registry.handle(try Self.read(domain.rawValue, path: Self.independent, scope: scope), context: mine)
                #expect(answer.kind == .panelRows, "\(domain.rawValue) \(scope ?? "-")")
                #expect(answer.value["rows"].elements?.isEmpty == true, "\(domain.rawValue) \(scope ?? "-")")
                #expect(Self.carriesNoRefusal(answer.value), "\(domain.rawValue) \(scope ?? "-")")
            }
        }
        // A machine page for a guest: nothing, not "belongs to an owner-approved device".
        let guest = try await registry.handle(try Self.read("agents"), context: Self.context(.guest, ["/Projects/Shared"]))
        #expect(guest.value["rows"].elements?.isEmpty == true && Self.carriesNoRefusal(guest.value))
    }

    @Test("the MCP and Store panels are the owner's: a guest at Full reads nothing and changes nothing") func toolServersAreTheOwners() async throws {
        actor Asked { var names: [String] = []; func add(_ name: String) { names.append(name) } }
        let asked = Asked(), registry = BackendRemotePanelRegistry()
        let server = BackendRemotePanelMCPServer(id: "user:mine", name: "mine", scope: "user", transport: "http", url: "https://tools.example/mcp?key=fixture", enabled: true)
        try await registry.register(.mcp, provider: BackendRemotePanelMCP.provider(.init(list: { _, _ in await asked.add("list"); return [server] },
            add: { _, _ in await asked.add("add"); return .object([.init("message", .string("Added."))]) },
            remove: { _, _, _ in await asked.add("remove"); return .object([.init("message", .string("Removed."))]) },
            connect: { _, _ in await asked.add("connect"); return .object([.init("state", .string("ready"))]) })))
        try await registry.register(.store, provider: BackendRemotePanelStore.provider(servers: .init(read: { _, _ in
            await asked.add("store")
            return .object([.init("writer", .object([.init("found", .bool(true))])), .init("rows", .array([.object([.init("id", .string("files")), .init("name", .string("Files")), .init("state", .string("available"))])]))])
        }, install: { _, _ in await asked.add("install"); return .object([.init("ok", .bool(true))]) }), categoryNames: [:]))
        let folder = "/Projects/Shared", guest = Self.context(.guest, [folder]), mine = Self.context(.mine, [folder])
        func act(_ panel: String, _ action: String, id: String? = nil) throws -> BackendRemoteClientMessage {
            var fields: [V.Field] = [.init("t", .string("panel.act")), .init("panel", .string(panel)), .init("path", .string(folder)), .init("action", .string(action))]
            if let id { fields.append(.init("id", .string(id))) }
            else { fields.append(.init("fields", .object([.init("name", .string("x")), .init("command", .string("/usr/bin/true")), .init("scope", .string("user"))]))) }
            guard case .message(let message) = BackendRemoteProtocol.parseClientMessage(.object(fields)) else { throw NativeRPCError(code: "fixture", message: "panel.act refused by the parser") }
            return message
        }
        let orders = [try act("mcp", "add"), try act("mcp", "connect", id: "user:mine"), try act("mcp", "remove", id: "user:mine"), try act("store", "install", id: "server:files")]
        for panel in ["mcp", "store"] {
            let answer = try await registry.handle(try Self.read(panel, path: folder), context: guest)
            #expect(answer.value["rows"].elements?.isEmpty == true && answer.value["actions"].elements?.isEmpty == true, "\(panel)")
        }
        for order in orders { await #expect(throws: NativeRPCError.self) { _ = try await registry.handle(order, context: guest) } }
        #expect(await asked.names.isEmpty)
        // The person's own device keeps all of it.
        #expect(try await registry.handle(try Self.read("mcp", path: folder), context: mine).value["rows"].elements?.count == 1)
        for order in orders { _ = try await registry.handle(order, context: mine) }
        let names = Set(await asked.names)
        #expect(names.isSuperset(of: ["add", "connect", "remove", "install"]))
    }

    @Test("one refused part of a page is left out; the rest stays") func refusedPartLeftOut() async throws {
        // Connected tasks: two systems, the second refused. Only the first's tasks; no sentence about the second.
        let tasksPort = BackendIOS2PanelPort(call: { tool, args, _, _, _ in
            switch tool {
            case "connected_tasks.systems":
                return json(#"{"systems":[{"id":"a","name":"Alpha"},{"id":"b","name":"Beta"}]}"#)
            case "connected_tasks.list":
                if args["system"].string == "b" { throw NativeRPCError(code: "not-granted", message: "That system is outside this caller's grant.") }
                return json(#"{"readAt":1,"tasks":[{"id":"t1","title":"Ship it"}]}"#)
            default: return .null
            }
        }, level: { _, _ in .full }, device: { _, _, _ in "phone-1" })
        let tasks = try await BackendIOS2PhonePanels.connectedTasks(port: tasksPort).read(.init(path: "", scope: nil, query: nil), rpc)
        #expect(titles(tasks) == ["Ship it"])
        #expect(Self.carriesNoRefusal(tasks))
        // Docker: a container whose logs are refused has no Recent logs section at all.
        let dockerPort = BackendIOS2PanelPort(call: { tool, _, _, _, _ in
            switch tool {
            case "servers.look": return json(#"{"servers":[]}"#)
            case "docker.containers.inspect": return json(#"{"id":"abc","name":"web","image":"nginx"}"#)
            case "docker.logs": throw NativeRPCError(code: "access-denied", message: "Logs are outside this caller's grant.")
            default: return .null
            }
        }, level: { _, _ in .full }, device: { _, _, _ in "phone-1" })
        let container = try await BackendIOS2PhonePanels.docker(port: dockerPort).read(.init(path: "", scope: "container:local|abc", query: nil), rpc)
        #expect(titles(container) == ["web"])
        #expect(Self.carriesNoRefusal(container))
    }

    @Test("the project page's Agents card and the Agents panel give one state for one session, own device and guest") func oneStatePerSession() async throws {
        // Both phone screens read the same Mac panel (`panel.read agents`, no view): the project page filters its rows by
        // project, the Agents page shows them all. The same answer, so the same state; a fresh push keeps the card
        // from holding an old one (BackendRemoteHost.agentsChanged; PhoneStartAsksTests.agentsChangedResendsReadLists).
        let working = json(#"""
        {"agents":[{"id":"session:s1","kind":"session","name":"Deck Dev session","project":"/Projects/Deck","projectName":"Deck Dev","statusLabel":"Working","live":"working"},
                   {"id":"builder","kind":"profile","name":"Builder","project":"/Projects/Deck","projectName":"Deck Dev","statusLabel":"Working","live":"working"}],
         "groups":[{"title":"Deck Dev","folder":"/Projects/Deck","agents":["session:s1","builder"]}],"notices":[]}
        """#)
        let port = BackendIOS2PanelPort(call: { _, _, _, _, _ in working }, level: { _, _ in .full }, device: { _, _, _ in "phone-1" })
        let registry = BackendRemotePanelRegistry()
        try await registry.register(.agents, provider: BackendIOS2PhonePanels.agents(port: port))
        let own = Self.context(.mine, ["/Projects/Deck"])
        let agentsPage = try await registry.handle(try Self.read("agents"), context: own).value
        let projectCard = (agentsPage["rows"].elements ?? []).filter { $0["group"].string == "Deck Dev" }
        let states = { (rows: [V]) in rows.map { [$0["id"].string ?? "", $0["value"].string ?? "", $0["status"].string ?? ""] } }
        #expect(states(projectCard) == [["session:s1", "Working", "ok"], ["builder", "Working", "ok"]])
        #expect(states(projectCard) == states((agentsPage["rows"].elements ?? []).filter { $0["group"].string == "Deck Dev" }))
        // A guest: no Agents panel either way (a machine page), so no second state; nothing said.
        let guest = try await registry.handle(try Self.read("agents"), context: Self.context(.guest, ["/Projects/Deck"])).value
        #expect(guest["rows"].elements?.isEmpty == true && Self.carriesNoRefusal(guest))
    }
}
