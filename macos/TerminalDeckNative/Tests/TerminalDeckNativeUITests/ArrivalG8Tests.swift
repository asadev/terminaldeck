import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

// All stores, keys, owners and directories are synthetic. These tests do not consult a Keychain,
// provider profile, service, installed app, session host or process. They are written, not run.
@MainActor
final class ArrivalG8Tests: XCTestCase {
  private func fixture() async throws -> B3Fixture {
    let value = try await B3Fixture.make(rootURL: Bundle(for: ArrivalG8Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g8-" + UUID().uuidString))
    addTeardownBlock { await value.graph.seal(); try value.cleanup() }
    return value
  }

  private func rejects<T>(_ operation: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do {
      _ = try await operation()
      XCTFail("Expected custody refusal", file: file, line: line)
    } catch {}
  }

  private func reference(_ bytes: Data, fixture: B3Fixture, epoch: Int = 1) async throws -> String {
    let envelope = try CloudSecretsCrypto.sealContent(bytes, root: fixture.root, sub: B3Fixture.subject.sub,
      blobId: UUID().uuidString.lowercased(), purpose: .secret, epoch: epoch)
    return try await fixture.custody.arrivalRetain(CloudWire.canonical(envelope))
  }

  private func raw(_ material: BackendArrivalKeys.Sealed, fixture: B3Fixture) async throws -> BackendArrivalB3SecretAccess.Raw {
    let encoded = try await fixture.custody.arrivalRead(material.reference)
    let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: encoded, maximumBytes: CloudWire.maximumBlobBytes)
    let plain = try CloudSecretsCrypto.openContent(envelope, root: fixture.root, sub: B3Fixture.subject.sub, epoch: envelope.epoch)
    return try CloudWire.decode(BackendArrivalB3SecretAccess.Raw.self, from: plain, maximumBytes: CloudWire.maximumPlainChunkBytes)
  }

  private func access(_ fixture: B3Fixture, stage: ArrivalPinnedRangeStage? = nil,
    root: (@Sendable (Int) async throws -> Data)? = nil) -> BackendArrivalB3SecretAccess {
    let readRoot: @Sendable (Int) async throws -> Data = root ?? { epoch in
      if let current = try await fixture.local.read(), current.epoch == epoch { return current.root }
      guard let historical = try await fixture.local.archived(epoch: epoch) else { throw CloudFailure.secretsLocked }
      return historical.root
    }
    if let stage {
      return BackendArrivalB3SecretAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device, graph: fixture.graph,
        content: fixture.content, local: fixture.local, custody: fixture.custody, lifetime: fixture.lifetime,
        check: { try fixture.lifetime.check() }, root: readRoot, receiveStage: stage)
    }
    return BackendArrivalB3SecretAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device, graph: fixture.graph,
      content: fixture.content, local: fixture.local, custody: fixture.custody, lifetime: fixture.lifetime,
      check: { try fixture.lifetime.check() }, root: readRoot)
  }

  func testDescriptorReopensCustodyInFreshAdapterWithoutRegistration() async throws {
    let f = try await fixture()
    let bytes = Data("g8 synthetic descriptor".utf8)
    let sealed = try await f.access.seal(bytes)
    let reopened = access(f)
    let descriptor = try await reopened.material(reference: sealed.reference)
    XCTAssertEqual(descriptor, sealed)
    let actual = try await reopened.read(descriptor, offset: 3, maximumBytes: 7)
    XCTAssertEqual(actual, bytes.subdata(in: 3..<10))
  }

  func testOpaqueImportedAliasReopensAfterGraphReconstruction() async throws {
    let f = try await fixture()
    let bytes = Data("g8 imported original".utf8)
    let imported = BackendArrivalKeys.Sealed(reference: "g8-opaque-imported-handle", rawBytes: Int64(bytes.count),
      rawSha256: CloudSecretsCrypto.hash(bytes))
    try await f.access.retainOriginal(imported, bytes: bytes, keyEpoch: 1)
    let fresh = try await B3Fixture.make(rootURL: f.directory)
    addTeardownBlock { await fresh.graph.seal() }
    let descriptor = try await fresh.access.material(reference: imported.reference)
    XCTAssertEqual(descriptor, imported)
    let actual = try await fresh.access.read(descriptor, offset: 0, maximumBytes: bytes.count)
    XCTAssertEqual(actual, bytes)
  }

  // Ten distinct malformed manifest cases, independently sealed by the same synthetic account.
  func testDescriptorRejectsForeignClassEpochHashLengthAndLayout() async throws {
    let f = try await fixture()
    let sealed = try await f.access.seal(Data("g8 manifest".utf8))
    let original = try await raw(sealed, fixture: f)
    let baseline = try NativeRPCValue.parseJSON(CloudWire.canonical(original))
    let mutations: [(String, NativeRPCValue)] = [
      ("subject", .object([.init("issuer", .string(B3Fixture.subject.issuer)), .init("sub", .string(UUID().uuidString.lowercased()))])),
      ("subject", .object([.init("issuer", .string("https://foreign.test")), .init("sub", .string(B3Fixture.subject.sub))])),
      ("storageClass", .string("brain")),
      ("epoch", .number(2)),
      ("epoch", .number(0)),
      ("bytes", .number(-1)),
      ("sha256", .string("invalid")),
      ("parts", .array([])),
      ("parts", .array([.string("../outside")])),
      ("partSha256", .array([]))
    ]
    for (field, value) in mutations {
      let fields = try XCTUnwrap(baseline.fields).filter { $0.key != field } + [.init(field, value)]
      let ref = try await reference(CloudWire.canonical(CloudValue(.object(fields))), fixture: f)
      await rejects { try await f.access.material(reference: ref) }
    }
  }

  func testDescriptorRejectsDuplicateManifestKeys() async throws {
    let f = try await fixture()
    let sealed = try await f.access.seal(Data())
    var encoded = try CloudWire.canonical(try await raw(sealed, fixture: f))
    encoded.removeLast()
    encoded.append(Data(",\"epoch\":1}".utf8))
    let ref = try await reference(encoded, fixture: f)
    await rejects { try await f.access.material(reference: ref) }
  }

  func testLegacyManifestWithoutPlainChunkHashesStillAuthenticatesItsCiphertext() async throws {
    let f = try await fixture()
    let bytes = Data("legacy g8 synthetic original".utf8)
    let part = try await reference(bytes, fixture: f)
    let legacy = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1,
      bytes: Int64(bytes.count), sha256: CloudSecretsCrypto.hash(bytes), parts: [part])
    let ref = try await reference(CloudWire.canonical(legacy), fixture: f)
    let material = try await f.access.material(reference: ref)
    let actual = try await f.access.read(material, offset: 0, maximumBytes: bytes.count)
    XCTAssertEqual(actual, bytes)
    let file = f.directory.appendingPathComponent("cloud-secret-conflicts/arrival-" + part + ".sealed")
    try Data("corrupt ciphertext".utf8).write(to: file)
    await rejects { try await f.access.read(material, offset: 0, maximumBytes: bytes.count) }
  }

  func testDescriptorRefusesMalformedOrUnknownOpaqueHandles() async throws {
    let f = try await fixture()
    for handle in ["", "../outside", "g8\0suffix", String(repeating: "a", count: 64)] {
      await rejects { try await f.access.material(reference: handle) }
    }
  }

  func testRangeRefusesForgedDescriptorLengthAndHash() async throws {
    let f = try await fixture()
    let sealed = try await f.access.seal(Data("g8 bound bytes".utf8))
    let variants = [
      BackendArrivalKeys.Sealed(reference: sealed.reference, rawBytes: sealed.rawBytes + 1, rawSha256: sealed.rawSha256),
      BackendArrivalKeys.Sealed(reference: sealed.reference, rawBytes: sealed.rawBytes, rawSha256: String(repeating: "0", count: 64))
    ]
    for forged in variants { await rejects { try await f.access.read(forged, offset: 0, maximumBytes: 4) } }
  }

  func testRangeValidatesOffsetAndSizeWithoutOverflow() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([1, 2, 3]))
    for (offset, count) in [(Int64(-1), 1), (Int64(4), 1), (Int64.max, 1), (Int64(0), 0), (Int64(0), -1)] {
      await rejects { try await f.access.read(material, offset: offset, maximumBytes: count) }
    }
    let remainder = try await f.access.read(material, offset: 1, maximumBytes: Int.max)
    let end = try await f.access.read(material, offset: 3, maximumBytes: 1)
    XCTAssertEqual(remainder, Data([2, 3]))
    XCTAssertTrue(end.isEmpty)
  }

  func testRangeRefusesAnAuthenticatedPartWithWrongIndependentPlainHash() async throws {
    let f = try await fixture()
    let bytes = Data("g8 chunk digest".utf8)
    let part = try await reference(bytes, fixture: f)
    let manifest = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1, bytes: Int64(bytes.count),
      sha256: CloudSecretsCrypto.hash(bytes), parts: [part], partSha256: [String(repeating: "f", count: 64)])
    let ref = try await reference(CloudWire.canonical(manifest), fixture: f)
    let descriptor = try await f.access.material(reference: ref)
    await rejects { try await f.access.read(descriptor, offset: 2, maximumBytes: 3) }
  }

  func testRangeRefusesAChunkFromAnotherEpoch() async throws {
    let f = try await fixture()
    let bytes = Data("g8 wrong epoch".utf8)
    let part = try await reference(bytes, fixture: f, epoch: 2)
    let manifest = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1, bytes: Int64(bytes.count),
      sha256: CloudSecretsCrypto.hash(bytes), parts: [part], partSha256: [CloudSecretsCrypto.hash(bytes)])
    let ref = try await reference(CloudWire.canonical(manifest), fixture: f)
    let descriptor = try await f.access.material(reference: ref)
    await rejects { try await f.access.read(descriptor, offset: 0, maximumBytes: bytes.count) }
  }

  func testRangeOnlyDecryptsIntersectingChunks() async throws {
    let f = try await fixture()
    let stride = CloudWire.maximumPlainChunkBytes
    let material = try await f.access.seal(byteCount: Int64(stride + 19)) { offset, maximum in
      Data(repeating: offset == 0 ? 17 : 29, count: maximum)
    }
    let manifest = try await raw(material, fixture: f)
    let untouched = try XCTUnwrap(manifest.parts.last)
    let file = f.directory.appendingPathComponent("cloud-secret-conflicts/arrival-" + untouched + ".sealed")
    try Data("corrupt unrequested chunk".utf8).write(to: file)
    let roots = G8RootReads()
    let reader = access(f, root: { epoch in await roots.add(epoch); return f.root })
    let bytes = try await reader.read(material, offset: 2, maximumBytes: 7)
    XCTAssertEqual(bytes, Data(repeating: 17, count: 7))
    let opened = await roots.values
    XCTAssertEqual(opened, [1, 1]) // manifest and requested chunk only
    await rejects { try await reader.read(material, offset: Int64(stride), maximumBytes: 1) }
  }

  func testRangeCrossesChunksWithoutOpeningWholeMaterial() async throws {
    let f = try await fixture()
    let stride = CloudWire.maximumPlainChunkBytes
    let reads = G8CaptureFacts()
    let material = try await f.access.seal(byteCount: Int64(stride + 13)) { offset, maximum in
      reads.range(offset: offset, count: maximum)
      return Data(repeating: offset == 0 ? 4 : 9, count: maximum)
    }
    let result = try await f.access.read(material, offset: Int64(stride - 3), maximumBytes: 8)
    XCTAssertEqual(result, Data([4, 4, 4, 9, 9, 9, 9, 9]))
    XCTAssertEqual(reads.largestRange, stride)
    XCTAssertEqual(reads.rangeCount, 2)
  }

  func testHistoricalDescriptorAndAliasKeepTheirOriginalEpochAfterRotation() async throws {
    let f = try await fixture()
    let bytes = Data("g8 epoch original".utf8)
    let sealed = try await f.access.seal(bytes)
    let readKey = try await f.local.read()
    let old = try XCTUnwrap(readKey)
    await f.local.archive(old)
    await f.local.saveVerified(.init(subject: old.subject, deviceId: old.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 39, count: 32), recoveryPublicKey: old.recoveryPublicKey, acknowledged: true))
    let alias = BackendArrivalKeys.Sealed(reference: "g8-historical-import", rawBytes: Int64(bytes.count), rawSha256: sealed.rawSha256)
    try await f.access.retainOriginal(alias, bytes: bytes, keyEpoch: 1)
    let descriptor = try await f.access.material(reference: alias.reference)
    XCTAssertEqual(descriptor, alias)
    let result = try await f.access.read(descriptor, offset: 0, maximumBytes: bytes.count)
    XCTAssertEqual(result, bytes)
    await rejects { try await f.access.retainOriginal(alias, bytes: bytes, keyEpoch: 2) }
    let current = try await f.local.read()?.epoch
    XCTAssertEqual(current, 2)
  }

  func testUnavailableHistoricalRootCannotReturnACompleteEmptyDescriptor() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data())
    let readKey = try await f.local.read()
    let current = try XCTUnwrap(readKey)
    await f.local.saveVerified(.init(subject: current.subject, deviceId: current.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 39, count: 32), recoveryPublicKey: current.recoveryPublicKey, acknowledged: true))
    await rejects { try await f.access.material(reference: material.reference) }
  }

  func testLocalForeignAccountRefusesBeforeAnyRootRead() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([7]))
    let readKey = try await f.local.read()
    let old = try XCTUnwrap(readKey)
    await f.local.saveVerified(.init(subject: .init(issuer: old.subject.issuer, sub: UUID().uuidString.lowercased()),
      deviceId: old.deviceId, epoch: 1, version: CloudSequence(1), root: old.root,
      recoveryPublicKey: old.recoveryPublicKey, acknowledged: true))
    let roots = G8RootReads()
    let reader = access(f, root: { epoch in await roots.add(epoch); return f.root })
    await rejects { try await reader.material(reference: material.reference) }
    let values = await roots.values
    XCTAssertTrue(values.isEmpty)
  }

  func testAttachmentCancellationDuringRootAwaitPreventsReturningBytes() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([3, 4]))
    let barrier = B3Barrier()
    let reader = access(f, root: { _ in await barrier.arrive(); return f.root })
    let attachment = CloudArrivalWriteLifetime()
    let task = Task {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.lifetime, attachment: attachment)) {
        try await reader.read(material, offset: 0, maximumBytes: 1)
      }
    }
    await barrier.waitForEntry()
    attachment.invalidate()
    await barrier.release()
    await rejects { try await task.value }
    XCTAssertTrue(f.lifetime.isActive)
  }

  func testAliasCannotBeAcknowledgedWhenAccountRetiresDuringSealing() async throws {
    let f = try await fixture()
    let barrier = B3Barrier()
    let writer = access(f, root: { _ in await barrier.arrive(); return f.root })
    let bytes = Data("g8 cancelled alias".utf8)
    let alias = BackendArrivalKeys.Sealed(reference: "g8-cancelled", rawBytes: Int64(bytes.count), rawSha256: CloudSecretsCrypto.hash(bytes))
    let task = Task { try await writer.retainOriginal(alias, bytes: bytes, keyEpoch: 1) }
    await barrier.waitForEntry()
    f.lifetime.invalidate()
    await barrier.release()
    await rejects { try await task.value }
    let name = "keys-" + CloudSecretsCrypto.hash(try CloudWire.canonical(B3Fixture.subject))
    let index = try await f.custody.arrivalIndex(name)
    XCTAssertNil(index)
  }

  func testEmptyMaterialHasARealAuthenticatedChunk() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data())
    let descriptor = try await f.access.material(reference: material.reference)
    let manifest = try await raw(material, fixture: f)
    XCTAssertEqual(manifest.parts.count, 1)
    XCTAssertEqual(manifest.partSha256, [CloudSecretsCrypto.hash(Data())])
    let result = try await f.access.read(descriptor, offset: 0, maximumBytes: 1)
    XCTAssertTrue(result.isEmpty)
  }

  func testAliasRefusesChangedBytesAndPreservesTheFirstRetainedOriginal() async throws {
    let f = try await fixture()
    let bytes = Data([7, 8, 9])
    let alias = BackendArrivalKeys.Sealed(reference: "g8-stable-original", rawBytes: 3, rawSha256: CloudSecretsCrypto.hash(bytes))
    try await f.access.retainOriginal(alias, bytes: bytes, keyEpoch: 1)
    let different = BackendArrivalKeys.Sealed(reference: alias.reference, rawBytes: 3, rawSha256: CloudSecretsCrypto.hash(Data([4, 5, 6])))
    await rejects { try await f.access.retainOriginal(different, bytes: Data([4, 5, 6]), keyEpoch: 1) }
    let descriptor = try await access(f).material(reference: alias.reference)
    XCTAssertEqual(descriptor, alias)
  }

  func testIndexedLargeMaterialReadsOnlyTheSelectedEncryptedBranch() async throws {
    let f = try await fixture()
    let indexed = try await indexedOriginal(f)
    try Data("damaged unrequested leaf".utf8).write(to: f.directory.appendingPathComponent(
      "cloud-secret-conflicts/arrival-" + indexed.unrequestedLeaf + ".sealed"))
    let roots = G8RootReads()
    let reader = access(f, root: { epoch in await roots.add(epoch); return f.root })
    let end = try await reader.read(indexed.material, offset: Int64(CloudWire.maximumPlainChunkBytes) * 128, maximumBytes: 1)
    XCTAssertEqual(end, Data([41]))
    let opened = await roots.values
    XCTAssertEqual(opened, [1, 1, 1, 1]) // manifest, root page, selected leaf, selected chunk
    await rejects { try await reader.read(indexed.material, offset: 0, maximumBytes: 1) }
  }

  func testIndexedRangeRefusesDiscontinuousForeignAndOverflowingPageEvidence() async throws {
    let f = try await fixture()
    let indexed = try await indexedOriginal(f)
    let encoded = try await f.custody.arrivalRead(indexed.root)
    let envelope = try CloudWire.decode(CloudContentEnvelope.self, from: encoded, maximumBytes: CloudWire.maximumBlobBytes)
    let plain = try CloudSecretsCrypto.openContent(envelope, root: f.root, sub: B3Fixture.subject.sub, epoch: 1)
    let root = try CloudWire.decode(G8IndexPage.self, from: plain)
    let cases = [
      G8IndexPage(subject: root.subject, epoch: 1, first: 0, count: 129, depth: 1, parts: [], hashes: [],
        children: [.init(first: 1, count: 128, reference: indexed.unrequestedLeaf), root.children[1]]),
      G8IndexPage(subject: .init(issuer: "https://foreign.test", sub: root.subject.sub), epoch: 1,
        first: 0, count: 129, depth: 1, parts: [], hashes: [], children: root.children),
      G8IndexPage(subject: root.subject, epoch: 2, first: 0, count: 129, depth: 1, parts: [], hashes: [], children: root.children),
      G8IndexPage(subject: root.subject, epoch: 1, first: 0, count: 129, depth: 0, parts: [], hashes: [], children: root.children),
      G8IndexPage(subject: root.subject, epoch: 1, first: 0, count: 129, depth: 1, parts: [], hashes: [],
        children: [.init(first: 0, count: Int64.max, reference: indexed.unrequestedLeaf)])
    ]
    for page in cases {
      let root = try await reference(CloudWire.canonical(page), fixture: f)
      let raw = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1, bytes: indexed.material.rawBytes,
        sha256: indexed.material.rawSha256, parts: [], partIndex: root, partIndexDepth: 1)
      let manifest = try await reference(CloudWire.canonical(raw), fixture: f)
      let material = try await f.access.material(reference: manifest)
      await rejects { try await f.access.read(material, offset: 0, maximumBytes: 1) }
    }
  }

  func testDeclaredAPIScalarUsesTheExactOwnerProperty() async throws {
    let key = "g8 synthetic API value"
    let record = try apiRecord(key)
    let f = try await B3Fixture.make(seed: [record])
    addTeardownBlock { await f.graph.seal(); try f.cleanup() }
    let handle = try await f.access.credentialReference(record: record)
    let value = try await f.access.scalar(reference: handle, field: "key")
    XCTAssertEqual(value, key)
    let stable = try await access(f).credentialReference(record: record)
    XCTAssertEqual(stable, handle)
  }

  func testScalarRejectsMissingGuessedStructuredAndNonStringValues() throws {
    let record = try apiRecord("g8 synthetic API value")
    for selector in ["", "token", "password", "KEY", "payload.key", "/key", "provider", "baseURL"] {
      XCTAssertThrowsError(try BackendArrivalB3SecretAccess.declaredScalar(record, field: selector))
    }
    let values: [NativeRPCValue] = [.object([.init("key", .string("nested"))]), .array([.string("array")]), .number(7), .bool(true), .null, .missing]
    let base = try XCTUnwrap(record.payload.raw.fields)
    for value in values {
      let payload = CloudValue(.object(base.filter { $0.key != "key" } + (value == .missing ? [] : [.init("key", value)])))
      let changed = CloudSecretRecord(sourceId: record.sourceId, recordId: record.recordId, domain: record.domain, payload: payload)
      XCTAssertThrowsError(try BackendArrivalB3SecretAccess.declaredScalar(changed, field: "key"))
    }
  }

  func testServerScalarKeepsPasswordKeyAndPassphraseSeparate() throws {
    let password = try serverRecord(.password("g8 synthetic password"))
    let key = try serverRecord(.key(privateKey: "g8 synthetic key file", passphrase: "g8 synthetic phrase"))
    XCTAssertEqual(try BackendArrivalB3SecretAccess.declaredScalar(password, field: "password"), "g8 synthetic password")
    XCTAssertEqual(try BackendArrivalB3SecretAccess.declaredScalar(key, field: "privateKey"), "g8 synthetic key file")
    XCTAssertEqual(try BackendArrivalB3SecretAccess.declaredScalar(key, field: "passphrase"), "g8 synthetic phrase")
    for (record, selector) in [(password, "privateKey"), (key, "password"), (key, "server"), (key, "token")] {
      XCTAssertThrowsError(try BackendArrivalB3SecretAccess.declaredScalar(record, field: selector))
    }
  }

  func testURLAndUnknownCredentialFormatsNeverBecomeEnvironmentStrings() async throws {
    let f = try await fixture()
    let handle = try await f.access.credentialReference(exactURL: "https://synthetic:fixture@g8.test/repo.git")
    await rejects { try await f.access.scalar(reference: handle, field: "exactURL") }
    let mcp = CloudSecretRecord(sourceId: "mcp-user", recordId: "g8-mcp", domain: CloudSecretsDomain.mcp.rawValue,
      payload: .init(.object([.init("env", .object([.init("key", .string("g8 synthetic value"))]))])))
    XCTAssertThrowsError(try BackendArrivalB3SecretAccess.declaredScalar(mcp, field: "env.key"))
  }

  func testPureServerReferenceReachesTheActivatedSavedKeeper() async throws {
    let f = try await G8ServerFixture.make()
    addTeardownBlock { try await f.close() }
    let selector = BackendArrivalServerCredentialReference(serverId: f.record.recordId, reference: "g8-opaque-server-reference", field: "password")
    try await f.access.bindServerReferences { reference in reference == selector.reference ? selector : nil }
    let value = try await f.access.scalar(reference: selector.reference, field: "password")
    XCTAssertEqual(value, "g8 synthetic server password")
    await rejects { try await f.access.scalar(reference: selector.reference, field: "privateKey") }
    await rejects { try await f.access.scalar(reference: "g8-unknown-reference", field: "password") }
    let count = await f.records.activations
    XCTAssertEqual(count, 1)
  }

  func testServerReferenceRefusesAChangedOwnerMappingDuringRead() async throws {
    let f = try await G8ServerFixture.make()
    addTeardownBlock { try await f.close() }
    let calls = G8RootReads()
    try await f.access.bindServerReferences { reference in
      let count = await calls.addAndCount(1)
      return .init(serverId: count == 1 ? f.record.recordId : "different-owner-record", reference: reference, field: "password")
    }
    await rejects { try await f.access.scalar(reference: "g8-opaque-server-reference", field: "password") }
  }

  func testScalarCannotReadTheSavedKeeperAfterAccountRetirement() async throws {
    let f = try await fixture()
    let record = try apiRecord("g8 synthetic retired value")
    let handle = try await f.access.credentialReference(record: record)
    f.lifetime.invalidate()
    await rejects { try await f.access.scalar(reference: handle, field: "key") }
  }

  func testUnregisteredLooseCaptureRefusesBeforeReadingTheFile() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    let authority = authority(f, binding: nil)
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["absent.key"]))
    await rejects { try await f.access.captureFile(location, paths: paths, authority: authority) }
    await rejects { try await f.access.captureFile(location, paths: paths, authority: authority, sourceId: "unregistered-owner") }
    let kept = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
    XCTAssertFalse(kept.contains("absent.key"))
  }

  func testLooseCaptureAcquiresTheActualRegisteredOwnerAndReleasesIt() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    let file = f.directory.appendingPathComponent("registered.key")
    let bytes = Data("g8 actual scratch owner bytes".utf8)
    try bytes.write(to: file)
    let facts = G8CaptureFacts()
    let attachment = CloudArrivalWriteLifetime()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [file], exclusion: .init(), account: f.lifetime,
      attachment: attachment, check: { try facts.check() })
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-actual-loose-owner", binding: binding)
    let material = try await f.access.captureFile(.init(file: .init(anchor: .home, segments: ["registered.key"])),
      paths: paths, authority: authority, sourceId: "g8-actual-loose-owner")
    XCTAssertGreaterThan(facts.checkCount, 1)
    let actual = try await f.access.read(material, offset: 0, maximumBytes: bytes.count)
    XCTAssertEqual(actual, bytes)
    let reservation = try await authority.reserveArrivalOwner(sourceId: "g8-actual-loose-owner", entry: nil, lifetime: f.lifetime)
    try reservation.withCommit { XCTAssertTrue(attachment.isActive) }
    await reservation.release()
  }

  func testOrdinaryWriterExclusionPreventsLooseCapture() async throws {
    let f = try await fixture()
    let file = f.directory.appendingPathComponent("busy.key")
    try Data([1, 2, 3]).write(to: file)
    let exclusion = BackendArrivalB1FileAuthority.Exclusion()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [file], exclusion: exclusion,
      account: f.lifetime, attachment: CloudArrivalWriteLifetime(), check: {})
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-busy-owner", binding: binding)
    await exclusion.enterOrdinary()
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["busy.key"]))
    await rejects { try await f.access.captureFile(location, paths: paths(f), authority: authority, sourceId: "g8-busy-owner") }
    exclusion.left()
    let material = try await f.access.captureFile(location, paths: paths(f), authority: authority, sourceId: "g8-busy-owner")
    XCTAssertEqual(material.rawBytes, 3)
  }

  func testChangedLocalMarkDuringSealingReleasesTheActualReservation() async throws {
    let f = try await fixture()
    let file = f.directory.appendingPathComponent("marked.key")
    try Data([1, 2, 3]).write(to: file)
    let facts = G8CaptureFacts()
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [file], exclusion: .init(), account: f.lifetime, attachment: CloudArrivalWriteLifetime(),
      check: { try facts.check() })
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-marked-owner", binding: binding)
    let reader = access(f, root: { _ in facts.refuse(); return f.root })
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["marked.key"]))
    await rejects { try await reader.captureFile(location, paths: paths(f), authority: authority, sourceId: "g8-marked-owner") }
    facts.allow()
    let next = try await authority.reserveArrivalOwner(sourceId: "g8-marked-owner", entry: nil, lifetime: f.lifetime)
    await next.release()
    XCTAssertEqual(try Data(contentsOf: file), Data([1, 2, 3]))
  }

  func testAccountAndAttachmentCancellationReachTheFinalCustodyWriter() async throws {
    // Two expanded authority cases. Cancellation happens after async root acquisition starts.
    for account in [true, false] {
      let f = try await fixture()
      let attachment = CloudArrivalWriteLifetime()
      let barrier = B3Barrier()
      let writer = access(f, root: { _ in await barrier.arrive(); return f.root })
      let task = Task {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.lifetime, attachment: attachment)) {
          try await writer.seal(Data("g8 cancellation original".utf8))
        }
      }
      await barrier.waitForEntry()
      if account { f.lifetime.invalidate() } else { attachment.invalidate() }
      await barrier.release()
      await rejects { try await task.value }
      let directory = f.directory.appendingPathComponent("cloud-secret-conflicts")
      let contents: [String]
      if FileManager.default.fileExists(atPath: directory.path) {
        contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      } else { contents = [] }
      XCTAssertFalse(contents.contains { $0.hasSuffix(".sealed") })
    }
  }

  func testPlacementRechecksBothFencesInsideTheRegisteredFileOwner() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: f.directory.path)
    let file = f.directory.appendingPathComponent("placed.key")
    let attachment = CloudArrivalWriteLifetime()
    let facts = G8CaptureFacts()
    let material = try await f.access.seal(Data([21, 22, 23]))
    let record = try BackendArrivalKeys.Record(identity: .init(recordId: UUID().uuidString.lowercased(),
      versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: B3Fixture.device, modifiedAt: 0),
      location: .init(file: .init(anchor: .home, segments: ["placed.key"])), sealed: material, keyEpoch: 1)
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [file], exclusion: .init(), account: f.lifetime,
      attachment: attachment, check: { try facts.check() })
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-placement-owner", binding: binding)
    let outcome = try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.lifetime, attachment: attachment)) {
      try await f.access.commitFile(record, paths: paths, authority: authority)
    }
    XCTAssertEqual(outcome, .applied)
    XCTAssertEqual(try Data(contentsOf: file), Data([21, 22, 23]))
    attachment.invalidate()
    await rejects {
      try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.lifetime, attachment: attachment)) {
        try await f.access.commitFile(record, paths: paths, authority: authority)
      }
    }
    XCTAssertEqual(try Data(contentsOf: file), Data([21, 22, 23]))
  }

  func testFailedCaptureIsNotACompleteZeroInventory() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    let missing = f.directory.appendingPathComponent("missing.key")
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [missing], exclusion: .init(), account: f.lifetime, attachment: CloudArrivalWriteLifetime(), check: {})
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-missing-owner", binding: binding)
    await rejects { try await f.access.captureFile(.init(file: .init(anchor: .home, segments: ["missing.key"])),
      paths: paths, authority: authority, sourceId: "g8-missing-owner") }
    let discovery = try BackendArrivalKeys.Discovery(locations: [.init(file: .init(anchor: .home, segments: ["missing.key"]))], waiting: [], excluded: 0)
    let ports = BackendArrivalKeys.CapturePorts(disposition: { _ in .active }, seal: { location in
      try await f.access.captureFile(location, paths: paths, authority: authority, sourceId: "g8-missing-owner")
    }, identity: { _, _ in throw ArrivalFailure.unavailable })
    let snapshot = await BackendArrivalKeys.capture(discovery, known: [], keyEpoch: 1, ports: ports)
    XCTAssertFalse(snapshot.complete)
    XCTAssertFalse(snapshot.waiting.isEmpty)
    let empty = await BackendArrivalKeys.capture(.init(locations: [], waiting: [], excluded: 0), known: [], keyEpoch: 1, ports: ports)
    XCTAssertTrue(empty.complete)
    XCTAssertTrue(empty.records.isEmpty)
  }

  func testReceivedStageRetainsVerifiedBytesThenAbandonsOnlyItsOwnHandle() async throws {
    let f = try await fixture()
    let stage = try stage(f)
    let original = self.original(Data([3, 4, 5]))
    let own = try await stage.begin(original)
    let otherOriginal = self.original(Data([8, 9]))
    let other = try await stage.begin(otherOriginal)
    try await stage.accept(stageId: own, offset: 0, bytes: Data([3, 4, 5]))
    try await stage.accept(stageId: other, offset: 0, bytes: Data([8, 9]))
    _ = try await stage.finish(stageId: other)
    let imported = BackendArrivalKeys.Sealed(reference: "g8-received-opaque-original", rawBytes: 3, rawSha256: original.rawSha256)
    let receiver = access(f, stage: stage)
    try await receiver.retainOriginal(imported, original: original, stageId: own)
    let descriptor = try await access(f).material(reference: imported.reference)
    XCTAssertEqual(descriptor, imported)
    let actual = try await f.access.read(descriptor, offset: 0, maximumBytes: 3)
    XCTAssertEqual(actual, Data([3, 4, 5]))
    await rejects { try await stage.read(stageId: own, offset: 0, maximumBytes: 1) }
    let surviving = try await stage.read(stageId: other, offset: 0, maximumBytes: 2)
    XCTAssertEqual(surviving, Data([8, 9]))
    await stage.drain()
  }

  func testWrongStageOriginalCannotPublishAnAlias() async throws {
    let f = try await fixture()
    let stage = try stage(f)
    let source = original(Data([3, 4, 5]))
    let handle = try await stage.begin(source)
    try await stage.accept(stageId: handle, offset: 0, bytes: Data([3, 4, 5]))
    let wrong = ArrivalPinnedRangeStage.Original(sourceId: source.sourceId, originalId: UUID().uuidString.lowercased(),
      rawBytes: source.rawBytes, rawSha256: source.rawSha256, storageClass: source.storageClass, keyEpoch: source.keyEpoch)
    let material = BackendArrivalKeys.Sealed(reference: "g8-wrong-stage-original", rawBytes: 3, rawSha256: source.rawSha256)
    await rejects { try await access(f, stage: stage).retainOriginal(material, original: wrong, stageId: handle) }
    await rejects { try await f.access.material(reference: material.reference) }
    await stage.drain()
  }

  func testIncompleteOrBadHashStageCannotBecomeRetainedMaterial() async throws {
    let f = try await fixture()
    let stage = try stage(f)
    for partial in [true, false] {
      let source = original(Data([3, 4, 5]))
      let handle = try await stage.begin(source)
      try await stage.accept(stageId: handle, offset: 0, bytes: partial ? Data([3]) : Data([9, 9, 9]))
      let material = BackendArrivalKeys.Sealed(reference: "g8-unverified-" + UUID().uuidString.lowercased(),
        rawBytes: 3, rawSha256: source.rawSha256)
      await rejects { try await access(f, stage: stage).retainOriginal(material, original: source, stageId: handle) }
      await rejects { try await f.access.material(reference: material.reference) }
    }
    await stage.drain()
  }

  func testUnboundCommonContentFailsInsteadOfConstructingAnotherCache() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([1, 2, 3]))
    let entry = try entry(material)
    await rejects { try await f.access.retain(entry: entry, material: material) }
    await rejects { try await f.access.registerAuthored(entry: entry, material: material) }
    let files = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
    XCTAssertFalse(files.contains("arrival-content"))
    XCTAssertFalse(files.contains("arrival-staging"))
  }

  @MainActor
  func testNativeOffFreeLegacyAndAbsentOwnerPathsRemainInert() async throws {
    for (enabled, entitled, owners) in [(false, true, true), (true, false, true), (false, false, true), (true, true, false)] {
      let fixture = try await ArrivalB10CompositionTests.Fixture(enabled: enabled, entitled: entitled, hasOwners: owners)
      let value = try await NativeArrivalB3Secrets.make(fixture.context)
      XCTAssertNil(value)
      await rejects { try await NativeArrivalB3Secrets.access(fixture.context) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.context.shared.directory.path))
      try await fixture.close()
    }
  }

  func testStoppingOneSubscriptionDoesNotDrainAnotherGraphSubscriber() async throws {
    let f = try await fixture()
    let old = try await f.graph.arrivalSubscription()
    let current = try await f.graph.arrivalSubscription()
    await f.graph.endArrivalSubscription(old.id)
    let signals = B3Signals()
    let consumer = Task { for await value in current.events { await signals.append(value) } }
    await f.graph.sourceChanged("api")
    await f.graph.endArrivalSubscription(old.id)
    await f.graph.endArrivalSubscription(current.id)
    await consumer.value
    let values = await signals.values
    XCTAssertEqual(values, ["api"])
  }

  func testNewMaterialAccessDoesNotExposeManualOrBinTools() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([1, 2, 3]))
    _ = try await f.access.material(reference: material.reference)
    let bound = try await B3SessionFixture.make(f)
    let door = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .local) }, knownFolder: { _, _ in "g8-fixture" },
      session: { _, _ in .object([]) }, runnableProject: { _, _ in "g8-fixture" }, rpc: { _ in throw ArrivalFailure.unavailable },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
    let tools = try await bound.session.tools(access: door)
    XCTAssertFalse(tools.contains { $0.id.lowercased().contains("bin") || $0.id.lowercased().contains("secret") })
    let binReads = await bound.calls.binReads
    XCTAssertEqual(binReads, 0)
    await bound.session.stop()
  }

  func testRevertingLooseBytesAuthorsAChildOfTheCurrentOriginal() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["reverted.key"]))
    let firstMaterial = try await f.access.seal(Data([1, 2]))
    let first = try await f.access.originalFile(location, material: firstMaterial, deviceId: B3Fixture.device, paths: paths)
    let secondMaterial = try await f.access.seal(Data([3, 4]))
    let second = try await f.access.originalFile(location, material: secondMaterial, deviceId: B3Fixture.device, paths: paths)
    let revertedMaterial = try await f.access.seal(Data([1, 2]))
    let reverted = try await f.access.originalFile(location, material: revertedMaterial, deviceId: B3Fixture.device, paths: paths)
    XCTAssertEqual(first.recordId, reverted.recordId)
    XCTAssertNotEqual(first.versionId, reverted.versionId)
    XCTAssertEqual(reverted.parents, [second.versionId])
    let repeated = try await f.access.originalFile(location, material: revertedMaterial, deviceId: B3Fixture.device, paths: paths)
    XCTAssertEqual(repeated, reverted)
  }

  func testLooseOriginalRefusesAForeignDeviceOrForgedMaterialDescriptor() async throws {
    let f = try await fixture()
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["foreign.key"]))
    let material = try await f.access.seal(Data([3, 4]))
    await rejects { try await f.access.originalFile(location, material: material, deviceId: UUID().uuidString.lowercased(), paths: paths(f)) }
    let wrong = BackendArrivalKeys.Sealed(reference: material.reference, rawBytes: 2, rawSha256: String(repeating: "f", count: 64))
    await rejects { try await f.access.originalFile(location, material: wrong, deviceId: B3Fixture.device, paths: paths(f)) }
    let known = try await f.access.known()
    XCTAssertTrue(known.isEmpty)
  }

  func testVerifiedCatalogReceiptCannotBeReusedForDifferentOriginalEntries() async throws {
    let f = try await fixture()
    let firstMaterial = try await f.access.seal(Data([1]))
    let first = try entry(firstMaterial)
    let accepted = try await B3SignedIndex.make(f, entries: [first])
    try await f.access.catalog(accepted, result: nil)
    let different = try entry(firstMaterial)
    let sameGeneration = try await B3SignedIndex.make(f, entries: [different])
    await rejects { try await f.access.catalog(sameGeneration, result: nil) }
    let material = try await f.access.material(reference: firstMaterial.reference)
    XCTAssertEqual(material, firstMaterial)
  }

  func testRetiredGraphFenceRejectsRawCommitWhileAccountStillLives() async throws {
    let f = try await fixture()
    let fence = try await f.graph.arrivalMutationFence()
    fence.invalidate()
    await rejects { try await f.access.seal(Data([1, 2, 3])) }
    XCTAssertTrue(f.lifetime.isActive)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("cloud-secret-conflicts").path))
  }

  func testFinalKeeperCommitRechecksCancellationAfterItsOwnWriterCallback() async throws {
    for account in [true, false] {
      let f = try await fixture()
      let attachment = CloudArrivalWriteLifetime()
      let custody = BackendCloudSecretsConflicts(dataRoot: f.directory, requireWriter: {
        if account { f.lifetime.invalidate() } else { attachment.invalidate() }
      })
      let writer = BackendArrivalB3SecretAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device, graph: f.graph,
        content: f.content, local: f.local, custody: custody, lifetime: f.lifetime,
        check: { try f.lifetime.check() }, root: { _ in f.root })
      await rejects {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.lifetime, attachment: attachment)) {
          try await writer.seal(Data([33, 34, 35]))
        }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.directory.appendingPathComponent("cloud-secret-conflicts").path))
    }
  }

  func testOtherDeclaredCredentialOwnersSelectOnlyTheirStringProperty() throws {
    let task = try BackendCloudSecretsRecords.record("tasks", "g8-connection", .taskConnection,
      BackendCloudSecretsTaskStore.Value(token: "g8 synthetic task token", name: "G8 task"))
    let whatsapp = try BackendCloudSecretsRecords.record(BackendWhatsAppKeysStore.source, "g8-agent", .whatsapp,
      WhatsAppKeyValue(key: "g8 synthetic agent key", name: "G8 agent"))
    let voice = try BackendCloudSecretsRecords.record("voice", "voice", .app,
      BackendCloudSecretsVoiceValue(provider: "openai", endpoint: "https://voice.test", key: "g8 synthetic voice key"))
    for (record, field, expected) in [(task, "token", "g8 synthetic task token"), (whatsapp, "key", "g8 synthetic agent key"),
      (voice, "key", "g8 synthetic voice key")] {
      XCTAssertEqual(try BackendArrivalB3SecretAccess.declaredScalar(record, field: field), expected)
      XCTAssertThrowsError(try BackendArrivalB3SecretAccess.declaredScalar(record, field: "name"))
    }
  }

  func testStageReplayAfterAliasPersistenceKeepsTheDurableAliasAndDrainsTheTransfer() async throws {
    let f = try await fixture()
    let bytes = Data([1, 3, 5])
    let source = original(bytes)
    let material = BackendArrivalKeys.Sealed(reference: "g8-replay-after-persist", rawBytes: 3, rawSha256: source.rawSha256)
    try await f.access.retainOriginal(material, bytes: bytes, keyEpoch: 1)
    let name = "keys-" + CloudSecretsCrypto.hash(try CloudWire.canonical(B3Fixture.subject))
    let before = try await f.custody.arrivalIndex(name)
    let stage = try stage(f)
    let handle = try await stage.begin(source)
    try await stage.accept(stageId: handle, offset: 0, bytes: bytes)
    try await access(f, stage: stage).retainOriginal(material, original: source, stageId: handle)
    let after = try await f.custody.arrivalIndex(name)
    XCTAssertEqual(before, after)
    await rejects { try await stage.read(stageId: handle, offset: 0, maximumBytes: 1) }
    await stage.drain()
  }

  func testRawReferenceAccountingIncludesEncryptedIndexPagesAndChunks() async throws {
    let f = try await fixture()
    let indexed = try await indexedOriginal(f)
    let references = try await f.access.rawReferences(indexed.material)
    XCTAssertTrue(references.contains(indexed.material.reference))
    XCTAssertTrue(references.contains(indexed.root))
    XCTAssertTrue(references.contains(indexed.unrequestedLeaf))
    XCTAssertEqual(references.count, 6) // one manifest, three index pages, two immutable chunks
    let descriptor = try await f.access.material(reference: indexed.material.reference)
    XCTAssertEqual(descriptor, indexed.material)
  }

  func testEmptyReceivedOriginalDoesNotAskTheRangeOwnerForAZeroLengthRead() async throws {
    let f = try await fixture()
    let stage = try stage(f)
    let source = original(Data())
    let handle = try await stage.begin(source)
    let material = BackendArrivalKeys.Sealed(reference: "g8-empty-received", rawBytes: 0, rawSha256: source.rawSha256)
    try await access(f, stage: stage).retainOriginal(material, original: source, stageId: handle)
    let descriptor = try await f.access.material(reference: material.reference)
    XCTAssertEqual(descriptor, material)
    await rejects { try await stage.read(stageId: handle, offset: 0, maximumBytes: 1) }
    await stage.drain()
  }

  func testReplacingTheSourcePathDuringSealingCannotPublishTheUnlinkedDescriptor() async throws {
    let f = try await fixture()
    let file = f.directory.appendingPathComponent("replaced.key")
    try Data([1, 2, 3]).write(to: file)
    let binding = BackendArrivalB1FileAuthority.Binding(roots: [file], exclusion: .init(), account: f.lifetime, attachment: CloudArrivalWriteLifetime(), check: {})
    let authority = authority(f, binding: binding)
    try authority.registerArrivalOwner(sourceId: "g8-path-replacement-owner", binding: binding)
    let reader = access(f, root: { _ in
      try FileManager.default.removeItem(at: file)
      try Data([8, 9, 10]).write(to: file)
      return f.root
    })
    await rejects { try await reader.captureFile(.init(file: .init(anchor: .home, segments: ["replaced.key"])),
      paths: paths(f), authority: authority, sourceId: "g8-path-replacement-owner") }
    XCTAssertEqual(try Data(contentsOf: file), Data([8, 9, 10]))
    let next = try await authority.reserveArrivalOwner(sourceId: "g8-path-replacement-owner", entry: nil, lifetime: f.lifetime)
    await next.release()
  }

  func testStaleAcceptedCatalogDoesNotReauthorTheUnpublishedLocalHead() async throws {
    let f = try await fixture()
    let paths = try paths(f)
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["causal.key"]))
    let firstMaterial = try await f.access.seal(Data([1, 2]))
    let first = try await f.access.originalFile(location, material: firstMaterial, deviceId: B3Fixture.device, paths: paths)
    let record = BackendArrivalKeys.Record(identity: first, location: location, sealed: firstMaterial, keyEpoch: 1)
    let package = BackendArrivalW3Keys.Package(value: .file(record), materials: [.init(sealed: firstMaterial, bytes: Data([1, 2]))])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let catalog = try await B3SignedIndex.make(f, entries: [entry])
    try await f.access.catalog(catalog, result: nil)
    let changed = try await f.access.seal(Data([3, 4]))
    let second = try await f.access.originalFile(location, material: changed, deviceId: B3Fixture.device, paths: paths)
    let repeated = try await f.access.originalFile(location, material: changed, deviceId: B3Fixture.device, paths: paths)
    XCTAssertEqual(repeated, second)
    XCTAssertEqual(second.parents, [first.versionId])
  }

  func testMissingVerifiedCurrentMaterialCannotPublishAnOlderKnownHead() async throws {
    let f = try await fixture()
    let material = try await f.access.seal(Data([1, 2]))
    let location = BackendArrivalKeys.Location(file: try .init(anchor: .home, segments: ["pending.key"]))
    let first = try await f.access.originalFile(location, material: material, deviceId: B3Fixture.device, paths: paths(f))
    let incoming = BackendArrivalKeys.Record(identity: .init(recordId: first.recordId,
      versionId: UUID().uuidString.lowercased(), parents: [first.versionId], originDeviceId: B3Fixture.device, modifiedAt: 1),
      location: location, sealed: material, keyEpoch: 1)
    let package = BackendArrivalW3Keys.Package(value: .file(incoming), materials: [.init(sealed: material, bytes: Data([1, 2]))])
    let entry = try BackendArrivalW3Keys.Session.entry(package, body: CloudWire.canonical(package))
    let index = try await B3SignedIndex.make(f, entries: [entry])
    try await f.access.catalog(index, result: nil)
    await rejects { try await f.access.known() }
    let retained = try await f.access.material(reference: material.reference)
    XCTAssertEqual(retained, material)
  }

  private func apiRecord(_ key: String) throws -> CloudSecretRecord {
    let profile = try CloudWire.decode(BackendAccountProfile.self, from: Data("{\"id\":\"api-key-0123456789abcdef01234567\",\"name\":\"G8 fixture\",\"provider\":\"codex\",\"configDir\":\"/synthetic/g8/account\",\"system\":false,\"color\":\"--accent\",\"createdAt\":1}".utf8))
    let account = try BackendAPIAccountRecord(profile: profile, appName: "G8 fixture", kind: .openai, baseURL: nil, model: nil)
    return try BackendCloudSecretsRecords.record("api", account.accountID, .apiKey, BackendCloudSecretsAPIValue(record: account, key: key))
  }

  private func serverRecord(_ credential: BackendServersCredential) throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("servers", "g8-server", .server, BackendCloudSecretsServerValue(credential: credential))
  }

  private func paths(_ fixture: B3Fixture) throws -> BackendArrivalPaths {
    try .init(anchors: [.init(identity: .init(anchor: .home), localPath: fixture.directory.path)])
  }

  private func authority(_ fixture: B3Fixture, binding: BackendArrivalB1FileAuthority.Binding?) -> BackendArrivalB1FileAuthority {
    .init(locks: .init(directory: fixture.directory.appendingPathComponent("writer-locks")), source: { _ in
      throw ArrivalFailure.unavailable
    }, destination: { _, _ in
      guard let binding else { throw ArrivalFailure.unavailable }; return binding
    }, repository: { _, _ in throw ArrivalFailure.unavailable })
  }

  private func stage(_ fixture: B3Fixture) throws -> ArrivalPinnedRangeStage {
    try .init(directory: fixture.directory.appendingPathComponent("engine-stage"), subject: B3Fixture.subject.sub,
      unlock: G8StageUnlock(root: fixture.root, lifetime: fixture.lifetime), lifetime: fixture.lifetime)
  }

  private func original(_ bytes: Data) -> ArrivalPinnedRangeStage.Original {
    .init(sourceId: "g8-real-source", originalId: UUID().uuidString.lowercased(), rawBytes: Int64(bytes.count),
      rawSha256: CloudSecretsCrypto.hash(bytes), storageClass: .secrets, keyEpoch: 1)
  }

  private func entry(_ material: BackendArrivalKeys.Sealed) throws -> ArrivalEntry {
    .init(kind: "keys", recordId: UUID().uuidString.lowercased(), projectId: nil, rootId: nil,
      versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: B3Fixture.device, modifiedAt: 1,
      storageClass: .secrets, keyEpoch: 1, platforms: [.macos], payloadType: "td-arrival-key-material-1",
      payload: .init(.object([])), rawBytes: try .init(material.rawBytes), rawSha256: material.rawSha256, slices: [])
  }

  private func indexedOriginal(_ fixture: B3Fixture) async throws
    -> (material: BackendArrivalKeys.Sealed, root: String, unrequestedLeaf: String) {
    // A real 1 GiB+ logical original defined by bounded repeated chunks. Only two distinct encrypted
    // chunks are stored; range verification must follow the selected branch, not traverse 129 chunks.
    let chunk = Data(repeating: 17, count: CloudWire.maximumPlainChunkBytes)
    let last = Data([41])
    let firstReference = try await reference(chunk, fixture: fixture)
    let lastReference = try await reference(last, fixture: fixture)
    let first = G8IndexPage(subject: B3Fixture.subject, epoch: 1, first: 0, count: 128, depth: 0,
      parts: Array(repeating: firstReference, count: 128), hashes: Array(repeating: CloudSecretsCrypto.hash(chunk), count: 128), children: [])
    let second = G8IndexPage(subject: B3Fixture.subject, epoch: 1, first: 128, count: 1, depth: 0,
      parts: [lastReference], hashes: [CloudSecretsCrypto.hash(last)], children: [])
    let firstPage = try await reference(CloudWire.canonical(first), fixture: fixture)
    let secondPage = try await reference(CloudWire.canonical(second), fixture: fixture)
    let root = G8IndexPage(subject: B3Fixture.subject, epoch: 1, first: 0, count: 129, depth: 1, parts: [], hashes: [],
      children: [.init(first: 0, count: 128, reference: firstPage), .init(first: 128, count: 1, reference: secondPage)])
    let rootReference = try await reference(CloudWire.canonical(root), fixture: fixture)
    var digest = SHA256()
    for _ in 0..<128 { digest.update(data: chunk) }
    digest.update(data: last)
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    let raw = BackendArrivalB3SecretAccess.Raw(subject: B3Fixture.subject, epoch: 1,
      bytes: Int64(chunk.count) * 128 + 1, sha256: hash, parts: [], partIndex: rootReference, partIndexDepth: 1)
    let manifest = try await reference(CloudWire.canonical(raw), fixture: fixture)
    return (.init(reference: manifest, rawBytes: raw.bytes, rawSha256: hash), rootReference, firstPage)
  }
}

private struct G8IndexPage: Codable {
  struct Child: Codable { let first: Int64; let count: Int64; let reference: String }
  let subject: CloudSubject
  let epoch: Int
  let first: Int64
  let count: Int64
  let depth: Int
  let parts: [String]
  let hashes: [String]
  let children: [Child]
}

private actor G8RootReads {
  private(set) var values: [Int] = []
  func add(_ epoch: Int) { values.append(epoch) }
  func addAndCount(_ epoch: Int) -> Int { values.append(epoch); return values.count }
}

private final class G8CaptureFacts: @unchecked Sendable {
  private let lock = NSLock()
  private var refused = false
  private var checks = 0
  private var ranges: [(Int64, Int)] = []
  func check() throws {
    try lock.withLock { checks += 1; if refused { throw ArrivalReceiveFailure.ownerBusy } }
  }
  func refuse() { lock.withLock { refused = true } }
  func allow() { lock.withLock { refused = false } }
  func range(offset: Int64, count: Int) { lock.withLock { ranges.append((offset, count)) } }
  var largestRange: Int { lock.withLock { ranges.map(\.1).max() ?? 0 } }
  var rangeCount: Int { lock.withLock { ranges.count } }
  var checkCount: Int { lock.withLock { checks } }
}

private struct G8StageUnlock: ArrivalUnlockPort {
  let root: Data
  let lifetime: CloudArrivalWriteLifetime
  func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
    try lifetime.check()
    guard storageClass == .secrets, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
    return root
  }
}

private struct G8ServerFixture: Sendable {
  let directory: URL
  let graph: BackendCloudSecretsGraph
  let records: B3Records
  let access: BackendArrivalB3SecretAccess
  let record: CloudSecretRecord
  static func make() async throws -> Self {
    let directory = Bundle(for: ArrivalG8Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG8-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let local = B3LocalKeys()
    let root = Data(repeating: 11, count: 32)
    let publicKey = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let device = CloudDeviceRegistration(deviceId: B3Fixture.device, label: "G8 fixture", platform: .macos,
      appVersion: "fixture", signPublicJwk: publicKey, wrapPublicJwk: publicKey)
    await local.saveVerified(.init(subject: B3Fixture.subject, deviceId: B3Fixture.device, epoch: 1,
      version: CloudSequence(1), root: root, recoveryPublicKey: publicKey, acknowledged: true))
    let policy = CloudSecretsPolicy(capabilities: { .init(features: ["cloud"], storageEntitled: true, expiresAt: 1_800_000_060_000) },
      now: { 1_800_000_000_000 })
    let content = CloudSecretsContent(subject: B3Fixture.subject, deviceId: B3Fixture.device, local: local, policy: policy)
    let control = BackendCloudSecretsControl(send: { _, _, _, _ in throw ArrivalFailure.unavailable },
      registeredDevice: { _ in throw ArrivalFailure.unavailable })
    let recovery = CloudRecoveryCoordinator(subject: B3Fixture.subject, device: device, keys: B3NoDeviceIO(), local: local,
      control: control, words: await BackendCloudRecoveryMnemonic(), interaction: B3NoInteraction(), policy: policy,
      resetTicket: { throw ArrivalFailure.unavailable })
    let record = try BackendCloudSecretsRecords.record("servers", "g8-server", .server,
      BackendCloudSecretsServerValue(credential: .password("g8 synthetic server password")))
    let records = B3Records(source: "servers", domain: .server, directory: directory.appendingPathComponent("records"), seed: [record])
    let saved = B3Fixture.owner(records, directory: directory)
    let custody = BackendCloudSecretsConflicts(dataRoot: directory, requireWriter: {})
    let graph = try BackendCloudSecretsGraph(recovery: recovery, content: content, policy: policy, local: local,
      deviceId: B3Fixture.device, outbox: B3Outbox(), stores: [saved], retainConflict: { try await custody.retain($0) },
      known: nil, restoreLocalStores: {}, pause: { _ in })
    let lifetime = CloudArrivalWriteLifetime()
    let access = try await graph.arrivalAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device, custody: custody,
      lifetime: lifetime, check: { try lifetime.check() }, root: { epoch in
        guard epoch == 1 else { throw CloudFailure.secretsLocked }; return root
      })
    _ = try await graph.activateArrivalOwners()
    _ = try await saved.arrivalCapture(deviceId: B3Fixture.device, epoch: 1,
      file: .init(anchor: .deck, segments: ["keys", "logical", saved.sourceId]))
    return .init(directory: directory, graph: graph, records: records, access: access, record: record)
  }
  func close() async throws {
    await graph.seal()
    try FileManager.default.removeItem(at: directory)
  }
}
