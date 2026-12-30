import Foundation
import CryptoKit
import Security
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Written for the joined proof. All native calls are replaced at the Security
/// boundary of the actual keeper; no test constructs its live Keychain access.
final class ArrivalG66Tests: XCTestCase, @unchecked Sendable {
  func testDrainWaitsForCancellationIgnoringPollAndKeepsOffset() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let result = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await result.finish() }
    try await waitUntilClosed(link)
    let pending = await result.finished
    XCTAssertFalse(pending)
    await fixture.transport.polls.release()
    try await drain.value
    let record = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertEqual(record.offset, 41)
    let active = await fixture.transport.activePolls
    XCTAssertEqual(active, 0)
  }

  func testPollResultAfterDrainAdmissionClosesIsNotAcknowledged() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.queue(.messages([fixture.message("late")], next: 42))
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let drain = Task { try await link.arrivalDrain() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    try await drain.value
    let said = await fixture.receivers.said
    let record = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertTrue(said.isEmpty)
    XCTAssertEqual(record.offset, 41)
  }

  func testDrainSettlesEntireAdmittedBatchBeforeAdvancingItsOffset() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.holdSay(true)
    await fixture.transport.queue(.messages([fixture.message("first"), fixture.message("second")], next: 43))
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await fixture.transport.polls.release()
    await fixture.receivers.says.waitForEntries(1)
    let drain = Task { try await link.arrivalDrain() }
    try await waitUntilClosed(link)
    let before = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertEqual(before.offset, 41)
    await fixture.receivers.says.release()
    await fixture.receivers.says.waitForEntries(2)
    let halfway = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertEqual(halfway.offset, 41)
    await fixture.receivers.says.release()
    try await drain.value
    let said = await fixture.receivers.said
    let after = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertEqual(said, ["first", "second"])
    XCTAssertEqual(after.offset, 43)
  }

  func testFailedOffsetWriterCannotProduceASuccessfulDrainReceipt() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.holdSay(true)
    await fixture.transport.queue(.messages([fixture.message("accepted")], next: 42))
    let link = fixture.link(readOnly: true)
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await fixture.transport.polls.release()
    await fixture.receivers.says.waitForEntries(1)
    let drain = Task { try await link.arrivalDrain() }
    try await waitUntilClosed(link)
    await fixture.receivers.says.release()
    do { try await drain.value; XCTFail("An unsaved offset was acknowledged as drained") }
    catch CloudFailure.unavailable {}
    let after = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertEqual(after.offset, 41)
  }

  func testUnavailableRecordDuringAdmittedBatchCannotAdvanceOffset() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.queue(.messages([fixture.message("unread"), fixture.message("also unread")], next: 43))
    let link = fixture.link(missingOnRead: 2)
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await fixture.transport.polls.release()
    try await waitUntilClosed(link)
    do { try await link.arrivalDrain(); XCTFail("An unavailable record yielded a drain receipt") }
    catch CloudFailure.unavailable {}
    let saved = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    let said = await fixture.receivers.said
    XCTAssertEqual(saved.offset, 41)
    XCTAssertTrue(said.isEmpty)
  }

  func testDrainWaitsForWatchReadPhysicalSettlement() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.holdTurn(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await fixture.sleeper.waitForSleep(BackendWhatsAppLink.Timing.watchEvery)
    await fixture.sleeper.release(BackendWhatsAppLink.Timing.watchEvery)
    await fixture.receivers.turns.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.receivers.turns.release()
    try await drain.value
    let reads = await fixture.receivers.turns.entries
    await link.look()
    let after = await fixture.receivers.turns.entries
    XCTAssertEqual(after, reads)
  }

  func testDrainWaitsForDirectIntakeMediaAndItsReceiverWrite() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.holdMedia(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let message = WhatsAppInbound(id: "image", from: G66Fixture.creator, timestamp: G66Fixture.now,
      kind: .image, caption: "read it", mediaID: "synthetic-media")
    let intake = Task { await link.take(message) }
    await fixture.transport.mediaReads.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.transport.mediaReads.release()
    await intake.value
    try await drain.value
    let said = await fixture.receivers.said
    let attachments = await fixture.receivers.attachmentCounts
    XCTAssertEqual(said, ["read it"])
    XCTAssertEqual(attachments, [1])
  }

  func testDrainWaitsForDirectLookOutsideTheWatchTask() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.holdTurn(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let look = Task { await link.look() }
    await fixture.receivers.turns.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.receivers.turns.release()
    await look.value
    try await drain.value
  }

  func testDrainWaitsForOrderedSendsInsteadOfCancellingTheirQueue() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.holdSend(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await link.send("one", to: G66Fixture.creator, format: false)
    await link.send("two", to: G66Fixture.creator, format: false)
    await fixture.transport.sends.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let firstPending = await completion.finished
    XCTAssertFalse(firstPending)
    await fixture.transport.sends.release()
    await fixture.transport.sends.waitForEntries(2)
    let secondPending = await completion.finished
    XCTAssertFalse(secondPending)
    await fixture.transport.sends.release()
    try await drain.value
    let sent = await fixture.transport.sent
    let maximum = await fixture.transport.mostSends
    XCTAssertEqual(sent, ["one", "two"])
    XCTAssertEqual(maximum, 1)
  }

  func testAcceptedIntakeCanEnqueueItsAnswerWhileDrainWaits() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.holdMark(true)
    await fixture.transport.holdSend(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let unsupported = WhatsAppInbound(id: "audio", from: G66Fixture.creator, timestamp: G66Fixture.now, kind: .audio)
    let intake = Task { await link.take(unsupported) }
    await fixture.transport.marks.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    await fixture.transport.marks.release()
    await intake.value
    await fixture.transport.sends.waitForEntries(1)
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.transport.sends.release()
    try await drain.value
    let sent = await fixture.transport.sent
    XCTAssertEqual(sent, [BackendWhatsAppLink.Words.notRead])
  }

  func testCancelledDrainStillWaitsForPhysicalIOThenThrows() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task {
      do {
        try await link.arrivalDrain()
        await completion.finish()
      } catch {
        await completion.finish()
        throw error
      }
    }
    try await waitUntilClosed(link)
    drain.cancel()
    let before = await completion.finished
    XCTAssertFalse(before)
    await fixture.transport.polls.release()
    do { try await drain.value; XCTFail("A cancelled move cannot obtain a drain success") }
    catch is CancellationError {}
    try await link.arrivalDrain()
  }

  func testConcurrentDrainsWaitForTheSameSendReceipt() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.holdSend(true)
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await link.send("one receipt", to: G66Fixture.creator)
    await fixture.transport.sends.waitForEntries(1)
    let first = Task { try await link.arrivalDrain() }
    try await waitUntilClosed(link)
    let second = Task { try await link.arrivalDrain() }
    await fixture.transport.polls.release()
    await fixture.transport.sends.release()
    try await first.value
    try await second.value
    let sent = await fixture.transport.sent
    XCTAssertEqual(sent, ["one receipt"])
  }

  func testDrainedReaderCannotRestartOrAdmitPublicWork() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let link = fixture.link()
    try await link.arrivalDrain()
    await link.start()
    await link.take(fixture.message("not admitted"))
    await link.look()
    await link.send("not admitted", to: G66Fixture.creator)
    await link.flushed()
    let polls = await fixture.transport.polls.entries
    let sent = await fixture.transport.sent
    let said = await fixture.receivers.said
    let running = await link.isRunning
    XCTAssertEqual(polls, 0)
    XCTAssertTrue(sent.isEmpty && said.isEmpty)
    XCTAssertFalse(running)
  }

  func testOldStopCannotStopReplacementReaderAndMovePreservesSettingsAndKey() async throws {
    let fixture = try G66Fixture(sending: false)
    defer { fixture.remove() }
    try await fixture.keeper.setKey(G66Fixture.syntheticKey, for: G66Fixture.id)
    let old = fixture.link()
    await old.start()
    await fixture.transport.polls.waitForEntries(1)
    let drain = Task { try await old.arrivalDrain() }
    try await waitUntilClosed(old)
    await fixture.transport.polls.release()
    try await drain.value
    var moved = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    moved.readerID = "new-reader"
    moved.receiver = .session(id: "arrived-local", name: "Existing session")
    try await fixture.settings.save(moved)
    let replacement = fixture.link()
    await replacement.start()
    await fixture.transport.polls.waitForEntries(2)
    await old.stop()
    try await old.arrivalDrain()
    let running = await replacement.isRunning
    let active = await fixture.transport.activePolls
    let maximum = await fixture.transport.mostPolls
    XCTAssertTrue(running)
    XCTAssertEqual(active, 1)
    XCTAssertEqual(maximum, 1)
    let reopened = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: fixture.root, writable: true))
    let record = try await reopened.arrivalReadBack(G66Fixture.id)
    let key = try await fixture.keeper.key(G66Fixture.id)
    XCTAssertEqual(record.offset, 41)
    XCTAssertEqual(record.creator, G66Fixture.creator)
    XCTAssertEqual(record.sending, false)
    XCTAssertEqual(record.keyID, WhatsAppAgentIDs.fingerprint(G66Fixture.syntheticKey))
    XCTAssertEqual(record.cloudSessionID, "cloud-session")
    XCTAssertEqual(key, G66Fixture.syntheticKey)
    let close = Task { try await replacement.arrivalDrain() }
    try await waitUntilClosed(replacement)
    await fixture.transport.polls.release()
    try await close.value
  }

  func testCancelledHeadLearningDoesNotReplaceUnknownOffsetWithZero() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    var record = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    record.offset = nil
    try await fixture.settings.save(record)
    await fixture.transport.queue(.messages([fixture.message("backlog")], next: 500))
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let drain = Task { try await link.arrivalDrain() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    try await drain.value
    let after = try await fixture.settings.arrivalReadBack(G66Fixture.id)
    XCTAssertNil(after.offset)
    let said = await fixture.receivers.said
    XCTAssertTrue(said.isEmpty)
  }

  func testPollSpacingCancellationCannotIssueAnotherRead() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await fixture.transport.polls.release()
    await fixture.sleeper.waitForSleep(BackendWhatsAppLink.Timing.pollGap)
    try await link.arrivalDrain()
    let polls = await fixture.transport.polls.entries
    XCTAssertEqual(polls, 1)
  }

  func testTerminalWaiterReadMustSettleAfterCancellation() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.useTerminal()
    let link = fixture.link()
    await link.take(fixture.message("command"))
    await fixture.receivers.holdTerminal(true)
    await fixture.sleeper.waitForSleep(0.5)
    await fixture.sleeper.release(0.5)
    await fixture.receivers.terminals.waitForEntries(1)
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.receivers.terminals.release()
    try await drain.value
    let sent = await fixture.transport.sent
    XCTAssertTrue(sent.isEmpty)
  }

  func testConstructionDoesNotOpenNativeStorageOrStartAReader() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let link = fixture.link()
    let ready = await fixture.keeper.ready()
    let running = await link.isRunning
    XCTAssertTrue(ready)
    XCTAssertFalse(running)
    XCTAssertTrue(fixture.native.calls.isEmpty)
    let polls = await fixture.transport.polls.entries
    XCTAssertEqual(polls, 0)
  }

  /// Expanded scenarios: off, legacy, free, absent owner = 4.
  @MainActor func testUnadmittedNativeFactoryCannotReachReaderOrKeyPorts() async throws {
    let conditions = [(false, true, true), (false, false, true), (true, false, true), (true, true, false)]
    for (enabled, entitled, hasOwners) in conditions {
      let fixture = try G66Fixture()
      defer { fixture.remove() }
      let link = fixture.link()
      let attachment = try await NativeArrivalW4AI.admitted(enabled: enabled, entitled: entitled, hasOwners: hasOwners) {
        try await fixture.keeper.setKey(G66Fixture.syntheticKey, for: G66Fixture.id)
        await link.send("unexpected activation", to: G66Fixture.creator)
        await link.flushed()
        return .init(id: "g66-synthetic")
      }
      XCTAssertEqual(attachment.id, "w4")
      XCTAssertTrue(fixture.native.calls.isEmpty)
      let sent = await fixture.transport.sent
      let polls = await fixture.transport.polls.entries
      XCTAssertTrue(sent.isEmpty)
      XCTAssertEqual(polls, 0)
      try await link.arrivalDrain()
    }
  }

  func testSupersededTerminalWaiterStillBelongsToTheDrain() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.receivers.useTerminal()
    await fixture.receivers.holdTerminalOnCalls([2])
    let link = fixture.link()
    await link.take(fixture.message("first command"))
    await fixture.sleeper.waitForSleep(0.5)
    await fixture.sleeper.release(0.5)
    await fixture.receivers.terminals.waitForEntries(1)
    // Its wait read is still suspended when a later intake replaces the handle.
    await link.take(fixture.message("second command"))
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.receivers.terminals.release()
    try await drain.value
  }

  func testDrainIncludesTheAcceptedSendBackoffAndRetry() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    await fixture.transport.queueSend(.backOff(seconds: 7))
    let link = fixture.link()
    await link.start()
    await fixture.transport.polls.waitForEntries(1)
    await link.send("accepted reply", to: G66Fixture.creator, format: false)
    await fixture.sleeper.waitForSleep(7)
    let completion = G66Completion()
    let drain = Task { try await link.arrivalDrain(); await completion.finish() }
    try await waitUntilClosed(link)
    await fixture.transport.polls.release()
    let finished = await completion.finished
    XCTAssertFalse(finished)
    await fixture.sleeper.release(7)
    try await drain.value
    let attempts = await fixture.transport.sendCalls
    let sent = await fixture.transport.sent
    XCTAssertEqual(attempts, ["accepted reply", "accepted reply"])
    XCTAssertEqual(sent, ["accepted reply"])
  }

  func testLegacyKeyWritesWithoutArrivalScopeKeepOrdinaryBehavior() async throws {
    let native = G66Native()
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    try await keeper.setKey("synthetic-first", for: G66Fixture.id)
    try await keeper.setKey("synthetic-second", for: G66Fixture.id)
    let inserted = try await keeper.insertIfAbsent("synthetic-third", for: G66Fixture.id)
    let wrong = try await keeper.remove(G66Fixture.id, expecting: "synthetic-first")
    let removed = try await keeper.remove(G66Fixture.id, expecting: "synthetic-second")
    XCTAssertFalse(inserted)
    XCTAssertFalse(wrong)
    XCTAssertTrue(removed)
    XCTAssertEqual(native.calls.filter { $0 == "update" }.count, 2)
    XCTAssertEqual(native.calls.filter { $0 == "add" }.count, 1)
    XCTAssertEqual(native.calls.filter { $0 == "remove" }.count, 1)
  }

  func testCombinedW3W4AuthorityPermitsAllActualNativeWriters() async throws {
    let native = G66Native()
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: "synthetic-account", deviceId: "synthetic-device", lifetime: account, check: {})
    try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try await authority.call {
        try await keeper.setKey("synthetic-first", for: G66Fixture.id)
        try await keeper.setKey("synthetic-second", for: G66Fixture.id)
        _ = try await keeper.insertIfAbsent("synthetic-extra", for: "wa-extra")
        _ = try await keeper.remove(G66Fixture.id, expecting: "synthetic-second")
      }
    }
    XCTAssertEqual(native.calls.filter { $0 == "update" }.count, 2)
    XCTAssertEqual(native.calls.filter { $0 == "add" }.count, 2)
    XCTAssertEqual(native.calls.filter { $0 == "remove" }.count, 1)
  }

  /// Expanded scenarios: account, W3 attachment, W4 attachment × set, insert, remove = 9.
  func testEachCancelledFenceRejectsEveryFinalNativeWriter() async throws {
    for fence in G66Fence.allCases {
      for operation in G66KeyOperation.allCases {
        let native = G66Native(initial: [G66Fixture.id: "synthetic-before"])
        let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
        let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
        let authority = BackendArrivalW4AI.Authority(subject: "synthetic-account", deviceId: "synthetic-device", lifetime: account, check: {})
        switch fence {
        case .account: account.invalidate()
        case .keys: attachment.invalidate()
        case .chats: authority.stop()
        }
        do {
          try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
            try await BackendArrivalW4AI.$mutationAuthority.withValue(authority) {
              try await operation.perform(keeper)
            }
          }
          XCTFail("A retired account or attachment reached a key writer")
        } catch is CancellationError {}
        XCTAssertTrue(native.calls.isEmpty)
        XCTAssertEqual(native.current(G66Fixture.id), "synthetic-before")
      }
    }
  }

  func testWrongAccountPairIsRejectedBeforeNativeReadOrWrite() async throws {
    let native = G66Native()
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let account = CloudArrivalWriteLifetime()
    let other = BackendArrivalW4AI.Authority(subject: "other-account", deviceId: "device", lifetime: CloudArrivalWriteLifetime(), check: {})
    do {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: CloudArrivalWriteLifetime())) {
        try await BackendArrivalW4AI.$mutationAuthority.withValue(other) {
          try await keeper.setKey("synthetic-value", for: G66Fixture.id)
        }
      }
      XCTFail("Foreign W4 account accepted")
    } catch BackendArrivalW3Keys.Failure.changed {}
    XCTAssertTrue(native.calls.isEmpty)
  }

  func testLegacyCurrentAccountMustMatchPairedAuthority() async throws {
    let native = G66Native()
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    do {
      try await CloudArrivalWriteLifetime.$current.withValue(CloudArrivalWriteLifetime()) {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())) {
          try await keeper.setKey("synthetic-value", for: G66Fixture.id)
        }
      }
      XCTFail("Mismatching current account accepted")
    } catch BackendArrivalW3Keys.Failure.changed {}
    XCTAssertTrue(native.calls.isEmpty)
  }

  func testGenericCapabilityPropagatesFailureAndChecksItsFence() throws {
    let native = G66Native()
    let keeper: any WhatsAppKeyKeeping = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    XCTAssertThrowsError(try keeper.arrivalWithKeyMutation { throw G66Failure.injected })
    let retired = CloudArrivalWriteLifetime()
    retired.invalidate()
    XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: retired, attachment: CloudArrivalWriteLifetime())) {
      try keeper.arrivalWithKeyMutation { XCTFail("Retired capability ran its body") }
    })
    XCTAssertTrue(native.calls.isEmpty)
  }

  func testLegacyConformerCannotPretendToHaveAKeyCommitCapability() throws {
    let keeper: any WhatsAppKeyKeeping = G66LegacyKeeper()
    XCTAssertThrowsError(try keeper.arrivalWithKeyMutation { XCTFail("An absent writer capability ran a mutation") }) { error in
      guard let failure = error as? BackendArrivalW3Keys.Failure else { return XCTFail("Wrong unavailable error type") }
      guard case .ownerUnavailable = failure else { return XCTFail("Wrong unavailable error") }
    }
  }

  func testGenericCapabilityCanNestWithoutRelockingLifetime() throws {
    let native = G66Native()
    let keeper: any WhatsAppKeyKeeping = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let account = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: "synthetic", deviceId: "device", lifetime: account, check: {})
    let result = try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: CloudArrivalWriteLifetime())) {
      try BackendArrivalW4AI.$mutationAuthority.withValue(authority) {
        try keeper.arrivalWithKeyMutation { try keeper.arrivalWithKeyMutation { 7 } }
      }
    }
    XCTAssertEqual(result, 7)
    XCTAssertTrue(native.calls.isEmpty)
  }

  func testInsertDuplicateAtNativeCommitDoesNotOverwriteWinner() async throws {
    let native = G66Native()
    native.raceInsert = true
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let inserted = try await keeper.insertIfAbsent("synthetic-incoming", for: G66Fixture.id)
    XCTAssertFalse(inserted)
    XCTAssertEqual(native.current(G66Fixture.id), "synthetic-competing")
    XCTAssertFalse(native.calls.contains("update"))
  }

  func testComparedRemovalCannotDeleteAReplacedKey() async throws {
    let native = G66Native(initial: [G66Fixture.id: "synthetic-new"])
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let removed = try await keeper.remove(G66Fixture.id, expecting: "synthetic-old")
    XCTAssertFalse(removed)
    XCTAssertFalse(native.calls.contains("remove"))
    XCTAssertEqual(native.current(G66Fixture.id), "synthetic-new")
  }

  /// Expanded scenarios: update, insert, remove independently fail readback = 3.
  func testNativeSuccessWithoutIndependentReadbackIsNotSuccess() async throws {
    for operation in G66KeyOperation.allCases {
      let native = G66Native(initial: operation == .insert ? [:] : [G66Fixture.id: "synthetic-before"])
      native.discardWrites = true
      let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
      if operation == .remove {
        let removed = try await keeper.remove(G66Fixture.id, expecting: "synthetic-before")
        XCTAssertFalse(removed)
      } else {
        do { try await operation.perform(keeper); XCTFail("Unverified native success accepted") }
        catch is WhatsAppProblem {}
      }
    }
  }

  func testNativeUpdateFailureDoesNotFallThroughToAdd() async throws {
    let native = G66Native()
    native.updateFailure = errSecAuthFailed
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    do { try await keeper.setKey("synthetic-incoming", for: G66Fixture.id); XCTFail("Native refusal ignored") }
    catch is WhatsAppProblem {}
    XCTAssertFalse(native.calls.contains("add"))
  }

  func testLockedCaptureIsNotSuccessfulZeroInventory() async throws {
    let store = BackendWhatsAppKeysStore(keeper: WhatsAppKeysInMemory(ready: false))
    do { _ = try await store.capture(); XCTFail("Locked inventory became zero") }
    catch CloudFailure.secretsLocked {}
  }

  func testGenuinelyEmptyKeeperCapturesZeroWithoutNativeAccess() async throws {
    let store = BackendWhatsAppKeysStore(keeper: WhatsAppKeysInMemory())
    let records = try await store.capture()
    XCTAssertTrue(records.isEmpty)
  }

  func testDisappearedEnumeratedKeyMakesCaptureIncomplete() async throws {
    let native = G66Native()
    native.enumeratedMissing = true
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let store = BackendWhatsAppKeysStore(keeper: keeper)
    do { _ = try await store.capture(); XCTFail("An incomplete scan became an empty inventory") }
    catch CloudFailure.unavailable {}
  }

  func testUnreadableNativeInventoryPreservesFailure() async throws {
    let native = G66Native()
    native.locked = true
    let store = BackendWhatsAppKeysStore(keeper: BackendWhatsAppKeychain(appName: "Synthetic", access: native.access))
    do { _ = try await store.capture(); XCTFail("Unreadable inventory became zero") }
    catch CloudFailure.secretsLocked {}
  }

  func testLogicalMergeKeepsDifferentUnexchangedLocalKey() async throws {
    let native = G66Native(initial: [G66Fixture.id: "synthetic-local"])
    let store = BackendWhatsAppKeysStore(keeper: BackendWhatsAppKeychain(appName: "Synthetic", access: native.access))
    let record = try BackendCloudSecretsRecords.record(BackendWhatsAppKeysStore.source, G66Fixture.id, .whatsapp,
      WhatsAppKeyValue(key: "synthetic-remote", name: "Existing agent"))
    let result = try await store.merge(record)
    XCTAssertEqual(result, .keptBoth)
    XCTAssertEqual(native.current(G66Fixture.id), "synthetic-local")
    XCTAssertFalse(native.calls.contains("update"))
  }

  func testLocalReplacementAfterExchangedReadWinsAtFinalKeyCommit() async throws {
    let fixture = try G66Fixture()
    defer { fixture.remove() }
    let native = G66Native(initial: [G66Fixture.id: "synthetic-before"])
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let store = BackendWhatsAppKeysStore(keeper: keeper)
    let retained = store.deleteRuleStore(stateRoot: fixture.root.appendingPathComponent("retained"),
      gate: { true }, now: { 1_000 })
    await retained.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 17, count: 32)),
      local: SymmetricKey(data: Data(repeating: 23, count: 32))))
    for known in try await retained.capture() { _ = try await retained.merge(known) } // agreed with Cloud
    native.replaceAfterRead = true
    let record = try BackendCloudSecretsRecords.record(BackendWhatsAppKeysStore.source, G66Fixture.id, .whatsapp,
      WhatsAppKeyValue(key: "synthetic-remote", name: "Existing agent"))
    let result = try await store.merge(record)
    XCTAssertEqual(result, .keptBoth)
    XCTAssertEqual(native.current(G66Fixture.id), "synthetic-competing")
    XCTAssertFalse(native.calls.contains("update"))
    await retained.use(keys: nil)
  }

  /// Expanded scenarios: revoke account, W3 attachment, W4 attachment after read = 3.
  func testRevocationAfterLogicalReadCannotCrossTheActualFinalKeyWriter() async throws {
    for fence in G66Fence.allCases {
      let fixture = try G66Fixture()
      defer { fixture.remove() }
      let native = G66Native(initial: [G66Fixture.id: "synthetic-before"])
      let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
      let store = BackendWhatsAppKeysStore(keeper: keeper)
      let retained = store.deleteRuleStore(stateRoot: fixture.root.appendingPathComponent("retained"),
        gate: { true }, now: { 1_000 })
      await retained.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 29, count: 32)),
        local: SymmetricKey(data: Data(repeating: 31, count: 32))))
      for known in try await retained.capture() { _ = try await retained.merge(known) } // agreed with Cloud
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = BackendArrivalW4AI.Authority(subject: "synthetic-account", deviceId: "device", lifetime: account, check: {})
      native.afterRead = {
        switch fence {
        case .account: account.invalidate()
        case .keys: attachment.invalidate()
        case .chats: authority.stop()
        }
      }
      let record = try BackendCloudSecretsRecords.record(BackendWhatsAppKeysStore.source, G66Fixture.id, .whatsapp,
        WhatsAppKeyValue(key: "synthetic-remote", name: "Existing agent"))
      do {
        _ = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          try await authority.call { try await store.merge(record) }
        }
        XCTFail("Revocation between read and commit did not reject the merge")
      } catch CloudFailure.unavailable {}
      XCTAssertFalse(native.calls.contains("update"))
      XCTAssertEqual(native.current(G66Fixture.id), "synthetic-before")
      await retained.use(keys: nil)
    }
  }

  func testLogicalArrivalUsesFinalNativeFenceAndReadback() async throws {
    let native = G66Native()
    let store = BackendWhatsAppKeysStore(keeper: BackendWhatsAppKeychain(appName: "Synthetic", access: native.access))
    let record = try BackendCloudSecretsRecords.record(BackendWhatsAppKeysStore.source, G66Fixture.id, .whatsapp,
      WhatsAppKeyValue(key: "synthetic-arrived", name: "Existing agent"))
    let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let result = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try await store.merge(record)
    }
    let verified = try await store.verify(record, outcome: result)
    XCTAssertEqual(result, .applied)
    XCTAssertTrue(verified)
    XCTAssertEqual(native.calls.filter { $0 == "add" }.count, 1)
  }

  func testWrongLogicalSourceCannotReachNativeWriter() async throws {
    let native = G66Native()
    let store = BackendWhatsAppKeysStore(keeper: BackendWhatsAppKeychain(appName: "Synthetic", access: native.access))
    let record = try BackendCloudSecretsRecords.record("foreign-source", G66Fixture.id, .whatsapp,
      WhatsAppKeyValue(key: "synthetic-foreign", name: "Existing agent"))
    do { _ = try await store.merge(record); XCTFail("Foreign record accepted") }
    catch CloudFailure.invalidRequest {}
    XCTAssertTrue(native.calls.isEmpty)
  }

  func testInMemoryConformerAlsoRejectsRetiredAttachment() async throws {
    let keeper = WhatsAppKeysInMemory([G66Fixture.id: "synthetic-before"])
    let attachment = CloudArrivalWriteLifetime()
    attachment.invalidate()
    do {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: CloudArrivalWriteLifetime(), attachment: attachment)) {
        try await keeper.setKey("synthetic-after", for: G66Fixture.id)
      }
      XCTFail("Fixture keeper bypassed production fencing")
    } catch is CancellationError {}
    let value = try await keeper.key(G66Fixture.id)
    XCTAssertEqual(value, "synthetic-before")
  }

  /// Expanded scenarios: deletion alone, deletion combined with W4 = 2.
  func testRetiredDeleteLeaseAlsoBlocksTheNativeKeyWriter() async throws {
    for includeChats in [false, true] {
      let native = G66Native(initial: [G66Fixture.id: "synthetic-before"])
      let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
      let account = CloudArrivalWriteLifetime(), removal = CloudArrivalWriteLifetime()
      let chats = BackendArrivalW4AI.Authority(subject: "synthetic", deviceId: "device", lifetime: account, check: {})
      removal.invalidate()
      do {
        try await BackendArrivalW3Keys.$keeperLease.withValue(.init(account: account, attachment: removal)) {
          try await BackendArrivalW4AI.$mutationAuthority.withValue(includeChats ? chats : nil) {
            _ = try await keeper.remove(G66Fixture.id, expecting: "synthetic-before")
          }
        }
        XCTFail("Retired deletion lease reached Security")
      } catch is CancellationError {}
      XCTAssertTrue(native.calls.isEmpty)
      XCTAssertEqual(native.current(G66Fixture.id), "synthetic-before")
    }
  }

  func testUnverifiedPublicationReceiptCannotAuthorizeFinalNativeKeyRemoval() async throws {
    let native = G66Native(initial: [G66Fixture.id: "synthetic-before"])
    let keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    let device = UUID().uuidString.lowercased()
    let original = ArrivalEntry(kind: "keys", recordId: G66Fixture.id, projectId: nil, rootId: nil,
      versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: device, modifiedAt: 1,
      storageClass: .secrets, keyEpoch: 1, platforms: [.macos], payloadType: "synthetic-key-reference",
      payload: CloudValue(.object([])), rawBytes: .zero, rawSha256: CloudSyncBytes.hash(Data()), slices: [])
    let actor = CloudDeleteActor(by: .ai, mac: device, macName: "Synthetic Mac", session: "synthetic-session",
      at: 2, group: UUID().uuidString.lowercased())
    let authored = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: actor)
    let pending = BackendArrivalW8Delete.PendingPublication(entries: authored.entries, intent: authored.intent)
    try pending.validate()
    let receipt = ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: try .init(1),
      parentGeneration: .zero, descriptorHash: String(repeating: "a", count: 64),
      inventory: .init(complete: true, items: .zero, bytes: .zero, root: String(repeating: "b", count: 64), kinds: []),
      sequence: try .init(1), committedAt: 3)
    let chats = BackendArrivalW4AI.Authority(subject: "synthetic", deviceId: device,
      lifetime: CloudArrivalWriteLifetime(), check: {})
    do {
      try await BackendArrivalW3Keys.$ownerMutationCheck.withValue({
        try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
      }) {
        try await BackendArrivalW4AI.$mutationAuthority.withValue(chats) {
          _ = try await keeper.remove(G66Fixture.id, expecting: "synthetic-before")
        }
      }
      XCTFail("An unverified receipt reached the native removal")
    } catch BackendArrivalW8Delete.Failure.invalidHistory {}
    XCTAssertTrue(native.calls.isEmpty)
    XCTAssertEqual(native.current(G66Fixture.id), "synthetic-before")
  }

  func testAIManualRefusalHappensBeforeAnyBinOwnerOrHistoryAccess() async throws {
    let reads = G66Counter()
    let owner = BackendArrivalW8Delete(deviceId: "synthetic-device", lifetime: CloudArrivalWriteLifetime(), ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
      owners: { await reads.add(); return [:] }, manuals: { await reads.add(); return [] },
      history: { _, _ in await reads.add(); throw CloudFailure.unavailable },
      publish: { _, _ in throw CloudFailure.unavailable }, sourceChanged: { _ in }, macName: { $0 }))
    do { _ = try await owner.contents(allowBin: false); XCTFail("AI obtained Bin contents") }
    catch BackendArrivalW8Delete.Failure.manualOnly {}
    do { _ = try await owner.open("synthetic-live-id", version: nil, allowBin: false); XCTFail("AI obtained manual bytes") }
    catch BackendArrivalW8Delete.Failure.manualOnly {}
    do { _ = try await owner.retainedGroups(projectId: nil, allowBin: false); XCTFail("AI obtained Bin groups") }
    catch BackendArrivalW8Delete.Failure.manualOnly {}
    let count = await reads.value
    XCTAssertEqual(count, 0)
  }

  private func waitUntilClosed(_ link: BackendWhatsAppLink) async throws {
    for _ in 0..<10_000 {
      if !(await link.isRunning) { return }
      await Task.yield()
    }
    throw G66Failure.didNotClose
  }
}

private enum G66Failure: Error { case injected, didNotClose }
private enum G66Fence: CaseIterable, Sendable { case account, keys, chats }
private enum G66KeyOperation: CaseIterable, Sendable {
  case set, insert, remove
  func perform(_ keeper: BackendWhatsAppKeychain) async throws {
    switch self {
    case .set: try await keeper.setKey("synthetic-after", for: G66Fixture.id)
    case .insert: _ = try await keeper.insertIfAbsent("synthetic-after", for: "wa-insert")
    case .remove: _ = try await keeper.remove(G66Fixture.id, expecting: "synthetic-before")
    }
  }
}

private actor G66Completion {
  private(set) var finished = false
  func finish() { finished = true }
}
private actor G66Counter {
  private(set) var value = 0
  func add() { value += 1 }
  func next() -> Int { value += 1; return value }
}

/// An old injected keeper remains usable, but supplies no final-commit capability.
private actor G66LegacyKeeper: WhatsAppKeyKeeping {
  func ready() -> Bool { true }
  func ids() throws -> [String] { [] }
  func key(_ id: String) throws -> String? { nil }
  func setKey(_ key: String, for id: String) throws { throw G66Failure.injected }
  func insertIfAbsent(_ key: String, for id: String) throws -> Bool { throw G66Failure.injected }
  func remove(_ id: String, expecting: String?) throws -> Bool { throw G66Failure.injected }
}

/// Deliberately ignores task cancellation: releasing a cancel flag cannot settle IO.
private actor G66Gate {
  private(set) var entries = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var observers: [(Int, CheckedContinuation<Void, Never>)] = []
  func enter() async {
    entries += 1
    await withCheckedContinuation { continuation in
      waiters.append(continuation)
      let ready = observers.filter { $0.0 <= entries }
      observers.removeAll { $0.0 <= entries }
      for (_, observer) in ready { observer.resume() }
    }
  }
  func waitForEntries(_ count: Int) async {
    if entries >= count { return }
    await withCheckedContinuation { observers.append((count, $0)) }
  }
  func release() {
    guard !waiters.isEmpty else { return }
    waiters.removeFirst().resume()
  }
}

/// Cancellable scheduling waits; provider gates above are independently settled.
private actor G66Sleeper {
  private var waits: [UUID: (Double, CheckedContinuation<Void, Never>)] = [:]
  private var observers: [(Double, CheckedContinuation<Void, Never>)] = []
  func sleep(_ seconds: Double) async {
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        if Task.isCancelled { continuation.resume(); return }
        waits[id] = (seconds, continuation)
        let ready = observers.filter { $0.0 == seconds }
        observers.removeAll { $0.0 == seconds }
        for (_, observer) in ready { observer.resume() }
      }
    } onCancel: { Task { await self.cancel(id) } }
  }
  private func cancel(_ id: UUID) { waits.removeValue(forKey: id)?.1.resume() }
  func waitForSleep(_ seconds: Double) async {
    if waits.values.contains(where: { $0.0 == seconds }) { return }
    await withCheckedContinuation { observers.append((seconds, $0)) }
  }
  func release(_ seconds: Double) {
    guard let id = waits.first(where: { $0.value.0 == seconds })?.key else { return }
    cancel(id)
  }
}

private actor G66Transport: WhatsAppTransport {
  let polls = G66Gate(), sends = G66Gate(), marks = G66Gate(), mediaReads = G66Gate()
  private var responses: [WhatsAppPoll] = []
  private var sendResponses: [WhatsAppSent] = []
  private var sendHeld = false, markHeld = false, mediaHeld = false
  private(set) var sent: [String] = []
  private(set) var sendCalls: [String] = []
  private(set) var activePolls = 0, mostPolls = 0
  private var activeSends = 0
  private(set) var mostSends = 0
  func queue(_ result: WhatsAppPoll) { responses.append(result) }
  func queueSend(_ result: WhatsAppSent) { sendResponses.append(result) }
  func holdSend(_ value: Bool) { sendHeld = value }
  func holdMark(_ value: Bool) { markHeld = value }
  func holdMedia(_ value: Bool) { mediaHeld = value }
  func check(key: String) async -> WhatsAppKeyCheck { .accepted }
  func poll(key: String, offset: Int64?, timeout: Int) async -> WhatsAppPoll {
    activePolls += 1
    mostPolls = max(mostPolls, activePolls)
    let result = responses.isEmpty ? WhatsAppPoll.nothing : responses.removeFirst()
    await polls.enter()
    activePolls -= 1
    return result
  }
  func send(key: String, to: String, text: String) async -> WhatsAppSent {
    activeSends += 1
    mostSends = max(mostSends, activeSends)
    if sendHeld { await sends.enter() }
    sendCalls.append(text)
    let response = sendResponses.isEmpty ? WhatsAppSent.sent : sendResponses.removeFirst()
    if response == .sent { sent.append(text) }
    activeSends -= 1
    return response
  }
  func markRead(key: String, messageID: String, typing: Bool) async -> WhatsAppSent {
    if markHeld { await marks.enter() }
    return .sent
  }
  func media(key: String, id: String, limit: Int) async -> WhatsAppMedia? {
    if mediaHeld { await mediaReads.enter() }
    return .init(data: Data([1, 2, 3]), mimeType: "image/png")
  }
}

private actor G66Receivers: WhatsAppReceiverPort {
  let says = G66Gate(), turns = G66Gate(), terminals = G66Gate()
  private var sayHeld = false, turnHeld = false, terminalHeld = false
  private var terminal = false
  private var terminalCalls = 0
  private var heldTerminalCalls = Set<Int>()
  private(set) var said: [String] = [], attachmentCounts: [Int] = []
  func holdSay(_ value: Bool) { sayHeld = value }
  func holdTurn(_ value: Bool) { turnHeld = value }
  func holdTerminal(_ value: Bool) { terminalHeld = value }
  func holdTerminalOnCalls(_ calls: Set<Int>) { heldTerminalCalls = calls }
  func useTerminal() { terminal = true }
  func target(for receiver: WhatsAppReceiver, conversationName: String, agentID: String) async throws -> WhatsAppTarget? {
    .init(sessionID: "synthetic-target", isTerminal: terminal)
  }
  func say(_ target: WhatsAppTarget, text: String, attachments: [WhatsAppAttachment]) async throws {
    if sayHeld { await says.enter() }
    said.append(text)
    attachmentCounts.append(attachments.count)
  }
  func turn(_ target: WhatsAppTarget) async -> WhatsAppTurn? {
    if turnHeld { await turns.enter() }
    return .init(turnID: "synthetic-turn", state: .working)
  }
  func approve(_ target: WhatsAppTarget, approvalID: String, allow: Bool) async throws -> Bool { true }
  func type(_ target: WhatsAppTarget, text: String) async throws {}
  func screen(_ target: WhatsAppTarget) async -> String? { "synthetic-screen" }
  func terminalRecord(_ target: WhatsAppTarget) async -> WhatsAppTerminalRecord? {
    terminalCalls += 1
    if terminalHeld || heldTerminalCalls.contains(terminalCalls) { await terminals.enter() }
    return .init(answer: nil, answeredAt: nil, endedAt: nil)
  }
  func isOpen(_ target: WhatsAppTarget) async -> Bool { true }
  func isToolSession(_ target: WhatsAppTarget, _ sessionID: String) async -> Bool { false }
}

/// This is only a synthetic native port. Production never selects it.
private final class G66Native: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [String: String]
  private var history: [String] = []
  var raceInsert = false, discardWrites = false, enumeratedMissing = false, locked = false
  var replaceAfterRead = false
  var afterRead: (@Sendable () -> Void)?
  var updateFailure: OSStatus?
  init(initial: [String: String] = [:]) { values = initial }
  var calls: [String] { lock.lock(); defer { lock.unlock() }; return history }
  func current(_ id: String) -> String? { lock.lock(); defer { lock.unlock() }; return values[id] }
  var access: BackendWhatsAppKeychain.Access {
    .init(ids: { [self] _ in
      lock.lock(); defer { lock.unlock() }
      history.append("ids")
      if locked { throw CloudFailure.secretsLocked }
      return enumeratedMissing ? [G66Fixture.id] : values.keys.sorted()
    }, key: { [self] _, id in
      lock.lock(); defer { lock.unlock() }
      history.append("key")
      if locked { throw CloudFailure.secretsLocked }
      let value = values[id]
      if replaceAfterRead { values[id] = "synthetic-competing"; replaceAfterRead = false }
      let callback = afterRead
      afterRead = nil
      callback?()
      return value
    }, update: { [self] _, id, bytes in
      lock.lock(); defer { lock.unlock() }
      history.append("update")
      if let updateFailure { return updateFailure }
      guard values[id] != nil else { return errSecItemNotFound }
      if !discardWrites { values[id] = String(decoding: bytes, as: UTF8.self) }
      return errSecSuccess
    }, add: { [self] _, id, bytes in
      lock.lock(); defer { lock.unlock() }
      history.append("add")
      if raceInsert { values[id] = "synthetic-competing" }
      if values[id] != nil { return errSecDuplicateItem }
      if !discardWrites { values[id] = String(decoding: bytes, as: UTF8.self) }
      return errSecSuccess
    }, remove: { [self] _, id in
      lock.lock(); defer { lock.unlock() }
      history.append("remove")
      if !discardWrites { values[id] = nil }
      return errSecSuccess
    })
  }
}

private final class G66Fixture: Sendable {
  static let id = "wa-synthetic"
  static let creator = "user:synthetic"
  static let syntheticKey = "synthetic-whatsapp-key"
  static let now = Date(timeIntervalSince1970: 1_000)
  let root: URL
  let settings: BackendWhatsAppSettingsStore
  let native = G66Native()
  let keeper: BackendWhatsAppKeychain
  let transport = G66Transport(), receivers = G66Receivers(), sleeper = G66Sleeper()

  init(sending: Bool = true) throws {
    root = Bundle(for: ArrivalG66Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG66-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = BackendAppSettingsStore(userData: root, writable: true)
    settings = BackendWhatsAppSettingsStore(store: store)
    keeper = BackendWhatsAppKeychain(appName: "Synthetic", access: native.access)
    var record = WhatsAppAgentRecord(id: Self.id, name: "Existing agent", receiver: .hoot, readerID: "source-reader",
      creator: Self.creator, offset: 41, addedAt: 1, sending: sending)
    record.keyID = WhatsAppAgentIDs.fingerprint(Self.syntheticKey)
    record.cloudSessionID = "cloud-session"
    let text = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
    // Seed only synthetic settings before constructing the actual owner. Its writer
    // then supplies all record changes/readback, including the simulated alias cut.
    let envelope = NativeRPCValue.object([.init("version", .number(1)), .init("values", .object([
      .init(BackendWhatsAppSettingsStore.prefix + Self.id, .string(text))
    ]))])
    try envelope.encodedJSON().write(to: root.appendingPathComponent("settings.json"), options: .atomic)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func message(_ text: String) -> WhatsAppInbound {
    .init(id: UUID().uuidString, from: Self.creator, timestamp: Self.now, kind: .text, text: text)
  }
  func link(readOnly: Bool = false, missingOnRead: Int? = nil) -> BackendWhatsAppLink {
    let settings = readOnly ? BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: root)) : self.settings
    let reads = G66Counter()
    return BackendWhatsAppLink(agentID: Self.id, key: Self.syntheticKey, transport: transport, receivers: receivers,
      clock: .init(now: { Self.now }, sleep: { [sleeper] seconds in await sleeper.sleep(seconds) }),
      read: { [settings] in
        if let missingOnRead, await reads.next() == missingOnRead { return nil }
        do { return try await settings.arrivalReadBack(Self.id) }
        catch { XCTFail("Synthetic settings read failed"); return nil }
      },
      update: { [settings] change in
        do {
          var record = try await settings.arrivalReadBack(Self.id)
          change(&record)
          try await settings.save(record)
        } catch {
          if !readOnly { XCTFail("Synthetic settings write failed") }
        }
      }, stopped: { _ in })
  }
}
