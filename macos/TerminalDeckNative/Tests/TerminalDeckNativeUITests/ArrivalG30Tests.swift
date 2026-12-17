import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Source-only fixtures: scratch owners and synthetic signed publications. No process is launched.
final class ArrivalG30Tests: XCTestCase, @unchecked Sendable {
  private static let subject = "30000000-0000-4000-8000-000000000001"
  private static let device = "30000000-0000-4000-8000-000000000002"
  private static let at: Int64 = 1_800_000_000_000

  private actor Claims: BackendArrivalBackgroundClaimsV2 {
    struct Call: Equatable, Sendable {
      let operation: String
      let lease: BackendArrivalBackgroundLeaseV2?
      let request: String
      let generation: String?
    }
    let lease: BackendArrivalBackgroundLeaseV2
    let running: BackendArrivalBackgroundRunningV2
    var calls: [Call] = []
    var legacyCalls: [String] = []
    var busy = false
    var lost = false
    var fail = false
    init() {
      lease = .init(leaseId: UUID().uuidString.lowercased(), itemId: "owned-item", deviceId: ArrivalG30Tests.device,
        requestId: UUID().uuidString.lowercased(), definitionHash: String(repeating: "a", count: 64), fence: "9007199254740993")
      running = .init(deviceId: "30000000-0000-4000-8000-000000000003", deviceName: "Synthetic source Mac",
        since: ArrivalG30Tests.at, expiresAt: ArrivalG30Tests.at + 180_000)
    }
    func configure(busy: Bool = false, lost: Bool = false, fail: Bool = false) {
      self.busy = busy; self.lost = lost; self.fail = fail
    }
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String, generation: String) async throws -> BackendArrivalBackgroundClaimV2 {
      guard itemId == lease.itemId, deviceId == lease.deviceId, requestId == lease.requestId,
        definitionHash == lease.definitionHash else { throw BackendArrivalB8Failure.changed }
      calls.append(.init(operation: "claim", lease: nil, request: requestId, generation: generation))
      if fail { throw BackendArrivalB8Failure.changed }
      if busy { return .busy(running: running, generation: "9007199254740995") }
      return .acquired(lease: lease, since: ArrivalG30Tests.at, expiresAt: ArrivalG30Tests.at + 180_000,
        renewAfterMs: 30_000, generation: "9007199254740994")
    }
    func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) async throws -> BackendArrivalBackgroundObservationV2 {
      calls.append(.init(operation: "renew", lease: lease, request: requestId, generation: generation))
      if fail { throw BackendArrivalB8Failure.changed }
      return observation()
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
      requestId: String) async throws -> BackendArrivalBackgroundObservationV2 {
      calls.append(.init(operation: "is-current", lease: lease, request: requestId, generation: nil))
      if fail { throw BackendArrivalB8Failure.changed }
      return observation()
    }
    private func observation() -> BackendArrivalBackgroundObservationV2 {
      .init(current: !lost, expiresAt: lost ? nil : ArrivalG30Tests.at + 210_000,
        renewAfterMs: lost ? nil : 30_000, generation: "9007199254740996", running: lost ? running : nil)
    }
    func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
      generation: String) async throws -> BackendArrivalBackgroundReleaseV2 {
      calls.append(.init(operation: "release", lease: lease, request: requestId, generation: generation))
      if fail { throw BackendArrivalB8Failure.changed }
      return .init(released: !lost, generation: "9007199254740997")
    }
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) async throws -> BackendArrivalBackgroundClaim {
      legacyCalls.append("claim"); return .busy
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool {
      legacyCalls.append("is-current"); return false
    }
    func release(_ lease: BackendArrivalBackgroundLease) async throws { legacyCalls.append("release") }
  }
  private struct LegacyClaims: BackendArrivalBackgroundLeasePort {
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) async throws -> BackendArrivalBackgroundClaim { .busy }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool { false }
    func release(_ lease: BackendArrivalBackgroundLease) async throws {}
  }

  func testV2AcquisitionPreservesSixFieldsGenerationAndAcknowledgedExpiry() async throws {
    let owner = Claims(), lease = await owner.lease
    let erased: any BackendArrivalBackgroundLeasePort = owner
    let boundary: any BackendArrivalBackgroundClaimsV2 = BackendArrivalB8ClaimBoundary(owner: erased)
    let result = try await boundary.claim(itemId: lease.itemId, deviceId: lease.deviceId, requestId: lease.requestId,
      definitionHash: lease.definitionHash, generation: "0")
    guard case .acquired(let returned, let since, let expiry, let renew, let generation) = result else {
      return XCTFail("Acquisition lost its V2 receipt")
    }
    XCTAssertEqual(returned, lease)
    XCTAssertEqual(since, Self.at)
    XCTAssertEqual(expiry, Self.at + 180_000)
    XCTAssertEqual(renew, 30_000)
    XCTAssertEqual(generation, "9007199254740994")
    let calls = await owner.calls, legacy = await owner.legacyCalls
    XCTAssertEqual(calls, [.init(operation: "claim", lease: nil, request: lease.requestId, generation: "0")])
    XCTAssertTrue(legacy.isEmpty)
  }

  func testBusyKeepsActualOwnerNameSinceExpiryAndMutationGeneration() async throws {
    let owner = Claims(), lease = await owner.lease
    await owner.configure(busy: true)
    let result = try await BackendArrivalB8ClaimBoundary(owner: owner).claim(itemId: lease.itemId,
      deviceId: lease.deviceId, requestId: lease.requestId, definitionHash: lease.definitionHash, generation: "12")
    guard case .busy(let running, let generation) = result else { return XCTFail("Expected busy") }
    XCTAssertEqual(running.deviceName, "Synthetic source Mac")
    XCTAssertEqual(running.deviceId, "30000000-0000-4000-8000-000000000003")
    XCTAssertEqual(running.since, Self.at)
    XCTAssertEqual(running.expiresAt, Self.at + 180_000)
    XCTAssertEqual(generation, "9007199254740995")
  }

  func testRenewForwardsImmutableFenceAndSeparateOperationUUID() async throws {
    let owner = Claims(), lease = await owner.lease, request = UUID().uuidString.lowercased()
    let result = try await BackendArrivalB8ClaimBoundary(owner: owner).renew(lease, requestId: request, generation: "41")
    XCTAssertEqual(result.expiresAt, Self.at + 210_000)
    XCTAssertEqual(result.renewAfterMs, 30_000)
    XCTAssertEqual(result.generation, "9007199254740996")
    let calls = await owner.calls
    XCTAssertEqual(calls, [.init(operation: "renew", lease: lease, request: request, generation: "41")])
    XCTAssertNotEqual(request, lease.requestId)
  }

  func testCurrentLossPreservesNullDeadlineNamedReplacementAndGeneration() async throws {
    let owner = Claims(), lease = await owner.lease, request = UUID().uuidString.lowercased()
    await owner.configure(lost: true)
    let result = try await BackendArrivalB8ClaimBoundary(owner: owner).isCurrent(lease, requestId: request)
    XCTAssertFalse(result.current)
    XCTAssertNil(result.expiresAt)
    XCTAssertNil(result.renewAfterMs)
    XCTAssertEqual(result.running?.deviceName, "Synthetic source Mac")
    XCTAssertEqual(result.generation, "9007199254740996")
    let calls = await owner.calls
    XCTAssertEqual(calls, [.init(operation: "is-current", lease: lease, request: request, generation: nil)])
  }

  func testFalseReleaseStillReturnsAdvancedGenerationWithoutChangingFence() async throws {
    let owner = Claims(), lease = await owner.lease, request = UUID().uuidString.lowercased()
    await owner.configure(lost: true)
    let result = try await BackendArrivalB8ClaimBoundary(owner: owner).release(lease, requestId: request, generation: "42")
    XCTAssertFalse(result.released)
    XCTAssertEqual(result.generation, "9007199254740997")
    let calls = await owner.calls
    XCTAssertEqual(calls, [.init(operation: "release", lease: lease, request: request, generation: "42")])
  }

  func testExactRetryIsForwardedUnchangedAndBoundaryInventsNoReconciliation() async throws {
    let owner = Claims(), lease = await owner.lease, request = UUID().uuidString.lowercased()
    let boundary = BackendArrivalB8ClaimBoundary(owner: owner)
    for _ in 0..<2 { _ = try await boundary.renew(lease, requestId: request, generation: "93") }
    let calls = await owner.calls
    XCTAssertEqual(calls.count, 2)
    XCTAssertEqual(calls.first, calls.last)
    await owner.configure(fail: true)
    do { _ = try await boundary.release(lease, requestId: request, generation: "94"); XCTFail("Must propagate provider failure") }
    catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .changed) }
    let after = await owner.calls
    XCTAssertEqual(after.count, 3)
    XCTAssertEqual(after.last?.generation, "94")
  }

  func testNilAndLegacyOwnersRefuseEveryV2OperationWithoutFallback() async throws {
    let provider = Claims(), lease = await provider.lease
    let boundaries = [BackendArrivalB8ClaimBoundary(owner: nil), BackendArrivalB8ClaimBoundary(owner: LegacyClaims())]
    for boundary in boundaries {
      let operations: [@Sendable () async throws -> Void] = [
        { _ = try await boundary.claim(itemId: lease.itemId, deviceId: lease.deviceId, requestId: lease.requestId,
          definitionHash: lease.definitionHash, generation: "0") },
        { _ = try await boundary.renew(lease, requestId: UUID().uuidString, generation: "1") },
        { _ = try await boundary.isCurrent(lease, requestId: UUID().uuidString) },
        { _ = try await boundary.release(lease, requestId: UUID().uuidString, generation: "1") }
      ]
      for operation in operations {
        do { try await operation(); XCTFail("Missing V2 supplier cannot authorize work") }
        catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .accountClaimUnavailable) }
      }
    }
  }

  func testLegacySignaturesStillReachTheSameSupplier() async throws {
    let owner = Claims(), lease = await owner.lease
    let boundary: any BackendArrivalBackgroundLeasePort = BackendArrivalB8ClaimBoundary(owner: owner)
    let result = try await boundary.claim(itemId: lease.itemId, deviceId: lease.deviceId,
      requestId: lease.requestId, definitionHash: lease.definitionHash)
    XCTAssertEqual(result, .busy)
    let old = BackendArrivalBackgroundLease(leaseId: lease.leaseId, itemId: lease.itemId,
      deviceId: lease.deviceId, requestId: lease.requestId, definitionHash: lease.definitionHash)
    let current = try await boundary.isCurrent(old)
    XCTAssertFalse(current)
    try await boundary.release(old)
    let legacy = await owner.legacyCalls, calls = await owner.calls
    XCTAssertEqual(legacy, ["claim", "is-current", "release"])
    XCTAssertTrue(calls.isEmpty)
  }

  private struct Disk {
    let root: URL
    init() throws {
      root = Bundle(for: ArrivalG30Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG30-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func close() { try? FileManager.default.removeItem(at: root) }
    func read(_ name: String) throws -> BackendArrivalB8Records {
      try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: root.appendingPathComponent(name)))
    }
    func write(_ records: BackendArrivalB8Records, name: String = "records.json") throws {
      let file = root.appendingPathComponent(name)
      try BackendAccountFiles.writeAtomic(CloudWire.canonical(records), to: file)
      try BackendCloudBrainMemoryHash.synchronize(file)
    }
  }
  private func entry(_ id: String = "owned-item", value: String = "original", parent: ArrivalEntry? = nil) throws -> ArrivalEntry {
    try BackendArrivalB8Records.definition(kind: "background", id: id, project: nil,
      value: CloudValue(.object([.init("name", .string(value))])), device: Self.device, epoch: 1,
      parent: parent, at: parent.map { $0.modifiedAt + 1 } ?? Self.at)
  }
  private func history(_ id: String = "report", value: String = "result") throws -> ArrivalEntry {
    try BackendArrivalHistory.entry(.init(category: .routineReport, id: id,
      value: CloudValue(.object([.init("result", .string(value)), .init("running", .bool(true))]))),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [], deviceId: Self.device,
        modifiedAt: Self.at, keyEpoch: 1))
  }
  private func actor(group: String = UUID().uuidString.lowercased(), by: CloudDeleteBy = .person) -> CloudDeleteActor {
    .init(by: by, mac: Self.device, macName: "Synthetic Mac", session: by == .ai ? "Synthetic agent session" : nil,
      agent: by == .ai ? "Synthetic agent" : nil, at: Self.at + 1_000, group: group)
  }
  private func deletion(_ entries: [ArrivalEntry], scope: CloudDeleteScope = .everywhere,
    by actor: CloudDeleteActor? = nil) throws -> (BackendArrivalB8Records, BackendArrivalW8Delete.PendingPublication) {
    var records = BackendArrivalB8Records()
    for entry in entries { try records.adopt(entry) }
    _ = try records.perform(.delete(entries.map(BackendArrivalB8Records.item), entries, scope, actor ?? self.actor()),
      device: Self.device, epoch: 1)
    return (records, try XCTUnwrap(records.pending.first))
  }
  private func receipt(_ pending: BackendArrivalW8Delete.PendingPublication,
    request: String = UUID().uuidString.lowercased(), at: Int64 = ArrivalG30Tests.at + 10_000) throws -> ArrivalIndexPublished {
    .init(requestId: request, generation: try .init(2), parentGeneration: try .init(1),
      descriptorHash: String(repeating: "b", count: 64),
      inventory: try CloudArrivalAccountCatalog.inventory(pending.entries, expectedKinds: Set(pending.entries.map(\.kind)), complete: true),
      sequence: try .init(9), committedAt: at)
  }
  private func acceptedRemoval(_ entries: [ArrivalEntry], scope: CloudDeleteScope = .everywhere) throws -> BackendArrivalB8Records {
    let (prepared, pending) = try deletion(entries, scope: scope)
    var records = prepared
    for removal in pending.entries {
      _ = try records.perform(.removeVerified(removal, BackendArrivalW8Delete.intent(removal), try .init(2), Self.at + 10_000),
        device: Self.device, epoch: 1)
    }
    records.pending = []
    return records
  }

  func testDeleteUsesTheExactCommonPublicationAndOriginalBody() throws {
    let original = try entry(), author = actor(by: .ai)
    let (records, pending) = try deletion([original], by: author)
    let common = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: author)
    XCTAssertEqual(pending.entries, common.entries)
    XCTAssertEqual(pending.intent, common.intent)
    XCTAssertEqual(records.bins[BackendArrivalB8Records.key(original)]?.entry, original)
    XCTAssertEqual(records.catalogOriginals[BackendArrivalB8Records.key(original)], [original])
    XCTAssertTrue(records.active.isEmpty)
    XCTAssertNil(records.bins[BackendArrivalB8Records.key(original)]?.acceptedAt)
  }

  func testCatalogOriginalCustodyDoesNotPretendToPlaceDifferentCurrentBytes() throws {
    let current = try entry(value: "local"), incoming = try entry(value: "remote")
    var records = BackendArrivalB8Records()
    try records.adopt(current)
    _ = try records.perform(.catalog([incoming]), device: Self.device, epoch: 1)
    XCTAssertEqual(records.active[BackendArrivalB8Records.key(current)], current)
    XCTAssertEqual(records.catalogOriginals[BackendArrivalB8Records.key(incoming)], [incoming])
    XCTAssertTrue(records.pending.isEmpty)
  }

  func testCatalogCannotRewriteAnOriginalIdentityOrPartiallyAdoptAGroup() throws {
    let original = try entry()
    var records = BackendArrivalB8Records()
    _ = try records.perform(.catalog([original]), device: Self.device, epoch: 1)
    let changed = CloudValue(.object([.init("name", .string("modified"))]))
    let altered = ArrivalEntry(kind: original.kind, recordId: original.recordId, projectId: nil, rootId: nil,
      versionId: original.versionId, parents: [], originDeviceId: original.originDeviceId, modifiedAt: original.modifiedAt,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: original.payloadType,
      payload: changed, rawBytes: try .init(Int64(CloudWire.canonical(changed).count)),
      rawSha256: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(changed)), slices: [])
    let before = records
    XCTAssertThrowsError(try records.perform(.catalog([try entry("new-item"), altered]), device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testCatalogAndRecordedReceiptSurviveAnOwnerStateRestart() throws {
    let disk = try Disk(); defer { disk.close() }
    let original = try history()
    var (records, pending) = try deletion([original])
    let accepted = try receipt(pending)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    try disk.write(records)
    let reopened = try disk.read("records.json")
    XCTAssertEqual(reopened.pending.first?.publicationReceipt, accepted)
    XCTAssertEqual(reopened.bins[BackendArrivalB8Records.key(original)]?.entry, original)
    XCTAssertEqual(reopened.publications.values.first?.entries, pending.entries)
    XCTAssertEqual(reopened.catalogOriginals[BackendArrivalB8Records.key(original)], [original])
  }

  func testRecordReceiptNeverClearsPendingAndRejectsASecondReceipt() throws {
    var (records, pending) = try deletion([try entry()])
    let accepted = try receipt(pending)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    let before = records
    XCTAssertEqual(records.pending.count, 1)
    XCTAssertThrowsError(try records.perform(.recordPublication(pending, try receipt(pending)), device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testWrongActionCannotAttachReceiptToAnotherItemInTheSameGroup() throws {
    let author = actor(), first = try entry("one"), other = try entry("two")
    var (records, pending) = try deletion([first], by: author)
    let foreign = try BackendArrivalW8Delete.publication([other], scope: .everywhere, actor: author)
    let before = records
    XCTAssertThrowsError(try records.perform(.recordPublication(.init(entries: foreign.entries, intent: foreign.intent), try receipt(pending)),
      device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testBarePublishedReceiptCannotFinishRemovalWithoutVerifiedMembership() throws {
    var (records, pending) = try deletion([try entry()])
    let accepted = try receipt(pending)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    let before = records
    XCTAssertThrowsError(try records.perform(.published(pending, accepted), device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testUnrecordedReceiptCannotClearPendingEvenWithTheSameAction() throws {
    var (records, pending) = try deletion([try entry()])
    let before = records
    XCTAssertThrowsError(try records.perform(.published(pending, try receipt(pending)), device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testSameDeleteRequestReplaysOnlyItsOriginalGroup() throws {
    let original = try entry(), author = actor()
    var (records, pending) = try deletion([original], by: author)
    _ = try records.perform(.delete([BackendArrivalB8Records.item(original)], [original], .everywhere, author), device: Self.device, epoch: 1)
    XCTAssertEqual(records.pending, [pending])
    let before = records
    XCTAssertThrowsError(try records.perform(.delete([BackendArrivalB8Records.item(original)], [original], .cloud, author),
      device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testCloudOnlyRemovalKeepsExactDeviceBodyAndLastingMark() throws {
    let original = try entry(), (records, _) = try deletion([original], scope: .cloud)
    let key = BackendArrivalB8Records.key(original)
    XCTAssertEqual(records.active[key], original)
    XCTAssertEqual(records.disposition(original), .onlyOnThisDevice)
    let reopened = try JSONDecoder().decode(BackendArrivalB8Records.self, from: CloudWire.canonical(records))
    XCTAssertEqual(reopened.active[key]?.payload, original.payload)
    XCTAssertEqual(reopened.marks[key], records.marks[key])
  }

  func testUseVersionAuthorsFromRetainedBodyAndExactCurrentParent() throws {
    let old = try entry(value: "old"), current = try entry(value: "new", parent: old)
    var records = BackendArrivalB8Records()
    try records.adopt(old); try records.adopt(current)
    _ = try records.perform(.useVersion(BackendArrivalB8Records.key(current), old.versionId), device: Self.device, epoch: 1)
    let restored = try XCTUnwrap(records.active[BackendArrivalB8Records.key(current)])
    XCTAssertEqual(restored.payload, old.payload)
    XCTAssertEqual(restored.rawSha256, old.rawSha256)
    XCTAssertEqual(Set(restored.parents), [old.versionId, current.versionId])
    XCTAssertNotEqual(restored.versionId, old.versionId)
    XCTAssertTrue(records.versions[BackendArrivalB8Records.key(current)]?.contains(current) == true)
  }

  func testUseVersionPreservesOnlyHereButNeverOverridesNotHere() throws {
    let old = try history(value: "old"), next = try BackendArrivalHistory.entry(BackendArrivalHistory.record(old),
      revision: .init(id: UUID().uuidString.lowercased(), parents: [old.versionId], deviceId: Self.device,
        modifiedAt: old.modifiedAt + 1, keyEpoch: 1))
    for mark in [CloudLocalMark.onlyOnThisMac, .notOnThisMac] {
      var records = BackendArrivalB8Records()
      try records.adopt(old); try records.adopt(next)
      let key = BackendArrivalB8Records.key(old)
      records.marks[key] = .init(place: key, mark: mark, at: Self.at)
      if mark == .notOnThisMac {
        let before = records
        XCTAssertThrowsError(try records.selectVersion(key, version: old.versionId, device: Self.device, epoch: 1))
        XCTAssertEqual(records, before)
      } else {
        let restored = try records.selectVersion(key, version: old.versionId, device: Self.device, epoch: 1)
        XCTAssertEqual(restored.payload, old.payload)
        XCTAssertEqual(records.marks[key]?.mark, mark)
      }
    }
  }

  func testUseVersionRefusesExpiredUnknownAndAmbiguousOriginals() throws {
    let first = try entry(), second = try BackendArrivalB8Records.definition(kind: "servers", id: first.recordId,
      project: nil, value: first.payload, device: Self.device, epoch: 1, parent: nil, at: Self.at)
    var records = BackendArrivalB8Records()
    try records.adopt(first); try records.adopt(second)
    XCTAssertThrowsError(try records.selectVersion(first.recordId, version: first.versionId, device: Self.device, epoch: 1))
    XCTAssertThrowsError(try records.selectVersion(BackendArrivalB8Records.key(first), version: UUID().uuidString,
      device: Self.device, epoch: 1))
    let newer = try entry(value: "new", parent: first)
    try records.adopt(newer)
    records.retainedAt[first.versionId] = 1
    XCTAssertThrowsError(try records.selectVersion(BackendArrivalB8Records.key(first), version: first.versionId, device: Self.device, epoch: 1))
  }

  func testVerifiedRemovalUsesRetainedOriginalRatherThanEmptyTombstoneBody() throws {
    let original = try history(), author = actor()
    let prepared = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: author)
    let removal = try XCTUnwrap(prepared.entries.first)
    var records = BackendArrivalB8Records()
    _ = try records.perform(.catalog([original]), device: Self.device, epoch: 1)
    _ = try records.perform(.removeVerified(removal, BackendArrivalW8Delete.intent(removal), try .init(2), Self.at + 30_000),
      device: Self.device, epoch: 1)
    let bin = try XCTUnwrap(records.bins[BackendArrivalB8Records.key(original)])
    XCTAssertEqual(bin.entry, original)
    XCTAssertEqual(bin.acceptedAt, Self.at + 30_000)
    XCTAssertNotEqual(bin.entry.payload, removal.payload)
    XCTAssertTrue(records.active.isEmpty)
  }

  func testOldRemovalNeverDeletesAReplacementOriginal() throws {
    let old = try entry(), newer = try entry(value: "replacement", parent: old)
    let tombstone = try XCTUnwrap(BackendArrivalW8Delete.publication([old], scope: .everywhere, actor: actor()).entries.first)
    var records = BackendArrivalB8Records()
    try records.adopt(old); try records.adopt(newer)
    let before = records
    XCTAssertThrowsError(try records.perform(.removeVerified(tombstone, BackendArrivalW8Delete.intent(tombstone), try .init(2), Self.at + 30_000),
      device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testRestoreRequiresTheExactOriginalAndFreshRemovalHead() throws {
    let original = try history()
    let records = try acceptedRemoval([original])
    let key = BackendArrivalB8Records.key(original), removal = try XCTUnwrap(records.bins[key]?.removal)
    var restored = records
    let group = try XCTUnwrap(records.bins[key]?.intent.group)
    guard case .entries(let authored) = try restored.perform(.restore([original], [removal], group), device: Self.device, epoch: 1) else {
      return XCTFail("Expected authored restoration")
    }
    XCTAssertEqual(authored.first?.payload, original.payload)
    XCTAssertTrue(authored.first?.parents.contains(removal.versionId) == true)
    let restoredBody = try BackendArrivalHistory.record(XCTUnwrap(authored.first))
    let originalBody = try BackendArrivalHistory.record(original)
    XCTAssertEqual(restoredBody.value, originalBody.value)
    var wrong = records
    XCTAssertThrowsError(try wrong.perform(.restore([try history(value: "forged")], [removal], group), device: Self.device, epoch: 1))
    XCTAssertEqual(wrong, records)
    let replacement = try history(value: "intervening")
    XCTAssertThrowsError(try wrong.perform(.restore([original], [replacement], group), device: Self.device, epoch: 1))
    XCTAssertEqual(wrong, records)
  }

  private actor SealedParts: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    let key: CloudPublicJWK
    var descriptorValue: ArrivalDescriptor?
    var bytes: [Int: Data] = [:]
    init(key: CloudPublicJWK) { self.key = key }
    func save(_ part: ArrivalPart, bytes: Data) { self.bytes[part.n] = bytes }
    func finish(_ descriptor: ArrivalDescriptor) { descriptorValue = descriptor }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      guard let value = descriptorValue, value.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(value),
        descriptor: value, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      guard descriptorValue == descriptor, let value = bytes[partNumber] else { throw ArrivalFailure.unavailable }
      return value
    }
    func authorKey(deviceId: String) async throws -> CloudPublicJWK { key }
  }
  private struct ScratchRoot: ArrivalUnlockPort {
    let bytes: Data
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return bytes
    }
  }
  private struct RefusePlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws { throw ArrivalFailure.unavailable }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt { throw ArrivalFailure.unavailable }
    func abandon(entry: ArrivalEntry) async throws { throw ArrivalFailure.unavailable }
  }
  private func verified(_ entries: [ArrivalEntry], intent: ArrivalDeleteIntent? = nil,
    subject: String = ArrivalG30Tests.subject) async throws -> (ArrivalVerifiedIndex, ArrivalIndexPublished) {
    let signer = P256.Signing.PrivateKey()
    let author = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
    let parts = SealedParts(key: author), root = Data(repeating: 37, count: 32)
    let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: Set(entries.map(\.kind)), complete: true)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(2), parentGenerations: [try .init(1)],
      scanComplete: true, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    var lines = try CloudArrivalWire.encode(header) + Data([10])
    for entry in CloudArrivalAccountCatalog.ordered(entries) { lines.append(try CloudArrivalWire.encode(entry)); lines.append(10) }
    let input = lines
    let codec = CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "catalog", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: Self.at, format: CloudArrivalWire.indexFormat))
    let descriptor = try await codec.sealIndex(rootKey: root,
      signer: { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) },
      read: { offset, maximum in
        guard offset >= 0, offset < input.count else { return Data() }
        return Data(input[Int(offset)..<min(input.count, Int(offset) + maximum)])
      }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
      emit: { part, bytes in await parts.save(part, bytes: bytes) })
    await parts.finish(descriptor)
    let request = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: try .init(1), descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
      indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", members: [], deleteIntent: intent)
    let signature = CloudSecretsCrypto.encode(try signer.signature(for: CloudArrivalWire.indexSignatureMessage(subject: subject,
      request: request)).rawRepresentation)
    let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: try .init(2), descriptorHash: request.descriptorHash,
      indexBundleIds: request.indexBundleIds, inventory: inventory, createdBy: Self.device, signature: signature,
      members: [], deleteIntent: intent, publisherSignPublicJwk: author, committedAt: Self.at + 10_000)
    let receiver = CloudArrivalReceiver(subject: subject, parts: parts, trust: parts,
      unlock: ScratchRoot(bytes: root), placement: RefusePlacement())
    let index = try await receiver.readAccountCatalog(answer)
    let receipt = ArrivalIndexPublished(requestId: request.requestId, generation: answer.generation,
      parentGeneration: request.parentGeneration, descriptorHash: request.descriptorHash,
      inventory: inventory, sequence: try .init(9), committedAt: Self.at + 10_000)
    return (index, receipt)
  }

  func testVerifiedPublicationCompletesOnlyItsRecordedActionAfterRestart() async throws {
    let disk = try Disk(); defer { disk.close() }
    var (records, pending) = try deletion([try entry()])
    let (index, receipt) = try await verified(pending.entries, intent: pending.intent)
    _ = try records.perform(.recordPublication(pending, receipt), device: Self.device, epoch: 1)
    try disk.write(records)
    records = try disk.read("records.json")
    _ = try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try records.perform(.published(pending, receipt), device: Self.device, epoch: 1)
    }
    XCTAssertTrue(records.pending.isEmpty)
    XCTAssertEqual(records.publications.values.first?.publicationReceipt, receipt)
    XCTAssertEqual(records.bins.values.first?.acceptedAt, receipt.committedAt)
    XCTAssertNotEqual(records.bins.values.first?.acceptedAt, pending.intent.at)
  }

  func testVerifiedMembershipOfAnotherItemCannotClearTheRecordedAction() async throws {
    var (records, pending) = try deletion([try entry("first")])
    let (_, other) = try deletion([try entry("second")])
    let (foreign, receipt) = try await verified(other.entries, intent: other.intent)
    _ = try records.perform(.recordPublication(pending, receipt), device: Self.device, epoch: 1)
    let before = records
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(foreign) {
      try records.perform(.published(pending, receipt), device: Self.device, epoch: 1)
    })
    XCTAssertEqual(records, before)
  }

  func testVerifiedOriginalCustodyRejectsAnotherAccountBeforeWriting() async throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let original = try entry()
    let (foreign, _) = try await verified([original], subject: "30000000-0000-4000-8000-000000000099")
    XCTAssertThrowsError(try BackendArrivalB8Keep.rememberVerified(foreign, keeper: keeper, subject: Self.subject, accepts: { _ in true }))
    XCTAssertFalse(FileManager.default.fileExists(atPath: keeper.root.path))
  }

  func testVerifiedOriginalKeepsExactOriginalMetadataAcrossReopen() async throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let original = try history()
    let (index, _) = try await verified([original])
    try BackendArrivalB8Keep.rememberVerified(index, keeper: keeper, subject: Self.subject, accepts: { _ in true })
    let reopened = BackendCloudVersionKeeper(root: keeper.root)
    let recovered = try BackendArrivalB8Keep.original(reopened, kind: original.kind, id: original.recordId, payload: original.payload)
    XCTAssertEqual(recovered, original)
  }

  func testPurgingOneItemPreservesSharedReceiptOtherItemAndOrdinaryVersions() throws {
    let old = try entry("one", value: "old"), one = try entry("one", parent: old), two = try entry("two")
    var (records, pending) = try deletion([one, two])
    try records.adopt(old)
    // The old version remains independently retained, rather than becoming a Bin-only body.
    records.active[BackendArrivalB8Records.key(old)] = nil
    records.versions[BackendArrivalB8Records.key(old)] = [old]
    records.retainedAt[old.versionId] = CloudSyncBytes.now()
    let accepted = try receipt(pending)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    records.pending = []
    for key in records.bins.keys { records.bins[key]?.acceptedAt = accepted.committedAt }
    let next = try records.purging([BackendArrivalB8Records.item(one)])
    XCTAssertNil(next.bins[BackendArrivalB8Records.key(one)])
    XCTAssertNotNil(next.bins[BackendArrivalB8Records.key(two)])
    XCTAssertEqual(next.versions[BackendArrivalB8Records.key(one)], [old])
    XCTAssertEqual(next.publications, records.publications)
    XCTAssertEqual(next.accepted, records.accepted)
    XCTAssertEqual(next.catalogOriginals[BackendArrivalB8Records.key(two)], [two])
    XCTAssertNil(next.catalogOriginals[BackendArrivalB8Records.key(one)])
  }

  func testPurgingLastEligibleItemRetiresOnlyItsOriginalReceiptAndRemovalProof() throws {
    let original = try entry()
    var records = try acceptedRemoval([original])
    let (_, pending) = try deletion([original])
    // Use the actual retained removal, since a new delete has a different group identity.
    let removal = try XCTUnwrap(records.bins[BackendArrivalB8Records.key(original)]?.removal)
    let intent = try BackendArrivalW8Delete.intent(removal)
    let action = try BackendArrivalB9KeeperTransactions.pending(entries: [removal], intent: intent)
    let accepted = try receipt(pending)
    let id = try BackendArrivalB9KeeperTransactions.actionIdentity(action)
    records.publications[id] = .init(entries: action.entries, intent: action.intent, publicationReceipt: accepted)
    records.accepted[id] = accepted
    let next = try records.purging([BackendArrivalB8Records.item(original)])
    XCTAssertTrue(next.bins.isEmpty)
    XCTAssertTrue(next.catalogOriginals.isEmpty)
    XCTAssertTrue(next.publications.isEmpty)
    XCTAssertTrue(next.accepted.isEmpty)
    XCTAssertTrue(next.verifiedRemovals.isEmpty)
  }

  func testCloudOnlyPurgeLeavesExactCurrentBodyAndOnlyHereMark() throws {
    let original = try history()
    let records = try acceptedRemoval([original], scope: .cloud)
    let next = try records.purging([BackendArrivalB8Records.item(original)])
    let key = BackendArrivalB8Records.key(original)
    XCTAssertEqual(next.active[key], original)
    XCTAssertEqual(next.catalogOriginals[key], [original])
    XCTAssertEqual(next.marks[key], records.marks[key])
    XCTAssertEqual(next.disposition(original), .onlyOnThisDevice)
  }

  func testPendingRecoveryAndUnacceptedBinCannotBePurged() throws {
    let original = try entry(), (prepared, _) = try deletion([original])
    XCTAssertThrowsError(try prepared.purging([BackendArrivalB8Records.item(original)]))
    var stillPending = prepared
    stillPending.bins[BackendArrivalB8Records.key(original)]?.acceptedAt = Self.at + 10_000
    XCTAssertThrowsError(try stillPending.purging([BackendArrivalB8Records.item(original)]))
    XCTAssertEqual(stillPending.pending, prepared.pending)
  }

  func testValueOnlyPurgeRefusesToClaimPhysicalErasure() throws {
    let original = try entry()
    var records = try acceptedRemoval([original])
    let before = records
    XCTAssertThrowsError(try records.perform(.purge([BackendArrivalB8Records.item(original)]), device: Self.device, epoch: 1)) {
      XCTAssertEqual($0 as? BackendArrivalB8Failure, .ownerUnavailable)
    }
    XCTAssertEqual(records, before)
  }

  func testOwnerHeadResourceRetainsItsStoredBytes() {
    let expected = ["arrival", "b8", "owner", "head"].joined(separator: "-")
    XCTAssertEqual(Array(BackendArrivalB8Keep.ownerHeadResource.utf8), Array(expected.utf8))
  }

  func testExactKeeperPurgePreservesSharedBytesAndOtherHead() throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let one = try entry("one"), two = try entry("two")
    let records = try acceptedRemoval([one, two])
    try BackendArrivalB8Keep.saveHead(.init(), keeper: keeper, kind: "history-receipt", id: "unrelated-empty", subject: Self.subject)
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    try BackendArrivalB8Keep.saveHead(records, keeper: keeper, kind: "background", id: "definitions", subject: Self.subject)
    let lease = BackendArrivalW8Delete.Lease(account: .init(), attachment: .init())
    let next = try BackendArrivalB8Keep.purge([BackendArrivalB8Records.item(one)], expected: records,
      keeper: keeper, subject: Self.subject, lease: lease, commit: { try disk.write($0) })
    XCTAssertEqual(try disk.read("records.json"), next)
    let reopened = BackendCloudVersionKeeper(root: keeper.root)
    let head = try XCTUnwrap(BackendArrivalB8Keep.head(reopened, kind: "background", id: "definitions", subject: Self.subject))
    XCTAssertNil(head.bins[BackendArrivalB8Records.key(one)])
    XCTAssertNotNil(head.bins[BackendArrivalB8Records.key(two)])
    XCTAssertNotNil(try BackendArrivalB8Keep.head(reopened, kind: "history-receipt", id: "unrelated-empty", subject: Self.subject))
    XCTAssertNil(try reopened.bin(itemKey: "arrival-b8:" + BackendArrivalB8Records.key(one)))
    XCTAssertNotNil(try reopened.bin(itemKey: "arrival-b8:" + BackendArrivalB8Records.key(two)))
    XCTAssertEqual(reopened.content(kind: "arrival-b8-background", sha256: two.rawSha256), try CloudWire.canonical(two.payload))
  }

  func testKeeperPurgeRollsBackOnFinalProjectionFailureWithoutUnlinkingBytes() throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let original = try history(), records = try acceptedRemoval([original])
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    try BackendArrivalB8Keep.saveHead(records, keeper: keeper, kind: "history-receipt", id: "routineReport", subject: Self.subject)
    XCTAssertThrowsError(try BackendArrivalB8Keep.purge([BackendArrivalB8Records.item(original)], expected: records,
      keeper: keeper, subject: Self.subject, lease: .init(account: .init(), attachment: .init()),
      commit: { _ in throw BackendArrivalB8Failure.changed }))
    XCTAssertEqual(try BackendArrivalB8Keep.head(keeper, kind: "history-receipt", id: "routineReport", subject: Self.subject), records)
    XCTAssertNotNil(try keeper.bin(itemKey: "arrival-b8:" + BackendArrivalB8Records.key(original)))
    XCTAssertEqual(keeper.content(kind: "arrival-b8-app-history", sha256: original.rawSha256), try CloudWire.canonical(original.payload))
  }

  func testKeeperPurgeRefusesWrongAccountStaleHeadAndCancelledAttachment() throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let original = try entry(), records = try acceptedRemoval([original])
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    try BackendArrivalB8Keep.saveHead(records, keeper: keeper, kind: "background", id: "definitions", subject: Self.subject)
    let attachment = CloudArrivalWriteLifetime()
    let lease = BackendArrivalW8Delete.Lease(account: .init(), attachment: attachment)
    var commits = 0
    XCTAssertThrowsError(try BackendArrivalB8Keep.purge([BackendArrivalB8Records.item(original)], expected: records,
      keeper: keeper, subject: "different-account", lease: lease, commit: { _ in commits += 1 }))
    var changed = records
    changed.active[BackendArrivalB8Records.key(original)] = try entry(value: "replacement")
    try BackendArrivalB8Keep.saveHead(changed, keeper: keeper, kind: "background", id: "definitions", subject: Self.subject)
    XCTAssertThrowsError(try BackendArrivalB8Keep.purge([BackendArrivalB8Records.item(original)], expected: records,
      keeper: keeper, subject: Self.subject, lease: lease, commit: { _ in commits += 1 }))
    attachment.invalidate()
    XCTAssertThrowsError(try BackendArrivalB8Keep.purge([BackendArrivalB8Records.item(original)], expected: changed,
      keeper: keeper, subject: Self.subject, lease: lease, commit: { _ in commits += 1 }))
    XCTAssertEqual(commits, 0)
  }

  func testOlderPersistedSchemaDecodesWithoutInventingReceiptsOrOriginals() throws {
    let original = try entry()
    var records = BackendArrivalB8Records()
    try records.adopt(original)
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: CloudWire.canonical(records)) as? [String: Any])
    object.removeValue(forKey: "catalogOriginals")
    object.removeValue(forKey: "publications")
    let decoded = try JSONDecoder().decode(BackendArrivalB8Records.self, from: JSONSerialization.data(withJSONObject: object))
    XCTAssertEqual(decoded.active, records.active)
    XCTAssertTrue(decoded.catalogOriginals.isEmpty)
    XCTAssertTrue(decoded.publications.isEmpty)
    XCTAssertTrue(decoded.pending.isEmpty)
  }

  func testScopesAndMergeRetainOriginalPendingReceiptWithoutBroadeningKeys() throws {
    let one = try entry("one"), two = try history()
    var (records, pending) = try deletion([one, two])
    let accepted = try receipt(pending)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    let key = BackendArrivalB8Records.key(one)
    let part = records.scoped(to: [key])
    XCTAssertEqual(Set(part.catalogOriginals.keys), [key])
    XCTAssertEqual(part.keys, [key])
    XCTAssertEqual(part.pending.first?.publicationReceipt, accepted)
    var merged = BackendArrivalB8Records()
    try merged.merge(part)
    XCTAssertEqual(merged.pending.first?.publicationReceipt, accepted)
    XCTAssertEqual(merged.publications, part.publications)
    XCTAssertEqual(Set(merged.active.keys), [])
  }

  func testMergeRejectsAConflictingReceiptInsteadOfKeepingAnArbitraryFirst() throws {
    var (one, pending) = try deletion([try entry()])
    _ = try one.perform(.recordPublication(pending, try receipt(pending)), device: Self.device, epoch: 1)
    var other = one
    let id = try BackendArrivalB9KeeperTransactions.actionIdentity(pending)
    other.accepted[id] = try receipt(pending)
    XCTAssertThrowsError(try one.merge(other))
  }

  private struct NoSessions: BackendDevSessionAccess {
    func openShell(folder: String, context: NativeRPCContext) async throws -> String { throw ArrivalFailure.unavailable }
    func type(sessionID: String, text: String, context: NativeRPCContext) async throws { throw ArrivalFailure.unavailable }
    func output(sessionID: String, context: NativeRPCContext) async throws -> String { throw ArrivalFailure.unavailable }
    func alive(sessionID: String) async -> Bool { false }
  }
  private struct NoPorts: BackendDevPortScanning {
    func scan(force: Bool) async throws -> [BackendDevPort] { throw ArrivalFailure.unavailable }
  }
  private struct OwnerFixture: Sendable {
    let root: URL
    let file: URL
    let scope: BackendArrivalB8OwnerScope
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let writerAttachment: CloudArrivalWriteLifetime
    let lease: BackendArrivalW8Delete.Lease
    let owner: BackendDevServers
    let original: ArrivalEntry
    static func make(enabled: Bool = true) async throws -> Self {
      let root = Bundle(for: ArrivalG30Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG30-owner-" + UUID().uuidString)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime(), writer = CloudArrivalWriteLifetime()
      let scope = BackendArrivalB8OwnerScope(subject: ArrivalG30Tests.subject, device: ArrivalG30Tests.device, epoch: 1,
        directory: root.appendingPathComponent("account/arrival"),
        fence: .init(account: account, local: attachment, current: {}), required: { _ in enabled })
      let file = scope.directory.appendingPathComponent("definitions.json")
      let owner = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
        sessions: NoSessions(), ports: NoPorts())
      try await owner.arrivalB8Bind(scope, file: file)
      let definition = try BackendArrivalBackgroundDefinition(itemId: "dev-synthetic", name: "Original recipe",
        platform: "macos", program: ToolRef(toolId: "synthetic-owned"), args: [], cwd: PortablePath(anchor: .home))
      let entry = try await owner.arrivalB8Admit(definition, device: ArrivalG30Tests.device, epoch: 1, fence: scope.fence)
      return .init(root: root, file: file, scope: scope, account: account, attachment: attachment,
        writerAttachment: writer, lease: .init(account: account, attachment: writer), owner: owner, original: entry)
    }
    func read() throws -> BackendArrivalB8Records {
      try JSONDecoder().decode(BackendArrivalB8Records.self, from: Data(contentsOf: file))
    }
    func close() { try? FileManager.default.removeItem(at: root) }
    func reopen() async throws -> BackendDevServers {
      let replacement = BackendDevServers(files: BackendFilesystemService(authority: .init(scope: { _ in .local })),
        sessions: NoSessions(), ports: NoPorts())
      try await replacement.arrivalB8Bind(scope, file: file)
      return replacement
    }
  }

  func testActualOwnerCatalogFsyncsOriginalBeforeReturning() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    _ = try await f.owner.arrivalW8Perform(.catalog([f.original]), lease: f.lease)
    XCTAssertEqual(try f.read().catalogOriginals[BackendArrivalB8Records.key(f.original)], [f.original])
    let keeper = BackendCloudVersionKeeper(root: BackendCloudVersionKeeper.root(besideStateRoot: f.scope.directory))
    XCTAssertEqual(keeper.content(kind: "arrival-b8-background", sha256: f.original.rawSha256), try CloudWire.canonical(f.original.payload))
    let reopened = try await f.reopen()
    let definitions = try await reopened.arrivalB8Definitions()
    XCTAssertEqual(definitions.count, 1)
    let runs = await reopened.arrivalB8OwnedRuns()
    XCTAssertEqual(runs, 0)
  }

  func testActualOwnerReceiptIsDurableBeforePendingAcknowledgement() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    _ = try await f.owner.arrivalW8Perform(.delete([BackendArrivalB8Records.item(f.original)], [f.original], .everywhere, actor()), lease: f.lease)
    let pending = try XCTUnwrap(f.read().pending.first)
    let (index, accepted) = try await verified(pending.entries, intent: pending.intent)
    _ = try await f.owner.arrivalW8Perform(.recordPublication(pending, accepted), lease: f.lease)
    XCTAssertEqual(try f.read().pending.first?.publicationReceipt, accepted)
    XCTAssertEqual(try f.read().bins.values.first?.entry, f.original)
    let reopened = try await f.reopen()
    _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try await reopened.arrivalW8Perform(.published(pending, accepted), lease: f.lease)
    }
    let saved = try f.read()
    XCTAssertTrue(saved.pending.isEmpty)
    XCTAssertEqual(saved.publications.values.first?.publicationReceipt, accepted)
    XCTAssertEqual(saved.bins.values.first?.acceptedAt, accepted.committedAt)
  }

  func testActualOwnerRejectsWrongAccountVerifiedReceiptAtFinalCommit() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    _ = try await f.owner.arrivalW8Perform(.delete([BackendArrivalB8Records.item(f.original)], [f.original], .everywhere, actor()), lease: f.lease)
    let pending = try XCTUnwrap(f.read().pending.first)
    let (foreign, accepted) = try await verified(pending.entries, intent: pending.intent,
      subject: "30000000-0000-4000-8000-000000000099")
    _ = try await f.owner.arrivalW8Perform(.recordPublication(pending, accepted), lease: f.lease)
    let before = try Data(contentsOf: f.file)
    do {
      _ = try await BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(foreign) {
        try await f.owner.arrivalW8Perform(.published(pending, accepted), lease: f.lease)
      }
      XCTFail("A different account cannot finish this owner's removal")
    } catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .invalidHistory) }
    XCTAssertEqual(try Data(contentsOf: f.file), before)
  }

  func testActualOwnerFinalCommitRejectsAccountBothAttachmentsForeignLeaseAndChoiceOff() async throws {
    for caseNumber in 0..<5 {
      let f = try await OwnerFixture.make(enabled: caseNumber != 4); defer { f.close() }
      let before = try Data(contentsOf: f.file)
      if caseNumber == 0 { f.account.invalidate() }
      if caseNumber == 1 { f.attachment.invalidate() }
      if caseNumber == 2 { f.writerAttachment.invalidate() }
      let lease = caseNumber == 3 ? BackendArrivalW8Delete.Lease(account: .init(), attachment: .init()) : f.lease
      do { _ = try await f.owner.arrivalW8Perform(.catalog([f.original]), lease: lease); XCTFail("Revoked final writer must refuse") }
      catch {}
      XCTAssertEqual(try Data(contentsOf: f.file), before)
    }
  }

  func testOriginalGrantIsRecheckedInsideActualOwnerCommit() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    let before = try Data(contentsOf: f.file)
    let denied = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.writerAttachment, allowed: { _ in false })
    do { _ = try await f.owner.arrivalW8Perform(.catalog([f.original]), lease: denied); XCTFail("Caller reach must survive the adapter") }
    catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .changed) }
    do {
      _ = try await f.owner.arrivalW8Perform(.useVersion(BackendArrivalB8Records.key(f.original), f.original.versionId), lease: denied)
      XCTFail("Concrete Use version must retain the original caller grant")
    } catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .changed) }
    XCTAssertEqual(try Data(contentsOf: f.file), before)
  }

  func testActualUseVersionKeepsOriginalBodyAndCurrentExpectedParentAcrossRestart() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    let definition = try BackendArrivalBackgroundDefinition(itemId: f.original.recordId, name: "Changed recipe",
      platform: "macos", program: ToolRef(toolId: "synthetic-owned"), args: [], cwd: PortablePath(anchor: .home))
    let current = try await f.owner.arrivalB8Admit(definition, device: Self.device, epoch: 1, fence: f.scope.fence)
    try await f.owner.arrivalB8Use(BackendArrivalB8Records.key(f.original), version: f.original.versionId, fence: f.scope.fence)
    let saved = try XCTUnwrap(f.read().active[BackendArrivalB8Records.key(current)])
    XCTAssertEqual(saved.payload, f.original.payload)
    XCTAssertTrue(saved.parents.contains(current.versionId))
    let reopened = try await f.reopen()
    let currentDefinitions = try await reopened.arrivalB8Definitions()
    XCTAssertEqual(currentDefinitions.first?.name, "Original recipe")
    let runs = await reopened.arrivalB8OwnedRuns()
    XCTAssertEqual(runs, 0)
  }

  func testUnreadableActualOwnerNeverBecomesTrueZeroInventory() async throws {
    let f = try await OwnerFixture.make(); defer { f.close() }
    try Data("broken owner metadata".utf8).write(to: f.file)
    do { _ = try await f.reopen(); XCTFail("Damaged metadata is unavailable") } catch {}
    XCTAssertEqual(try Data(contentsOf: f.file), Data("broken owner metadata".utf8))
  }

  func testAtomicOwnerJournalRequiresExactAccountAndDrainsOnlyItsOwnStage() throws {
    let disk = try Disk(); defer { disk.close() }
    let file = disk.root.appendingPathComponent("owner.json"), unrelated = disk.root.appendingPathComponent("unrelated.json")
    try Data("before".utf8).write(to: file)
    try Data("leave alone".utf8).write(to: unrelated)
    let write = BackendArrivalB8AtomicFiles.Write(name: "owner.json", before: Data("before".utf8), after: Data("after".utf8))
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.commit([write], directory: disk.root, subject: Self.subject,
      applyHeads: { _ in throw BackendArrivalB8Failure.changed }))
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.requireSettled(disk.root))
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.recover(directory: disk.root, subject: "another-account"))
    XCTAssertEqual(try Data(contentsOf: file), Data("before".utf8))
    try BackendArrivalB8AtomicFiles.recover(directory: disk.root, subject: Self.subject)
    try BackendArrivalB8AtomicFiles.requireSettled(disk.root)
    XCTAssertEqual(try Data(contentsOf: file), Data("after".utf8))
    XCTAssertEqual(try Data(contentsOf: unrelated), Data("leave alone".utf8))
  }

  func testSupersededAtomicJournalNeverOverwritesAnotherWriter() throws {
    let disk = try Disk(); defer { disk.close() }
    let file = disk.root.appendingPathComponent("owner.json")
    try Data("before".utf8).write(to: file)
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.commit([.init(name: "owner.json", before: Data("before".utf8),
      after: Data("after".utf8))], directory: disk.root, subject: Self.subject,
      applyHeads: { _ in throw BackendArrivalB8Failure.changed }))
    try Data("intervening writer".utf8).write(to: file)
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.recover(directory: disk.root, subject: Self.subject))
    XCTAssertEqual(try Data(contentsOf: file), Data("intervening writer".utf8))
    XCTAssertThrowsError(try BackendArrivalB8AtomicFiles.requireSettled(disk.root))
  }

  func testCancellingOneSubscriptionDrainsExactlyThatListener() async throws {
    let notices = BackendArrivalB8Notices()
    let first = notices.stream(), second = notices.stream()
    XCTAssertEqual(notices.count, 2)
    let reader = Task { for await _ in first { if Task.isCancelled { return } } }
    reader.cancel()
    await reader.value
    XCTAssertEqual(notices.count, 1)
    let other = Task { for await _ in second { if Task.isCancelled { return } } }
    other.cancel()
    await other.value
    XCTAssertEqual(notices.count, 0)
  }

  private actor ReadAudit {
    var historyReads = 0
    var ownerReads = 0
    func history() throws -> BackendArrivalW8Delete.Generation {
      historyReads += 1
      throw ArrivalFailure.unavailable
    }
    func owners() -> [String: any CloudDeleteOwning] { ownerReads += 1; return [:] }
  }
  func testAIBinRefusalPrecedesHistoryAndOwnerAccess() async throws {
    let audit = ReadAudit()
    let coordinator = BackendArrivalW8Delete(subject: Self.subject, deviceId: Self.device, lifetime: .init(), ports: .init(
      check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
      owners: { await audit.owners() }, manuals: { [] }, history: { _, _ in try await audit.history() },
      publish: { _, _ in throw ArrivalFailure.unavailable }, sourceChanged: { _ in }, macName: { _ in "Synthetic Mac" }))
    do { _ = try await coordinator.retainedGroups(projectId: nil, allowBin: false); XCTFail("AI cannot enumerate Bin") }
    catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .manualOnly) }
    do { _ = try await coordinator.putBack(UUID().uuidString, projectId: nil, allowBin: false); XCTFail("AI cannot restore Bin") }
    catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .manualOnly) }
    let history = await audit.historyReads, owners = await audit.ownerReads
    XCTAssertEqual(history, 0)
    XCTAssertEqual(owners, 0)
    await coordinator.stop()
  }

  private actor NoNetwork: BackendCloudAccountHTTP, ArrivalHTTPPort {
    var calls = 0
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      calls += 1
      throw ArrivalFailure.unavailable
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      calls += 1
      throw ArrivalFailure.unavailable
    }
  }
  @MainActor
  private func noOwnerContext(_ disk: Disk, enabled: Bool, entitled: Bool,
    protocolName: String, network: NoNetwork) async throws -> NativeArrivalWaveContext {
    let base = try XCTUnwrap(URL(string: "https://g30.test/v1"))
    let issuer = "https://g30-issuer.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: issuer,
      websiteStartURL: XCTUnwrap(URL(string: "https://g30.test/start")),
      storeAuthURL: XCTUnwrap(URL(string: issuer)), publishableKey: "synthetic-public",
      deviceLabel: "Synthetic G30 Mac", appVersion: "fixture", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: network)
    let seconds = Int64(Date().timeIntervalSince1970)
    let claims = CloudValue(.object([
      .init("iss", .string(issuer)), .init("sub", .string(Self.subject)),
      .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
      .init("session_id", .string(Self.device)), .init("iat", .number(Double(seconds))),
      .init("exp", .number(Double(seconds + 3600)))
    ]))
    let token = "synthetic." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".synthetic"
    try await identity.install(.init(accessToken: token, refreshToken: "synthetic-refresh", expiresAt: (seconds + 3600) * 1000,
      user: .init(id: Self.subject, displayName: "Synthetic account"), capabilities: .closed))
    let device = try await identity.deviceRegistration()
    let capabilities = ArrivalCapabilities(requestId: Self.device, protocolName: protocolName, enabled: enabled,
      storageEntitled: entitled, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32,
      openUploadsPerDevice: 16, controlBodyBytes: 4_194_304, storageLimitBytes: try .init(1_000_000),
      storedBytes: .zero, reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: issuer, sub: Self.subject)
    let endpoint = try CloudSyncEndpoint(base: base, environment: .test, objectHosts: ["g30.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: network)
    let protected = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
      read: { nil }, write: { _ in }, archiveRead: { _ in nil })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: Self.device, capabilities: capabilities, transport: transport, brain: { _ in Data(repeating: 19, count: 32) },
      local: protected, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: Self.subject, directory: disk.root, transport: transport,
      unlock: unlock, records: records)
    let shared = BackendArrivalComposition.AttachmentContext(subject: Self.subject, device: device, directory: disk.root,
      capabilities: capabilities, transport: transport, engine: engine, lifetime: .init(), current: { true })
    return .init(shared: shared, identity: identity, configuration: configuration, dataRoot: disk.root,
      recordOwners: nil, secretOwners: nil, owners: nil)
  }

  @MainActor
  func testOffFreeLegacyAndAbsentNativeOwnersAreInertBeforeSupplierOrNetworkIO() async throws {
    let modes: [(Bool, Bool, String)] = [
      (false, true, CloudArrivalWire.protocolName),
      (true, false, CloudArrivalWire.protocolName),
      (false, true, "legacy"),
      (true, true, CloudArrivalWire.protocolName)
    ]
    for (enabled, entitled, protocolName) in modes {
      let disk = try Disk(); defer { disk.close() }
      let network = NoNetwork()
      let context = try await noOwnerContext(disk, enabled: enabled, entitled: entitled,
        protocolName: protocolName, network: network)
      let before = try FileManager.default.contentsOfDirectory(atPath: disk.root.path)
      let inert = try await NativeArrivalW6BackgroundFactory.make(context)
      XCTAssertNil(inert.source)
      XCTAssertNil(inert.placement)
      XCTAssertNil(inert.manual)
      try await inert.start()
      await inert.stop()
      do {
        _ = try await NativeArrivalB8Background.make(context,
          fence: .init(account: context.shared.lifetime, local: .init(), current: {}))
        XCTFail("Unavailable native owners must stay unavailable")
      } catch { XCTAssertEqual(error as? BackendArrivalB8Failure, .ownerUnavailable) }
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disk.root.path), before)
      let calls = await network.calls
      XCTAssertEqual(calls, 0)
      await context.shared.engine.stop()
    }
  }

  private struct NoExecution: BackendArrivalBackgroundExecutionPort {
    func executableAvailable(_ executable: String, cwd: String) async throws -> Bool { false }
    func portsAvailable(_ ports: [Int]) async throws -> Bool { false }
    func start(_ invocation: BackendArrivalBackgroundInvocation,
      lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart { throw ArrivalFailure.unavailable }
  }
  private actor GraphAudit {
    var applied: [ArrivalEntry] = []
    var detached = 0
    func apply(_ entry: ArrivalEntry, bytes: Data,
      fence: BackendArrivalW6Background.Fence) throws -> ArrivalPlacementReceipt {
      try fence.withMutation {
        guard bytes == (try CloudWire.canonical(entry.payload)) else { throw ArrivalFailure.checksumMismatch }
        applied.append(entry)
        return BackendArrivalB9KeeperTransactions.receipt(entry)
      }
    }
    func detach() { detached += 1 }
  }
  private func graphOwners(notices: BackendArrivalB8Notices, audit: GraphAudit,
    inventoryMode: Int = 0) throws -> BackendArrivalW6Background.Owners {
    let project = BackendArrivalProject(projectId: "synthetic-project", name: "Synthetic project", roots: [
      .init(rootId: Self.device, relativeName: "Owned root")])
    var originals = BackendArrivalB8Records()
    if inventoryMode == 2 {
      _ = try originals.admit(kind: "projects", id: project.projectId, project: project.projectId,
        value: BackendArrivalB8Records.payload(project), device: Self.device, epoch: 1, at: Self.at)
    }
    let revisions = originals
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: {
      if inventoryMode == 1 { throw BackendArrivalB8Failure.incompleteInventory }
      if inventoryMode == 2 {
        return .init(records: [project], locations: [
          .init(projectId: project.projectId, rootId: Self.device, path: "/synthetic-g30/unavailable")])
      }
      return .init(records: [], locations: [])
    }, sessionFolders: { throw ArrivalFailure.unavailable }, servers: { [] }, devices: { [] },
      canonicalDirectory: { _ in nil }, mappedDestination: { _, _ in nil }),
      home: URL(fileURLWithPath: "/synthetic-g30/home"), deck: URL(fileURLWithPath: "/synthetic-g30/deck"), occupied: { _ in false })
    let background = try BackendArrivalBackground(deviceId: Self.device, ports: .init(definitions: { [] },
      paths: { throw ArrivalFailure.unavailable }, authorize: { _ in false }, secret: { _ in nil },
      lease: BackendArrivalB8ClaimBoundary(owner: nil), execution: NoExecution(), changed: { _ in }))
    return .init(discovery: discovery, background: background, revision: { try revisions.revision($0) },
      projectIds: { [] }, disposition: { _ in .required }, apply: { entry, bytes, fence in
        try await audit.apply(entry, bytes: bytes, fence: fence)
      }, manual: .init(), changes: { notices.stream() }, detach: { await audit.detach() })
  }

  func testTrueZeroFailedAndIncompleteOwnerInventoriesStayDistinct() async throws {
    for mode in 0..<3 {
      let graph = BackendArrivalW6Background(owners: try graphOwners(notices: .init(), audit: GraphAudit(), inventoryMode: mode),
        lifetime: .init(), check: {}, changed: { _ in })
      do {
        let snapshot = try await graph.snapshot(projectId: nil, kind: "projects")
        if mode == 1 { XCTFail("A failed owner is never zero") }
        else if mode == 2 { XCTAssertFalse(snapshot.scanComplete) }
        else {
          XCTAssertTrue(snapshot.scanComplete)
          var rows = 0
          for try await _ in snapshot.entries { rows += 1 }
          XCTAssertEqual(rows, 0)
        }
      } catch {
        XCTAssertEqual(mode, 1)
        XCTAssertEqual(error as? BackendArrivalB8Failure, .incompleteInventory)
      }
      await graph.stop()
    }
  }

  func testStopDrainsOwnSubscriptionAndStageWhileAnotherAttachmentContinues() async throws {
    let notices = BackendArrivalB8Notices(), firstAudit = GraphAudit(), secondAudit = GraphAudit()
    let account = CloudArrivalWriteLifetime()
    let first = BackendArrivalW6Background(owners: try graphOwners(notices: notices, audit: firstAudit),
      lifetime: account, check: {}, changed: { _ in })
    let second = BackendArrivalW6Background(owners: try graphOwners(notices: notices, audit: secondAudit),
      lifetime: account, check: {}, changed: { _ in })
    let definition = try BackendArrivalBackgroundDefinition(itemId: "dev-synthetic", name: "Recipe",
      platform: "macos", program: ToolRef(toolId: "synthetic-owned"), args: [], cwd: PortablePath(anchor: .home))
    let original = try BackendArrivalB8Records.definition(kind: "background", id: definition.itemId, project: nil,
      value: BackendArrivalB8Records.payload(definition), device: Self.device, epoch: 1, parent: nil, at: Self.at)
    let bytes = try CloudWire.canonical(original.payload)
    try await first.start(); try await second.start()
    XCTAssertEqual(notices.count, 2)
    try await first.stage(entry: original)
    try await first.write(entry: original, offset: .zero, bytes: bytes)
    await first.stop()
    XCTAssertEqual(notices.count, 1)
    do { _ = try await first.verifyAndCommit(entry: original); XCTFail("Stopped stage has no authority") } catch {}
    try await second.stage(entry: original)
    try await second.write(entry: original, offset: .zero, bytes: bytes)
    let receipt = try await second.verifyAndCommit(entry: original)
    XCTAssertEqual(receipt, BackendArrivalB9KeeperTransactions.receipt(original))
    let firstWrites = await firstAudit.applied, secondWrites = await secondAudit.applied
    XCTAssertTrue(firstWrites.isEmpty)
    XCTAssertEqual(secondWrites, [original])
    await first.stop()
    let firstDetaches = await firstAudit.detached
    XCTAssertEqual(firstDetaches, 1)
    await second.stop()
    XCTAssertEqual(notices.count, 0)
    try account.check()
  }

  func testShorterCatalogCannotCreateDeleteIntentOrDiscardRetainedOriginal() throws {
    let original = try entry()
    var records = BackendArrivalB8Records()
    try records.adopt(original)
    _ = try records.perform(.catalog([original]), device: Self.device, epoch: 1)
    let before = records
    _ = try records.perform(.catalog([]), device: Self.device, epoch: 1)
    XCTAssertEqual(records, before)
    XCTAssertTrue(records.pending.isEmpty)
    XCTAssertTrue(records.bins.isEmpty)
  }

  func testPendingKeeperPinHasNoDeadlineUntilExactVerifiedAcceptance() async throws {
    let disk = try Disk(); defer { disk.close() }
    let keeper = BackendCloudVersionKeeper(root: disk.root.appendingPathComponent("keeper"))
    let original = try history()
    var (records, pending) = try deletion([original])
    let action = try BackendArrivalB9KeeperTransactions.actionIdentity(pending)
    let itemKey = "arrival-b8:" + BackendArrivalB8Records.key(original)
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    XCTAssertEqual(try keeper.arrivalRetained(action: action, itemKey: itemKey, kind: "arrival-b8-app-history"),
      try CloudWire.canonical(original.payload))
    let pendingRow = try XCTUnwrap(keeper.database().first("SELECT kept_until,receipt FROM arrival_retained WHERE action=?", [.text(action)]))
    XCTAssertNil(pendingRow.data(1))
    XCTAssertEqual(pendingRow.values[0], .null)
    let (index, accepted) = try await verified(pending.entries, intent: pending.intent)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    let stillPending = try XCTUnwrap(keeper.database().first("SELECT kept_until FROM arrival_retained WHERE action=?", [.text(action)]))
    XCTAssertEqual(stillPending.values[0], .null)
    _ = try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try records.perform(.published(pending, accepted), device: Self.device, epoch: 1)
    }
    try BackendArrivalB8Keep.retain(records, keeper: keeper)
    let row = try XCTUnwrap(keeper.database().first("SELECT kept_until,receipt FROM arrival_retained WHERE action=?", [.text(action)]))
    XCTAssertEqual(row.int(0), try BackendArrivalW8Delete.retentionEnd(accepted.committedAt))
    XCTAssertEqual(try JSONDecoder().decode(ArrivalIndexPublished.self, from: XCTUnwrap(row.data(1))), accepted)
  }

  func testLaterCatalogCannotRestartTheSameRemovalRetentionClock() throws {
    let original = try entry()
    var records = try acceptedRemoval([original])
    let removal = try XCTUnwrap(records.bins[BackendArrivalB8Records.key(original)]?.removal)
    let before = records
    XCTAssertThrowsError(try records.perform(.removeVerified(removal, BackendArrivalW8Delete.intent(removal),
      try .init(3), Self.at + 60_000), device: Self.device, epoch: 1))
    XCTAssertEqual(records, before)
  }

  func testDeleteAfterPutBackKeepsPriorOriginalAndRejectsItsLateAcknowledgement() async throws {
    let original = try entry()
    var (records, pending) = try deletion([original])
    let (index, accepted) = try await verified(pending.entries, intent: pending.intent)
    _ = try records.perform(.recordPublication(pending, accepted), device: Self.device, epoch: 1)
    _ = try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try records.perform(.published(pending, accepted), device: Self.device, epoch: 1)
    }
    _ = try records.perform(.putBack(pending.intent.group), device: Self.device, epoch: 1)
    let restored = try XCTUnwrap(records.active[BackendArrivalB8Records.key(original)])
    _ = try records.perform(.delete([BackendArrivalB8Records.item(restored)], [restored], .everywhere, actor()),
      device: Self.device, epoch: 1)
    let before = records
    XCTAssertTrue(records.versions[BackendArrivalB8Records.key(original)]?.contains(original) == true)
    XCTAssertThrowsError(try BackendArrivalB9KeeperTransactions.$acceptedIndex.withValue(index) {
      try records.perform(.published(pending, accepted), device: Self.device, epoch: 1)
    })
    XCTAssertEqual(records, before)
    XCTAssertEqual(records.pending.count, 1)
    XCTAssertNotEqual(records.pending.first?.intent.group, pending.intent.group)
  }
}
