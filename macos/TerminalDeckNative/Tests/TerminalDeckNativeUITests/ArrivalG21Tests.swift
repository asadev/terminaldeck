import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Write-only owner tests. All stores, move receipts, transports and keys are synthetic and scratch-only.
final class ArrivalG21Tests: XCTestCase, @unchecked Sendable {
  func testActualPollDrainPrecedesAliasAndOneReaderResumes() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    await f.engine.start()
    await f.transport.waitForPoll(1)
    let alias = G21Latch()
    let move = Task {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { local in
        XCTAssertEqual(local, G21Fixture.localID)
        let active = await f.transport.activePolls
        XCTAssertEqual(active, 0)
        await alias.open()
      }
    }
    await f.transport.releasePoll()
    try await move.value
    await alias.wait()
    await f.transport.waitForPoll(2)
    let peak = await f.transport.peakPolls
    XCTAssertEqual(peak, 1)
    let readers = await f.engine.readHere()
    XCTAssertEqual(readers, [f.agent.id])
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testNonCooperativePollCannotBeMistakenForCancellationReceipt() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    await f.engine.start()
    await f.transport.waitForPoll(1)
    let called = G21Count()
    let move = Task {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
    }
    // The mover's look is a real synthetic owner gate, not a timing guess.
    await f.service.waitForLook(1)
    let before = await called.value
    XCTAssertEqual(before, 0)
    await f.transport.releasePoll()
    try await move.value
    let after = await called.value
    XCTAssertEqual(after, 1)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testDirectSendStageDrainsBeforeAlias() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let sending = Task { try await f.engine.send(f.agent.id, text: "Synthetic message") }
    await f.transport.sendEntered.wait()
    let called = G21Count()
    let move = Task {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in
        let active = await f.transport.activeSends
        XCTAssertEqual(active, 0)
        await called.add()
      }
    }
    await f.service.waitForLook(1)
    let before = await called.value
    XCTAssertEqual(before, 0)
    await f.transport.releaseSend()
    _ = await sending.result
    try await move.value
    let after = await called.value
    XCTAssertEqual(after, 1)
    await f.engine.stop()
  }

  func testActualLinkDrainWaitsForWatchAndOutbox() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let link = BackendWhatsAppLink(agentID: f.agent.id, key: G21Fixture.key,
      transport: f.transport, receivers: f.receiver, clock: .init(now: { Date(timeIntervalSince1970: 50) },
        sleep: { seconds in await f.receiver.sleep(seconds) }),
      read: { f.agent }, update: { _ in }, stopped: { _ in })
    // Populate the actual link target through the normal inbound path before the watch starts.
    await link.take(.init(id: "synthetic-inbound", from: G21Fixture.creator,
      timestamp: Date(timeIntervalSince1970: 50), kind: .text, text: "Synthetic input"))
    await f.receiver.holdTurn()
    await link.start()
    await f.transport.waitForPoll(1)
    await f.receiver.turnEntered.wait()
    await link.send("Synthetic answer", to: G21Fixture.creator)
    await f.transport.sendEntered.wait()
    let done = G21Count()
    let drain = Task { try await link.arrivalDrain(); await done.add() }
    await f.transport.releasePoll()
    await f.transport.releaseSend()
    let before = await done.value
    XCTAssertEqual(before, 0)
    await f.receiver.releaseTurn()
    try await drain.value
    let running = await link.isRunning
    let after = await done.value
    XCTAssertFalse(running)
    XCTAssertEqual(after, 1)
  }

  func testSettingsOriginalParentsAuthorAndStampAreNotChatTime() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let original = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    XCTAssertEqual(original.versionID, G21Fixture.settingID)
    XCTAssertEqual(original.parents, [G21Fixture.parentID])
    XCTAssertEqual(original.author, G21Fixture.originalDevice)
    XCTAssertEqual(original.stamp.time, 42)
    XCTAssertNotEqual(original.stamp.time, f.chat.modifiedAt)
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    let entry = await f.mover.entry(ref: G21Fixture.ref)
    XCTAssertEqual(entry?.arrivalHandoffs?.first?.originals, [original])
    XCTAssertEqual(entry?.arrivalHandoffs?.first?.verified, true)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testCreatorOffsetKeysAndSendingSurviveExactSettingsCommit() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    let moved = try await f.settings.arrivalReadBack(f.agent.id)
    let key = try await f.keys.key(f.agent.id)
    XCTAssertEqual(moved.creator, f.agent.creator)
    XCTAssertEqual(moved.offset, 9_007_199_254_740_993)
    XCTAssertEqual(moved.keyID, f.agent.keyID)
    XCTAssertEqual(moved.sending, false)
    XCTAssertEqual(moved.addedAt, f.agent.addedAt)
    XCTAssertEqual(moved.lastMessageAt, f.agent.lastMessageAt)
    XCTAssertEqual(key, G21Fixture.key)
    XCTAssertEqual(moved.receiver, .session(id: G21Fixture.localID, name: "Original receiver name"))
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testCombinedW3W4UsesIdenticalAlreadyHeldAccount() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let w3 = BackendArrivalW3Keys.MutationAuthority(account: f.authority.lifetime, attachment: .init())
    var changed = f.agent
    changed.sending = true
    try await BackendArrivalW3Keys.$mutationAuthority.withValue(w3) {
      try await f.settings.arrivalCompareAndSave(changed, expecting: f.agent, authority: f.authority)
    }
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read.sending, true)
  }

  func testCompoundAccountAndBothAttachmentsCancelAtFinalWriter() async throws {
    // Three expanded cases: account, W3 attachment, W4 attachment.
    for retired in ["account", "w3", "w4"] {
      let f = try await G21Fixture.make()
      defer { f.remove() }
      let attachment = CloudArrivalWriteLifetime()
      let w3 = BackendArrivalW3Keys.MutationAuthority(account: f.authority.lifetime, attachment: attachment)
      if retired == "account" { f.authority.lifetime.invalidate() }
      if retired == "w3" { attachment.invalidate() }
      if retired == "w4" { f.authority.stop() }
      var changed = f.agent
      changed.sending = true
      do {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(w3) {
          try await f.settings.arrivalCompareAndSave(changed, expecting: f.agent, authority: f.authority)
        }
        XCTFail("Retired authority reached settings")
      } catch is CancellationError {}
      let read = try await f.settings.arrivalReadBack(f.agent.id)
      XCTAssertEqual(read, f.agent)
    }
  }

  func testWrongCombinedAccountCannotWrite() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let wrong = BackendArrivalW3Keys.MutationAuthority(account: .init(), attachment: .init())
    var changed = f.agent
    changed.sending = true
    do {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(wrong) {
        try await f.settings.arrivalCompareAndSave(changed, expecting: f.agent, authority: f.authority)
      }
      XCTFail("A different W3 account was accepted")
    } catch BackendArrivalAppChats.Failure.ownerConflict {}
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, f.agent)
  }

  func testWrongAccountRefusesBeforeMoveReceiptOrAlias() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let wrong = BackendArrivalW4AI.Authority(subject: String(repeating: "b", count: 64),
      deviceId: G21Fixture.device, lifetime: .init(), check: {})
    let called = G21Count()
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: wrong) { _ in await called.add() }
      XCTFail("Wrong account")
    } catch BackendArrivalB6Unavailable.originalRevision {}
    let callbacks = await called.value
    let looks = await f.service.looks
    XCTAssertEqual(callbacks, 0)
    XCTAssertEqual(looks, 0)
  }

  func testWrongServiceReceiptsNeverReachAlias() async throws {
    // Five expanded receipt cases; none is an accepted empty answer.
    for mode in ["wrong-ref", "wrong-session", "wrong-move", "other-owner", "pending"] {
      let f = try await G21Fixture.make()
      defer { f.remove() }
      await f.service.setMode(mode)
      let called = G21Count()
      do {
        try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
        XCTFail("Invalid receipt")
      } catch BackendArrivalB6Unavailable.sessionMoveOwnership {}
      let callbacks = await called.value
      let read = try await f.settings.arrivalReadBack(f.agent.id)
      XCTAssertEqual(callbacks, 0)
      XCTAssertEqual(read, f.agent)
    }
  }

  func testCancelledMoveJournalDoesNotTransferAlias() async throws {
    let f = try await G21Fixture.make(step: .cancelled)
    defer { f.remove() }
    let called = G21Count()
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
      XCTFail("Cancelled move")
    } catch BackendArrivalB6Unavailable.sessionMoveOwnership {}
    let callbacks = await called.value
    XCTAssertEqual(callbacks, 0)
  }

  func testAccountRevokedInAliasCannotCommitSettings() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in f.authority.lifetime.invalidate() }
      XCTFail("Revoked account committed")
    } catch is CancellationError {}
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, f.agent)
    let readers = await f.engine.readHere()
    XCTAssertTrue(readers.isEmpty)
  }

  func testW4StopInAliasCannotCommitSettings() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in f.authority.stop() }
      XCTFail("Stopped attachment committed")
    } catch is CancellationError {}
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, f.agent)
  }

  func testEngineStopInAliasCannotReviveAReader() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await f.engine.stop() }
      XCTFail("Stopped engine committed")
    } catch is CancellationError {}
    let readers = await f.engine.readHere()
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertTrue(readers.isEmpty)
    XCTAssertEqual(read, f.agent)
  }

  func testTaskCancellationWhileDrainingDoesNotRunAlias() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    await f.engine.start()
    await f.transport.waitForPoll(1)
    let called = G21Count()
    let move = Task {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
    }
    await f.service.waitForLook(1)
    move.cancel()
    await f.transport.releasePoll()
    do { try await move.value; XCTFail("Cancelled move returned success") } catch is CancellationError {}
    let callbacks = await called.value
    let readers = await f.engine.readHere()
    XCTAssertEqual(callbacks, 0)
    XCTAssertTrue(readers.isEmpty)
    await f.engine.stop()
  }

  func testLocalAliasReadbackIsIndependentOfCallbackReturn() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await f.service.loseLocal() }
      XCTFail("A missing alias was verified")
    } catch BackendArrivalAppChats.Failure.ownerVerification {}
    let entry = await f.mover.entry(ref: G21Fixture.ref)
    XCTAssertEqual(entry?.arrivalHandoffs?.first?.verified, false)
    await f.engine.stop()
  }

  func testCallbackFailureLeavesDurablePendingOriginalAndNoReader() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in throw G21Error.injected }
      XCTFail("Callback failed")
    } catch G21Error.injected {}
    let disk = try JSONDecoder().decode([String: BackendCloudSessionMoveEntry].self, from: Data(contentsOf: f.journal))
    let saved = disk[G21Fixture.ref]?.arrivalHandoffs?.first
    XCTAssertEqual(saved?.verified, false)
    XCTAssertEqual(saved?.originals.first?.versionID, G21Fixture.settingID)
    let readers = await f.engine.readHere()
    XCTAssertTrue(readers.isEmpty)
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, f.agent)
  }

  func testCallbackFailureCanRetrySameDurableOriginalWithoutSecondOwner() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do { try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in throw G21Error.injected } }
    catch G21Error.injected {}
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    let entries = await f.mover.entries
    XCTAssertEqual(entries.count, 1)
    XCTAssertEqual(entries[G21Fixture.ref]?.arrivalHandoffs?.count, 1)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testConcurrentMoveCannotEnterAliasTwice() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let entered = G21Latch(), release = G21Latch()
    let first = Task {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await entered.open(); await release.wait() }
    }
    await entered.wait()
    let second = G21Count()
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await second.add() }
      XCTFail("Duplicate transaction")
    } catch BackendArrivalAppChats.Failure.ownerConflict {}
    await release.open()
    try await first.value
    let count = await second.value
    XCTAssertEqual(count, 0)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testOrdinaryReceiverEditCannotCrossHeldMove() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in
      // A distinct task does not inherit the private internal settings handoff capability.
      do { try await f.engine.setReceiver(f.agent.id, .hoot); XCTFail("Edit crossed move") } catch BackendArrivalAppChats.Failure.ownerConflict {}
    }
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read.receiver, .session(id: G21Fixture.localID, name: "Original receiver name"))
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testUnversionedSettingsAreUnknownRatherThanAChatRevision() async throws {
    let f = try await G21Fixture.make(original: false)
    defer { f.remove() }
    let called = G21Count()
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
      XCTFail("Unknown settings provenance")
    } catch BackendArrivalB6Unavailable.originalRevision {}
    let callbacks = await called.value
    XCTAssertEqual(callbacks, 0)
  }

  func testWrongSettingsOriginalCannotOverwriteCurrentChoice() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let original = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    var newer = f.agent
    newer.receiver = .hoot
    let chosen = newer
    try await f.settings.save(chosen)
    var moved = f.agent
    moved.receiver = .session(id: G21Fixture.localID, name: "Same chat")
    let target = moved
    // Exercise the wrong original INSIDE an actual move capability, so a missing capability
    // cannot accidentally satisfy this negative test.
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in
      do {
        try await f.settings.arrivalMove(target, expecting: original, keys: f.keys, authority: f.authority)
        XCTFail("Stale original")
      } catch BackendArrivalAppChats.Failure.ownerConflict {}
    }
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, chosen)
    await f.engine.stop()
  }

  func testWinningSettingsIgnoreChatClockAndPreserveNewChoice() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    var newer = f.agent
    newer.receiver = .hoot
    newer.sending = true
    try await f.settings.save(newer)
    let winner = try await f.settings.arrivalWinningRecord(f.agent, modifiedAt: Int64.max)
    XCTAssertEqual(winner, newer)
  }

  func testMalformedAndMissingSettingsAreNotZeroInventory() async throws {
    // Two expanded cases: unreadable/damaged value and a missing root file.
    for missing in [true, false] {
      let f = try await G21Fixture.make()
      defer { f.remove() }
      let file = f.root.appendingPathComponent("settings.json")
      if missing { try FileManager.default.removeItem(at: file) }
      else { try Data("invalid-settings".utf8).write(to: file) }
      do {
        _ = try await f.settings.arrivalSessionRecords(G21Fixture.session, authority: f.authority)
        XCTFail("Failed inventory was empty success")
      } catch {}
    }
  }

  func testCompleteEmptyWhatsAppInventoryStillChecksRealMove() async throws {
    let f = try await G21Fixture.make(empty: true)
    defer { f.remove() }
    let called = G21Count()
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await called.add() }
    let callbacks = await called.value
    let looks = await f.service.looks
    XCTAssertEqual(callbacks, 1)
    XCTAssertEqual(looks, 2)
    XCTAssertTrue(f.chat.identity.whatsapp.isEmpty)
    await f.engine.stop()
  }

  func testOmittedAttachedAgentRefusesIncompleteInventory() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let omitted = try G21Fixture.chat([])
    do {
      try await f.engine.arrivalWithMove(omitted, authority: f.authority) { _ in XCTFail("Incomplete alias") }
      XCTFail("Missing attached profile was ignored")
    } catch BackendArrivalAppChats.Failure.incompleteInventory {}
    let looks = await f.service.looks
    XCTAssertEqual(looks, 0)
  }

  func testAbsentBindingIsInertForOffFreeAndLegacyAssemblies() async throws {
    // Three expanded assembly states use the unchanged legacy initializer and do not supply an Arrival owner.
    for _ in ["off", "free", "legacy"] {
      let f = try await G21Fixture.make(bind: false)
      defer { f.remove() }
      do {
        try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in XCTFail("Absent owner") }
        XCTFail("Absent owner fabricated")
      } catch BackendArrivalB6Unavailable.sessionMoveOwnership {}
      let looks = await f.service.looks
      let readers = await f.engine.readHere()
      XCTAssertEqual(looks, 0)
      XCTAssertTrue(readers.isEmpty)
    }
  }

  func testSettingsStoreCannotBindASecondAccountGraph() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let other = BackendArrivalW4AI.Authority(subject: String(repeating: "b", count: 64),
      deviceId: G21Fixture.device, lifetime: .init(), check: {})
    do { try await f.settings.arrivalBind(kinds: f.kinds, authority: other); XCTFail("Second graph binding") } catch BackendArrivalAppChats.Failure.ownerConflict {}
    let read = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    XCTAssertEqual(read.versionID, G21Fixture.settingID)
  }

  func testFinalMutationCapabilityCannotEscapeCallback() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let release = G21Latch(), escaped = G21Count()
    let taskBox = G21TaskBox()
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in
      let child = Task {
        await release.wait()
        do { try BackendCloudSessionMove.withCurrentArrivalMutation {}; await escaped.add() } catch is CancellationError {}
        catch { XCTFail("Unexpected mutation error: \(error)") }
      }
      await taskBox.set(child)
    }
    await release.open()
    await taskBox.finish()
    let committed = await escaped.value
    XCTAssertEqual(committed, 0)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testJournalReopenRetainsExactPendingOriginal() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do { try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in throw G21Error.injected } }
    catch G21Error.injected {}
    let reopened = BackendCloudSessionMove(ports: f.ports, file: f.journal, autoStart: false)
    let original = await reopened.entry(ref: G21Fixture.ref)?.arrivalHandoffs?.first?.originals.first
    XCTAssertEqual(original?.parents, [G21Fixture.parentID])
    XCTAssertEqual(original?.stamp.time, 42)
    XCTAssertEqual(original?.record.offset, f.agent.offset)
  }

  func testServiceOwnerChangeAfterAliasIsNotVerified() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await f.service.setMode("other-owner") }
      XCTFail("Changed service owner")
    } catch BackendArrivalB6Unavailable.sessionMoveOwnership {}
    let verified = await f.mover.entry(ref: G21Fixture.ref)?.arrivalHandoffs?.first?.verified
    XCTAssertEqual(verified, false)
    await f.engine.stop()
  }

  func testCompletedReplayKeepsAdvancedCursorAndNewSendingChoice() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    await f.transport.releasePoll()
    var advanced = try await f.settings.arrivalReadBack(f.agent.id)
    advanced.offset = (advanced.offset ?? 0) + 10
    advanced.sending = true
    try await f.settings.save(advanced)
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    let entry = await f.mover.entry(ref: G21Fixture.ref)
    XCTAssertEqual(read, advanced)
    XCTAssertEqual(entry?.arrivalHandoffs?.count, 1)
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testConcurrentSettingsChoiceWinsInsteadOfOldMove() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    var chosen = f.agent
    chosen.receiver = .hoot
    let choice = chosen
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in try await f.settings.save(choice) }
      XCTFail("An older move replaced his current receiver")
    } catch BackendArrivalAppChats.Failure.ownerConflict {}
    let read = try await f.settings.arrivalReadBack(f.agent.id)
    XCTAssertEqual(read, choice)
  }

  func testAttachmentStopDrainsItsActualArrivedReader() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in }
    await f.transport.waitForPoll(1)
    f.authority.stop()
    let drain = Task { try await f.engine.arrivalDrainStoppedReaders() }
    await f.transport.releasePoll()
    try await drain.value
    let readers = await f.engine.readHere()
    XCTAssertTrue(readers.isEmpty)
    await f.engine.stop()
  }

  func testForeignInitialGraphCannotBindToThisAccount() async throws {
    let f = try await G21Fixture.make(bind: false)
    defer { f.remove() }
    let foreign = BackendArrivalW4AI.Authority(subject: String(repeating: "b", count: 64),
      deviceId: G21Fixture.device, lifetime: .init(), check: {})
    do { try await f.engine.arrivalBind(move: f.mover, kinds: f.kinds, authority: foreign); XCTFail("Foreign graph") } catch BackendArrivalAppChats.Failure.ownerConflict {}
    let looks = await f.service.looks
    XCTAssertEqual(looks, 0)
  }

  func testToolRequiresServingScopeBeforeFindingAnEnabledMove() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let calls = G21Count()
    let rows = try BackendCloudSessionMoveTools.registrations(find: { _ in await calls.add(); return G21Fixture.ref },
      move: { f.mover })
    let handler = try XCTUnwrap(rows.first?.1)
    let call = BackendMCPCallContext(sessionID: "synthetic-session", machineID: "", projectRoot: nil,
      attended: false, allowedTools: [], allowedTiers: [.act], cancellation: .init())
    do {
      _ = try await handler(call, .object([.init("session", .string("Same chat"))]))
      XCTFail("Missing live serving grant")
    } catch BackendArrivalB6Unavailable.sessionMoveOwnership {}
    let reads = await calls.value
    XCTAssertEqual(reads, 0)
  }

  func testStoppedEngineUnsubscribesWithoutRestartingFromSettingsEvents() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    await f.engine.start()
    await f.transport.waitForPoll(1)
    await f.engine.stop()
    await f.transport.releasePoll()
    try await f.engine.arrivalDrainStoppedReaders()
    var renamed = f.agent
    renamed.name = "Changed after stop"
    try await f.settings.save(renamed)
    let readers = await f.engine.readHere()
    let polls = await f.transport.polls
    XCTAssertTrue(readers.isEmpty)
    XCTAssertEqual(polls, 1)
  }

  func testForeignJournalHandoffRefusesBeforeAliasEvenWithMatchingMoveID() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let original = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    let current = await f.mover.entry(ref: G21Fixture.ref)
    var entry = try XCTUnwrap(current)
    entry.arrivalHandoffs = [.init(versionID: f.chat.versionId, localID: G21Fixture.localID,
      moveID: G21Fixture.moveID, subject: String(repeating: "b", count: 64), deviceID: G21Fixture.device,
      originals: [original], verified: false)]
    await f.mover.set(entry)
    let calls = G21Count()
    do {
      try await f.engine.arrivalWithMove(f.chat, authority: f.authority) { _ in await calls.add() }
      XCTFail("Foreign originals accepted")
    } catch BackendArrivalAppChats.Failure.ownerConflict {}
    let callbacks = await calls.value
    XCTAssertEqual(callbacks, 0)
  }

  func testUnchangedLocalSaveDoesNotAuthorADuplicateSettingsRevision() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    let before = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    try await f.settings.save(f.agent)
    try await f.settings.save(f.agent)
    let after = try await f.settings.arrivalOriginal(f.agent.id, authority: f.authority)
    XCTAssertEqual(after, before)
  }

  func testRetiredBindingCanReattachWithoutOldStopRemovingNewReader() async throws {
    let f = try await G21Fixture.make()
    defer { f.remove() }
    f.authority.stop()
    let newer = BackendArrivalW4AI.Authority(subject: G21Fixture.subject, deviceId: G21Fixture.device,
      lifetime: .init(), check: {})
    try await f.engine.arrivalBind(move: f.mover, kinds: f.kinds, authority: newer)
    try await f.engine.arrivalWithMove(f.chat, authority: newer) { _ in }
    await f.transport.waitForPoll(1)
    f.authority.stop()
    try await f.engine.arrivalDrainStoppedReaders()
    let readers = await f.engine.readHere()
    XCTAssertEqual(readers, [f.agent.id])
    await f.engine.stop()
    await f.transport.releasePoll()
  }

  func testFinalMutationWithoutMoveOwnerIsUnavailable() throws {
    XCTAssertThrowsError(try BackendCloudSessionMove.withCurrentArrivalMutation { 1 })
  }

  func testMoveToolCannotReachBinEvenWithUnvalidatedArguments() async throws {
    let called = G21Count()
    let registrations = try BackendCloudSessionMoveTools.registrations(find: { _ in await called.add(); return nil }, move: { nil })
    let handler = try XCTUnwrap(registrations.first?.1)
    let call = BackendMCPCallContext(sessionID: "synthetic-session", machineID: "", projectRoot: nil,
      attended: false, allowedTools: [], allowedTiers: [.act], cancellation: .init())
    for action in ["bin", "restore", "purge"] {
      do { _ = try await handler(call, .object([.init("action", .string(action))])); XCTFail("Bin action accepted") }
      catch let error as NativeRPCError { XCTAssertEqual(error.code, "invalid-action") }
    }
    let ownerReads = await called.value
    XCTAssertEqual(ownerReads, 0)
  }
}

private enum G21Error: Error { case injected }
private actor G21Count {
  var value = 0
  func add() { value += 1 }
}
private actor G21Latch {
  private var opened = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func wait() async {
    if opened { return }
    await withCheckedContinuation { waiters.append($0) }
  }
  func open() {
    opened = true
    let pending = waiters
    waiters = []
    for waiter in pending { waiter.resume() }
  }
}
private actor G21TaskBox {
  private var task: Task<Void, Never>?
  func set(_ value: Task<Void, Never>) { task = value }
  func finish() async { await task?.value }
}
private struct G21Presence: WhatsAppPresencePort {
  func thisComputer() async -> WhatsAppComputer { .init(id: G21Fixture.device, name: "Synthetic computer") }
  func lastSeen(_ computerID: String) async -> Date? { nil }
  func name(_ computerID: String) async -> String? { nil }
}
private actor G21Transport: WhatsAppTransport {
  let sendEntered = G21Latch()
  private let pollRelease = G21Latch(), sendRelease = G21Latch()
  private var pollWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
  private(set) var polls = 0
  private(set) var activePolls = 0
  private(set) var activeSends = 0
  private(set) var peakPolls = 0
  func waitForPoll(_ count: Int) async {
    if polls >= count { return }
    await withCheckedContinuation { pollWaiters.append((count, $0)) }
  }
  func releasePoll() async { await pollRelease.open() }
  func releaseSend() async { await sendRelease.open() }
  func check(key: String) async -> WhatsAppKeyCheck { .accepted }
  func poll(key: String, offset: Int64?, timeout: Int) async -> WhatsAppPoll {
    polls += 1
    activePolls += 1
    peakPolls = max(peakPolls, activePolls)
    let ready = pollWaiters.filter { $0.0 <= polls }
    pollWaiters.removeAll { $0.0 <= polls }
    for (_, waiter) in ready { waiter.resume() }
    await pollRelease.wait()
    activePolls -= 1
    return .nothing
  }
  func send(key: String, to: String, text: String) async -> WhatsAppSent {
    activeSends += 1
    await sendEntered.open()
    await sendRelease.wait()
    activeSends -= 1
    return .sent
  }
  func markRead(key: String, messageID: String, typing: Bool) async -> WhatsAppSent { .sent }
  func media(key: String, id: String, limit: Int) async -> WhatsAppMedia? { nil }
}
private actor G21Receiver: WhatsAppReceiverPort {
  private(set) var turnEntered = G21Latch()
  private let turnRelease = G21Latch()
  private var held = false
  private var watchStarted = false
  func holdTurn() { held = true; turnEntered = G21Latch() }
  func releaseTurn() async { await turnRelease.open() }
  func sleep(_ seconds: Double) async {
    if seconds == BackendWhatsAppLink.Timing.watchEvery, !watchStarted { watchStarted = true; return }
    try? await Task.sleep(nanoseconds: 3_600_000_000_000)
  }
  func target(for receiver: WhatsAppReceiver, conversationName: String, agentID: String) async throws -> WhatsAppTarget? {
    .init(sessionID: G21Fixture.localID, isTerminal: false)
  }
  func say(_ target: WhatsAppTarget, text: String, attachments: [WhatsAppAttachment]) async throws {}
  func turn(_ target: WhatsAppTarget) async -> WhatsAppTurn? {
    await turnEntered.open()
    if held { await turnRelease.wait() }
    return .init(turnID: "synthetic-turn", state: .idle)
  }
  func approve(_ target: WhatsAppTarget, approvalID: String, allow: Bool) async throws -> Bool { false }
  func type(_ target: WhatsAppTarget, text: String) async throws {}
  func screen(_ target: WhatsAppTarget) async -> String? { nil }
  func isOpen(_ target: WhatsAppTarget) async -> Bool { true }
  func isToolSession(_ target: WhatsAppTarget, _ sessionID: String) async -> Bool { false }
  func cloudSessionID(_ sessionID: String) async -> String? { G21Fixture.session }
}
private actor G21Service {
  var looks = 0
  private var mode = "valid"
  private var localPresent = true
  private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
  func setMode(_ value: String) { mode = value }
  func loseLocal() { localPresent = false }
  func waitForLook(_ count: Int) async {
    if looks >= count { return }
    await withCheckedContinuation { waiters.append((count, $0)) }
  }
  func local() -> BackendCloudSessionMove.Local? {
    guard localPresent else { return nil }
    return .init(id: G21Fixture.localID, sessionId: G21Fixture.session, status: "idle", kind: "chat",
      cwd: "/synthetic/project", provider: "claude", conversationId: "synthetic-conversation",
      projectID: nil, name: "Same chat")
  }
  func send(_ method: String, _ path: String, _ bytes: Data) throws -> (status: Int, data: Data) {
    guard method == "POST", path == "/sessions/move",
      try NativeRPCValue.parseJSON(bytes)["action"].string == "look" else { throw G21Error.injected }
    looks += 1
    let ready = waiters.filter { $0.0 <= looks }
    waiters.removeAll { $0.0 <= looks }
    for (_, waiter) in ready { waiter.resume() }
    let done = BackendCloudSessionMoveWire.Done(id: mode == "wrong-move" ? UUID().uuidString : G21Fixture.moveID,
      from: .init(ref: "synthetic-old", name: "Old computer", mine: false),
      to: .init(ref: "synthetic-here", name: "Synthetic computer", mine: true),
      forced: false, why: "released", release: .init(lengths: [:]), held: .init(streams: [:]))
    let pending = mode == "pending" ? BackendCloudSessionMoveWire.Pending(id: UUID().uuidString, to: nil, from: nil, at: 50) : nil
    let answer = BackendCloudSessionMoveWire.Answer(ref: mode == "wrong-ref" ? "different" : G21Fixture.ref,
      sessionId: mode == "wrong-session" ? "different-session" : G21Fixture.session,
      owner: .init(ref: "synthetic-here", name: "Synthetic computer", mine: mode != "other-owner"), move: pending, last: done)
    return (200, try JSONEncoder().encode(answer))
  }
}
private struct G21Fixture: Sendable {
  static let subject = String(repeating: "a", count: 64)
  static let device = "21000000-0000-4000-8000-000000000001"
  static let originalDevice = "21000000-0000-4000-8000-000000000002"
  static let parentID = "21000000-0000-4000-8000-000000000003"
  static let settingID = "21000000-0000-4000-8000-000000000004"
  static let moveID = "21000000-0000-4000-8000-000000000005"
  static let session = "synthetic-stable-session", localID = "synthetic-local-session", ref = "synthetic-move-ref"
  static let key = "synthetic-g21-whatsapp-key", creator = "synthetic-creator"
  let root: URL
  let journal: URL
  let authority: BackendArrivalW4AI.Authority
  let appSettings: BackendAppSettingsStore
  let settings: BackendWhatsAppSettingsStore
  let kinds: BackendCloudKinds
  let keys: WhatsAppKeysInMemory
  let mover: BackendCloudSessionMove
  let engine: BackendWhatsAppAgents
  let transport: G21Transport
  let receiver: G21Receiver
  let service: G21Service
  let ports: BackendCloudSessionMove.Ports
  let agent: WhatsAppAgentRecord
  let chat: BackendArrivalAppChats.Record

  func remove() { try? FileManager.default.removeItem(at: root) }

  static func make(bind: Bool = true, original: Bool = true, empty: Bool = false,
    step: BackendCloudSessionMoveEntry.Step = .done) async throws -> Self {
    let root = Bundle(for: ArrivalG21Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g21-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let appSettings = BackendAppSettingsStore(userData: root, writable: true, now: { 100 })
    let settings = BackendWhatsAppSettingsStore(store: appSettings)
    let authority = BackendArrivalW4AI.Authority(subject: subject, deviceId: device, lifetime: .init(), check: {})
    let kinds = try XCTUnwrap(BackendCloudKinds.make(enabledRows: [BackendCloudKinds.settingsRow],
      cloudFolder: root.appendingPathComponent("cloud"), subjectHash: subject, deviceId: device,
      serviceTime: { 100 }, taskStore: nil, projects: { [] }, appSettings: appSettings, state: nil,
      newKindsOpen: { true }, now: { 100 }, every: nil))
    var agent = WhatsAppAgentRecord(id: "wa-synthetic-g21", name: "Synthetic agent",
      receiver: .session(id: "synthetic-old-session", name: "Original receiver name"),
      readerID: device, creator: creator, offset: 9_007_199_254_740_993,
      lastMessageAt: 12, addedAt: 1, sending: false)
    agent.cloudSessionID = session
    agent.keyID = WhatsAppAgentIDs.fingerprint(key)
    if empty { _ = try await appSettings.patch(.object([])) }
    else {
      try await settings.save(agent)
      if original {
        let name = BackendWhatsAppSettingsStore.prefix + agent.id
        let value = try await appSettings.get()["values"][name].requireString("synthetic record")
        let body = NativeRPCValue.object([.init("key", .string(name)), .init("value", .string(value))])
        let recordKey = try CloudBrainRecordKey(domain: "settings", entity: BackendCloudKindsSettings.appKind.entity(name))
        let table = CloudBrainMergeTables.setting
        let first = CloudBrainMergeRevision(node: .init(opId: parentID, parents: [], device: originalDevice, time: 1, baseline: false),
          version: .init(table: table.version, minTable: table.version, baseline: false,
            fields: ["key": .string(name), "value": .string(value)],
            stamps: ["key": .init(time: 1, op: parentID), "value": .init(time: 1, op: parentID)]))
        let latest = CloudBrainMergeRevision(node: .init(opId: settingID, parents: [parentID], device: originalDevice, time: 42, baseline: false),
          version: .init(table: table.version, minTable: table.version, baseline: false,
            fields: ["key": .string(name), "value": .string(value)],
            stamps: ["key": .init(time: 1, op: parentID), "value": .init(time: 42, op: settingID)]))
        try kinds.store.receive(recordKey, [first, latest], table: table)
        try kinds.store.beginShow(recordKey, heads: [settingID], willStore: body)
        try kinds.store.finishShow(recordKey)
      }
    }
    let service = G21Service(), transport = G21Transport(), receiver = G21Receiver()
    let ports = BackendCloudSessionMove.Ports(send: { try await service.send($0, $1, $2) },
      row: { _ in nil }, local: { _ in await service.local() }, close: { _ in throw G21Error.injected },
      flush: { _ in nil }, keepLeft: { _ in }, handOver: { _, _ in nil }, ownBackup: { _, _ in false },
      folder: { _ in nil }, takeCode: { _, _ in throwResult() }, account: { _, _ in .none },
      place: { _ in throw G21Error.injected }, launch: { _ in throw G21Error.injected }, now: { 100 })
    let journal = root.appendingPathComponent("cloud-moves.json")
    var entry = BackendCloudSessionMoveEntry(ref: ref, sessionId: session, role: .taker, step: step,
      moveId: moveID, other: "Synthetic old computer", startedAt: 1)
    entry.launchedID = localID
    entry.last = .init(id: moveID, from: nil, to: .init(ref: "synthetic-here", name: "Synthetic computer", mine: true),
      forced: false, why: "released", release: .init(lengths: [:]), held: .init(streams: [:]))
    try JSONEncoder().encode([ref: entry]).write(to: journal)
    let mover = BackendCloudSessionMove(ports: ports, file: journal, autoStart: false)
    let keys = WhatsAppKeysInMemory([agent.id: key])
    let engine = BackendWhatsAppAgents(transport: transport, settings: settings, keys: keys,
      presence: G21Presence(), receivers: receiver,
      clock: .init(now: { Date(timeIntervalSince1970: 50) }, sleep: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }))
    if bind { try await engine.arrivalBind(move: mover, kinds: kinds, authority: authority) }
    return .init(root: root, journal: journal, authority: authority, appSettings: appSettings, settings: settings,
      kinds: kinds, keys: keys, mover: mover, engine: engine, transport: transport, receiver: receiver,
      service: service, ports: ports, agent: agent, chat: try chat(empty ? [] : [agent]))
  }

  static func chat(_ agents: [WhatsAppAgentRecord]) throws -> BackendArrivalAppChats.Record {
    let identity = BackendArrivalAppChats.Identity(recordId: "synthetic-chat", conversationId: session, kind: .chat,
      file: try PortablePath(anchor: .deck, segments: ["session-chats", session, "chat.json"]),
      row: .init(id: session, name: "Same chat", type: .chat), whatsapp: agents.map { .init(record: $0) })
    return .init(owner: .app, sourceId: "session-chats", relative: session + "/chat.json", identity: identity,
      rawBytes: try ArrivalCounter(0), rawSha256: CloudSyncBytes.hash(Data()), normalizedSha256: CloudSyncBytes.hash(Data()),
      ranges: [], versionId: "21000000-0000-4000-8000-000000000006", parents: [], originDeviceId: originalDevice,
      modifiedAt: 90_000, keyEpoch: 1)
  }
  static func throwResult() -> BackendCodeBackupTakeCode.Result { .init(kind: .notConnected) }
}
