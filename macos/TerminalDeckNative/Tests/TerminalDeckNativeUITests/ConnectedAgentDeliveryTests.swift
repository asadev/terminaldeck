import AppKit
import CryptoKit
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Review 3: exercise the production MCP handlers, then inspect the chat delivery boundary.
/// All stores, agent homes, keys and the chat transport belong to this fixture.
@MainActor final class ConnectedAgentDeliveryTests: XCTestCase {
  @MainActor private final class Rig {
    let directory: URL
    let root: BackendCompositionRoot
    let state: BackendCompositionState
    let production: NativeCompositionProduction
    let memory: DeckMemoryStore
    let wire = DeliveryWire()
    let keys: BackendDeckCoreSecurityAccessKeys
    let previousDefaults: UserDefaults
    let previousOutbox: URL?
    let previousMemorySession: DeckMemorySessionCenter?
    let defaults: UserDefaults
    let suite: String
    var tools: [BackendDeckToolsDefinition] = []
    var chat: NativeHootChatModel { .shared }

    init() async throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent("agent-delivery-" + UUID().uuidString)
      let home = directory.appendingPathComponent("home")
      let data = directory.appendingPathComponent("data")
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
      let store = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive)
      let environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": home.appendingPathComponent(".claude").path,
                         "CODEX_HOME": home.appendingPathComponent(".codex").path, "GEMINI_CLI_HOME": home.path]
      root = try BackendCompositionRoot(dataRoot: data, state: store, environment: environment, home: home.path)
      state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: data,
        registry: root.registry, copilotRoot: { _ in data.appendingPathComponent("hoot").path })
      let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home,
        appName: "Agent Delivery Fixture", appID: "agent_delivery_fixture", helperExecutable: data.appendingPathComponent("no-helper"),
        inheritedEnvironment: environment)
      production = try NativeCompositionProduction(root: root, state: state,
        engineConfiguration: .init(source: .unavailable(.bundledEngine("fixture")), dataRoot: data),
        window: { nil }, showProject: { _ in false }, whereWindow: { .null }, report: { _ in }, arrivalConfiguration: configuration)
      keys = BackendDeckCoreSecurityAccessKeys(directory: data.appendingPathComponent("fixture-keys"))
      suite = "agent-delivery-" + UUID().uuidString
      defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      previousDefaults = NativeChatOutbox.defaults
      previousOutbox = NativeChatOutbox.directory
      NativeChatOutbox.waitForWrites()
      NativeChatOutbox.defaults = defaults
      NativeChatOutbox.directory = data.appendingPathComponent("outbox")
      memory = try await DeckMemoryStore.open(root: data.appendingPathComponent("memory"), dataRoot: data, embedder: nil, watch: false)
      DeckMemoryCenter.shared.install(memory, root: data.appendingPathComponent("memory"))
      previousMemorySession = DeckMemorySessionCenter.shared
      DeckMemorySessionCenter.shared = DeckMemorySessionCenter(dataRoot: data, manager: root.preparedSessions.manager,
        services: .files(memoryRoot: { data.appendingPathComponent("memory") }))
    }

    func start() async throws {
      // Assembly must stop after files/sessions are wired, before usage, clients, hooks repair or remote startup.
      try await root.registry.register("usage:read", ownerID: "fixture-stop") { _, _ in .null }
      do {
        try await production.assemble()
        XCTFail("The fixture must not assemble the rest of the app")
      } catch let error as NativeRPCError where error.code == "duplicate-handler" {
        XCTAssertTrue(error.localizedDescription.contains("usage:read"), error.localizedDescription)
      }
      let authority = try XCTUnwrap(production.authority)
      XCTAssertNotNil(production.sessions)
      XCTAssertNotNil(production.files)
      let gate = BackendCompositionDeckToolsGate(authority: authority, authorize: { _, _, _, _ in }, noteResult: { _, _ in })
      let runtime = BackendCompositionDeckToolsSessionsRuntime(scope: .init(gate: gate, deviceFolders: nil,
        workspaces: nil, browserSlots: { _, _ in [] }))
      // Tool definitions also include browser capture. Supply its authority without starting browser services.
      production.browserAccess = NativeCompositionBrowserAuthority(authority: authority, joins: production.joins)
      tools = try production.sessionChatToolDefinitions(gate: gate, runtime: runtime)
      let wire = self.wire
      let owner = "fixture-chat"
      let verbs = ["read", "say", "steer", "options"]
      let readiness = "hoot:ready:read"
      for verb in verbs {
        try await root.registry.register("hoot:chat:" + verb, ownerID: owner) { _, args in
          await wire.invoke(verb, args)
        }
      }
      try await root.registry.register(readiness, ownerID: owner) { _, _ in
        .object([.init("ready", .bool(true))])
      }
      try await root.retain(.init(name: owner, domains: [owner], ownerID: owner,
        invokes: Set(verbs.map { "hoot:chat:" + $0 } + [readiness]), stop: {}))
      try await EngineBridge.shared.configure(native: root)
      await chat.start()
      XCTAssertNil(chat.problem, "The fixture chat must start without an error")
      chat.composerDraft = HootComposerDraft()
      await update(busy: false)
    }

    func close() async throws {
      for item in chat.queuedMessages { chat.removeQueued(item.id) }
      chat.composerDraft = HootComposerDraft()
      NativeChatOutbox.waitForWrites()
      await EngineBridge.shared.disconnectNative()
      await production.stop()
      try await root.shutdown()
      await state.stop()
      await root.state.close()
      DeckMemorySessionCenter.shared = previousMemorySession
      DeckMemoryCenter.shared.uninstall()
      await memory.close()
      NativeChatOutbox.defaults = previousDefaults
      NativeChatOutbox.directory = previousOutbox
      defaults.removePersistentDomain(forName: suite)
      try FileManager.default.removeItem(at: directory)
    }

    func key(_ name: String) async throws -> BackendDeckCoreSecurityCaller {
      // Since 16 Dec only the key of the person's connected agent writes in Hoot's chat; another full key is refused there.
      let made = try await keys.create(.object([.init("name", .string(name)), .init("level", .string("full")),
        .init("askFirst", .bool(false))]), agentDoor: true)
      let found = await keys.match(made["key"].string)
      let matched = try XCTUnwrap(found)
      return await keys.caller(id: try XCTUnwrap(matched["id"].string), nameAtArrival: "not the authenticated name")
    }

    func call(_ id: String, caller: BackendDeckCoreSecurityCaller, args: NativeRPCValue) async throws -> BackendMCPToolReply {
      let tool = try XCTUnwrap(tools.first { $0.spec.id == id })
      let native = BackendMCPCallContext(sessionID: "", machineID: "", projectRoot: nil, attended: true,
        allowedTools: [id], allowedTiers: [.read, .act, .alter], cancellation: .init())
      let context = BackendDeckCoreSecurityCallContext(native: native, caller: caller, callID: UUID().uuidString,
        attended: true, granted: nil, sessionLimits: .missing, now: { 10_000 }, startedByCopilot: { _ in false }, noteStarted: { _ in })
      let reply = try await production.joins.contexts.invoke(handler: tool.handler, arguments: args, context: context)
      XCTAssertFalse(reply.isError, reply.content.map(\.compact).joined())
      return reply
    }

    func update(busy: Bool) async {
      let value = await wire.setBusy(busy)
      try? await root.registry.publish("hoot:chat:changed", arguments: [value])
      for _ in 0..<5 { await Task.yield() }
    }

    func image() throws -> URL {
      let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
      let file = directory.appendingPathComponent("home").appendingPathComponent(UUID().uuidString + ".png")
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: file)
      return file
    }

    func delivered(after count: Int) async throws -> NativeRPCValue {
      for _ in 0..<200 {
        if await wire.messages.count > count, !chat.sending { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      let messages = await wire.messages
      XCTAssertEqual(messages.count, count + 1, chat.problem ?? "Exactly one delivery must arrive")
      return try XCTUnwrap(messages.last)
    }
  }

  private actor DeliveryWire {
    let conversationID = UUID().uuidString
    var messages: [NativeRPCValue] = []
    var busy = false
    var events: [HootChatEvent] = []
    func snapshot() -> NativeRPCValue {
      .object([.init("conversationId", .string(conversationID)), .init("provider", .string("claude")),
        .init("sequence", .number(Double(events.count))), .init("events", .array(events.map(\.wireValue))),
        .init("alive", .bool(true)), .init("busy", .bool(busy))])
    }
    func setBusy(_ value: Bool) -> NativeRPCValue { busy = value; return snapshot() }
    func invoke(_ verb: String, _ args: [NativeRPCValue]) -> NativeRPCValue {
      if verb == "say" || verb == "steer" {
        messages.append(.object([.init("verb", .string(verb)), .init("text", args[0]), .init("attachments", args[1]), .init("context", args[2])]))
        if let id = args.last?.string {
          events.append(.init(conversationID: conversationID, turnID: "fixture", sequence: events.count + 1, provider: .claude,
            record: .init(.session, value: .object([.init("clientMessageId", .string(id)), .init("deliveryConfirmed", .bool(true))]))))
        }
      }
      return snapshot()
    }
  }

  private func assertDelivery(_ sent: NativeRPCValue, caller: BackendDeckCoreSecurityCaller, text: String,
                              attachment: Bool, file: StaticString = #filePath, line: UInt = #line) {
    if caller.kind == .key {
      XCTAssertEqual(sent["text"].string, "From \(caller.keyName ?? "") (your connected agent): " + text, file: file, line: line)
      XCTAssertEqual(sent["context"]["source"]["kind"].string, "connected-agent:" + (caller.keyID ?? ""), file: file, line: line)
      XCTAssertEqual(sent["context"]["source"]["title"].string, "From \(caller.keyName ?? "") (your connected agent):", file: file, line: line)
    } else {
      XCTAssertEqual(sent["text"].string, text, file: file, line: line)
      XCTAssertFalse(sent["context"]["source"]["kind"].string?.hasPrefix("connected-agent:") == true, file: file, line: line)
      XCTAssertFalse(sent["context"]["source"]["title"].string?.contains("connected agent") == true, file: file, line: line)
    }
    XCTAssertEqual(sent["attachments"].elements?.count, attachment ? 1 : 0, file: file, line: line)
    XCTAssertNoThrow(try BackendHOOTSIMChatContext(wire: sent["context"]), file: file, line: line)
  }

  func testAISettingsArriveOnTheFirstTryWithInstructionFilesOffThroughTheProductionFactory() async throws {
    let priorRegistry = BackendPROJRegistry.installed
    defer { BackendPROJRegistry.installed = priorRegistry }
    let projectID = "aaaaaaaa-0000-4000-8000-000000000001"
    func side(incoming: CloudSecretRecord?) async throws -> CloudSecretRecord {
      let rig = try await Rig()
      do {
        try await rig.start()
        let project = rig.directory.appendingPathComponent("home/project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let registry = BackendPROJRegistry(fileURL: rig.directory.appendingPathComponent("projects.json"))
        _ = try await registry.save(.init(id: projectID, name: "Fixture project", folders: [project.path]))
        BackendPROJRegistry.installed = registry
        try CloudSyncChoices(off: [.instructionFiles]).save(NativeCloudSyncChoices.file(dataRoot: rig.root.dataRoot))
        XCTAssertFalse(NativeCloudBrainRegistration.rowsHere(rig.root.dataRoot).contains(CloudBootFilesFormat.inventoryRow))
        XCTAssertTrue(NativeCloudSyncChoices.isOn(.secrets, dataRoot: rig.root.dataRoot))
        let settings = project.appendingPathComponent(".claude/settings.json")
        if incoming == nil {
          try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
          try Data(#"{"model":"fixture-model","apiKey":"fixture-only"}"#.utf8).write(to: settings)
        }
        let factory = NativeCloudAISettings.factory(production: rig.production, requireWriter: {})
        let sync = try CloudSyncStore(root: rig.directory.appendingPathComponent("sync"),
          subject: .init(issuer: "https://fixture.example.test", sub: "fixture"))
        let owner = factory(String(repeating: "c", count: 64), UUID().uuidString.lowercased(), sync)
        let keyed = try XCTUnwrap(owner as? any CloudSecretsKeyedStore)
        await keyed.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)),
          local: SymmetricKey(data: Data(repeating: 2, count: 32))))
        let record: CloudSecretRecord
        if let incoming {
          record = incoming
          try await owner.validate(incoming)
          let outcome = try await owner.merge(incoming)
          XCTAssertEqual(outcome, .applied)
          let verified = try await owner.verify(incoming, outcome: outcome)
          XCTAssertTrue(verified)
          let restored = try NativeRPCValue.parseJSON(Data(contentsOf: settings))
          XCTAssertEqual(restored["model"].string, "fixture-model")
        } else {
          let records = try await owner.capture()
          record = try XCTUnwrap(records.first { $0.recordId.hasSuffix("settings.json") })
        }
        await keyed.use(keys: nil)
        try await rig.close()
        return record
      } catch { try? await rig.close(); throw error }
    }
    let record = try await side(incoming: nil)
    _ = try await side(incoming: record)
  }

  func testCaptureAttachmentHandlerDeliversAuthenticatedKeyAndUnmarkedPerson() async throws {
    let rig = try await Rig()
    do {
      try await rig.start()
      let key = try await rig.key("Capture assistant")
      for caller in [key, .local] {
        let count = await rig.wire.messages.count
        let path = try rig.image()
        _ = try await rig.call("sessions.chat", caller: caller, args: .object([
          .init("sessionId", .string("hoot")), .init("do", .string("attachments")), .init("attachmentAction", .string("send")),
          .init("text", .string("Capture note")), .init("paths", .array([.string(path.path)]))]))
        let sent = try await rig.delivered(after: count)
        assertDelivery(sent, caller: caller, text: "Capture note", attachment: true)
      }
      try await rig.close()
    } catch { try? await rig.close(); throw error }
  }

  func testComposerAttachmentHandlerDeliversAuthenticatedKeyAndUnmarkedPerson() async throws {
    let rig = try await Rig()
    do {
      try await rig.start()
      let key = try await rig.key("Composer assistant")
      for caller in [key, .local] {
        let count = await rig.wire.messages.count
        let path = try rig.image()
        rig.chat.composerDraft = HootComposerDraft(text: "Composer note")
        _ = try rig.chat.attachmentTool("add", paths: [path.path])
        _ = try await rig.call("sessions.chat", caller: caller, args: .object([
          .init("sessionId", .string("hoot")), .init("do", .string("attachments")), .init("attachmentAction", .string("send"))]))
        let sent = try await rig.delivered(after: count)
        assertDelivery(sent, caller: caller, text: "Composer note", attachment: true)
      }
      try await rig.close()
    } catch { try? await rig.close(); throw error }
  }

  func testSendNowHandlerReattributesAnotherSenderAndLeavesPersonsOwnMessageUnmarked() async throws {
    let rig = try await Rig()
    do {
      try await rig.start()
      let first = try await rig.key("Original assistant"), second = try await rig.key("Sending assistant")
      for caller in [second, .local] {
        await rig.update(busy: true)
        let count = await rig.wire.messages.count
        let author: BackendDeckCoreSecurityCaller = caller.kind == .key ? first : .local
        _ = try await rig.call("chats.queue", caller: author, args: .object([
          .init("sessionId", .string("hoot")), .init("do", .string("queue")), .init("text", .string("Queued note"))]))
        let id = try XCTUnwrap(rig.chat.queuedMessages.first?.id)
        let beforeSend = await rig.wire.messages.count
        XCTAssertEqual(beforeSend, count, "Queueing while busy must not deliver")
        _ = try await rig.call("chats.queue", caller: caller, args: .object([
          .init("sessionId", .string("hoot")), .init("do", .string("send-now")), .init("id", .string(id))]))
        let sent = try await rig.delivered(after: count)
        XCTAssertEqual(sent["verb"].string, "steer")
        let text = caller.kind == .key ? "From Original assistant (your connected agent): Queued note" : "Queued note"
        assertDelivery(sent, caller: caller, text: text, attachment: false)
        XCTAssertTrue(rig.chat.queuedMessages.isEmpty)
      }
      try await rig.close()
    } catch { try? await rig.close(); throw error }
  }
}
