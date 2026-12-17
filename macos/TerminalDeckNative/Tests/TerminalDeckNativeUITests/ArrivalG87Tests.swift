import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckNativeCore

final class ArrivalG87Tests: XCTestCase, @unchecked Sendable {
  private static let account = "11111111-1111-4111-8111-111111111111"
  private static let author = "22222222-2222-4222-8222-222222222222"
  private static let version = "33333333-3333-4333-8333-333333333333"
  private static let parent = "44444444-4444-4444-8444-444444444444"
  private static let request = "55555555-5555-4555-8555-555555555555"
  private static let root = Data(repeating: 87, count: 32)

  private enum ProbeFailure: Error { case read, emit }

  private actor Sink {
    private(set) var frames: [Data] = []
    func append(_ bytes: Data) { frames.append(bytes) }
    func bytes() -> Data { frames.reduce(into: Data()) { $0.append($1) } }
    func count() -> Int { frames.count }
  }

  private actor Reader {
    let bytes: Data
    let fragment: Int
    private(set) var offset: Int64 = 0
    private(set) var largestRequest = 0
    init(_ bytes: Data, fragment: Int = CloudArrivalBundle.readBufferBytes) {
      self.bytes = bytes
      self.fragment = fragment
    }
    func read(_ offset: Int64, _ maximum: Int) throws -> Data {
      guard offset == self.offset, maximum > 0, maximum <= CloudArrivalBundle.readBufferBytes else {
        throw ArrivalFailure.invalidLayout
      }
      largestRequest = max(largestRequest, maximum)
      let start = Int(offset)
      let end = start + min(maximum, fragment, bytes.count - start)
      self.offset = Int64(end)
      return bytes.subdata(in: start..<end)
    }
    func metrics() -> (Int64, Int) { (offset, largestRequest) }
  }

  private static func entry(_ id: String = "note", kind: String = "memory", project: String? = nil,
    storageClass: CloudStorageClass = .brain, payload: CloudValue = CloudValue(.object([])),
    path: PortablePath? = nil, version: String = ArrivalG87Tests.version, parents: [String] = [],
    slices: [ArrivalSlice] = [], rawBytes: ArrivalCounter = .zero) -> ArrivalEntry {
    .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: version,
      parents: parents, originDeviceId: author, modifiedAt: 87, storageClass: storageClass,
      keyEpoch: 1, platforms: [.macos], path: path, payloadType: "record", payload: payload,
      rawBytes: rawBytes, rawSha256: CloudSecretsCrypto.hash(Data()), slices: slices)
  }

  private static func wire(_ entries: [ArrivalEntry]) throws -> Data {
    var bytes = Data()
    for entry in entries {
      bytes.append(try CloudArrivalWire.encode(entry, maximumBytes: CloudArrivalWire.maximumManifestBytes))
      bytes.append(10)
    }
    return bytes
  }

  private static func encode(_ entries: [ArrivalEntry]) async throws -> Data {
    let sink = Sink()
    try await ArrivalCatalogClassCodec.encode(ordinaryEntries: entries, protectedReferenceEntries: [],
      emit: { await sink.append($0) })
    return await sink.bytes()
  }

  private static func decode(_ bytes: Data, fragment: Int = CloudArrivalBundle.readBufferBytes) async throws
    -> (ordinaryEntries: [ArrivalEntry], protectedReferenceEntries: [ArrivalEntry]) {
    let reader = Reader(bytes, fragment: fragment)
    return try await ArrivalCatalogClassCodec.decode(read: { try await reader.read($0, $1) })
  }

  private func refuses(_ operation: () async throws -> Void, file: StaticString = #filePath,
    line: UInt = #line) async {
    do {
      try await operation()
      XCTFail("Untrusted or incomplete input was accepted", file: file, line: line)
    } catch {
      // These are format/authority refusals; unrelated task cancellation must not satisfy them.
      XCTAssertFalse(error is CancellationError, file: file, line: line)
    }
  }

  func testOrdinaryOriginalFieldsRoundTripExactly() async throws {
    let path = try PortablePath(anchor: .project, projectId: "p", rootId: "r", segments: ["notes", "one.md"])
    let original = Self.entry("original", project: "p", payload: CloudValue(.object([
      .init("text", .string("line one\nline two")), .init("link", .string("project:another"))
    ])), path: path, parents: [Self.parent])
    let decoded = try await Self.decode(Self.encode([original]))
    XCTAssertEqual(decoded.ordinaryEntries, [original])
    XCTAssertTrue(decoded.protectedReferenceEntries.isEmpty)
  }

  func testNullableAndProjectPartitionsStayDisjoint() async throws {
    let entries = [Self.entry("same"), Self.entry("same", project: "p"), Self.entry("same", project: "q")]
    let decoded = try await Self.decode(Self.encode(entries))
    XCTAssertEqual(decoded.ordinaryEntries, entries)
    XCTAssertEqual(Set(decoded.ordinaryEntries.map(\.projectId)), Set([nil, "p", "q"]))
  }

  func testOriginalParentsAndDistinctVersionsSurvive() async throws {
    let entries = [Self.entry(version: Self.version), Self.entry(version: Self.parent, parents: [Self.version])]
    let decoded = try await Self.decode(Self.encode(entries))
    XCTAssertEqual(decoded.ordinaryEntries, entries)
  }

  func testOrdinarySliceReferencesStayByteIdentical() async throws {
    let entry = Self.entry(slices: [.init(bundleId: Self.request, partNumber: 1, offset: .zero,
      length: try .init(87), sha256: String(repeating: "a", count: 64))], rawBytes: try .init(87))
    let encoded = try await Self.encode([entry])
    XCTAssertEqual(encoded, try Self.wire([entry]))
    let decoded = try await Self.decode(encoded)
    XCTAssertEqual(decoded.ordinaryEntries, [entry])
  }

  func testScratchFileTransportReopensCanonicalOutput() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g87-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { do { try FileManager.default.removeItem(at: directory) } catch { XCTFail("Scratch cleanup failed") } }
    let path = directory.appendingPathComponent("catalog.ndjson")
    let bytes = try await Self.encode([Self.entry()])
    try bytes.write(to: path, options: .atomic)
    let handle = try FileHandle(forReadingFrom: path)
    defer { do { try handle.close() } catch { XCTFail("Scratch close failed") } }
    let reopened = try handle.readToEnd() ?? Data()
    let decoded = try await Self.decode(reopened, fragment: 7)
    XCTAssertEqual(decoded.ordinaryEntries, [Self.entry()])
  }

  func testProtectedInlineValueAndPathEmitNoOrdinaryPrefix() async throws {
    let sink = Sink()
    let path = try PortablePath(anchor: .project, projectId: "p", rootId: "r", segments: ["private-key"])
    let protected = Self.entry("protected", project: "p", storageClass: .secrets,
      payload: CloudValue(.string("synthetic-private-value")), path: path)
    do {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry()], protectedReferenceEntries: [protected],
        emit: { await sink.append($0) })
      XCTFail("No protected-original reference format was supplied")
    } catch {
      XCTAssertEqual(error as? ArrivalCatalogClassCodec.Failure, .protectedReferenceFormatUnavailable)
    }
    let count = await sink.count()
    XCTAssertEqual(count, 0)
  }

  func testSecretsCannotBeSmuggledThroughOrdinaryBranch() async throws {
    let sink = Sink()
    do {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry(), Self.entry("secret", storageClass: .secrets)],
        protectedReferenceEntries: [], emit: { await sink.append($0) })
      XCTFail("Secret metadata entered the ordinary stream")
    } catch {
      XCTAssertEqual(error as? ArrivalCatalogClassCodec.Failure, .protectedReferenceFormatUnavailable)
    }
    let count = await sink.count()
    XCTAssertEqual(count, 0)
  }

  func testEmptyPayloadIsNotInventedProtectedOriginalReference() async throws {
    // Even UUIDs/slices/null cannot supply the absent original-to-member/partition contract.
    let candidate = Self.entry(Self.version, storageClass: .secrets, payload: CloudValue(.null),
      slices: [.init(bundleId: Self.request, partNumber: 1, offset: .zero, length: try .init(1),
        sha256: String(repeating: "b", count: 64))], rawBytes: try .init(1))
    await refuses {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [], protectedReferenceEntries: [candidate],
        emit: { _ in XCTFail("Unspecified reference was emitted") })
    }
  }

  func testDecoderDoesNotReturnOrdinaryPrefixAfterProtectedLine() async throws {
    let bytes = try Self.wire([Self.entry(), Self.entry("protected", storageClass: .secrets)])
    do {
      _ = try await Self.decode(bytes, fragment: 17)
      XCTFail("Mixed stream was silently shortened")
    } catch {
      XCTAssertEqual(error as? ArrivalCatalogClassCodec.Failure, .protectedReferenceFormatUnavailable)
    }
  }

  func testInvalidLateOrdinaryLineEmitsNothing() async throws {
    let sink = Sink()
    await refuses {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry("a"), Self.entry("bad", kind: "bad/kind")],
        protectedReferenceEntries: [], emit: { await sink.append($0) })
    }
    let count = await sink.count()
    XCTAssertEqual(count, 0)
  }

  func testDuplicateBranchRowsAreRejectedOnEncodeAndDecode() async throws {
    let duplicate = [Self.entry(), Self.entry()]
    await refuses { _ = try await Self.encode(duplicate) }
    await refuses { _ = try await Self.decode(Self.wire(duplicate)) }
  }

  func testDescendingBranchAndProjectContinuationIsRejected() async throws {
    let cases = [
      [Self.entry(kind: "tasks"), Self.entry(kind: "memory")],
      [Self.entry(project: "q"), Self.entry(project: "p")],
      [Self.entry("z"), Self.entry("a")],
      [Self.entry(version: Self.parent), Self.entry(version: Self.version)]
    ]
    for entries in cases {
      await refuses { _ = try await Self.encode(entries) }
      await refuses { _ = try await Self.decode(Self.wire(entries)) }
    }
  }

  func testCanonicalOrderingUsesUTF16ForNonASCIIIdentifiers() async throws {
    let entries = [Self.entry("\u{10000}"), Self.entry("\u{e000}")]
    let decoded = try await Self.decode(Self.encode(entries), fragment: 1)
    XCTAssertEqual(decoded.ordinaryEntries, entries)
  }

  func testEveryByteMayContinueInNextRead() async throws {
    let original = Self.entry(payload: CloudValue(.string("é🙂\n\\\"")))
    let decoded = try await Self.decode(Self.encode([original]), fragment: 1)
    XCTAssertEqual(decoded.ordinaryEntries, [original])
  }

  func testThousandsOfEntriesHaveBoundedReadRequests() async throws {
    let entries = (0..<4_096).map { Self.entry(String(format: "record-%06d", $0)) }
    let reader = Reader(try await Self.encode(entries), fragment: 2_003)
    let decoded = try await ArrivalCatalogClassCodec.decode(read: { try await reader.read($0, $1) })
    XCTAssertEqual(decoded.ordinaryEntries, entries)
    let metrics = await reader.metrics()
    XCTAssertGreaterThan(metrics.0, Int64(CloudArrivalWire.maximumManifestBytes))
    XCTAssertEqual(metrics.1, CloudArrivalBundle.readBufferBytes)
  }

  func testExactExistingManifestLineBoundRoundTripsAcrossReads() async throws {
    let overhead = try CloudArrivalWire.encode(Self.entry(payload: CloudValue(.string("")))).count
    let original = Self.entry(payload: CloudValue(.string(String(repeating: "x",
      count: CloudArrivalWire.maximumManifestBytes - overhead))))
    let bytes = try await Self.encode([original])
    XCTAssertEqual(bytes.count, CloudArrivalWire.maximumManifestBytes + 1)
    let decoded = try await Self.decode(bytes, fragment: 31_337)
    XCTAssertEqual(decoded.ordinaryEntries, [original])
  }

  func testOverlongLineFailsWithoutTrimmingOrEmitting() async throws {
    let original = Self.entry(payload: CloudValue(.string(String(repeating: "x", count: CloudArrivalWire.maximumManifestBytes))))
    let sink = Sink()
    await refuses {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry("a"), original],
        protectedReferenceEntries: [], emit: { await sink.append($0) })
    }
    let count = await sink.count()
    XCTAssertEqual(count, 0)
    await refuses { _ = try await Self.decode(Data(repeating: 120, count: CloudArrivalWire.maximumManifestBytes + 1)) }
  }

  func testOversizedNestedPayloadCannotEnterCanonicalSerialization() async throws {
    let large = String(repeating: "x", count: CloudArrivalWire.maximumManifestBytes + 1)
    let payloads = [CloudValue(.object([.init("value", .string(large))])),
      CloudValue(.array([.string(large)]))]
    for payload in payloads {
      let sink = Sink()
      await refuses {
        try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry(payload: payload)],
          protectedReferenceEntries: [], emit: { await sink.append($0) })
      }
      let count = await sink.count()
      XCTAssertEqual(count, 0)
    }
  }

  func testExcessiveNestingRefusesBeforeCanonicalRecursion() async {
    var raw: NativeRPCValue = .null
    for _ in 0..<65 { raw = .array([raw]) }
    let payload = CloudValue(raw)
    await refuses { _ = try await Self.encode([Self.entry(payload: payload)]) }
  }

  func testProviderCannotIgnoreMaximumReadSize() async {
    await refuses {
      _ = try await ArrivalCatalogClassCodec.decode(read: { _, maximum in Data(repeating: 120, count: maximum + 1) })
    }
  }

  func testPartialAndMissingNewlineContinuationsAreRejected() async throws {
    let bytes = try await Self.encode([Self.entry()])
    // Four distinct crash boundaries, including a complete JSON object without its terminator.
    for count in [1, bytes.count / 2, bytes.count - 2, bytes.count - 1] {
      await refuses { _ = try await Self.decode(Data(bytes.prefix(count)), fragment: 3) }
    }
  }

  func testInvalidJSONDuplicateKeysAndUnsupportedFramesAreRejected() async throws {
    let canonical = String(decoding: try Self.wire([Self.entry()]), as: UTF8.self)
    let malformed = [
      "\n", "[]\n", "{\"v\":2}\n", "{\"continuation\":\"other-branch\"}\n",
      " " + canonical,
      canonical.replacingOccurrences(of: "\"kind\":\"memory\"", with: "\"kind\":\"memory\",\"kind\":\"tasks\""),
      canonical.replacingOccurrences(of: "\"kind\":\"memory\"", with: "\"kind\":\"memory\",\"k\\u0069nd\":\"tasks\""),
      canonical.replacingOccurrences(of: "\"keyEpoch\":1", with: "\"unknown\":0,\"keyEpoch\":1")
    ]
    for value in malformed { await refuses { _ = try await Self.decode(Data(value.utf8), fragment: 11) } }
  }

  func testInvalidUTF8AndTrailingGarbageNeverReturnPrefix() async throws {
    let bytes = try await Self.encode([Self.entry()])
    for suffix in [Data([0xff, 10]), Data("garbage\n".utf8), Data([10])] {
      await refuses { _ = try await Self.decode(bytes + suffix) }
    }
  }

  func testReadFailurePropagatesWithoutEmptySuccess() async {
    do {
      _ = try await ArrivalCatalogClassCodec.decode(read: { _, _ in throw ProbeFailure.read })
      XCTFail("Failed source was treated as zero inventory")
    } catch { XCTAssertTrue(error is ProbeFailure) }
  }

  func testSinkFailureStopsFurtherEmission() async throws {
    let sink = Sink()
    do {
      try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry("a"), Self.entry("b")],
        protectedReferenceEntries: [], emit: { bytes in
          await sink.append(bytes)
          throw ProbeFailure.emit
        })
      XCTFail("Failed output was reported successful")
    } catch { XCTAssertTrue(error is ProbeFailure) }
    let count = await sink.count()
    XCTAssertEqual(count, 1)
  }

  func testCancellationInsideFinalEmitCannotReportSuccess() async throws {
    let task = Task {
      do {
        try await ArrivalCatalogClassCodec.encode(ordinaryEntries: [Self.entry()], protectedReferenceEntries: [],
          emit: { _ in withUnsafeCurrentTask { $0?.cancel() } })
        return false
      } catch { return error is CancellationError }
    }
    let cancelled = await task.value
    XCTAssertTrue(cancelled)
  }

  func testCancellationInsideEOFReadCannotReturnEmptyInventory() async throws {
    let task = Task {
      do {
        _ = try await ArrivalCatalogClassCodec.decode(read: { _, _ in
          withUnsafeCurrentTask { $0?.cancel() }
          return Data()
        })
        return false
      } catch { return error is CancellationError }
    }
    let cancelled = await task.value
    XCTAssertTrue(cancelled)
  }

  func testEmptyCodecOutputIsOnlyUntrustedArrays() async throws {
    let decoded = try await Self.decode(Self.encode([]))
    XCTAssertTrue(decoded.ordinaryEntries.isEmpty)
    XCTAssertTrue(decoded.protectedReferenceEntries.isEmpty)
    // Completeness lives in the signed answer; the same arrays cannot distinguish these cuts.
    let zero = try CloudArrivalAccountCatalog.inventory([], expectedKinds: ["memory", "tasks"], complete: true)
    let failed = ArrivalInventory(complete: false, items: zero.items, bytes: zero.bytes, root: zero.root,
      kinds: zero.kinds, leaves: zero.leaves)
    XCTAssertNotEqual(zero, failed)
    XCTAssertEqual(zero.leaves?.count, 2)
  }

  private actor Parts: ArrivalReceivePartPort {
    let author: CloudPublicJWK
    private var bundle: ArrivalSealedBundle?
    private var reads = 0
    init(_ author: CloudPublicJWK) { self.author = author }
    func install(_ bundle: ArrivalSealedBundle) { self.bundle = bundle }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      guard let bundle, bundle.descriptor.bundleId == bundleId else { throw ArrivalFailure.unavailable }
      reads += 1
      return try .init(requestId: ArrivalG87Tests.request, descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      guard let bundle, bundle.descriptor == descriptor, partNumber == 1 else { throw ArrivalFailure.unavailable }
      return bundle.ciphertext
    }
    func readCount() -> Int { reads }
  }

  private struct Trust: ArrivalReceiveTrustPort {
    func authorKey(deviceId: String) async throws -> CloudPublicJWK { throw ArrivalFailure.unavailable }
  }

  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalG87Tests.root
    }
  }

  private actor Placement: ArrivalPlacementPort {
    private var calls = 0
    func stage(entry: ArrivalEntry) async throws {
      calls += 1
      throw ArrivalFailure.unavailable
    }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      calls += 1
      throw ArrivalFailure.unavailable
    }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      calls += 1
      throw ArrivalFailure.unavailable
    }
    func abandon(entry: ArrivalEntry) async throws {
      calls += 1
      throw ArrivalFailure.unavailable
    }
    func callCount() -> Int { calls }
  }

  private struct SignedFixture {
    let answer: ArrivalIndexAnswer
    let receiver: CloudArrivalReceiver
    let parts: Parts
    let placement: Placement
  }

  private static func signedFixture(entries: [ArrivalEntry], expected: [ArrivalEntry]? = nil,
    complete: Bool = true, subject: String = ArrivalG87Tests.account, signedSubject: String = ArrivalG87Tests.account,
    signingKey: P256.Signing.PrivateKey = .init(), publicKey: CloudPublicJWK? = nil) async throws -> SignedFixture {
    let key = try publicKey ?? CloudSecretsCrypto.publicJWK(signingKey.publicKey.x963Representation)
    let parts = Parts(try CloudSecretsCrypto.publicJWK(signingKey.publicKey.x963Representation))
    let placement = Placement()
    let inventory = try CloudArrivalAccountCatalog.inventory(expected ?? entries,
      expectedKinds: ["memory", "tasks"], complete: complete)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero],
      scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
    let plaintext = try CloudArrivalWire.encode(header) + Data([10]) + (try await encode(entries))
    let reader = Reader(plaintext)
    let sink = Sink()
    let sign: CloudSyncSigner = { CloudSecretsCrypto.encode(try signingKey.signature(for: $0).rawRepresentation) }
    let descriptor = try await CloudArrivalBundle(context: .init(subject: signedSubject, projectId: nil,
      kind: "catalog", storageClass: .brain, keyEpoch: 1, createdBy: author, createdAt: 87,
      format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: root, signer: sign,
        read: { try await reader.read($0, $1) }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emit: { _, bytes in await sink.append(bytes) })
    await parts.install(.init(descriptor: descriptor, ciphertext: await sink.bytes()))
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let request = ArrivalPublishIndexRequest(requestId: Self.request, scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory,
      signature: "", members: [])
    let signature = try await sign(CloudArrivalWire.indexSignatureMessage(subject: signedSubject, request: request))
    let answer = ArrivalIndexAnswer(requestId: Self.request, generation: try .init(1), descriptorHash: hash,
      indexBundleIds: [descriptor.bundleId], inventory: inventory, createdBy: author, signature: signature,
      members: [], publisherSignPublicJwk: key, committedAt: 87)
    return .init(answer: answer, receiver: .init(subject: subject, parts: parts, trust: Trust(),
      unlock: Unlock(), placement: placement), parts: parts, placement: placement)
  }

  func testOnlyActualReceiverAuthenticationIssuesVerifiedOrdinaryIndex() async throws {
    let entries = [Self.entry(), Self.entry("project-note", project: "p")]
    let fixture = try await Self.signedFixture(entries: entries)
    let index = try await fixture.receiver.readAccountCatalog(fixture.answer)
    XCTAssertTrue(index.isForAccount(Self.account))
    XCTAssertEqual(index.entries, entries)
    XCTAssertEqual(index.publication, fixture.answer)
    XCTAssertTrue(index.scanComplete)
    let calls = await fixture.placement.callCount()
    XCTAssertEqual(calls, 0)
  }

  func testTrueZeroAndFailedScanRemainDifferentAfterReceiverAuthentication() async throws {
    for complete in [true, false] {
      let fixture = try await Self.signedFixture(entries: [], complete: complete)
      let index = try await fixture.receiver.readAccountCatalog(fixture.answer)
      XCTAssertEqual(index.scanComplete, complete)
      XCTAssertEqual(index.inventory.complete, complete)
      XCTAssertEqual(index.inventory.leaves?.count, 2)
    }
  }

  func testCompleteLineTruncationCannotMatchSignedInventory() async throws {
    let entries = [Self.entry("a"), Self.entry("b")]
    // Transport syntax alone accepts the prefix; only the signed owner's denominator detects loss.
    let decoded = try await Self.decode(Self.encode([entries[0]]))
    XCTAssertEqual(decoded.ordinaryEntries, [entries[0]])
    let fixture = try await Self.signedFixture(entries: decoded.ordinaryEntries, expected: entries)
    do {
      _ = try await fixture.receiver.readAccountCatalog(fixture.answer)
      XCTFail("Missing original satisfied the signed inventory")
    } catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .invalidIndex) }
    let calls = await fixture.placement.callCount()
    XCTAssertEqual(calls, 0)
  }

  func testDifferentOriginalCannotSatisfySignedRootWithSameCounts() async throws {
    let original = Self.entry("original", version: Self.version)
    let replacement = Self.entry("original", version: Self.parent, parents: [Self.version])
    let fixture = try await Self.signedFixture(entries: [replacement], expected: [original])
    do {
      _ = try await fixture.receiver.readAccountCatalog(fixture.answer)
      XCTFail("Different original satisfied the signed root")
    } catch { XCTAssertEqual(error as? ArrivalReceiveFailure, .invalidIndex) }
    let calls = await fixture.placement.callCount()
    XCTAssertEqual(calls, 0)
  }

  func testWrongAccountAndWrongPublisherKeyRefuseBeforeDescriptorAccess() async throws {
    let foreign = "66666666-6666-4666-8666-666666666666"
    let wrongKey = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let fixtures = [try await Self.signedFixture(entries: [Self.entry()], subject: foreign),
      try await Self.signedFixture(entries: [Self.entry()], publicKey: wrongKey)]
    for fixture in fixtures {
      do {
        _ = try await fixture.receiver.readAccountCatalog(fixture.answer)
        XCTFail("Wrong account or publisher key authenticated")
      } catch { XCTAssertEqual(error as? CloudFailure, .checksumMismatch) }
      let reads = await fixture.parts.readCount()
      let writes = await fixture.placement.callCount()
      XCTAssertEqual(reads, 0)
      XCTAssertEqual(writes, 0)
    }
  }
}
