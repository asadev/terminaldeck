import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct ReleaseDoorCatalogueTests {
    static let doorTools = [
        "lead.answer", "lead.ask", "inbox.read", "plugins.change", "plugins.manage", "memory.briefing",
        "cloud.arrival.ai.sign_in", "cloud.arrival.ai.status", "cloud.arrival.background",
        "cloud.arrival.code.repositories", "cloud.arrival.code.restore", "cloud.arrival.code.retry",
        "cloud.arrival.code.status", "cloud.arrival.devices", "cloud.arrival.files.list", "cloud.arrival.files.retry",
        "cloud.arrival.keys.retry", "cloud.arrival.keys.status", "cloud.arrival.open", "cloud.arrival.projects",
        "cloud.arrival.provider_sign_in", "cloud.arrival.retry", "cloud.arrival.servers", "cloud.arrival.status",
        "cloud.browser.arrival.retry", "cloud.browser.arrival.status"
    ]
    static let sharedTools = [
        "agents.budget_set", "agents.settings_set", "agents.watch_exchanges", "agents.watch_list", "agents.watch_read",
        "tasks.agents", "notifications.list", "notifications.wait", "notifications.ack", "sessions.chat", "settings.write"
    ]
    static let catalogueTools = doorTools + ["ai_apps.change"] + sharedTools + savedServerTools

    // The shared dispatcher checks the route before running an effect. The saved-server
    // test below also checks the real operation's branch and per-server grant.
    @Test(arguments: catalogueTools)
    func accessKeyCatalogueAndDispatch(_ id: String) async throws {
        let wire = id.replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: "-", with: "_")
        let alias = "fixture_" + wire
        let ownerOnly = id == "ai_apps.change"
        let schema = NativeRPCValue.object([.init("properties", .object([.init("fixtureOption", .object([]))]))])
        let tool = try BackendMCPTool(id: id, wireName: wire, description: "Fixture", inputSchema: schema, tier: .read)
        let row = BackendMCPTool(tool: tool, title: "Fixture title", aliases: [alias], keyIndex: ownerOnly ? "Fixture index" : nil)
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [row] })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: root), consent: .init(ask: { _ in
            Issue.record("A catalogue decision must not create a card"); return false
        }), policies: describe.policies + [.init(tool: tool, aliases: [alias], summary: { _, _ in "Fixture" },
             run: { _, _ in .init(value: .bool(true)) })])
        for (door, limited) in [(false, false), (false, true), (true, false)] {
            let allowed = !ownerOnly && (door || !Self.doorTools.contains(id))
            for compact in [false, true] {
                let caller = Self.key(door: door, limited: limited, compact: compact)
                let options = BackendDeckCoreSecurityCallOptions(caller: caller)
                let listing = try BackendDeckCoreCatalogueDescribe.wireListing(metadata: [row] + describe.metadata, caller: caller, granted: nil)
                #expect(listing.contains { $0["name"].string == wire || $0["description"].string?.contains(wire) == true } == allowed)
                let area = await control.call(name: "tools_describe",
                    arguments: .object([.init("area", .string(BackendDeckCoreCatalogueDescribe.areaOf(id)))]), options: options)
                #expect(area.ok)
                if !allowed {
                    #expect(!area.value.compact.contains(wire))
                    #expect(!area.value.compact.contains("Fixture title"))
                    #expect(!area.value.compact.contains("Fixture index"))
                }
                for name in [id, wire, alias] {
                    let args = NativeRPCValue.object([.init("tools", .array([.string(name)]))])
                    let described = await control.call(name: "tools_describe", arguments: args, options: options)
                    #expect(described.ok)
                    #expect(described.value["tools"].elements?.count == (allowed ? 1 : 0))
                    #expect(described.value.compact.contains("fixtureOption") == allowed)
                    if name == wire {
                        let viaRunner = await control.call(name: "tools_run", arguments: .object([
                            .init("name", .string("tools_describe")), .init("arguments", args)
                        ]), options: options)
                        #expect(viaRunner.value == described.value)
                    }
                    let direct = await control.call(name: name, arguments: .object([]), options: options)
                    #expect(direct.ok == allowed)
                    let run = await control.call(name: "tools_run", arguments: .object([.init("name", .string(name))]), options: options)
                    #expect(run.ok == allowed)
                }
            }
        }
        if ownerOnly {
            let listed = try BackendDeckCoreCatalogueDescribe.wireListing(metadata: [row], caller: .local, granted: nil)
            #expect(listed.first?["inputSchema"] == schema)
            #expect(await control.call(name: wire, arguments: .object([])).ok)
        }
    }

    @Test func ordinaryKeysUseThePublicListingAndNotificationDescriptions() throws {
        let notifications = try BackendDeckCoreEventsTools.notificationPolicies(hub: { nil })
        let rows = try BackendDeckCoreEventsTools.metadata(policies: notifications)
        for limited in [false, true] {
            let ordinary = Self.key(door: false, limited: limited, compact: true)
            for row in rows where row.id != "notifications.ack" {
                #expect(row.visible(to: nil, caller: ordinary))
                #expect(try !row.advertised(to: ordinary).description.contains("leads you asked"))
                #expect(try row.advertised(to: Self.key(door: true)).description.contains("leads you asked"))
            }
        }
    }

    static let savedServerTools = [
        "servers.control",
        "servers.manage",
        "servers.shell",
        "docker.containers.remove",
        "docker.containers.restart",
        "docker.containers.start",
        "docker.containers.stop",
        "docker.containers.upload",
        "docker.images.remove",
        "docker.install",
        "docker.networks.create",
        "docker.networks.remove",
        "docker.volumes.create",
        "docker.volumes.remove",
        "apps.auto-deploy.apply",
        "apps.backups.create",
        "apps.backups.policy",
        "apps.backups.restore",
        "apps.caddy.install",
        "apps.create",
        "apps.databases.bind",
        "apps.databases.create",
        "apps.deploy",
        "apps.domains.apply",
        "apps.env.apply",
        "apps.env.patch",
        "apps.options.apply",
        "apps.remove",
        "apps.restart",
        "apps.rollback",
        "apps.router.persist.apply",
        "apps.server.alerts.save",
        "apps.server.alerts.test",
        "apps.server.autodeploy.apply",
        "apps.server.cleanup.run",
        "apps.server.cleanup.save",
        "apps.server.deploy.run",
        "apps.server.jobs.remove",
        "apps.server.jobs.run",
        "apps.server.jobs.save",
        "apps.server.setup.install",
        "apps.server.setup.remove",
        "apps.templates.deploy",
        "apps.variables.patch",
    ]

    @Test(arguments: savedServerTools)
    func savedServerBranchesKeepThePublicGrant(_ id: String) async throws {
        let operation: String
        if id.hasPrefix("docker.") {
            #expect(try BackendDockerMCP.definitions().contains { $0.id == id })
            operation = id
        } else if id.hasPrefix("apps.") {
            let row = try #require(BackendAppsMCP.definitions().first { $0.id == id })
            operation = row.channel
        } else {
            operation = id == "servers.shell" ? "servers:shell:open" : id
        }
        let app = try BackendServersIPCPortFixture(enforceKeyScope: true)
        defer { app.cleanup() }
        let server = try #require(try app.store.get("s1"))
        let request = BackendServersAuthorization(operation: operation, serverId: "s1", tier: .alter)
        for (door, limited) in [(false, false), (false, true), (true, false)] {
            let caller = Self.key(door: door, limited: limited)
            #expect(BackendDockerMCPServerKeyScope.allows(caller, server: server) == door)
            let projected = BackendServersCaller(kind: .key, attended: true,
                context: .init(caller: .internalEngine, ownerID: "fixture"), keyID: caller.keyID,
                machineID: nil, fullControlKey: caller.standsInForHoot)
            if door { try await app.room.check(projected, request) }
            else { await #expect(throws: NativeRPCError.self) { try await app.room.check(projected, request) } }
        }
        #expect(try app.store.setAIKeyAccess("s1", keyIDs: ["finch"]))
        let saved = try #require(try app.store.get("s1"))
        #expect(BackendDockerMCPServerKeyScope.allows(Self.key(door: false), server: saved))
        #expect(!BackendDockerMCPServerKeyScope.allows(Self.key(door: false, limited: true), server: saved))
        #expect(app.client.commands.isEmpty && app.dialer.count == 0)
        await app.stop()
    }

    @Test func queuedLeadInputAndCompletionRequireTheCurrentDoorWhileOldEventsRemain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let input = NativeRPCValue.object([.init("name", .string("Finch")), .init("level", .string("full")), .init("askFirst", .bool(false))])
        let ordinary = try #require(try await keys.create(input)["view"]["id"].string)
        let door = try #require(try await keys.create(input, agentDoor: true)["view"]["id"].string)
        let events = BackendDeckCoreEvents(mode: { _ in "wait" }, internet: { false },
            permitsLead: { keys.permitsLeadDelivery(id: $0) })
        let eventsDoor: any BackendDeckCoreSecurityEvents = events
        let ordinaryNames = try await eventsDoor.list(keyID: ordinary)["events"].elements?.compactMap { $0["name"].string }
        let assistantNames = try await eventsDoor.list(keyID: door)["events"].elements?.compactMap { $0["name"].string }
        #expect(ordinaryNames?.contains("session.stuck") == false)
        #expect(assistantNames?.filter { $0 != "session.stuck" } == ordinaryNames)
        #expect(assistantNames?.contains("session.stuck") == true)
        do {
            _ = try await events.subscribe(keyId: ordinary, via: "this-mac", params: .object([.init("name", .string("session.stuck"))]))
            Issue.record("An ordinary key registered for the new lead event")
        } catch let error as BackendDeckCoreEventsError {
            #expect(error.code == -32011)
        }
        let hub = BackendDeckCoreEventsHub(settings: { _ in .object([.init("mode", .string("wait"))]) },
            permitsLead: { keys.permitsLeadDelivery(id: $0) })
        for type in ["needs-input", "finished"] {
            let event = NativeRPCValue.object([.init("id", .string(type)), .init("type", .string(type)),
                .init("at", .number(Date().timeIntervalSince1970 * 1_000)), .init("sessionId", .string("marble"))])
            #expect(!(await hub.enqueue(keyId: ordinary, event: event.setting("ticket", .string("fixture")))))
            #expect(await hub.enqueue(keyId: door, event: event.setting("ticket", .string("fixture"))))
            #expect(await hub.enqueue(keyId: ordinary, event: event))
        }
        #expect(await hub.outstanding(keyId: door) == 2)
        #expect(await hub.outstanding(keyId: ordinary) == 2)
        _ = try await keys.setLevel(id: door, level: .string("work"))
        #expect(await hub.outstanding(keyId: door) == 0)
        #expect(await hub.listing(keyId: door).isEmpty)
        #expect(!(await hub.owes(keyId: door, id: "finished")))
        await hub.stop()
        await events.stop()
    }

    @Test func eventNamesUseTheSameRuleBeforeSubscribeAndUnsubscribeArguments() async throws {
        let events = BackendDeckCoreEvents(mode: { _ in "wait" }, internet: { false },
            post: { _, _, body in .init(status: 200, body: body) }, permitsLead: { $0 == "door" })
        let service: any BackendDeckCoreSecurityEvents = events
        let delivery = NativeRPCValue.object([.init("mode", .string("webhook")),
            .init("url", .string("https://callbacks.example.com/fixture")),
            .init("secret", .string("whsec_" + Data(repeating: 1, count: 32).base64EncodedString()))])
        for keyID in ["full", "limited", "door"] {
            let names = try await service.list(keyID: keyID)["events"].elements?.compactMap { $0["name"].string }
            #expect(names?.contains("session.stuck") == (keyID == "door"))
            for name in ["session.stuck", "session.turn_finished", "session.fixture_unknown"] {
                let unknown = name == "session.fixture_unknown" || (name == "session.stuck" && keyID != "door")
                for malformed in [true, false] {
                    let params = NativeRPCValue.object([.init("name", .string(name)), .init("delivery", delivery),
                        .init("arguments", malformed ? .bool(false) : .object([]))])
                    for subscribe in [true, false] {
                        do {
                            if subscribe {
                                _ = try await service.subscribe(keyID: keyID, via: "this-mac", parameters: params)
                            } else {
                                _ = try await service.unsubscribe(keyID: keyID, parameters: params)
                            }
                            #expect(!unknown && !malformed)
                        } catch let error as BackendDeckCoreSecurityProtocolError {
                            #expect(unknown || malformed)
                            #expect(error.code == (unknown ? -32011 : -32602))
                        }
                    }
                }
            }
        }
        await events.stop()
    }

    @Test(arguments: ["lead_answer", "inbox_read", "notifications_wait", "notifications_list"], [false, true])
    func pendingRepliesUseTheSameKeysLiveDoor(_ wire: String, keepDoor: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = BackendDeckCoreSecurityAccessKeys(directory: root)
        let input = NativeRPCValue.object([.init("name", .string("Finch")), .init("level", .string("full")), .init("askFirst", .bool(false))])
        let key = try await keys.create(input, agentDoor: true)
        let id = try #require(key["view"]["id"].string)
        let door = BackendDeckCoreSecurityAccessKeyDoor(keys: keys)
        await door.activate()
        let grant = try #require(await door.grant(credential: key["key"].string, via: "this-mac"))
        let hub = BackendDeckCoreEventsHub(settings: { _ in .object([.init("mode", .string("wait"))]) },
            permitsLead: { keys.permitsLeadDelivery(id: $0) })
        let ordinary = NativeRPCValue.object([.init("id", .string("ordinary")), .init("type", .string("finished")),
            .init("at", .number(Date().timeIntervalSince1970 * 1_000)), .init("sessionId", .string("marble"))])
        let lead = ordinary.setting("id", .string("lead-reply")).setting("ticket", .string("fixture-ticket"))
        #expect(await hub.enqueue(keyId: id, event: lead))
        #expect(await hub.enqueue(keyId: id, event: ordinary))

        let barrier = AgentDoorTestBarrier()
        let policies = try BackendDeckCoreEventsTools.notificationPolicies(hub: { hub })
        let describe = try BackendDeckCoreCatalogueDescribe.tools(catalogue: { [] })
        let leadTools = try ["lead.answer", "inbox.read"].map { toolID in
            let tool = try BackendMCPTool(id: toolID, wireName: toolID.replacingOccurrences(of: ".", with: "_"),
                description: "Fixture", inputSchema: .object([]), tier: .read)
            return BackendDeckCoreSecurityToolPolicy(tool: tool, summary: { _, _ in "Read fixture" },
                run: { _, _ in .init(value: .object([.init("reply", .string("lead-reply"))])) })
        }
        let control = try BackendDeckCoreSecurityControl(log: .init(directory: root), consent: .init(ask: { _ in
            Issue.record("Reading a pending reply must not ask the owner"); return false
        }), policies: policies + describe.policies + leadTools, onRow: { _ in await barrier.hold() })
        let server = BackendDeckCoreSecurityServer(control: control, ownPorts: BackendDevOwnPorts())
        let throughRunner = wire == "inbox_read" || wire == "notifications_wait"
        let args = NativeRPCValue.object([.init("name", .string(throughRunner ? "tools_run" : wire)),
            .init("arguments", .object(throughRunner ? [.init("name", .string(wire))] : []))])
        let request = NativeRPCValue.object([.init("jsonrpc", .string("2.0")), .init("id", .number(1)),
            .init("method", .string("tools/call")), .init("params", args)])
        let pending = Task {
            await server.serve(parsed: request, headers: ["content-type": "application/json",
                "accept": "application/json, text/event-stream"], grant: grant, cancellation: .init())
        }
        await barrier.waitForEntry()
        if !keepDoor {
            _ = try await keys.setFolders(id: id, folders: .array([.string("/fixture/finch")]))
        }
        #expect(keys.permitsLeadDelivery(id: id) == keepDoor)
        await barrier.release()
        let reply = try NativeRPCValue.parseJSON(await pending.value.body)["result"]
        if wire.hasPrefix("notifications_") {
            #expect(reply["isError"].bool != true)
            let events = try #require(reply["structuredContent"]["notifications"].elements)
            #expect(events.filter { $0["id"] == .string("ordinary") }.count == 1)
            #expect(events.filter { $0["ticket"] == .string("fixture-ticket") }.count == (keepDoor ? 1 : 0))
        } else {
            #expect(reply["isError"].bool == (keepDoor ? nil : true))
            #expect(reply["structuredContent"]["reply"].string == (keepDoor ? "lead-reply" : nil))
        }
        #expect(reply.compact.contains("lead-reply") == keepDoor)
        await grant.done()
        await door.stop()
        await hub.stop()
    }

    static func key(door: Bool, limited: Bool = false, compact: Bool = false) -> BackendDeckCoreSecurityCaller {
        .init(kind: .key, tiers: [.read, .act, .alter], keyID: "finch", askFirst: false, tasks: true,
              folders: limited ? ["/fixture/finch"] : nil, compactList: compact, agentDoor: door)
    }
}
