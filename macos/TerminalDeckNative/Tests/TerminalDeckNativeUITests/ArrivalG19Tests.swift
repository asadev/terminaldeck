import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// g19 raw-chat keeper. Written, not run in this lane. Every chat, key, account and receipt below is
/// synthetic; storage is a scratch folder. The native writer, content adapter and publication journal
/// are test doubles behind the keeper's injected ports, never production suppliers.
/// 17 declared methods / 17 expanded XCTest cases; no parameterized cases.
final class ArrivalG19Tests: XCTestCase, @unchecked Sendable {
  typealias Keeper = BackendArrivalRawChatAdapter
  typealias W8 = BackendArrivalW8Delete

  // MARK: Required cases

  func testRawCurrentVersionAndBinBytesWithOriginalMetadataRecoverAfterDeleteAndRestart() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let (v1, v2) = try await f.twoVersions(keeper)
    let item = try await f.item(keeper, v2)
    let actor = f.actor(.person)
    guard case .group(let group) = try await keeper.arrivalW8Perform(.delete([item], [v2], .everywhere, actor), lease: f.lease) else {
      return XCTFail("delete must answer its Bin group")
    }
    XCTAssertEqual(group.id, G19.group)
    // Before service acceptance nothing local is removed and the intent is durable.
    let works = await f.native.works
    XCTAssertTrue(works.isEmpty)
    let heads = await owner.rawState.heads
    XCTAssertEqual(heads.values.first, BackendCloudChatsDeleteOwner.rawKey(v2))
    let pending = try await f.publish(keeper, [v2], actor: actor, scope: .everywhere)
    let removed = await f.native.works
    XCTAssertEqual(removed.map(\.action), [.remove])
    XCTAssertEqual(removed.first?.current, [v2])
    XCTAssertEqual(removed.first?.committedAt, 5_000)
    let acknowledged = await f.journal.acknowledged
    XCTAssertEqual(acknowledged, [G19.request + "|" + BackendCloudChatsDeleteOwner.rawOwnerId])
    guard case .pending(let left) = try await keeper.arrivalW8Perform(.pending, lease: f.lease) else { return XCTFail() }
    XCTAssertTrue(left.isEmpty, "an applied, acknowledged press is never sent again")
    XCTAssertEqual(pending.intent.group, G19.group)
    await keeper.stop()

    // A fresh process: same journal, new account lifetime, the same durable content custody.
    let restarted = f.owner()
    let fresh = CloudArrivalWriteLifetime()
    let again = try await f.attach(restarted, lifetime: fresh)
    let bin = try await again.binGroups()
    XCTAssertEqual(bin.map(\.id), [G19.group])
    XCTAssertEqual(bin.first?.items.map(\.name), ["Synthetic chat"])
    let manual = try await again.manualAccess()
    let rows = try await manual.contents()
    let row = try XCTUnwrap(rows.first)
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(row.state, .inBin(removedAt: 5_000))
    XCTAssertTrue(row.canPutBack)
    XCTAssertFalse(row.canRemove)
    XCTAssertEqual(row.versions.map(\.id), [v1.versionId])
    XCTAssertEqual(row.versions.first?.keptUntil, try W8.retentionEnd(50))
    XCTAssertFalse(row.versions.first?.canUse ?? true, "a Bin row cannot use a version until put back")
    let binBytes = try await manual.open(row.id, nil)
    XCTAssertEqual(binBytes, G19.second)
    let olderBytes = try await manual.open(row.id, v1.versionId)
    XCTAssertEqual(olderBytes, G19.first)
    let saved = await restarted.rawState
    XCTAssertEqual(saved.versions[BackendCloudChatsDeleteOwner.rawKey(v2)]?.value.entry, v2, "original metadata is kept exactly")
    XCTAssertEqual(saved.removals.values.first?.generation, try ArrivalCounter(2))
    await again.stop()
  }

  func testCloudOnlyKeepsTheLocalRawCopyMarkedWithoutRepublishing() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let item = try await f.item(keeper, v1)
    _ = try await keeper.arrivalW8Perform(.delete([item], [v1], .cloud, f.actor(.person)), lease: f.lease)
    let mark = try await keeper.arrivalW8Mark(v1, lease: f.lease)
    XCTAssertEqual(mark?.mark, .onlyOnThisMac)
    _ = try await f.publish(keeper, [v1], actor: f.actor(.person), scope: .cloud)
    let works = await f.native.works
    XCTAssertTrue(works.isEmpty, "Cloud only never removes this Mac's copy")
    let heads = await owner.rawState.heads
    XCTAssertEqual(heads[BackendCloudChatsDeleteOwner.rawIdentity(v1)], BackendCloudChatsDeleteOwner.rawKey(v1))
    let notHere = try await keeper.notHere()
    XCTAssertEqual(notHere.map(\.mark), [.onlyOnThisMac])
    guard case .pending(let left) = try await keeper.arrivalW8Perform(.pending, lease: f.lease) else { return XCTFail() }
    XCTAssertTrue(left.isEmpty)
    // Bring back clears only the local mark.
    let back = try await keeper.bringBack([item], to: .cloud)
    XCTAssertEqual(back, [item])
    let cleared = try await keeper.arrivalW8Mark(v1, lease: f.lease)
    XCTAssertNil(cleared)
    let after = await f.native.works
    XCTAssertTrue(after.isEmpty)
    await keeper.stop()
  }

  func testUseVersionAuthorsADescendantWithTheChosenBytesAndKeepsTheReplacedHead() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let (v1, v2) = try await f.twoVersions(keeper)
    let manual = try await keeper.manualAccess()
    let id = try await f.item(keeper, v2).id
    try await manual.useVersion(id, v1.versionId)
    let state = await owner.rawState
    let headKey = try XCTUnwrap(state.heads[BackendCloudChatsDeleteOwner.rawIdentity(v2)])
    let head = try XCTUnwrap(state.versions[headKey]?.value.entry)
    XCTAssertEqual(head.versionId, G19.v3)
    XCTAssertEqual(head.parents, [v2.versionId], "the chosen version becomes a new descendant, never a rewind")
    XCTAssertEqual(head.rawSha256, v1.rawSha256)
    XCTAssertEqual(state.versions[BackendCloudChatsDeleteOwner.rawKey(v2)]?.replacedAt, head.modifiedAt)
    XCTAssertTrue(state.recoveries.isEmpty)
    let registered = await f.content.registered
    XCTAssertEqual(registered.map(\.versionId), [G19.v3], "the restored bytes re-enter the source route")
    let current = try await manual.open(id, nil)
    XCTAssertEqual(current, G19.first)
    let rows = try await manual.contents()
    XCTAssertEqual(Set(rows.first?.versions.map(\.id) ?? []), [v1.versionId, v2.versionId])
    await keeper.stop()
  }

  func testNeverLocalAuthenticatedRestoreUnionsWithTheFreshHeadAndReRegistersTheBody() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    // This Mac never held the chat. The service history holds its original and a tombstone head.
    let original = try G19.entry(version: G19.v1, modifiedAt: 100, bytes: G19.first)
    await f.content.serviceHolds(original, bytes: G19.first)
    let removal = try W8.publication([original], scope: .everywhere, actor: f.actor(.person, mac: G19.otherDevice)).entries
    guard case .entries(let authored) = try await keeper.arrivalW8Perform(.restore([original], removal, G19.group), lease: f.lease) else {
      return XCTFail("restore answers its authored revisions")
    }
    let made = try XCTUnwrap(authored.first)
    XCTAssertEqual(authored.count, 1)
    XCTAssertEqual(made.parents, removal.map(\.versionId), "union with the fresh head, not a replacement")
    XCTAssertEqual(made.rawSha256, original.rawSha256)
    let restoreWork = await f.native.works.first
    XCTAssertEqual(restoreWork?.originals.isEmpty, true, "never-local material comes from the authenticated source")
    XCTAssertEqual(restoreWork?.heads, removal)
    let registered = await f.content.registered
    XCTAssertEqual(registered, [made])
    let heads = await owner.rawState.heads
    XCTAssertEqual(heads[BackendCloudChatsDeleteOwner.rawIdentity(made)], BackendCloudChatsDeleteOwner.rawKey(made))
    // A writer that drops the tombstone parent would overwrite intervening history: refused.
    let g = try G19Fixture(); defer { g.remove() }
    let second = try await g.attach(g.owner())
    await g.native.setMode(.wrongParents)
    await g.content.serviceHolds(original, bytes: G19.first)
    do {
      _ = try await second.arrivalW8Perform(.restore([original], removal, G19.group), lease: g.lease)
      XCTFail("a restoration that does not descend from the fresh head must be refused")
    } catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .wrongOriginal) }
    await keeper.stop()
    await second.stop()
  }

  func testAllowBinFalseRefusesBeforeAnyKeeperOrHistoryAccess() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    _ = try await f.twoVersions(keeper)
    let readsBefore = await f.content.reads
    for binding in [keeper.binding, try G19.detachedBinding(f)] {
      do { _ = try await owner.rawRows(binding, allowBin: false); XCTFail("rows must refuse") }
      catch { XCTAssertEqual(error as? W8.Failure, .manualOnly) }
      do { _ = try await owner.rawOpen("arrival-raw-chat:any", version: nil, binding: binding, allowBin: false); XCTFail("open must refuse") }
      catch { XCTAssertEqual(error as? W8.Failure, .manualOnly) }
    }
    let readsAfter = await f.content.reads
    XCTAssertEqual(readsBefore, readsAfter)
    let works = await f.native.works
    XCTAssertTrue(works.isEmpty)
    await keeper.stop()
  }

  // MARK: Wiring, inert and failure boundaries

  func testUnboundAbsentOrUnreadableKeeperIsUnavailableNeverAnEmptyCompleteInventory() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    // No native custody bound: unavailable, not an empty keeper.
    do { _ = try await f.owner().rawAttach(content: f.content.port, lifetime: f.lifetime); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .unavailableCustody) }
    // Legacy owner without a journal file stays legacy-only.
    let legacy = BackendCloudChatsDeleteOwner(bin: { _, _, _ in false }, file: nil)
    try await legacy.rawBindCustody(f.custody(f.lifetime), publications: f.journal.port, lifetime: f.lifetime)
    do { _ = try await legacy.rawAttach(content: f.content.port, lifetime: f.lifetime); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .unavailableJournal) }
    // An unreadable raw journal is refused and never overwritten by the legacy list.
    let corrupt = Data("{\"format\":9,\"groups\":[]}".utf8)
    try corrupt.write(to: f.file)
    let damaged = f.owner()
    await damaged.forget([])
    XCTAssertEqual(try Data(contentsOf: f.file), corrupt)
    do { _ = try await f.attach(damaged); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .unavailableJournal) }
    // A true zero inventory answers empty lists from a bound, readable keeper.
    try FileManager.default.removeItem(at: f.file)
    let empty = try await f.attach(f.owner())
    let groups = try await empty.binGroups()
    let marks = try await empty.notHere()
    let rows = try await empty.manualAccess().contents()
    XCTAssertTrue(groups.isEmpty && marks.isEmpty && rows.isEmpty)
    await empty.stop()
  }

  func testLegacyReadableChatBinListSurvivesAndTravelsInsideTheSameJournal() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let old = CloudBinGroup(id: "legacy-group", by: .person, macName: "Synthetic Mac", at: 7,
      items: [.init(id: "legacy-ref", kind: BackendCloudChatsDeleteOwner.kind, name: "Old chat")])
    try JSONEncoder().encode([old]).write(to: f.file)
    let owner = f.owner()
    let groups = await owner.groups
    XCTAssertEqual(groups, [old])
    let keeper = try await f.attach(owner)
    let saved = try JSONDecoder().decode(BackendArrivalRawChatSaved.self, from: Data(contentsOf: f.file))
    XCTAssertEqual(saved.groups, [old])
    XCTAssertEqual(saved.raw.subject, G19.subject)
    // The raw adapter never sends a raw id through the legacy readable-chat Bin RPC.
    do { _ = try await keeper.deleteItems(old.items, scope: .everywhere, by: f.actor(.person)); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidAuthority) }
    await keeper.stop()
  }

  func testWrongAccountLifetimeSubjectOrOriginalBytesAreRefused() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    try await owner.rawBindCustody(f.custody(f.lifetime), publications: f.journal.port, lifetime: f.lifetime)
    do { _ = try await owner.rawAttach(content: f.content.port, lifetime: CloudArrivalWriteLifetime()); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .wrongAccount) }
    let keeper = try await f.attach(f.owner())
    let entry = try G19.entry(version: G19.v1, modifiedAt: 100, bytes: G19.first)
    let other = try G19.entry(version: G19.v2, modifiedAt: 100, bytes: G19.second)
    let wrong = await f.content.original(other, bytes: G19.second)
    do { try await keeper.retainOriginal(entry, original: wrong); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .wrongOriginal) }
    let honest = await f.content.original(entry, bytes: G19.first)
    await f.content.setTamper(true)
    do { try await keeper.retainOriginal(entry, original: honest); XCTFail("bytes are re-measured, not echoed") }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .wrongOriginal) }
    await f.content.setTamper(false)
    await keeper.stop()
    // The journal now belongs to the first account; another account's custody is refused.
    let next = f.owner(), lifetime = CloudArrivalWriteLifetime()
    try await next.rawBindCustody(f.custody(lifetime, subject: G19.otherSubject), publications: f.journal.port, lifetime: lifetime)
    do { _ = try await next.rawAttach(content: f.content.port, lifetime: lifetime); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .wrongAccount) }
  }

  func testWrongOrUnverifiedReceiptCannotRecordOrApplyARemoval() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let item = try await f.item(keeper, v1)
    let actor = f.actor(.person)
    _ = try await keeper.arrivalW8Perform(.delete([item], [v1], .everywhere, actor), lease: f.lease)
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: [v1], intent: actor.intent(place: "arrival", scope: .everywhere))
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try G19.receipt(verified.answer)
    // Not in the common journal: refused.
    do { _ = try await keeper.arrivalW8Perform(.recordPublication(pending, receipt), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .invalidReceipt) }
    // The journal accepted a different receipt for this request: refused.
    await f.journal.accept(try G19.receipt(verified.answer, at: 5_001))
    do { _ = try await keeper.arrivalW8Perform(.recordPublication(pending, receipt), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .invalidReceipt) }
    await f.journal.accept(receipt)
    _ = try await keeper.arrivalW8Perform(.recordPublication(pending, receipt), lease: f.lease)
    // Without the receiver-verified accepted index (S14) nothing is applied.
    do { _ = try await keeper.arrivalW8Perform(.published(pending, receipt), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidHistory) }
    let works = await f.native.works
    XCTAssertTrue(works.isEmpty)
    let state = await owner.rawState
    XCTAssertTrue(state.removals.isEmpty)
    XCTAssertEqual(state.heads.count, 1)
    // A verified generation for another press cannot clear this one.
    let other = try BackendArrivalB9KeeperTransactions.pending(entries: [v1],
      intent: f.actor(.person, group: G19.otherGroup).intent(place: "arrival", scope: .everywhere))
    let otherVerified = try await ArrivalB9Fixtures.verified(other.entries, intent: other.intent)
    do {
      try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(otherVerified.index) {
        _ = try await keeper.arrivalW8Perform(.published(other, try G19.receipt(otherVerified.answer)), lease: f.lease)
      }
      XCTFail()
    } catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .changed) }
    await keeper.stop()
  }

  func testAccountCancellationDuringTheWriterLeavesTheHeadAndJournaledRecoveryForReplay() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let (v1, v2) = try await f.twoVersions(keeper)
    let id = try await f.item(keeper, v2).id
    await f.native.setMode(.invalidate(f.lifetime))
    do { _ = try await keeper.arrivalW8Perform(.useVersion(id, v1.versionId), lease: f.lease); XCTFail() }
    catch { XCTAssertTrue(error is CancellationError || error as? BackendArrivalRawChatFailure == .wrongAccount) }
    let state = await owner.rawState
    XCTAssertEqual(state.heads.values.first, BackendCloudChatsDeleteOwner.rawKey(v2))
    XCTAssertEqual(state.recoveries.count, 1, "the effect stays journaled for an idempotent replay")
    await keeper.stop()
    // A fresh activation replays the same work id and commits it once.
    await f.native.setMode(.honest)
    let restarted = f.owner()
    _ = try await f.attach(restarted, lifetime: CloudArrivalWriteLifetime())
    let replayed = await restarted.rawState
    XCTAssertTrue(replayed.recoveries.isEmpty)
    XCTAssertEqual(replayed.heads.values.first, BackendCloudChatsDeleteOwner.rawKey(try G19.entry(version: G19.v3,
      parents: [v2.versionId], modifiedAt: 2_000, bytes: G19.first)))
    let works = await f.native.works
    XCTAssertEqual(Set(works.map(\.id)).count, 1, "one idempotency id across the crash")
  }

  func testAttachmentCancellationAtTheFinalCommitWritesNothing() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let (v1, v2) = try await f.twoVersions(keeper)
    let id = try await f.item(keeper, v2).id
    // The W8 attachment (not the account) detaches while the native writer runs.
    await f.native.setMode(.invalidate(f.attachment))
    do { _ = try await keeper.arrivalW8Perform(.useVersion(id, v1.versionId), lease: f.lease); XCTFail() }
    catch { XCTAssertTrue(error is CancellationError) }
    let state = await owner.rawState
    XCTAssertEqual(state.heads.values.first, BackendCloudChatsDeleteOwner.rawKey(v2))
    XCTAssertFalse(state.versions.values.contains { $0.value.entry.versionId == G19.v3 }, "nothing authored is committed")
    XCTAssertEqual(state.recoveries.count, 1)
    await keeper.stop()
  }

  func testStopDrainsObservationsSubscriptionsAndInFlightWorkWithoutDetachingANewerGraph() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let changes = try await keeper.changes()
    let collected = Task { () -> [String] in
      var kinds: [String] = []
      for await event in changes.events { if case .sourceChanged(let kind) = event { kinds.append(kind) } }
      return kinds
    }
    _ = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    await f.native.emit(.sourceChanged("app-chats"))
    let v1 = try G19.entry(version: G19.v1, modifiedAt: 100, bytes: G19.first)
    let v2 = try G19.entry(version: G19.v2, parents: [G19.v1], modifiedAt: 50, bytes: G19.second)
    _ = try await f.retain(keeper, v2)
    _ = try await keeper.arrivalW8Perform(.catalog([v2]), lease: f.lease)
    // 27 Nov (53c1efad0): the raw-chat join refuses the manual raw-file actions (restore, bring back, use version,
    // purge) with "unavailable"; before, "use version" started a writer that stop cancelled. No writer starts now, so
    // stop has none to cancel. The wait is bounded (fix9 join): a writer that never starts fails here, never hangs.
    await f.native.setMode(.waitForDetach)
    let id = try await f.item(keeper, v2).id
    let ended = G19Flag()
    let running = Task { () throws -> BackendArrivalW8Delete.OwnerAnswer in
      do { let answer = try await keeper.arrivalW8Perform(.useVersion(id, v1.versionId), lease: f.lease); await ended.mark(); return answer }
      catch { await ended.mark(); throw error }
    }
    let deadline = Date().addingTimeInterval(30)
    while await f.native.works.isEmpty, !(await ended.value), Date() < deadline { await Task.yield() }
    let refusedAtOnce = await ended.value
    XCTAssertTrue(refusedAtOnce, "the refused action ends by itself; no writer is started")
    await keeper.stop()
    let outcome = await running.result
    XCTAssertThrowsError(try outcome.get()) { XCTAssertTrue(String(describing: $0).contains("unavailable"), "\($0)") }
    let kinds = await collected.value
    XCTAssertTrue(kinds.contains("app-chats"), "subscriptions see changes until their attachment stops")
    let works = await f.native.works, cancelled = await f.native.cancelled
    XCTAssertTrue(works.isEmpty)
    XCTAssertEqual(cancelled, 1, "stop still cancels and joins the attachment's own work")
    do { try await keeper.retainOriginal(v1, original: await f.content.original(v1, bytes: G19.first)); XCTFail() }
    catch { XCTAssertNotNil(error) }
    // A newer graph is not detached by a repeated stop of the old adapter.
    await f.native.setMode(.honest)
    let lifetime = CloudArrivalWriteLifetime()
    let newer = try await f.attach(owner, lifetime: lifetime)
    await keeper.stop()
    let usable = await newer.canDeleteEverywhere()
    XCTAssertTrue(usable)
    await newer.stop()
  }

  func testNoAIToolOrUnverifiedPathReachesTheRawBin() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let keeper = try await f.attach(f.owner())
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let item = try await f.item(keeper, v1)
    _ = try await keeper.arrivalW8Perform(.delete([item], [v1], .everywhere, f.actor(.person)), lease: f.lease)
    _ = try await f.publish(keeper, [v1], actor: f.actor(.person), scope: .everywhere)
    // Put back by local group alone is refused: only authenticated history restores raw chats.
    do { _ = try await keeper.putBackGroup(G19.group); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidHistory) }
    do { _ = try await keeper.arrivalW8Perform(.putBack(G19.group), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidHistory) }
    // A removal without verified service context has no clock fallback.
    let tombstone = try XCTUnwrap(try W8.publication([v1], scope: .everywhere, actor: f.actor(.person)).entries.first)
    do { _ = try await keeper.arrivalW8Perform(.remove(tombstone, try W8.intent(tombstone)), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidHistory) }
    // An AI delete with no attributable session is refused; with one it needs no extra question.
    let v2 = try await f.current(keeper, record: "chat-two", version: G19.v2, bytes: G19.second)
    let second = try await f.item(keeper, v2)
    let anonymous = CloudDeleteActor(by: .ai, mac: G19.device, macName: "Synthetic Mac", at: 1_000, group: G19.otherGroup)
    do { _ = try await keeper.arrivalW8Perform(.delete([second], [v2], .everywhere, anonymous), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? W8.Failure, .invalidAuthority) }
    guard case .group(let group) = try await keeper.arrivalW8Perform(.delete([second], [v2], .everywhere,
      f.actor(.ai, group: G19.otherGroup)), lease: f.lease) else { return XCTFail() }
    XCTAssertEqual(group.by, .ai)
    await keeper.stop()
  }

  func testVerifiedRemoteRemovalRemovesOnlyItsHeadOnceAndKeepsTheBinCopy() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let remote = f.actor(.person, mac: G19.otherDevice)
    let tombstone = try XCTUnwrap(try W8.publication([v1], scope: .everywhere, actor: remote).entries.first)
    let intent = try W8.intent(tombstone)
    let generation = try ArrivalCounter(3)
    guard case .receipt(let receipt) = try await keeper.arrivalW8Perform(.removeVerified(tombstone, intent, generation, 5_000),
      lease: f.lease) else { return XCTFail() }
    XCTAssertEqual(receipt.versionId, tombstone.versionId)
    _ = try await keeper.arrivalW8Perform(.removeVerified(tombstone, intent, generation, 5_000), lease: f.lease)
    let works = await f.native.works
    XCTAssertEqual(works.map(\.action), [.remove], "a replayed verified removal is not applied twice")
    let state = await owner.rawState
    XCTAssertTrue(state.heads.isEmpty)
    XCTAssertEqual(state.removals.values.first?.originals, [BackendCloudChatsDeleteOwner.rawKey(v1)])
    XCTAssertEqual(state.removals.values.first?.committedAt, 5_000)
    let older = try ArrivalCounter(2)
    let other = try XCTUnwrap(try W8.publication([v1], scope: .everywhere,
      actor: f.actor(.person, mac: G19.otherDevice, group: G19.otherGroup)).entries.first)
    do { _ = try await keeper.arrivalW8Perform(.removeVerified(other, try W8.intent(other), older, 5_000), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .changed) }
    await keeper.stop()
  }

  func testRemoveNowReleasesOnlyUnreferencedOriginalsAfterJournalingTheirRetirement() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let v2 = try await f.current(keeper, record: "chat-two", version: G19.v2, bytes: G19.second)
    let one = try await f.item(keeper, v1), two = try await f.item(keeper, v2)
    _ = try await keeper.arrivalW8Perform(.delete([one], [v1], .everywhere, f.actor(.person)), lease: f.lease)
    _ = try await f.publish(keeper, [v1], actor: f.actor(.person), scope: .everywhere)
    let cloud = f.actor(.person, group: G19.otherGroup)
    _ = try await keeper.arrivalW8Perform(.delete([two], [v2], .cloud, cloud), lease: f.lease)
    _ = try await f.publish(keeper, [v2], actor: cloud, scope: .cloud)
    try await keeper.deleteForGood([one, two])
    let released = await f.native.released
    XCTAssertEqual(released.flatMap { $0 }.map(\.entry), [v1], "this Mac's Cloud-only copy is still current and stays")
    let state = await owner.rawState
    XCTAssertTrue(state.retiring.isEmpty)
    XCTAssertTrue(state.removals.isEmpty)
    XCTAssertNil(state.versions[BackendCloudChatsDeleteOwner.rawKey(v1)])
    XCTAssertNotNil(state.versions[BackendCloudChatsDeleteOwner.rawKey(v2)])
    // A purged chat's stale catalog entry cannot bring it back from a replayed capture.
    _ = try await f.retain(keeper, v1)
    let heads = await owner.rawState.heads
    XCTAssertNil(heads[BackendCloudChatsDeleteOwner.rawIdentity(v1)])
    await keeper.stop()
  }

  func testBinPeriodEndsThirtyDaysAfterServiceAcceptanceWhileCurrentChatsNeverAgeOut() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let v1 = try await f.current(keeper, version: G19.v1, bytes: G19.first)
    let kept = try await f.current(keeper, record: "chat-two", version: G19.v2, bytes: G19.second)
    let item = try await f.item(keeper, v1)
    _ = try await keeper.arrivalW8Perform(.delete([item], [v1], .everywhere, f.actor(.person)), lease: f.lease)
    _ = try await f.publish(keeper, [v1], actor: f.actor(.person), scope: .everywhere)
    f.clock.set(try W8.retentionEnd(5_000))
    let groups = try await keeper.binGroups()
    XCTAssertTrue(groups.isEmpty)
    let removal = try W8.publication([v1], scope: .everywhere, actor: f.actor(.person)).entries
    do { _ = try await keeper.arrivalW8Perform(.restore([v1], removal, G19.group), lease: f.lease); XCTFail() }
    catch { XCTAssertEqual(error as? BackendArrivalRawChatFailure, .expired) }
    await keeper.stop()
    // Far past every retention, a fresh activation keeps the current chat and its bytes.
    f.clock.set(Int64(9_000_000_000_000))
    let restarted = f.owner()
    let again = try await f.attach(restarted, lifetime: CloudArrivalWriteLifetime())
    let state = await restarted.rawState
    XCTAssertEqual(state.heads[BackendCloudChatsDeleteOwner.rawIdentity(kept)], BackendCloudChatsDeleteOwner.rawKey(kept))
    let released = await f.native.released.flatMap { $0 }.map(\.entry)
    XCTAssertEqual(released, [v1])
    let bytes = try await again.manualAccess().open(try await f.item(again, kept).id, nil)
    XCTAssertEqual(bytes, G19.second)
    await again.stop()
  }

  func testAncestryDecidesTheCurrentChatBeforeClocksAndLosersStayRetained() async throws {
    let f = try G19Fixture(); defer { f.remove() }
    let owner = f.owner()
    let keeper = try await f.attach(owner)
    let (v1, v2) = try await f.twoVersions(keeper)
    XCTAssertLessThan(v2.modifiedAt, v1.modifiedAt, "the descendant carries the older clock")
    // A replayed ancestor never becomes current again.
    _ = try await keeper.arrivalW8Perform(.catalog([v1]), lease: f.lease)
    var state = await owner.rawState
    XCTAssertEqual(state.heads[BackendCloudChatsDeleteOwner.rawIdentity(v1)], BackendCloudChatsDeleteOwner.rawKey(v2))
    // A concurrent sibling that loses stays retained as a replaced original, raw bytes intact.
    let sibling = try G19.entry(version: G19.v4, parents: [G19.v1], modifiedAt: 40, bytes: Data("sibling words".utf8))
    _ = try await f.retain(keeper, sibling)
    _ = try await keeper.arrivalW8Perform(.catalog([sibling]), lease: f.lease)
    state = await owner.rawState
    XCTAssertEqual(state.heads[BackendCloudChatsDeleteOwner.rawIdentity(v1)], BackendCloudChatsDeleteOwner.rawKey(v2))
    XCTAssertEqual(state.versions[BackendCloudChatsDeleteOwner.rawKey(sibling)]?.replacedAt, v2.modifiedAt)
    let id = try await f.item(keeper, v2).id
    let loser = try await keeper.manualAccess().open(id, G19.v4)
    XCTAssertEqual(loser, Data("sibling words".utf8))
    await keeper.stop()
  }
}

// MARK: - Synthetic fixture

enum G19 {
  static let subject = ArrivalB9Fixtures.subject
  static let otherSubject = ArrivalB9Fixtures.otherSubject
  static let device = ArrivalB9Fixtures.device
  static let otherDevice = "a1900000-0000-4000-8000-0000000000d2"
  static let request = ArrivalB9Fixtures.request
  static let group = "a1900000-0000-4000-8000-0000000000a1"
  static let otherGroup = "a1900000-0000-4000-8000-0000000000a2"
  static let bundle = "a1900000-0000-4000-8000-0000000000b1"
  static let v1 = "a1900000-0000-4000-8000-000000000001"
  static let v2 = "a1900000-0000-4000-8000-000000000002"
  static let v3 = "a1900000-0000-4000-8000-000000000003"
  static let v4 = "a1900000-0000-4000-8000-000000000004"
  static let restored = "a1900000-0000-4000-8000-000000000005"
  static let first = Data("{\"events\":[{\"text\":\"first synthetic words\"}]}".utf8)
  static let second = Data("{\"events\":[{\"text\":\"second synthetic words\"}]}".utf8)

  static func entry(record: String = "chat-one", version: String, parents: [String] = [], modifiedAt: Int64,
    bytes: Data, device: String = device) throws -> ArrivalEntry {
    let hash = CloudSyncBytes.hash(bytes), length = try ArrivalCounter(Int64(bytes.count))
    let identity = BackendArrivalAppChats.Identity(recordId: record, conversationId: "synthetic-" + record, kind: .chat,
      file: try PortablePath(anchor: .deck, segments: ["session-chats", "tab", "synthetic", record + ".json"]),
      row: .init(id: "synthetic-" + record, name: "Synthetic chat", type: .chat))
    let slice = ArrivalSlice(bundleId: bundle, partNumber: 1, offset: .zero, length: length, sha256: hash)
    let made = BackendArrivalAppChats.Record(owner: .app, sourceId: "session-chats", relative: "tab/synthetic/" + record + ".json",
      identity: identity, rawBytes: length, rawSha256: hash, normalizedSha256: hash,
      ranges: [.init(offset: 0, length: bytes.count, sha256: hash, slice: slice, sourceVersionId: version)],
      versionId: version, parents: parents, originDeviceId: device, modifiedAt: modifiedAt, keyEpoch: 1)
    return try made.entry()
  }

  static func receipt(_ answer: ArrivalIndexAnswer, at: Int64 = 5_000) throws -> ArrivalIndexPublished {
    .init(requestId: answer.requestId, generation: answer.generation, parentGeneration: try .init(answer.generation.value - 1),
      descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: try .init(8), committedAt: at)
  }

  static func detachedBinding(_ f: G19Fixture) throws -> BackendArrivalRawChatBinding {
    .init(id: UUID(), lifetime: CloudArrivalWriteLifetime(), content: f.content.port,
      custody: try f.custody(CloudArrivalWriteLifetime()), publications: f.journal.port)
  }
}

final class G19Clock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Int64
  init(_ value: Int64) { self.value = value }
  func now() -> Int64 { lock.withLock { value } }
  func set(_ next: Int64) { lock.withLock { value = next } }
}

/// Stands in for the G05 content adapter: bytes are bound to an original and re-read by range.
actor G19Content {
  private var stored: [String: Data] = [:]
  private var service: [String: Data] = [:]
  private(set) var registered: [ArrivalEntry] = []
  private(set) var reads = 0
  private var tamper = false
  func setTamper(_ value: Bool) { tamper = value }
  func serviceHolds(_ entry: ArrivalEntry, bytes: Data) { service[entry.versionId] = bytes }
  func serviceBytes(_ version: String) throws -> Data {
    guard let bytes = service[version] else { throw ArrivalFailure.unavailable }
    return bytes
  }
  func bytes(_ original: ArrivalPinnedRangeStage.Original) throws -> Data {
    guard let bytes = stored[original.originalId] else { throw ArrivalFailure.unavailable }
    return bytes
  }
  func original(_ entry: ArrivalEntry, bytes: Data) -> ArrivalPinnedRangeStage.Original {
    let made = ArrivalPinnedRangeStage.Original(sourceId: "synthetic-raw-chat", originalId: entry.versionId,
      rawBytes: Int64(bytes.count), rawSha256: CloudSyncBytes.hash(bytes), storageClass: entry.storageClass, keyEpoch: entry.keyEpoch)
    stored[made.originalId] = bytes
    return made
  }
  func read(_ original: ArrivalPinnedRangeStage.Original, _ offset: Int64, _ maximum: Int) throws -> Data {
    reads += 1
    guard var data = stored[original.originalId] else { throw ArrivalFailure.unavailable }
    if tamper { data = Data(data.reversed()) }
    let begin = Int(offset)
    guard begin < data.count else { return Data() }
    return data.subdata(in: begin..<min(data.count, begin + maximum))
  }
  func retain(_ entry: ArrivalEntry, _ read: @escaping @Sendable (Int64, Int) async throws -> Data) async throws -> ArrivalPinnedRangeStage.Original {
    var data = Data()
    while true {
      let chunk = try await read(Int64(data.count), 4_096)
      if chunk.isEmpty { break }
      data += chunk
    }
    guard CloudSyncBytes.hash(data) == entry.rawSha256 else { throw ArrivalFailure.unavailable }
    return original(entry, bytes: data)
  }
  func register(_ entry: ArrivalEntry) { registered.append(entry) }
  nonisolated var port: BackendArrivalRawChatContent {
    .init(read: { try await self.read($0, $1, $2) }, retain: { try await self.retain($0, $1) },
      authored: { entry, _ in await self.register(entry) })
  }
}

/// Stands in for the native provider/Hoot writer: idempotent by work id, authors real descendants.
actor G19Native {
  enum Mode: Sendable { case honest, wrongParents, waitForDetach, invalidate(CloudArrivalWriteLifetime) }
  let content: G19Content
  private var mode = Mode.honest
  private(set) var works: [BackendArrivalRawChatCustody.Work] = []
  private(set) var released: [[BackendArrivalRawChatCustody.Authored]] = []
  private(set) var cancelled = 0
  private var observers: [AsyncStream<BackendArrivalW4AI.Event>.Continuation] = []
  init(content: G19Content) { self.content = content }
  func setMode(_ value: Mode) { mode = value }
  func perform(_ work: BackendArrivalRawChatCustody.Work,
    _ authority: BackendArrivalRawChatCustody.Authority) async throws -> BackendArrivalRawChatCustody.Result {
    works.append(work)
    switch mode {
    case .waitForDetach: while (try? authority.check()) != nil { await Task.yield() }
    case .invalidate(let lifetime): lifetime.invalidate()
    case .honest, .wrongParents: try authority.check()
    }
    let wrong: Bool
    if case .wrongParents = mode { wrong = true } else { wrong = false }
    var authored: [BackendArrivalRawChatCustody.Authored] = []
    switch work.action {
    case .remove: break
    case .useVersion:
      guard let chosen = work.originals.first, let head = work.current.first else { throw ArrivalFailure.unavailable }
      let bytes = try await content.bytes(chosen.original)
      let made = try G19.entry(record: head.recordId, version: G19.v3, parents: wrong ? [] : [head.versionId],
        modifiedAt: 2_000, bytes: bytes)
      authored.append(.init(entry: made, original: await content.original(made, bytes: bytes)))
    case .restore:
      for entry in work.current {
        let bytes = try await content.serviceBytes(entry.versionId)
        let parents = wrong ? [] : work.heads.filter { $0.recordId == entry.recordId }.map(\.versionId)
        let made = try G19.entry(record: entry.recordId, version: G19.restored, parents: parents, modifiedAt: 3_000, bytes: bytes)
        authored.append(.init(entry: made, original: await content.original(made, bytes: bytes)))
      }
    }
    return .init(workId: work.id, authored: authored, writerReceipt: "synthetic-writer-" + String(work.id.utf8.count))
  }
  func release(_ values: [BackendArrivalRawChatCustody.Authored]) { released.append(values) }
  func observe() -> BackendArrivalW4AI.Observation {
    let pair = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
    observers.append(pair.continuation)
    return .init(events: pair.stream, cancel: { await self.cancel() })
  }
  func cancel() {
    cancelled += 1
    for observer in observers { observer.finish() }
    observers.removeAll()
  }
  func emit(_ event: BackendArrivalW4AI.Event) { for observer in observers { observer.yield(event) } }
}

/// Stands in for the G09 publication journal: accepted receipts and per-owner acknowledgements.
actor G19Journal {
  private var accepted: [String: ArrivalIndexPublished] = [:]
  private(set) var acknowledged: [String] = []
  func accept(_ receipt: ArrivalIndexPublished) { accepted[receipt.requestId] = receipt }
  func lookup(_ request: String) -> ArrivalIndexPublished? { accepted[request] }
  func acknowledge(_ request: String, _ owner: String) throws {
    guard accepted[request] != nil else { throw ArrivalFailure.unavailable }
    acknowledged.append(request + "|" + owner)
  }
  nonisolated var port: BackendArrivalRawChatPublications {
    .init(accepted: { await self.lookup($0) }, acknowledge: { try await self.acknowledge($0, $1) })
  }
}

actor G19Flag {
  private(set) var value = false
  func mark() { value = true }
}

final class G19Fixture: @unchecked Sendable {
  let root: URL
  let file: URL
  let clock = G19Clock(10_000)
  let content = G19Content()
  let native: G19Native
  let journal = G19Journal()
  let lifetime = CloudArrivalWriteLifetime()
  /// W8's own attachment fence; the account half is the keeper's lifetime.
  let attachment = CloudArrivalWriteLifetime()
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g19-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    file = root.appendingPathComponent("bin.json")
    native = G19Native(content: content)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func item(_ keeper: BackendArrivalRawChatAdapter, _ entry: ArrivalEntry) async throws -> CloudDeleteItem {
    let found = try await keeper.arrivalW8Item(entry)
    return try XCTUnwrap(found)
  }
  var lease: BackendArrivalW8Delete.Lease { .init(account: lifetime, attachment: attachment) }
  func owner() -> BackendCloudChatsDeleteOwner {
    let time = self.clock
    return .init(bin: { _, _, _ in false }, file: file, clock: { time.now() })
  }
  func custody(_ lifetime: CloudArrivalWriteLifetime, subject: String = G19.subject) throws -> BackendArrivalRawChatCustody {
    let native = native
    return try .init(subject: subject, deviceId: G19.device, lifetime: lifetime, current: { lifetime.isActive },
      perform: { try await native.perform($0, $1) },
      release: { values, authority in try authority.check(); await native.release(values) },
      observe: { await native.observe() })
  }
  func attach(_ owner: BackendCloudChatsDeleteOwner, lifetime: CloudArrivalWriteLifetime? = nil) async throws -> BackendArrivalRawChatAdapter {
    let lifetime = lifetime ?? self.lifetime
    try await owner.rawBindCustody(custody(lifetime), publications: journal.port, lifetime: lifetime)
    return try await owner.rawAttach(content: content.port, lifetime: lifetime)
  }
  func actor(_ by: CloudDeleteBy, mac: String = G19.device, group: String = G19.group) -> CloudDeleteActor {
    .init(by: by, mac: mac, macName: "Synthetic Mac", session: by == .ai ? "Synthetic session" : nil,
      agent: by == .ai ? "Synthetic agent" : nil, at: 1_000, group: group)
  }
  @discardableResult
  func retain(_ keeper: BackendArrivalRawChatAdapter, _ entry: ArrivalEntry) async throws -> ArrivalPinnedRangeStage.Original {
    let bytes: Data = entry.rawSha256 == CloudSyncBytes.hash(G19.first) ? G19.first
      : entry.rawSha256 == CloudSyncBytes.hash(G19.second) ? G19.second : Data("sibling words".utf8)
    let original = await content.original(entry, bytes: bytes)
    try await keeper.retainOriginal(entry, original: original)
    return original
  }
  /// A verified catalog entry whose original is retained becomes the current chat.
  func current(_ keeper: BackendArrivalRawChatAdapter, record: String = "chat-one", version: String,
    bytes: Data) async throws -> ArrivalEntry {
    let entry = try G19.entry(record: record, version: version, modifiedAt: 100, bytes: bytes)
    let original = await content.original(entry, bytes: bytes)
    _ = try await keeper.arrivalW8Perform(.catalog([entry]), lease: lease)
    try await keeper.retainOriginal(entry, original: original)
    return entry
  }
  /// v1, then its descendant v2 that carries an OLDER clock: v2 is current, v1 a replaced version.
  func twoVersions(_ keeper: BackendArrivalRawChatAdapter) async throws -> (ArrivalEntry, ArrivalEntry) {
    let v1 = try G19.entry(version: G19.v1, modifiedAt: 100, bytes: G19.first)
    let v2 = try G19.entry(version: G19.v2, parents: [G19.v1], modifiedAt: 50, bytes: G19.second)
    try await retain(keeper, v1)
    try await retain(keeper, v2)
    _ = try await keeper.arrivalW8Perform(.catalog([v1]), lease: lease)
    _ = try await keeper.arrivalW8Perform(.catalog([v2]), lease: lease)
    return (v1, v2)
  }
  /// Service acceptance through the common journal, then the receiver-verified accepted index.
  @discardableResult
  func publish(_ keeper: BackendArrivalRawChatAdapter, _ entries: [ArrivalEntry], actor: CloudDeleteActor,
    scope: CloudDeleteScope) async throws -> BackendArrivalW8Delete.PendingPublication {
    let pending = try BackendArrivalB9KeeperTransactions.pending(entries: entries, intent: actor.intent(place: "arrival", scope: scope))
    let verified = try await ArrivalB9Fixtures.verified(pending.entries, intent: pending.intent)
    let receipt = try G19.receipt(verified.answer)
    await journal.accept(receipt)
    _ = try await keeper.arrivalW8Perform(.recordPublication(pending, receipt), lease: lease)
    try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(verified.index) {
      _ = try await keeper.arrivalW8Perform(.published(pending, receipt), lease: lease)
    }
    return pending
  }
}
