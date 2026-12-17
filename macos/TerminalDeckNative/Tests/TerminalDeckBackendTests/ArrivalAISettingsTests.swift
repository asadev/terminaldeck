import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalAISettingsTests")
struct ArrivalAISettingsTests {
  typealias AI = BackendArrivalAISettings
  typealias Fields = BackendArrivalAISettingsFields

  private func path(_ segments: [String], project: Bool = false) throws -> PortablePath {
    try PortablePath(anchor: project ? .project : .home, projectId: project ? "project-fixture" : nil,
                     rootId: project ? "root-fixture" : nil, segments: segments)
  }
  private func paths(destination: Bool = false) throws -> BackendArrivalPaths {
    try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: destination ? "/fixture/receiver" : "/fixture/source"),
      .init(identity: path([], project: true), localPath: destination ? "/fixture/receiver/Terminal Deck/Projects/Riley's اُردُو" : "/fixture/source/Project")
    ], inspect: { _ in .missing }, entries: { _ in [] }, tool: { tool in
      guard tool.toolId == "python3" else { throw ArrivalPathFailure.missingTool }
      return "/fixture/tools/python3"
    })
  }
  private func source(_ id: String, provider: String = "codex", format: Fields.Format = .toml,
                      file: [String]? = nil, role: AI.Role = .settings, beforeSession: Bool = true,
                      profileId: String = "default", scope: AI.Scope = .home, declarations: [Fields.Binding] = []) throws -> AI.Source {
    AI.Source(id: id, provider: provider, profileId: profileId, scope: scope,
              file: try path(file ?? [".codex", id + (format == .toml ? ".toml" : ".json")], project: scope == .project),
              format: format, role: role, beforeSession: beforeSession, executable: role == .asset, declarations: declarations)
  }
  private func capture(_ sources: [AI.Source], _ memory: Memory, previous: [AI.Record] = [], at: Int64 = 10,
                       by: String = "device-a", complete: Bool = true) async throws -> AI.Snapshot {
    try await AI.capture(previous: previous, by: by, at: at, ports: memory.capturePorts(sources, paths: paths(), complete: complete))
  }
  private func begin(_ owner: AI, _ snapshot: AI.Snapshot, generation: String = "1") async throws {
    try await owner.begin(generation: generation, requirements: snapshot.records.filter(\.beforeSession).map {
      AI.Requirement(recordId: $0.recordId, provider: $0.provider, profileId: $0.profileId)
    })
  }

  @Test func codexModelApprovalSandboxHooksAndChosenGuardAreVerifiedBeforeReady() async throws {
    let memory = Memory()
    memory.input("config", "model = \"fixture-model\"\napproval_policy = \"on-request\"\nsandbox_mode = \"workspace-write\"\n[features]\nhooks = true\n")
    memory.input("hooks", #"{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"python3 guard.py"}]}]}}"#)
    memory.input("guard", "print('synthetic guard')\n")
    let command = Fields.Command(tool: .init(toolId: "python3"), arguments: [.path(try path([".claude", "hooks", "guard.py"], project: true))])
    let config = try source("config", file: [".codex", "config.toml"])
    let hooks = try source("hooks", format: .json, file: [".codex", "hooks.json"], declarations: [
      .init(pointer: "/hooks/PreToolUse/0/hooks/0/command", projection: .command(command))
    ])
    let guardFile = try source("guard", provider: "codex", format: .asset, file: [".claude", "hooks", "guard.py"], role: .asset, scope: .project)
    let snapshot = try await capture([config, hooks, guardFile], memory)
    let owner = AI()
    try await begin(owner, snapshot)
    let initial = await owner.status()
    #expect(!initial.ready)
    #expect(initial.waiting.count == 3)
    do { try await owner.beforeFirstLocalSession(provider: "codex"); Issue.record("Session gate opened before placement") }
    catch { #expect(error as? AI.Failure == .settingsNotReady) }
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    #expect(result.verifiedRecords.count == 3)
    #expect(result.waiting.isEmpty)
    try await owner.beforeFirstLocalSession(provider: "codex")
    let toml = try #require(memory.output("config"))
    #expect(String(decoding: toml, as: UTF8.self).contains("model = \"fixture-model\""))
    #expect(String(decoding: toml, as: UTF8.self).contains("approval_policy = \"on-request\""))
    #expect(String(decoding: toml, as: UTF8.self).contains("sandbox_mode = \"workspace-write\""))
    #expect(memory.output("guard") == Data("print('synthetic guard')\n".utf8))
    let hookBytes = try #require(memory.output("hooks"))
    let hookTree = try CloudWire.decode(CloudValue.self, from: hookBytes).raw
    #expect(hookTree["hooks"]["PreToolUse"].elements?.count == 1)
    #expect(memory.events().filter { $0.hasPrefix("checked:") }.count == 3)
  }

  @Test func concurrentPerFieldMergeKeepsBothEditsAndReplayedStamps() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = \"old\"\napproval_policy = \"on-request\"\nsandbox_mode = \"read-only\"\n")
    let base = try await capture([input], memory)
    memory.input("config", "model = \"new\"\napproval_policy = \"on-request\"\nsandbox_mode = \"read-only\"\n")
    let left = try await capture([input], memory, previous: base.records, at: 20, by: "device-a")
    memory.input("config", "model = \"old\"\napproval_policy = \"on-request\"\nsandbox_mode = \"workspace-write\"\n")
    let right = try await capture([input], memory, previous: base.records, at: 20, by: "device-b")
    let merged = try AI.merge(left.records[0], right.records[0])
    #expect(merged.fields["/model"]?.value == Fields.tomlToken("\"new\""))
    #expect(merged.fields["/sandbox_mode"]?.value == Fields.tomlToken("\"workspace-write\""))
    #expect(merged.fields["/approval_policy"]?.changedAt == 10)
    #expect(try AI.merge(merged, right.records[0]) == merged)
    #expect(try AI.merge(right.records[0], left.records[0]).fields == merged.fields)
  }

  @Test func concurrentTieUsesDeviceIdentityAndSameStampDifferentValueIsRefused() async throws {
    let a = Fields.Field(value: CloudValue(.string("a")), changedAt: 10, by: "a")
    let b = Fields.Field(value: CloudValue(.string("b")), changedAt: 10, by: "b")
    #expect(try Fields.merge(["/model": a], ["/model": b])["/model"] == b)
    #expect(try Fields.merge(["/model": b], ["/model": a])["/model"] == b)
    let corrupt = Fields.Field(value: CloudValue(.string("different")), changedAt: 10, by: "a")
    #expect(throws: CloudFailure.idReused) { try Fields.merge(["/model": a], ["/model": corrupt]) }
  }

  @Test func unknownJSONFieldsAndOpaqueArraysSurvivePlacement() async throws {
    let memory = Memory(), input = try source("settings", provider: "gemini", format: .json)
    memory.input("settings", #"{"model":"fixture","future":{"flag":true,"unknown-list":[{"x":1},"two"]},"empty":{}}"#)
    let snapshot = try await capture([input], memory)
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let placed = try CloudWire.decode(CloudValue.self, from: #require(memory.output("settings"))).raw
    #expect(placed["future"]["flag"] == .bool(true))
    #expect(placed["future"]["unknown-list"].elements?.count == 2)
    #expect(placed["empty"].fields?.isEmpty == true)
  }

  @Test func unknownTOMLTypesCommentsMultilineAndQuotedDottedKeysAreKept() async throws {
    let text = """
    # keep this comment
    model = "fixture" # keep inline comment
    future_date = 2026-11-26T00:00:00Z
    future_big = 9_223_372_036_854_775_807
    future_inline = { opaque = [1, 2], flag = true }
    prose = '''
    [not a table]
    do not translate /fixture/source/Project here
    '''
    [mcp_servers."with.dot"]
    command = "fixture-tool"
    unknown = [
      "one", # nested comment
      "two",
    ]
    """ + "\n"
    let parsed = try Fields.parse(Data(text.utf8), format: .toml)
    #expect(try Fields.render(parsed, values: parsed.values) == Data(text.utf8))
    #expect(parsed.values["/mcp_servers/with.dot/unknown"] != nil)
    var values = parsed.values
    values["/model"] = Fields.tomlToken("\"replacement\"")
    let written = String(decoding: try Fields.render(parsed, values: values), as: UTF8.self)
    #expect(written.contains("model = \"replacement\" # keep inline comment"))
    #expect(written.contains("future_date = 2026-11-26T00:00:00Z"))
    #expect(written.contains("future_big = 9_223_372_036_854_775_807"))
    #expect(written.contains("do not translate /fixture/source/Project here"))
  }

  @Test func newTOMLFieldsJoinExistingTablesWithoutDiscardingLocalUnknowns() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = \"a\"\n[features]\nhooks = true\n")
    let incoming = try await capture([input], memory)
    memory.input("config", "model = \"a\"\nfuture_local = 42\n[features]\nhooks = true\nfuture_switch = false\n")
    let local = try await capture([input], memory, at: 20, by: "device-b")
    let merged = try AI.merge(incoming.records[0], local.records[0])
    let values = try Fields.parse(merged.document, format: .toml).values
    #expect(values["/future_local"] == Fields.tomlToken("42"))
    #expect(values["/features/future_switch"] == Fields.tomlToken("false"))
    #expect(values["/features/hooks"] == Fields.tomlToken("true"))
  }

  @Test func hookWithSpacesApostropheAndUnicodeUsesSharedArgvSerializer() async throws {
    let memory = Memory()
    let command = Fields.Command(tool: .init(toolId: "python3"), arguments: [.path(try path([".claude", "hooks", "guard.py"], project: true)), .literal("--fixture")])
    let input = try source("hooks", format: .json, declarations: [.init(pointer: "/hooks/PreToolUse/0/command", projection: .command(command))])
    memory.input("hooks", #"{"hooks":{"PreToolUse":[{"command":"python3 /fixture/source/Project/.claude/hooks/guard.py --fixture"}]},"prose":"leave /fixture/source/Project alone"}"#)
    let snapshot = try await capture([input], memory)
    let sealed = try CloudWire.canonical(snapshot)
    #expect(!String(decoding: sealed, as: UTF8.self).contains("python3 /fixture/source"))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let output = try CloudWire.decode(CloudValue.self, from: #require(memory.output("hooks"))).raw
    let emitted = try #require(output["hooks"]["PreToolUse"].elements?.first?["command"].string)
    let expected = try paths(destination: true).shellCommand(paths(destination: true).invocation(command.tool, arguments: command.arguments), syntax: .posixArgv)
    #expect(emitted == expected)
    #expect(emitted.contains("Riley'\"'\"'s اُردُو"))
    #expect(output["prose"].string == "leave /fixture/source/Project alone")
  }

  @Test func rotatingAuthFilesAreExcludedBeforeReadAcrossProfilesAndProjects() async throws {
    let memory = Memory()
    let inputs = [
      try source("codex-auth", format: .json, file: ["profiles", "work", "auth.json"], profileId: "work", scope: .profile),
      try source("claude-auth", provider: "claude", format: .json, file: [".claude", ".credentials.json"]),
      try source("gemini-auth", provider: "gemini", format: .json, file: [".gemini", "oauth_creds.json"], scope: .project),
      try source("explicit-auth", provider: "agents", format: .json, file: ["custom-login"], role: .rotatingAuthentication)
    ]
    let snapshot = try await capture(inputs, memory)
    #expect(snapshot.records.isEmpty)
    #expect(snapshot.excludedAuthenticationFiles == 4)
    #expect(memory.events().isEmpty)
  }

  @Test func staticAPIAndMCPKeysTravelAndOnlyRotatingInlineAuthenticationIsRemoved() async throws {
    let memory = Memory(), input = try source("settings", provider: "claude", format: .json)
    memory.input("settings", #"{"model":"fixture","env":{"OPENAI_API_KEY":"synthetic-api-only"},"mcpServers":{"demo":{"env":{"TOKEN":"synthetic-mcp-only"}}},"refresh_token":"synthetic-never-copy","security":{"accessToken":"synthetic-portable-access"}}"#)
    let snapshot = try await capture([input], memory)
    let ordinary = String(decoding: try CloudWire.canonical(snapshot), as: UTF8.self)
    #expect(!ordinary.contains("synthetic-api-only"))
    #expect(!ordinary.contains("synthetic-mcp-only"))
    #expect(!ordinary.contains("synthetic-never-copy"))
    #expect(snapshot.records[0].secretRefs.count == 4)
    #expect(snapshot.excludedAuthenticationFields == 1)
    let owner = AI()
    try await begin(owner, snapshot)
    memory.setKeysLocked(true)
    let locked = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(!locked.status.ready)
    #expect(locked.waiting["settings"] == .keys)
    #expect(memory.output("settings") == nil)
    memory.setKeysLocked(false)
    let placed = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(placed.status.ready)
    let output = try CloudWire.decode(CloudValue.self, from: #require(memory.output("settings"))).raw
    #expect(output["env"]["OPENAI_API_KEY"].string == "synthetic-api-only")
    #expect(output["refresh_token"] == .missing)
    #expect(output["security"]["accessToken"].string == "synthetic-portable-access")
  }

  @Test func tomlStaticKeysAndInlineMCPSecretsAreLockedAndRestoredLosslessly() async throws {
    let memory = Memory(), input = try source("config")
    let text = "model = \"fixture\"\napi_key = 'synthetic-only'\n[mcp_servers.demo]\nenv = { TOKEN = \"synthetic-inline\", ORDINARY = \"keep\" }\n"
    memory.input("config", text)
    let snapshot = try await capture([input], memory)
    #expect(snapshot.records[0].secretRefs.count == 3)
    #expect(!String(decoding: snapshot.records[0].document, as: UTF8.self).contains("synthetic-inline"))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    #expect(memory.output("config") == Data(text.utf8))
  }

  @Test func allScopeAssetsAreCountedWhileOnlyRequiredDefinitionsBlockFirstUse() async throws {
    let memory = Memory()
    let inputs = [
      try source("home", provider: "claude", format: .json, file: [".claude", "settings.json"]),
      try source("profile", provider: "gemini", format: .json, profileId: "work", scope: .profile),
      try source("project", format: .json, scope: .project),
      try source("large-skill", provider: "agents", format: .asset, file: ["skills", "fixture.bin"], role: .asset, beforeSession: false)
    ]
    memory.input("home", "{}")
    memory.input("profile", "{}")
    memory.input("project", "{}")
    memory.input("large-skill", Data([0, 1, 2, 3, 255]))
    let snapshot = try await capture(inputs, memory)
    #expect(snapshot.items == 4)
    #expect(snapshot.assets == 1)
    #expect(snapshot.logicalBytes == 11)
    #expect(snapshot.records.map(\.scope).contains(.profile))
    let owner = AI()
    try await begin(owner, snapshot)
    memory.fail("large-skill")
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    #expect(result.verifiedRecords.count == 3)
    #expect(result.waiting["large-skill"] == .unavailable)
  }

  @Test func instanceHookComesFromDestinationLifecycleOwner() async throws {
    let memory = Memory()
    memory.input("hooks", #"{"hooks":{"Stop":[{"command":"curl -K '/fixture/source/hook/hook-endpoint.conf'"}]}}"#)
    let input = try source("hooks", format: .json, declarations: [.init(pointer: "/hooks/Stop/0/command", projection: .instanceHook("codex-stop"))])
    let snapshot = try await capture([input], memory)
    #expect(!String(decoding: snapshot.records[0].document, as: UTF8.self).contains("hook-endpoint.conf"))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let output = try CloudWire.decode(CloudValue.self, from: #require(memory.output("hooks"))).raw
    #expect(output["hooks"]["Stop"].elements?.first?["command"].string == "destination-instance-hook")
  }

  @Test func failedReadBackAndCASNeverOpenTheSessionGate() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = \"fixture\"\n")
    let snapshot = try await capture([input], memory)
    let owner = AI()
    try await begin(owner, snapshot)
    memory.setBadReadBack(true)
    let failed = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(!failed.status.ready)
    #expect(failed.waiting["config"] == .integrity)
    memory.setBadReadBack(false)
    memory.setConflict(true)
    memory.input("config", "model = \"new-fixture\"\n")
    let changed = try await capture([input], memory, previous: snapshot.records, at: 20)
    let conflict = try await owner.place(changed, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(!conflict.status.ready)
    #expect(conflict.waiting["config"] == .conflict)
  }

  @Test func missingCatalogFailedScanAndLocalDeletionMarksStayWaiting() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = \"fixture\"\n")
    await #expect(throws: AI.Failure.incompleteInventory) { try await capture([input], memory, complete: false) }
    let owner = AI()
    #expect(!(await owner.status()).ready)
    try await owner.begin(generation: "1", requirements: nil)
    #expect(!(await owner.status()).ready)
    let snapshot = try await capture([input], memory)
    try await begin(owner, snapshot)
    memory.suppress("config")
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(!result.status.ready)
    #expect(result.waiting["config"] == .localCopySuppressed)
    #expect(memory.output("config") == nil)
  }

  @Test func declaredPathMovesWithoutRewritingUnknownProseAndUnknownShellWaits() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "cwd = \"/fixture/source/Project\"\nprose = \"leave /fixture/source/Project alone\"\n")
    let snapshot = try await capture([input], memory)
    #expect(snapshot.records[0].pathFields.count == 1)
    #expect(snapshot.records[0].fields["/cwd"]?.value == Fields.tomlToken("\"${TD_PROJECT:project-fixture:root-fixture}\""))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let written = String(decoding: try #require(memory.output("config")), as: UTF8.self)
    #expect(written.contains("/fixture/receiver/Terminal Deck/Projects/Riley's اُردُو"))
    #expect(written.contains("prose = \"leave /fixture/source/Project alone\""))
    memory.input("config", "command = \"python3 /fixture/source/Project/guard.py | cat\"\n")
    await #expect(throws: Fields.Failure.missingBinding) { try await capture([input], memory) }
  }

  @Test func replayCaptureKeepsStampsAndAbsentFieldsDoNotBecomeDeletes() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = \"fixture\"\nfuture = 42\n")
    let first = try await capture([input], memory)
    let same = try await capture([input], memory, previous: first.records, at: 999)
    #expect(same.records[0].fields == first.records[0].fields)
    memory.input("config", "model = \"fixture\"\n")
    let shortened = try await capture([input], memory, previous: first.records, at: 1000)
    #expect(shortened.records[0].fields["/future"] == first.records[0].fields["/future"])
    #expect(try Fields.parse(shortened.records[0].document, format: .toml).values["/future"] == Fields.tomlToken("42"))
  }

  @Test func malformedDuplicateFieldsNeverMeanEmptySuccessAndUnknownArrayTablesAreRetained() async throws {
    #expect(throws: (any Error).self) { try Fields.parse(Data(#"{"model":"a","model":"b"}"#.utf8), format: .json) }
    #expect(throws: Fields.Failure.duplicateField) { try Fields.parse(Data("model = 'a'\nmodel = 'b'\n".utf8), format: .toml) }
    let unknown = Data("model = 'fixture'\n[[unknown_array_table]]\nvalue = 1\n[[unknown_array_table]]\nvalue = 2\n[future]\nother = true\n".utf8)
    let parsed = try Fields.parse(unknown, format: .toml)
    #expect(try Fields.render(parsed, values: parsed.values) == unknown)
    #expect(parsed.values["/unknown_array_table"] != nil)
  }

  @Test func wirePayloadCarriesSharedRefsAndUsesDecimalByteCounts() async throws {
    let memory = Memory(), input = try source("settings", format: .json)
    memory.input("settings", #"{"cwd":"/fixture/source/Project","api_key":"synthetic-only"}"#)
    let snapshot = try await capture([input], memory)
    let bytes = try CloudWire.canonical(snapshot.records[0])
    let wire = try CloudWire.decode(CloudValue.self, from: bytes).raw
    #expect(wire["rawBytes"].string != nil)
    #expect(wire["secretRefs"].elements?.count == 2)
    #expect(wire["pathFields"].elements?.count == 1)
    #expect(try CloudWire.decode(AI.Record.self, from: bytes) == snapshot.records[0])
  }

  @Test func handDeleteKeepsPublishedDataAndWithheldCopiesAreNeverReadOrRepublished() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\n")
    let snapshot = try await capture([input], memory)
    let reads = memory.events().filter { $0.hasPrefix("read:") }.count
    memory.suppress("config")
    #expect(try await capture([input], memory, previous: snapshot.records).records == snapshot.records)
    #expect(try await capture([], memory, previous: snapshot.records).records == snapshot.records)
    #expect(memory.events().filter { $0.hasPrefix("read:") }.count == reads)
    memory.withhold("config")
    #expect(try await capture([input], memory, previous: snapshot.records).records.isEmpty)
    #expect(try await capture([], memory, previous: snapshot.records).records.isEmpty)
    #expect(memory.events().filter { $0.hasPrefix("read:") }.count == reads)
  }

  @Test func inlineCredentialsNeverLockRotatingTokensAndProseMentionsRemainOpaque() async throws {
    let memory = Memory(), input = try source("settings", provider: "claude", format: .json)
    memory.input("settings", #"{"credentials":{"refresh_token":"never-lock-synthetic","api_key":"static-synthetic"},"prose":"refresh_token = a description"}"#)
    let snapshot = try await capture([input], memory)
    #expect(snapshot.excludedAuthenticationFields == 1)
    #expect(!memory.secretsContain("never-lock-synthetic"))
    #expect(memory.secretsContain("static-synthetic"))
    #expect(snapshot.records[0].fields["/prose"]?.value.raw.string == "refresh_token = a description")
    let toml = try source("config")
    memory.input("config", "prose = 'refresh_token = a description'\n")
    let opaque = try await capture([toml], memory)
    #expect(opaque.excludedAuthenticationFields == 0)
    #expect(opaque.records[0].secretRefs.count == 1)
    #expect(opaque.records[0].original?.sanitized == false)
  }

  @Test func emptyTOMLTablesAcceptNewFieldsAndUnknownSectionsWithSecretsRemainAvailable() async throws {
    let parsed = try Fields.parse(Data("model = 'fixture'\n[features]\n".utf8), format: .toml)
    var values = parsed.values
    values["/features/hooks"] = Fields.tomlToken("true")
    #expect(try Fields.parse(Fields.render(parsed, values: values), format: .toml).values["/features/hooks"] == Fields.tomlToken("true"))
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\n[[future_plugins]]\nTOKEN = 'synthetic-section'\nopaque = 42\n")
    let snapshot = try await capture([input], memory)
    #expect(snapshot.records[0].secretRefs.count == 2)
    #expect(!String(decoding: snapshot.records[0].document, as: UTF8.self).contains("synthetic-section"))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let output = String(decoding: try #require(memory.output("config")), as: UTF8.self)
    #expect(output.contains("[[future_plugins]]"))
    #expect(output.contains("TOKEN = 'synthetic-section'"))
    #expect(output.contains("opaque = 42"))
  }

  @Test func replayAndOlderAssetsVerifyWithoutRewritingSettledVersions() async throws {
    let memory = Memory(), input = try source("guard", format: .asset, role: .asset)
    memory.input("guard", "older synthetic guard")
    let old = try await capture([input], memory)
    memory.input("guard", "newer synthetic guard with another length")
    let newer = try await capture([input], memory, previous: old.records, at: 20)
    let owner = AI()
    try await begin(owner, newer)
    let first = try await owner.place(newer, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(first.status.ready)
    let committed = memory.events().filter { $0.hasPrefix("committed:") }.count
    let replay = try await owner.place(old, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(replay.status.ready)
    #expect(memory.events().filter { $0.hasPrefix("committed:") }.count == committed)
    #expect(memory.output("guard") == Data("newer synthetic guard with another length".utf8))
  }

  @Test func clockRollbackAndPreviouslyEmptyDocumentsKeepCausalChanges() async throws {
    let memory = Memory(), input = try source("settings", format: .json)
    memory.input("settings", "{}")
    let empty = try await capture([input], memory, at: 100)
    memory.input("settings", #"{"model":"first"}"#)
    let first = try await capture([input], memory, previous: empty.records, at: 200)
    memory.input("settings", #"{"model":"second"}"#)
    let second = try await capture([input], memory, previous: first.records, at: 50)
    #expect(second.records[0].fields["/model"]?.changedAt == 201)
    #expect(second.records[0].fields["/model"]?.value.raw.string == "second")
  }

  @Test func instanceEndpointFilesAndRuntimeStateAreExcludedBeforeAnyRead() async throws {
    let memory = Memory()
    let inputs = [
      try source("endpoint", format: .asset, file: ["hook", "hook-endpoint.conf"], role: .asset),
      try source("socket", format: .asset, file: ["hook", "hook.sock"], role: .asset),
      try source("lock", format: .asset, file: ["plugins", "runtime.lock"], role: .asset)
    ]
    let snapshot = try await capture(inputs, memory)
    #expect(snapshot.records.isEmpty)
    #expect(snapshot.excludedLocalStateFiles == 3)
    #expect(memory.events().isEmpty)
  }

  @Test func TOMLCompoundAuthenticationExclusionKeepsStaticSiblingsAndUnknownValues() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\ncredentials = { api_key = 'static-synthetic', refresh_token = 'rotating-never-lock', future = 42 }\n[[plugins]]\napi_key = 'section-static'\nrefresh_token = 'section-never-lock'\n")
    let snapshot = try await capture([input], memory)
    #expect(snapshot.excludedAuthenticationFields == 2)
    #expect(memory.secretsContain("static-synthetic"))
    #expect(memory.secretsContain("section-static"))
    #expect(!memory.secretsContain("rotating-never-lock"))
    #expect(!memory.secretsContain("section-never-lock"))
    let owner = AI()
    try await begin(owner, snapshot)
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(result.status.ready)
    let output = String(decoding: try #require(memory.output("config")), as: UTF8.self)
    #expect(output.contains("api_key = 'static-synthetic'"))
    #expect(output.contains("future = 42"))
    #expect(output.contains("api_key = 'section-static'"))
    #expect(!output.contains("refresh_token"))
  }

  @Test func profileSessionCannotBypassTheSharedSetupBarrier() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\n")
    let snapshot = try await capture([input], memory)
    let owner = AI()
    try await begin(owner, snapshot)
    memory.fail("config")
    let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
    #expect(!result.status.ready)
    do { try await owner.beforeFirstLocalSession(provider: "codex", profileId: "work"); Issue.record("A profile skipped shared P0 settings") }
    catch { #expect(error as? AI.Failure == .settingsNotReady) }
  }

  @Test func compoundSecretPathsProjectInBothJSONAndTOMLWithoutChangingUnknownSiblings() async throws {
    for format in [Fields.Format.json, .toml] {
      let memory = Memory(), input = try source("settings", format: format)
      memory.input("settings", format == .json
        ? #"{"credentials":{"api_key":"static-compound","cwd":"/fixture/source/Project","unknown":"keep"}}"#
        : "credentials = { api_key = 'static-compound', cwd = '/fixture/source/Project', unknown = 'keep' }\n")
      let snapshot = try await capture([input], memory)
      #expect(snapshot.records[0].pathFields.count == 1)
      let owner = AI()
      try await begin(owner, snapshot)
      let result = try await owner.place(snapshot, generation: "1", ports: memory.placePorts(paths: paths(destination: true)))
      #expect(result.status.ready)
      let output = String(decoding: try #require(memory.output("settings")), as: UTF8.self)
      #expect(output.contains("static-compound"))
      #expect(output.contains("keep"))
      #expect(output.contains("/fixture/receiver/Terminal Deck/Projects/Riley's اُردُو"))
      #expect(!output.contains("/fixture/source/Project"))
    }
  }

  @Test func originalBytesAreLockedForAuditAndAuthExceptionsRetainOnlySanitizedBytes() async throws {
    let memory = Memory(), input = try source("settings", format: .json)
    let bytes = Data("{ \"model\" : \"fixture\", \"future\" : 42 }\n".utf8)
    memory.input("settings", bytes)
    let snapshot = try await capture([input], memory)
    let original = try #require(snapshot.records[0].original)
    #expect(!original.sanitized)
    #expect(memory.secret(original.reference) == bytes)
    #expect(original.sha256 == snapshot.records[0].rawSha256)
    memory.input("settings", #"{"model":"fixture","refresh_token":"excluded-audit-synthetic"}"#)
    let filtered = try await capture([input], memory)
    let audit = try #require(filtered.records[0].original)
    #expect(audit.sanitized)
    #expect(!memory.secretsContain("excluded-audit-synthetic"))
  }

  @Test func asyncOwnersCannotAcknowledgeAnOldGenerationOrOverlapPlacements() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\n")
    let snapshot = try await capture([input], memory)
    let owner = AI(), gate = Gate()
    try await begin(owner, snapshot)
    let base = memory.placePorts(paths: try paths(destination: true))
    let ports = AI.PlacePorts(paths: base.paths, current: { id in
      await gate.pause()
      return try await base.current(id)
    }, unlock: base.unlock, instanceHook: base.instanceHook, commit: base.commit, readBack: base.readBack,
                             asset: base.asset, readAsset: base.readAsset)
    let first = Task { try await owner.place(snapshot, generation: "1", ports: ports) }
    await gate.waitForEntry()
    do { _ = try await owner.place(snapshot, generation: "1", ports: base); Issue.record("Overlapping placement was admitted") }
    catch { #expect(error as? CloudFailure == .versionChanged) }
    do { try await begin(owner, snapshot, generation: "2") }
    catch { await gate.release(); throw error }
    await gate.release()
    do { _ = try await first.value; Issue.record("An old generation was acknowledged") }
    catch { #expect(error as? AI.Failure == .settingsNotReady) }
    let status = await owner.status()
    #expect(status.generation == "2")
    #expect(!status.ready)
    #expect(memory.output("config") == nil)
  }

  @Test func settingsAfterUnknownArrayTablesStillMergePerField() async throws {
    let memory = Memory(), input = try source("config")
    memory.input("config", "model = 'fixture'\n[[plugins]]\nname = 'old'\n[future]\nflag = false\n")
    let base = try await capture([input], memory)
    memory.input("config", "model = 'fixture'\n[[plugins]]\nname = 'new'\n[future]\nflag = false\n")
    let left = try await capture([input], memory, previous: base.records, at: 20, by: "a")
    memory.input("config", "model = 'fixture'\n[[plugins]]\nname = 'old'\n[future]\nflag = true\n")
    let right = try await capture([input], memory, previous: base.records, at: 20, by: "b")
    let merged = try AI.merge(left.records[0], right.records[0])
    #expect(merged.fields["/future/flag"]?.value == Fields.tomlToken("true"))
    #expect(String(decoding: merged.document, as: UTF8.self).contains("name = 'new'"))
  }

  private actor Gate {
    private var entered = false
    private var entry: CheckedContinuation<Void, Never>?
    private var paused: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true
      entry?.resume(); entry = nil
      await withCheckedContinuation { paused = $0 }
    }
    func waitForEntry() async {
      if entered { return }
      await withCheckedContinuation { entry = $0 }
    }
    func release() { paused?.resume(); paused = nil }
  }

  /// All outside calls are in-memory injections. No disk/provider/service/environment reads.
  private final class Memory: @unchecked Sendable {
    private struct State {
      var inputs: [String: Data] = [:]
      var secrets: [String: Data] = [:]
      var placements: [String: AI.Placement] = [:]
      var revisions: [String: Int] = [:]
      var events: [String] = []
      var suppressed: Set<String> = []
      var withheld: Set<String> = []
      var failed: Set<String> = []
      var keysLocked = false
      var badReadBack = false
      var conflict = false
    }
    private let lock = NSLock()
    private var state = State()
    func input(_ id: String, _ value: String) { input(id, Data(value.utf8)) }
    func input(_ id: String, _ value: Data) { lock.withLock { state.inputs[id] = value } }
    func output(_ id: String) -> Data? { lock.withLock { state.placements[id]?.bytes } }
    func secret(_ id: String) -> Data? { lock.withLock { state.secrets[id] } }
    func events() -> [String] { lock.withLock { state.events } }
    func setKeysLocked(_ value: Bool) { lock.withLock { state.keysLocked = value } }
    func setBadReadBack(_ value: Bool) { lock.withLock { state.badReadBack = value } }
    func setConflict(_ value: Bool) { lock.withLock { state.conflict = value } }
    func fail(_ id: String) { _ = lock.withLock { state.failed.insert(id) } }
    func suppress(_ id: String) { _ = lock.withLock { state.suppressed.insert(id) } }
    func withhold(_ id: String) { _ = lock.withLock { state.withheld.insert(id) } }
    func secretsContain(_ value: String) -> Bool {
      lock.withLock { state.secrets.values.contains { String(decoding: $0, as: UTF8.self).contains(value) } }
    }
    func capturePorts(_ sources: [AI.Source], paths: BackendArrivalPaths, complete: Bool) -> AI.CapturePorts {
      AI.CapturePorts(inventory: { AI.Inventory(sources: sources, complete: complete) }, read: { source in
        try self.lock.withLock {
          self.state.events.append("read:" + source.id)
          guard let bytes = self.state.inputs[source.id] else { throw CloudFailure.unavailable }
          return bytes
        }
      }, disposition: { id in
        self.lock.withLock {
          if self.state.withheld.contains(id) { return .withheld }
          return self.state.suppressed.contains(id) ? .keepPublished : .active
        }
      }, lock: { input in
        self.lock.withLock {
          let id = BackendCloudBrainMemoryHash.bytes(Data((input.recordId + input.pointer + input.sha256).utf8))
          self.state.secrets[id] = input.bytes
          return id
        }
      }, asset: { source in
        try self.lock.withLock {
          self.state.events.append("asset-read:" + source.id)
          guard let bytes = self.state.inputs[source.id] else { throw CloudFailure.unavailable }
          let digest = BackendCloudBrainMemoryHash.bytes(bytes)
          let ref = source.id + "-" + digest
          self.state.secrets[ref] = bytes
          return AI.Asset(secretRef: ref, rawBytes: Int64(bytes.count), rawSha256: digest)
        }
      }, paths: paths)
    }
    func placePorts(paths: BackendArrivalPaths) -> AI.PlacePorts {
      AI.PlacePorts(paths: paths, current: { id in
        self.lock.withLock {
          if self.state.suppressed.contains(id) { return .notOnThisDevice }
          return .available(record: self.state.placements[id]?.record, revision: self.state.revisions[id].map(String.init))
        }
      }, unlock: { id in
        try self.lock.withLock {
          guard !self.state.keysLocked else { throw CloudFailure.secretsLocked }
          guard let bytes = self.state.secrets[id] else { throw CloudFailure.unavailable }
          return bytes
        }
      }, instanceHook: { _ in "destination-instance-hook" }, commit: { placement in
        try self.lock.withLock {
          guard !self.state.failed.contains(placement.record.recordId) else { throw CloudFailure.unavailable }
          guard !self.state.conflict, self.state.revisions[placement.record.recordId].map(String.init) == placement.expectedRevision else { throw CloudFailure.versionChanged }
          self.state.placements[placement.record.recordId] = placement
          self.state.revisions[placement.record.recordId, default: 0] += 1
          self.state.events.append("committed:" + placement.record.recordId)
        }
      }, readBack: { placement in
        try self.lock.withLock {
          guard let written = self.state.placements[placement.record.recordId] else { throw CloudFailure.unavailable }
          self.state.events.append("checked:" + placement.record.recordId)
          return AI.ReadBack(bytes: self.state.badReadBack ? Data() : written.bytes, mode: written.mode)
        }
      }, asset: { placement in
        try self.lock.withLock {
          guard !self.state.keysLocked else { throw CloudFailure.secretsLocked }
          guard !self.state.failed.contains(placement.record.recordId), let bytes = self.state.secrets[placement.secretRef] else { throw CloudFailure.unavailable }
          guard !self.state.conflict, self.state.revisions[placement.record.recordId].map(String.init) == placement.expectedRevision else { throw CloudFailure.versionChanged }
          self.state.placements[placement.record.recordId] = AI.Placement(record: placement.record, destination: placement.destination,
                                                                        bytes: bytes, mode: placement.mode, expectedRevision: placement.expectedRevision)
          self.state.revisions[placement.record.recordId, default: 0] += 1
          self.state.events.append("committed:" + placement.record.recordId)
          self.state.events.append("checked:" + placement.record.recordId)
          return AI.AssetReadBack(rawBytes: self.state.badReadBack ? 0 : Int64(bytes.count), rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), mode: placement.mode)
        }
      }, readAsset: { placement in
        try self.lock.withLock {
          guard let written = self.state.placements[placement.record.recordId] else { throw CloudFailure.unavailable }
          self.state.events.append("checked:" + placement.record.recordId)
          return AI.AssetReadBack(rawBytes: Int64(written.bytes.count), rawSha256: BackendCloudBrainMemoryHash.bytes(written.bytes), mode: written.mode)
        }
      })
    }
  }
}
