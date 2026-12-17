import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Real scratch record/keeper stores and injected native/provider/service ports only.
final class ArrivalG37Tests: XCTestCase, @unchecked Sendable {
  func testNeverLocalSeatRecoversOriginalBytesWithoutLocalBin() async throws {
    let fixture = try await fixture()
    let original = try fixture.original()
    let restored = try await restore(original, fixture: fixture)
    XCTAssertNotEqual(restored.versionId, original.versionId)
    XCTAssertEqual(restored.recordId, original.recordId)
    XCTAssertEqual(restored.projectId, original.projectId)
    XCTAssertEqual(restored.rootId, original.rootId)
    let local = try await fixture.config.agent("reviewer")
    let bin = try await fixture.owner.binGroups()
    XCTAssertNil(local)
    XCTAssertTrue(bin.isEmpty)
    let held = try fixture.config.recordDeletes.arrivalWithState(lease: fixture.lease) { _, keeper in
      try keeper.arrivalOriginalVersion(itemKey: original.recordId, sha256: original.rawSha256)
    }
    XCTAssertEqual(held?.published, original)
    XCTAssertEqual(held?.parents, original.parents)
  }

  func testRestoredEntryUnionsFreshHeadAndCanBeSignedAndReadBack() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let marker = try marker(original), unrelated = try fixture.original(id: "other")
    let restored = try await restore(original, fixture: fixture, latest: [marker, unrelated])
    let merged = try BackendArrivalW8Delete.restoring([restored], into: [marker, unrelated], group: Self.group)
    let union = try CloudArrivalAccountCatalog.union(known: [marker, unrelated], observed: merged,
      intent: nil, deviceId: Self.device)
    XCTAssertTrue(union.contains(unrelated))
    XCTAssertTrue(union.contains(restored))
    XCTAssertFalse(union.contains(marker))
    // Reuses the retained synthetic crypto/receiver fixture; this is not a real service receipt.
    let signed = try await ArrivalB9Fixtures.verified(union)
    XCTAssertTrue(signed.index.entries.contains(restored))
    XCTAssertTrue(signed.index.isForAccount(ArrivalB9Fixtures.subject))
  }

  func testRestorePreservesOriginalFieldsStampsCollectionsAndConflicts() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let restored = try await restore(original, fixture: fixture)
    let before = try version(original), after = try version(restored)
    for field in before.fields.keys where field != CloudBrainMerge.existsField {
      XCTAssertEqual(after.fields[field], before.fields[field])
      XCTAssertEqual(after.stamps[field], before.stamps[field])
    }
    XCTAssertEqual(after.collections, before.collections)
    XCTAssertEqual(after.removed, before.removed)
    XCTAssertEqual(after.conflicts, before.conflicts)
    XCTAssertEqual(after.stamps[CloudBrainMerge.existsField]?.op, restored.versionId)
    XCTAssertFalse(after.baseline)
  }

  func testOriginalMetadataSurvivesKeeperReopen() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let restored = try await restore(original, fixture: fixture)
    let root = try fixture.config.recordDeletes.arrivalWithState(lease: fixture.lease) { _, keeper in keeper.root }
    let reopened = BackendCloudVersionKeeper(root: root)
    let back = try reopened.arrivalOriginalVersion(itemKey: restored.recordId, sha256: restored.rawSha256)
    XCTAssertEqual(back?.published, restored)
    XCTAssertEqual(back?.deviceId, Self.device)
    XCTAssertEqual(reopened.content(kind: "agent", sha256: restored.rawSha256),
      try CloudArrivalWire.encode(restored.payload, maximumBytes: CloudArrivalWire.maximumManifestBytes))
  }

  func testNewOriginalIsRememberedInTheExistingAccountLedger() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let restored = try await restore(original, fixture: fixture)
    let remembered = try fixture.config.recordDeletes.arrivalOriginals()
    XCTAssertTrue(remembered.contains(original))
    XCTAssertTrue(remembered.contains(restored))
    XCTAssertEqual(remembered.count, 2)
  }

  func testRestoreParentsIncludeTheOriginalAndEveryFreshRemovalHead() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let first = try marker(original)
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(first))
    let second = try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(
      CloudValue(raw.raw.setting("versionId", .string(Self.newerVersion)))))
    let restored = try await restore(original, fixture: fixture, latest: [first, second])
    XCTAssertEqual(Set(restored.parents), Set([original.versionId, first.versionId, second.versionId]))
    XCTAssertGreaterThan(restored.modifiedAt, max(first.modifiedAt, second.modifiedAt))
  }

  func testCurrentNewerSeatRefusesBeforeLegacyPutBackCanOverwriteIt() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let newer = try fixture.original(name: "Newer reviewer", revision: Self.newerVersion, parents: [original.versionId])
    await expectFailure {
      _ = try await self.restore(original, fixture: fixture, latest: [newer])
    }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testNewLocalGraphHeadCannotBeReplacedByOldRestore() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let newer = try fixture.original(name: "Local edit", revision: Self.newerVersion, parents: [original.versionId])
    let op = try BackendArrivalB9KeeperTransactions.operation(newer)
    let key = try CloudBrainRecordKey(domain: "agents", entity: original.recordId)
    try fixture.store.receive(key, [.init(node: .init(opId: op.opId, parents: op.parents,
      device: op.originDevice, time: op.createdAt, baseline: false), version: version(newer))],
      table: BackendCloudLeanAgents.agentKind.table)
    await expectFailure { _ = try await self.restore(original, fixture: fixture) }
    XCTAssertEqual(try fixture.store.graph(key).heads, [Self.newerVersion])
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testWrongRemovalGroupDoesNotRecoverOrAuthor() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let wrong = try marker(original, group: Self.otherGroup)
    await expectFailure { _ = try await self.restore(original, fixture: fixture, latest: [wrong]) }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testWrongOriginalPayloadHashDoesNotBecomeARecoveredVersion() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(original))
    let damaged = try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(
      CloudValue(raw.raw.setting("rawSha256", .string(String(repeating: "0", count: 64))))))
    await expectFailure { _ = try await self.restore(damaged, fixture: fixture, latest: [self.marker(original)]) }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testDifferentEmbeddedOperationIdentityIsRefused() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let op = try BackendArrivalB9KeeperTransactions.operation(original)
    let other = CloudOperation(v: 1, opId: op.opId, originDevice: op.originDevice,
      domain: op.domain, entityId: "agent:somebody-else", revision: op.revision,
      parents: op.parents, kind: .put, source: op.source, createdAt: op.createdAt,
      payload: op.payload, payloadHash: op.payloadHash)
    let payload = original.payload.raw.setting("legacyOperation", try NativeRPCValue.parseJSON(CloudWire.canonical(other)))
    let damaged = try replacingPayload(original, payload)
    await expectFailure { _ = try await self.restore(damaged, fixture: fixture) }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testForeignAccountOriginRefusesBeforeKeeperAccess() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    try fixture.origins.add(domain: "agents", entity: original.recordId, account: String(repeating: "e", count: 64))
    await expectFailure { _ = try await self.restore(original, fixture: fixture) }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testAccountAndAttachmentCancellationRefuseBeforeMutation() async throws {
    for cancelAccount in [true, false] {
      let fixture = try await fixture(), original = try fixture.original()
      if cancelAccount { fixture.accountLifetime.invalidate() } else { fixture.attachment.invalidate() }
      await expectFailure { _ = try await self.restore(original, fixture: fixture) }
      XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
    }
  }

  func testFinalOwnerAuthorityCheckCanCancelAccountOrAttachmentWithoutWriting() async throws {
    for cancelAccount in [true, false] {
      let fixture = try await fixture(), original = try fixture.original()
      let lease = BackendArrivalW8Delete.Lease(account: fixture.accountLifetime, attachment: fixture.attachment,
        allowed: { _ in
          if cancelAccount { fixture.accountLifetime.invalidate() } else { fixture.attachment.invalidate() }
          throw CancellationError()
        })
      // Initial check succeeds; only the true ledger commit invokes this original-entry authority.
      try lease.check()
      await expectFailure { _ = try await self.restore(original, fixture: fixture, lease: lease) }
      XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
    }
  }

  func testRevokedOriginalGrantIsCheckedInsideTheKeeperMutation() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    let lease = BackendArrivalW8Delete.Lease(account: fixture.accountLifetime, attachment: fixture.attachment,
      allowed: { _ in false })
    await expectFailure { _ = try await self.restore(original, fixture: fixture, lease: lease) }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testLocalNotHereAndOnlyHereMarksAreNotClearedByRestore() async throws {
    for mark in [CloudLocalMark.notOnThisMac, .onlyOnThisMac] {
      let fixture = try await fixture(), original = try fixture.original()
      try fixture.config.recordDeletes.mark(original.recordId, mark, at: 77)
      await expectFailure { _ = try await self.restore(original, fixture: fixture) }
      XCTAssertEqual(try fixture.config.recordDeletes.mark(original.recordId)?.mark, mark)
    }
  }

  func testAnotherPendingDeleteIntentIsNotCleared() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    try fixture.config.recordDeletes.saveIntent(actor(group: Self.otherGroup).intent(place: original.recordId, scope: .everywhere))
    await expectFailure { _ = try await self.restore(original, fixture: fixture) }
    XCTAssertEqual(try fixture.config.recordDeletes.intent(original.recordId)?.group, Self.otherGroup)
  }

  func testInstructionOriginalKeepsItsOwnIdentityAndExactText() async throws {
    let fixture = try await fixture(), original = try fixture.original(instruction: true)
    let restored = try await restore(original, fixture: fixture)
    XCTAssertEqual(restored.recordId, "instruction:reviewer.md")
    XCTAssertEqual(try version(restored).fields["text"], try version(original).fields["text"])
    XCTAssertEqual(restored.payload.raw["seatId"].string, original.recordId)
    XCTAssertTrue(restored.slices.isEmpty)
  }

  func testNoFreshHeadContextCannotUseThePublicHelperAsBinAccess() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    await expectFailure {
      _ = try await BackendArrivalSeatRestoration.restore(original, owner: fixture.owner, lease: fixture.lease)
    }
    XCTAssertTrue(try fixture.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testRestoreScopeCannotBeReusedWithAnotherOwnerOrBroaderLease() async throws {
    let first = try await fixture(), second = try await fixture(), original = try first.original()
    let context = try BackendArrivalSeatRestoration.Context(entries: [original], latest: [marker(original)], group: Self.group)
    let denied = BackendArrivalW8Delete.Lease(account: first.accountLifetime, attachment: first.attachment,
      allowed: { _ in false })
    try await BackendArrivalSeatRestoration.$context.withValue(context) {
      try await BackendArrivalSeatRestoration.$scope.withValue(.init(owner: first.owner, lease: denied)) {
        await self.expectFailure {
          _ = try await BackendArrivalSeatRestoration.restore(original, owner: second.owner, lease: second.lease)
        }
        await self.expectFailure {
          _ = try await BackendArrivalSeatRestoration.restore(original, owner: first.owner, lease: first.lease)
        }
      }
    }
    XCTAssertTrue(try first.config.recordDeletes.arrivalOriginals().isEmpty)
    XCTAssertTrue(try second.config.recordDeletes.arrivalOriginals().isEmpty)
  }

  func testUnboundOwnerRefusesBeforeKeeperAccess() async throws {
    let fixture = try await fixture(bind: false), original = try fixture.original()
    await expectFailure { _ = try await self.restore(original, fixture: fixture) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("remote/records-delete").path))
  }

  @MainActor
  func testOffFreeAndAbsentNativeOwnerCannotActivateRestoration() async throws {
    for mode in [0, 1, 2] {
      let native = try await ArrivalB10CompositionTests.Fixture(enabled: mode != 0,
        entitled: mode != 1, hasOwners: mode != 2)
      do {
        let attachment = try await NativeArrivalW8DeleteFactory.make(native.context)
        XCTAssertNil(attachment.source)
        XCTAssertNil(attachment.placement)
        XCTAssertNil(attachment.manual)
        XCTAssertNil(attachment.removal)
        try await attachment.start()
        await attachment.stop()
      } catch { try await native.close(); throw error }
      try await native.close()
    }
  }

  func testAnEmptyRestoreSelectionIsNotCompleteZero() throws {
    XCTAssertThrowsError(try BackendArrivalSeatRestoration.Context(entries: [], latest: [], group: Self.group))
  }

  func testMissingSourceCaptureCannotBecomeCompleteZero() async throws {
    let fixture = try await fixture()
    await expectFailure { _ = try await fixture.source.inventory() }
    let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: 10_000, watermarks: [:])
    await expectFailure {
      for try await _ in await fixture.source.pages(cut: cut) { XCTFail("Missing capture emitted a page") }
    }
  }

  func testExplicitReadableZeroIsDistinctFromFailedOrIncompleteCoverage() async throws {
    let fixture = try await fixture()
    for complete in [true, false] {
      let coverage = CloudCoverage(sourceId: BackendCloudLeanAgents.sourceID, inventoryRow: "I10",
        complete: complete, items: 0, bytes: 0, blockedReasons: complete ? [] : ["Unreadable fixture source"])
      let source = try BackendArrivalRecords.seats(adapter: fixture.source.adapter, keyEpoch: 1,
        capture: .init(inventory: {
          [.init(sourceId: coverage.sourceId, inventoryRow: coverage.inventoryRow, domain: "agents",
            items: 0, bytes: 0, complete: complete, blockedReasons: coverage.blockedReasons)]
        }, pages: { cut in
          AsyncThrowingStream { continuation in
            continuation.yield(.init(cut: cut, operations: [], files: [], coverage: [coverage]))
            continuation.finish()
          }
        }))
      let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: 10_000, watermarks: [:])
      if complete {
        var pages = 0
        for try await page in await source.pages(cut: cut) {
          XCTAssertTrue(page.entries.isEmpty)
          XCTAssertEqual(page.coverage, [coverage])
          pages += 1
        }
        XCTAssertEqual(pages, 1)
      } else {
        await expectFailure { for try await _ in await source.pages(cut: cut) { XCTFail("Incomplete source emitted a page") } }
      }
    }
  }

  func testDuplicateOrConflictingFreshVersionsAreRefused() async throws {
    let fixture = try await fixture(), original = try fixture.original(), marker = try marker(original)
    XCTAssertThrowsError(try BackendArrivalSeatRestoration.Context(entries: [original], latest: [marker, marker], group: Self.group))
    XCTAssertThrowsError(try BackendArrivalSeatRestoration.Context(entries: [original, original], latest: [marker], group: Self.group))
  }

  func testRemovedBodyCannotStandInForTheRetainedOriginal() async throws {
    let fixture = try await fixture(), original = try fixture.original(), removed = try marker(original)
    await expectFailure {
      _ = try await fixture.owner.arrivalW8Perform(.restore([removed], [removed], Self.group), lease: fixture.lease)
    }
  }

  func testTasksAndSeatsStillRefuseCloudOnlyPendingTransactions() async throws {
    let fixture = try await fixture()
    for entry in [try fixture.original(), try ArrivalB9Fixtures.entry(kind: "tasks")] {
      XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.pending(entries: [entry],
        intent: actor().intent(place: entry.recordId, scope: .cloud)))
    }
  }

  func testAIManualRefusalPrecedesAllHistoryAndOwnerAccess() async throws {
    let calls = Calls(), coordinator = coordinator(calls: calls)
    await expectFailure { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false) }
    await expectFailure { _ = try await coordinator.putBack(Self.group, projectId: nil, allowBin: false) }
    let count = await calls.total
    XCTAssertEqual(count, 0)
  }

  func testStoppedAttachmentCannotReadOrRestoreAndStopIsIdempotent() async throws {
    let calls = Calls(), coordinator = coordinator(calls: calls)
    await coordinator.stop()
    await coordinator.stop()
    await expectFailure { _ = try await coordinator.putBack(Self.group, projectId: nil, allowBin: true) }
    let count = await calls.total
    XCTAssertEqual(count, 0)
  }

  @MainActor
  func testActiveW8AttachmentUsesRealSeatOwnerAndDrainsItsOwnBinding() async throws {
    let fixture = try await fixture(), original = try fixture.original(), published = Published()
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [original],
      intent: actor().intent(place: original.recordId, scope: .everywhere))
    let coordinator = BackendArrivalW8Delete(subject: ArrivalB9Fixtures.subject,
      deviceId: Self.device, lifetime: fixture.accountLifetime, ports: .init(
        check: { try fixture.accountLifetime.check() }, syncEnabled: { _ in true },
        mark: { entry, lease in try await fixture.owner.arrivalW8Mark(entry, lease: lease) },
        target: { try BackendArrivalW8Delete.recordTarget($0) }, owners: { [:] },
        manuals: { [.init(owners: { ["agent": fixture.owner] })] },
        history: { _, generation in
          if generation?.value == 1 {
            return .init(number: try .init(1), projectId: nil, committedAt: 1_000,
              intent: nil, entries: [original])
          }
          return .init(number: try .init(2), projectId: nil, committedAt: 5_000,
            intent: pending.intent, entries: pending.entries)
        }, publish: { entries, intent in
          guard intent == nil else { throw CloudFailure.invalidRequest }
          await published.append(entries)
          // The service port is synthetic; the actual signed-entry readback has its own test above.
          return .init(requestId: UUID().uuidString.lowercased(), generation: try .init(3),
            parentGeneration: try .init(2), descriptorHash: String(repeating: "b", count: 64),
            inventory: try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["seats"], complete: true),
            sequence: try .init(9), committedAt: 10_000)
        }, sourceChanged: { _ in }, macName: { _ in "Fixture computer" }, now: { 10_000 }))
    let presentation = NativeArrivalWavePresentation()
    let attachment = NativeArrivalW8DeleteFactory.attachment(coordinator: coordinator, presentation: presentation)
    XCTAssertNil(attachment.source)
    XCTAssertNil(attachment.placement)
    try await attachment.start()
    let owners = await presentation.deleteOwners()
    XCTAssertNotNil(owners["agent"])
    let items = try await coordinator.putBack(Self.group, projectId: nil, allowBin: true)
    XCTAssertEqual(items.map(\.id), [original.recordId])
    let batches = await published.batches
    XCTAssertEqual(batches.count, 1)
    let restored = try XCTUnwrap(batches.first?.first { $0.removed == nil })
    XCTAssertEqual(restored.recordId, original.recordId)
    XCTAssertNotEqual(restored.versionId, original.versionId)
    await attachment.stop()
    let detachedOwners = await presentation.deleteOwners()
    XCTAssertTrue(detachedOwners.isEmpty)
    await expectFailure { _ = try await coordinator.putBack(Self.group, projectId: nil, allowBin: true) }
    let afterStop = await published.batches.count
    XCTAssertEqual(afterStop, 1)
  }

  func testInstructionOnlyCommitDoesNotClaimLeadHistoryEffects() async throws {
    let fixture = try await fixture(), calls = Calls()
    let instruction = try fixture.original(instruction: true)
    try await BackendArrivalSeatRestoration.remove(instruction, actor: actor(), lease: fixture.lease) {
      try fixture.lease.withMutation { try fixture.lease.require([instruction]) }
      await calls.hit()
    }
    let count = await calls.total
    XCTAssertEqual(count, 1)
  }

  func testSeatEffectCannotCommitAfterAccountRevocation() async throws {
    let fixture = try await fixture(), original = try fixture.original(), calls = Calls()
    fixture.accountLifetime.invalidate()
    await expectFailure {
      try await BackendArrivalSeatRestoration.remove(original, actor: self.actor(), lease: fixture.lease) {
        await calls.hit()
      }
    }
    let count = await calls.total
    XCTAssertEqual(count, 0)
  }

  func testServiceReceiptMismatchCannotAcknowledgeADelete() throws {
    let pending = try ArrivalB9Fixtures.pending()
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending,
      receipt: ArrivalB9Fixtures.receipt()))
  }

  func testCorruptedKeeperReadbackCannotBeAcceptedAsTheOriginal() async throws {
    let fixture = try await fixture(), original = try fixture.original()
    _ = try await restore(original, fixture: fixture)
    let target = try fixture.config.recordDeletes.arrivalWithState(lease: fixture.lease) { _, keeper in
      keeper.contentURL(kind: "agent", sha256: original.rawSha256)
    }
    try Data("corrupted scratch material".utf8).write(to: target)
    let present = try fixture.config.recordDeletes.arrivalWithState(lease: fixture.lease) { _, keeper in
      keeper.content(kind: "agent", sha256: original.rawSha256)
    }
    XCTAssertNil(present)
  }

  private static let device = "20000000-0000-4000-8000-000000000001"
  private static let otherDevice = "20000000-0000-4000-8000-000000000002"
  private static let originalVersion = "30000000-0000-4000-8000-000000000001"
  private static let newerVersion = "30000000-0000-4000-8000-000000000002"
  private static let group = "40000000-0000-4000-8000-000000000001"
  private static let otherGroup = "40000000-0000-4000-8000-000000000002"

  private struct Fixture: Sendable {
    let root: URL
    let config: BackendTaskConfiguration
    let owner: BackendCloudLeanAgents
    let source: BackendArrivalRecords.Source
    let store: CloudBrainAgentsStore
    let origins: CloudBrainRecordOrigins
    let accountLifetime: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    var lease: BackendArrivalW8Delete.Lease { .init(account: accountLifetime, attachment: attachment) }

    func original(id: String = "reviewer", name: String = "Reviewer", revision: String = ArrivalG37Tests.originalVersion,
      parents: [String] = [], instruction: Bool = false) throws -> ArrivalEntry {
      let record = instruction ? "instruction:" + id + ".md" : "agent:" + id
      let fields: [String: NativeRPCValue] = instruction
        ? ["id": .string(id), "text": .string("Review every original.\nKeep exact whitespace.\n"), "$exists": .bool(true)]
        : ["id": .string(id), "name": .string(name), "role": .string("Review"), "reportsTo": .string("lead"), "$exists": .bool(true)]
      let stamps = fields.mapValues { _ in CloudBrainMergeStamp(time: 1_000, op: revision) }
      var version = CloudBrainMergeVersion(table: 2, minTable: 1, baseline: false, fields: fields, stamps: stamps)
      if !instruction {
        let stamp = CloudBrainMergeStamp(time: 1_000, op: revision)
        version.collections["notes"] = ["note-one": .init(id: "note-one",
          value: .object([.init("id", .string("note-one")), .init("text", .string("Retained note"))]), stamp: stamp)]
        version.removed["notes"] = ["older-note": stamp]
        version.conflicts = [.init(field: "role", revision: ArrivalG37Tests.newerVersion,
          value: .string("Earlier role"), device: ArrivalG37Tests.otherDevice, time: 900)]
      }
      let payload = CloudValue(version.payload())
      let operation = CloudOperation(v: 1, opId: revision, originDevice: ArrivalG37Tests.otherDevice,
        domain: "agents", entityId: record, revision: revision, parents: parents, kind: .put,
        projectId: "project-a", source: .init(sourceId: BackendCloudLeanAgents.sourceID, recordId: record),
        createdAt: 1_000, payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
      return try source.entry(operation)
    }
  }

  private func fixture(bind: Bool = true) async throws -> Fixture {
    let root = Bundle(for: ArrivalG37Tests.self).bundleURL.deletingLastPathComponent()
      .appendingPathComponent("arrival-g37-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let config = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("remote"), ownership: .exclusive),
      creatorHistoryURL: root.appendingPathComponent("actions.jsonl"), secrets: BackendConnectedTasksMemorySecrets())
    try await config.start()
    let owner = BackendCloudLeanAgents(config: config)
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "a", count: 64), deviceID: Self.device)
    let store = try CloudBrainAgentsStore(directory: root.appendingPathComponent("cloud/" + account.subjectHash + "/records"),
      account: account, clock: .init(read: { 10_000 }))
    let origins = try CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: account.subjectHash)
    // The measure uses the real adapter even in an inert-owner fixture; it is not bound to that owner.
    let adapter: CloudBrainRecordAdapter
    if bind { adapter = try owner.adapter(store: store, account: account, origins: origins) }
    else {
      adapter = try CloudBrainRecordAdapter(domain: "agents", inventoryRow: "I10", sourceId: BackendCloudLeanAgents.sourceID,
        kinds: BackendCloudLeanAgents.kinds, store: store, account: account, owner: owner, origins: origins)
    }
    return Fixture(root: root, config: config, owner: owner,
      source: try BackendArrivalRecords.seats(adapter: adapter, keyEpoch: 1), store: store, origins: origins,
      accountLifetime: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
  }

  private func actor(group: String = ArrivalG37Tests.group, device: String = ArrivalG37Tests.device) -> CloudDeleteActor {
    .init(by: .person, mac: device, macName: "Fixture computer", session: nil, agent: nil, at: 2_000, group: group)
  }

  private func marker(_ entry: ArrivalEntry, group: String = ArrivalG37Tests.group, device: String = ArrivalG37Tests.device) throws -> ArrivalEntry {
    try XCTUnwrap(BackendArrivalW8Delete.publication([entry], scope: .everywhere,
      actor: actor(group: group, device: device)).entries.first)
  }

  private func version(_ entry: ArrivalEntry) throws -> CloudBrainMergeVersion {
    try CloudBrainMergeVersion(payload: BackendArrivalB9KeeperTransactions.operation(entry).payload.raw)
  }

  private func restore(_ original: ArrivalEntry, fixture: Fixture, latest: [ArrivalEntry]? = nil,
    lease: BackendArrivalW8Delete.Lease? = nil) async throws -> ArrivalEntry {
    let current = try latest ?? [marker(original)]
    let answer = try await fixture.owner.arrivalW8Perform(.restore([original], current, Self.group), lease: lease ?? fixture.lease)
    guard case .entries(let entries) = answer else { throw BackendArrivalW8Delete.Failure.unexpectedAnswer }
    return try XCTUnwrap(entries.first)
  }

  private func replacingPayload(_ entry: ArrivalEntry, _ payload: NativeRPCValue) throws -> ArrivalEntry {
    let bytes = try CloudArrivalWire.encode(CloudValue(payload), maximumBytes: CloudArrivalWire.maximumManifestBytes)
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(entry))
    return try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(CloudValue(raw.raw
      .setting("payload", payload).setting("rawSha256", .string(CloudSyncBytes.hash(bytes)))
      .setting("rawBytes", .string(String(bytes.count))))))
  }

  private func expectFailure(_ operation: () async throws -> Void, isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected refusal", file: file, line: line) } catch { }
  }

  private actor Calls {
    var total = 0
    func hit() { total += 1 }
  }

  private actor Published {
    var batches: [[ArrivalEntry]] = []
    func append(_ entries: [ArrivalEntry]) { batches.append(entries) }
  }

  private func coordinator(calls: Calls) -> BackendArrivalW8Delete {
    BackendArrivalW8Delete(subject: ArrivalB9Fixtures.subject, deviceId: Self.device, lifetime: CloudArrivalWriteLifetime(),
      ports: .init(check: { await calls.hit() }, syncEnabled: { _ in await calls.hit(); return true },
        mark: { _, _ in await calls.hit(); return nil }, target: { _ in await calls.hit(); return nil },
        owners: { await calls.hit(); return [:] }, manuals: { await calls.hit(); return [] },
        history: { _, _ in await calls.hit(); throw BackendArrivalW8Delete.Failure.unavailable },
        publish: { _, _ in await calls.hit(); throw BackendArrivalW8Delete.Failure.unavailable },
        sourceChanged: { _ in await calls.hit() }, macName: { _ in await calls.hit(); return "Fixture computer" }))
  }
}
