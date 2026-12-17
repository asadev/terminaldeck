import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Written fixtures only. Native/process ports below record synthetic effects; none starts a
/// program, reads a provider, touches Keychain or uses the installed app's directories.
final class ArrivalG73Tests: XCTestCase, @unchecked Sendable {
  // Expanded cases: 5
  func testRemovalStateKeepsPendingRunningSetupAndGoalLinks() throws {
    for process in ["idle", "queued", "running", "setup", "exited"] {
      let row = try task(process: process, session: "fixture-session")
      let state = try TaskRemovalState(record: row.value.setting("seatSession", .string("seat-fixture")).setting("hootTurnOpen", .bool(true)))
      XCTAssertEqual(state.taskID, row.id)
      XCTAssertEqual(state.goalID, "goal-fixture")
      XCTAssertEqual(state.sessionID, "fixture-session")
      XCTAssertEqual(state.seatSessionID, "seat-fixture")
      XCTAssertEqual(state.runID, "run-fixture")
      XCTAssertEqual(state.process, process)
      XCTAssertTrue(state.hootTurnOpen)
    }
  }

  // Expanded cases: 3
  func testRemovalStateRefusesConnectedMissingAndEmptyIdentity() throws {
    let row = try task()
    for raw in [row.value.setting("local", .bool(false)), row.value.removing("id"), row.value.setting("id", .string(""))] {
      XCTAssertThrowsError(try TaskRemovalState(record: raw))
    }
  }

  // Expanded cases: 1
  func testAuthorityRetainsOriginalBeforeAnyEffectAndReopensPending() async throws {
    let rig = try await fixture(), row = try task(process: "setup")
    let original = try await admit(row, rig: rig)
    let authority = try removal(original, row: row, rig: rig)
    try authority.retainOriginal()
    let pending = try rig.store.recordDeletes.arrivalPending(lease: rig.lease)
    XCTAssertEqual(pending.count, 1)
    XCTAssertEqual(pending.first?.expected, [original])
    XCTAssertFalse(try XCTUnwrap(pending.first).applied)
    let reopened = RecordsDeleteLedger(root: rig.root.appendingPathComponent("tasks/records-delete"))
    try reopened.bind(store: rig.graph, account: rig.account)
    XCTAssertEqual(try reopened.arrivalPending(lease: rig.lease).first?.expected, [original])
    let observed1 = try await rig.store.byID(row.id)
    XCTAssertEqual(observed1, row)
  }

  // Expanded cases: 1
  func testFinalRecordRequiresCompletedExactLiveEngineCapability() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig), authority = try removal(entry, row: row, rig: rig)
    XCTAssertThrowsError(try authority.requireFinalRecord(row))
    try authority.effectsCompleted()
    XCTAssertNoThrow(try authority.requireFinalRecord(row))
    let newer = try BackendTaskRecord(row.value.setting("goalId", .string("goal-other")))
    XCTAssertThrowsError(try authority.requireFinalRecord(newer))
    authority.invalidate()
    XCTAssertThrowsError(try authority.requireFinalRecord(row))
  }

  // Expanded cases: 8
  func testAccountAndAttachmentRevocationAtEveryTransitiveFinalWriter() async throws {
    for account in [true, false] {
      for writer in ["session", "hoot", "goal-links", "task-record"] {
        let rig = try await fixture(), row = try task()
        let entry = try await admit(row, rig: rig), authority = try removal(entry, row: row, rig: rig)
        try authority.check()
        let target = try BackendTaskPersistence(directory: rig.root.appendingPathComponent(writer), ownership: .exclusive)
        if account { rig.accountLifetime.invalidate() } else { rig.attachment.invalidate() }
        XCTAssertThrowsError(try authority.withMutation { try target.write("effect.json", value: .bool(true)) })
        XCTAssertNil(try target.read("effect.json"))
        let current = try await rig.store.byID(row.id)
        XCTAssertEqual(current, row)
      }
    }
  }

  // Expanded cases: 1
  func testGrantRevocationIsCheckedInsideFinalOwnerMutation() async throws {
    let rig = try await fixture(), row = try task(), allowed = Flag(true)
    let entry = try await admit(row, rig: rig)
    let lease = BackendArrivalW8Delete.Lease(account: rig.accountLifetime, attachment: rig.attachment,
      allowed: { _ in allowed.value })
    let authority = try removal(entry, row: row, rig: rig, lease: lease)
    try authority.check()
    allowed.value = false
    let writes = Events()
    XCTAssertThrowsError(try authority.withMutation { writes.add("late") })
    XCTAssertEqual(writes.values, [])
  }

  // Expanded cases: 2
  func testLocalChoiceMarksAddedWhileSuspendedPreventFinalEffect() async throws {
    for mark in CloudLocalMark.allCases {
      let rig = try await fixture(), row = try task()
      let entry = try await admit(row, rig: rig), authority = try removal(entry, row: row, rig: rig)
      try authority.check()
      try rig.store.recordDeletes.arrivalWithState(lease: rig.lease) { state, _ in
        try state.putMark(.init(place: entry.recordId, mark: mark, at: 200))
      }
      XCTAssertThrowsError(try authority.withMutation { XCTFail("A marked original changed") })
      let current = try await rig.store.byID(row.id)
      XCTAssertEqual(current, row)
    }
  }

  // Expanded cases: 1
  func testChangedOriginalHeadDuringWaitRefusesLateEffect() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig), authority = try removal(entry, row: row, rig: rig)
    try authority.check()
    _ = try rig.graph.capture(.init(domain: "tasks", entity: entry.recordId),
      local: .object([.init("title", .string("Intervening edit"))]), table: BackendCloudKindsTasks.table,
      opId: UUID().uuidString.lowercased(), device: rig.account.deviceID, baseline: false)
    XCTAssertThrowsError(try authority.withMutation { XCTFail("An old original changed the new head") })
  }

  // Expanded cases: 1
  func testRememberedPayloadMustMatchWholeExpectedOriginal() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig)
    let altered = ArrivalEntry(kind: entry.kind, recordId: entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: entry.versionId, parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch, platforms: entry.platforms,
      payloadType: entry.payloadType, payload: CloudValue(entry.payload.raw.setting("comments", .array([.object([.init("id", .string("different-comment"))])]))),
      rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, slices: entry.slices)
    let authority = try removal(altered, row: row, rig: rig)
    XCTAssertThrowsError(try authority.check())
  }

  // Expanded cases: 1
  func testForeignAccountGraphCannotAuthorizeKnownOriginal() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig)
    let other = try CloudBrainAgentsAccount(subjectHash: String(repeating: "d", count: 64), deviceID: rig.account.deviceID)
    let otherGraph = try CloudBrainAgentsStore(directory: other.directory(owner: rig.root, namespace: "records"),
      account: other, clock: .init(read: { 100 }))
    try rig.store.recordDeletes.bind(store: otherGraph, account: other)
    let authority = try removal(entry, row: row, rig: rig)
    XCTAssertThrowsError(try authority.withMutation { XCTFail("Foreign account wrote an effect") })
  }

  // Expanded cases: 1
  func testTombstoneWithoutVerifiedReceiptCannotReachExecutionOrBin() async throws {
    let rig = try await fixture(), row = try task(session: "fixture-session")
    let entry = try await admit(row, rig: rig), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(removeSession: { _, _ in events.add("session") },
      removeHoot: { _, _ in events.add("hoot") }, commitRemoval: { _, _ in events.add("record") }))
    let publication = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor())
    let tombstone = try XCTUnwrap(publication.entries.first)
    await fails(.invalidHistory) { try await rig.engine.arrivalRemove(tombstone, actor: self.actor(), lease: rig.lease) }
    XCTAssertEqual(events.values, [])
    let observed2 = try await rig.store.byID(row.id)
    XCTAssertEqual(observed2, row)
    XCTAssertEqual(try rig.store.recordDeletes.arrivalPending(lease: rig.lease).count, 0)
  }

  // Expanded cases: 1
  func testVerifiedRemovalStillRejectsWrongActorAndReceiptAssociation() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig)
    let removed = try XCTUnwrap(BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor()).entries.first)
    let intent = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor()).intent
    let verified = try await ArrivalB9Fixtures.verified([removed], intent: intent)
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
      XCTAssertThrowsError(try removal(removed, row: row, rig: rig, by: actor(group: UUID().uuidString.lowercased())))
    }
    let unrelated = try await ArrivalB9Fixtures.verified([entry])
    try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(unrelated.index) {
      XCTAssertThrowsError(try removal(removed, row: row, rig: rig))
    }
  }

  // Expanded cases: 1
  func testRetiredCapabilityCannotBeRevivedByTaskLocalPresence() async throws {
    let rig = try await fixture(), row = try task()
    let entry = try await admit(row, rig: rig), authority = try removal(entry, row: row, rig: rig)
    try authority.effectsCompleted(); authority.invalidate()
    try BackendArrivalTaskRemovalAuthority.$current.withValue(authority) {
      XCTAssertThrowsError(try authority.requireFinalRecord(row))
      XCTAssertThrowsError(try authority.withMutation { XCTFail("Retired capability wrote") })
    }
  }

  // Expanded cases: 4
  func testUnboundSessionAndHootOwnersKeepActualTaskAndPendingState() async throws {
    for process in ["queued", "running", "setup", "idle"] {
      let rig = try await fixture(), row = try task(process: process, session: "fixture-session")
      let entry = try await admit(row, rig: rig)
      await fails(.missingWriterLease) { try await rig.engine.arrivalRemove(entry, actor: self.actor(), lease: rig.lease) }
      let observed3 = try await rig.store.byID(row.id)
      XCTAssertEqual(observed3, row)
      XCTAssertTrue(try rig.store.recordDeletes.arrivalPending(lease: rig.lease).isEmpty)
      XCTAssertEqual(rig.legacy.values, [])
    }
  }

  // Expanded cases: 1
  func testLocalServiceDoesNotPromoteLegacyTaskExecutorToArrivalAuthority() async throws {
    let rig = try await fixture(), row = try task(), legacy = LegacyExecutor()
    let local = BackendTaskLocalService(store: rig.store, configuration: rig.config, goals: rig.goals, engine: legacy)
    let entry = try await admit(row, rig: rig)
    await fails(.missingWriterLease) { try await local.arrivalRemove(entry, actor: self.actor(), lease: rig.lease) }
    XCTAssertEqual(legacy.events.values, [])
    let observed4 = try await rig.store.byID(row.id)
    XCTAssertEqual(observed4, row)
  }

  // Expanded cases: 1
  func testLegacyIdOnlyDeleteWithLeaseRefusesBeforeAnyStopWithoutExpectedEntry() async throws {
    let rig = try await fixture(), row = try task(session: "fixture-session"), legacy = LegacyExecutor()
    let local = BackendTaskLocalService(store: rig.store, configuration: rig.config, goals: rig.goals, engine: legacy)
    _ = try await rig.store.put(row.value, now: true)
    await fails(.missingWriterLease) {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(rig.lease) {
        try await local.remove(row.id, deletedBy: self.actor())
      }
    }
    XCTAssertEqual(legacy.events.values, [])
  }

  // Expanded cases: 1
  func testHootRemovalCarriesExpectedLeaseAndPreservesGoalInActualTrash() async throws {
    let rig = try await fixture(), events = Events()
    let goal = try await rig.goals.save(.object([.init("title", .string("Keep this goal"))]))
    let row = try BackendTaskRecord(task(process: "queued", assignee: "hoot").value.setting("goalId", goal["id"]))
    let entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeHoot: { seen, authority in
      XCTAssertEqual(seen, row)
      XCTAssertTrue(authority.lease.account === rig.accountLifetime)
      try authority.withMutation { events.add("hoot-final") }
    }, commitRemoval: { seen, authority in
      try authority.requireFinalRecord(seen)
      try await rig.store.arrivalMoveToTrash(seen.id, actor: authority.actor,
        expected: authority.originals, comparing: seen, lease: authority.lease)
      events.add("record")
    }))
    try await rig.engine.arrivalRemove(entry, actor: actor(), lease: rig.lease)
    XCTAssertEqual(events.values, ["hoot-final", "record"])
    let activeRow = try await rig.store.byID(row.id)
    XCTAssertNil(activeRow)
    let trash = try await rig.store.byID(row.id, includeTrash: true)
    XCTAssertEqual(trash?.value["goalId"], goal["id"])
    XCTAssertEqual(trash?.value["notes"], row.value["notes"])
    let retainedGoal = try await rig.goals.byID(try goal["id"].requireString("goal"))
    XCTAssertNotNil(retainedGoal)
  }

  // Expanded cases: 1
  func testActiveSessionRemovalUsesFinalAuthorityAndRetainsRunningOriginal() async throws {
    let rig = try await fixture(), events = Events(), row = try task(session: "fixture-session", assignee: "agent")
    let entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeSession: { seen, authority in
      XCTAssertEqual(seen.sessionID, "fixture-session")
      try authority.withMutation { events.add("session-confirmed") }
    }, commitRemoval: { seen, authority in
      try authority.requireFinalRecord(seen)
      // Requires g36's real final-store consumer of this engine-acquired authority.
      try await rig.store.arrivalMoveToTrash(seen.id, actor: authority.actor,
        expected: authority.originals, comparing: seen, lease: authority.lease)
    }))
    try await rig.engine.arrivalRemove(entry, actor: actor(), lease: rig.lease)
    XCTAssertEqual(events.values, ["session-confirmed"])
    let current = try await rig.store.byID(row.id)
    XCTAssertNil(current)
    let pending = try XCTUnwrap(rig.store.recordDeletes.arrivalPending(lease: rig.lease).first)
    XCTAssertTrue(pending.applied)
    let bytes = try rig.store.recordDeletes.arrivalWithState(lease: rig.lease) { _, keeper in
      try keeper.arrivalRetained(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending.pending),
        itemKey: entry.recordId, kind: "task")
    }
    let original = try NativeRPCValue.parseJSON(XCTUnwrap(bytes))
    XCTAssertEqual(original, row.value)
    XCTAssertEqual(original["sessionId"].string, "fixture-session")
    XCTAssertEqual(rig.legacy.values, [])
  }

  // Expanded cases: 1
  func testRevocationAfterHootEffectPreventsFinalRecordAndRetainsOriginal() async throws {
    let rig = try await fixture(), events = Events(), row = try task(process: "queued", assignee: "hoot")
    let entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeHoot: { _, authority in
      try authority.withMutation { events.add("hoot") }
      rig.attachment.invalidate()
    }, commitRemoval: { _, _ in events.add("late-record"); XCTFail("Retired attachment reached record commit") }))
    do { try await rig.engine.arrivalRemove(entry, actor: actor(), lease: rig.lease); XCTFail("Retired attachment removed task") }
    catch is CancellationError { }
    XCTAssertEqual(events.values, ["hoot"])
    let observed6 = try await rig.store.byID(row.id)
    XCTAssertEqual(observed6, row)
  }

  // Expanded cases: 1
  func testCallbackSuccessWithoutDurableRecordRemovalIsNotBookkeepingSuccess() async throws {
    let rig = try await fixture(), row = try task(assignee: "human")
    let entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(commitRemoval: { seen, authority in
      try authority.requireFinalRecord(seen)
    }))
    do { try await rig.engine.arrivalRemove(entry, actor: actor(), lease: rig.lease); XCTFail("Callback success stood in for record readback") }
    catch CloudFailure.checksumMismatch { }
    let observed7 = try await rig.store.byID(row.id)
    XCTAssertEqual(observed7, row)
  }

  // Expanded cases: 1
  func testRoutineStartReceivesSameLeasePermitAndPreparedRunIdentity() async throws {
    let rig = try await fixture(), receipt = lease(), permit = Permit(), effects = Events()
    let input = input()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, seen, claimed, capability in
      XCTAssertEqual(claimed, receipt)
      XCTAssertEqual(run, receipt.leaseId)
      XCTAssertTrue((capability as? Permit) === permit)
      XCTAssertTrue(seen.cancellation === input.cancellation)
      try capability.withLaunch { effects.add("physical-task-session-create") }
      return .started(runId: run)
    }, fenceRoutine: { run, claimed in
      XCTAssertEqual(run, receipt.leaseId); XCTAssertEqual(claimed, receipt)
      effects.add("exact-session-exit")
    }))
    let started = try await rig.engine.arrivalRun(input, lease: receipt, permit: permit)
    XCTAssertEqual(started, .started(runId: receipt.leaseId))
    permit.allowed.value = false
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    XCTAssertEqual(effects.values, ["physical-task-session-create", "exact-session-exit"])
  }

  // Expanded cases: 6
  func testEveryImmutableLeaseFieldFencesTheExactOwnedRun() async throws {
    for field in ["leaseId", "itemId", "deviceId", "requestId", "definitionHash", "fence"] {
      let rig = try await fixture(), receipt = lease(), events = Events()
      try await installRoutine(rig, events: events)
      _ = try await rig.engine.arrivalRun(input(), lease: receipt, permit: Permit())
      do {
        try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: lease(changing: field))
        XCTFail("A different \(field) fenced another receipt")
      } catch CloudFailure.versionChanged { }
      XCTAssertEqual(events.values, ["start:" + receipt.leaseId])
      try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
      XCTAssertEqual(events.values.last, "fence:" + receipt.leaseId)
    }
  }

  // Expanded cases: 1
  func testExactRoutineReplayNeverCreatesASecondTask() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events(), capability = Permit(), request = input()
    try await installRoutine(rig, events: events)
    let first = try await rig.engine.arrivalRun(request, lease: receipt, permit: capability)
    let second = try await rig.engine.arrivalRun(request, lease: receipt, permit: capability)
    XCTAssertEqual(first, second)
    XCTAssertEqual(events.values, ["start:" + receipt.leaseId])
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
  }

  // Expanded cases: 1
  func testChangedRoutineInputCannotReuseAnAcknowledgedClaim() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events(), cancellation = BackendMCPCancellation()
    try await installRoutine(rig, events: events)
    _ = try await rig.engine.arrivalRun(input(cancellation: cancellation), lease: receipt, permit: Permit())
    do {
      _ = try await rig.engine.arrivalRun(input(stdin: "Different authorized work", cancellation: cancellation), lease: receipt, permit: Permit())
      XCTFail("An old claim started a different task")
    } catch CloudFailure.versionChanged { }
    XCTAssertEqual(events.values.count, 1)
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
  }

  // Expanded cases: 1
  func testFencingOneRunDoesNotCancelAnotherRunsSharedRequest() async throws {
    let rig = try await fixture(), first = lease(), second = lease(item: "routine-two"), events = Events()
    let requestCancellation = BackendMCPCancellation()
    try await installRoutine(rig, events: events)
    _ = try await rig.engine.arrivalRun(input(cancellation: requestCancellation), lease: first, permit: Permit())
    _ = try await rig.engine.arrivalRun(input(cancellation: requestCancellation), lease: second, permit: Permit())
    try await rig.engine.arrivalFenceRun(runId: first.leaseId, lease: first)
    XCTAssertFalse(requestCancellation.isCancelled)
    XCTAssertFalse(events.values.contains("fence:" + second.leaseId))
    try await rig.engine.arrivalFenceRun(runId: second.leaseId, lease: second)
  }

  // Expanded cases: 1
  func testLostStartReplyRetainsAssociationAndFencesPreparedRun() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, permit in
      try permit.withLaunch { events.add("created:" + run) }
      throw FixtureFailure.lostReply
    }, fenceRoutine: { run, seen in
      XCTAssertEqual(seen, receipt); events.add("confirmed:" + run)
    }))
    do { _ = try await rig.engine.arrivalRun(input(), lease: receipt, permit: Permit()); XCTFail("Lost reply became not-started") }
    catch FixtureFailure.lostReply { }
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    XCTAssertEqual(events.values, ["created:" + receipt.leaseId, "confirmed:" + receipt.leaseId])
  }

  // Expanded cases: 1
  func testFailedExitConfirmationRetainsOwnerAndAllowsExactRetry() async throws {
    let rig = try await fixture(), receipt = lease(), confirms = Flag(false), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, permit in
      try permit.withLaunch { events.add("start") }; return .started(runId: run)
    }, fenceRoutine: { _, _ in
      events.add("confirm")
      guard confirms.value else { throw FixtureFailure.unconfirmedExit }
    }))
    _ = try await rig.engine.arrivalRun(input(), lease: receipt, permit: Permit())
    do { try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt); XCTFail("Failed confirmation released ownership") }
    catch FixtureFailure.unconfirmedExit { }
    do { _ = try await rig.engine.arrivalRun(input(), lease: lease(item: receipt.itemId, changing: "leaseId"), permit: Permit()); XCTFail("Another claim overlapped") }
    catch ArrivalReceiveFailure.ownerBusy { }
    confirms.value = true
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    XCTAssertEqual(events.values, ["start", "confirm", "confirm"])
  }

  // Expanded cases: 1
  func testLateStartAfterFenceIsDrainedBeforeConfirmationReturns() async throws {
    let rig = try await fixture(), receipt = lease(), entered = Latch(), allow = Latch(), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, _ in
      await entered.open(); await allow.wait()
      events.add("late-start-settled")
      return .started(runId: run)
    }, fenceRoutine: { _, _ in events.add("fence"); await allow.open() }))
    let starting = Task { try await rig.engine.arrivalRun(self.input(), lease: receipt, permit: Permit()) }
    await entered.wait()
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    events.add("confirmed-returned")
    do { _ = try await starting.value; XCTFail("A fenced late start returned running") }
    catch is CancellationError { }
    XCTAssertEqual(events.values, ["fence", "late-start-settled", "confirmed-returned"])
  }

  // Expanded cases: 1
  func testExpiryBetweenAdmissionAndPhysicalLaunchCannotCreateATask() async throws {
    let rig = try await fixture(), receipt = lease(), entered = Latch(), resume = Latch(), permit = Permit(), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, capability in
      await entered.open(); await resume.wait()
      try capability.withLaunch { events.add("unauthorized-create") }
      return .started(runId: run)
    }, fenceRoutine: { _, _ in events.add("confirmed-absent") }))
    let launch = Task { try await rig.engine.arrivalRun(self.input(), lease: receipt, permit: permit) }
    await entered.wait(); permit.allowed.value = false; await resume.open()
    do { _ = try await launch.value; XCTFail("Expired permit created a task") }
    catch is CancellationError { }
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    XCTAssertEqual(events.values, ["confirmed-absent"])
  }

  // Expanded cases: 1
  func testNotStartedCannotBeReplayedIntoNewExecution() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events(), request = input()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { _, _, _, _ in events.add("checked"); return .notStarted },
      fenceRoutine: { _, _ in XCTFail("No process was started") }))
    let outcome = try await rig.engine.arrivalRun(request, lease: receipt, permit: Permit())
    XCTAssertEqual(outcome, .notStarted)
    do { _ = try await rig.engine.arrivalRun(request, lease: receipt, permit: Permit()); XCTFail("No-process result authorized another creation") }
    catch CloudFailure.versionChanged { }
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    XCTAssertEqual(events.values, ["checked"])
  }

  // Expanded cases: 1
  func testMissingRoutineConfirmationOwnerRefusesBeforeCreation() async throws {
    let rig = try await fixture(), events = Events()
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, _ in events.add(run); return .started(runId: run) }))
    await fails(.missingWriterLease) { _ = try await rig.engine.arrivalRun(self.input(), lease: self.lease(), permit: Permit()) }
    XCTAssertEqual(events.values, [])
  }

  // Expanded cases: 1
  func testStopDrainsOnlyManagedRoutineRunsAndNeverCallsLegacySessionStop() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events()
    try await installRoutine(rig, events: events)
    _ = try await rig.engine.arrivalRun(input(), lease: receipt, permit: Permit())
    try await rig.engine.stop()
    XCTAssertEqual(events.values, ["start:" + receipt.leaseId, "fence:" + receipt.leaseId])
    XCTAssertEqual(rig.legacy.values, [])
  }

  // Expanded cases: 1
  func testRuntimeCannotBeReplacedWhileAnOwnedRunIsUnconfirmed() async throws {
    let rig = try await fixture(), receipt = lease(), events = Events()
    try await installRoutine(rig, events: events)
    _ = try await rig.engine.arrivalRun(input(), lease: receipt, permit: Permit())
    do { try await rig.engine.installArrivalRuntimeAccess(.init()); XCTFail("An active execution owner was discarded") }
    catch ArrivalReceiveFailure.ownerBusy { }
    try await rig.engine.arrivalFenceRun(runId: receipt.leaseId, lease: receipt)
    try await rig.engine.installArrivalRuntimeAccess(.init())
  }

  // Expanded cases: 1
  func testUnactivatedHistoryRefusesRatherThanInventingEmptyInventory() async throws {
    let rig = try await fixture(), authority = BackendArrivalW5Browser.Authority(lifetime: CloudArrivalWriteLifetime(), current: {})
    await rig.store.cloudDetach()
    do { _ = try await rig.store.arrivalHistoryInventory(keyEpoch: 1, authority: authority); XCTFail("Unavailable archive became zero inventory") }
    catch CloudFailure.unavailable { }
  }

  // Expanded cases: 1
  func testActivatedSameTaskArchiveCanProveTrueZeroWithoutStartingWork() async throws {
    let rig = try await fixture(), authority = BackendArrivalW5Browser.Authority(lifetime: CloudArrivalWriteLifetime(), current: {})
    try await rig.store.cloudAttach(rig.account)
    let inventory = try await rig.store.arrivalHistoryInventory(keyEpoch: 1, authority: authority)
    XCTAssertEqual(inventory.coverage, [.init(category: .taskRun, items: 0, complete: true)])
    XCTAssertTrue(inventory.entries.isEmpty)
    XCTAssertEqual(rig.legacy.values, [])
  }

  // Expanded cases: 3
  @MainActor func testOffFreeAndAbsentNativeOwnersCannotReachTaskRuntime() async throws {
    for flags in [(false, true, true), (true, false, true), (true, true, false)] {
      let context = try await ArrivalB10CompositionTests.Fixture(enabled: flags.0, entitled: flags.1, hasOwners: flags.2)
      let fence = BackendArrivalW6Background.Fence(account: context.context.shared.lifetime,
        local: CloudArrivalWriteLifetime(), current: {})
      do { _ = try await NativeArrivalB8Background.make(context.context, fence: fence); XCTFail("Inactive background assembled execution") }
      catch BackendArrivalB8Failure.ownerUnavailable { }
      XCTAssertFalse(FileManager.default.fileExists(atPath: context.directory.appendingPathComponent("tasks/task-runs.json").path))
      try await context.close()
    }
  }

  // Expanded cases: 1
  func testLegacyUnstartedEngineCannotLaunchThroughArrival() async throws {
    let rig = try await fixture(), events = Events()
    try await rig.engine.stop()
    try await installRoutine(rig, events: events)
    do { _ = try await rig.engine.arrivalRun(input(), lease: lease(), permit: Permit()); XCTFail("Stopped legacy owner created work") }
    catch let error as NativeRPCError { XCTAssertEqual(error.code, "not-started") }
    XCTAssertEqual(events.values, [])
  }

  // Expanded cases: 2
  func testSeatLeaseCancellationKeepsConfigurationAndNeverUsesLegacyEffects() async throws {
    for revokeAccount in [true, false] {
      let rig = try await fixture(), events = Events()
      let entry = try await admitSeat(rig)
      await rig.config.setHistoryRetirement { _ in events.add("legacy-history") }
      await rig.config.setAgentRemoved { _ in events.add("legacy-lead") }
      if revokeAccount { rig.accountLifetime.invalidate() } else { rig.attachment.invalidate() }
      do {
        try await rig.config.arrivalDeleteAgents(["fixture-seat"], actor: actor(), expected: [entry], lease: rig.lease, notify: true)
        XCTFail("A retired account or attachment removed a seat")
      } catch is CancellationError { }
      let current = try await rig.config.agent("fixture-seat")
      XCTAssertNotNil(current)
      XCTAssertEqual(current?["instructions"].string, "Retain these original seat instructions.")
      XCTAssertEqual(events.values, [])
      // Reading and then saving proves the actual AGS barrier was released on failure.
      _ = try await rig.config.saveAgent(.object([.init("id", .string("another-seat")),
        .init("name", .string("Another fixture seat")), .init("provider", .string("claude"))]))
    }
  }

  // Expanded cases: 1
  func testWrongSeatOriginalCannotReachLeadOrHistoryEffect() async throws {
    let rig = try await fixture(), entry = try await admitSeat(rig), events = Events()
    await rig.config.setHistoryRetirement { _ in events.add("history") }
    await rig.config.setAgentRemoved { _ in events.add("lead") }
    let wrong = ArrivalEntry(kind: entry.kind, recordId: entry.recordId, projectId: entry.projectId, rootId: entry.rootId,
      versionId: UUID().uuidString.lowercased(), parents: entry.parents, originDeviceId: entry.originDeviceId,
      modifiedAt: entry.modifiedAt, storageClass: entry.storageClass, keyEpoch: entry.keyEpoch, platforms: entry.platforms,
      payloadType: entry.payloadType, payload: entry.payload, rawBytes: entry.rawBytes, rawSha256: entry.rawSha256, slices: entry.slices)
    do {
      try await rig.config.arrivalDeleteAgents(["fixture-seat"], actor: actor(), expected: [wrong], lease: rig.lease, notify: true)
      XCTFail("An unknown original reached seat removal")
    } catch CloudFailure.versionChanged { }
    let current = try await rig.config.agent("fixture-seat")
    XCTAssertNotNil(current)
    XCTAssertEqual(events.values, [])
  }

  // Expanded cases: 1
  func testLegacySeatRemovalStillPerformsHistoryAndLeadEffectsExactlyOnce() async throws {
    let rig = try await fixture(), events = Events()
    _ = try await admitSeat(rig)
    await rig.config.setHistoryRetirement { id in events.add("history:" + id) }
    await rig.config.setAgentRemoved { id in events.add("lead:" + id) }
    try await rig.config.removeAgent("fixture-seat", deletedBy: actor())
    let current = try await rig.config.agent("fixture-seat")
    XCTAssertNil(current)
    XCTAssertEqual(events.values, ["history:fixture-seat", "lead:fixture-seat"])
  }

  // Expanded cases: 1
  func testIncompleteHistoryRootCannotBecomeTrueZero() async throws {
    let rig = try await fixture(), authority = BackendArrivalW5Browser.Authority(lifetime: CloudArrivalWriteLifetime(), current: {})
    try await rig.store.cloudAttach(rig.account)
    let persistence = try BackendTaskPersistence(directory: rig.root.appendingPathComponent("tasks"), ownership: .exclusive)
    try persistence.writeBytes(BackendTaskStore.runsFile, data: Data("{torn-history".utf8))
    do {
      _ = try await rig.store.arrivalHistoryInventory(keyEpoch: 1, authority: authority)
      XCTFail("Unreadable original task history became a complete zero")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "malformed") }
  }

  // Expanded cases: 1
  func testStopCancelsAndDrainsItsExactInFlightRemovalStage() async throws {
    let rig = try await fixture(), entered = Latch(), events = Events()
    let row = try task(process: "queued", assignee: "hoot"), entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeHoot: { _, authority in
      try authority.withMutation { events.add("reserved") }
      await entered.open()
      do {
        try await BackendTaskClockContext.withClock(FrozenClock()) {
          try await BackendTaskClockContext.sleep(milliseconds: 1_000)
        }
      } catch is CancellationError { events.add("drained"); throw CancellationError() }
    }, commitRemoval: { _, _ in events.add("late-commit"); XCTFail("Stopped removal committed") }))
    let removal = Task { try await rig.engine.arrivalRemove(entry, actor: self.actor(), lease: rig.lease) }
    await entered.wait()
    try await rig.engine.stop()
    do { try await removal.value; XCTFail("Stopped stage completed removal") }
    catch is CancellationError { }
    XCTAssertEqual(events.values, ["reserved", "drained"])
    XCTAssertEqual(rig.legacy.values, [])
    let retained = try await rig.store.byID(row.id)
    XCTAssertEqual(retained, row)
  }

  // Expanded cases: 1
  func testCancellationOfOneRemovalDoesNotReachAnotherTaskOrSharedHootChain() async throws {
    let rig = try await fixture(), entered = Latch(), events = Events()
    let row = try task(process: "queued", assignee: "hoot"), entry = try await admit(row, rig: rig)
    let unrelated = try BackendTaskRecord(row.value.setting("id", .string("local:unrelated"))
      .setting("externalTaskId", .string("unrelated")).setting("title", .string("Unrelated waiting work")))
    let other = try await rig.store.put(unrelated.value, now: true)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeHoot: { seen, authority in
      XCTAssertEqual(seen.id, row.id)
      try authority.withMutation { events.add("one-task") }
      await entered.open()
      try await BackendTaskClockContext.withClock(FrozenClock()) {
        try await BackendTaskClockContext.sleep(milliseconds: 1_000)
      }
    }, commitRemoval: { _, _ in XCTFail("Cancelled request committed") }))
    let removal = Task { try await rig.engine.arrivalRemove(entry, actor: self.actor(), lease: rig.lease) }
    await entered.wait(); removal.cancel()
    do { try await removal.value; XCTFail("Cancelled removal completed") }
    catch is CancellationError { }
    let retainedOther = try await rig.store.byID(other.id)
    XCTAssertEqual(retainedOther, other)
    XCTAssertEqual(events.values, ["one-task"])
    XCTAssertEqual(rig.legacy.values, [])
  }

  // Expanded cases: 1
  func testRuntimeReplacementCannotDetachAReservedRemoval() async throws {
    let rig = try await fixture(), entered = Latch()
    let row = try task(process: "queued", assignee: "hoot"), entry = try await admit(row, rig: rig)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeHoot: { _, _ in
      await entered.open()
      try await BackendTaskClockContext.withClock(FrozenClock()) {
        try await BackendTaskClockContext.sleep(milliseconds: 1_000)
      }
    }, commitRemoval: { _, _ in XCTFail("Cancelled removal committed") }))
    let removal = Task { try await rig.engine.arrivalRemove(entry, actor: self.actor(), lease: rig.lease) }
    await entered.wait()
    do { try await rig.engine.installArrivalRuntimeAccess(.init()); XCTFail("Reserved writer was replaced") }
    catch ArrivalReceiveFailure.ownerBusy { }
    removal.cancel()
    do { try await removal.value; XCTFail("Cancelled removal completed") }
    catch is CancellationError { }
    try await rig.engine.installArrivalRuntimeAccess(.init())
  }

  // Expanded cases: 1
  func testForeignVerifiedPublicationRefusesBeforeExecutionOwnerAccess() async throws {
    let rig = try await fixture(), row = try task(), events = Events()
    let entry = try await admit(row, rig: rig)
    let deletion = try BackendArrivalW8Delete.publication([entry], scope: .everywhere, actor: actor())
    let verified = try await ArrivalB9Fixtures.verified(deletion.entries, intent: deletion.intent)
    try await rig.engine.installArrivalRuntimeAccess(.init(removeSession: { _, _ in events.add("session") },
      removeHoot: { _, _ in events.add("hoot") }, commitRemoval: { _, _ in events.add("record") },
      validatePublication: { index in
        guard index.isForAccount(ArrivalB9Fixtures.otherSubject) else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      }))
    await fails(.invalidHistory) {
      try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
        try await rig.engine.arrivalRemove(XCTUnwrap(deletion.entries.first), actor: self.actor(), lease: rig.lease)
      }
    }
    XCTAssertEqual(events.values, [])
    let current = try await rig.store.byID(row.id)
    XCTAssertEqual(current, row)
  }

  private struct Rig: Sendable {
    let root: URL
    let store: BackendTaskStore
    let config: BackendTaskConfiguration
    let goals: BackendGoalStore
    let engine: BackendTaskEngine
    let account: CloudBrainAgentsAccount
    let graph: CloudBrainAgentsStore
    let accountLifetime = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let legacy: Events
    var lease: BackendArrivalW8Delete.Lease { .init(account: accountLifetime, attachment: attachment) }
  }

  private func fixture() async throws -> Rig {
    let root = Bundle(for: ArrivalG73Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g73-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = BackendTaskStore(persistence: try .init(directory: root.appendingPathComponent("tasks"), ownership: .exclusive))
    let config = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("profiles"), ownership: .exclusive),
      creatorHistoryURL: root.appendingPathComponent("synthetic-empty-log.jsonl"))
    let goals = BackendGoalStore(persistence: try .init(directory: root.appendingPathComponent("goals"), ownership: .exclusive))
    let legacy = Events()
    let access = BackendTaskSessionAccess(readiness: .ready, sessions: { [] }, start: { _, _, _, _, _ in
      legacy.add("start"); throw FixtureFailure.unexpectedNativeEffect
    }, send: { _, _ in legacy.add("send") }, stop: { _ in legacy.add("stop") },
      setControl: { _, _, _ in legacy.add("control") }, check: { _, _ in
        legacy.add("check"); return (false, "synthetic")
      }, tellHoot: { _ in legacy.add("hoot") })
    let engine = try BackendTaskEngine(store: store, configuration: config, goals: goals, access: access,
      workspace: { _ in throw FixtureFailure.unexpectedNativeEffect }, problem: { _ in })
    try await engine.start()
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "a", count: 64), deviceID: ArrivalB9Fixtures.device)
    let graph = try CloudBrainAgentsStore(directory: account.directory(owner: root, namespace: "records"),
      account: account, clock: .init(read: { 100 }))
    try store.recordDeletes.bind(store: graph, account: account)
    try await store.cloudAttach(account)
    addTeardownBlock {
      try await engine.stop()
      try FileManager.default.removeItem(at: root)
    }
    let rig = Rig(root: root, store: store, config: config, goals: goals, engine: engine,
      account: account, graph: graph, legacy: legacy)
    try await store.arrivalActivate(account: account, keyEpoch: 1, lifetime: rig.accountLifetime, enabled: { true })
    return rig
  }

  private func admit(_ supplied: BackendTaskRecord, rig: Rig) async throws -> ArrivalEntry {
    let saved = try await BackendTaskClockContext.withClock(FrozenClock()) {
      try await rig.store.put(supplied.value, now: true)
    }
    // Actual task persistence supplies the original row; actual merge graph supplies its revision.
    let exported = try await rig.store.arrivalExportRow(saved.value)
    let shared = BackendCloudKindsTasks.shared(exported, place: "tasks", projects: [], everywhere: true, own: rig.account.deviceID)
    let entity = BackendCloudKindsTasks.kind.entity(saved.id)
    let revision = try XCTUnwrap(rig.graph.capture(.init(domain: "tasks", entity: entity), local: shared,
      table: BackendCloudKindsTasks.table, opId: UUID().uuidString.lowercased(), device: rig.account.deviceID, baseline: false))
    let payload = CloudValue(revision.version.payload())
    let operation = CloudOperation(v: 1, opId: revision.opId, originDevice: revision.node.device, domain: "tasks",
      entityId: entity, revision: revision.opId, parents: revision.parents, kind: .put,
      source: .init(sourceId: BackendCloudKindsTasks.sourceID, recordId: entity), createdAt: revision.time,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
    let links = try BackendTaskArrivalLinks.read(exported)
    let source = try BackendArrivalRecords.tasks(owner: rig.store, account: rig.account, projects: nil, keyEpoch: 1,
      links: { _ in links }, place: { _, _ in throw FixtureFailure.unexpectedNativeEffect })
    let entry = try source.entry(operation)
    try rig.store.recordDeletes.arrivalRemember([entry], lease: rig.lease)
    return entry
  }

  private func admitSeat(_ rig: Rig) async throws -> ArrivalEntry {
    _ = try await rig.config.saveAgent(.object([.init("id", .string("fixture-seat")),
      .init("name", .string("Fixture seat")), .init("provider", .string("claude")),
      .init("instructions", .string("Retain these original seat instructions."))]))
    try rig.config.recordDeletes.bind(store: rig.graph, account: rig.account)
    let owner = BackendCloudLeanAgents(config: rig.config)
    let records = try await owner.cloudRecords()
    let entity = "agent:fixture-seat", local = try XCTUnwrap(records[entity])
    let revision = try XCTUnwrap(rig.graph.capture(.init(domain: "agents", entity: entity), local: local,
      table: BackendCloudLeanAgents.agentKind.table, opId: UUID().uuidString.lowercased(), device: rig.account.deviceID, baseline: false))
    let payload = CloudValue(revision.version.payload())
    let operation = CloudOperation(v: 1, opId: revision.opId, originDevice: revision.node.device, domain: "agents", entityId: entity,
      revision: revision.opId, parents: revision.parents, kind: .put,
      source: .init(sourceId: "task-config-agents", recordId: "fixture-seat"), createdAt: revision.time,
      payload: payload, payloadHash: CloudSyncBytes.hash(try CloudWire.canonical(payload)))
    let source = try BackendArrivalRecords.seats(owner: rig.config, account: rig.account, keyEpoch: 1)
    let entry = try source.entry(operation)
    try rig.config.recordDeletes.arrivalRemember([entry], lease: rig.lease)
    return entry
  }

  private func removal(_ entry: ArrivalEntry, row: BackendTaskRecord, rig: Rig,
    lease: BackendArrivalW8Delete.Lease? = nil, by: CloudDeleteActor? = nil) throws -> BackendArrivalTaskRemovalAuthority {
    let originals = entry.removed == nil ? [entry] : try rig.store.recordDeletes.arrivalOriginals().filter { entry.parents.contains($0.versionId) }
    return try .init(entry: entry, expected: row, actor: by ?? actor(), lease: lease ?? rig.lease,
      originals: originals, ledger: rig.store.recordDeletes)
  }
  private func task(process: String = "idle", session: String? = nil, assignee: String = "human") throws -> BackendTaskRecord {
    try .init(.object([.init("id", .string("local:fixture")), .init("keyId", .string("local")),
      .init("externalTaskId", .string("fixture")), .init("local", .bool(true)), .init("title", .string("Fixture task")),
      .init("instructions", .string("Synthetic work; never launched")), .init("process", .string(process)),
      .init("sessionId", session.map(NativeRPCValue.string) ?? .null), .init("goalId", .string("goal-fixture")),
      .init("seatSession", .null), .init("agoptRunID", .string("run-fixture")),
      .init("hootTurnOpen", .bool(assignee == "hoot")), .init("assignee", BackendTaskLocalService.assignment(assignee, kind: assignee)),
      .init("crmStatus", .string("To-Do")), .init("project", .string("")), .init("createdAt", .number(1)),
      .init("updatedAt", .number(100)), .init("notes", .array([.object([.init("id", .string("original-note")),
        .init("text", .string("Keep the original comment")), .init("at", .number(1)), .init("by", .string("me"))])]))]))
  }
  private func actor(group: String = ArrivalB9Fixtures.group) -> CloudDeleteActor { ArrivalB9Fixtures.actor(by: .ai, group: group) }
  private func lease(item: String = "routine-one", changing field: String? = nil) -> BackendArrivalBackgroundLeaseV2 {
    let id = item == "routine-one" ? "60000000-0000-4000-8000-000000000001" : "60000000-0000-4000-8000-000000000002"
    return .init(leaseId: field == "leaseId" ? UUID().uuidString.lowercased() : id,
      itemId: field == "itemId" ? "different-item" : item,
      deviceId: field == "deviceId" ? UUID().uuidString.lowercased() : ArrivalB9Fixtures.device,
      requestId: field == "requestId" ? UUID().uuidString.lowercased() : ArrivalB9Fixtures.request,
      definitionHash: String(repeating: field == "definitionHash" ? "b" : "a", count: 64), fence: field == "fence" ? "2" : "1")
  }
  private func input(stdin: String = "Synthetic routine", cancellation: BackendMCPCancellation = .init()) -> BackendRoutinesLaunchInput {
    .init(command: "/synthetic/never-executed", args: ["--fixture"], cwd: "/synthetic/project", env: ["FIXTURE": "1"],
      stdin: stdin, cancellation: cancellation, timeoutMs: 1_000)
  }
  private func installRoutine(_ rig: Rig, events: Events) async throws {
    try await rig.engine.installArrivalRuntimeAccess(.init(startRoutine: { run, _, _, permit in
      try permit.withLaunch { events.add("start:" + run) }; return .started(runId: run)
    }, fenceRoutine: { run, _ in events.add("fence:" + run) }))
  }
  private func fails(_ expected: BackendArrivalW8Delete.Failure, operation: () async throws -> Void) async {
    do { try await operation(); XCTFail("Expected \(expected)") }
    catch let error as BackendArrivalW8Delete.Failure { XCTAssertEqual(error, expected) }
    catch { XCTFail("Unexpected error type: \(type(of: error))") }
  }

  private struct FrozenClock: BackendDeckCoreEventsClock {
    func now() -> Double { 100 }
    func schedule(after milliseconds: Double, _ run: @escaping @Sendable () -> Void) -> UUID { UUID() }
    func cancel(_ handle: UUID) { }
  }
  private enum FixtureFailure: Error { case lostReply, unconfirmedExit, unexpectedNativeEffect }
  private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [String] = []
    var values: [String] { lock.withLock { rows } }
    func add(_ value: String) { lock.withLock { rows.append(value) } }
  }
  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
      get { lock.withLock { stored } }
      set { lock.withLock { stored = newValue } }
    }
    func withPermit<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard stored else { throw CancellationError() }
        return try operation()
      }
    }
  }
  private final class Permit: BackendArrivalBackgroundLaunchPermit, Sendable {
    let allowed = Flag(true)
    func withLaunch<T>(_ operation: () throws -> T) throws -> T {
      try allowed.withPermit(operation)
    }
  }
  private actor Latch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if opened { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
      guard !opened else { return }
      opened = true
      let ready = waiters; waiters.removeAll()
      for waiter in ready { waiter.resume() }
    }
  }
  private final class LegacyExecutor: BackendTaskExecuting, Sendable {
    let events = Events()
    func accept(_ id: String) { events.add("accept") }
    func reassign(_ id: String, assignee: NativeRPCValue) { events.add("reassign") }
    func reply(_ id: String, text: String) { events.add("reply") }
    func cancel(_ id: String, reason: String) { events.add("cancel") }
  }
}
