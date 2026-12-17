import Darwin
import CryptoKit
import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Written for a later joined proof. Native callbacks are injected scratch owners, never
/// production suppliers. Files, atomic placement, reservations and archive objects are real.
final class ArrivalG63Tests: XCTestCase, @unchecked Sendable {
  private typealias Adapter = BackendCloudConversationArrivalPlacement

  func testHomeIdentitySurvivesLocalRootMove() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let identity = try BackendArrivalChatPaths.HomeIdentity(record: record)
    let other = try G63Fixture()
    defer { other.remove() }
    let state = Adapter.State(identity: identity, home: other.home, branchHome: other.branch,
      branchId: G63Fixture.branchId, localHead: nil, revision: "native-revision", disposition: .required)
    XCTAssertNoThrow(try state.check(record, paths: other.paths))
    XCTAssertEqual(identity.sourceId, "actual-home-source")
    XCTAssertEqual(identity.homeId, "inactive-login-home")
  }

  func testSourceHomeProviderAndProfileMismatchesRefuse() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let identity = try BackendArrivalChatPaths.HomeIdentity(record: record)
    // Five expanded authority cases; changing a directory cannot repair any of these names.
    for field in ["sourceId", "homeId", "provider", "profileId", "profileIds"] {
      var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)) as? [String: Any])
      switch field {
      case "provider": object[field] = "claude"
      case "profileIds": object[field] = ["inactive", "unrelated"]
      default: object[field] = "unrelated"
      }
      let changed = try JSONDecoder().decode(BackendArrivalChatPaths.HomeIdentity.self,
        from: JSONSerialization.data(withJSONObject: object))
      XCTAssertThrowsError(try changed.check(record), field)
    }
  }

  func testBranchCannotReuseOrdinaryHomeOrInventNonUUIDIdentity() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), identity = try BackendArrivalChatPaths.HomeIdentity(record: record)
    for (branch, id) in [(fixture.home, G63Fixture.branchId), (fixture.branch, "path-derived-branch")] {
      let state = Adapter.State(identity: identity, home: fixture.home, branchHome: branch,
        branchId: id, localHead: nil, revision: "r1", disposition: .required)
      XCTAssertThrowsError(try state.check(record, paths: fixture.paths))
    }
  }

  func testFreshReadbackRejectsAnEchoedHashWhenDiskDiffers() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let destination = try fixture.destination(record, home: fixture.home)
    try fixture.writeNative(record, bytes: Data("different native bytes\n".utf8), home: fixture.home)
    let echoed = BackendArrivalChats.ReadBack(normalizedSha256: record.normalizedSha256, resumeFound: true)
    XCTAssertEqual(echoed.normalizedSha256, record.normalizedSha256)
    XCTAssertThrowsError(try BackendArrivalChatPaths.nativeReadBack(record: record, home: fixture.home,
      destination: destination, paths: fixture.paths))
  }

  func testResumeLookupRequiresNativeSessionIdentityEvenWhenHashMatches() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let bytes = Data("{\"type\":\"response_item\",\"payload\":{\"text\":\"unsent\"}}\n".utf8)
    let record = try fixture.record(bytes: bytes)
    try fixture.writeNative(record, bytes: bytes, home: fixture.home)
    XCTAssertThrowsError(try BackendArrivalChatPaths.nativeReadBack(record: record, home: fixture.home,
      destination: fixture.destination(record, home: fixture.home), paths: fixture.paths))
  }

  func testProviderProjectionPreservesMessageTextAndIndependentlyNormalizes() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let destination = try fixture.destination(record, home: fixture.home)
    var projected = Data()
    _ = try BackendArrivalChatPaths.rewrite(format: record.sourceFormat, conversationId: record.conversationId,
      map: record.pathMap, paths: fixture.paths, providerHome: fixture.paths.project(fixture.home),
      read: { try G63Fixture.read(fixture.bytes, offset: $0, maximum: $1) }, write: { projected.append($0) })
    XCTAssertTrue(String(decoding: projected, as: UTF8.self).contains("unsent /source/old"))
    try fixture.writeNative(record, bytes: projected, home: fixture.home)
    let reopened = try BackendArrivalChatPaths.nativeReadBack(record: record, home: fixture.home,
      destination: destination, paths: fixture.paths)
    XCTAssertEqual(reopened.sha256, record.normalizedSha256)
  }

  func testNativeReadbackRejectsSymlinkAndPublicFile() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let path = try fixture.nativeURL(record, home: fixture.home)
    try fixture.writeNative(record, bytes: fixture.bytes, home: fixture.home)
    XCTAssertEqual(chmod(path.path, 0o644), 0)
    XCTAssertThrowsError(try BackendArrivalChatPaths.nativeReadBack(record: record, home: fixture.home,
      destination: fixture.destination(record, home: fixture.home), paths: fixture.paths))
    try FileManager.default.removeItem(at: path)
    let external = fixture.root.appendingPathComponent("external")
    try fixture.bytes.write(to: external)
    try FileManager.default.createSymbolicLink(at: path, withDestinationURL: external)
    XCTAssertThrowsError(try BackendArrivalChatPaths.nativeReadBack(record: record, home: fixture.home,
      destination: fixture.destination(record, home: fixture.home), paths: fixture.paths))
  }

  func testPinRejectsWrongOriginalAccountClassEpochLengthAndHash() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), expected = Adapter.Pin.identity(record)
    let variants: [ArrivalPinnedRangeStage.Original] = [
      .init(sourceId: "foreign-source", originalId: expected.originalId, rawBytes: expected.rawBytes, rawSha256: expected.rawSha256, storageClass: .brain, keyEpoch: expected.keyEpoch),
      .init(sourceId: expected.sourceId, originalId: G63Fixture.otherVersion, rawBytes: expected.rawBytes, rawSha256: expected.rawSha256, storageClass: .brain, keyEpoch: expected.keyEpoch),
      .init(sourceId: expected.sourceId, originalId: expected.originalId, rawBytes: expected.rawBytes, rawSha256: expected.rawSha256, storageClass: .secrets, keyEpoch: expected.keyEpoch),
      .init(sourceId: expected.sourceId, originalId: expected.originalId, rawBytes: expected.rawBytes, rawSha256: expected.rawSha256, storageClass: .brain, keyEpoch: expected.keyEpoch + 1),
      .init(sourceId: expected.sourceId, originalId: expected.originalId, rawBytes: expected.rawBytes + 1, rawSha256: expected.rawSha256, storageClass: .brain, keyEpoch: expected.keyEpoch),
      .init(sourceId: expected.sourceId, originalId: expected.originalId, rawBytes: expected.rawBytes, rawSha256: String(repeating: "0", count: 64), storageClass: .brain, keyEpoch: expected.keyEpoch)
    ]
    let raw = try fixture.raw(fixture.bytes, name: "original")
    for original in variants {
      let pin = Adapter.Pin(original: original, raw: raw, close: {})
      XCTAssertThrowsError(try pin.check(record))
    }
  }

  func testPinnedSourceDetectsReplacementBeforePlacement() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let raw = try fixture.raw(fixture.bytes, name: "replace")
    let pin = Adapter.Pin(original: Adapter.Pin.identity(record), raw: raw, close: {})
    try Data("a replacement".utf8).write(to: fixture.root.appendingPathComponent("pins/replace"), options: .atomic)
    XCTAssertThrowsError(try pin.check(record))
  }

  func testReleasedPinCannotReadOrInvalidateAnIndependentPin() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let raw = try fixture.raw(fixture.bytes, name: "released-pin")
    let first = Adapter.Pin(original: Adapter.Pin.identity(record), raw: raw, close: {})
    let second = Adapter.Pin(original: Adapter.Pin.identity(record), raw: raw, close: {})
    await first.close()
    await first.close()
    XCTAssertThrowsError(try first.raw.read(0, 1))
    XCTAssertThrowsError(try first.raw.unchanged())
    XCTAssertNoThrow(try second.check(record))
    await second.close()
  }

  func testCallerProjectionCannotStageOrReadOutsideRetainedNativeHome() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let runtime = try owner.runtime(), ports = runtime.ports()
    let plan = try await owner.plan(record, ports: ports)
    let escape = fixture.root.appendingPathComponent("unowned-projection")
    let wrongPaths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: escape.path)],
      inspect: { _ in .missing }, entries: { _ in [] })
    let forged = BackendArrivalChats.Placement(record: record, entry: plan.entry, destination: plan.destination,
      home: plan.home, expectedRevision: plan.expectedRevision, branched: false,
      projection: .init(record: record, home: plan.home, destination: plan.destination, paths: wrongPaths), raw: plan.raw)
    try await ports.commit(forged)
    XCTAssertFalse(FileManager.default.fileExists(atPath: escape.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.nativeURL(record, home: fixture.home).path))
    let unowned = try PortablePath(anchor: .home, segments: ["unowned-home"])
    let unownedDestination = try fixture.destination(record, home: unowned)
    let outside = BackendArrivalChats.Placement(record: record, entry: try record.entry(destination: unownedDestination),
      destination: unownedDestination, home: unowned, expectedRevision: plan.expectedRevision, branched: false,
      projection: .init(record: record, home: unowned, destination: unownedDestination, paths: fixture.paths), raw: plan.raw)
    try fixture.writeNative(record, bytes: fixture.bytes, home: unowned)
    let reads = owner.count("association-read-call")
    await rejects { _ = try await ports.readBack(outside) }
    XCTAssertEqual(owner.count("association-read-call"), reads)
    _ = try await ports.readBack(forged)
    await runtime.stop()
  }

  func testActualArchivePinKeepsOriginalRevisionHomeAndHistoricalEpoch() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let hash = CloudSyncBytes.hash(Data(G63Fixture.subject.utf8)), content = G63Content()
    let account = fixture.root.appendingPathComponent("cloud/" + hash)
    let sourceDirectory = fixture.root.appendingPathComponent("source/sessions")
    try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
    try fixture.bytes.write(to: sourceDirectory.appendingPathComponent("rollout-g63-conversation.jsonl"))
    let sourceBranch = CloudConversationBranch(parentManifest: G63Fixture.otherVersion,
      conversationId: "g63-conversation", deviceId: G63Fixture.device)
    let root = CloudConversationRoot(sourceID: "actual-home-source", profileID: "inactive", provider: .codex,
      directory: sourceDirectory, relativePrefix: "sessions", branch: sourceBranch)
    let chunks = try BackendCloudConversationChunks(directory: account.appendingPathComponent("chunks"), content: content, subjectHash: hash)
    let journal = try BackendCloudConversationReconciler(directory: account.appendingPathComponent("reconciler"), subjectHash: hash)
    let exporter = try CloudConversationExport(roots: [root], chunks: chunks, journal: journal,
      deviceID: G63Fixture.device, cut: .init(snapshotId: G63Fixture.version, at: 1, watermarks: [:]), chunkBytes: 32)
    var operations: [CloudOperation] = [], blobs: [CloudLocalBlob] = []
    while let page = try await exporter.next() { operations.append(contentsOf: page.operations); blobs.append(contentsOf: page.files) }
    let archive = try BackendCloudConversationArchive(directory: account.appendingPathComponent("archive"), content: content, subjectHash: hash)
    let staged = try await archive.prepare(operations, files: blobs)
    _ = try await archive.apply(operations, staged: staged)
    let manifest = try XCTUnwrap(operations.first { $0.payload.raw["kind"].string == "file" })
    let material = try await archive.arrivalRawMaterial(manifestID: manifest.opId)
    let enumeration = try CloudConversationEnumerator(roots: [root])
    let next = try await enumeration.next()
    let source = try BackendArrivalChats.Source(recordId: manifest.entityId, homeId: "approved-archive-home",
      file: XCTUnwrap(next), conversationId: "g63-conversation", workingDirectory: PortablePath(anchor: .home, segments: ["work"]),
      format: .codexJSONL, layout: "sessions/rollout-g63-conversation.jsonl", original: material.arrivalOriginal(keyEpoch: 2))
    let captured = try await BackendArrivalChats.capture(previous: [], by: G63Fixture.device, keyEpoch: 2,
      ports: .init(paths: fixture.paths, inventory: { .init(sources: [source], complete: true) }, disposition: { _ in .active },
        store: { _, _, raw, offset, length, digest in
          let checked = try BackendArrivalChatPaths.digest(length: Int64(length), read: { try raw.read(offset + $0, $1) })
          guard checked.sha256 == digest else { throw CloudFailure.checksumMismatch }
          return .init(bundleId: G63Fixture.branchId, partNumber: 1, offset: .zero,
            length: try ArrivalCounter(Int64(length)), sha256: digest)
        }))
    let record = try XCTUnwrap(captured.records.first)
    let pin = Adapter.Pin(original: Adapter.Pin.identity(record), raw: material.raw, close: {})
    try pin.check(record)
    XCTAssertEqual(record.versionId, manifest.revision)
    XCTAssertEqual(record.parents, manifest.parents)
    XCTAssertEqual(record.homeId, "approved-archive-home")
    XCTAssertEqual(record.sourceId, root.sourceID)
    XCTAssertEqual(record.original?.rawReferences, material.references.map(\.blob))
    XCTAssertEqual(Set(material.references.map { $0.blob.keyEpoch }), [2])
    let association = try Adapter.Association(record: record, home: fixture.branch,
      destination: fixture.destination(record, home: fixture.branch), branchId: G63Fixture.branchId)
    XCTAssertEqual(association.sourceBranch, sourceBranch)
    XCTAssertEqual(association.original, record.original)
  }

  func testActiveOwnerCommitsOriginalHomeAndDurableInertResumeWithoutTurn() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let runtime = try owner.runtime()
    let result = try await BackendArrivalChats.place(record, ports: runtime.ports())
    guard case .verified(let destination, let branched) = result else { return XCTFail("Expected verified native placement") }
    XCTAssertFalse(branched)
    let saved = try XCTUnwrap(owner.readAssociation(record, destination: destination))
    XCTAssertEqual(saved.identity, try .init(record: record))
    XCTAssertEqual(saved.home, fixture.home)
    XCTAssertEqual(saved.versionId, record.versionId)
    XCTAssertNil(saved.branchId)
    XCTAssertTrue(saved.inertDraft)
    XCTAssertEqual(owner.count("prepare"), 1)
    XCTAssertEqual(owner.count("associate"), 1)
    XCTAssertEqual(owner.count("turn"), 0)
    XCTAssertEqual(owner.count("incoming-close"), 1)
    XCTAssertEqual(try owner.kept(record), fixture.bytes)
    await runtime.stop()
  }

  func testDivergentLocalTailIsRetainedRawAndIncomingGetsExactBranch() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let incoming = try fixture.record()
    let localBytes = fixture.bytes + Data("{\"type\":\"response_item\",\"payload\":{\"text\":\"local tail\"}}\n".utf8)
    let local = try fixture.record(bytes: localBytes, version: G63Fixture.otherVersion)
    let owner = try G63Native(fixture: fixture, incoming: incoming, local: local, localBytes: localBytes)
    let runtime = try owner.runtime()
    let result = try await BackendArrivalChats.place(incoming, ports: runtime.ports())
    guard case .verified(let destination, let branched) = result else { return XCTFail("Expected a verified branch") }
    XCTAssertTrue(branched)
    XCTAssertEqual(try Data(contentsOf: fixture.nativeURL(local, home: fixture.home)), localBytes)
    XCTAssertEqual(try owner.kept(local), localBytes)
    let association = try XCTUnwrap(owner.readAssociation(incoming, destination: destination))
    XCTAssertEqual(association.branchId, G63Fixture.branchId)
    XCTAssertEqual(association.home, fixture.branch)
    XCTAssertEqual(association.identity.homeId, incoming.homeId)
    XCTAssertEqual(owner.count("loser-close"), 1)
    await runtime.stop()
  }

  func testChangedRevisionAtActualCommitCannotOverwriteLocalBytes() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let runtime = try owner.runtime(), ports = runtime.ports()
    let plan = try await owner.plan(record, ports: ports)
    owner.changeState(revision: "changed-under-native-writer")
    await rejects { try await ports.commit(plan) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: try fixture.nativeURL(record, home: fixture.home).path))
    XCTAssertEqual(owner.count("prepare"), 0)
    await runtime.stop()
  }

  func testFinalLocalMarksAndOptOutRefusePlacement() async throws {
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff] {
      let fixture = try G63Fixture()
      defer { fixture.remove() }
      let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
      let runtime = try owner.runtime(), ports = runtime.ports()
      let plan = try await owner.plan(record, ports: ports)
      owner.changeState(disposition: disposition)
      await rejects { try await ports.commit(plan) }
      XCTAssertEqual(owner.count("prepare"), 0)
      await runtime.stop()
    }
  }

  func testAccountCancellationInsideFinalNativeReadRefusesBeforeIntent() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.onCurrent { owner.lifetime.invalidate() }
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("prepare"), 0)
    await runtime.stop()
  }

  func testAttachmentCancellationInsideFinalNativeReadRefusesBeforeIntent() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.onCurrent { owner.authority.stop() }
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("prepare"), 0)
    await runtime.stop()
  }

  func testTaskCancellationInsideFinalNativeReadRefusesBeforeIntent() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.onCurrent { withUnsafeCurrentTask { $0?.cancel() } }
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("prepare"), 0)
    await runtime.stop()
  }

  func testForgedBranchPlanAndMissingRetentionCannotCommit() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let incoming = try fixture.record(), localBytes = fixture.bytes + Data("{}\n".utf8)
    let local = try fixture.record(bytes: localBytes, version: G63Fixture.otherVersion)
    let owner = try G63Native(fixture: fixture, incoming: incoming, local: local, localBytes: localBytes)
    let runtime = try owner.runtime(), ports = runtime.ports()
    let forged = try await owner.plan(incoming, ports: ports, retain: false, branched: false)
    await rejects { try await ports.commit(forged) }
    try await ports.retain(incoming)
    await rejects { try await ports.commit(forged) }
    XCTAssertEqual(owner.count("prepare"), 0)
    XCTAssertEqual(try Data(contentsOf: fixture.nativeURL(local, home: fixture.home)), localBytes)
    await runtime.stop()
  }

  func testRetainFailureNeverPublishesNativePlacementIntent() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.fail("retain")
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("prepare"), 0)
    await runtime.stop()
    XCTAssertEqual(owner.count("incoming-close"), 1)
  }

  func testNativeAssociationReadbackCannotEchoAnotherOriginal() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.fail("association-read")
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("associate"), 1)
    XCTAssertEqual(owner.count("turn"), 0)
    await runtime.stop()
  }

  func testLostAssociationWriteReplaysDurableIntentWithoutStartingSession() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    owner.fail("associate-once")
    let first = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: first.ports()) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.nativeURL(record, home: fixture.home).path))
    let second = try owner.runtime()
    let result = try await BackendArrivalChats.place(record, ports: second.ports())
    guard case .verified = result else { return XCTFail("Expected durable placement replay") }
    XCTAssertEqual(owner.count("turn"), 0)
    XCTAssertEqual(owner.count("associate"), 2)
    await first.stop()
    await second.stop()
  }

  func testStopWaitsForReceiveAndClosesOnlyItsPinAndSubscription() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let gate = G63Gate()
    let runtime = try owner.runtime(receiveGate: gate)
    let receive = Task { try await runtime.ports().raw(record) }
    await gate.entered()
    let stopping = Task { await runtime.stop() }
    await gate.open()
    _ = await receive.result
    await stopping.value
    XCTAssertEqual(owner.count("incoming-close"), 1)
    XCTAssertEqual(owner.count("native-stop"), 1)
    XCTAssertEqual(owner.count("shared-stage-drain"), 0)
    await rejects { _ = try await runtime.ports().raw(record) }
  }

  func testRepeatedStopDrainsExactlyOnce() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let runtime = try owner.runtime()
    _ = try await runtime.ports().raw(record)
    async let first: Void = runtime.stop()
    async let second: Void = runtime.stop()
    _ = await (first, second)
    XCTAssertEqual(owner.count("incoming-close"), 1)
    XCTAssertEqual(owner.count("native-stop"), 1)
  }

  func testStopDuringLoserRetentionDrainsUnderActualWriterReservation() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), localBytes = fixture.bytes + Data("{}\n".utf8)
    let local = try fixture.record(bytes: localBytes, version: G63Fixture.otherVersion)
    let owner = try G63Native(fixture: fixture, incoming: record, local: local, localBytes: localBytes)
    let held = G63Gate()
    let runtime = try owner.runtime(retentionGate: held)
    let placement = Task { try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    await held.entered()
    XCTAssertThrowsError(try owner.exclusion.withExclusive {})
    runtime.cancel()
    let stopping = Task { await runtime.stop() }
    await held.open()
    do { _ = try await placement.value; XCTFail("Cancelled placement must refuse") } catch {}
    await stopping.value
    XCTAssertNoThrow(try owner.exclusion.withExclusive {})
    XCTAssertEqual(owner.count("loser-close"), 1)
    XCTAssertEqual(owner.count("incoming-close"), 1)
    XCTAssertEqual(owner.count("native-stop"), 1)
    XCTAssertEqual(owner.count("prepare"), 0)
  }

  func testLargeOriginalIsReadWithBoundedBuffers() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let data = Data(repeating: 31, count: BackendArrivalChatPaths.bufferBytes * 3 + 17)
    let record = try fixture.record(bytes: data, format: .opaque)
    let owner = try G63Native(fixture: fixture, incoming: record, incomingBytes: data)
    let runtime = try owner.runtime()
    let result = try await BackendArrivalChats.place(record, ports: runtime.ports())
    guard case .verified(let destination, _) = result else { return XCTFail("Expected bounded original placement") }
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: fixture.paths.project(destination))), data)
    await runtime.stop()
  }

  func testForeignArchiveCannotBindCurrentAccountAdapter() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let foreignHash = CloudSyncBytes.hash(Data("foreign-account".utf8))
    let foreign = try BackendCloudConversationArchive(directory: fixture.root.appendingPathComponent("cloud/" + foreignHash + "/archive"),
      content: G63Content(), subjectHash: foreignHash)
    XCTAssertThrowsError(try owner.runtime(archiveOverride: foreign))
    XCTAssertEqual(owner.count("target"), 0)
    XCTAssertEqual(owner.count("retain"), 0)
  }

  func testOrdinaryWriterReservationPreventsArrivalWithoutStoppingWriter() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    await owner.exclusion.enterOrdinary()
    defer { owner.exclusion.left() }
    let runtime = try owner.runtime()
    await rejects { _ = try await BackendArrivalChats.place(record, ports: runtime.ports()) }
    XCTAssertEqual(owner.count("prepare"), 0)
    XCTAssertEqual(owner.count("stop-session"), 0)
    await runtime.stop()
  }

  func testNewContentOnSameOriginalIdCannotReplacePinnedRecord() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let runtime = try owner.runtime()
    _ = try await runtime.ports().raw(record)
    let changed = try fixture.record(bytes: fixture.bytes + Data("{}\n".utf8))
    await rejects { _ = try await runtime.ports().raw(changed) }
    await runtime.stop()
  }

  func testOffLegacyFreeAndUnentitledAdmissionStayInert() throws {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: G63Fixture.subject, deviceId: G63Fixture.device,
      lifetime: lifetime, check: {})
    for (enabled, entitled) in [(false, true), (false, false), (true, false), (false, true)] {
      XCTAssertThrowsError(try NativeArrivalProviderChatOwners.admission(enabled: enabled,
        storageEntitled: entitled, subject: G63Fixture.subject, deviceId: G63Fixture.device,
        lifetime: lifetime, authority: authority))
    }
  }

  func testForeignAccountDeviceAndAttachmentIdentityRefuse() throws {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: G63Fixture.subject, deviceId: G63Fixture.device,
      lifetime: lifetime, check: {})
    for (subject, device, candidate) in [("foreign", G63Fixture.device, lifetime),
      (G63Fixture.subject, "foreign-device", lifetime), (G63Fixture.subject, G63Fixture.device, CloudArrivalWriteLifetime())] {
      XCTAssertThrowsError(try NativeArrivalProviderChatOwners.admission(enabled: true, storageEntitled: true,
        subject: subject, deviceId: device, lifetime: candidate, authority: authority))
    }
  }

  func testAbsentOwnerAdmissionDoesNotBecomeEmptySuccessfulPlacement() throws {
    let lifetime = CloudArrivalWriteLifetime()
    let authority = BackendArrivalW4AI.Authority(subject: G63Fixture.subject, deviceId: G63Fixture.device,
      lifetime: lifetime, check: {})
    XCTAssertThrowsError(try NativeArrivalProviderChatOwners.admission(enabled: true,
      storageEntitled: true, subject: G63Fixture.subject, deviceId: G63Fixture.device,
      lifetime: lifetime, authority: authority, hasOwners: false))
  }

  func testPlacementReceiptBindsBothHashesAndExactOriginal() throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record()
    let good = ArrivalPlacementReceipt(recordId: record.recordId, versionId: record.versionId,
      rawSha256: record.rawSha256, normalizedSha256: record.normalizedSha256)
    XCTAssertNoThrow(try Adapter.checkReceipt(good, record: record))
    for wrong in [
      ArrivalPlacementReceipt(recordId: "foreign", versionId: good.versionId, rawSha256: good.rawSha256, normalizedSha256: good.normalizedSha256),
      ArrivalPlacementReceipt(recordId: good.recordId, versionId: G63Fixture.otherVersion, rawSha256: good.rawSha256, normalizedSha256: good.normalizedSha256),
      ArrivalPlacementReceipt(recordId: good.recordId, versionId: good.versionId, rawSha256: String(repeating: "0", count: 64), normalizedSha256: good.normalizedSha256),
      ArrivalPlacementReceipt(recordId: good.recordId, versionId: good.versionId, rawSha256: good.rawSha256, normalizedSha256: nil)
    ] { XCTAssertThrowsError(try Adapter.checkReceipt(wrong, record: record)) }
  }

  func testTrueZeroInventoryIsDistinctFromUnavailableProviderRoot() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let empty = fixture.root.appendingPathComponent("empty-provider")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let roots: [CloudConversationRoot] = [.init(sourceID: "verified-zero", profileID: "inactive", provider: .codex, directory: empty),
      .init(sourceID: "unreadable-or-missing", profileID: "inactive", provider: .codex, directory: empty.appendingPathComponent("missing"))]
    let inventory = try CloudConversationEnumerator(roots: roots)
    while try await inventory.next() != nil {}
    let completed = await inventory.completedSources()
    XCTAssertEqual(completed, ["verified-zero"])
  }

  func testBinEntryRefusesBeforeProviderAdapterOrRawKeeperAccess() async throws {
    let fixture = try G63Fixture()
    defer { fixture.remove() }
    let record = try fixture.record(), owner = try G63Native(fixture: fixture, incoming: record)
    let removed = try record.entry(removed: .init(intentId: G63Fixture.otherVersion, by: "person", at: 1))
    let runtime = try owner.runtime()
    await rejects {
      let active = try BackendArrivalChats.decode(removed)
      _ = try await BackendArrivalChats.place(active, ports: runtime.ports())
    }
    XCTAssertEqual(owner.count("target"), 0)
    XCTAssertEqual(owner.count("retain"), 0)
    XCTAssertEqual(owner.count("bin"), 0)
    await runtime.stop()
  }

  private func rejects(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Expected refusal", file: file, line: line) }
    catch {}
  }
}

private struct G63Fixture: Sendable {
  static let subject = "63000000-0000-4000-8000-000000000001"
  static let device = "63000000-0000-4000-8000-000000000002"
  static let version = "63000000-0000-4000-8000-000000000003"
  static let otherVersion = "63000000-0000-4000-8000-000000000004"
  static let branchId = "63000000-0000-4000-8000-000000000005"
  let root: URL
  let paths: BackendArrivalPaths
  let home: PortablePath
  let branch: PortablePath
  let bytes: Data
  init() throws {
    root = Bundle(for: ArrivalG63Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g63-" + UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    paths = try .init(anchors: [.init(identity: PortablePath(anchor: .home), localPath: root.path),
      .init(identity: PortablePath(anchor: .deck), localPath: root.appendingPathComponent("deck").path)])
    home = try PortablePath(anchor: .home, segments: ["provider"])
    branch = try PortablePath(anchor: .deck, segments: ["branches", Self.branchId, "provider-home"])
    let metadata: [String: Any] = ["type": "session_meta", "payload": ["id": "g63-conversation", "cwd": root.appendingPathComponent("work").path]]
    bytes = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]) +
      Data("\n{\"type\":\"response_item\",\"payload\":{\"text\":\"unsent /source/old\"}}\n".utf8)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
  func record(bytes input: Data? = nil, version: String = Self.version,
    format: BackendArrivalChatPaths.Format = .codexJSONL) throws -> BackendArrivalChats.Record {
    let data = input ?? bytes
    let cwd = try PortablePath(anchor: .home, segments: ["work"])
    let map = [CloudSyncBytes.hash(Data(root.appendingPathComponent("work").path.utf8)): cwd]
    let normalized = try BackendArrivalChatPaths.rewrite(format: format, conversationId: "g63-conversation",
      map: map, paths: paths, normalized: true, read: { try Self.read(data, offset: $0, maximum: $1) }, write: { _ in })
    let hash = CloudSyncBytes.hash(data)
    let slice = ArrivalSlice(bundleId: "63000000-0000-4000-8000-000000000006", partNumber: 1,
      offset: .zero, length: try ArrivalCounter(Int64(data.count)), sha256: hash)
    return .init(recordId: "actual-archive-record", sourceId: "actual-home-source", homeId: "inactive-login-home",
      provider: .codex, profileId: "inactive", profileIds: ["inactive", "alias"], conversationId: "g63-conversation",
      name: "Retained original", projectId: nil, workingDirectory: cwd, sourceFormat: format,
      layout: "sessions/2026/11/26/rollout-g63-conversation.jsonl", byteLength: Int64(data.count),
      rawSha256: hash, normalizedSha256: normalized.sha256, prefixHash: CloudSyncBytes.hash(Data()), appendOffset: 0,
      links: [], pathMap: map, ranges: [.init(offset: 0, length: data.count, sha256: hash, slice: slice, sourceVersionId: version)],
      versionId: version, parents: [], originDeviceId: Self.device, modifiedAt: 1, keyEpoch: 2)
  }
  static func read(_ data: Data, offset: Int64, maximum: Int) throws -> Data {
    guard offset >= 0, offset <= Int64(data.count), maximum >= 0 else { throw BackendArrivalChats.Failure.invalidRange }
    let begin = Int(offset)
    return data.subdata(in: begin..<min(data.count, begin + maximum))
  }
  func destination(_ record: BackendArrivalChats.Record, home: PortablePath) throws -> PortablePath {
    try BackendArrivalChatPaths.destination(provider: record.provider, format: record.sourceFormat, layout: record.layout,
      conversationId: record.conversationId, workingDirectory: record.workingDirectory, home: home, paths: paths)
  }
  func nativeURL(_ record: BackendArrivalChats.Record, home: PortablePath) throws -> URL {
    URL(fileURLWithPath: try paths.project(destination(record, home: home)))
  }
  func writeNative(_ record: BackendArrivalChats.Record, bytes: Data, home: PortablePath) throws {
    let file = try nativeURL(record, home: home)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try bytes.write(to: file)
    guard chmod(file.path, 0o600) == 0 else { throw CloudFailure.unavailable }
  }
  func raw(_ bytes: Data, name: String) throws -> BackendArrivalChats.Raw {
    let directory = root.appendingPathComponent("pins")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = directory.appendingPathComponent(name)
    try bytes.write(to: file)
    let descriptor = try CloudConversationFileAccess.open(root: directory, relativePath: name)
    defer { Darwin.close(descriptor) }
    let stamp = try CloudConversationFileAccess.stamp(descriptor)
    return .init(length: Int64(bytes.count), read: { offset, maximum in
      guard maximum <= BackendArrivalChatPaths.bufferBytes else { throw BackendArrivalChats.Failure.invalidRange }
      let reopened = try CloudConversationFileAccess.open(root: directory, relativePath: name)
      defer { Darwin.close(reopened) }
      guard try CloudConversationFileAccess.stamp(reopened) == stamp else { throw BackendArrivalChats.Failure.changedSource }
      return try CloudConversationFileAccess.read(reopened, at: offset, count: maximum)
    }, unchanged: {
      let reopened = try CloudConversationFileAccess.open(root: directory, relativePath: name)
      defer { Darwin.close(reopened) }
      return try CloudConversationFileAccess.stamp(reopened) == stamp
    })
  }
}

/// A synthetic native provider port over an actual scratch persistence owner. Its real writer
/// exclusion is handed to B1; the adapter is tested against that same gate, not a second lock.
private final class G63Native: @unchecked Sendable {
  typealias Adapter = BackendCloudConversationArrivalPlacement
  typealias Record = BackendArrivalChats.Record
  let fixture: G63Fixture
  let incoming: Record
  let localBytes: Data?
  let incomingBytes: Data
  let lifetime = CloudArrivalWriteLifetime()
  let authority: BackendArrivalW4AI.Authority
  let exclusion = BackendArrivalB1FileAuthority.Exclusion()
  let archive: BackendCloudConversationArchive
  let persistence: BackendTaskPersistence
  private let lock = NSRecursiveLock()
  private var state: Adapter.State
  private var counts: [String: Int] = [:]
  private var failures = Set<String>()
  private var currentHook: (@Sendable () -> Void)?
  init(fixture: G63Fixture, incoming: Record, local: Record? = nil, localBytes: Data? = nil,
    incomingBytes: Data? = nil) throws {
    self.fixture = fixture
    self.incoming = incoming
    self.localBytes = localBytes
    self.incomingBytes = incomingBytes ?? fixture.bytes
    authority = .init(subject: G63Fixture.subject, deviceId: G63Fixture.device, lifetime: lifetime, check: {})
    let hash = CloudSyncBytes.hash(Data(G63Fixture.subject.utf8))
    archive = try .init(directory: fixture.root.appendingPathComponent("cloud/" + hash + "/archive"), content: G63Content(), subjectHash: hash)
    persistence = try .init(directory: fixture.root.appendingPathComponent("native-owner"), ownership: .exclusive)
    state = .init(identity: try .init(record: incoming), home: fixture.home, branchHome: fixture.branch,
      branchId: G63Fixture.branchId, localHead: local, revision: "native-actual-revision", disposition: .required)
    if let local, let localBytes { try fixture.writeNative(local, bytes: localBytes, home: fixture.home) }
  }
  func count(_ name: String) -> Int { lock.withLock { counts[name, default: 0] } }
  func note(_ name: String) { lock.withLock { counts[name, default: 0] += 1 } }
  func fail(_ name: String) { _ = lock.withLock { failures.insert(name) } }
  func onCurrent(_ action: @escaping @Sendable () -> Void) { lock.withLock { currentHook = action } }
  func changeState(revision: String? = nil, disposition: ArrivalLocalDisposition? = nil) {
    lock.withLock {
      state = .init(identity: state.identity, home: state.home, branchHome: state.branchHome, branchId: state.branchId,
        localHead: state.localHead, revision: revision ?? state.revision, disposition: disposition ?? state.disposition)
    }
  }
  func kept(_ record: Record) throws -> Data? {
    try lock.withLock { try persistence.readOwnedBytes("kept-" + record.versionId, maximumBytes: Int(record.byteLength)) }
  }
  func readAssociation(_ record: Record, destination: PortablePath) throws -> Adapter.Association? {
    try lock.withLock {
      guard !failures.contains("association-read"), let bytes = try persistence.readOwnedBytes("association-" + record.versionId, maximumBytes: 1024 * 1024) else { return nil }
      let association = try JSONDecoder().decode(Adapter.Association.self, from: bytes)
      return association.destination == destination ? association : nil
    }
  }
  func destination(_ entry: ArrivalEntry) throws -> URL {
    guard let path = entry.path, entry == (try incoming.entry(destination: path)) else {
      throw BackendArrivalChats.Failure.ownerConflict
    }
    let allowed = try [fixture.destination(incoming, home: fixture.home), fixture.destination(incoming, home: fixture.branch)]
    guard allowed.contains(path) else { throw BackendArrivalChats.Failure.ownerConflict }
    return URL(fileURLWithPath: try fixture.paths.project(path))
  }
  func runtime(receiveGate: G63Gate? = nil, retentionGate: G63Gate? = nil,
    archiveOverride: BackendCloudConversationArchive? = nil) throws -> Adapter {
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [fixture.root.appendingPathComponent("provider"), fixture.root.appendingPathComponent("deck/branches")],
      exclusion: exclusion, account: lifetime, attachment: lifetime,
      resolveDestination: { [self] in try destination($0) },
      validateEntry: { [self] entry in if let entry { _ = try destination(entry) } },
      check: { [authority] in try authority.checkSynchronous() })
    let files = BackendArrivalB1FileAuthority(locks: .init(directory: fixture.root.appendingPathComponent("writer-locks")),
      source: { _ in binding }, destination: { _, _ in binding }, repository: { _, _ in throw ArrivalFailure.unavailable })
    let receive: @Sendable (Record) async throws -> Adapter.Pin = { [self] record in
      if let receiveGate { await receiveGate.hold() }
      guard record == incoming else { throw CloudFailure.versionChanged }
      let raw = try fixture.raw(incomingBytes, name: "incoming-" + UUID().uuidString)
      return .init(original: Adapter.Pin.identity(record), raw: raw, close: { [self] in note("incoming-close") })
    }
    let native = Adapter.NativePorts(archive: archiveOverride ?? archive, target: { [self] record in
      note("target")
      try BackendArrivalChatPaths.HomeIdentity(record: incoming).check(record)
      return lock.withLock { .init(state: state, binding: binding) }
    }, current: { [self] _ in
      lock.withLock {
        let hook = currentHook
        currentHook = nil
        hook?()
        return state
      }
    }, prepare: { [self] association, revision in
      try lock.withLock {
        guard revision == state.revision else { throw BackendArrivalChats.Failure.ownerConflict }
        let bytes = try CloudWire.canonical(association), name = "pending-" + association.versionId
        if let old = try persistence.readOwnedBytes(name, maximumBytes: 1024 * 1024), old != bytes { throw CloudFailure.idReused }
        try persistence.writeBytes(name, data: bytes)
        note("prepare")
      }
    }, associate: { [self] association in
      try lock.withLock {
        note("associate")
        if failures.remove("associate-once") != nil { throw CloudFailure.unavailable }
        guard let pending = try persistence.readOwnedBytes("pending-" + association.versionId, maximumBytes: 1024 * 1024),
          try JSONDecoder().decode(Adapter.Association.self, from: pending) == association else { throw CloudFailure.versionChanged }
        try persistence.writeBytes("association-" + association.versionId, data: CloudWire.canonical(association))
      }
    }, association: { [self] record, version, destination in
      note("association-read-call")
      guard record == incoming.recordId else { throw CloudFailure.invalidRequest }
      let known: Record? = version == incoming.versionId ? incoming : lock.withLock { state.localHead }
      guard let known else { return nil }
      return try readAssociation(known, destination: destination)
    }, receive: { record, _, _ in try await receive(record) }, localOriginal: { [self] record in
      guard let bytes = localBytes, record == lock.withLock({ state.localHead }) else { throw ArrivalFailure.unavailable }
      let raw = try fixture.raw(bytes, name: "loser-" + UUID().uuidString)
      return .init(original: Adapter.Pin.identity(record), raw: raw, close: { [self] in note("loser-close") })
    }, stop: { [self] in note("native-stop") })
    return try Adapter(authority: authority, paths: fixture.paths, files: files, native: native, receiving: receive, retaining: { [self] record, pin in
      if record.versionId == G63Fixture.otherVersion, let retentionGate { await retentionGate.hold() }
      try lock.withLock {
        guard !failures.contains("retain") else { throw CloudFailure.unavailable }
        try pin.check(record)
        var bytes = Data()
        var offset: Int64 = 0
        while offset < record.byteLength {
          let piece = try pin.raw.read(offset, min(BackendArrivalChatPaths.bufferBytes, Int(record.byteLength - offset)))
          guard !piece.isEmpty else { throw CloudFailure.checksumMismatch }
          bytes.append(piece)
          offset += Int64(piece.count)
        }
        try persistence.writeBytes("kept-" + record.versionId, data: bytes)
        guard try persistence.readOwnedBytes("kept-" + record.versionId, maximumBytes: bytes.count) == bytes else { throw CloudFailure.checksumMismatch }
        note("retain")
      }
    })
  }
  func plan(_ record: Record, ports: BackendArrivalChats.PlacePorts, retain: Bool = true,
    branched: Bool = false) async throws -> BackendArrivalChats.Placement {
    let raw = try await ports.raw(record)
    if retain { try await ports.retain(record) }
    let target = try await ports.target(record)
    let home = branched ? target.branchHome : target.home
    let destination = try fixture.destination(record, home: home)
    return .init(record: record, entry: try record.entry(destination: destination), destination: destination,
      home: home, expectedRevision: target.revision, branched: branched,
      projection: .init(record: record, home: home, destination: destination, paths: ports.paths), raw: raw)
  }
}

private actor G63Gate {
  private var arrived = false
  private var opened = false
  private var held: CheckedContinuation<Void, Never>?
  private var observer: CheckedContinuation<Void, Never>?
  func hold() async {
    arrived = true
    observer?.resume()
    observer = nil
    if !opened { await withCheckedContinuation { held = $0 } }
  }
  func entered() async { if !arrived { await withCheckedContinuation { observer = $0 } } }
  func open() { opened = true; held?.resume(); held = nil }
}

private actor G63Content: CloudContentPort {
  private let key = SymmetricKey(data: Data(repeating: 63, count: 32))
  func state(storageClass: CloudStorageClass) -> CloudContentState { .init(available: true, epoch: 2, reason: nil) }
  func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
    codec: CloudContentCodec) throws -> CloudContentEnvelope {
    let aad = Data((G63Fixture.subject + ":" + blobId + ":" + String(epoch)).utf8)
    let box = try AES.GCM.seal(bytes, using: key, authenticating: aad)
    return .init(v: 1, suite: "g63-synthetic-aes-gcm", storageClass: storageClass, purpose: purpose,
      epoch: epoch, blobId: blobId, codec: .identity, plainBytes: Int64(bytes.count),
      nonce: Data(box.nonce).base64EncodedString(), ciphertext: box.ciphertext.base64EncodedString(), tag: box.tag.base64EncodedString())
  }
  func open(_ envelope: CloudContentEnvelope) throws -> Data {
    guard envelope.suite == "g63-synthetic-aes-gcm", let nonce = Data(base64Encoded: envelope.nonce),
      let ciphertext = Data(base64Encoded: envelope.ciphertext), let tag = Data(base64Encoded: envelope.tag) else { throw CloudFailure.checksumMismatch }
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
    let aad = Data((G63Fixture.subject + ":" + envelope.blobId + ":" + String(envelope.epoch)).utf8)
    return try AES.GCM.open(box, using: key, authenticating: aad)
  }
}
