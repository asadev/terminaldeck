import XCTest
import CryptoKit
@testable import TerminalDeckNativeCore

final class ArrivalWireTests: XCTestCase, @unchecked Sendable {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let version = "44444444-4444-4444-8444-444444444444"
  private static let bundle = "11111111-1111-4111-8111-111111111111"
  private static let hash = String(repeating: "a", count: 64)
  private static let root = Data(repeating: 7, count: 32)

  // Canonical descriptor fixture for checking wire compatibility.
  private static let serviceDescriptor = #"{"bundleId":"11111111-1111-4111-8111-111111111111","cipherBytes":"128","class":"brain","createdAt":1,"createdBy":"22222222-2222-4222-8222-222222222222","format":"td-bundle-2","keyEpoch":1,"kind":"memory","manifestSha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","parts":[{"bytes":"128","n":1,"nonce":"AAAAAAAAAAAAAAAA","plainBytes":"112","sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"plainBytes":"112","projectId":null,"signature":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA","v":2}"#

  func testCanonicalServiceFixtureMatchesDescriptorPartsAndSignedMessage() throws {
    let descriptor = try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(Self.serviceDescriptor.utf8))
    XCTAssertEqual(String(decoding: try CloudArrivalWire.encode(descriptor), as: UTF8.self), Self.serviceDescriptor)
    XCTAssertEqual(try CloudArrivalWire.descriptorHash(descriptor), "ac67b2de20664bc418045e25fe332dad7f2a07f8bf29c042920788220f765f63")
    XCTAssertEqual(try CloudArrivalWire.partsRoot(descriptor), "46496d74250615d0ae5fb9a43023d9ee554f8ca22f7f4c0cd9ff1e22f01bde0c")
    let unsigned = Self.serviceDescriptor.replacingOccurrences(of: #","signature":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA""#, with: "")
    let expected = "TD-ARRIVAL-BUNDLE-2\n{\"descriptor\":" + unsigned + ",\"sub\":\"" + Self.subject + "\"}"
    XCTAssertEqual(String(decoding: try CloudArrivalWire.bundleSignatureMessage(subject: Self.subject, descriptor: descriptor), as: UTF8.self), expected)
  }

  func testLegacyRecordKeysSurviveEntryAndManifestRoundTrips() async throws {
    let id = "project-setting:fixture-project/appearance.terminalFontSize"
    let original = try entry(recordId: id)
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(original)), original)
    XCTAssertThrowsError(try CloudArrivalWire.stableId(id), "Route and scope ids remain constrained")
    XCTAssertThrowsError(try CloudArrivalWire.recordId("invalid\0record"))
    let bytes = Data("synthetic project setting".utf8)
    let key = P256.Signing.PrivateKey()
    let manifest = ArrivalManifestSlice(entryId: id, versionId: Self.version, fileOffset: .zero,
      partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
    let sealed = try await CloudArrivalBundle(context: context()).seal(manifest: [manifest], rootKey: Self.root,
      signer: signer(key), read: reader(bytes))
    let opened = try CloudArrivalBundle.open(sealed.ciphertext, descriptor: sealed.descriptor, subject: Self.subject,
      rootKey: Self.root, authorKey: CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation))
    XCTAssertEqual(opened.manifest, [manifest])
    XCTAssertEqual(opened.payload, bytes)
  }

  func testDecimalCountersAreExactAndRejectUnsafeSpellings() throws {
    let largest = try ArrivalCounter(decimal: "9223372036854775807")
    XCTAssertEqual(largest.value, Int64.max)
    XCTAssertEqual(String(decoding: try CloudArrivalWire.encode(largest), as: UTF8.self), "\"9223372036854775807\"")
    for text in ["", "-1", "+1", "01", "1.0", "1e3", "9223372036854775808", "１２"] {
      XCTAssertThrowsError(try ArrivalCounter(decimal: text))
    }
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalCounter.self, from: Data("9007199254740992".utf8)))
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(Self.serviceDescriptor.replacingOccurrences(of: "\"cipherBytes\":\"128\"", with: "\"cipherBytes\":128").utf8)))
  }

  func testUnicodeMatchesServiceUTF16OrderingWithoutNormalization() throws {
    let value = CloudValue(.object([.init("\u{e000}", .string("private")), .init("😀", .string("astral")),
      .init("é", .string("été")), .init("a", .string("e\u{301}"))]))
    // Astral keys sort before U+E000, and combining spelling is preserved.
    let expected = "{\"a\":\"e\u{301}\",\"é\":\"été\",\"😀\":\"astral\",\"\u{e000}\":\"private\"}"
    XCTAssertEqual(try CloudArrivalWire.encode(value), Data(expected.utf8))
    XCTAssertEqual(try CloudArrivalWire.decode(CloudValue.self, from: CloudArrivalWire.encode(value)), value)
  }

  func testDuplicateKeysDepthAndControlBoundsAreRefused() throws {
    XCTAssertThrowsError(try CloudArrivalWire.decode(CloudValue.self, from: Data(#"{"x":1,"\u0078":2}"#.utf8)))
    let deep = String(repeating: "[", count: 129) + "0" + String(repeating: "]", count: 129)
    XCTAssertThrowsError(try CloudArrivalWire.decode(CloudValue.self, from: Data(deep.utf8)))
    XCTAssertThrowsError(try CloudArrivalWire.decode(CloudValue.self, from: Data(repeating: 32, count: CloudArrivalWire.maximumControlBytes + 1)))
    let extra = Self.serviceDescriptor.dropLast() + ",\"discardMe\":true}"
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(extra.utf8)))
  }

  func testUnknownFormatIsPreservedIncludingUnknownFields() throws {
    let data = Data(#"{"v":2,"format":"td-future-9","opaque":{"count":"9223372036854775807","unicode":"😀"},"parts":[]}"#.utf8)
    guard case .unknown(let value) = try CloudArrivalWire.decodeDescriptor(from: data) else { return XCTFail("Future object was interpreted") }
    XCTAssertEqual(value, try CloudArrivalWire.decode(CloudValue.self, from: data))
    XCTAssertEqual(value.raw["format"].string, "td-future-9")
    XCTAssertEqual(value.raw["opaque"]["unicode"].string, "😀")
  }

  func testEntryConsumesPortablePathAndOpaquePayload() throws {
    let entry = try entry(recordId: "synthetic-note", path: PortablePath(anchor: .project, projectId: "p", rootId: "r", segments: ["a space", "été.md"]))
    let data = try CloudArrivalWire.encode(entry)
    let decoded = try CloudArrivalWire.decode(ArrivalEntry.self, from: data)
    XCTAssertEqual(decoded, entry)
    XCTAssertEqual(decoded.path?.template, "${TD_PROJECT:p:r}/a space/été.md")
    XCTAssertEqual(decoded.payload.raw["futureField"].string, "kept")
    XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("\"rootId\":null"))
  }

  func testSmallFilesShareOneAuthenticatedManifest() async throws {
    let signing = P256.Signing.PrivateKey()
    let key = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let a = Data("été\n".utf8), b = Data("second".utf8), payload = a + b
    let slices = [
      ArrivalManifestSlice(entryId: "a", versionId: Self.version, fileOffset: .zero, partOffset: .zero, length: try .init(Int64(a.count)), sha256: CloudSecretsCrypto.hash(a)),
      ArrivalManifestSlice(entryId: "b", versionId: Self.version, fileOffset: .zero, partOffset: try .init(Int64(a.count)), length: try .init(Int64(b.count)), sha256: CloudSecretsCrypto.hash(b))
    ]
    let codec = CloudArrivalBundle(context: context())
    let sealed = try await codec.seal(manifest: slices, rootKey: Self.root, signer: signer(signing), read: reader(payload))
    let opened = try CloudArrivalBundle.open(sealed.ciphertext, descriptor: sealed.descriptor, subject: Self.subject, rootKey: Self.root, authorKey: key)
    XCTAssertEqual(opened.manifest, slices)
    XCTAssertEqual(opened.payload, payload)
    XCTAssertEqual(sealed.descriptor.parts[0].bytes.value, Int64(sealed.ciphertext.count))
    do {
      _ = try await codec.seal(manifest: slices, rootKey: Self.root, signer: signer(signing), read: reader(payload))
      XCTFail("A bundle id must not be sealed twice")
    } catch { XCTAssertEqual(error as? CloudFailure, .idReused) }
  }

  func testTamperedCiphertextFailsDigestBeforePlaintext() async throws {
    let fixture = try await sealedFixture()
    var bytes = fixture.sealed.ciphertext
    bytes[bytes.startIndex] ^= 1
    XCTAssertThrowsError(try CloudArrivalBundle.open(bytes, descriptor: fixture.sealed.descriptor,
      subject: Self.subject, rootKey: Self.root, authorKey: fixture.publicKey))
  }

  func testTamperedTagFailsEvenWithResignedMatchingCipherDigest() async throws {
    let fixture = try await sealedFixture()
    var bytes = fixture.sealed.ciphertext
    bytes[bytes.index(before: bytes.endIndex)] ^= 1
    let old = fixture.sealed.descriptor.parts[0]
    let part = ArrivalPart(n: 1, bytes: old.bytes, sha256: CloudSecretsCrypto.hash(bytes), nonce: old.nonce, plainBytes: old.plainBytes)
    let descriptor = try resign(fixture.sealed.descriptor, parts: [part], signing: fixture.signing)
    XCTAssertThrowsError(try CloudArrivalBundle.open(bytes, descriptor: descriptor,
      subject: Self.subject, rootKey: Self.root, authorKey: fixture.publicKey)) { error in
      XCTAssertEqual(error as? ArrivalFailure, .checksumMismatch)
    }
  }

  func testLengthWrongRootAndSignatureAccountBindingFail() async throws {
    let fixture = try await sealedFixture()
    let d = fixture.sealed.descriptor
    XCTAssertThrowsError(try CloudArrivalBundle.open(Data(fixture.sealed.ciphertext.dropLast()), descriptor: d,
      subject: Self.subject, rootKey: Self.root, authorKey: fixture.publicKey))
    XCTAssertThrowsError(try CloudArrivalBundle.open(fixture.sealed.ciphertext, descriptor: d,
      subject: Self.subject, rootKey: Data(repeating: 8, count: 32), authorKey: fixture.publicKey))
    XCTAssertThrowsError(try CloudArrivalBundle.open(fixture.sealed.ciphertext, descriptor: d,
      subject: "55555555-5555-4555-8555-555555555555", rootKey: Self.root, authorKey: fixture.publicKey))
    let changed = try resign(d, parts: d.parts, signing: fixture.signing, kind: "different-kind")
    XCTAssertThrowsError(try CloudArrivalBundle.open(fixture.sealed.ciphertext, descriptor: changed,
      subject: Self.subject, rootKey: Self.root, authorKey: fixture.publicKey))
  }

  func testManifestLayoutTruncatedReaderAndOversizedReaderFail() async throws {
    let signing = P256.Signing.PrivateKey()
    let slice = ArrivalManifestSlice(entryId: "a", versionId: Self.version, fileOffset: .zero,
      partOffset: .zero, length: try .init(4), sha256: CloudSecretsCrypto.hash(Data(repeating: 0, count: 4)))
    for mode in 0...2 {
      do {
        let selected = mode == 2 ? ArrivalManifestSlice(entryId: "a", versionId: Self.version, fileOffset: .zero,
          partOffset: try .init(1), length: slice.length, sha256: slice.sha256) : slice
        _ = try await CloudArrivalBundle(context: context()).seal(manifest: [selected], rootKey: Self.root,
          signer: signer(signing), read: { _, maximum in mode == 0 ? Data() : Data(repeating: 0, count: maximum + 1) })
        XCTFail("Bad source/layout accepted")
      } catch { XCTAssertEqual(error as? ArrivalFailure, .invalidLayout) }
    }
  }

  func testLogicalFileOver104MBIsSlicedWithBoundedBuffersAndReconstructedHash() async throws {
    let length: Int64 = 105 * 1024 * 1024 + 7
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let evidence = LargeFileEvidence(publicKey: publicKey, root: Self.root, subject: Self.subject)
    try await CloudArrivalBundle.sealFile(entryId: "large-synthetic-file", versionId: Self.version,
      length: ArrivalCounter(length), context: { self.context() }, rootKey: Self.root, signer: signer(signing),
      read: { offset, maximum in
        await evidence.read(offset: offset, maximum: maximum, length: length)
      }, emit: { bundle, slice in try await evidence.accept(bundle, slice: slice) })
    let result = await evidence.result()
    XCTAssertEqual(result.bytes, length)
    XCTAssertEqual(result.sourceBytes, length)
    XCTAssertGreaterThan(result.parts, 1)
    XCTAssertLessThanOrEqual(result.maximumRead, CloudArrivalBundle.readBufferBytes)
    XCTAssertLessThanOrEqual(result.maximumCiphertext, CloudArrivalWire.maximumPartBytes)
    var expected = SHA256()
    let chunk = Data(repeating: 0x5a, count: CloudArrivalBundle.readBufferBytes)
    var remaining = length
    while remaining > 0 {
      let count = Int(min(remaining, Int64(chunk.count)))
      expected.update(data: chunk.prefix(count))
      remaining -= Int64(count)
    }
    XCTAssertEqual(result.hash, Data(expected.finalize()))
  }

  func testIndexStreamingCanonicalLinesAndAuthentication() async throws {
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let header = Data(#"{"bytes":"0","counts":{},"generation":"1","kindRoots":[],"parentGenerations":["0"],"projectId":"p","scanComplete":true,"v":2}"#.utf8)
    let line = try CloudArrivalWire.encode(entry(recordId: "a"))
    let plain = header + Data([10]) + line + Data([10])
    let capture = PartCapture()
    let d = try await CloudArrivalBundle(context: context(format: CloudArrivalWire.indexFormat)).sealIndex(
      rootKey: Self.root, signer: signer(signing), read: reader(plain), emit: { part, bytes in await capture.add(part, bytes) })
    let parts = await capture.parts
    XCTAssertEqual(parts.count, 1)
    XCTAssertEqual(d.manifestSha256, CloudSecretsCrypto.hash(plain))
    XCTAssertEqual(try CloudArrivalBundle.openPart(parts[0].1, descriptor: d, partNumber: 1,
      subject: Self.subject, rootKey: Self.root, authorKey: publicKey), plain)
  }

  func testLegacy404AndOffSwitchDoNotInventEmptyCloud() async throws {
    let io = FixtureHTTP { request in .init(status: 404, body: Data()) }
    let off = try transport(io: io, switches: .init())
    let offState = try await off.capabilities()
    XCTAssertEqual(offState, .disabled)
    let before = await io.count
    XCTAssertEqual(before, 0)
    let on = try transport(io: io)
    let state = try await on.capabilities()
    XCTAssertEqual(state, .legacy)
    let after = await io.count
    XCTAssertEqual(after, 1)
  }

  func testControlRouteUsesExistingAuthExactBytesAndPreserves404Index() async throws {
    let io = FixtureHTTP { request in
      XCTAssertEqual(request.url?.path, "/v1/arrival/indexes")
      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-only")
      let id = request.value(forHTTPHeaderField: "X-TD-Request") ?? ""
      let detail = ArrivalErrorDetail(code: "not_found", retryable: false, requestId: id)
      struct Failure: Encodable { let error: ArrivalErrorDetail }
      return .init(status: 404, body: try CloudArrivalWire.encode(Failure(error: detail)))
    }
    let client = try transport(io: io)
    do {
      _ = try await client.readIndex(scope: "project", projectId: "stable-😀", generation: try .init(Int64.max))
      XCTFail("No published index must remain distinct from empty")
    } catch {
      guard case .remote(let status, let detail) = error as? ArrivalFailure else { return XCTFail("Wrong failure") }
      XCTAssertEqual(status, 404)
      XCTAssertEqual(detail.code, "not_found")
    }
  }

  func testPutUsesTransferProofAndChecksDurableServiceReceipt() async throws {
    let fixture = try await sealedFixture()
    let part = fixture.sealed.descriptor.parts[0]
    let bytes = fixture.sealed.ciphertext
    let io = FixtureHTTP { request in
      XCTAssertEqual(request.httpMethod, "PUT")
      XCTAssertEqual(request.httpBody, bytes)
      XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(bytes.count))
      XCTAssertEqual(request.value(forHTTPHeaderField: "X-TD-Cipher-SHA256"), part.sha256)
      let id = request.value(forHTTPHeaderField: "X-TD-Request") ?? ""
      return .init(status: 200, body: try CloudArrivalWire.encode(ArrivalPartReceipt(requestId: id,
        uploadId: Self.bundle, partNumber: 1, bytes: part.bytes, sha256: part.sha256, etag: "synthetic", storedAt: 1000)))
    }
    let client = try transport(io: io)
    let ticket = ArrivalTransferTicket(n: 1, url: "https://arrival.test/v1/transfers/synthetic-ticket", method: "PUT", headers: [:], expiresAt: 2000)
    let result = try await client.put(uploadId: Self.bundle, part: part, ciphertext: bytes, ticket: ticket)
    XCTAssertEqual(result.sha256, part.sha256)
    let count = await io.count
    XCTAssertEqual(count, 1)
    let foreign = ArrivalTransferTicket(n: 1, url: "https://foreign.test/v1/transfers/ticket", method: "PUT", headers: [:], expiresAt: 2000)
    do {
      _ = try await client.put(uploadId: Self.bundle, part: part, ciphertext: bytes, ticket: foreign)
      XCTFail("Foreign ticket accepted")
    } catch { XCTAssertEqual(error as? CloudFailure, .unsafeConfiguration) }
  }

  func testServiceEnvelopeClassAndDecimalVersionSurviveWire() throws {
    let key = P256.KeyAgreement.PrivateKey()
    let envelope = ArrivalKeyEnvelope(issuer: "serviceEscrow", serviceKeyId: "service-key", targetDeviceId: Self.device,
      targetKeyHash: Self.hash, sub: Self.subject, storageClass: .brain, epoch: 1, vaultVersion: try .init(Int64.max),
      ephemeralPublicJwk: try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation),
      salt: CloudSecretsCrypto.encode(Data(repeating: 0, count: 32)), nonce: CloudSecretsCrypto.encode(Data(repeating: 0, count: 12)),
      ciphertext: "AA", tag: CloudSecretsCrypto.encode(Data(repeating: 0, count: 16)), canaryHash: Self.hash,
      expiresAt: 2000, signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)))
    let decoded = try CloudArrivalWire.decode(ArrivalKeyEnvelope.self, from: CloudArrivalWire.encode(envelope))
    XCTAssertEqual(decoded.storageClass, .brain)
    XCTAssertEqual(decoded.vaultVersion.value, Int64.max)
  }

  func testReviewFixesRejectUnsafeCommonNumbersAndIncompleteIndexHeader() async throws {
    let badSample = ArrivalProgressSample(at: Int64.max, transferredBytes: .zero, activeMilliseconds: 1)
    XCTAssertThrowsError(try CloudArrivalWire.encode(badSample))
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalProgressSample.self,
      from: Data(#"{"at":-1,"transferredBytes":"0","activeMilliseconds":1}"#.utf8)))
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalProgressSample.self,
      from: Data(#"{"at":9007199254740992,"transferredBytes":"0","activeMilliseconds":1}"#.utf8)))
    let incomplete = Data((#"{"generation":"1","scanComplete":true,"v":2}"# + "\n").utf8)
    let signing = P256.Signing.PrivateKey()
    let capture = PartCapture()
    do {
      _ = try await CloudArrivalBundle(context: context(format: CloudArrivalWire.indexFormat)).sealIndex(
        rootKey: Self.root, signer: signer(signing), read: reader(incomplete), emit: { part, bytes in await capture.add(part, bytes) })
      XCTFail("Incomplete inventory header accepted")
    } catch {
      XCTAssertFalse(error is CancellationError)
    }
    let captured = await capture.parts
    XCTAssertTrue(captured.isEmpty)
    // Opaque kind payloads retain the owner's numeric meanings.
    let settings = ArrivalEntry(kind: "settings", recordId: "setting", projectId: nil, rootId: nil,
      versionId: Self.version, parents: [], originDeviceId: Self.device, modifiedAt: 1,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "setting",
      payload: CloudValue(.number(-0.5)), rawBytes: .zero, rawSha256: Self.hash, slices: [])
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalEntry.self, from: CloudArrivalWire.encode(settings)), settings)
  }

  func testReviewFixesExposeReceiverAndTicketPorts() async throws {
    let fixture = try await sealedFixture()
    let part = fixture.sealed.descriptor.parts[0]
    let io = FixtureHTTP { _ in .init(status: 200, body: fixture.sealed.ciphertext) }
    let client: any ArrivalTransportPort = try transport(io: io)
    let start = ArrivalStartPart(n: 1, putTicket: "c3ludGhldGlj", expiresAt: 2000)
    let initial = try await client.initialTicket(start)
    XCTAssertEqual(initial.url, "https://arrival.test/v1/transfers/c3ludGhldGlj")
    let ticket = ArrivalTransferTicket(n: 1, url: initial.url, method: "GET", headers: [:], expiresAt: 2000)
    let bytes = try await client.download(part: part, ticket: ticket)
    XCTAssertEqual(bytes, fixture.sealed.ciphertext)
  }

  func testAllNamedControlRoutesAgreeWithV2Contract() async throws {
    let d = try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(Self.serviceDescriptor.utf8))
    let descriptorHash = try CloudArrivalWire.descriptorHash(d)
    let partsRoot = try CloudArrivalWire.partsRoot(d)
    let signature = CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))
    let inventory = ArrivalInventory(complete: true, items: .zero, bytes: .zero, root: Self.hash, kinds: [])
    let wrapping = try CloudSecretsCrypto.publicJWK(P256.KeyAgreement.PrivateKey().publicKey.x963Representation)
    let io = FixtureHTTP { request in
      let id = request.value(forHTTPHeaderField: "X-TD-Request") ?? ""
      let path = request.url?.path ?? ""
      let body = try request.httpBody.map { try CloudArrivalWire.decode(CloudValue.self, from: $0) }
      if request.httpMethod == "POST" { XCTAssertEqual(body?.raw["requestId"].string, id) }
      let encoded: Data
      switch path {
      case "/v1/arrival/capabilities":
        encoded = try CloudArrivalWire.encode(ArrivalCapabilities(requestId: id, protocolName: CloudArrivalWire.protocolName,
          enabled: true, storageEntitled: true, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
          maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32,
          openUploadsPerDevice: 16, controlBodyBytes: 4_194_304, storageLimitBytes: try .init(Int64.max),
          storedBytes: .zero, reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false)))
      case "/v1/arrival/bundles/start":
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(body?.raw["descriptor"]["bundleId"].string, Self.bundle)
        encoded = try CloudArrivalWire.encode(ArrivalStartAnswer(requestId: id, bundleId: Self.bundle,
          uploadId: Self.bundle, descriptorHash: descriptorHash, expiresAt: 2000, parts: []))
      case "/v1/arrival/bundles/" + Self.bundle:
        XCTAssertEqual(request.httpMethod, "GET")
        encoded = try CloudArrivalWire.encode(ArrivalStatusAnswer(requestId: id, bundleId: Self.bundle,
          uploadId: Self.bundle, descriptorHash: descriptorHash, state: "open", expiresAt: 2000, parts: [], nextCursor: nil))
      case "/v1/arrival/bundles/" + Self.bundle + "/tickets":
        encoded = try CloudArrivalWire.encode(ArrivalTicketsAnswer(requestId: id, tickets: []))
      case "/v1/arrival/bundles/" + Self.bundle + "/finish":
        encoded = try CloudArrivalWire.encode(ArrivalFinishAnswer(requestId: id, bundleId: Self.bundle,
          descriptorHash: descriptorHash, cipherBytes: d.cipherBytes, partsRoot: partsRoot, committedAt: 1000, sequence: try .init(1)))
      case "/v1/arrival/indexes":
        if request.httpMethod == "POST" {
          encoded = try CloudArrivalWire.encode(ArrivalIndexPublished(requestId: id, generation: try .init(1),
            parentGeneration: .zero, descriptorHash: descriptorHash, inventory: inventory, sequence: try .init(1), committedAt: 1000))
        } else {
          XCTAssertTrue(request.url?.absoluteString.contains("projectId=p%2B") == true)
          encoded = try CloudArrivalWire.encode(ArrivalIndexAnswer(requestId: id, generation: try .init(1),
            descriptorHash: descriptorHash, indexBundleIds: [Self.bundle], inventory: inventory, createdBy: Self.device, signature: signature))
        }
      case "/v1/arrival/changes":
        encoded = try CloudArrivalWire.encode(ArrivalChangesAnswer(requestId: id, events: [], next: .zero, head: .zero, more: false))
      case "/v1/arrival/progress":
        if request.httpMethod == "POST" {
          encoded = try CloudArrivalWire.encode(ArrivalProgressAccepted(requestId: id, accepted: true, reportSeq: try .init(1), asOf: 1000))
        } else {
          let totals = ArrivalProgressCounts(items: .zero, bytes: .zero, arrivedItems: .zero, arrivedBytes: .zero,
            arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero,
            transferBytesDone: .zero, transferBytesTotal: .zero, etaSeconds: nil)
          encoded = try CloudArrivalWire.encode(ArrivalProgressSnapshot(requestId: id, generation: .zero, asOf: 1000,
            catalogComplete: false, deviceId: Self.device, mode: "full", totals: totals, rows: [], devices: [], nextCursor: nil))
        }
      case "/v1/arrival/keys/escrow":
        encoded = try CloudArrivalWire.encode(ArrivalEscrowAnswer(requestId: id, epoch: 1, policyVersion: .zero, escrowReady: true))
      case "/v1/arrival/keys/release":
        let storageClass = body?.raw["storageClass"].string == "secrets" ? CloudStorageClass.secrets : .brain
        let envelope = ArrivalKeyEnvelope(issuer: "serviceEscrow", serviceKeyId: "synthetic-service",
          targetDeviceId: Self.device, targetKeyHash: Self.hash, sub: Self.subject, storageClass: storageClass,
          epoch: 1, vaultVersion: .zero, ephemeralPublicJwk: wrapping,
          salt: CloudSecretsCrypto.encode(Data(repeating: 0, count: 32)), nonce: CloudSecretsCrypto.encode(Data(repeating: 0, count: 12)),
          ciphertext: "AA", tag: CloudSecretsCrypto.encode(Data(repeating: 0, count: 16)), canaryHash: Self.hash,
          expiresAt: 2000, signature: signature)
        encoded = try CloudArrivalWire.encode(ArrivalReleaseAnswer(requestId: id, releaseId: Self.bundle,
          epoch: 1, policyVersion: .zero, envelope: envelope))
      case "/v1/arrival/keys/ack":
        let storageClass = body?.raw["storageClass"].string == "secrets" ? CloudStorageClass.secrets : .brain
        encoded = try CloudArrivalWire.encode(ArrivalAckAnswer(requestId: id, opened: true,
          approved: storageClass == .secrets, storageClass: storageClass, epoch: 1, policyVersion: .zero))
      case "/v1/arrival/keys/policy":
        encoded = try CloudArrivalWire.encode(ArrivalPolicyAnswer(requestId: id, policyVersion: try .init(1), mode: "account", escrowReady: true))
      default: throw ArrivalFailure.invalidWire
      }
      return .init(status: 200, body: encoded)
    }
    let client = try transport(io: io, switches: .init(arrivalV2: true, arrivalEscrow: true))
    guard case .available(let capabilities) = try await client.capabilities() else { return XCTFail("Missing v2 capabilities") }
    XCTAssertTrue(capabilities.storageEntitled)
    _ = try await client.start(.init(requestId: Self.version, descriptor: d))
    _ = try await client.status(bundleId: Self.bundle)
    _ = try await client.tickets(bundleId: Self.bundle, request: .init(requestId: Self.version, direction: "upload", partNumbers: [1], descriptorHash: descriptorHash))
    _ = try await client.finish(bundleId: Self.bundle, request: .init(requestId: Self.version, descriptorHash: descriptorHash, partsRoot: partsRoot))
    _ = try await client.publishIndex(.init(requestId: Self.version, scope: "project", projectId: "p", parentGeneration: .zero,
      descriptorHash: descriptorHash, indexBundleIds: [Self.bundle], inventory: inventory, signature: signature))
    _ = try await client.readIndex(scope: "project", projectId: "p+😀")
    _ = try await client.changes(after: .zero)
    _ = try await client.progress(deviceId: Self.device)
    _ = try await client.progress(.init(requestId: Self.version, generation: .zero, reportSeq: try .init(1), mode: "full", direction: "download",
      rows: [], sample: .init(at: 1000, transferredBytes: .zero, activeMilliseconds: 1), signature: signature))
    _ = try await client.escrow(.init(requestId: Self.version, epoch: 1, expectedPolicyVersion: .zero,
      wrappingKeyId: "synthetic-wrapping", wrappedRoot: "AA", rootFingerprint: Self.hash, signature: signature))
    for storageClass in [CloudStorageClass.brain, .secrets] {
      _ = try await client.release(.init(requestId: Self.version, storageClass: storageClass, epoch: 1,
        expectedPolicyVersion: .zero, targetKeyHash: Self.hash, signature: signature))
      _ = try await client.ack(.init(requestId: Self.version, releaseId: Self.bundle, storageClass: storageClass, epoch: 1,
        policyVersion: .zero, canary: CloudSecretsCrypto.encode(Data(repeating: 0, count: 32)), signature: signature))
    }
    _ = try await client.policy(.init(requestId: Self.version, expectedPolicyVersion: .zero, mode: "account", signature: signature))
    let calls = await io.count
    XCTAssertEqual(calls, 16)
  }

  func testReviewFixesSharedContextStillUsesFreshBundleIdentities() async throws {
    let signing = P256.Signing.PrivateKey()
    let template = context()
    let identities = BundleIdentities()
    let length = Int64(CloudArrivalBundle.maximumFileSliceBytes) + 1
    try await CloudArrivalBundle.sealFile(entryId: "same-template", versionId: Self.version,
      length: ArrivalCounter(length), context: { template }, rootKey: Self.root, signer: signer(signing),
      read: { _, maximum in Data(repeating: 0x11, count: maximum) },
      emit: { bundle, _ in await identities.add(bundle.descriptor.bundleId) })
    let ids = await identities.ids
    XCTAssertEqual(ids.count, 2)
    XCTAssertEqual(Set(ids).count, 2)
    XCTAssertFalse(ids.contains(template.bundleId))
  }

  func testReviewFixesCatalogFormatUsesInjectedInventoryValidator() async throws {
    let signing = P256.Signing.PrivateKey()
    let template = ArrivalBundleContext(subject: Self.subject, projectId: nil, kind: "catalog", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1000, format: CloudArrivalWire.indexFormat)
    let bytes = Data((#"{"projects":[],"v":2}"# + "\n").utf8)
    let capture = PartCapture()
    let descriptor = try await CloudArrivalBundle(context: template).sealIndex(rootKey: Self.root,
      signer: signer(signing), read: reader(bytes), validateLine: { line, first in
        XCTAssertTrue(first)
        let value = try CloudArrivalWire.decode(CloudValue.self, from: line)
        XCTAssertEqual(value.raw["v"].number, 2)
      }, emit: { part, ciphertext in await capture.add(part, ciphertext) })
    XCTAssertEqual(descriptor.manifestSha256, CloudSecretsCrypto.hash(bytes))
  }

  func testReviewFixesIndexObjectsRolloverWithoutResettingLogicalStream() async throws {
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let line = try CloudArrivalWire.encode(CloudValue(.object([
      .init("v", .number(2)), .init("payload", .string(String(repeating: "x", count: 262_144)))
    ]))) + Data([10])
    let length = Int64(line.count) * 257
    let context = ArrivalBundleContext(subject: Self.subject, projectId: nil, kind: "catalog", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1000, format: CloudArrivalWire.indexFormat)
    let evidence = IndexObjectEvidence(publicKey: publicKey, root: Self.root, subject: Self.subject)
    try await CloudArrivalBundle.sealIndexObjects(context: context, rootKey: Self.root, signer: signer(signing),
      read: { offset, maximum in
        var bytes = Data()
        var position = offset
        while bytes.count < maximum && position < length {
          let start = Int(position % Int64(line.count))
          let count = min(maximum - bytes.count, line.count - start, Int(length - position))
          bytes.append(line.subdata(in: start..<(start + count)))
          position += Int64(count)
        }
        return bytes
      }, validateLine: { _, _ in }, partsPerObject: 1,
      emitPart: { bundleId, part, ciphertext in await evidence.part(bundleId, part: part, ciphertext: ciphertext) },
      emitDescriptor: { descriptor in try await evidence.complete(descriptor) })
    let result = await evidence.result()
    XCTAssertEqual(result.bytes, length)
    XCTAssertEqual(result.objects, 2)
    XCTAssertEqual(result.uniqueIDs, 2)
    var expected = SHA256()
    for _ in 0..<257 { expected.update(data: line) }
    XCTAssertEqual(result.hash, Data(expected.finalize()))
  }

  func testRoutineRecheckReachesServiceWithCachedLegacyCapability() async throws {
    let io = FixtureHTTP { request in
      XCTAssertEqual(request.url?.path, "/v1/arrival/background/claim")
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "X-TD-Device"), Self.device)
      let id = try XCTUnwrap(request.value(forHTTPHeaderField: "X-TD-Request"))
      if id == Self.version {
        let error = ArrivalErrorDetail(code: "not_found", retryable: false, requestId: id)
        let body = try CloudArrivalWire.encode(["error": error])
        return .init(status: 404, body: body)
      }
      let reply = CloudValue(.object([.init("v", .number(2)), .init("requestId", .string(id))]))
      return .init(status: 200, body: try CloudArrivalWire.encode(reply))
    }
    let transport = try transport(io: io, switches: .init(), discoverFromService: true)
    let legacy = try await transport.arrivalUseCapabilityAnswer(CloudValue(.object([])))
    XCTAssertEqual(legacy, .legacy)

    func claim(_ itemId: String, id: String) -> CloudValue {
      CloudValue(.object([.init("itemId", .string(itemId)), .init("requestId", .string(id)),
        .init("deviceId", .string(Self.device)), .init("definitionHash", .string(Self.hash)), .init("generation", .string("0"))]))
    }
    do {
      _ = try await transport.background(.claim, body: claim("routine-nightly", id: Self.version))
      XCTFail("Expected the service's unsupported response")
    } catch let ArrivalFailure.remote(status, detail) {
      XCTAssertEqual(status, 404)
      XCTAssertEqual(detail.code, "not_found")
    }
    let rechecked = try await transport.background(.claim, body: claim("routine-nightly", id: Self.bundle))
    XCTAssertEqual(rechecked.raw["requestId"].string, Self.bundle)
    do {
      _ = try await transport.background(.claim, body: claim("dev-project", id: Self.bundle))
      XCTFail("Expected the dev process to require its existing negotiated capability")
    } catch {
      XCTAssertEqual(error as? ArrivalFailure, .featureDisabled)
    }
    let requests = await io.count
    XCTAssertEqual(requests, 2)
  }

  func testReviewFixesPreserveOpaqueStrictPolicyProof() throws {
    let proof = CloudValue(.object([.init("v", .number(1)), .init("proof", .string("synthetic-existing-proof"))]))
    let request = ArrivalPolicyRequest(requestId: Self.version, expectedPolicyVersion: .zero,
      mode: "devicesOnly", recoveryProof: proof, signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)))
    let encoded = try CloudArrivalWire.encode(request)
    let decoded = try CloudArrivalWire.decode(ArrivalPolicyRequest.self, from: encoded)
    XCTAssertEqual(decoded.recoveryProof, proof)
    XCTAssertEqual(decoded.mode, "devicesOnly")
    XCTAssertThrowsError(try CloudArrivalWire.decode(ArrivalPolicyRequest.self,
      from: Data(#"{"requestId":"44444444-4444-4444-8444-444444444444","expectedPolicyVersion":"0","mode":"devicesOnly","signature":"x","recoveryProof":{"v":1,"v":2}}"#.utf8)))
  }

  private func context(format: String = CloudArrivalWire.bundleFormat) -> ArrivalBundleContext {
    .init(subject: Self.subject, projectId: "p", kind: "memory", storageClass: .brain, keyEpoch: 1,
      createdBy: Self.device, createdAt: 1000, format: format)
  }
  private func signer(_ key: P256.Signing.PrivateKey) -> CloudSyncSigner {
    { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }
  }
  private func reader(_ bytes: Data) -> CloudArrivalBundle.Read {
    { offset, maximum in bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum)) }
  }
  private func entry(recordId: String, path: PortablePath? = nil) throws -> ArrivalEntry {
    .init(kind: "memory", recordId: recordId, projectId: "p", rootId: nil, versionId: Self.version, parents: [],
      originDeviceId: Self.device, modifiedAt: 1000, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      path: path, payloadType: "synthetic", payload: CloudValue(.object([.init("futureField", .string("kept"))])),
      rawBytes: .zero, rawSha256: CloudSecretsCrypto.hash(Data()), slices: [])
  }
  private struct SealedFixture: Sendable {
    let sealed: ArrivalSealedBundle
    let signing: P256.Signing.PrivateKey
    let publicKey: CloudPublicJWK
  }
  private func sealedFixture() async throws -> SealedFixture {
    let key = P256.Signing.PrivateKey()
    let data = Data("synthetic-only".utf8)
    let manifest = [ArrivalManifestSlice(entryId: "a", versionId: Self.version, fileOffset: .zero,
      partOffset: .zero, length: try .init(Int64(data.count)), sha256: CloudSecretsCrypto.hash(data))]
    let bundle = try await CloudArrivalBundle(context: context()).seal(manifest: manifest, rootKey: Self.root,
      signer: signer(key), read: reader(data))
    return .init(sealed: bundle, signing: key, publicKey: try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation))
  }
  private func resign(_ old: ArrivalDescriptor, parts: [ArrivalPart], signing: P256.Signing.PrivateKey, kind: String? = nil) throws -> ArrivalDescriptor {
    func descriptor(_ signature: String) -> ArrivalDescriptor {
      .init(format: old.format, bundleId: old.bundleId, projectId: old.projectId, kind: kind ?? old.kind,
        storageClass: old.storageClass, keyEpoch: old.keyEpoch, createdBy: old.createdBy, createdAt: old.createdAt,
        plainBytes: old.plainBytes, cipherBytes: old.cipherBytes, parts: parts, manifestSha256: old.manifestSha256, signature: signature)
    }
    let message = try CloudArrivalWire.bundleSignatureMessage(subject: Self.subject, descriptor: descriptor(old.signature))
    return descriptor(CloudSecretsCrypto.encode(try signing.signature(for: message).rawRepresentation))
  }
  private func transport(io: any ArrivalHTTPPort, switches: ArrivalSwitches = .init(arrivalV2: true),
    discoverFromService: Bool = false) throws -> CloudArrivalTransport {
    let auth = FixtureAuth(subject: Self.subject, device: Self.device)
    let endpoint = try CloudSyncEndpoint(base: XCTUnwrap(URL(string: "https://arrival.test/v1")), environment: .test, objectHosts: ["arrival.test"])
    return try .init(endpoint: endpoint, subject: .init(issuer: "https://auth.test", sub: Self.subject), auth: auth,
      transferProof: auth, http: io, switches: switches, discoverFromService: discoverFromService, clock: { 1000 })
  }
}

private actor FixtureHTTP: ArrivalHTTPPort {
  var count = 0
  let reply: @Sendable (URLRequest) throws -> ArrivalHTTPResponse
  init(_ reply: @escaping @Sendable (URLRequest) throws -> ArrivalHTTPResponse) { self.reply = reply }
  func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
    count += 1
    let result = try reply(request)
    XCTAssertLessThanOrEqual(result.body.count, maximumResponseBytes)
    return result
  }
}
private struct FixtureAuth: CloudAuthenticationPort, ArrivalTransferProofPort {
  let subject: String
  let device: String
  func credentials() async throws -> CloudAuthSession {
    .init(accessToken: "synthetic-only", refreshToken: "synthetic-only", expiresAt: 5000,
      user: .init(id: subject, displayName: "Synthetic"), capabilities: .init(features: []))
  }
  func deviceRegistration() async throws -> CloudDeviceRegistration {
    let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: "unused", y: "unused")
    return .init(deviceId: device, label: "Synthetic", platform: .macos, appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
  }
  func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
    XCTAssertTrue(["GET", "POST"].contains(method))
    return .init(deviceId: device, time: timestamp, requestId: requestId, signature: "synthetic-proof")
  }
  func signTransfer(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
    XCTAssertTrue(["PUT", "GET"].contains(method))
    return .init(deviceId: device, time: timestamp, requestId: requestId, signature: "synthetic-transfer-proof")
  }
}
private actor PartCapture {
  var parts: [(ArrivalPart, Data)] = []
  func add(_ part: ArrivalPart, _ data: Data) { parts.append((part, data)) }
}
private actor LargeFileEvidence {
  let publicKey: CloudPublicJWK
  let root: Data
  let subject: String
  var bytes: Int64 = 0
  var sourceBytes: Int64 = 0
  var parts = 0
  var maximumRead = 0
  var maximumCiphertext = 0
  var digest = SHA256()
  init(publicKey: CloudPublicJWK, root: Data, subject: String) {
    self.publicKey = publicKey
    self.root = root
    self.subject = subject
  }
  func read(offset: Int64, maximum: Int, length: Int64) -> Data {
    maximumRead = max(maximumRead, maximum)
    let count = Int(min(Int64(maximum), length - offset))
    sourceBytes += Int64(count)
    return Data(repeating: 0x5a, count: count)
  }
  func accept(_ bundle: ArrivalSealedBundle, slice: ArrivalManifestSlice) throws {
    XCTAssertEqual(slice.fileOffset.value, bytes)
    let opened = try CloudArrivalBundle.open(bundle.ciphertext, descriptor: bundle.descriptor,
      subject: subject, rootKey: root, authorKey: publicKey)
    XCTAssertEqual(opened.manifest, [slice])
    digest.update(data: opened.payload)
    bytes += Int64(opened.payload.count)
    parts += 1
    maximumCiphertext = max(maximumCiphertext, bundle.ciphertext.count)
  }
  func result() -> (bytes: Int64, sourceBytes: Int64, parts: Int, maximumRead: Int, maximumCiphertext: Int, hash: Data) {
    (bytes, sourceBytes, parts, maximumRead, maximumCiphertext, Data(digest.finalize()))
  }
}

private actor BundleIdentities {
  var ids: [String] = []
  func add(_ id: String) { ids.append(id) }
}

private actor IndexObjectEvidence {
  let publicKey: CloudPublicJWK
  let root: Data
  let subject: String
  var pending: (String, Data)?
  var ids = Set<String>()
  var bytes: Int64 = 0
  var digest = SHA256()
  var objects = 0
  init(publicKey: CloudPublicJWK, root: Data, subject: String) {
    self.publicKey = publicKey
    self.root = root
    self.subject = subject
  }
  func part(_ bundleId: String, part: ArrivalPart, ciphertext: Data) {
    XCTAssertNil(pending)
    XCTAssertEqual(part.n, 1)
    XCTAssertLessThanOrEqual(ciphertext.count, CloudArrivalWire.maximumPartBytes)
    pending = (bundleId, ciphertext)
  }
  func complete(_ descriptor: ArrivalDescriptor) throws {
    let saved = try XCTUnwrap(pending)
    XCTAssertEqual(saved.0, descriptor.bundleId)
    let plain = try CloudArrivalBundle.openPart(saved.1, descriptor: descriptor, partNumber: 1,
      subject: subject, rootKey: root, authorKey: publicKey)
    XCTAssertEqual(descriptor.manifestSha256, CloudSecretsCrypto.hash(plain))
    digest.update(data: plain)
    bytes += Int64(plain.count)
    ids.insert(descriptor.bundleId)
    objects += 1
    pending = nil
  }
  func result() -> (bytes: Int64, objects: Int, uniqueIDs: Int, hash: Data) {
    (bytes, objects, ids.count, Data(digest.finalize()))
  }
}

extension ArrivalWireTests {
  func testJoinedIndexFieldsAreSignedWithoutAddingOmittedFields() throws {
    let signature = CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))
    let partition = ArrivalInventoryPartition(kind: "memory", projectId: nil, items: try .init(1), bytes: try .init(2), root: Self.hash)
    let inventory = ArrivalInventory(complete: true, items: try .init(1), bytes: try .init(2), root: Self.hash,
      kinds: [.init(kind: "memory", items: try .init(1), bytes: try .init(2), root: Self.hash)], leaves: [partition])
    let intent = ArrivalDeleteIntent(scope: "everywhere", by: "ai", mac: Self.device, session: "session", agent: "agent",
      at: 1, group: Self.version, removals: [.init(kind: "memory", projectId: nil, items: try .init(1))])
    let request = ArrivalPublishIndexRequest(requestId: Self.version, scope: "account", projectId: nil, parentGeneration: .zero,
      descriptorHash: Self.hash, indexBundleIds: [Self.bundle], inventory: inventory, signature: signature,
      members: [.init(bundleId: Self.bundle, descriptorHash: Self.hash)], deleteIntent: intent)
    let encoded = try CloudArrivalWire.encode(request)
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalPublishIndexRequest.self, from: encoded), request)
    let message = String(decoding: try CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: request), as: UTF8.self)
    XCTAssertTrue(message.contains("\"members\":"))
    XCTAssertTrue(message.contains("\"leaves\":"))
    XCTAssertTrue(message.contains("\"deleteIntent\":"))
    XCTAssertTrue(message.contains("\"by\":\"ai\""))
    XCTAssertFalse(message.contains("\"signature\":"))
    let raw = try NativeRPCValue.parseJSON(CloudArrivalWire.encode(partition))
    XCTAssertEqual(raw["projectId"], .null)
  }

  func testJoinedDeleteActorScopeAndTaskRulesAreValidated() throws {
    func intent(_ by: String, _ scope: String, _ kind: String, _ session: String?) throws -> ArrivalDeleteIntent {
      .init(scope: scope, by: by, mac: Self.device, session: session, at: 1, group: Self.version,
        removals: [.init(kind: kind, projectId: nil, items: try .init(1))])
    }
    XCTAssertThrowsError(try intent(Self.device, "everywhere", "memory", nil).validate())
    XCTAssertThrowsError(try intent("ai", "everywhere", "memory", nil).validate())
    for kind in ["tasks", "seats", "agents"] { XCTAssertThrowsError(try intent("person", "cloud", kind, nil).validate()) }
    XCTAssertNoThrow(try intent("ai", "cloud", "memory", "session").validate())
    XCTAssertNoThrow(try intent("person", "everywhere", "tasks", nil).validate())
  }

  func testJoinedRecoveryMetadataRetainsServiceVersionsAndNullPublicKey() throws {
    let data = Data(#"{"mode":"account","epoch":7,"brainEpoch":3,"escrowReady":true,"policyVersion":"41","recovery":{"vaultVersion":"9","recoveryVersion":"6","recoveryPublicJwk":null,"recoveryWords":false}}"#.utf8)
    let result = try CloudArrivalWire.decode(ArrivalUnlockCapabilities.self, from: data)
    XCTAssertEqual(result.policyVersion?.value, 41)
    XCTAssertEqual(result.recovery?.vaultVersion.value, 9)
    XCTAssertEqual(result.recovery?.recoveryVersion.value, 6)
    XCTAssertNil(result.recovery?.recoveryPublicJwk)
    XCTAssertEqual(result.recovery?.recoveryWords, false)
  }

  func testJoinedAtomicPolicyRetainsNestedSignedEscrow() throws {
    let signature = CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))
    let nested = ArrivalEscrowRequest(requestId: Self.bundle, epoch: 7, expectedPolicyVersion: try .init(41),
      wrappingKeyId: "wrapping", wrappedRoot: "AA", rootFingerprint: Self.hash, signature: signature)
    let request = ArrivalPolicyRequest(requestId: Self.version, expectedPolicyVersion: try .init(41), mode: "account", signature: signature, escrow: nested)
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalPolicyRequest.self, from: CloudArrivalWire.encode(request)), request)
  }
}
extension ArrivalWireTests {
  func testJoinedDescriptorReadUsesAuthenticatedAuthorAndExactImmutableHash() async throws {
    let descriptor = try CloudArrivalWire.decode(ArrivalDescriptor.self, from: Data(Self.serviceDescriptor.utf8))
    let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let io = FixtureHTTP { request in
      XCTAssertEqual(request.url?.path, "/v1/arrival/bundles/" + Self.bundle + "/descriptor")
      XCTAssertNil(request.url?.query)
      XCTAssertNil(request.httpBody)
      return try .init(status: 200, body: CloudArrivalWire.encode(ArrivalDescriptorAnswer(
        requestId: request.value(forHTTPHeaderField: "X-TD-Request") ?? "", descriptorHash: hash,
        descriptor: descriptor, authorSignPublicJwk: key)))
    }
    let answer = try await transport(io: io).descriptor(bundleId: Self.bundle)
    XCTAssertEqual(answer.descriptor, descriptor)
    XCTAssertEqual(answer.authorSignPublicJwk, key)
    XCTAssertThrowsError(try ArrivalDescriptorAnswer(requestId: Self.version, descriptorHash: Self.hash,
      descriptor: descriptor, authorSignPublicJwk: key).validate())
  }

  func testJoinedIndexReadKeepsOriginalPublisherRequestIdAndCASCurrentAnswer() async throws {
    let inventory = ArrivalInventory(complete: true, items: .zero, bytes: .zero, root: Self.hash, kinds: [])
    let signature = CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))
    let key = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    let publication = ArrivalIndexAnswer(requestId: Self.version, generation: try .init(2), descriptorHash: Self.hash,
      indexBundleIds: [Self.bundle], inventory: inventory, createdBy: Self.device, signature: signature,
      publisherSignPublicJwk: key, committedAt: 10)
    let io = FixtureHTTP { request in
      if request.httpMethod == "GET" {
        XCTAssertNotEqual(request.value(forHTTPHeaderField: "X-TD-Request"), Self.version)
        return try .init(status: 200, body: CloudArrivalWire.encode(publication))
      }
      struct Conflict: Encodable { let error: ArrivalErrorDetail; let current: ArrivalIndexAnswer }
      return try .init(status: 409, body: CloudArrivalWire.encode(Conflict(error: .init(code: "generation_changed", retryable: false,
        requestId: Self.bundle, currentGeneration: try .init(2)), current: publication)))
    }
    let client = try transport(io: io)
    let read = try await client.readIndex(scope: "account")
    XCTAssertEqual(read, publication)
    do {
      _ = try await client.publishIndex(.init(requestId: Self.bundle, scope: "account", projectId: nil, parentGeneration: .zero,
        descriptorHash: Self.hash, indexBundleIds: [Self.bundle], inventory: inventory, signature: signature))
      XCTFail("Expected CAS conflict")
    } catch ArrivalFailure.remote(let status, let detail) {
      XCTAssertEqual(status, 409)
      XCTAssertEqual(detail.current, publication)
      XCTAssertFalse(detail.retryable)
    }
  }
}

extension ArrivalWireTests {
  func testJoinedReceiverCacheSurvivesReconstructionAndRetriesOnlyCorruptCiphertext() async throws {
    let fixture = try await sealedFixture()
    let descriptor = fixture.sealed.descriptor
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-download-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let io = FixtureHTTP { request in
      if request.httpMethod == "POST" {
        return try .init(status: 200, body: CloudArrivalWire.encode(ArrivalTicketsAnswer(
          requestId: request.value(forHTTPHeaderField: "X-TD-Request") ?? "", tickets: [
            .init(n: 1, url: "https://arrival.test/v1/transfers/c3ludGhldGlj", method: "GET", headers: [:], expiresAt: 2000)
          ])))
      }
      return .init(status: 200, body: fixture.sealed.ciphertext)
    }
    let client = try transport(io: io)
    let first = ArrivalReceiveTransport(transport: client, pump: .init(), cache: .init(directory: directory))
    let bytes = try await first.download(descriptor: descriptor, partNumber: 1)
    XCTAssertEqual(bytes, fixture.sealed.ciphertext)
    let reconstructed = ArrivalReceiveTransport(transport: client, pump: .init(), cache: .init(directory: directory))
    let cached = try await reconstructed.download(descriptor: descriptor, partNumber: 1)
    XCTAssertEqual(cached, bytes)
    let before = await io.count
    XCTAssertEqual(before, 2)
    var corrupt = bytes
    corrupt[corrupt.startIndex] ^= 1
    try corrupt.write(to: directory.appendingPathComponent(descriptor.bundleId).appendingPathComponent("part-1.sealed"))
    let repaired = try await reconstructed.download(descriptor: descriptor, partNumber: 1)
    XCTAssertEqual(repaired, bytes)
    let after = await io.count
    XCTAssertEqual(after, 4)
  }
}

extension ArrivalWireTests {
  func testJoinedThreeFieldRemovalCannotLoseScopeActorOrGroup() throws {
    let old = ArrivalRemoval(intentId: Self.version, by: Self.device, at: 1)
    XCTAssertThrowsError(try CloudArrivalWire.encode(old))
    let attributed = ArrivalRemoval(intentId: Self.version, by: "ai", at: 1, scope: "everywhere", mac: Self.device,
      session: "session", group: Self.version, place: CloudValue(.string("record")))
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalRemoval.self, from: CloudArrivalWire.encode(attributed)), attributed)
  }
}
