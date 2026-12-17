import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// All roots, ciphers, accounts and hooks below are scratch owners. No provider
/// command, installed helper, Keychain or real account is a test dependency.
final class ArrivalG85Tests: XCTestCase, @unchecked Sendable {
  private struct Fixture: Sendable {
    let root: URL
    let configuration: BackendAccountConfiguration
    let state: NativeStateStore
    let profiles: BackendAccountProfileStore
    let accounts: BackendAccountLaunchAdapter
    let rpc: BackendAccountRPC
    let hooks: BackendSessionHookInstallation
    let hookRPC: BackendSessionHookRPC
    let server: BackendSessionHookServer
    let settings: URL
  }

  private func fixture() async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("ArrivalG85-" + UUID().uuidString, isDirectory: true)
    let data = root.appendingPathComponent("data", isDirectory: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let configuration = try BackendAccountConfiguration(dataDirectory: data, homeDirectory: home,
      appName: "Arrival G85 scratch", appID: "arrivalg85",
      helperExecutable: root.appendingPathComponent("never-executed"),
      inheritedEnvironment: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
    let state = try NativeStateStore(file: data.appendingPathComponent("state.json"), ownership: .exclusive)
    let profiles = try BackendAccountProfileStore(configuration: configuration, stateStore: state)
    let vault = try BackendAccountVault(configuration: configuration, stateStore: state, vaultCipher: ArrivalG85Cipher())
    let broker = BackendAccountBroker.vaultOff(configuration: configuration, profiles: profiles, vault: vault)
    let codex = BackendAccountCodexLease.wired(vault: vault, profiles: profiles)
    let accounts = try BackendAccountLaunchAdapter(configuration: configuration, profiles: profiles,
      vault: vault, broker: broker, codex: codex)
    let rpc = BackendAccountRPC(accounts: accounts, configuration: configuration, authorizeMutation: { _ in })
    let server = try BackendSessionHookServer(configuration: configuration, sessionEnvironment: "ARRIVAL_G85_SESSION",
      coordinator: .observerOnlyForTesting(), additionalContext: { _ in nil })
    let settings = home.appendingPathComponent(".claude/settings.json")
    let hooks = try BackendSessionHookInstallation(configuration: configuration, endpoint: server.endpoint,
      providerSettingsFiles: ["claude": settings, "codex": home.appendingPathComponent(".codex/hooks.json"),
        "gemini": home.appendingPathComponent(".gemini/settings.json")],
      offerFile: data.appendingPathComponent("hook/offer.json"), authorizeMutation: { _ in })
    let hookRPC = BackendSessionHookRPC(installation: hooks, server: server)
    addTeardownBlock {
      server.stop()
      _ = await accounts.shutdown()
      await state.close()
    }
    return .init(root: root, configuration: configuration, state: state, profiles: profiles,
      accounts: accounts, rpc: rpc, hooks: hooks, hookRPC: hookRPC, server: server, settings: settings)
  }

  private func context(request: UUID = UUID(), owner: String = "g85-original") -> NativeRPCContext {
    .init(caller: .nativeApp, ownerID: owner, requestID: request,
      origin: URL(string: "https://arrival.test"), capabilities: ["profiles", "hooks"])
  }

  private func profile(_ fixture: Fixture) async throws -> BackendAccountProfile {
    try await fixture.profiles.create(name: "Original", provider: "claude",
      configDir: fixture.root.appendingPathComponent("account").path, vaultManaged: false)
  }

  private func partialHooks(_ fixture: Fixture) async throws -> Data {
    _ = try await fixture.hookRPC.invoke("hooks:install", args: [.string("claude")], context: context())
    let installed = try NativeRPCValue.parseJSON(Data(contentsOf: fixture.settings))
    var groups = try XCTUnwrap(installed["hooks"]["Stop"].elements)
    let group = try XCTUnwrap(groups.first)
    var entries = try XCTUnwrap(group["hooks"].elements)
    let entry = try XCTUnwrap(entries.first)
    let command = try XCTUnwrap(entry["command"].string)
    let stale = command.replacingOccurrences(of: fixture.server.endpoint.configPath,
      with: fixture.root.appendingPathComponent("earlier/hook-endpoint.conf").path)
    entries[0] = entry.setting("command", .string(stale))
    groups[0] = group.setting("hooks", .array(entries))
    let partial = installed.setting("hooks", installed["hooks"].setting("Stop", .array(groups)))
    let bytes = try partial.encodedJSON()
    try BackendAccountFiles.writeAtomic(bytes, to: fixture.settings)
    return bytes
  }

  private func call(_ context: NativeRPCContext, account: CloudArrivalWriteLifetime = .init(),
    attachment: CloudArrivalWriteLifetime = .init(),
    commit: BackendArrivalAccountCall.Commit? = { try $0() }) -> BackendArrivalAccountCall {
    // A synthetic final caller supplier tests the adapter, not production
    // grant issuance. Production constructors accept only S13/G35 or G56.
    BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      .init(context: context, finalCommit: commit)
    }
  }

  private func refused(_ operation: () async throws -> Void,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("An unavailable or revoked owner must refuse before its commit", file: file, line: line) }
    catch { }
  }

  func testAccountRPCEntersFinalCapabilityAtActualProfileWriteAfterAwait() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let pause = ArrivalG85Pause(), trace = ArrivalG85Trace()
    let call = call(context, commit: { write in trace.append("host-final"); try write() })
    let task = Task {
      try await call.call {
        await pause.suspend()
        return try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Arrived")], context: context)
      }
    }
    await pause.entered()
    XCTAssertEqual(trace.values, [])
    let before = try await fixture.profiles.find(original.id)
    XCTAssertEqual(before?.name, "Original")
    await pause.resume()
    let result = try await task.value
    XCTAssertEqual(result["name"].string, "Arrived")
    XCTAssertEqual(trace.values, ["host-final"])
    let disk = try Data(contentsOf: fixture.configuration.dataDirectory.appendingPathComponent("profiles.json"))
    XCTAssertEqual(try NativeRPCValue.parseJSON(disk)["profiles"].elements?.first?["name"].string, "Arrived")
  }

  func testAccountRevokedWhileCallerAwaitsPreventsMetadataWrite() async throws {
    try await revokedProfileWrite(accountRevoked: true)
  }

  func testAttachmentRevokedWhileCallerAwaitsPreventsMetadataWrite() async throws {
    try await revokedProfileWrite(accountRevoked: false)
  }

  private func revokedProfileWrite(accountRevoked: Bool) async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), pause = ArrivalG85Pause()
    let call = call(context, account: account, attachment: attachment)
    let before = try Data(contentsOf: fixture.configuration.dataDirectory.appendingPathComponent("profiles.json"))
    let task = Task {
      try await call.call {
        await pause.suspend()
        return try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Forbidden")], context: context)
      }
    }
    await pause.entered()
    if accountRevoked { account.invalidate() } else { attachment.invalidate() }
    await pause.resume()
    await refused { _ = try await task.value }
    XCTAssertEqual(try Data(contentsOf: fixture.configuration.dataDirectory.appendingPathComponent("profiles.json")), before)
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testCapturedCallCannotBeReboundToAnotherRPCField() throws {
    let original = context(), call = call(original)
    let wrong = [
      NativeRPCContext(caller: .page, ownerID: original.ownerID, requestID: original.requestID, origin: original.origin, capabilities: original.capabilities),
      NativeRPCContext(caller: original.caller, ownerID: "other", requestID: original.requestID, origin: original.origin, capabilities: original.capabilities),
      context(),
      NativeRPCContext(caller: original.caller, ownerID: original.ownerID, requestID: original.requestID, origin: nil, capabilities: original.capabilities),
      NativeRPCContext(caller: original.caller, ownerID: original.ownerID, requestID: original.requestID, origin: original.origin, capabilities: [])
    ]
    // Five expanded cases: caller, owner, request, origin and capabilities.
    for context in wrong { XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Wrong RPC reached a writer") }) }
  }

  func testDifferentLiveAccountCannotReplaceCapturedAccount() throws {
    let context = context(), call = call(context)
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
      XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Cross-account commit") })
    }
  }

  func testDifferentAttachmentOnSameAccountCannotReplaceCapturedAttachment() throws {
    let context = context(), account = CloudArrivalWriteLifetime(), call = call(context, account: account)
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: .init())) {
      XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Cross-attachment commit") })
    }
  }

  func testChangedProfileOriginalRefusesInsideActualOwnerCommit() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context)
    _ = try await fixture.profiles.rename(id: original.id, name: "New local original")
    await refused {
      _ = try await fixture.profiles.arrivalCommit(call, context: context) { owner in
        guard try owner.find(original.id) == original else { throw CloudFailure.versionChanged }
        return try owner.rename(id: original.id, name: "Stale import")
      }
    }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after?.name, "New local original")
  }

  func testClosedOwnerDoesNotUseRetainedCapabilityAsItsWriterLease() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context)
    await fixture.profiles.close()
    await refused {
      _ = try await fixture.profiles.arrivalCommit(call, context: context) { try $0.rename(id: original.id, name: "Forbidden") }
    }
  }

  func testMissingFinalProviderDoesNotReturnSuccessfulMutation() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context, commit: { _ in throw CloudFailure.unavailable })
    await refused {
      _ = try await call.call {
        try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Forbidden")], context: context)
      }
    }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testProviderMustActuallyInvokeFinalCommitNotEchoSuccess() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context, commit: { _ in })
    await refused {
      _ = try await call.call {
        try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Not written")], context: context)
      }
    }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testArrivalCreateRefusesBeforeFolderAndVaultSideEffects() async throws {
    let fixture = try await fixture(), context = context()
    let call = call(context)
    let before = try FileManager.default.contentsOfDirectory(atPath: fixture.configuration.dataDirectory.path).sorted()
    await refused {
      _ = try await call.call {
        try await fixture.rpc.invoke("profiles:create", args: [.string("Unsupported async creation")], context: context)
      }
    }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.configuration.dataDirectory.path).sorted(), before)
  }

  func testOrdinaryAccountCreateRenameDefaultAndDeleteKeepOriginalBranches() async throws {
    let fixture = try await fixture(), context = context()
    let created = try await fixture.rpc.invoke("profiles:create", args: [.string("Ordinary")], context: context)
    let id = try XCTUnwrap(created["id"].string)
    _ = try await fixture.rpc.invoke("profiles:rename", args: [.string(id), .string("Renamed")], context: context)
    let defaults = try await fixture.rpc.invoke("profiles:set-default", args: [.string(id)], context: context)
    XCTAssertEqual(defaults["defaultProfileId"].string, id)
    let deleted = try await fixture.rpc.invoke("profiles:delete", args: [.string(id)], context: context)
    XCTAssertEqual(deleted["removed"].bool, true)
    let absent = try await fixture.profiles.find(id)
    XCTAssertNil(absent)
  }

  func testHookRPCUsesExactFileOwnerAndFinalCapabilityAfterAwait() async throws {
    let fixture = try await fixture(), context = context(), trace = ArrivalG85Trace(), pause = ArrivalG85Pause()
    let original = try await partialHooks(fixture)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString,
      lifetime: .init(), check: {})
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
      BackendArrivalAccountCall(context: context, finalCommit: { write in trace.append("host-final"); try write() })
    }
    let task = Task {
      try await call.call {
        try await BackendArrivalAISettings.$fileMutation.withValue({ file, expected, write in
          guard file == fixture.settings, expected == original else { throw CloudFailure.versionChanged }
          trace.append("file-owner")
          try write()
        }) {
          await pause.suspend()
          try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context)
        }
      }
    }
    await pause.entered()
    XCTAssertEqual(try Data(contentsOf: fixture.settings), original)
    await pause.resume()
    try await task.value
    XCTAssertEqual(trace.values, ["file-owner", "host-final"])
    let bytes = try Data(contentsOf: fixture.settings)
    XCTAssertTrue(String(decoding: bytes, as: UTF8.self).contains(fixture.server.endpoint.configPath))
  }

  func testStoppedHookAttachmentRefusesFinalFileWrite() async throws {
    let fixture = try await fixture(), context = context(), pause = ArrivalG85Pause()
    let original = try await partialHooks(fixture)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) { BackendArrivalAccountCall(context: context, finalCommit: { try $0() }) }
    let task = Task {
      try await call.call {
        try await BackendArrivalAISettings.$fileMutation.withValue({ _, _, write in try write() }) {
          await pause.suspend()
          try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context)
        }
      }
    }
    await pause.entered()
    ai.stop()
    await pause.resume()
    await refused { _ = try await task.value }
    XCTAssertEqual(try Data(contentsOf: fixture.settings), original)
  }

  func testHookMissingExactFileOwnerRefusesBeforeWrite() async throws {
    let fixture = try await fixture(), context = context()
    let original = try await partialHooks(fixture)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) { BackendArrivalAccountCall(context: context, finalCommit: { try $0() }) }
    await refused {
      try await call.call { try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context) }
    }
    XCTAssertEqual(try Data(contentsOf: fixture.settings), original)
  }

  func testHookWrongExpectedBytesRefusesBeforeWrite() async throws {
    let fixture = try await fixture(), context = context()
    let original = try await partialHooks(fixture)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) { BackendArrivalAccountCall(context: context, finalCommit: { try $0() }) }
    await refused {
      _ = try await call.call {
        try await BackendArrivalAISettings.$fileMutation.withValue({ _, expected, write in
          guard expected == Data("different original".utf8) else { throw CloudFailure.versionChanged }
          try write()
        }) { try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context) }
      }
    }
    XCTAssertEqual(try Data(contentsOf: fixture.settings), original)
  }

  func testOrdinaryHookInstallAndRemovePreserveForeignSettings() async throws {
    let fixture = try await fixture(), context = context()
    try BackendAccountFiles.writeAtomic(Data("{\"foreign\":\"keep\"}\n".utf8), to: fixture.settings)
    let installed = try await fixture.hookRPC.invoke("hooks:install", args: [.string("claude")], context: context)
    XCTAssertEqual(installed["ok"].bool, true)
    _ = try await fixture.hookRPC.invoke("hooks:remove", args: [.string("claude")], context: context)
    let value = try NativeRPCValue.parseJSON(Data(contentsOf: fixture.settings))
    XCTAssertEqual(value["foreign"].string, "keep")
  }

  func testArrivalSyncDoesNotWidenToEveryDefaultProfile() async throws {
    let fixture = try await fixture(), context = context()
    let call = call(context)
    await refused { _ = try await call.call { try await fixture.hookRPC.invoke("hooks:sync", args: [], context: context) } }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.settings.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.configuration.homeDirectory.appendingPathComponent(".codex/config.toml").path))
  }

  func testCombinedKeyAndHookAccountMismatchRefusesBeforeOwnerWrite() throws {
    let context = context(), keys = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    let ai = BackendArrivalW4AI.Authority(subject: "other-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      try BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
        let call = BackendArrivalAccountCall(context: context)
        XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Mismatched accounts wrote") })
      }
    }
  }

  func testCombinedKeyAndHookAuthorityUsesSameAccountAtCommit() throws {
    let context = context(), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let keys = BackendArrivalW3Keys.MutationAuthority(account: account, attachment: attachment)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: account, check: {})
    try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      try BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
        let call = BackendArrivalAccountCall(context: context, finalCommit: { try $0() })
        XCTAssertEqual(try call.withCommit(context: context) { 17 }, 17)
        attachment.invalidate()
        XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Stopped key attachment wrote") })
      }
    }
  }

  func testEmptyCapabilityCannotAuthorizeWriter() throws {
    let context = context(), call = BackendArrivalAccountCall(context: context)
    XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("No real lifetime") })
  }

  func testLifetimesAloneCannotReplaceFinalCallerGrant() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context, commit: nil)
    await refused {
      _ = try await call.call {
        try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("No grant")], context: context)
      }
    }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testPlainCompoundDeleteCannotUseSyntheticFinalCallbackAsHostCapability() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let call = call(context)
    let before = try Data(contentsOf: fixture.configuration.dataDirectory.appendingPathComponent("profiles.json"))
    await refused {
      _ = try await call.call { try await fixture.accounts.deleteProfile(id: original.id, deleteFiles: true) }
    }
    XCTAssertEqual(try Data(contentsOf: fixture.configuration.dataDirectory.appendingPathComponent("profiles.json")), before)
    XCTAssertTrue(FileManager.default.fileExists(atPath: original.configDir))
  }

  func testCloudCallerKeepsOriginalRPCInsteadOfMintingLocalPerson() async throws {
    let context = context(), call = call(context), trace = ArrivalG85Trace()
    let actual = try await call.call {
      try BackendArrivalAccountCall.callerContext {
        trace.append("minted-local-context")
        return self.context(owner: "wrong-person")
      }
    }
    XCTAssertEqual(actual.requestID, context.requestID)
    XCTAssertEqual(actual.ownerID, context.ownerID)
    XCTAssertEqual(actual.capabilities, context.capabilities)
    XCTAssertEqual(trace.values, [])
  }

  func testArrivalWithoutOriginalRPCCannotFallBackToLocalPerson() throws {
    let trace = ArrivalG85Trace()
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: .init(), attachment: .init())) {
      XCTAssertThrowsError(try BackendArrivalAccountCall.callerContext {
        trace.append("minted-local-context")
        return self.context()
      })
    }
    XCTAssertEqual(trace.values, [])
  }

  func testOrdinaryCloudCallerStillUsesExistingLocalContext() throws {
    let context = context(), trace = ArrivalG85Trace()
    let actual = try BackendArrivalAccountCall.callerContext { trace.append("ordinary"); return context }
    XCTAssertEqual(actual.requestID, context.requestID)
    XCTAssertEqual(trace.values, ["ordinary"])
  }

  func testScopeFromAnotherOriginalCallCannotAuthorizeMutation() throws {
    let context = context(), keys = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    let scope = BackendArrivalB10Scope(subject: "scratch-account", revision: "original-grant",
      rpc: self.context(), projects: nil, folders: nil, providers: nil)
    try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      let call = BackendArrivalAccountCall(context: context, scope: scope)
      XCTAssertThrowsError(try call.withCommit(context: context) { XCTFail("Wrong original caller scope") })
    }
  }

  func testTypedHookAlignmentAwaitsTheActualDestinationOwner() async throws {
    let fixture = try await fixture(), context = context(), trace = ArrivalG85Trace()
    _ = try await partialHooks(fixture)
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) { BackendArrivalAccountCall(context: context, finalCommit: { try $0() }) }
    try await call.call {
      try await BackendArrivalAISettings.$fileMutation.withValue({ file, expected, write in
        guard file == fixture.settings, try Data(contentsOf: file) == expected else { throw CloudFailure.versionChanged }
        trace.append("exact-owner")
        try write()
      }) {
        try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context)
        trace.append("alignment-drained")
      }
    }
    XCTAssertEqual(trace.values, ["exact-owner", "alignment-drained"])
    let status = await fixture.hooks.status("claude")
    XCTAssertTrue(status.missingEvents.isEmpty)
    XCTAssertTrue(status.staleEvents.isEmpty)
  }

  func testCallerCancellationAfterAwaitPreventsActualOwnerWrite() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context(), pause = ArrivalG85Pause()
    let call = call(context)
    let task = Task {
      try await call.call {
        await pause.suspend()
        return try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Cancelled")], context: context)
      }
    }
    await pause.entered()
    task.cancel()
    await pause.resume()
    await refused { _ = try await task.value }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testAccountRevocationPreventsActualVaultRemovalAfterAwait() async throws {
    try await revokedVaultWrite(accountRevoked: true)
  }

  func testAttachmentRevocationPreventsActualVaultRemovalAfterAwait() async throws {
    try await revokedVaultWrite(accountRevoked: false)
  }

  private func revokedVaultWrite(accountRevoked: Bool) async throws {
    let fixture = try await fixture(), context = context(), pause = ArrivalG85Pause()
    let vault = await fixture.accounts.vault
    _ = try await vault.put(accountID: "scratch-login", provider: "claude", slot: "file:auth.json",
      value: "synthetic-only", source: "scratch")
    let file = vault.file, before = try Data(contentsOf: vault.file)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let call = call(context, account: account, attachment: attachment)
    let task = Task {
      try await call.call {
        await pause.suspend()
        try await vault.arrivalCommit(call, context: context) { try $0.forget(accountID: "scratch-login") }
      }
    }
    await pause.entered()
    if accountRevoked { account.invalidate() } else { attachment.invalidate() }
    await pause.resume()
    await refused { try await task.value }
    XCTAssertEqual(try Data(contentsOf: file), before)
    let summary = await vault.summary("scratch-login")
    XCTAssertNotNil(summary)
  }

  func testActualVaultWriterUsesFinalCapabilityAndReadsBackRemoval() async throws {
    let fixture = try await fixture(), context = context(), trace = ArrivalG85Trace()
    let vault = await fixture.accounts.vault
    _ = try await vault.put(accountID: "scratch-login", provider: "claude", slot: "file:auth.json",
      value: "synthetic-only", source: "scratch")
    let call = call(context, commit: { write in trace.append("host-final"); try write() })
    try await call.call {
      try await vault.arrivalCommit(call, context: context) { try $0.forget(accountID: "scratch-login") }
    }
    XCTAssertEqual(trace.values, ["host-final"])
    let summary = await vault.summary("scratch-login")
    XCTAssertNil(summary)
    let encoded = try String(contentsOf: vault.file, encoding: .utf8)
    let decoded = try XCTUnwrap(Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)))
    XCTAssertFalse(String(decoding: decoded, as: UTF8.self).contains("scratch-login"))
  }

  func testNoNewChannelReachesBin() async throws {
    let fixture = try await fixture(), context = context()
    for channel in ["bin:list", "bin:restore", "bin:purge"] {
      await refused { _ = try await fixture.rpc.invoke(channel, args: [], context: context) }
      await refused { _ = try await fixture.hookRPC.invoke(channel, args: [], context: context) }
    }
  }

  #if TD_HOST_ACCOUNT_BRIDGE
  func testAbsentHostedAuthorityRefusesBeforeInvokingLegacyFrontend() async throws {
    let context = context(), call = call(context), trace = ArrivalG85Trace()
    await refused {
      _ = try await call.call {
        try await BackendHOSTAppAccountSignIn.accountCall(context: context, authority: nil) {
          trace.append("legacy transport")
          return NativeRPCValue.null
        }
      }
    }
    XCTAssertEqual(trace.values, [])
  }

  func testOrdinaryLegacyFrontendNeedsNoArrivalCapability() async throws {
    let context = context(), trace = ArrivalG85Trace()
    let answer = try await BackendHOSTAppAccountSignIn.accountCall(context: context, authority: nil) {
      trace.append("ordinary")
      return NativeRPCValue.array([])
    }
    XCTAssertEqual(answer.elements?.count, 0)
    XCTAssertEqual(trace.values, ["ordinary"])
  }

  func testHostedFailureIsNotReportedAsCompleteEmptyInventory() async throws {
    let context = context()
    await refused {
      let _: NativeRPCValue = try await BackendHOSTAppAccountSignIn.accountCall(context: context, authority: nil) {
        throw CloudFailure.unavailable
      }
    }
  }

  func testActualHostAuthorityReachesProfileActorFinalCommit() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let attachment = ArrivalG85Attachment()
    let authority = BackendHOSTAccountControlAuthority(hostInstance: UUID(), currentAttachment: { attachment.current },
      authorizeRPC: { _, _, _ in }, authorizeMetadata: { _ in }, authorizeMutation: { _ in })
    defer { authority.close() }
    let keys = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    try await BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      let args: [NativeRPCValue] = [.string(original.id), .string("Host authorized")]
      let request = try authority.begin(channel: "profiles:rename", arguments: args, context: context)
      defer { authority.complete(request.nonce) }
      _ = try await authority.authorize(request: request, cancellation: .init())
      let call = BackendArrivalAccountCall(context: context, hostAuthority: authority)
      let result = try await call.call { try await fixture.rpc.invoke("profiles:rename", args: args, context: context) }
      XCTAssertEqual(result["name"].string, "Host authorized")
    }
  }

  func testChangedHostAttachmentWhileAwaitingPreventsProfileFinalWrite() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let attachment = ArrivalG85Attachment(), pause = ArrivalG85Pause()
    let authority = BackendHOSTAccountControlAuthority(hostInstance: UUID(), currentAttachment: { attachment.current },
      authorizeRPC: { _, _, _ in }, authorizeMetadata: { _ in }, authorizeMutation: { _ in })
    defer { authority.close() }
    let keys = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    let request = try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      try authority.begin(channel: "profiles:rename", arguments: [.string(original.id), .string("Forbidden")], context: context)
    }
    defer { authority.complete(request.nonce) }
    _ = try await authority.authorize(request: request, cancellation: .init())
    let call = BackendArrivalW3Keys.$mutationAuthority.withValue(keys) { BackendArrivalAccountCall(context: context, hostAuthority: authority) }
    let task = Task {
      try await call.call {
        await pause.suspend()
        return try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Forbidden")], context: context)
      }
    }
    await pause.entered()
    attachment.replace()
    await pause.resume()
    await refused { _ = try await task.value }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testCompletedHostReceiptCannotAuthorizeAnotherProfileWrite() async throws {
    let fixture = try await fixture(), original = try await profile(fixture), context = context()
    let attachment = ArrivalG85Attachment()
    let authority = BackendHOSTAccountControlAuthority(hostInstance: UUID(), currentAttachment: { attachment.current },
      authorizeRPC: { _, _, _ in }, authorizeMetadata: { _ in }, authorizeMutation: { _ in })
    defer { authority.close() }
    let keys = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    let request = try BackendArrivalW3Keys.$mutationAuthority.withValue(keys) {
      try authority.begin(channel: "profiles:rename", arguments: [.string(original.id), .string("Forbidden")], context: context)
    }
    _ = try await authority.authorize(request: request, cancellation: .init())
    let call = BackendArrivalW3Keys.$mutationAuthority.withValue(keys) { BackendArrivalAccountCall(context: context, hostAuthority: authority) }
    authority.complete(request.nonce)
    await refused {
      _ = try await call.call {
        try await fixture.rpc.invoke("profiles:rename", args: [.string(original.id), .string("Forbidden")], context: context)
      }
    }
    let after = try await fixture.profiles.find(original.id)
    XCTAssertEqual(after, original)
  }

  func testHostAttachmentChangedAtHookFileCommitPreventsActualHookWrite() async throws {
    let fixture = try await fixture(), context = context(), attachment = ArrivalG85Attachment()
    let original = try await partialHooks(fixture)
    let authority = BackendHOSTAccountControlAuthority(hostInstance: UUID(), currentAttachment: { attachment.current },
      authorizeRPC: { _, _, _ in }, authorizeMetadata: { _ in }, authorizeMutation: { _ in })
    defer { authority.close() }
    let ai = BackendArrivalW4AI.Authority(subject: "scratch-account", deviceId: UUID().uuidString, lifetime: .init(), check: {})
    let request = try BackendArrivalW4AI.$mutationAuthority.withValue(ai) {
      try authority.begin(channel: "hooks:sync", arguments: [], context: context)
    }
    defer { authority.complete(request.nonce) }
    _ = try await authority.authorize(request: request, cancellation: .init())
    let call = BackendArrivalW4AI.$mutationAuthority.withValue(ai) { BackendArrivalAccountCall(context: context, hostAuthority: authority) }
    await refused {
      _ = try await call.call {
        try await BackendArrivalAISettings.$fileMutation.withValue({ file, expected, write in
          guard file == fixture.settings, expected == original else { throw CloudFailure.versionChanged }
          // The RPC was accepted. Replacement happens at the real destination
          // callback, before G56 enters the actual synchronous write.
          attachment.replace()
          try write()
        }) { try await fixture.hookRPC.arrivalAlign(provider: "claude", profileId: "system", authority: ai, context: context) }
      }
    }
    XCTAssertEqual(try Data(contentsOf: fixture.settings), original)
  }
  #endif
}

private struct ArrivalG85Cipher: BackendAccountVaultCipher {
  func available() -> Bool { true }
  func prepareForWrites(existingVault: Bool) throws { }
  func decrypt(_ blob: Data) throws -> String { String(decoding: blob, as: UTF8.self) }
  func encrypt(_ text: String, existingVault: Bool) throws -> Data { Data(text.utf8) }
}

private final class ArrivalG85Trace: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: [String] = []
  func append(_ value: String) { lock.withLock { stored.append(value) } }
  var values: [String] { lock.withLock { stored } }
}

private final class ArrivalG85Attachment: @unchecked Sendable {
  private let lock = NSLock()
  private var value = UUID()
  var current: UUID? { lock.withLock { value } }
  func replace() { lock.withLock { value = UUID() } }
}

private actor ArrivalG85Pause {
  private var started = false
  private var arrival: [CheckedContinuation<Void, Never>] = []
  private var release: CheckedContinuation<Void, Never>?
  func entered() async {
    if started { return }
    await withCheckedContinuation { arrival.append($0) }
  }
  func suspend() async {
    await withCheckedContinuation { continuation in
      release = continuation
      started = true
      for observer in arrival { observer.resume() }
      arrival.removeAll()
    }
  }
  func resume() { release?.resume(); release = nil }
}
