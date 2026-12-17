import CryptoKit
import Darwin
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// These are adapter/owner boundary checks over scratch files and synthetic credentials only.
/// No production CLI, provider configuration, Keychain, service or app is opened.
@Suite
struct ArrivalG10Tests {
  @Test func projectAddReachesTheExactFinalOwnerFence() throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let final = G10Counter()
    let result = try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try rig.configuration.cloudMergeProjectDefinition(name: "fixture", definition: G10Scratch.definition, project: rig.root.path,
        requireWriter: {}, beforeReplace: {
          #expect(BackendArrivalW3Keys.mutationAuthority?.account === account)
          #expect(BackendArrivalW3Keys.mutationAuthority?.attachment === attachment)
          final.increment()
        })
    }
    #expect(result == .applied)
    #expect(final.value == 1)
    #expect(try rig.projectDefinitions()["fixture"] == G10Scratch.definition.raw)
    #expect(try rig.temporaries().isEmpty)
  }

  @Test(arguments: [false, true])
  func projectStagedBytesDrainWhenFinalFenceRevoked(attachmentRevoked: Bool) throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let original = Data("{\"mcpServers\":{},\"unrelated\":42}".utf8)
    try original.write(to: rig.projectFile)
    let before = G10Counter()
    #expect(throws: CancellationError.self) {
      try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        _ = try rig.configuration.cloudMergeProjectDefinition(name: "fixture", definition: G10Scratch.definition, project: rig.root.path,
          requireWriter: {
            before.increment()
            if before.value == 1 { (attachmentRevoked ? attachment : account).invalidate() }
          })
      }
    }
    #expect(try Data(contentsOf: rig.projectFile) == original)
    #expect(try rig.temporaries().isEmpty)
    #expect(attachmentRevoked ? account.isActive : attachment.isActive)
  }

  @Test func crashStageCleanupRemovesOnlyThisProjectOwnersTemporaryNames() throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let abandoned = rig.root.appendingPathComponent(".mcp.json.cloud-60606060-6060-4060-8060-606060606060.tmp")
    let unrelated = rig.root.appendingPathComponent(".mcp.json.cloud-personal.tmp")
    let otherOwner = rig.root.appendingPathComponent(".other.cloud-70707070-7070-4070-8070-707070707070.tmp")
    for file in [abandoned, unrelated, otherOwner] { try Data("synthetic incomplete stage".utf8).write(to: file) }
    #expect(try rig.configuration.cloudMergeProjectDefinition(name: "fixture", definition: G10Scratch.definition,
      project: rig.root.path, requireWriter: {}) == .applied)
    #expect(!FileManager.default.fileExists(atPath: abandoned.path))
    #expect(FileManager.default.fileExists(atPath: unrelated.path))
    #expect(FileManager.default.fileExists(atPath: otherOwner.path))
  }

  @Test func projectCASPreservesAConcurrentOwnerSave() throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let original = Data("{\"mcpServers\":{}}".utf8)
    let local = Data("{\"mcpServers\":{},\"local\":true}".utf8)
    try original.write(to: rig.projectFile)
    let result = try BackendCloudSecretsProjectFile.replace(rig.projectFile, expected: original,
      with: Data("{\"replacement\":true}".utf8), beforeReplace: { try local.write(to: rig.projectFile) })
    #expect(!result)
    #expect(try Data(contentsOf: rig.projectFile) == local)
    #expect(try rig.temporaries().isEmpty)
  }

  @Test func projectSymlinkIsRefusedWithoutTouchingItsTarget() throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let target = rig.root.appendingPathComponent("target")
    let bytes = Data("untouched fixture".utf8)
    try bytes.write(to: target)
    try FileManager.default.createSymbolicLink(at: rig.projectFile, withDestinationURL: target)
    #expect(throws: Error.self) {
      _ = try rig.configuration.cloudMergeProjectDefinition(name: "fixture", definition: G10Scratch.definition,
        project: rig.root.path, requireWriter: {})
    }
    #expect(try Data(contentsOf: target) == bytes)
    #expect(try rig.temporaries().isEmpty)
  }

  @Test func projectRemovalUsesFileOwnerAndPreservesUnrelatedBytesLogically() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    try rig.saveProject([.init("fixture", G10Scratch.definition.raw), .init("other", .object([.init("command", .string("local-tool"))]))])
    let calls = G10Counter(), final = G10Counter()
    let cli = rig.cli(calls: calls)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let removed = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try await BackendArrivalW3Keys.$ownerMutationCheck.withValue({ final.increment() }) {
        try await cli.remove(name: "fixture", expecting: G10Scratch.definition, scope: "project", project: rig.root.path, requireWriter: {})
      }
    }
    #expect(removed)
    #expect(calls.value == 0)
    #expect(final.value == 1)
    let root = try NativeRPCValue.parseJSON(Data(contentsOf: rig.projectFile))
    #expect(root["mcpServers"]["fixture"] == .missing)
    #expect(root["mcpServers"]["other"]["command"].string == "local-tool")
    #expect(root["unrelated"].string == "preserved")
  }

  @Test func projectRemovalKeepsAChangedOriginal() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    try rig.saveProject([.init("fixture", .object([.init("command", .string("new-local"))]))])
    let before = try Data(contentsOf: rig.projectFile), calls = G10Counter()
    let removed = try await rig.cli(calls: calls).remove(name: "fixture", expecting: G10Scratch.definition,
      scope: "project", project: rig.root.path, requireWriter: {})
    #expect(!removed)
    #expect(calls.value == 0)
    #expect(try Data(contentsOf: rig.projectFile) == before)
  }

  @Test(arguments: [false, true])
  func revokedProjectRemovalLeavesDefinitionAndNoStage(attachmentRevoked: Bool) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    try rig.saveProject([.init("fixture", G10Scratch.definition.raw)])
    let before = try Data(contentsOf: rig.projectFile)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    (attachmentRevoked ? attachment : account).invalidate()
    await #expect(throws: CancellationError.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        _ = try await rig.cli(calls: G10Counter()).remove(name: "fixture", expecting: G10Scratch.definition,
          scope: "project", project: rig.root.path, requireWriter: {})
      }
    }
    #expect(try Data(contentsOf: rig.projectFile) == before)
    #expect(try rig.temporaries().isEmpty)
  }

  @Test(arguments: ["user", "local"])
  func unsupportedCLIAddNamesTheMissingAuthorityBeforeAnyExternalWork(scope: String) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter(), pathReads = G10Counter()
    let cli = BackendCloudSecretsClaudeMCP(configuration: rig.configuration, loginPath: { pathReads.increment(); return "/synthetic" },
      run: { _, _, _, _, _ in calls.increment(); return G10Scratch.outcome() })
    let before = try rig.privateConfigurationBytes()
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.arrivalCommitUnavailable)) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
        _ = try await cli.add(name: "fixture", definition: G10Scratch.definition, scope: scope,
          project: scope == "local" ? rig.root.path : nil, requireWriter: {})
      }
    }
    #expect(calls.value == 0)
    #expect(pathReads.value == 0)
    #expect(try rig.privateConfigurationBytes() == before)
  }

  @Test(arguments: ["user", "local"])
  func unsupportedCLIRemovalDoesNotEditPrivateConfiguration(scope: String) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    try rig.savePrivate(scope: scope)
    let before = try rig.privateConfigurationBytes(), calls = G10Counter()
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.arrivalCommitUnavailable)) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
        _ = try await rig.cli(calls: calls).remove(name: "fixture", expecting: G10Scratch.definition, scope: scope,
          project: scope == "local" ? rig.root.path : nil, requireWriter: {})
      }
    }
    #expect(calls.value == 0)
    #expect(try rig.privateConfigurationBytes() == before)
  }

  @Test func legacyAccountLifetimeCannotBypassTheCLIRefusal() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter()
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.arrivalCommitUnavailable)) {
      try await CloudArrivalWriteLifetime.$current.withValue(CloudArrivalWriteLifetime()) {
        _ = try await rig.cli(calls: calls).add(name: "fixture", definition: G10Scratch.definition,
          scope: "user", project: nil, requireWriter: {})
      }
    }
    #expect(calls.value == 0)
  }

  @Test func keeperLeaseCannotBypassTheCLIRefusal() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter()
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.arrivalCommitUnavailable)) {
      try await BackendArrivalW3Keys.$keeperLease.withValue(.init(account: .init(), attachment: .init())) {
        _ = try await rig.cli(calls: calls).add(name: "fixture", definition: G10Scratch.definition,
          scope: "user", project: nil, requireWriter: {})
      }
    }
    #expect(calls.value == 0)
  }

  @Test func ordinaryCLIAddRetainsItsCommandAndReadbackBehavior() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter()
    let cli = BackendCloudSecretsClaudeMCP(configuration: rig.configuration, loginPath: { "/synthetic/login-path" }, run: { command, args, env, cwd, timeout in
      calls.increment()
      #expect(command == "claude")
      #expect(Array(args.prefix(6)) == ["mcp", "add-json", "--scope", "user", "--", "fixture"])
      #expect(env["PATH"] == "/synthetic/login-path")
      #expect(cwd == rig.root.path && timeout == 30_000)
      try rig.savePrivate(scope: "user")
      return G10Scratch.outcome()
    })
    let status = try await cli.add(name: "fixture", definition: G10Scratch.definition, scope: "user", project: nil, requireWriter: {})
    #expect(status == .applied)
    #expect(calls.value == 1)
  }

  @Test func ordinaryCLIRemovalRetainsScopeAndReadback() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    try rig.savePrivate(scope: "local")
    let calls = G10Counter()
    let cli = BackendCloudSecretsClaudeMCP(configuration: rig.configuration, loginPath: { "/synthetic" }, run: { _, args, _, cwd, _ in
      calls.increment()
      #expect(args == ["mcp", "remove", "--scope", "local", "--", "fixture"])
      #expect(cwd == rig.root.path)
      try NativeRPCValue.object([]).encodedJSON().write(to: URL(fileURLWithPath: rig.configuration.claudeJSONPath))
      return G10Scratch.outcome()
    })
    #expect(try await cli.remove(name: "fixture", expecting: G10Scratch.definition, scope: "local", project: rig.root.path, requireWriter: {}))
    #expect(calls.value == 1)
  }

  @Test func ordinaryLocalAddKeepsItsExistingUnsupportedPathReason() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter()
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.localScopeParked)) {
      _ = try await rig.cli(calls: calls).add(name: "fixture", definition: G10Scratch.definition, scope: "local", project: rig.root.path, requireWriter: {})
    }
    #expect(calls.value == 0)
  }

  @Test func writerRevocationWhileResolvingPATHPreventsOrdinaryCLIStart() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let gate = G10Barrier(), writer = CloudArrivalWriteLifetime(), calls = G10Counter()
    let cli = BackendCloudSecretsClaudeMCP(configuration: rig.configuration, loginPath: { await gate.pause(); return "/synthetic" },
      run: { _, _, _, _, _ in calls.increment(); return G10Scratch.outcome() })
    let operation = Task { try await cli.add(name: "fixture", definition: G10Scratch.definition,
      scope: "user", project: nil, requireWriter: { try writer.check() }) }
    await gate.entered()
    writer.invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await operation.value }
    #expect(calls.value == 0)
    #expect(try rig.privateConfigurationBytes() == nil)
  }

  @Test(arguments: [false, true])
  func childOutputAndThrownErrorsNeverEnterMCPErrorText(throwsError: Bool) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let cli = BackendCloudSecretsClaudeMCP(configuration: rig.configuration, loginPath: { "/synthetic" }, run: { _, _, _, _, _ in
      if throwsError { throw BackendAccountFailure("fixture-credential transformed-fixture-value") }
      return G10Scratch.outcome(ok: false, stdout: "transformed-fixture-value", stderr: "fixture-credential")
    })
    do {
      _ = try await cli.add(name: "fixture", definition: G10Scratch.definition, scope: "user", project: nil, requireWriter: {})
      Issue.record("Expected a fixed CLI refusal")
    } catch let error as BackendCloudSecretsWaiting {
      let safe = !error.reason.contains("fixture-credential") && !error.reason.contains("transformed-fixture-value")
      #expect(safe)
    }
  }

  @Test func MCPAutomaticStorePreservesExactCapabilityDiagnosis() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let calls = G10Counter()
    let store = try BackendCloudSecretsMCPStore.travelling(claude: rig.cli(calls: calls), thisMac: { "Scratch Mac" }, requireWriter: {})
    let record = try BackendCloudSecretsRecords.record("mcp-user", "fixture", .mcp,
      BackendCloudSecretsMCPStore.Value(definition: G10Scratch.definition))
    await #expect(throws: BackendCloudSecretsWaiting(reason: BackendCloudSecretsClaudeMCP.arrivalCommitUnavailable)) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) { _ = try await store.merge(record) }
    }
    #expect(calls.value == 0)
  }

  @Test(arguments: ["missing", "empty", "broken"])
  func MCPInventoryDistinguishesUnavailableSourceFromTrueZero(state: String) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    if state == "empty" { try rig.saveProject([]) }
    if state == "broken" { try Data("malformed fixture".utf8).write(to: rig.projectFile) }
    let store = try BackendCloudSecretsMCPStore(sourceId: "mcp-project", configuration: rig.configuration, scope: "project", project: rig.root.path,
      mergeDefinition: { _, _ in throw CloudFailure.unavailable })
    if state == "broken" {
      await #expect(throws: Error.self) { _ = try await store.captureRead() }
    } else {
      let capture = try await store.captureRead()
      #expect(capture.records.isEmpty)
      #expect(capture.fileFound == (state == "empty"))
    }
  }

  @Test func APIStoreFinalCommitCarriesBothFencesAndIndependentReadback() async throws {
    let record = try G10Scratch.api(), credentials = G10Credentials(), final = G10Counter()
    let row = try G10Scratch.apiRow(record)
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [record] }, credentials: credentials)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let result = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try await BackendArrivalW3Keys.$ownerMutationCheck.withValue({ final.increment() }) { try await store.merge(row) }
    }
    #expect(result == .applied)
    #expect(final.value == 1)
    #expect(credentials.writes == 1 && credentials.reads >= 2)
    #expect(try await store.verify(row, outcome: .applied))
  }

  @Test(arguments: [false, true])
  func APILookupSuspensionCannotWriteAfterAccountOrAttachmentRevocation(attachmentRevoked: Bool) async throws {
    let record = try G10Scratch.api(), row = try G10Scratch.apiRow(record), credentials = G10Credentials(), gate = G10Barrier()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { await gate.pause(); return [record] }, credentials: credentials)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let operation = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) { try await store.merge(row) }
    }
    await gate.entered()
    (attachmentRevoked ? attachment : account).invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await operation.value }
    #expect(credentials.writes == 0 && credentials.reads == 0)
  }

  @Test func APIStoreDoesNotAcknowledgeAnOwnerThatDidNotPersist() async throws {
    let record = try G10Scratch.api(), credentials = G10Credentials(dropWrites: true)
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [record] }, credentials: credentials)
    await #expect(throws: CloudFailure.checksumMismatch) { _ = try await store.merge(G10Scratch.apiRow(record)) }
    #expect(credentials.writes == 1)
  }

  @Test func APIStoreKeepsOrdinaryAddOnlyAndConflictingEndpointBehavior() async throws {
    let record = try G10Scratch.api(), credentials = G10Credentials(), row = try G10Scratch.apiRow(record)
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [record] }, credentials: credentials)
    #expect(try await store.merge(row) == .applied)
    #expect(try await store.merge(row) == .alreadyPresent)
    #expect(try await store.merge(G10Scratch.apiRow(record, key: "different-fixture-credential")) == .keptBoth)
    let other = try G10Scratch.api(endpoint: "https://different.example.test/v1")
    let destination = BackendCloudSecretsAPIStore(sourceId: "api", records: { [other] }, credentials: credentials)
    #expect(try await destination.merge(row) == .keptBoth)
    #expect(credentials.writes == 1)
  }

  @Test(arguments: ["source", "domain", "account", "payload"])
  func APIRejectsForeignOrDisguisedRecordBeforeCredentialAccess(kind: String) async throws {
    let record = try G10Scratch.api(), valid = try G10Scratch.apiRow(record), credentials = G10Credentials()
    let bad = CloudSecretRecord(sourceId: kind == "source" ? "foreign" : valid.sourceId,
      recordId: kind == "account" ? "not-an-api-account" : valid.recordId,
      domain: kind == "domain" ? CloudSecretsDomain.server.rawValue : valid.domain,
      payload: kind == "payload" ? .init(valid.payload.raw.setting("extra", .bool(true))) : valid.payload)
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [record] }, credentials: credentials)
    await #expect(throws: CloudFailure.invalidRequest) { _ = try await store.merge(bad) }
    #expect(credentials.reads == 0 && credentials.writes == 0)
  }

  @Test func APIAbsentOwnerAndFailedInventoryAreNotEmptySuccess() async throws {
    let record = try G10Scratch.api(), row = try G10Scratch.apiRow(record), credentials = G10Credentials()
    let absent = BackendCloudSecretsAPIStore(sourceId: "api", records: { [] }, credentials: credentials)
    await #expect(throws: CloudFailure.unavailable) { _ = try await absent.merge(row) }
    let failed = BackendCloudSecretsAPIStore(sourceId: "api", records: { throw CloudFailure.unavailable }, credentials: credentials)
    await #expect(throws: CloudFailure.unavailable) { _ = try await failed.capture() }
    #expect(try await absent.capture().isEmpty)
    #expect(credentials.reads == 0 && credentials.writes == 0)
  }

  @Test(arguments: [false, true])
  func serverKeyValidationSuspensionCannotCrossEitherRevocation(attachmentRevoked: Bool) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let gate = G10Barrier()
    let credentials = rig.servers(validator: { _, _ in await gate.pause(); return nil })
    let store = BackendCloudSecretsServerStore(sourceId: "servers", store: credentials, serverExists: { _ in true })
    let row = try BackendCloudSecretsRecords.record("servers", "server-one", .server,
      BackendCloudSecretsServerValue(credential: .key(privateKey: "synthetic-key", passphrase: nil)))
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let operation = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) { try await store.merge(row) }
    }
    await gate.entered()
    (attachmentRevoked ? attachment : account).invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await operation.value }
    #expect(!FileManager.default.fileExists(atPath: credentials.file.path))
  }

  @Test func serverImportReadbackSurvivesClosingTheActualOwner() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let credentials = rig.servers(), store = BackendCloudSecretsServerStore(sourceId: "servers", store: credentials, serverExists: { _ in true })
    let row = try BackendCloudSecretsRecords.record("servers", "server-one", .server,
      BackendCloudSecretsServerValue(credential: .password("fixture-password")))
    #expect(try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) { try await store.merge(row) } == .applied)
    credentials.close()
    #expect(try await store.verify(row, outcome: .applied))
    #expect(try await store.merge(row) == .alreadyPresent)
  }

  @Test func serverEndpointCollisionDoesNotAttachCredentialToAnotherHost() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let definitions = BackendServersStore(dataRoot: rig.root, policy: .init(mayRead: true, mayWrite: true), serverAccessEnabled: false)
    try definitions.cloudAddIfAbsent(id: "server-one", name: "Local", address: "local.example.test", port: 22,
      username: "fixture", projectId: nil, lookOnly: false, hostKey: nil)
    let remote = BackendServersStoredServer(id: "server-one", name: "Remote", address: "remote.example.test", username: "fixture", addedAt: 1)
    let credentials = rig.servers(), store = BackendCloudSecretsServerStore(sourceId: "servers", store: credentials, servers: definitions)
    let row = try BackendCloudSecretsRecords.record("servers", "server-one", .server,
      BackendCloudSecretsServerValue(credential: .password("fixture-password"), server: .init(remote)))
    #expect(try await store.merge(row) == .keptBoth)
    #expect(try await store.verify(row, outcome: .keptBoth))
    #expect(!FileManager.default.fileExists(atPath: credentials.file.path))
  }

  @Test func serverVerificationValidatesOriginalEvenForKeptBoth() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let credentials = rig.servers()
    _ = try credentials.save("server-one", credential: .password("local-fixture"))
    let store = BackendCloudSecretsServerStore(sourceId: "servers", store: credentials, serverExists: { _ in true })
    let wrong = CloudSecretRecord(sourceId: "foreign", recordId: "server-one", domain: CloudSecretsDomain.server.rawValue, payload: .init(.object([])))
    await #expect(throws: CloudFailure.invalidRequest) { _ = try await store.verify(wrong, outcome: .keptBoth) }
  }

  @Test func taskAdapterUsesExistingAsyncOwnerAndVerifiesWhatItSaved() async throws {
    let tokens = BackendConnectedTasksMemorySecrets()
    let actual = G10TaskOwner(tokens: tokens)
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: tokens, connectionIds: { ["connection-one"] },
      insertIfAbsent: { try await actual.insert($0, $1) }, names: { ["connection-one": "Fixture connection"] })
    let row = try G10Scratch.taskRow()
    #expect(try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) { try await store.merge(row) } == .applied)
    #expect(try await store.verify(row, outcome: .applied))
    #expect(try await store.merge(row) == .alreadyPresent)
    #expect(try await store.capture().first?.payload.raw["name"].string == "Fixture connection")
    #expect(await actual.commits == 1)
  }

  @Test(arguments: [false, true])
  func taskOwnerFinalCommitRejectsRevocationDuringItsExternalPreparation(attachmentRevoked: Bool) async throws {
    let tokens = BackendConnectedTasksMemorySecrets(), gate = G10Barrier()
    let actual = G10TaskOwner(tokens: tokens, prepare: { await gate.pause() })
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: tokens, connectionIds: { ["connection-one"] }, insertIfAbsent: { try await actual.insert($0, $1) })
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let row = try G10Scratch.taskRow()
    let operation = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) { try await store.merge(row) }
    }
    await gate.entered()
    (attachmentRevoked ? attachment : account).invalidate()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await operation.value }
    #expect(try tokens.read("connection-one") == nil)
    #expect(await actual.commits == 0)
  }

  @Test func taskAdapterRejectsAnAppliedAnswerWithoutOwnerBytes() async throws {
    let tokens = BackendConnectedTasksMemorySecrets()
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: tokens, connectionIds: { ["connection-one"] }, insertIfAbsent: { _, _ in .applied })
    await #expect(throws: CloudFailure.checksumMismatch) { _ = try await store.merge(G10Scratch.taskRow()) }
  }

  @Test func failedTaskNameInventoryIsNotSilentlyComplete() async throws {
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: BackendConnectedTasksMemorySecrets(), connectionIds: { [] },
      insertIfAbsent: { _, _ in .applied }, names: { throw CloudFailure.unavailable })
    await #expect(throws: CloudFailure.unavailable) { _ = try await store.capture() }
  }

  @Test(arguments: [["connection-one", "connection-one"], [""]])
  func incompleteTaskIdentityInventoryIsRefused(ids: [String]) async throws {
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: BackendConnectedTasksMemorySecrets(), connectionIds: { ids }, insertIfAbsent: { _, _ in .applied })
    await #expect(throws: CloudFailure.invalidRequest) { _ = try await store.capture() }
  }

  @Test func taskVerificationRefusesForeignOriginalBeforeTokenRead() async throws {
    let tokens = BackendConnectedTasksMemorySecrets()
    try tokens.write("connection-one", token: "fixture-token")
    let store = BackendCloudSecretsTaskStore(sourceId: "tasks", tokens: tokens, connectionIds: { ["connection-one"] }, insertIfAbsent: { _, _ in .alreadyPresent })
    let wrong = CloudSecretRecord(sourceId: "foreign", recordId: "connection-one", domain: CloudSecretsDomain.taskConnection.rawValue, payload: .init(.object([])))
    await #expect(throws: CloudFailure.invalidRequest) { _ = try await store.verify(wrong, outcome: .keptBoth) }
  }

  @Test func pendingEncryptedWritesUseTheFinalFenceAndReopenIndependently() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let final = G10Counter(), pending = rig.pending()
    let entry = G10Scratch.pendingEntry
    try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
      try await BackendArrivalW3Keys.$ownerMutationCheck.withValue({ final.increment() }) { try await pending.put(entry) }
    }
    let reopened = rig.pending(), rows = try await reopened.entries()
    #expect(rows.count == 1)
    #expect(rows.first?.1 == entry)
    #expect(final.value == 2)
    let id = try #require(rows.first?.0)
    try await reopened.remove(id)
    #expect(try await reopened.entries().isEmpty)
  }

  @Test(arguments: [false, true])
  func pendingEncryptionCannotOutliveAccountOrAttachmentFence(attachmentRevoked: Bool) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let pending = rig.pending()
    _ = try await pending.id(scope: "user", project: nil, name: "fixture")
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let cipher = G10Scratch.cipher(encrypt: { text in (attachmentRevoked ? attachment : account).invalidate(); return Data(text.utf8) })
    let target = BackendCloudSecretsMCPPending(dataRoot: rig.root, cipher: cipher, requireWriter: {})
    await #expect(throws: CancellationError.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) { try await target.put(G10Scratch.pendingEntry) }
    }
    #expect(try await pending.entries().isEmpty)
  }

  @Test(arguments: [false, true])
  func pendingRemovalCannotOutliveEitherFence(attachmentRevoked: Bool) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let pending = rig.pending()
    try await pending.put(G10Scratch.pendingEntry)
    let id = try await pending.id(scope: "user", project: nil, name: "fixture")
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    (attachmentRevoked ? attachment : account).invalidate()
    await #expect(throws: CancellationError.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) { try await pending.remove(id) }
    }
    #expect(try await pending.entries().count == 1)
  }

  @Test func damagedPendingEntryIsFailedInventoryRatherThanAZeroList() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let pending = rig.pending()
    try await pending.put(G10Scratch.pendingEntry)
    let id = try await pending.id(scope: "user", project: nil, name: "fixture")
    let file = rig.root.appendingPathComponent("cloud-mcp-pending").appendingPathComponent(id + ".bin")
    try Data("not a sealed fixture".utf8).write(to: file)
    await #expect(throws: Error.self) { _ = try await pending.entries() }
  }

  @Test func pendingConstructionAndTrueZeroDoNoCredentialOrWriterWork() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let writes = G10Counter(), cipherReads = G10Counter()
    let cipher = BackendBrowserPasswordsCipher(available: { cipherReads.increment(); return true },
      decrypt: { data in cipherReads.increment(); return String(decoding: data, as: UTF8.self) },
      encrypt: { text, _ in cipherReads.increment(); return Data(text.utf8) })
    let pending = BackendCloudSecretsMCPPending(dataRoot: rig.root, cipher: cipher, requireWriter: { writes.increment() })
    #expect(try await pending.entries().isEmpty)
    #expect(writes.value == 0 && cipherReads.value == 0)
  }

  @Test func retainedLogicalKeeperPreservesImportedIdentityThroughActualAPIWriter() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let content = try await G10Scratch.realContent(), account = CloudArrivalWriteLifetime()
    let accountRecord = try G10Scratch.api(), credentials = G10Credentials()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [accountRecord] }, credentials: credentials)
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: rig.root.appendingPathComponent("keeper"),
      gate: { true }, name: { _ in "Fixture API" }, remove: { _ in throw CloudFailure.unavailable },
      serviceClock: { 1_800_000_000_000 }, now: { 1_800_000_000_000 })
    await owner.use(keys: try await content.storeKeys(label: "api", epoch: 1))
    try await owner.arrivalConfigure(deviceId: G10Scratch.device)
    let admission = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    try await owner.arrivalBind(admission, graph: attachment, account: account)
    let original = try G10Scratch.logical(G10Scratch.apiRow(accountRecord), parents: ["30303030-3030-4030-8030-303030303030"])
    #expect(try await owner.arrivalMerge(original) == .applied)
    let rows = try await owner.arrivalCapture(deviceId: G10Scratch.device, epoch: 1, file: original.file)
    #expect(rows.first?.identity == original.identity)
    #expect(rows.first?.record == original.record)
    #expect(credentials.writes == 1)
    await owner.use(keys: nil)
  }

  @Test func foreignKeeperAccountFenceRefusesBeforeActualCredentialMutation() async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let content = try await G10Scratch.realContent(), account = CloudArrivalWriteLifetime()
    let accountRecord = try G10Scratch.api(), credentials = G10Credentials()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [accountRecord] }, credentials: credentials)
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: rig.root.appendingPathComponent("keeper"),
      gate: { true }, name: { _ in "Fixture API" }, remove: { _ in throw CloudFailure.unavailable }, now: { 1_800_000_000_000 })
    await owner.use(keys: try await content.storeKeys(label: "api", epoch: 1))
    try await owner.arrivalConfigure(deviceId: G10Scratch.device)
    try await owner.arrivalBind(CloudArrivalWriteLifetime(), graph: .init(), account: account)
    let original = try G10Scratch.logical(G10Scratch.apiRow(accountRecord))
    await #expect(throws: Error.self) {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) { _ = try await owner.arrivalMerge(original) }
    }
    #expect(credentials.writes == 0)
    await owner.use(keys: nil)
  }

  @Test(arguments: ["generation", "service-time", "original"])
  func retainedAPIKeeperRefusesUnverifiedRemovalReceiptBeforeCredentialMutation(mismatch: String) async throws {
    let rig = try G10Scratch()
    defer { rig.remove() }
    let content = try await G10Scratch.realContent(), account = CloudArrivalWriteLifetime()
    let accountRecord = try G10Scratch.api(), credentials = G10Credentials(), removals = G10Counter()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [accountRecord] }, credentials: credentials)
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: rig.root.appendingPathComponent("keeper"),
      gate: { true }, name: { _ in "Fixture API" }, remove: { _ in removals.increment(); return true }, now: { 100 })
    await owner.use(keys: try await content.storeKeys(label: "api", epoch: 1))
    try await owner.arrivalConfigure(deviceId: G10Scratch.device)
    let original = try G10Scratch.logical(G10Scratch.apiRow(accountRecord))
    _ = try await owner.arrivalMerge(original)
    let package = BackendArrivalW3Keys.Package(value: .logical(original), materials: [])
    var entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    if mismatch == "original" {
      let other = try G10Scratch.logical(G10Scratch.apiRow(accountRecord, key: "different-fixture-credential"))
      let changed = BackendArrivalW3Keys.Package(value: .logical(other), materials: [])
      entry = try BackendArrivalW3Keys.Session.entry(changed, body: CloudWire.canonical(changed))
    }
    let intent = CloudDeleteIntent(place: entry.recordId, scope: .everywhere, by: .person, mac: G10Scratch.device,
      at: 100, group: "80808080-8080-4080-8080-808080808080")
    let selected = entry
    await #expect(throws: Error.self) {
      _ = try await owner.arrivalW8Perform(.removeVerified(selected, intent, ArrivalCounter(mismatch == "generation" ? 99 : 2),
        mismatch == "service-time" ? 0 : 101), lease: .init(account: account, attachment: .init()))
    }
    #expect(removals.value == 0 && credentials.writes == 1)
    #expect(try await store.verify(original.record, outcome: .applied))
    await owner.use(keys: nil)
  }

  @Test(arguments: ["off", "legacy", "free"])
  func gatedLogicalAdapterNeverReachesCredentialOrContentOwner(mode: String) async throws {
    let credentials = G10Credentials(), reads = G10Counter(), content = G10Content()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { reads.increment(); return [] }, credentials: credentials)
    let policy = CloudSecretsPolicy(capabilities: {
      .init(features: mode == "free" ? ["cloud"] : [], storageEntitled: mode == "legacy" ? nil : mode != "free",
        expiresAt: mode == "legacy" ? nil : 1000)
    }, now: { 1 })
    let adapter = G10Scratch.adapter(store: store, content: content, policy: policy)
    await #expect(throws: CloudFailure.gateClosed) { _ = try await adapter.sourceInventory() }
    #expect(reads.value == 0 && credentials.reads == 0 && credentials.writes == 0)
    #expect(content.calls.value == 0)
  }

  @Test func logicalAdapterUnavailableOwnerCannotBecomeCompleteZero() async throws {
    let content = G10Content(), credentials = G10Credentials()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { throw CloudFailure.unavailable }, credentials: credentials)
    let adapter = G10Scratch.adapter(store: store, content: content, policy: G10Scratch.openPolicy)
    await #expect(throws: CloudFailure.unavailable) { _ = try await adapter.sourceInventory() }
    #expect(credentials.reads == 0 && credentials.writes == 0)
    await adapter.seal()
  }

  @Test func sealingAdapterDrainsOnlyItsExactSubscriptionWithoutCredentialReads() async throws {
    let credentials = G10Credentials(), content = G10Content()
    let store = BackendCloudSecretsAPIStore(sourceId: "api", records: { [] }, credentials: credentials)
    let adapter = G10Scratch.adapter(store: store, content: content, policy: G10Scratch.openPolicy)
    let stream = await adapter.changes(after: nil)
    let consumer = Task { () -> Bool in
      do {
        for try await _ in stream { return false }
        return false
      } catch CloudFailure.gateClosed { return true }
      catch { return false }
    }
    await adapter.seal()
    #expect(await consumer.value)
    #expect(await adapter.pendingOperationIds().isEmpty)
    #expect(credentials.reads == 0 && credentials.writes == 0 && content.calls.value == 0)
    // A later adapter is a distinct attachment; stopping the old one cannot finish this stream.
    let replacement = G10Scratch.adapter(store: store, content: content, policy: G10Scratch.openPolicy)
    let later = await replacement.changes(after: nil)
    await adapter.seal()
    let operation = CloudOperation(v: 1, opId: "90909090-9090-4090-8090-909090909090", originDevice: G10Scratch.device,
      domain: CloudSecretsDomain.apiKey.rawValue, entityId: "fixture", revision: "91919191-9191-4191-8191-919191919191",
      parents: [], kind: .put, source: .init(sourceId: "api", recordId: "fixture"), createdAt: 1,
      payload: .init(.object([])), payloadHash: CloudSecretsCrypto.hash(Data("{}".utf8)))
    let snapshot = CloudDomainSnapshot(cut: .init(snapshotId: "92929292-9292-4292-8292-929292929292", at: 1, watermarks: [:]),
      operations: [operation], files: [], coverage: [])
    await replacement.publishChanged(snapshot)
    var iterator = later.makeAsyncIterator()
    #expect(try await iterator.next() == operation)
    await replacement.seal()
    await #expect(throws: CloudFailure.gateClosed) { _ = try await iterator.next() }
  }

  @Test(arguments: ["bin", "list_bin", "restore_bin", "purge_bin"])
  func existingToolDoorRefusesBinBeforeAnySecretOwnerAccess(action: String) async throws {
    let calls = G10Counter()
    let tools = BackendCloudSecretsTools(secrets: G10DeniedSecrets(calls: calls), policy: G10Scratch.openPolicy,
      browser: { _, _ in calls.increment(); throw CloudFailure.unavailable })
    await #expect(throws: CloudFailure.invalidRequest) {
      _ = try await BackendCloudSecretsLeanTool.invoke(tools, arguments: .object([.init("action", .string(action))]))
    }
    #expect(calls.value == 0)
  }

}

private final class G10Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  var value: Int { lock.withLock { count } }
  func increment() { lock.withLock { count += 1 } }
}

private actor G10Barrier {
  private var didEnter = false
  private var observers: [CheckedContinuation<Void, Never>] = []
  private var continuation: CheckedContinuation<Void, Never>?
  func pause() async {
    didEnter = true
    observers.forEach { $0.resume() }
    observers.removeAll()
    await withCheckedContinuation { continuation = $0 }
  }
  func entered() async {
    if didEnter { return }
    await withCheckedContinuation { observers.append($0) }
  }
  func release() { continuation?.resume(); continuation = nil }
}

private final class G10Credentials: BackendCloudSecretsAPICredentials, @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: String] = [:]
  private var readCount = 0, writeCount = 0
  private let dropWrites: Bool
  init(dropWrites: Bool = false) { self.dropWrites = dropWrites }
  var reads: Int { lock.withLock { readCount } }
  var writes: Int { lock.withLock { writeCount } }
  func read(_ record: BackendAPIAccountRecord) throws -> String? { lock.withLock { readCount += 1; return values[record.accountID] } }
  func addAbsent(_ key: String, record: BackendAPIAccountRecord) throws {
    try lock.withLock {
      guard values[record.accountID] == nil else { throw CloudFailure.idReused }
      writeCount += 1
      if !dropWrites { values[record.accountID] = key }
    }
  }
}

private actor G10TaskOwner {
  private let tokens: BackendConnectedTasksMemorySecrets
  private let prepare: @Sendable () async -> Void
  private(set) var commits = 0
  init(tokens: BackendConnectedTasksMemorySecrets, prepare: @escaping @Sendable () async -> Void = {}) { self.tokens = tokens; self.prepare = prepare }
  func insert(_ id: String, _ token: String) async throws -> CloudApplyStatus {
    await prepare()
    return try BackendArrivalW3Keys.withCurrentOwnerMutation {
      if let existing = try tokens.read(id) { return existing == token ? .alreadyPresent : .keptBoth }
      try tokens.write(id, token: token)
      commits += 1
      return .applied
    }
  }
}

private struct G10Scratch: Sendable {
  let root: URL
  var configuration: BackendMcpClientConfiguration { .init(home: root.path, environment: [:]) }
  var projectFile: URL { root.appendingPathComponent(".mcp.json") }
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g10-" + UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func projectDefinitions() throws -> NativeRPCValue { try configuration.cloudDefinitions(scope: "project", project: root.path) }
  func privateConfigurationBytes() throws -> Data? { try BackendAccountFiles.boundedRead(URL(fileURLWithPath: configuration.claudeJSONPath), maximum: 1_048_576) }
  func temporaries() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") } }
  func saveProject(_ servers: [NativeRPCValue.Field]) throws {
    try NativeRPCValue.object([.init("mcpServers", .object(servers)), .init("unrelated", .string("preserved"))]).encodedJSON().write(to: projectFile)
  }
  func savePrivate(scope: String) throws {
    let servers = NativeRPCValue.object([.init("fixture", Self.definition.raw)])
    let body: NativeRPCValue = scope == "user" ? .object([.init("mcpServers", servers)])
      : .object([.init("projects", .object([.init(root.path, .object([.init("mcpServers", servers)]))]))])
    try body.encodedJSON().write(to: URL(fileURLWithPath: configuration.claudeJSONPath))
  }
  func cli(calls: G10Counter) -> BackendCloudSecretsClaudeMCP {
    .init(configuration: configuration, loginPath: { "/synthetic" }, run: { _, _, _, _, _ in calls.increment(); return Self.outcome() })
  }
  static let definition = CloudValue(.object([.init("command", .string("fixture-command")),
    .init("env", .object([.init("API_TOKEN", .string("fixture-credential"))]))]))
  static let pendingEntry = BackendCloudSecretsMCPPending.Entry(kind: .added, scope: "user", project: nil, name: "fixture", definition: definition)
  static func outcome(ok: Bool = true, stdout: String = "", stderr: String = "") -> BackendGitOutcome {
    .init(ok: ok, stdout: stdout, stderr: stderr, missing: false, exitCode: ok ? 0 : 1, timedOut: false)
  }
  static func api(endpoint: String = "https://api.example.test/v1") throws -> BackendAPIAccountRecord {
    try .init(profile: .init(id: "api-key-111111111111111111111111", name: "Fixture", provider: "codex",
      configDir: "/synthetic/api", system: false, color: "--accent", createdAt: 0), appName: "Fixture", kind: .compatible, baseURL: endpoint, model: "fixture")
  }
  static func apiRow(_ record: BackendAPIAccountRecord, key: String = "fixture-api-credential") throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("api", record.accountID, .apiKey, BackendCloudSecretsAPIValue(record: record, key: key))
  }
  static func taskRow() throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("tasks", "connection-one", .taskConnection, BackendCloudSecretsTaskStore.Value(token: "fixture-token", name: "Fixture connection"))
  }
  static let device = "20202020-2020-4020-8020-202020202020"
  static func realContent() async throws -> CloudSecretsContent {
    let local = B3LocalKeys()
    let subject = CloudSubject(issuer: "https://arrival.example.test", sub: "10101010-1010-4010-8010-101010101010")
    let jwk = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    await local.saveVerified(.init(subject: subject, deviceId: device, epoch: 1, version: CloudSequence(1),
      root: Data(repeating: 39, count: 32), recoveryPublicKey: jwk, acknowledged: true, recoveryWords: false))
    return CloudSecretsContent(subject: subject, deviceId: device, local: local, policy: openPolicy)
  }
  static func logical(_ record: CloudSecretRecord, parents: [String] = []) throws -> BackendArrivalW3Keys.Logical {
    .init(record: record, identity: .init(recordId: "40404040-4040-4040-8040-404040404040",
      versionId: "50505050-5050-4050-8050-505050505050", parents: parents, originDeviceId: device, modifiedAt: 147),
      keyEpoch: 1, file: try .init(anchor: .deck, segments: ["keys", "logical", "api"]))
  }
  static let openPolicy = CloudSecretsPolicy(capabilities: { .init(features: ["cloud"], storageEntitled: true, expiresAt: 1000) }, now: { 1 })
  static func adapter(store: BackendCloudSecretsAPIStore, content: G10Content, policy: CloudSecretsPolicy) -> CloudSecretsLogicalAdapter {
    .init(store: store, content: content, policy: policy, deviceId: "20202020-2020-4020-8020-202020202020",
      keepConflicts: { _ in throw CloudFailure.unavailable }, retainIncomingConflict: { _ in throw CloudFailure.unavailable })
  }
  static func cipher(encrypt: @escaping @Sendable (String) -> Data = { Data($0.utf8) }) -> BackendBrowserPasswordsCipher {
    .init(available: { true }, decrypt: { String(decoding: $0, as: UTF8.self) }, encrypt: { text, _ in encrypt(text) })
  }
  func pending() -> BackendCloudSecretsMCPPending { .init(dataRoot: root, cipher: Self.cipher(), requireWriter: {}) }
  func servers(validator: @escaping @Sendable (String, String?) async throws -> String? = { _, _ in nil }) -> BackendServersCredentials {
    .init(dataRoot: root, cipher: Self.cipher(), policy: .init(mayRead: true, mayWrite: true), keyValidator: .init(validate: validator))
  }
}


private final class G10Content: CloudContentPort, Sendable {
  let calls = G10Counter()
  func state(storageClass: CloudStorageClass) async -> CloudContentState {
    calls.increment()
    return .init(available: true, epoch: 1)
  }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose,
    epoch: Int, codec: CloudContentCodec) async throws -> CloudContentEnvelope { calls.increment(); throw CloudFailure.unavailable }
  func open(_ envelope: CloudContentEnvelope) async throws -> Data { calls.increment(); throw CloudFailure.unavailable }
}

private struct G10DeniedSecrets: CloudSecretsPort {
  let calls: G10Counter
  private func deny<T>() throws -> T { calls.increment(); throw CloudFailure.unavailable }
  func status() async throws -> CloudSecretsStatus { try deny() }
  func beginSetup() async throws { let _: Void = try deny() }
  func requestApproval() async throws -> CloudApproval { try deny() }
  func openApproval(id: String) async throws { let _: Void = try deny() }
  func beginRecovery() async throws { let _: Void = try deny() }
  func beginReset() async throws { let _: Void = try deny() }
  func exportLogical(source: String) async throws -> [CloudSecretRecord] { try deny() }
  func importLogical(_ records: [CloudSecretRecord], conflictPolicy: CloudConflictPolicy) async throws -> CloudVerification { try deny() }
  func classify(relativePath: String, sourceId: String) async throws -> CloudSecretClassification { try deny() }
  func protectProjectSettings(projectId: String, rootId: String, bytes: Data) async throws -> CloudSecretRecord { try deny() }
}
