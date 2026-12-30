import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private actor ReleasedSettingsCloud {
  struct Pack: Sendable { let device: String; let sequence: UInt64; let operations: [CloudOperation] }
  var packs: [Pack] = []
  func put(_ operations: [CloudOperation], device: String) -> CloudLocalReceipt {
    let sequence = UInt64(packs.count + 1)
    packs.append(.init(device: device, sequence: sequence, operations: operations))
    return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: CloudSecretsFixtureServer.now)
  }
  func after(_ sequence: UInt64, device: String) -> [Pack] { packs.filter { $0.sequence > sequence && $0.device != device } }
  func receipt(_ id: String) -> CloudOperationReceipt? {
    guard let pack = packs.first(where: { $0.operations.contains { $0.opId == id } }) else { return nil }
    return .init(operationId: id, sequence: .init(pack.sequence), committedAt: nil)
  }
  func all() -> [CloudOperation] { packs.flatMap(\.operations) }
}
private actor ReleasedSettingsOutbox: CloudOutboxPort {
  let cloud: ReleasedSettingsCloud
  let device: String
  var adapters: [String: any CloudDomainAdapter] = [:]
  var cursor: UInt64 = 0
  init(cloud: ReleasedSettingsCloud, device: String) { self.cloud = cloud; self.device = device }
  func outboxIdentity() -> String { "released-settings-" + device }
  func cloudReceipt(operationId: String) async -> CloudOperationReceipt? { await cloud.receipt(operationId) }
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
    guard files.isEmpty else { throw CloudFailure.invalidRequest }
    return await cloud.put(operations, device: device)
  }
  // As the secrets graph does for a domain with one source: the source's own adapter, keyed by its wire domain.
  func register(adapter: any CloudDomainAdapter) throws {
    guard let secret = adapter as? CloudSecretsLogicalAdapter else { throw CloudFailure.unsupportedFormat }
    adapters[secret.domain.rawValue] = adapter
  }
  func pull() async throws -> [CloudImportReceipt] {
    var receipts: [CloudImportReceipt] = []
    for pack in await cloud.after(cursor, device: device) {
      for (domain, operations) in Dictionary(grouping: pack.operations, by: \.domain) {
        guard let adapter = adapters[domain] else { throw CloudFailure.unavailable }
        let prepared = try await adapter.validateIncoming(operations, files: [])
        let receipt = try await adapter.applyPrepared(prepared, origin: .init(deviceId: pack.device, sequence: .init(pack.sequence)))
        guard try await adapter.verify(receipt).verified else { throw CloudFailure.checksumMismatch }
        receipts.append(receipt)
      }
      cursor = max(cursor, pack.sequence)
    }
    return receipts
  }
  func flush() -> [CloudReceipt] { [] }
  func coverage(sourceId: String) throws -> CloudCoverage { throw CloudFailure.unavailable }
  func restoreProgress() throws -> CloudRestoreProgress { throw CloudFailure.unavailable }
  func contextReady(projectId: String) throws -> CloudContextReady { throw CloudFailure.unavailable }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) throws -> CloudCheckpointReceipt { throw CloudFailure.unavailable }
  func setPaused(_ paused: Bool) {}
}

struct ReleasedAISettingsArrivalTests {
  struct Side: Sendable {
    let store: BackendCloudAISettingsStore
    let context: BackendCloudAISettingsStore.Context
    let root: URL
  }
  static func side(_ f: CloudBootFilesFixture, _ name: String, device: String) async throws -> Side {
    let configuration = try ReleasedRulesSkillsArrivalTests.configuration(f, name)
    let places = BackendCloudBootHomes.places(configuration: configuration, profiles: [])
      + [f.project("project", name + "/project")]
    for place in places { try FileManager.default.createDirectory(at: place.root, withIntermediateDirectories: true) }
    let endpoint = BackendSessionHookEndpoint(socketPath: f.url(name + "/hook.sock").path,
      configPath: f.url(name + "/data/hook/hook-endpoint.conf").path, sessionEnvironment: "FIXTURE_SESSION", appID: "fixture")
    var commands: [String: String] = [:]
    for (provider, events) in BackendSessionHookInstallation.events {
      for event in events { commands[provider + "/" + event] = BackendSessionHookInstallation.cloudCommand(endpoint: endpoint, provider: provider, event: event) }
    }
    let context = BackendCloudAISettingsStore.Context(places: places, home: configuration.homeDirectory,
      dataRoot: configuration.dataDirectory, appID: "fixture", device: device, commands: commands,
      tool: { ref in ref.toolId == "python3" ? "/usr/bin/python3" : "/bin/" + ref.toolId })
    let store = BackendCloudAISettingsStore(stateRoot: f.url(name + "/sealed"), context: { context }, now: { 1_900_000_000_000 })
    return .init(store: store, context: context, root: configuration.homeDirectory)
  }
  static func keys(_ seed: UInt8 = 7) -> CloudSecretsStoreKeys {
    .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: seed, count: 32)), local: SymmetricKey(data: Data(repeating: seed + 1, count: 32)))
  }
  static func wrapper(_ side: Side, f: CloudBootFilesFixture, name: String) -> BackendProjectSecretFilesSavedDeleteOwner {
    .init(store: side.store, stateRoot: f.url(name + "/delete"), gate: { true },
      name: { $0.recordId.split(separator: "/").last.map(String.init) ?? "Settings" }, remove: { try await side.store.remove($0) }, restore: { try await side.store.restore($0) })
  }

  @Test @MainActor func importedSettingsReadOnlyTheirFilesAndDoNotJudgeOtherFilesMissing() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let side = try await Self.side(f, "scoped", device: f.deviceA)
    try f.write("scoped/home/.claude/settings.json", #"{"model":"fixture-model"}"#)
    try f.write("scoped/home/.codex/config.toml", "model = \"fixture-model\"\n")
    await side.store.use(keys: Self.keys())
    for index in 0..<200 { try f.write("scoped/home/.claude/extra/folder-\(index)/ordinary.txt", "fixture") }
    let wholeStart = Date()
    for _ in 0..<20 { _ = try await side.store.capture() }
    let wholeSeconds = Date().timeIntervalSince(wholeStart)
    let before = try await side.store.capture()
    let chosen = try #require(before.first { $0.recordId.hasSuffix("settings.json") })
    let other = try #require(before.first { $0.recordId.hasSuffix("config.toml") })
    // A whole inventory would try this independent blocked settings file; the import read must not.
    try FileManager.default.removeItem(at: side.root.appendingPathComponent(".codex/config.toml"))
    try FileManager.default.createSymbolicLink(atPath: side.root.appendingPathComponent(".codex/config.toml").path,
      withDestinationPath: "/does-not-exist")
    let started = Date()
    for _ in 0..<100 {
      let rows = try await side.store.capture(recordIds: [chosen.recordId])
      #expect(rows.map(\.recordId) == [chosen.recordId])
    }
    let scopedSeconds = Date().timeIntervalSince(started)
    print("migration settings read-back before: \(wholeSeconds / 20) s per whole inventory; after: \(scopedSeconds / 100) s per record; 200 unrelated folders; 100 scoped reads")
    // A normal whole inventory retains its refusal; partial reads did not silently forget the other document.
    await #expect(throws: (any Error).self) { _ = try await side.store.capture() }
    try FileManager.default.removeItem(at: side.root.appendingPathComponent(".codex/config.toml"))
    try f.write("scoped/home/.codex/config.toml", "model = \"fixture-model\"\n")
    let after = try await side.store.capture()
    #expect(after.contains { $0.recordId == other.recordId })
  }

  @Test @MainActor func aiProgramSettingsArriveOnCleanSignedInMacThroughReleasedSealedGraphWithLocalPathsHooksAndKeys() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let service = CloudSecretsFixtureServer(), cloud = ReleasedSettingsCloud()
    let ca = try await CloudSecretsFixtureClient(server: service), cb = try await CloudSecretsFixtureClient(server: service)
    let a = try await Self.side(f, "a", device: ca.device.deviceId), b = try await Self.side(f, "b", device: cb.device.deviceId)
    let fromA = try #require(a.context.commands["claude/PreToolUse"])
    let runtimeGuard = #"python3 "${CLAUDE_PROJECT_DIR}/.claude/hooks/guard.py""#
    let shell = "/bin/echo ready | /usr/bin/tr a-z A-Z"
    let json = NativeRPCValue.object([
      .init("model", .string("chosen-model")), .init("apiKey", .string("fixture-static-key")),
      .init("workspacePath", .string(f.url("a/project").path)),
      .init("refreshToken", .string("fixture-rotating-auth")),
      .init("statusLine", .object([.init("command", .string(shell))])),
      .init("runtimeGuard", .object([.init("command", .string(runtimeGuard))])),
      .init("hooks", .object([.init("PreToolUse", .array([.object([.init("hooks", .array([.object([.init("type", .string("command")), .init("command", .string(fromA))])]))])]))]))])
    try f.write("a/home/.claude/settings.json", data: json.encodedJSON())
    try f.write("a/home/.claude/plugins/guard/hooks/hooks.json", data: json.encodedJSON())
    try f.write("a/home/.claude/plugins/guard/.claude-plugin/plugin.json", "{\"name\":\"guard\",\"apiKey\":\"fixture-plugin-key\"}")
    try f.write("a/home/.codex/config.toml", "# source comment\nmodel = 'codex-model'\nworkspace_path = '" + f.url("a/project").path + "'\napi_key = 'fixture-codex-key'\n")
    try f.write("a/home/.gemini/settings.json", "{\"theme\":\"dark\",\"apiKey\":\"fixture-gemini-key\"}")
    try f.write("a/project/.claude/settings.json", "{\"model\":\"project-model\",\"env\":{\"CUSTOM_TOKEN\":\"fixture-project-secret\"}}")
    try f.write("a/project/.mcp.json", "{\"mcpServers\":{\"local\":{\"command\":\"python3\",\"args\":[\"" + f.url("a/project/server.py").path + "\"],\"env\":{\"API_KEY\":\"fixture-mcp-key\"}}}}")
    let trustA = AutoTrustBox(on: true), trustB = AutoTrustBox(on: true)
    trustA.trust(cb.device, name: "B"); trustB.trust(ca.device, name: "A")
    let autoA = CloudSecretsAutoTrust(on: { true }, pinned: { trustA.pinned($0) }, answeredBefore: { trustA.answeredBefore($0, $1) }, remember: { trustA.remember($0, $1) })
    let autoB = CloudSecretsAutoTrust(on: { true }, pinned: { trustB.pinned($0) }, answeredBefore: { trustB.answeredBefore($0, $1) }, remember: { trustB.remember($0, $1) })
    await ca.coordinator.use(automatic: autoA); await cb.coordinator.use(automatic: autoB)
    let oa = ReleasedSettingsOutbox(cloud: cloud, device: ca.device.deviceId), ob = ReleasedSettingsOutbox(cloud: cloud, device: cb.device.deviceId)
    func graph(_ client: CloudSecretsFixtureClient, store: BackendProjectSecretFilesSavedDeleteOwner,
      outbox: ReleasedSettingsOutbox, automatic: CloudSecretsAutoTrust) throws -> BackendCloudSecretsGraph {
      try .init(recovery: client.coordinator, content: client.content, policy: client.policy, local: client.local,
        deviceId: client.device.deviceId, outbox: outbox, stores: [store], retainConflict: { _ in }, known: nil,
        restoreLocalStores: {}, turnsOnBySelf: true, automatic: automatic,
        pause: { milliseconds in if milliseconds > 5_000 { try? await Task.sleep(for: .seconds(30)) } })
    }
    let ga = try graph(ca, store: Self.wrapper(a, f: f, name: "a"), outbox: oa, automatic: autoA)
    let gb = try graph(cb, store: Self.wrapper(b, f: f, name: "b"), outbox: ob, automatic: autoB)
    await ga.catchUp()
    await gb.catchUp()
    await ga.event(.init(v: 1, type: "approval", id: UUID().uuidString.lowercased(), payload: .init(.object([]))))
    await gb.event(.init(v: 1, type: "vault", id: UUID().uuidString.lowercased(), payload: .init(.object([]))))
    await ga.syncNow(); await gb.syncNow()
    _ = try await ob.pull()
    let arrived = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/settings.json")))
    #expect(arrived["model"].string == "chosen-model")
    #expect(arrived["apiKey"].string == "fixture-static-key")
    #expect(arrived["workspacePath"].string == f.url("b/project").path)
    #expect(arrived["refreshToken"] == .missing)
    #expect(arrived["statusLine"]["command"].string == shell)
    #expect(arrived["runtimeGuard"]["command"].string == runtimeGuard)
    let plugin = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/plugins/guard/hooks/hooks.json")))
    #expect(plugin["apiKey"].string == "fixture-static-key")
    #expect(plugin["workspacePath"].string == f.url("b/project").path)
    #expect(f.text("b/home/.claude/plugins/guard/.claude-plugin/plugin.json")?.contains("fixture-plugin-key") == true)
    let command = arrived["hooks"]["PreToolUse"].elements?.first?["hooks"].elements?.first?["command"].string
    #expect(command == b.context.commands["claude/PreToolUse"])
    #expect(command?.contains(f.url("a").path) == false)
    let codex = try String(contentsOf: f.url("b/home/.codex/config.toml"), encoding: .utf8)
    #expect(codex.contains("codex-model") && codex.contains("fixture-codex-key") && codex.contains(f.url("b/project").path))
    #expect(f.text("b/home/.gemini/settings.json")?.contains("fixture-gemini-key") == true)
    #expect(f.text("b/project/.claude/settings.json")?.contains("fixture-project-secret") == true)
    #expect(f.mode("b/home/.claude/settings.json") == 0o600)
    let mcp = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/project/.mcp.json")))
    #expect(mcp["mcpServers"]["local"]["args"].elements?.first?.string == f.url("b/project/server.py").path)
    #expect(mcp["mcpServers"]["local"]["env"]["API_KEY"].string == "fixture-mcp-key")
    let wire = try CloudSecretsCanonical.encode(await cloud.all())
    #expect(wire.range(of: Data("fixture-static-key".utf8)) == nil)
    #expect(wire.range(of: Data("fixture-project-secret".utf8)) == nil)
    #expect(await ca.ui.confirmationCount == 0)
    #expect(await cb.ui.confirmationCount == 0)
    await ga.seal(); await gb.seal()
  }

  @Test func localEditsAndUnknownFieldsMergeWithoutLeakingOrReplacingLocalAuthentication() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    await a.store.use(keys: Self.keys()); await b.store.use(keys: Self.keys())
    try f.write("a/home/.claude/settings.json", "{\"model\":\"from-a\",\"unknown\":{\"newField\":7},\"refreshToken\":\"never-send\"}")
    try f.write("b/home/.claude/settings.json", "{\"model\":\"local-default\",\"ownField\":true,\"refreshToken\":\"keep-b-auth\"}")
    _ = try await b.store.capture()
    let record = try #require(await a.store.capture().first)
    #expect(try await b.store.merge(record) == .applied)
    #expect(try await b.store.verify(record, outcome: .applied))
    let json = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/settings.json")))
    #expect(json["model"].string == "from-a" && json["ownField"].bool == true)
    #expect(json["unknown"]["newField"].number == 7 && json["refreshToken"].string == "keep-b-auth")
    let captured = try await b.store.capture()
    #expect(!String(decoding: try CloudSecretsCanonical.encode(captured), as: UTF8.self).contains("keep-b-auth"))
    let sealed = try FileManager.default.subpathsOfDirectory(atPath: f.url("b/sealed").path).filter { $0.hasSuffix(".bin") }
    #expect(!sealed.isEmpty)
    for path in sealed { #expect(try Data(contentsOf: f.url("b/sealed").appendingPathComponent(path)).range(of: Data("from-a".utf8)) == nil) }
  }

  @Test func anMCPServerRemovedOnOneMacStaysRemovedOnEveryMacAndNeverReachesACleanMac() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    let c = try await Self.side(f, "c", device: UUID().uuidString.lowercased())
    await a.store.use(keys: Self.keys()); await b.store.use(keys: Self.keys()); await c.store.use(keys: Self.keys())
    func mcp(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/.mcp.json") })
    }
    func servers(_ name: String) throws -> [String] {
      try NativeRPCValue.parseJSON(Data(contentsOf: f.url(name + "/project/.mcp.json")))["mcpServers"].fields?.map(\.key).sorted() ?? []
    }
    try f.write("a/project/.mcp.json", "{\"mcpServers\":{\"keep\":{\"command\":\"python3\"},\"gone\":{\"command\":\"python3\",\"args\":[\"-V\"],\"env\":{\"MODE\":\"on\"}}}}")
    #expect(try await b.store.merge(await mcp(a.store)) == .applied)
    #expect(try servers("b") == ["gone", "keep"])
    _ = try await b.store.capture()
    // Mac A removes the server; Mac B, which had it, receives that change and no longer has it.
    try f.write("a/project/.mcp.json", "{\"mcpServers\":{\"keep\":{\"command\":\"python3\"}}}")
    let removal = try await mcp(a.store)
    #expect(try await b.store.merge(removal) == .applied)
    #expect(try await b.store.verify(removal, outcome: .applied))
    #expect(try servers("b") == ["keep"])
    // Mac B then adds its own server; it reaches A, and A's file still lacks the removed one.
    try f.write("b/project/.mcp.json", "{\"mcpServers\":{\"keep\":{\"command\":\"python3\"},\"fromB\":{\"command\":\"python3\"}}}")
    let fromB = try await mcp(b.store)
    #expect(try await a.store.merge(fromB) == .applied)
    #expect(try servers("a") == ["fromB", "keep"])
    _ = try await a.store.capture()
    #expect(try servers("a") == ["fromB", "keep"])
    // A clean Mac receives the account's settings without the removed server.
    #expect(try await c.store.merge(fromB) == .applied)
    #expect(try servers("c") == ["fromB", "keep"])
    #expect(try await c.store.merge(removal) == .alreadyPresent)
    #expect(try servers("c") == ["fromB", "keep"])
  }

  @Test func aSettingsFileDeletedByHandAndMadeAgainRemovesNothingOnTheOtherMac() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    await a.store.use(keys: Self.keys()); await b.store.use(keys: Self.keys())
    func settings(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      // The only settings file in this test is the Claude one in the home folder.
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    try f.write("a/home/.claude/settings.json", "{\"model\":\"first\",\"theme\":\"dark\",\"verbose\":true}")
    #expect(try await b.store.merge(await settings(a.store)) == .applied)
    _ = try await b.store.capture()
    // Mac A: the file is deleted by hand (that Mac only), a look sees it missing, then it is made again with one setting.
    try FileManager.default.removeItem(at: f.url("a/home/.claude/settings.json"))
    _ = try await a.store.capture()
    try f.write("a/home/.claude/settings.json", "{\"model\":\"second\"}")
    let remade = try await settings(a.store)
    #expect(try await b.store.merge(remade) == .applied)
    // A later look on A, with the file unchanged, still removes nothing.
    let later = try await settings(a.store)
    _ = try await b.store.merge(later)
    let json = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/settings.json")))
    #expect(json["model"].string == "second")
    #expect(json["theme"].string == "dark")
    #expect(json["verbose"].bool == true)
    #expect(try NativeRPCValue.parseJSON(Data(contentsOf: f.url("a/home/.claude/settings.json")))["theme"] == .missing)
  }

  @Test func aChangeArrivingBeforeTheNextLookAfterAHandDeleteAndRemakeRemovesNothingOnTheOtherMac() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    await a.store.use(keys: Self.keys()); await b.store.use(keys: Self.keys())
    func settings(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      // The only settings file in this test is the Claude one in the home folder.
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    try f.write("a/home/.claude/settings.json", "{\"model\":\"first\",\"theme\":\"dark\",\"verbose\":true}")
    #expect(try await b.store.merge(await settings(a.store)) == .applied)
    _ = try await b.store.capture()
    // Mac A: deleted by hand, a look sees it missing, then it is made again with one setting.
    try FileManager.default.removeItem(at: f.url("a/home/.claude/settings.json"))
    _ = try await a.store.capture()
    try f.write("a/home/.claude/settings.json", "{\"model\":\"second\"}")
    // A change from Mac B arrives on A before A's next look.
    try f.write("b/home/.claude/settings.json", "{\"model\":\"first\",\"theme\":\"dark\",\"verbose\":true,\"extra\":1}")
    #expect(try await a.store.merge(await settings(b.store)) == .applied)
    // A's next look and its record reaching B remove nothing there.
    _ = try await b.store.merge(await settings(a.store))
    let json = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/settings.json")))
    #expect(json["theme"].string == "dark")
    #expect(json["verbose"].bool == true)
    #expect(json["extra"].number == 1)
  }

  @Test func aSettingResolvesItsRegisteredSecondaryRootBeforeItIsWritten() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    let rootID = UUID().uuidString.lowercased(), extra = try f.folder("a/external-project-root")
    let ca = BackendCloudAISettingsStore.Context(places: a.context.places + [
      .init(kind: .project, identity: rootID, root: extra, chosen: true, projectID: "project", rootID: rootID)],
      home: a.context.home, dataRoot: a.context.dataRoot, appID: a.context.appID, device: f.deviceA, commands: a.context.commands)
    let registry = BackendPROJRegistry(fileURL: f.url("b/registry.json"))
    _ = try await registry.save(.init(id: "project", name: "Project", folders: [f.url("b/project").path]))
    let roots = BackendCloudProjectFolderRoots(registry: registry, folders: nil, file: f.url("b/root-map.json"))
    let places = CloudLeanFixture.Box(b.context.places)
    let source = BackendCloudAISettingsStore(stateRoot: f.url("a/secondary-state"), context: { ca })
    let target = BackendCloudAISettingsStore(stateRoot: f.url("b/secondary-state"), context: {
      .init(places: places.value, home: b.context.home, dataRoot: b.context.dataRoot, appID: b.context.appID,
        device: f.deviceB, commands: b.context.commands)
    }, resolveProject: { project, root in
      _ = try await roots.resolve([BackendCloudProjectFolderRoots.key(project: project, root: root)])
      places.value = b.context.places.filter { $0.kind != .project } +
        BackendCloudProjectFolderRoots.bootPlaces(projects: try await registry.projects(), roots: try await roots.roots())
    })
    await source.use(keys: Self.keys()); await target.use(keys: Self.keys())
    let value = NativeRPCValue.object([.init("workspacePath", .string(extra.path))])
    try f.write("a/home/.claude/settings.json", data: value.encodedJSON())
    let record = try #require(await source.capture().first)
    #expect(try await target.merge(record) == .applied)
    #expect(try await target.verify(record, outcome: .applied))
    let key = BackendCloudProjectFolderRoots.key(project: "project", root: rootID)
    let destination = try #require(try await roots.roots()[key])
    let arrived = try NativeRPCValue.parseJSON(Data(contentsOf: f.url("b/home/.claude/settings.json")))
    #expect(arrived["workspacePath"].string == destination.path)
    #expect(CloudProjectFoldersRules.realFolder(destination))
    #expect(try await registry.projects().first { $0.id == "project" }?.folders.contains(destination.path) == true)
  }

  @Test func settingsUseTheExistingSealedDeleteOwnerAndNeverUndoAHandRemoval() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    let wa = Self.wrapper(a, f: f, name: "a"), wb = Self.wrapper(b, f: f, name: "b")
    await wa.use(keys: Self.keys()); await wb.use(keys: Self.keys())
    try f.write("a/home/.gemini/settings.json", "{\"model\":\"travel\"}")
    let record = try #require(await wa.capture().first)
    #expect(try await wb.merge(record) == .applied)
    _ = try await wb.capture()
    try FileManager.default.removeItem(at: f.url("b/home/.gemini/settings.json"))
    _ = try await wb.capture()
    _ = try await wb.merge(record)
    #expect(!f.exists("b/home/.gemini/settings.json"))
    #expect(try await wb.captureRemovals().isEmpty)
    let ai = CloudDeleteActor(by: .ai, mac: f.deviceA, macName: "A", at: 1_900_000_000_000, group: UUID().uuidString.lowercased())
    let aItem = try #require(await wa.items().first)
    _ = try await wa.deleteItems([aItem], scope: .everywhere, by: ai)
    #expect(!f.exists("a/home/.gemini/settings.json"))
    #expect(try await wa.captureRemovals().count == 1)
    let bin = try #require(await wa.binGroups().first)
    #expect(try await wa.putBackGroup(bin.id).count == 1)
    #expect(f.text("a/home/.gemini/settings.json")?.contains("travel") == true)
  }

  /// His real case (review R12 MUST-FIX 1): the MacBook keeps its changed settings; the erased Mac mini signs in later
  /// with fresh defaults and sends them before it has received anything. The MacBook is not overwritten by those
  /// defaults, and the fresh Mac mini receives the MacBook's settings.
  @Test func anExistingMacKeepsItsSettingsWhenAFreshMacsDefaultsArriveAndTheFreshMacReceivesThem() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await Self.side(f, "a", device: f.deviceA), b = try await Self.side(f, "b", device: f.deviceB)
    let clockA = ReleasedSettingsClock(1_800_000_000_000), clockB = ReleasedSettingsClock(1_900_000_000_000)
    let macBook = BackendCloudAISettingsStore(stateRoot: f.url("a/clocked"), context: { a.context }, now: { clockA.at })
    let mini = BackendCloudAISettingsStore(stateRoot: f.url("b/clocked"), context: { b.context }, now: { clockB.at })
    await macBook.use(keys: Self.keys()); await mini.use(keys: Self.keys())
    let guardCommand = "${CLAUDE_PROJECT_DIR}/.claude/hooks/guard.sh"
    let hookA = try #require(a.context.commands["claude/PreToolUse"]), hookB = try #require(b.context.commands["claude/PreToolUse"])
    func ours(_ command: String) -> NativeRPCValue {
      .object([.init("matcher", .string("")), .init("hooks", .array([.object([
        .init("type", .string("command")), .init("command", .string(command)), .init("timeout", .number(5))])]))])
    }
    let his = NativeRPCValue.object([.init("matcher", .string("Bash")), .init("hooks", .array([.object([
      .init("type", .string("command")), .init("command", .string(guardCommand))])]))])
    func settings(model: String, hooks: [NativeRPCValue]) -> NativeRPCValue {
      .object([.init("model", .string(model)), .init("hooks", .object([.init("PreToolUse", .array(hooks))]))])
    }
    func record(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    func read(_ name: String) throws -> (model: String?, commands: [String]) {
      let json = try NativeRPCValue.parseJSON(Data(contentsOf: f.url(name + "/home/.claude/settings.json")))
      let commands = (json["hooks"]["PreToolUse"].elements ?? []).flatMap { ($0["hooks"].elements ?? []).compactMap { $0["command"].string } }
      return (json["model"].string, commands)
    }
    // The MacBook: his settings with his own guard, looked at once, then changed by him.
    try f.write("a/home/.claude/settings.json", data: settings(model: "his-model", hooks: [ours(hookA), his]).encodedJSON())
    _ = try await record(macBook)
    clockA.at = 1_850_000_000_000
    try f.write("a/home/.claude/settings.json", data: settings(model: "his-newer-model", hooks: [ours(hookA), his]).encodedJSON())
    let fromMacBook = try await record(macBook)
    // The erased Mac mini, later: only fresh defaults, sent before anything arrived.
    try f.write("b/home/.claude/settings.json", data: settings(model: "default", hooks: [ours(hookB)]).encodedJSON())
    let freshDefaults = try await record(mini)
    // The fresh Mac mini receives the MacBook's settings, with its own hook command.
    #expect(try await mini.merge(fromMacBook) == .applied)
    #expect(try await mini.verify(fromMacBook, outcome: .applied))
    #expect(try read("b").model == "his-newer-model")
    #expect(try read("b").commands.sorted() == [guardCommand, hookB].sorted())
    // The fresh defaults arriving later do not replace the MacBook's settings.
    _ = try await macBook.merge(freshDefaults)
    #expect(try read("a").model == "his-newer-model")
    #expect(try read("a").commands.sorted() == [guardCommand, hookA].sorted())
    // And they travel: each Mac's next look carries his settings, and the other Mac keeps them.
    _ = try await mini.merge(try await record(macBook))
    _ = try await macBook.merge(try await record(mini))
    #expect(try read("a").model == "his-newer-model" && read("b").model == "his-newer-model")
    #expect(try read("a").commands.contains(guardCommand) && read("b").commands.contains(guardCommand))
  }
}

private final class ReleasedSettingsClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int64
  init(_ value: Int64) { self.value = value }
  var at: Int64 {
    get { lock.withLock { value } }
    set { lock.withLock { value = newValue } }
  }
}
