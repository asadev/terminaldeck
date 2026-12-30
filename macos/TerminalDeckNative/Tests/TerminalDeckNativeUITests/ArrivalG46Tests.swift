import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

// These are adapter and scratch-writer tests. They do not stand for the
// unbound host/profile commit callbacks or for a running native host.
final class ArrivalG46Tests: XCTestCase {
  func testOriginalAuthorityCreatesScratchFolderAndProfileMetadata() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    try await f.approve(request)
    let folder = f.root.appendingPathComponent("created")
    let file = folder.appendingPathComponent("profile.json")
    try f.authority.arrivalWithCommit(context: request.context) {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      try BackendAccountFiles.writeAtomic(Data("original-profile".utf8), to: file)
    }
    XCTAssertEqual(try Data(contentsOf: file), Data("original-profile".utf8))
  }

  func testOriginalAuthorityRenamesScratchMetadataAtSynchronousCommit() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let file = f.root.appendingPathComponent("profile")
    try BackendAccountFiles.writeAtomic(Data("before".utf8), to: file)
    let request = try f.begin("profiles:rename", expected: {
      guard try Data(contentsOf: file) == Data("before".utf8) else { throw CloudFailure.versionChanged }
    })
    try await f.approve(request)
    try f.authority.arrivalWithCommit(context: request.context) {
      try BackendAccountFiles.writeAtomic(Data("after".utf8), to: file)
    }
    XCTAssertEqual(try Data(contentsOf: file), Data("after".utf8))
  }

  func testOriginalAuthorityRemovesOnlyComparedScratchMetadata() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let file = f.root.appendingPathComponent("profile")
    try BackendAccountFiles.writeAtomic(Data("before".utf8), to: file)
    let request = try f.begin("profiles:delete", expected: {
      guard try Data(contentsOf: file) == Data("before".utf8) else { throw CloudFailure.versionChanged }
    })
    try await f.approve(request)
    try f.authority.arrivalWithCommit(context: request.context) { try FileManager.default.removeItem(at: file) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testCopiedContextWithoutPendingOriginalCannotCommit() throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: .init(f.context)) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testPendingUnapprovedOriginalCannotCommit() throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testApprovedReadCannotBecomeMutation() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:list")
    try await f.approve(request)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testApprovedLegacyRequestReportsMissingPairedAuthority() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.authority.begin(channel: "profiles:create", arguments: [], context: f.context)
    try await f.approve(request)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() }) {
      XCTAssertEqual($0 as? BackendHOSTAccountArrivalFailure, .pairedAuthorityUnavailable)
    }
    XCTAssertEqual(f.state.writes, 0)
  }

  func testAccountCancellationAfterRPCRejectsAtFinalWrite() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    try await f.approve(request)
    f.account.invalidate()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testAttachmentCancellationAfterRPCRejectsAtFinalWrite() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:rename")
    try await f.approve(request)
    f.attachment.invalidate()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testReplacedAttachmentRejectsRetainedOperation() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:delete")
    try await f.approve(request)
    f.state.replaceAttachment()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testReplacedHostRejectsRetainedOperation() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:rename")
    try await f.approve(request)
    f.state.replaceHost()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testOriginalRPCCancellationRejectsFinalWrite() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    let cancellation = BackendMCPCancellation()
    try await f.approve(request, cancellation: cancellation)
    cancellation.cancel()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testCompletedRequestCannotCommitOrReauthorize() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    try await f.approve(request)
    f.authority.complete(request.nonce)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    do { try await f.approve(request); XCTFail("A completed receipt was reused") } catch {}
    XCTAssertEqual(f.state.writes, 0)
  }

  func testCloseRetiresEveryPendingRequestWithoutTouchingReplacementAuthority() async throws {
    let f = try G46AuthorityFixture()
    let replacement = try G46AuthorityFixture()
    defer { f.cleanup(); replacement.cleanup() }
    let old = try f.begin("profiles:create")
    let next = try replacement.begin("profiles:create")
    try await f.approve(old)
    try await replacement.approve(next)
    f.authority.close()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: old.context) { f.state.wrote() })
    try replacement.authority.arrivalWithCommit(context: next.context) { replacement.state.wrote() }
    XCTAssertEqual(f.state.writes, 0)
    XCTAssertEqual(replacement.state.writes, 1)
  }

  func testChangedOriginalComparedInsideFinalCommitPreservesWinner() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let file = f.root.appendingPathComponent("original")
    try BackendAccountFiles.writeAtomic(Data("original".utf8), to: file)
    let request = try f.begin("profiles:rename", expected: {
      guard try Data(contentsOf: file) == Data("original".utf8) else { throw CloudFailure.versionChanged }
    })
    try await f.approve(request)
    try BackendAccountFiles.writeAtomic(Data("winner".utf8), to: file)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) {
      try BackendAccountFiles.writeAtomic(Data("loser".utf8), to: file)
    })
    XCTAssertEqual(try Data(contentsOf: file), Data("winner".utf8))
  }

  func testExpectedOwnerCheckSurvivesSuspensionAndTaskLocalExit() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let expected = G46AuthorityState()
    let request = try f.begin("profiles:rename", expected: { try expected.requireCurrent() })
    try await f.approve(request)
    await Task.yield()
    expected.revoke()
    XCTAssertNil(BackendArrivalW3Keys.mutationAuthority)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testAdditionalOwnerFenceSurvivesTaskLocalExit() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let extra = CloudArrivalWriteLifetime()
    let request = try BackendArrivalW3Keys.$additionalOwnerFences.withValue([extra]) { try f.begin("profiles:rename") }
    try await f.approve(request)
    extra.invalidate()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testHookAuthorityStopsAtFinalCommitWithoutHookFileIO() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let hooks = BackendArrivalW4AI.Authority(subject: "synthetic", deviceId: "scratch", lifetime: f.account, check: {})
    let request = try BackendArrivalW4AI.$mutationAuthority.withValue(hooks) { try f.begin("hooks:sync") }
    try await f.approve(request)
    hooks.stop()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testCombinedHookAndKeyAccountsMustMatch() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let hooks = BackendArrivalW4AI.Authority(subject: "other", deviceId: "scratch", lifetime: CloudArrivalWriteLifetime(), check: {})
    let request = try BackendArrivalW4AI.$mutationAuthority.withValue(hooks) { try f.begin("hooks:sync") }
    try await f.approve(request)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testFinalCallerRevocationUsesOriginalContext() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:rename")
    try await f.approve(request)
    f.state.revoke()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testDifferentRequestIDCannotBorrowApprovedOriginal() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    try await f.approve(request)
    let other = NativeRPCContext(caller: f.context.caller, ownerID: f.context.ownerID, capabilities: f.context.capabilities)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: .init(other)) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testTransportedContextCannotAddCapabilities() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    try await f.approve(request)
    let elevated = NativeRPCContext(caller: f.context.caller, ownerID: f.context.ownerID, requestID: f.context.requestID,
      origin: f.context.origin, capabilities: f.context.capabilities.union(["extra"]))
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: .init(elevated)) { f.state.wrote() })
    let transported = try request.context.transported()
    XCTAssertEqual(BackendHOSTAccountControlContext(transported), BackendHOSTAccountControlContext(f.context))
    XCTAssertEqual(f.state.writes, 0)
  }

  func testNoAIToolBinChannelCanEnterAccountAuthority() throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    for channel in ["cloud:bin", "cloud:bin:list", "cloud:bin:restore", "cloud:bin:purge"] {
      XCTAssertThrowsError(try f.begin(channel))
    }
    XCTAssertEqual(f.state.rpcCalls, 0)
    XCTAssertEqual(f.state.writes, 0)
  }

  func testNoAccountLifetimeAloneCanPretendAttachmentAcquisition() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try CloudArrivalWriteLifetime.$current.withValue(f.account) {
      try f.authority.begin(channel: "profiles:create", arguments: [], context: f.context)
    }
    try await f.approve(request)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() }) {
      XCTAssertEqual($0 as? BackendHOSTAccountArrivalFailure, .pairedAuthorityUnavailable)
    }
  }

  func testCreateAndRemoveArrivalRefuseBeforeProfileOrCredentialIO() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    let value = BackendCloudKeysAPIValue(name: "Fixture", record: f.record, key: "synthetic-new-value", from: nil)
    try await f.withKeys {
      do { try await f.service.cloudCreate(accountID: f.profile.id, name: "Fixture", value: value); XCTFail("Missing profile final writer") }
      catch { XCTAssertEqual(error as? BackendHOSTAccountArrivalFailure, .finalProfileWriterUnavailable) }
      do { _ = try await f.service.cloudRemove(accountID: f.profile.id, expectingKey: "synthetic-old-value"); XCTFail("Missing profile final writer") }
      catch { XCTAssertEqual(error as? BackendHOSTAccountArrivalFailure, .finalProfileWriterUnavailable) }
    }
    XCTAssertEqual(f.state.profileMutations, 0)
    XCTAssertEqual(f.state.credentialWrites, 0)
    XCTAssertEqual(f.state.credentialReads, 0)
    XCTAssertEqual(f.state.profileReads, 0)
  }

  func testExistingAPIKeyCASUsesBothFencesAndIndependentReadback() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    let replaced = try await f.withKeys {
      try await f.service.cloudReplaceKey(accountID: f.profile.id, key: "synthetic-new-value", expectingKey: "synthetic-old-value")
    }
    XCTAssertTrue(replaced)
    XCTAssertEqual(f.state.credentialWrites, 1)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile)?.credentialRevision, 1)
    XCTAssertTrue(f.state.matches("synthetic-new-value"))
  }

  func testWrongExpectedKeyDoesNotReplaceOrWriteMetadata() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    let replaced = try await f.withKeys {
      try await f.service.cloudReplaceKey(accountID: f.profile.id, key: "synthetic-new-value", expectingKey: "another-value")
    }
    XCTAssertFalse(replaced)
    XCTAssertEqual(f.state.credentialWrites, 0)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile), f.record)
  }

  func testAccountRevokedWhileAPIWriterAwaitsUsageCannotWriteKey() async throws {
    let account = CloudArrivalWriteLifetime()
    let f = try G46APIFixture(account: account, inUse: { _ in await Task.yield(); account.invalidate(); return .init(sessions: []) })
    defer { f.cleanup() }
    do { try await f.withKeys { try await f.service.storeNativeKey(id: f.profile.id, key: "synthetic-new-value", context: f.context) }; XCTFail("Account was revoked") } catch {}
    XCTAssertTrue(f.state.usageSucceeded)
    XCTAssertEqual(f.state.usageCalls, 1)
    XCTAssertEqual(f.state.credentialWrites, 0)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile), f.record)
  }

  func testAttachmentRevokedWhileAPIWriterAwaitsUsageCannotWriteKey() async throws {
    let attachment = CloudArrivalWriteLifetime()
    let f = try G46APIFixture(attachment: attachment, inUse: { _ in await Task.yield(); attachment.invalidate(); return .init(sessions: []) })
    defer { f.cleanup() }
    do { try await f.withKeys { try await f.service.storeNativeKey(id: f.profile.id, key: "synthetic-new-value", context: f.context) }; XCTFail("Attachment was revoked") } catch {}
    XCTAssertTrue(f.state.usageSucceeded)
    XCTAssertEqual(f.state.usageCalls, 1)
    XCTAssertEqual(f.state.credentialWrites, 0)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile), f.record)
  }

  func testExpectedMetadataChangesWhileAwaitingUsageArePreserved() async throws {
    let changed = G46APIState()
    let f = try G46APIFixture(state: changed, inUse: { _ in
      guard let profile = changed.profile else { throw G46FixtureFailure.unavailable }
      guard var record = try BackendAPIAccountRecord.read(profile) else { throw G46FixtureFailure.unavailable }
      record.model = "newer-model"
      try record.save()
      return .init(sessions: [])
    })
    defer { f.cleanup() }
    do { try await f.withKeys { try await f.service.storeNativeKey(id: f.profile.id, key: "synthetic-new-value", context: f.context) }; XCTFail("Expected state changed") } catch {}
    XCTAssertTrue(f.state.usageSucceeded)
    XCTAssertEqual(f.state.usageCalls, 1)
    XCTAssertEqual(f.state.credentialWrites, 0)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile)?.model, "newer-model")
  }

  func testAPIWriterReadbackFailureIsNotReportedAsSuccess() async throws {
    let state = G46APIState()
    state.ignoreWrites = true
    let f = try G46APIFixture(state: state)
    defer { f.cleanup() }
    do {
      _ = try await f.withKeys { try await f.service.cloudReplaceKey(accountID: f.profile.id, key: "synthetic-new-value", expectingKey: "synthetic-old-value") }
      XCTFail("A lost credential write cannot succeed")
    } catch { XCTAssertEqual(error as? CloudFailure, .checksumMismatch) }
    XCTAssertTrue(f.state.matches("synthetic-old-value"))
  }

  func testTrueZeroInventoryDoesNotTouchCredentials() async throws {
    let f = try G46APIFixture(inventory: .zero)
    defer { f.cleanup() }
    let rows = try await f.service.cloudAccounts()
    XCTAssertTrue(rows.isEmpty)
    XCTAssertEqual(f.state.credentialReads, 0)
    XCTAssertEqual(f.state.credentialWrites, 0)
  }

  func testFailedInventoryIsNotACompleteZero() async throws {
    let f = try G46APIFixture(inventory: .failed)
    defer { f.cleanup() }
    do { _ = try await f.service.cloudAccounts(); XCTFail("Failed inventory became zero") } catch {}
    XCTAssertEqual(f.state.credentialReads, 0)
  }

  // 25 Dec: one damaged account is left out on its own. It is never judged as deleted (identityOnly), and before, it
  // stopped every other API account's sync and Remove.
  func testCorruptOwnedAPIMetadataLeavesOnlyThatAccountOut() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    try Data("broken".utf8).write(to: URL(fileURLWithPath: f.record.reference))
    let rows = try await f.service.cloudAccounts()
    XCTAssertTrue(rows.isEmpty)
    XCTAssertEqual(f.state.credentialReads, 0)
  }

  func testMissingOwnedAPIMetadataLeavesOnlyThatAccountOut() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    try FileManager.default.removeItem(atPath: f.record.reference)
    let rows = try await f.service.cloudAccounts()
    XCTAssertTrue(rows.isEmpty)
    XCTAssertEqual(f.state.credentialReads, 0)
  }

  func testConstructionAndLegacyDiscoveryAreInertAndMetadataOnly() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    XCTAssertEqual(f.state.profileReads, 0)
    XCTAssertEqual(f.state.credentialReads, 0)
    XCTAssertEqual(f.state.credentialWrites, 0)
    let rows = try await f.service.cloudAccounts()
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.record.accountID, f.profile.id)
    XCTAssertEqual(f.state.credentialReads, 0)
    XCTAssertEqual(f.state.credentialWrites, 0)
  }

  func testHostArrivalMutationsRefuseBeforeRemoteApprovalOrWrites() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    for channel in ["profiles:create", "profiles:rename", "profiles:delete", "hooks:sync"] {
      let request = try f.begin(channel)
      let payload = try NativeRPCValue.parseJSON(JSONEncoder().encode(request))
      do {
        _ = try await f.authority.control(arguments: .object([.init("kind", .string("authorize")), .init("request", payload)]), cancellation: .init())
        XCTFail("The host has no final commit primitive")
      } catch { XCTAssertEqual(error as? BackendHOSTAccountArrivalFailure, .hostFinalWriterUnavailable) }
      f.authority.complete(request.nonce)
    }
    XCTAssertEqual(f.state.rpcCalls, 0)
    XCTAssertEqual(f.state.writes, 0)
  }

  func testPlainLegacyTransportKeepsApprovalAndWireSchema() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.authority.begin(channel: "profiles:create", arguments: [.string("unchanged")], context: f.context)
    try f.authority.requireHostFinalWriter(request)
    let payload = try NativeRPCValue.parseJSON(JSONEncoder().encode(request))
    let answer = try await f.authority.control(arguments: .object([.init("kind", .string("authorize")), .init("request", payload)]), cancellation: .init())
    let approval = try JSONDecoder().decode(BackendHOSTAccountControlApproval.self, from: answer.encodedJSON())
    XCTAssertTrue(approval.validates(request))
    XCTAssertEqual(Set(payload.fields?.map(\.key) ?? []), ["nonce", "hostInstance", "attachment", "context", "channel", "argumentsJSON", "issuedAt"])
    XCTAssertEqual(Set(answer.fields?.map(\.key) ?? []), ["nonce", "hostInstance", "attachment", "context", "channel", "argumentsDigest", "mutation"])
  }

  func testRetiredCancellationDoesNotCancelReplacementRequest() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let old = try f.begin("profiles:create")
    let cancellation = BackendMCPCancellation()
    try await f.approve(old, cancellation: cancellation)
    f.authority.complete(old.nonce)
    let next = try f.begin("profiles:rename")
    try await f.approve(next)
    cancellation.cancel()
    try f.authority.arrivalWithCommit(context: next.context) { f.state.wrote() }
    XCTAssertEqual(f.state.writes, 1)
  }

  func testAmbiguousApprovedOperationsCannotBorrowEachOthersAuthority() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let create = try f.begin("profiles:create")
    let remove = try f.begin("profiles:delete")
    try await f.approve(create)
    try await f.approve(remove)
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: create.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testLocalAPIKeyWriterUsesRetainedOriginalAfterTaskLocalExit() async throws {
    let f = try G46AuthorityFixture()
    let api = try G46APIFixture()
    defer { f.cleanup(); api.cleanup() }
    let request = try f.begin("profiles:api:update")
    try await f.approve(request)
    XCTAssertNil(BackendArrivalW3Keys.mutationAuthority)
    try await f.authority.withLocalCommit(request) {
      try await api.service.storeNativeKey(id: api.profile.id, key: "synthetic-new-value", context: f.context)
    }
    XCTAssertEqual(api.state.credentialWrites, 1)
    XCTAssertEqual(try BackendAPIAccountRecord.read(api.profile)?.credentialRevision, 1)
  }

  func testLocalAPIWriterRejectsRevokedRetainedAttachmentAfterTaskLocalExit() async throws {
    let f = try G46AuthorityFixture()
    let api = try G46APIFixture()
    defer { f.cleanup(); api.cleanup() }
    let request = try f.begin("profiles:api:update")
    try await f.approve(request)
    f.attachment.invalidate()
    do {
      try await f.authority.withLocalCommit(request) {
        try await api.service.storeNativeKey(id: api.profile.id, key: "synthetic-new-value", context: f.context)
      }
      XCTFail("Retained attachment was revoked")
    } catch {}
    XCTAssertEqual(api.state.credentialWrites, 0)
    XCTAssertEqual(try BackendAPIAccountRecord.read(api.profile), api.record)
  }

  func testHookOnlyAuthorityStillRunsExpectedOriginalCheck() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let expected = G46AuthorityState()
    let hooks = BackendArrivalW4AI.Authority(subject: "synthetic", deviceId: "scratch", lifetime: f.account, check: {})
    let request = try BackendArrivalW4AI.$mutationAuthority.withValue(hooks) {
      try BackendArrivalW3Keys.$ownerMutationCheck.withValue({ try expected.requireCurrent() }) {
        try f.authority.begin(channel: "hooks:sync", arguments: [], context: f.context)
      }
    }
    try await f.approve(request)
    expected.revoke()
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testChangedArgumentsCannotAuthorizeExistingReceipt() async throws {
    let f = try G46AuthorityFixture()
    defer { f.cleanup() }
    let request = try f.begin("profiles:create")
    let forged = try BackendHOSTAccountControlRequest(nonce: request.nonce, hostInstance: request.hostInstance,
      attachment: request.attachment, context: f.context, channel: request.channel, arguments: [.string("changed")])
    XCTAssertFalse(BackendHOSTAccountControlApproval(request).validates(forged))
    do { try await f.approve(forged); XCTFail("The retained request was changed") } catch {}
    XCTAssertThrowsError(try f.authority.arrivalWithCommit(context: request.context) { f.state.wrote() })
    XCTAssertEqual(f.state.writes, 0)
  }

  func testCredentialWriteFailurePreservesOriginalMetadata() async throws {
    let state = G46APIState()
    state.failWrites = true
    let f = try G46APIFixture(state: state)
    defer { f.cleanup() }
    do {
      _ = try await f.withKeys { try await f.service.cloudReplaceKey(accountID: f.profile.id, key: "synthetic-new-value", expectingKey: "synthetic-old-value") }
      XCTFail("The credential writer failed")
    } catch {}
    XCTAssertTrue(f.state.matches("synthetic-old-value"))
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile), f.record)
  }

  func testLegacyAccountOnlyLifetimeRetainsExistingKeyCAS() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    let replaced = try await CloudArrivalWriteLifetime.$current.withValue(f.account) {
      try await f.service.cloudReplaceKey(accountID: f.profile.id, key: "synthetic-new-value", expectingKey: "synthetic-old-value")
    }
    XCTAssertTrue(replaced)
    XCTAssertEqual(f.state.credentialWrites, 1)
  }

  func testLegacyExistingKeyOperationRetainsCompatibleAPISignature() async throws {
    let f = try G46APIFixture()
    defer { f.cleanup() }
    try await f.service.storeNativeKey(id: f.profile.id, key: "synthetic-new-value", context: f.context)
    XCTAssertEqual(f.state.credentialWrites, 1)
    XCTAssertEqual(try BackendAPIAccountRecord.read(f.profile)?.credentialRevision, 1)
  }
}

private enum G46FixtureFailure: Error { case unavailable }

private final class G46AuthorityState: @unchecked Sendable {
  private let lock = NSLock()
  private var attachmentID = UUID()
  private var hostID = UUID()
  private var revoked = false
  private var writeCount = 0
  private var rpcCount = 0
  var attachment: UUID { lock.withLock { attachmentID } }
  var host: UUID { lock.withLock { hostID } }
  var writes: Int { lock.withLock { writeCount } }
  var rpcCalls: Int { lock.withLock { rpcCount } }
  func replaceAttachment() { lock.withLock { attachmentID = UUID() } }
  func replaceHost() { lock.withLock { hostID = UUID() } }
  func revoke() { lock.withLock { revoked = true } }
  func wrote() { lock.withLock { writeCount += 1 } }
  func requireCurrent() throws { try lock.withLock { if revoked { throw G46FixtureFailure.unavailable } } }
  func rpc() throws { try lock.withLock { rpcCount += 1; if revoked { throw G46FixtureFailure.unavailable } } }
}

private struct G46AuthorityFixture: Sendable {
  let root: URL
  let state = G46AuthorityState()
  let account = CloudArrivalWriteLifetime()
  let attachment = CloudArrivalWriteLifetime()
  let context: NativeRPCContext
  let authority: BackendHOSTAccountControlAuthority
  init() throws {
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ArrivalG46-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let context = NativeRPCContext(caller: .pairedDevice, ownerID: "scratch-original", origin: URL(string: "https://fixture.invalid"), capabilities: ["profiles"])
    self.context = context
    let state = self.state
    let check: @Sendable (NativeRPCContext) throws -> Void = { supplied in
      guard BackendHOSTAccountControlContext(supplied) == BackendHOSTAccountControlContext(context) else { throw G46FixtureFailure.unavailable }
      try state.requireCurrent()
    }
    authority = BackendHOSTAccountControlAuthority(hostInstance: { state.host }, currentAttachment: { state.attachment },
      authorizeRPC: { context, _, _ in try check(context); try state.rpc() }, authorizeMetadata: check, authorizeMutation: check)
  }
  func begin(_ channel: String, expected: (@Sendable () throws -> Void)? = nil) throws -> BackendHOSTAccountControlRequest {
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try BackendArrivalW3Keys.$ownerMutationCheck.withValue(expected) {
        try authority.begin(channel: channel, arguments: [], context: context)
      }
    }
  }
  func approve(_ request: BackendHOSTAccountControlRequest, cancellation: BackendMCPCancellation = .init()) async throws {
    _ = try await authority.authorize(request: request, cancellation: cancellation)
  }
  func cleanup() { authority.close(); try? FileManager.default.removeItem(at: root) }
}

private final class G46APIState: @unchecked Sendable {
  private let lock = NSLock()
  private var savedProfile: BackendAccountProfile?
  private var value = "synthetic-old-value"
  private var writeCount = 0
  private var readCount = 0
  private var profileReadCount = 0
  private var profileMutationCount = 0
  private var ignoresWrites = false
  private var failsWrites = false
  var failWrites: Bool {
    get { lock.withLock { failsWrites } }
    set { lock.withLock { failsWrites = newValue } }
  }
  private var failedUsage = false
  private var usageCount = 0
  var usageCalls: Int { lock.withLock { usageCount } }
  func used() { lock.withLock { usageCount += 1 } }
  var usageSucceeded: Bool { lock.withLock { !failedUsage } }
  func usageFailed() { lock.withLock { failedUsage = true } }
  var profile: BackendAccountProfile? {
    get { lock.withLock { savedProfile } }
    set { lock.withLock { savedProfile = newValue } }
  }
  var ignoreWrites: Bool {
    get { lock.withLock { ignoresWrites } }
    set { lock.withLock { ignoresWrites = newValue } }
  }
  var credentialWrites: Int { lock.withLock { writeCount } }
  var credentialReads: Int { lock.withLock { readCount } }
  var profileReads: Int { lock.withLock { profileReadCount } }
  var profileMutations: Int { lock.withLock { profileMutationCount } }
  func find(_ id: String) -> BackendAccountProfile? {
    lock.withLock { profileReadCount += 1; return savedProfile?.id == id ? savedProfile : nil }
  }
  func read() -> String { lock.withLock { readCount += 1; return value } }
  func write(_ key: String) throws {
    try lock.withLock {
      if failsWrites { throw G46FixtureFailure.unavailable }
      writeCount += 1
      if !ignoresWrites { value = key }
    }
  }
  func mutation() { lock.withLock { profileMutationCount += 1 } }
  func matches(_ key: String) -> Bool { lock.withLock { key == value } }
}

private struct G46APIFixture: Sendable {
  enum Inventory: Sendable { case one, zero, failed }
  let root: URL
  let state: G46APIState
  let profile: BackendAccountProfile
  let record: BackendAPIAccountRecord
  let service: BackendAPIAccountService
  let context = NativeRPCContext(caller: .internalEngine, ownerID: "scratch-api-owner")
  let account: CloudArrivalWriteLifetime
  let attachment: CloudArrivalWriteLifetime
  init(account: CloudArrivalWriteLifetime = .init(), attachment: CloudArrivalWriteLifetime = .init(),
       state: G46APIState = .init(), inventory: Inventory = .one,
       inUse: @escaping @Sendable (String) async throws -> BackendAccountUse = { _ in .init(sessions: []) }) throws {
    self.account = account; self.attachment = attachment; self.state = state
    root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ArrivalG46-API-" + UUID().uuidString)
    let configuration = try BackendAccountConfiguration(dataDirectory: root.appendingPathComponent("data"), homeDirectory: root.appendingPathComponent("home"),
      appName: "ArrivalG46Fixture", appID: "arrivalg46", helperExecutable: root.appendingPathComponent("unused-helper"), inheritedEnvironment: [:])
    let folder = configuration.accountLoginsRoot.appendingPathComponent("api-scratch")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let profile = BackendAccountProfile(id: "api-key-111111111111111111111111", name: "Fixture", provider: "claude", configDir: folder.path,
      system: false, color: "--accent", createdAt: 17)
    self.profile = profile; state.profile = profile
    record = try BackendAPIAccountRecord(profile: profile, appName: configuration.appName, kind: .anthropic, baseURL: nil, model: nil)
    try record.save()
    let credentials = BackendAPIAccountService.Credentials(read: { _ in state.read() }, write: { value, _, _, _ in try state.write(value) }, remove: { _ in state.mutation() })
    service = BackendAPIAccountService(configuration: configuration, access: .init(find: { id, _ in state.find(id) }, list: { _ in
      switch inventory {
      case .one: return [profile]
      case .zero: return []
      case .failed: throw G46FixtureFailure.unavailable
      }
    }, create: { _, _, _, _ in state.mutation(); throw G46FixtureFailure.unavailable },
       rename: { _, _, _ in state.mutation(); throw G46FixtureFailure.unavailable },
       remove: { _, _ in state.mutation(); throw G46FixtureFailure.unavailable }), authorizeMutation: { _ in },
       inUse: { id in
         state.used()
         do { return try await inUse(id) }
         catch { state.usageFailed(); return .init(sessions: [], starting: true) }
       }, credentials: credentials)
  }
  func withKeys<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
    try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment), operation: operation)
  }
  func cleanup() { try? FileManager.default.removeItem(at: root) }
}
