import XCTest
import CryptoKit
import Foundation
@testable import TerminalDeckNativeCore

final class ArrivalReceiverTests: XCTestCase, @unchecked Sendable {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let version = "44444444-4444-4444-8444-444444444444"
  private static let root = Data(repeating: 7, count: 32)
  private let signing = P256.Signing.PrivateKey()

  private struct Trust: ArrivalReceiveTrustPort {
    let key: CloudPublicJWK
    func authorKey(deviceId: String) async throws -> CloudPublicJWK {
      guard deviceId == ArrivalReceiverTests.device else { throw ArrivalFailure.identityMismatch }
      return key
    }
  }
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalReceiverTests.root
    }
  }
  private actor Parts: ArrivalReceivePartPort {
    let descriptorAuthor: CloudPublicJWK
    init(descriptorAuthor: CloudPublicJWK) { self.descriptorAuthor = descriptorAuthor }
    var bundles: [String: ArrivalSealedBundle] = [:]
    var corrupt: Set<String> = []
    var calls: [String: Int] = [:]
    func add(_ bundle: ArrivalSealedBundle) { bundles[bundle.descriptor.bundleId] = bundle }
    func setCorrupt(_ ids: Set<String>) { corrupt = ids }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      guard let bundle = bundles[bundleId] else { throw ArrivalFailure.unavailable }
      return try .init(requestId: ArrivalReceiverTests.version,
        descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor), descriptor: bundle.descriptor,
        authorSignPublicJwk: descriptorAuthor)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      guard partNumber == 1, let bundle = bundles[descriptor.bundleId] else { throw ArrivalFailure.unavailable }
      calls[descriptor.bundleId, default: 0] += 1
      var data = bundle.ciphertext
      if corrupt.contains(descriptor.bundleId) { data[data.startIndex] ^= 1 }
      return data
    }
    func count(_ id: String) -> Int { calls[id, default: 0] }
  }
  private struct Projection: ArrivalPlacementProjectionPort {
    let root: URL
    var segments: [String]?
    var wrongProjection = false
    var mode: UInt16 = 0o640
    func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination {
      .init(root: root, segments: segments ?? [entry.recordId], mode: mode)
    }
    func project(entry: ArrivalEntry, original: Read, write: Write) throws {
      let bytes = try original(0, CloudArrivalBundle.readBufferBytes)
      let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "/source/home", with: wrongProjection ? "/wrong/home" : "/target/home")
      try write(0, Data(text.utf8))
    }
    func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String {
      let bytes = try read(0, CloudArrivalBundle.readBufferBytes)
      let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "/source/home", with: "${TD_HOME}")
        .replacingOccurrences(of: "/target/home", with: "${TD_HOME}")
      return CloudSecretsCrypto.hash(Data(text.utf8))
    }
  }
  private struct Owner: ArrivalPlacementOwnerPort {
    var active = false
    var valid = true
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      if active { throw ArrivalReceiveFailure.ownerBusy }
      return try operation()
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool { valid }
  }
  private func scratch() throws -> URL {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-receiver-scratch/" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return root.resolvingSymlinksInPath()
  }
  private func signer() -> CloudSyncSigner {
    let key = signing
    return { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }
  }
  private func reader(_ data: Data) -> CloudArrivalBundle.Read {
    { offset, maximum in
      guard offset < data.count else { return Data() }
      return data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum))
    }
  }
  private func entry(_ id: String, bytes: Data, slices: [ArrivalSlice] = [], normalized: String? = nil, projectId: String = "p") throws -> ArrivalEntry {
    .init(kind: "project-folders", recordId: id, projectId: projectId, rootId: "r", versionId: Self.version,
      parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      path: try PortablePath(anchor: .project, projectId: projectId, rootId: "r", segments: [id]),
      payloadType: "file", payload: CloudValue(.object([])), rawBytes: try .init(Int64(bytes.count)),
      rawSha256: CloudSecretsCrypto.hash(bytes), normalizedSha256: normalized, slices: slices)
  }
  private func file(_ id: String, text: String, parts: Parts, projectId: String = "p") async throws -> ArrivalEntry {
    let bytes = Data(text.utf8)
    let manifest = ArrivalManifestSlice(entryId: id, versionId: Self.version, fileOffset: .zero,
      partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
    let bundle = try await CloudArrivalBundle(context: context(projectId: projectId)).seal(manifest: [manifest], rootKey: Self.root, signer: signer(), read: reader(bytes))
    await parts.add(bundle)
    return try entry(id, bytes: bytes, slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1,
      offset: .zero, length: manifest.length, sha256: manifest.sha256)], projectId: projectId)
  }
  private func context(format: String = CloudArrivalWire.bundleFormat, projectId: String? = "p") -> ArrivalBundleContext {
    .init(subject: Self.subject, projectId: projectId, kind: "project-folders", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1, format: format)
  }
  private func receiver(parts: Parts, placement: CloudArrivalPlacement) throws -> CloudArrivalReceiver {
    .init(subject: Self.subject, parts: parts, trust: Trust(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)),
      unlock: Unlock(), placement: placement)
  }
  private func index(_ entries: [ArrivalEntry], parts: Parts, complete: Bool = true, projectId: String? = "p") async throws -> ArrivalIndexAnswer {
    let summary = try ArrivalWholeSetProof.records(entries)
    let kinds = Set(entries.map(\.kind)).sorted()
    let leaves = try kinds.map { kind in ArrivalInventoryLeaf(id: kind,
      summary: try ArrivalWholeSetProof.records(entries.filter { $0.kind == kind })) }
    let projectRoot = try ArrivalWholeSetProof.branches(leaves)
    let inventory = ArrivalInventory(complete: complete, items: try .init(summary.count), bytes: try .init(summary.bytes), root: projectRoot.root,
      kinds: try leaves.map { .init(kind: $0.id, items: try .init($0.summary.count), bytes: try .init($0.summary.bytes), root: $0.summary.root) })
    let header = ArrivalIndexHeader(projectId: projectId, generation: try .init(1), parentGenerations: [.zero], scanComplete: complete,
      kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: try .init(summary.bytes))
    var bytes = try CloudArrivalWire.encode(header) + Data([10])
    for entry in entries.sorted(by: { [$0.kind, $0.recordId, $0.versionId].lexicographicallyPrecedes([$1.kind, $1.recordId, $1.versionId]) }) { bytes += try CloudArrivalWire.encode(entry)
    bytes.append(10) }
    let store = IndexSink()
    let descriptor = try await CloudArrivalBundle(context: context(format: CloudArrivalWire.indexFormat, projectId: projectId)).sealIndex(
      rootKey: Self.root, signer: signer(), read: reader(bytes),
      validateLine: projectId == nil ? CloudArrivalReceiver.validateAccountCatalogLine : nil,
      emit: { _, bytes in await store.set(bytes) })
    await parts.add(ArrivalSealedBundle(descriptor: descriptor, ciphertext: await store.bytes))
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let unsigned = CloudValue(.object([
      .init("requestId", .string("55555555-5555-4555-8555-555555555555")), .init("scope", .string(projectId == nil ? "account" : "project")),
      .init("projectId", projectId.map(NativeRPCValue.string) ?? .null), .init("parentGeneration", .string("0")), .init("descriptorHash", .string(hash)),
      .init("indexBundleIds", .array([.string(descriptor.bundleId)])),
      .init("inventory", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(inventory)))
    ]))
    let message = Data("TD-ARRIVAL-INDEX-2\n".utf8) + (try CloudArrivalWire.encode(CloudValue(.object([
      .init("sub", .string(Self.subject)), .init("index", unsigned.raw)]))))
    return .init(requestId: "55555555-5555-4555-8555-555555555555", generation: try .init(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: Self.device,
      signature: CloudSecretsCrypto.encode(try signing.signature(for: message).rawRepresentation),
      publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
  }
  func testAuthenticatedAccountCatalogAcceptsNullProjectKindsAndProjectLeaves() async throws {
    let parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    func record(_ kind: String, _ id: String, _ project: String?) throws -> ArrivalEntry {
      .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: Self.version,
        parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1,
        platforms: [.macos], payloadType: "record", payload: CloudValue(.object([])), rawBytes: .zero,
        rawSha256: CloudSecretsCrypto.hash(Data()), slices: [])
    }
    let entries = try [record("memory", "note", nil), record("seats", "seat", nil),
      record("settings", "account-setting", nil), record("settings", "project-setting", "p")]
    let owner = RecordingPlacement()
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts,
      trust: Trust(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)), unlock: Unlock(), placement: owner)
    let answer = try await index(entries, parts: parts, projectId: nil)
    let verified = try await receiver.readAccountCatalog(answer)
    XCTAssertNil(verified.projectId)
    XCTAssertEqual(verified.entries, entries)
    let result = try await receiver.receive(verified)
    XCTAssertEqual(result.receipts.count, entries.count)
    XCTAssertTrue(ArrivalWholeSetProof.requiredSetIsComplete(index: verified, result: result))
    do { _ = try await receiver.readIndex(answer, projectId: "p"); XCTFail("Account signature accepted as project") }
    catch { }
  }

  func testAccountCatalogStillRejectsChangedSignatureAndInventory() async throws {
    let parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let answer = try await index([], parts: parts, projectId: nil)
    let owner = RecordingPlacement()
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts,
      trust: Trust(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)), unlock: Unlock(), placement: owner)
    let wrong = ArrivalIndexAnswer(requestId: answer.requestId, generation: answer.generation,
      descriptorHash: String(repeating: "a", count: 64), indexBundleIds: answer.indexBundleIds,
      inventory: answer.inventory, createdBy: answer.createdBy, signature: answer.signature,
      publisherSignPublicJwk: answer.publisherSignPublicJwk)
    do { _ = try await receiver.readAccountCatalog(wrong); XCTFail("Changed signed inventory accepted") }
    catch { }
    let count = await owner.count()
    XCTAssertEqual(count, 0)
  }

  private actor RecordingPlacement: ArrivalPlacementPort {
    var committed = 0
    func stage(entry: ArrivalEntry) {}
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) {}
    func verifyAndCommit(entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      committed += 1
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
    func abandon(entry: ArrivalEntry) {}
    func count() -> Int { committed }
  }

  private actor IndexSink {
    var bytes = Data()
    func set(_ data: Data) { bytes = data }
  }

  func testCorruptPartRetainedWhileHealthyFileArrivesAndOnlyBadPartRetries() async throws {
    let root = try scratch(), parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let bad = try await file("bad", text: "corrupt me", parts: parts)
    let good = try await file("good", text: "healthy", parts: parts)
    let badID = bad.slices[0].bundleId
    await parts.setCorrupt([badID])
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    let receiver = try receiver(parts: parts, placement: placement)
    let answer = try await index([bad, good], parts: parts)
    let verified = try await receiver.readIndex(answer, projectId: "p")
    let result = try await receiver.receive(verified)
    XCTAssertEqual(result.receipts.map(\.recordId), ["good"])
    XCTAssertEqual(result.retained.map(\.recordId), ["bad"])
    XCTAssertEqual(result.retryParts, [.init(bundleId: badID, partNumber: 1)])
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("good")), Data("healthy".utf8))
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("bad").path))
    await parts.setCorrupt([])
    let retry = try await receiver.receive(verified)
    XCTAssertEqual(retry.receipts.count, 2)
    XCTAssertTrue(retry.retained.isEmpty)
    let goodCalls = await parts.count(good.slices[0].bundleId)
    XCTAssertEqual(goodCalls, 1)
  }

  func testCorruptProjectDoesNotPreventHealthyProject() async throws {
    let root = try scratch(), parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let bad = try await file("bad-project", text: "bad", parts: parts)
    let good = try await file("good-project", text: "good", parts: parts, projectId: "q")
    await parts.setCorrupt([bad.slices[0].bundleId])
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    let receiver = try receiver(parts: parts, placement: placement)
    let badAnswer = try await index([bad], parts: parts)
    let goodAnswer = try await index([good], parts: parts, projectId: "q")
    let badIndex = try await receiver.readIndex(badAnswer, projectId: "p")
    let badResult = try await receiver.receive(badIndex)
    XCTAssertEqual(badResult.retained.count, 1)
    let goodIndex = try await receiver.readIndex(goodAnswer, projectId: "q")
    let goodResult = try await receiver.receive(goodIndex)
    XCTAssertEqual(goodResult.receipts.count, 1)
    XCTAssertTrue(try ArrivalWholeSetProof.isHere(index: goodIndex, localEntries: [good], result: goodResult,
      expectedSources: ["q"], completedSources: ["q"], failedScans: 0))
    XCTAssertFalse(try ArrivalWholeSetProof.isHere(index: badIndex, localEntries: [], result: badResult,
      expectedSources: ["p"], completedSources: ["p"], failedScans: 0))
  }

  func testCrashAfterRenameBeforeReceiptRecoversWithoutSecondPlacement() async throws {
    let root = try scratch(), bytes = Data("durable".utf8)
    let item = try entry("crash", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner(), checkpoint: {
      if case .renamed = $0 { throw ArrivalReceiveFailure.interrupted }
    })
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Injected crash missing") }
    catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .interrupted) }
    let before = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("crash").path)[.systemFileNumber] as? NSNumber
    let recovered = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    let receipt = try await recovered.verifyAndCommit(entry: item)
    XCTAssertEqual(receipt.rawSha256, item.rawSha256)
    let after = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("crash").path)[.systemFileNumber] as? NSNumber
    XCTAssertEqual(before, after)
  }

  func testDiskShortageIsWaitingWithRequiredBytesAndKeepsExistingFile() async throws {
    let root = try scratch(), parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let item = try await file("full", text: "new bytes", parts: parts)
    try Data("local work".utf8).write(to: root.appendingPathComponent("full"))
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner(), freeBytes: { _ in 0 })
    let receiver = try receiver(parts: parts, placement: placement)
    let answer = try await index([item], parts: parts)
    let verified = try await receiver.readIndex(answer, projectId: "p")
    let result = try await receiver.receive(verified)
    XCTAssertTrue(result.receipts.isEmpty)
    XCTAssertEqual(result.retained.first?.reason, "disk_space")
    XCTAssertEqual(result.retained.first?.neededBytes, item.rawBytes.value)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("full")), Data("local work".utf8))
  }

  func testSymlinkParentAndDotTraversalNeverWriteOutsideRoot() async throws {
    let root = try scratch(), outside = try scratch()
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
    let item = try entry("target", bytes: Data())
    for segments in [["escape", "target"], ["..", "target"]] {
      let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root, segments: segments), owner: Owner())
      do { try await placement.stage(entry: item)
      XCTFail("Unsafe path accepted") }
      catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .unsafePath) }
    }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
  }

  func testSymlinkDestinationIsNotFollowedOrReplaced() async throws {
    let root = try scratch(), outside = try scratch(), bytes = Data("incoming".utf8)
    let target = outside.appendingPathComponent("work")
    try Data("keep".utf8).write(to: target)
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: target)
    let item = try entry("link", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Symlink accepted") }
    catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .unsafePath) }
    XCTAssertEqual(try Data(contentsOf: target), Data("keep".utf8))
    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: root.appendingPathComponent("link").path), target.path)
  }

  func testProjectedContentMatchesNormalizedHashAndRetainsOriginalRawHash() async throws {
    let root = try scratch(), bytes = Data("cwd=/source/home/project".utf8)
    let normalized = CloudSecretsCrypto.hash(Data("cwd=${TD_HOME}/project".utf8))
    let item = try entry("paths", bytes: bytes, normalized: normalized)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    let receipt = try await placement.verifyAndCommit(entry: item)
    XCTAssertEqual(receipt.rawSha256, CloudSecretsCrypto.hash(bytes))
    XCTAssertEqual(receipt.normalizedSha256, normalized)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("paths")), Data("cwd=/target/home/project".utf8))
  }

  func testWrongProjectedNormalizedHashDoesNotPlace() async throws {
    let root = try scratch(), bytes = Data("/source/home".utf8)
    let item = try entry("bad-projection", bytes: bytes, normalized: CloudSecretsCrypto.hash(Data("${TD_HOME}".utf8)))
    let placement = CloudArrivalPlacement(subject: Self.subject,
      projection: Projection(root: root, wrongProjection: true), owner: Owner())
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Wrong normalized bytes placed") }
    catch { XCTAssertEqual(error as? ArrivalFailure, .checksumMismatch) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("bad-projection").path))
  }

  func testFailedScanUnknownIndexAndMissingSourceCannotBeHere() throws {
    let empty = try ArrivalWholeSetProof.records([]), generation = try ArrivalCounter(1)
    func here(_ expected: ArrivalInventoryRoot?, sources: Set<String>?, completed: Set<String>, scans: Int = 0, waiting: Int = 0) -> Bool {
      ArrivalWholeSetProof.isHere(generation: generation, localGeneration: generation, expectedSources: sources,
        completedSources: completed, failedScans: scans, waiting: waiting, expected: expected, local: empty, ownerVerified: true)
    }
    XCTAssertFalse(here(nil, sources: nil, completed: []))
    XCTAssertFalse(here(empty, sources: ["rules"], completed: []))
    XCTAssertFalse(here(empty, sources: ["rules"], completed: ["rules"], scans: 1))
    XCTAssertFalse(here(empty, sources: ["rules"], completed: ["rules"], waiting: 1))
    XCTAssertTrue(here(empty, sources: ["rules"], completed: ["rules"]))
  }

  func testActiveOwnerIsNotOverwritten() async throws {
    let root = try scratch(), bytes = Data("incoming".utf8), target = root.appendingPathComponent("active")
    try Data("active owner's work".utf8).write(to: target)
    let item = try entry("active", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner(active: true))
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Active owner overwritten") }
    catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerBusy) }
    XCTAssertEqual(try Data(contentsOf: target), Data("active owner's work".utf8))
  }

  func testOwnerVerificationFailureDoesNotIssueReceipt() async throws {
    let root = try scratch(), bytes = Data("pending".utf8), item = try entry("verify", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner(valid: false))
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Unverified owner acknowledged") }
    catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .ownerVerification) }
  }

  func testReadOnlyFileModeCanBeVerifiedAndReceipted() async throws {
    let root = try scratch(), bytes = Data("read only".utf8), item = try entry("readonly", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root, mode: 0o444), owner: Owner())
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: bytes)
    let receipt = try await placement.verifyAndCommit(entry: item)
    XCTAssertEqual(receipt.rawSha256, item.rawSha256)
    let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("readonly").path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o444)
  }

  func testWrongLogicalFileHashFailsBeforeRename() async throws {
    let root = try scratch(), bytes = Data("expected".utf8), item = try entry("raw", bytes: bytes)
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    try await placement.stage(entry: item)
    try await placement.write(entry: item, offset: .zero, bytes: Data("tampered".utf8))
    do { _ = try await placement.verifyAndCommit(entry: item)
    XCTFail("Hash mismatch placed") }
    catch { XCTAssertEqual(error as? ArrivalFailure, .checksumMismatch) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("raw").path))
  }

  func testUnsignedIndexCannotPlaceAndFailedScanRemainsIncomplete() async throws {
    let root = try scratch(), parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    let receiver = try receiver(parts: parts, placement: placement)
    let answer = try await index([], parts: parts, complete: false)
    let verified = try await receiver.readIndex(answer, projectId: "p")
    XCTAssertFalse(verified.scanComplete)
    let incomplete = try await receiver.receive(verified)
    XCTAssertFalse(try ArrivalWholeSetProof.isHere(index: verified, localEntries: [], result: incomplete,
      expectedSources: ["p"], completedSources: ["p"], failedScans: 0))
    let forged = ArrivalIndexAnswer(requestId: answer.requestId, generation: try .init(2), descriptorHash: answer.descriptorHash,
      indexBundleIds: answer.indexBundleIds, inventory: answer.inventory, createdBy: answer.createdBy, signature: answer.signature)
    do { _ = try await receiver.readIndex(forged, projectId: "p")
    XCTFail("Unsigned generation accepted") }
    catch { /* The signature verifier must refuse it before placement. */ }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  func testVerifiedIndexCannotCrossAccountBoundary() async throws {
    let root = try scratch(), parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let placement = CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner())
    let original = try receiver(parts: parts, placement: placement)
    let answer = try await index([], parts: parts)
    let verified = try await original.readIndex(answer, projectId: "p")
    let other = CloudArrivalReceiver(subject: "66666666-6666-4666-8666-666666666666", parts: parts,
      trust: Trust(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)), unlock: Unlock(), placement: placement)
    do {
      _ = try await other.receive(verified)
      XCTFail("Cross-account index accepted")
    } catch { XCTAssertEqual(error as? ArrivalFailure, .identityMismatch) }
  }

  func testWholeSetRootsAreOrderIndependentAndBindIdentityAndGeneration() throws {
    let a = try entry("a", bytes: Data("one".utf8)), b = try entry("b", bytes: Data("two".utf8))
    let ab = try ArrivalWholeSetProof.records([a, b]), ba = try ArrivalWholeSetProof.records([b, a])
    XCTAssertEqual(ab, ba)
    XCTAssertThrowsError(try ArrivalWholeSetProof.records([a, a]))
    let root = try ArrivalWholeSetProof.branches([.init(id: "p", summary: ab)])
    XCTAssertNotEqual(root.root, try ArrivalWholeSetProof.branches([.init(id: "q", summary: ab)]).root)
    XCTAssertFalse(ArrivalWholeSetProof.isHere(generation: try .init(2), localGeneration: try .init(1), expectedSources: ["p"],
      completedSources: ["p"], failedScans: 0, waiting: 0, expected: root, local: root, ownerVerified: true))
  }
}

extension ArrivalReceiverTests {
  func testJoinedHistoricalAuthorMetadataWorksWithRosterUnavailable() async throws {
    struct OfflineRoster: ArrivalReceiveTrustPort {
      func authorKey(deviceId: String) async throws -> CloudPublicJWK { throw ArrivalFailure.unavailable }
    }
    let root = try scratch()
    let parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let entry = try await file("retired-source", text: "available from stored Cloud", parts: parts)
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts, trust: OfflineRoster(), unlock: Unlock(),
      placement: CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner()))
    let verified = try await receiver.readIndex(index([entry], parts: parts), projectId: "p")
    let result = try await receiver.receive(verified)
    XCTAssertEqual(result.receipts.count, 1)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(entry.recordId)), Data("available from stored Cloud".utf8))
  }

  func testJoinedLocalMarkAndKindOffNeverPlaceOrDownloadAndRemainHonest() async throws {
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .syncOff] {
      let root = try scratch()
      let parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
      let entry = try await file("marked", text: "preserved in Cloud", parts: parts)
      let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts,
        trust: Trust(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)), unlock: Unlock(),
        placement: CloudArrivalPlacement(subject: Self.subject, projection: Projection(root: root), owner: Owner()),
        disposition: { _ in disposition })
      let verified = try await receiver.readIndex(index([entry], parts: parts), projectId: "p")
      let result = try await receiver.receive(verified)
      XCTAssertEqual(result.intentionalAbsences.first?.reason, disposition)
      XCTAssertTrue(ArrivalWholeSetProof.requiredSetIsComplete(index: verified, result: result))
      XCTAssertFalse(try ArrivalWholeSetProof.isHere(index: verified, localEntries: [], result: result,
        expectedSources: [], completedSources: [], failedScans: 0))
      let downloads = await parts.count(entry.slices[0].bundleId)
      XCTAssertEqual(downloads, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(entry.recordId).path))
    }
  }

  func testJoinedMissingHistoricalPublisherMetadataRefusesBeforePlacement() async throws {
    let root = try scratch()
    let parts = Parts(descriptorAuthor: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    let entry = try await file("no-publisher", text: "preserve", parts: parts)
    let good = try await index([entry], parts: parts)
    let missing = ArrivalIndexAnswer(requestId: good.requestId, generation: good.generation, descriptorHash: good.descriptorHash,
      indexBundleIds: good.indexBundleIds, inventory: good.inventory, createdBy: good.createdBy, signature: good.signature)
    let receiver = try receiver(parts: parts, placement: .init(subject: Self.subject, projection: Projection(root: root), owner: Owner()))
    do { _ = try await receiver.readIndex(missing, projectId: "p"); XCTFail("Missing publisher accepted") }
    catch { XCTAssertEqual(error as? ArrivalFailure, .invalidSignature) }
  }
}
