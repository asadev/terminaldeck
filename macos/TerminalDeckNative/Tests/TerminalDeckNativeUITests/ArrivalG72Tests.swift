import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Synthetic owners only. Written for the joined plain and ShippedHost test target;
/// no method or expanded case in this class has been executed by this writing lane.
@MainActor final class ArrivalG72Tests: XCTestCase {
  nonisolated private static let account = "10720000-0000-4000-8000-000000000001"
  nonisolated private static let device = "10720000-0000-4000-8000-000000000002"
  nonisolated private static let original = "10720000-0000-4000-8000-000000000003"
  nonisolated private static let root = Data(repeating: 72, count: 32)
  private enum Fault: Error { case unavailable, denied }

  private actor Gate {
    private var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var cancelled = false
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    func hold() async {
      await withTaskCancellationHandler(operation: {
        entered = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
        await withCheckedContinuation { continuation = $0 }
      }, onCancel: { Task { await self.noteCancellation() } })
    }
    private func noteCancellation() {
      cancelled = true
      for waiter in cancellationWaiters { waiter.resume() }
      cancellationWaiters.removeAll()
    }
    func waitForCancellation() async {
      if cancelled { return }
      await withCheckedContinuation { cancellationWaiters.append($0) }
    }
    func wait() async {
      if entered { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
  }

  private actor Auth: CloudAuthenticationPort {
    let registration: CloudDeviceRegistration
    var subject = ArrivalG72Tests.account
    var expires: Int64 = 100_000
    var signGate: Gate?
    init() throws {
      let key = P256.Signing.PrivateKey()
      let jwk = try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation)
      registration = .init(deviceId: ArrivalG72Tests.device, label: "Scratch", platform: .macos,
        appVersion: "0.0", signPublicJwk: jwk, wrapPublicJwk: jwk)
    }
    func credentials() -> CloudAuthSession {
      .init(accessToken: "synthetic-bearer", refreshToken: "synthetic-refresh", expiresAt: expires,
        user: .init(id: subject, displayName: "Synthetic"), capabilities: .init(features: [], storageEntitled: true))
    }
    func deviceRegistration() -> CloudDeviceRegistration { registration }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64,
      requestId: String) async -> CloudRequestProof {
      if let signGate { await signGate.hold() }
      return .init(deviceId: registration.deviceId, time: timestamp, requestId: requestId,
        signature: CloudSecretsCrypto.encode(Data(repeating: 4, count: 64)))
    }
    func changeAccount() { subject = "10720000-0000-4000-8000-000000000099" }
    func expire() { expires = 0 }
    func gate(_ value: Gate) { signGate = value }
  }

  private actor HTTP: ArrivalHTTPPort {
    var requests: [URLRequest] = []
    var response: CloudValue?
    var status = 200
    func set(_ response: CloudValue, status: Int = 200) { self.response = response; self.status = status }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      requests.append(request)
      let id = request.value(forHTTPHeaderField: "X-TD-Request") ?? "missing"
      let value = response ?? CloudValue(.object([.init("v", .number(2)), .init("requestId", .string(id)),
        .init("generation", .string("1")), .init("released", .bool(false))]))
      return .init(status: status, body: try CloudArrivalWire.encode(value))
    }
  }

  private func transport(auth: Auth, http: HTTP, enabled: Bool = true) throws -> CloudArrivalTransport {
    try .init(endpoint: .init(base: XCTUnwrap(URL(string: "https://arrival-g72.test/v1")), environment: .test,
      objectHosts: ["arrival-g72.test"]), subject: .init(issuer: "https://issuer-g72.test", sub: Self.account),
      auth: auth, http: http, switches: .init(), discoverFromService: enabled, expectedDeviceId: Self.device, clock: { 1000 })
  }

  private func capability(enabled: Bool = true, entitled: Bool = true) throws -> CloudValue {
    let value = ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
      maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: CloudArrivalWire.maximumParts,
      transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
      controlBodyBytes: CloudArrivalWire.maximumControlBytes, storageLimitBytes: try .init(10_000_000),
      storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false, policyVersion: .zero))
    return CloudValue(.object([.init("existing", .bool(true)),
      .init("arrival", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(value)))]))
  }

  private func expectFailure(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do { try await operation(); XCTFail("Required refusal was missing", file: file, line: line) }
    catch { }
  }

  private actor Parts: ArrivalReceivePartPort, ArrivalReceiveTrustPort, ArrivalUnlockPort {
    var key: CloudPublicJWK
    func setAuthor(_ value: CloudPublicJWK) { key = value }
    var bundles: [String: ArrivalSealedBundle] = [:]
    var descriptorGate: Gate?
    func pauseDescriptors(_ gate: Gate) { descriptorGate = gate }
    init(key: CloudPublicJWK) { self.key = key }
    func put(_ bundle: ArrivalSealedBundle) { bundles[bundle.descriptor.bundleId] = bundle }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      if let descriptorGate { await descriptorGate.hold() }
      try Task.checkCancellation()
      guard let bundle = bundles[bundleId] else { throw Fault.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard partNumber == 1, let bundle = bundles[descriptor.bundleId], bundle.descriptor == descriptor else { throw Fault.unavailable }
      return bundle.ciphertext
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK {
      guard deviceId == ArrivalG72Tests.device else { throw Fault.denied }
      return key
    }
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard keyEpoch == 1 else { throw Fault.denied }
      return ArrivalG72Tests.root
    }
  }

  /// Physical receipt comes from a synced scratch file independently read back.
  private actor Placement: ArrivalPlacementPort {
    let directory: URL
    var files: [String: URL] = [:]
    init(directory: URL) { self.directory = directory }
    func stage(entry: ArrivalEntry) throws {
      let path = directory.appendingPathComponent(UUID().uuidString)
      try Data().write(to: path)
      files[entry.recordId] = path
    }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws {
      guard let path = files[entry.recordId] else { throw Fault.unavailable }
      let handle = try FileHandle(forWritingTo: path)
      defer { try? handle.close() }
      try handle.seek(toOffset: UInt64(offset.value)); try handle.write(contentsOf: bytes); try handle.synchronize()
    }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt {
      guard let path = files[entry.recordId] else { throw Fault.unavailable }
      let bytes = try Data(contentsOf: path)
      guard bytes.count == entry.rawBytes.value, CloudSecretsCrypto.hash(bytes) == entry.rawSha256 else { throw Fault.denied }
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: CloudSecretsCrypto.hash(bytes))
    }
    func abandon(entry: ArrivalEntry) throws {
      if let path = files.removeValue(forKey: entry.recordId) { try FileManager.default.removeItem(at: path) }
    }
  }

  private final class Journal: @unchecked Sendable {
    let lock = NSLock()
    let directory: URL
    let lifetime = CloudArrivalWriteLifetime()
    let key = P256.Signing.PrivateKey()
    var reports: [ArrivalProgressReport] = []
    var saves = 0
    var fetches = 0
    var labels = 0
    var actions: [NativeRPCContext] = []
    var failSubmit = false
    var wrongReceipt = false
    var signGate: Gate?
    var pages: [CloudArrivalProgress.Page] = []
    init() throws {
      directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g72-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    var file: URL { directory.appendingPathComponent("progress.json") }
    func cleanup() throws { try FileManager.default.removeItem(at: directory) }
    func owner(parts: Parts) -> BackendArrivalW7Progress {
      BackendArrivalW7Progress(subject: ArrivalG72Tests.account, deviceId: ArrivalG72Tests.device,
        lifetime: lifetime, ports: .init(check: { try self.lifetime.check() }, fetch: { _, _, _ in
          try self.lock.withLock {
            self.fetches += 1
            guard let page = self.pages.first else { throw Fault.unavailable }
            return page
          }
        }, presentation: { _ in
          self.lock.withLock { self.labels += 1 }
          return .init()
        }, sign: { bytes in
          if let gate = self.lock.withLock({ self.signGate }) { await gate.hold() }
          return try CloudSecretsCrypto.encode(self.key.signature(for: bytes).rawRepresentation)
        }, submit: { report in
          try self.lock.withLock {
            if self.failSubmit { throw Fault.unavailable }
            self.reports.append(report)
            return .init(requestId: self.wrongReceipt ? UUID().uuidString.lowercased() : report.requestId,
              accepted: true, reportSeq: report.reportSeq, asOf: 2000)
          }
        }, save: { data in
          try self.lock.withLock {
            try data.write(to: self.file, options: .atomic)
            let handle = try FileHandle(forWritingTo: self.file)
            defer { try? handle.close() }
            try handle.synchronize()
            self.saves += 1
          }
        }, load: {
          try self.lock.withLock {
            FileManager.default.fileExists(atPath: self.file.path) ? try Data(contentsOf: self.file) : nil
          }
        }, now: { 2000 }, descriptor: { try await parts.descriptor(bundleId: $0) }))
    }
  }

  private struct Catalog {
    let index: ArrivalVerifiedIndex
    let receiver: CloudArrivalReceiver
    let entries: [ArrivalEntry]
    let bundles: [ArrivalSealedBundle]
  }

  private func catalog(parts: Parts, directory: URL, count: Int = 2, complete: Bool = true,
    subject: String = ArrivalG72Tests.account, absent: Bool = false) async throws -> Catalog {
    let signing = P256.Signing.PrivateKey()
    // Parts uses the corresponding key supplied below through a separate local instance.
    // Each publication and descriptor is genuinely signed for the requested account.
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let source = Parts(key: publicKey)
    var entries: [ArrivalEntry] = [], bundles: [ArrivalSealedBundle] = []
    let signer: CloudSyncSigner = { try CloudSecretsCrypto.encode(signing.signature(for: $0).rawRepresentation) }
    for number in 0..<count {
      let bytes = Data(repeating: UInt8(number + 1), count: 1024 + number)
      let id = "original-\(number)"
      let context = ArrivalBundleContext(subject: subject, projectId: nil, kind: "memory", storageClass: .brain,
        keyEpoch: 1, createdBy: Self.device, createdAt: 1000)
      let slice = ArrivalManifestSlice(entryId: id, versionId: Self.original, fileOffset: .zero, partOffset: .zero,
        length: try .init(Int64(bytes.count)), sha256: CloudSecretsCrypto.hash(bytes))
      let bundle = try await CloudArrivalBundle(context: context).seal(manifest: [slice], rootKey: Self.root, signer: signer,
        read: { offset, maximum in bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum)) })
      await source.put(bundle); await parts.put(bundle)
      bundles.append(bundle)
      entries.append(.init(kind: "memory", recordId: id, projectId: nil, rootId: nil, versionId: Self.original,
        parents: [], originDeviceId: Self.device, modifiedAt: 1000, storageClass: .brain, keyEpoch: 1,
        platforms: [.macos], payloadType: "scratch-original", payload: .init(.object([])), rawBytes: try .init(Int64(bytes.count)),
        rawSha256: CloudSecretsCrypto.hash(bytes), slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1,
          offset: .zero, length: slice.length, sha256: slice.sha256)]))
    }
    let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: ["memory"], complete: complete)
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero], scanComplete: complete,
      kindRoots: .init(.object([])), counts: .init(.object([])), bytes: inventory.bytes)
    var indexBytes = try CloudArrivalWire.encode(header) + Data([10])
    for entry in entries { indexBytes += try CloudArrivalWire.encode(entry); indexBytes.append(10) }
    let body = indexBytes
    let sink = IndexBytes()
    let descriptor = try await CloudArrivalBundle(context: .init(subject: subject, projectId: nil, kind: "catalog", storageClass: .brain,
      keyEpoch: 1, createdBy: Self.device, createdAt: 1000, format: CloudArrivalWire.indexFormat))
      .sealIndex(rootKey: Self.root, signer: signer,
        read: { offset, maximum in body.subdata(in: Int(offset)..<min(body.count, Int(offset) + maximum)) },
        validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, data in await sink.append(data) })
    let indexBundle = ArrivalSealedBundle(descriptor: descriptor, ciphertext: await sink.data)
    await source.put(indexBundle)
    let members = try bundles.map { ArrivalIndexMember(bundleId: $0.descriptor.bundleId,
      descriptorHash: try CloudArrivalWire.descriptorHash($0.descriptor)) }
    let unsigned = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor), indexBundleIds: [descriptor.bundleId],
      inventory: inventory, signature: "", members: members)
    let signature = try await signer(CloudArrivalWire.indexSignatureMessage(subject: subject, request: unsigned))
    let answer = ArrivalIndexAnswer(requestId: unsigned.requestId, generation: try .init(1), descriptorHash: unsigned.descriptorHash,
      indexBundleIds: unsigned.indexBundleIds, inventory: inventory, createdBy: Self.device, signature: signature,
      members: members, publisherSignPublicJwk: publicKey, committedAt: 1000)
    let receiver = CloudArrivalReceiver(subject: subject, parts: source, trust: source, unlock: source,
      placement: Placement(directory: directory), disposition: { _ in absent ? .notOnThisDevice : .required })
    let index = try await receiver.readAccountCatalog(answer)
    // W7's descriptor read uses the same trusted service-author key as this source.
    await parts.setAuthor(publicKey)
    return .init(index: index, receiver: receiver, entries: entries, bundles: bundles)
  }

  private actor IndexBytes {
    var data = Data()
    func append(_ bytes: Data) { data.append(bytes) }
  }

  func testNestedAnswerFeedsCompatibleCompositionDiscoveryWithoutHTTP() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    let answer = try capability()
    guard case .available(let facts) = try await transport.arrivalUseCapabilityAnswer(answer) else { return XCTFail("Nested answer") }
    XCTAssertTrue(facts.storageEntitled)
    let composition = BackendArrivalComposition(transport: transport, current: { true })
    let state = try await composition.discover()
    XCTAssertEqual(state, .available(facts))
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
    await composition.stop()
  }

  func testAbsentNestedFieldPersistsLegacyWithoutFallbackProbe() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    let first = try await transport.arrivalUseCapabilityAnswer(.init(.object([.init("relay", .bool(true))])))
    let second = try await transport.capabilities()
    XCTAssertEqual(first, .legacy); XCTAssertEqual(second, .legacy)
    await expectFailure { _ = try await transport.background(.claim, body: self.claimBody()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testExplicitOffGateDoesNotReadCredentialsOrProbe() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http, enabled: false)
    await auth.changeAccount()
    let state = try await transport.arrivalUseCapabilityAnswer(capability())
    XCTAssertEqual(state, .disabled)
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testOffAndFreeNestedAnswersCannotAuthorizeBackgroundContent() async throws {
    // Expanded cases: 2 distinct service gates. A free account (no storage) sends no claim at all.
    let auth = try Auth(), http = HTTP(), free = try transport(auth: auth, http: http)
    _ = try await free.arrivalUseCapabilityAnswer(capability(enabled: true, entitled: false))
    await expectFailure { _ = try await free.background(.claim, body: self.claimBody()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
    // Sign in and everything comes (27 Nov, released path): with Arrival V2 off, the one account-wide claim is still
    // asked; the service's own switch answers it. Bundle content stays refused.
    let offAuth = try Auth(), offHTTP = HTTP(), off = try transport(auth: offAuth, http: offHTTP)
    _ = try await off.arrivalUseCapabilityAnswer(capability(enabled: false, entitled: true))
    _ = try? await off.background(.claim, body: self.claimBody())
    let sent = await offHTTP.requests
    XCTAssertEqual(sent.map { $0.url?.path }, ["/v1/arrival/background/claim"])
    await expectFailure { _ = try await off.readIndex(scope: "account", projectId: nil, generation: nil) }
    let after = await offHTTP.requests
    XCTAssertEqual(after.count, 1)
  }

  func testNullNestedArrivalInvalidatesPriorNegotiationWithoutProbe() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    _ = try await transport.arrivalUseCapabilityAnswer(capability())
    await expectFailure { _ = try await transport.arrivalUseCapabilityAnswer(.init(.object([.init("arrival", .null)]))) }
    let state = try await transport.capabilities()
    XCTAssertEqual(state, .disabled)
    await expectFailure { _ = try await transport.background(.claim, body: self.claimBody()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testNestedLimitsAndUnlockFactsRejectMalformedServiceAnswers() async throws {
    // Expanded cases: 8 independent malformed fields; no fallback HTTP in any case.
    let mutations: [(String, NativeRPCValue)] = [
      ("v", .number(1)), ("maxPartBytes", .string("15")), ("maxParts", .number(10001)),
      ("transfersPerDevice", .number(9)), ("transfersPerAccount", .number(33)),
      ("openUploadsPerDevice", .number(17)), ("controlBodyBytes", .number(4194305)),
      ("unlock", .object([.init("mode", .string("invented")), .init("epoch", .number(1)),
        .init("brainEpoch", .number(1)), .init("escrowReady", .bool(false)), .init("policyVersion", .string("0"))]))
    ]
    for (key, value) in mutations {
      let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
      let answer = try capability().raw
      let changed = answer.setting("arrival", answer["arrival"].setting(key, value))
      await expectFailure { _ = try await transport.arrivalUseCapabilityAnswer(.init(changed)) }
      let requests = await http.requests
      XCTAssertTrue(requests.isEmpty, key)
    }
  }

  func testWrongAccountCannotConsumeAnAuthenticatedNestedAnswer() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    await auth.changeAccount()
    await expectFailure { _ = try await transport.arrivalUseCapabilityAnswer(self.capability()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testExpiredAccountCannotConsumeNestedAnswer() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    await auth.expire()
    await expectFailure { _ = try await transport.arrivalUseCapabilityAnswer(self.capability()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testOldSeparateDiscoveryRemainsAvailableOnlyBeforeSharedAnswer() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    await http.set(.init(.object([.init("error", .object([.init("code", .string("not_found")),
      .init("retryable", .bool(false)), .init("requestId", .string(UUID().uuidString.lowercased()))]))])), status: 404)
    let first = try await transport.capabilities()
    XCTAssertEqual(first, .legacy)
    _ = try await transport.arrivalUseCapabilityAnswer(.init(.object([])))
    _ = try await transport.capabilities()
    let requests = await http.requests
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.url?.path, "/v1/arrival/capabilities")
  }

  private func claimBody() -> CloudValue {
    .init(.object([.init("requestId", .string(UUID().uuidString.lowercased())), .init("itemId", .string("owned-item")),
      .init("deviceId", .string(Self.device)), .init("definitionHash", .string(String(repeating: "a", count: 64))),
      .init("generation", .string("0"))]))
  }

  func testFourBackgroundRoutesUseExistingOriginUUIDAndSignedBody() async throws {
    // Expanded cases: 4 exact route mappings, including the hyphenated read.
    let cases: [(ArrivalBackgroundOperation, String)] = [(.claim, "claim"), (.renew, "renew"), (.isCurrent, "is-current"), (.release, "release")]
    for (operation, route) in cases {
      let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
      _ = try await transport.arrivalUseCapabilityAnswer(capability())
      let body: CloudValue
      switch operation {
      case .claim: body = claimBody()
      case .renew, .release, .isCurrent:
        let lease: NativeRPCValue = .object([.init("leaseId", .string(UUID().uuidString.lowercased())),
          .init("itemId", .string("owned-item")), .init("deviceId", .string(Self.device)),
          .init("requestId", .string(UUID().uuidString.lowercased())),
          .init("definitionHash", .string(String(repeating: "a", count: 64))), .init("fence", .string("7"))])
        var fields: [NativeRPCValue.Field] = [.init("requestId", .string(UUID().uuidString.lowercased())), .init("lease", lease)]
        if route != "is-current" { fields.append(.init("generation", .string("9"))) }
        body = .init(.object(fields))
      }
      _ = try await transport.background(operation, body: body)
      let requests = await http.requests
      let request = try XCTUnwrap(requests.first)
      XCTAssertEqual(requests.count, 1)
      XCTAssertEqual(request.url?.absoluteString, "https://arrival-g72.test/v1/arrival/background/" + route)
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "X-TD-Request"), body.raw["requestId"].string)
      XCTAssertEqual(request.value(forHTTPHeaderField: "X-TD-Device"), Self.device)
      XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
      XCTAssertEqual(try CloudArrivalWire.decode(CloudValue.self, from: XCTUnwrap(request.httpBody)), body)
    }
  }

  func testBackgroundGenerationConflictRetainsSafeCurrentGeneration() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    _ = try await transport.arrivalUseCapabilityAnswer(capability())
    let body = claimBody(), id = try XCTUnwrap(body.raw["requestId"].string)
    await http.set(.init(.object([.init("error", .object([.init("code", .string("generation_changed")),
      .init("requestId", .string(id)), .init("retryable", .bool(false)), .init("currentGeneration", .string("9007199254740993"))]))])), status: 409)
    do { _ = try await transport.background(.claim, body: body); XCTFail("Stale generation") }
    catch ArrivalFailure.remote(let status, let detail) {
      XCTAssertEqual(status, 409); XCTAssertEqual(detail.currentGeneration?.value, 9007199254740993)
      XCTAssertFalse(detail.retryable)
    }
    let requests = await http.requests
    XCTAssertEqual(requests.count, 1)
  }

  func testWrongBackgroundOperationReceiptIsRejected() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    _ = try await transport.arrivalUseCapabilityAnswer(capability())
    await http.set(.init(.object([.init("v", .number(2)), .init("requestId", .string(UUID().uuidString.lowercased()))])))
    await expectFailure { _ = try await transport.background(.release, body: self.claimBody()) }
  }

  func testRouteOffDuringProofSigningPreventsBackgroundDispatch() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http), gate = Gate()
    _ = try await transport.arrivalUseCapabilityAnswer(capability())
    await auth.gate(gate)
    let body = claimBody()
    let request = Task { try await transport.background(.claim, body: body) }
    await gate.wait()
    _ = try await transport.arrivalUseCapabilityAnswer(.init(.object([])))
    await gate.release()
    await expectFailure { _ = try await request.value }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testStoppedTransportNeverRediscoversOrDispatches() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    await transport.stop()
    await expectFailure { _ = try await transport.arrivalUseCapabilityAnswer(self.capability()) }
    await expectFailure { _ = try await transport.background(.release, body: self.claimBody()) }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  private func parts() throws -> Parts {
    Parts(key: try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation))
  }

  private func sample(_ bundle: ArrivalSealedBundle, direction: ArrivalTransferSample.Direction = .download,
    bytes: Int64? = nil, elapsed: UInt64 = 1_600_000_000) -> ArrivalTransferSample {
    .init(direction: direction, bundleId: bundle.descriptor.bundleId, partNumber: 1,
      bytes: bytes ?? Int64(bundle.ciphertext.count), elapsedNanoseconds: elapsed)
  }

  func testOneSignedReporterReceivesUploadAndDownloadIntermediateOriginalDenominators() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    await sink.record(sample(catalog.bundles[0], direction: .upload))
    await sink.record(sample(catalog.bundles[1]))
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let reports = journal.lock.withLock { journal.reports }
    let measured = reports.filter { $0.sample.transferredBytes.value > 0 }
    XCTAssertEqual(Set(measured.map(\.direction)), ["upload", "download"])
    XCTAssertEqual(measured.count, 2)
    for report in measured {
      let row = try XCTUnwrap(report.rows.first)
      XCTAssertNil(row.verifiedRoot)
      XCTAssertEqual(row.arrivedBytes.value, 0)
      XCTAssertEqual(row.arrivingBytes.value, catalog.index.inventory.bytes.value)
      XCTAssertEqual(row.arrivingItems.value, catalog.index.inventory.items.value)
      XCTAssertEqual(row.transferBytesTotal.value, Int64(catalog.bundles.reduce(0) { $0 + $1.ciphertext.count }))
      XCTAssertEqual(report.sample.activeMilliseconds, 1600)
      let key = try CloudSecretsCrypto.publicJWK(journal.key.publicKey.x963Representation)
      try CloudSecretsCrypto.verify(report.signature,
        bytes: BackendArrivalW7Progress.signingBytes(subject: Self.account, report: report), key: key)
    }
    XCTAssertEqual(Set(reports.map(\.reportSeq)).count, reports.count)
    XCTAssertTrue(FileManager.default.fileExists(atPath: journal.file.path))
    await sink.stop(); await owner.stopAndDrain()
  }

  func testTransferDoesNotVerifyUntilRealScratchPlacementReadback() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    for bundle in catalog.bundles { await sink.record(sample(bundle)) }
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let before = journal.lock.withLock { journal.reports.last }
    XCTAssertNil(before?.rows.first?.verifiedRoot)
    let result = try await catalog.receiver.receive(catalog.index)
    XCTAssertEqual(result.receipts.count, 2)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: result)
    let after = journal.lock.withLock { journal.reports.last }
    XCTAssertEqual(after?.rows.first?.verifiedRoot, catalog.index.inventory.kinds.first?.root)
    XCTAssertEqual(after?.rows.first?.arrivedBytes, catalog.index.inventory.bytes)
    XCTAssertEqual(after?.rows.first?.waitingItems, .zero)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testReplayedAcknowledgementNeverBecomesFreshRateEvidence() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    let event = sample(catalog.bundles[0])
    await sink.record(event); await sink.record(event)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    await sink.record(event)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let measured = journal.lock.withLock { journal.reports.filter { $0.sample.transferredBytes.value > 0 } }
    XCTAssertEqual(measured.count, 1)
    XCTAssertEqual(measured.first?.sample.transferredBytes.value, event.bytes)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testZeroBytesAndZeroElapsedNeverSupplyRateEvidence() async throws {
    // Expanded cases: zero bytes and zero elapsed, with distinct refusal causes.
    for zeroBytes in [true, false] {
      let journal = try Journal(); defer { try? journal.cleanup() }
      let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
      let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
      await sink.record(sample(catalog.bundles[0], bytes: zeroBytes ? 0 : nil, elapsed: zeroBytes ? 1000 : 0))
      try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
      let reports = journal.lock.withLock { journal.reports }
      XCTAssertTrue(reports.allSatisfy { $0.sample.transferredBytes == .zero && $0.sample.activeMilliseconds == 0 })
      XCTAssertTrue(reports.allSatisfy { $0.rows.first?.verifiedRoot == nil })
      await sink.stop(); await owner.stopAndDrain()
    }
  }

  func testCaptureAndCachedPlacementHaveNoInventedThroughput() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let result = try await catalog.receiver.receive(catalog.index)
    // No G54 event means cached/recovered acceptance is physical evidence only.
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: result)
    let reports = journal.lock.withLock { journal.reports }
    XCTAssertTrue(reports.allSatisfy { $0.sample.transferredBytes == .zero && $0.sample.activeMilliseconds == 0 })
    XCTAssertEqual(reports.last?.rows.first?.arrivedBytes, catalog.index.inventory.bytes)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testPrePublicationSampleWaitsForMatchingSignedMembership() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await sink.record(sample(catalog.bundles[0], direction: .upload))
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let measured = journal.lock.withLock { journal.reports.filter { $0.sample.transferredBytes.value > 0 } }
    XCTAssertEqual(measured.count, 1)
    XCTAssertEqual(measured.first?.generation, catalog.index.generation)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testUnknownBundleCannotChangeCurrentRowsOrRate() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await sink.record(.init(direction: .download, bundleId: UUID().uuidString.lowercased(), partNumber: 1, bytes: 4000, elapsedNanoseconds: 1000))
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let reports = journal.lock.withLock { journal.reports }
    XCTAssertTrue(reports.allSatisfy { $0.sample.transferredBytes == .zero })
    XCTAssertEqual(reports.last?.rows.first?.transferBytesDone, .zero)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testWrongCiphertextLengthCannotUseSignedPartIdentity() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await sink.record(sample(catalog.bundles[0], bytes: 1))
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertTrue(journal.lock.withLock { journal.reports.isEmpty })
    await sink.stop(); await owner.stopAndDrain()
  }

  func testWrongAccountIndexRefusesBeforeJournalOrDescriptorRead() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory,
      subject: "10720000-0000-4000-8000-000000000098")
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testWrongGenerationCannotAttachSamplesToAnotherPublication() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await expectFailure { try await sink.report(generation: .init(2), index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testIncompleteSignedScanCannotReportTrueZero() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 0, complete: false)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testTrueZeroRequiresCompletedReceivePassAndKeepsSignedRoot() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 0)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    XCTAssertNil(journal.lock.withLock { journal.reports.last?.rows.first?.verifiedRoot })
    let result = try await catalog.receiver.receive(catalog.index)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: result)
    XCTAssertEqual(journal.lock.withLock { journal.reports.last?.rows.first?.verifiedRoot }, catalog.index.inventory.kinds.first?.root)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testIntentionalAbsenceIsSatisfiedWithoutPhysicalBytesOrUpload() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, absent: true)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    let result = try await catalog.receiver.receive(catalog.index)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: result)
    let row = try XCTUnwrap(journal.lock.withLock { journal.reports.last?.rows.first })
    XCTAssertNil(row.verifiedRoot); XCTAssertEqual(row.arrivedBytes, .zero)
    XCTAssertEqual(row.localAbsence?.bytes, catalog.index.inventory.bytes)
    XCTAssertEqual(row.localAbsence?.verified, true)
    XCTAssertEqual(journal.lock.withLock { Set(journal.reports.map(\.direction)) }, ["download"])
    await sink.stop(); await owner.stopAndDrain()
  }

  func testWrongOriginalReceiptNeverBecomesPartialPlacement() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    let result = ArrivalReceiveResult(receipts: [.init(recordId: "unknown-original", versionId: Self.original,
      rawSha256: String(repeating: "a", count: 64))], retained: [], retryParts: [])
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: result) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testAccountCancellationDuringSignPreventsFinalJournalCommit() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), gate = Gate()
    journal.lock.withLock { journal.signGate = gate }
    let reporting = Task { try await owner.report(generation: .init(1), rows: []) }
    await gate.wait(); journal.lifetime.invalidate(); await gate.release()
    await expectFailure { try await reporting.value }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: journal.file.path))
    await owner.stopAndDrain()
  }

  func testAttachmentStopDuringSignPreventsCommitWithAccountStillActive() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), gate = Gate()
    journal.lock.withLock { journal.signGate = gate }
    let reporting = Task { try await owner.report(generation: .init(1), rows: []) }
    await gate.wait(); await owner.stop(); await gate.release()
    await expectFailure { try await reporting.value }
    XCTAssertTrue(journal.lifetime.isActive)
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await owner.stopAndDrain()
  }

  func testFailedSignedDeliveryRetainsExactBatchForRestart() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts)
    journal.lock.withLock { journal.failSubmit = true }
    await expectFailure { try await owner.report(generation: .init(1), rows: []) }
    let saved = try Data(contentsOf: journal.file)
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: saved)
    let request = raw.raw["pending"].elements?.first?["requestId"].string
    XCTAssertNotNil(request)
    await owner.stopAndDrain()
    journal.lock.withLock { journal.failSubmit = false }
    let restarted = journal.owner(parts: parts)
    try await restarted.report(generation: .init(1), rows: [])
    XCTAssertEqual(journal.lock.withLock { journal.reports.first?.requestId }, request)
    await restarted.stopAndDrain()
  }

  func testWrongServiceAcknowledgementLeavesPendingEvidence() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts)
    journal.lock.withLock { journal.wrongReceipt = true }
    await expectFailure { try await owner.report(generation: .init(1), rows: []) }
    let raw = try CloudArrivalWire.decode(CloudValue.self, from: Data(contentsOf: journal.file))
    XCTAssertEqual(raw.raw["pending"].elements?.count, 1)
    await owner.stopAndDrain()
  }

  private func page(presence: ArrivalPresence? = .init(observedAt: 1000, stale: false)) throws -> CloudArrivalProgress.Page {
    let root = String(repeating: "b", count: 64)
    let counts = try ArrivalProgressCounts(items: .init(1), bytes: .init(7), arrivedItems: .init(1), arrivedBytes: .init(7),
      arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero,
      transferBytesDone: .zero, transferBytesTotal: .zero, etaSeconds: nil)
    let row = try ArrivalProgressSnapshotRow(kind: "memory", projectId: nil, targetRoot: root, verifiedRoot: root,
      items: .init(1), bytes: .init(7), arrivedItems: .init(1), arrivedBytes: .init(7),
      arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero,
      transferBytesDone: .zero, transferBytesTotal: .zero, state: "here", reason: "", neededBytes: nil, etaSeconds: nil, verifiedAt: 1000)
    let device = try ArrivalProgressDevice(deviceId: Self.device, mode: "full", generation: .init(1), verified: true,
      remainingBytes: .zero, lastReportAt: 1000, requiredSetComplete: true, presence: presence)
    return try .init(snapshot: .init(requestId: UUID().uuidString.lowercased(), generation: .init(1), asOf: 2000,
      catalogComplete: true, deviceId: Self.device, mode: "full", totals: counts, rows: [row], devices: [device],
      nextCursor: nil, requiredSetComplete: true, presence: presence))
  }

  func testStaleAndUnknownPresenceCannotBecomeCurrentPhysicalOrRequiredState() throws {
    // Expanded cases: stale signed presence and no service presence evidence.
    for presence: ArrivalPresence? in [.init(observedAt: 1000, stale: true), nil] {
      let model = try CloudArrivalProgress.reduce([page(presence: presence)])
      XCTAssertEqual(model.state, .waiting)
      XCTAssertEqual(model.kinds.first?.state, .waiting)
      XCTAssertEqual(model.devices.first?.state, .checking)
      XCTAssertNotEqual(model.title, "Here")
      XCTAssertEqual(try model.projects(kind: "memory").first?.state, .waiting)
      XCTAssertNil(model.totals.etaSeconds)
      XCTAssertEqual(model.totals.arrivedBytes.value, 7, "Retain timestamped physical evidence without inventing freshness")
    }
  }

  func testFreshServicePresencePreservesVerifiedRowsAndUnknownETA() throws {
    let model = try CloudArrivalProgress.reduce([page()])
    XCTAssertEqual(model.state, .here)
    XCTAssertEqual(model.kinds.first?.state, .here)
    XCTAssertEqual(model.devices.first?.state, .here)
    XCTAssertNil(model.totals.etaSeconds)
  }

  private func call(_ id: String, cancellation: BackendMCPCancellation = .init()) -> BackendMCPCallContext {
    .init(sessionID: "synthetic-session", machineID: "synthetic-machine", projectRoot: nil, attended: true,
      allowedTools: [id], allowedTiers: [.read, .act], cancellation: cancellation)
  }

  private func access(journal: Journal, rpc: NativeRPCContext,
    authorize: @escaping @Sendable () -> Void = {}) -> BackendDeckToolsAppAccess {
    .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, value in value }, session: { _, _ in .null },
      runnableProject: { _, value in value }, rpc: { _ in rpc }, authorize: { _, _, _, _, _, _ in authorize() },
      record: { _, _, _, _ in })
  }

  func testQ1RestrictedProgressRefusesBeforeLabelResolutionAndWholeAccountFetch() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "original")
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc), requireUnrestricted: { _ in throw Fault.denied },
      perform: { _, _ in throw Fault.denied })
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    await expectFailure { _ = try await tool.handler(self.call(tool.id), .object([.init("device", .string("Named computer"))])) }
    XCTAssertEqual(journal.lock.withLock { journal.labels }, 0)
    XCTAssertEqual(journal.lock.withLock { journal.fetches }, 0)
    await owner.stopAndDrain()
  }

  func testScopedDiscoveryDelegatesActualOwnerWithoutAccountProgressRead() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "registered-owner")
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc), requireUnrestricted: { _ in throw Fault.denied },
      perform: { _, _ in throw Fault.denied }, callerScope: { _, _ in
        .init(subject: Self.account, revision: "registered-project-cut", rpc: rpc, projects: ["owned-project"], folders: nil, providers: nil)
      }, discoveryRead: { id, actual in
        guard id == "cloud.arrival.projects", actual.requestID == rpc.requestID else { throw Fault.denied }
        // The injected owner reads its already-granted registered partition only.
        return .object([.init("projects", .array([.string("Owned project")]))])
      })
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.projects" })
    let result = try await tool.handler(call(tool.id), .object([]))
    XCTAssertEqual(result.structuredContent?["projects"].elements?.count, 1)
    XCTAssertEqual(journal.lock.withLock { journal.fetches }, 0)
    XCTAssertEqual(journal.lock.withLock { journal.labels }, 0)
    await owner.stopAndDrain()
  }

  func testApprovedActionCarriesOriginalRPC() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "original-action")
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc), requireUnrestricted: { _ in }, perform: { _, actual in
      journal.lock.withLock { journal.actions.append(actual) }
    })
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.provider_sign_in" })
    _ = try await tool.handler(call(tool.id), .object([.init("provider", .string("provider-owned"))]))
    XCTAssertEqual(journal.lock.withLock { journal.actions.first?.requestID }, rpc.requestID)
    XCTAssertEqual(journal.lock.withLock { journal.actions.first?.ownerID }, rpc.ownerID)
    await owner.stopAndDrain()
  }

  private final class Grant: @unchecked Sendable {
    let lock = NSLock()
    var revoked = false
  }

  func testGrantRevocationDuringApprovalPreventsOriginalAction() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), grant = Grant()
    let rpc = NativeRPCContext(caller: .page, ownerID: "original-action")
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc,
      authorize: { grant.lock.withLock { grant.revoked = true } }), requireUnrestricted: { _ in }, perform: { _, actual in
        journal.lock.withLock { journal.actions.append(actual) }
      }, callerScope: { _, _ in
        .init(subject: Self.account, revision: grant.lock.withLock { grant.revoked ? "revoked" : "initial" }, rpc: rpc,
          projects: nil, folders: nil, providers: nil)
      }, discoveryRead: nil)
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.provider_sign_in" })
    await expectFailure { _ = try await tool.handler(self.call(tool.id), .object([.init("provider", .string("owned"))])) }
    XCTAssertTrue(journal.lock.withLock { journal.actions.isEmpty })
    await owner.stopAndDrain()
  }

  func testForeignScopeCannotReadThisAccountEvenWhenUnrestricted() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "foreign")
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc), requireUnrestricted: { _ in }, perform: { _, _ in },
      callerScope: { _, _ in .init(subject: "other-account", revision: "unrestricted", rpc: rpc, projects: nil, folders: nil, providers: nil) },
      discoveryRead: nil)
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    await expectFailure { _ = try await tool.handler(self.call(tool.id), .object([])) }
    XCTAssertEqual(journal.lock.withLock { journal.fetches }, 0)
    await owner.stopAndDrain()
  }

  func testNoAIToolCanReachBinOrManualTakeover() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "ai")
    let access = access(journal: journal, rpc: rpc)
    let tools = try owner.tools(access: access, requireUnrestricted: { _ in }, perform: { _, actual in
      journal.lock.withLock { journal.actions.append(actual) }
    })
    XCTAssertFalse(tools.contains { $0.id.lowercased().contains("bin") || $0.id == "cloud.arrival.run_here" })
    let stale = try BackendMCPTool(id: "cloud.arrival.run_here", wireName: "cloud_arrival_run_here", description: "Old handle",
      inputSchema: .object([]), tier: .act)
    await expectFailure {
      _ = try await BackendArrivalProgressTools.invoke(spec: stale, arguments: .object([]),
        context: self.call(stale.id), access: access, ports: .none)
    }
    XCTAssertTrue(journal.lock.withLock { journal.actions.isEmpty })
    XCTAssertEqual(journal.lock.withLock { journal.fetches }, 0)
    await owner.stopAndDrain()
  }

  func testCancelledToolCannotReadOrAct() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts), rpc = NativeRPCContext(caller: .page, ownerID: "cancelled")
    let cancellation = BackendMCPCancellation(); cancellation.cancel()
    let tools = try owner.tools(access: access(journal: journal, rpc: rpc), requireUnrestricted: { _ in }, perform: { _, actual in
      journal.lock.withLock { journal.actions.append(actual) }
    })
    let tool = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.status" })
    await expectFailure { _ = try await tool.handler(self.call(tool.id, cancellation: cancellation), .object([])) }
    XCTAssertEqual(journal.lock.withLock { journal.fetches }, 0)
    XCTAssertTrue(journal.lock.withLock { journal.actions.isEmpty })
    await owner.stopAndDrain()
  }

  func testNativePresentationDrainsItsRefreshAndOldStopPreservesNewBinding() async throws {
    let first = try Journal(), second = try Journal()
    defer { try? first.cleanup(); try? second.cleanup() }
    let parts = try parts(), oldOwner = first.owner(parts: parts), newOwner = second.owner(parts: parts)
    let fresh = try page()
    first.lock.withLock { first.pages = [fresh] }
    second.lock.withLock { second.pages = [fresh] }
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let old = NativeArrivalW7ProgressBinding(progress: oldOwner, check: { try first.lifetime.check() },
      localContext: { NativeRPCContext(caller: .nativeApp, ownerID: "old") }, perform: { _, _ in }, store: store, presentation: presentation)
    let new = NativeArrivalW7ProgressBinding(progress: newOwner, check: { try second.lifetime.check() },
      localContext: { NativeRPCContext(caller: .nativeApp, ownerID: "new") }, perform: { _, _ in }, store: store, presentation: presentation)
    try await old.start(); try await new.start()
    let active = store.page
    await old.stopAndDrain()
    XCTAssertTrue(store.page === active)
    await new.stopAndDrain()
    XCTAssertFalse(store.attached)
    XCTAssertNil(store.model)
    await oldOwner.stopAndDrain(); await newOwner.stopAndDrain()
  }

  func testStoppedSampleProjectionCannotDetachNewReporterOrWriteMoreEvidence() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let old = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: old, lifetime: journal.lifetime)
    await sink.stop(); await old.stopAndDrain()
    await sink.record(sample(catalog.bundles[0]))
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    XCTAssertTrue(journal.lifetime.isActive)
    let current = journal.owner(parts: parts)
    try await current.report(generation: catalog.index.generation, rows: [])
    XCTAssertEqual(journal.lock.withLock { journal.reports.count }, 1)
    await current.stopAndDrain()
  }

  func testOffDuringSigningAndAccountReplacementCannotDispatchOldProof() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http), gate = Gate()
    _ = try await transport.arrivalUseCapabilityAnswer(capability())
    await auth.gate(gate)
    let body = claimBody()
    let request = Task { try await transport.background(.renew, body: body) }
    await gate.wait(); await auth.changeAccount(); await gate.release()
    await expectFailure { _ = try await request.value }
    let requests = await http.requests
    XCTAssertTrue(requests.isEmpty)
  }

  func testOriginalRecoveryPublicKeyIsEd25519AndNotADeviceP256Key() async throws {
    let auth = try Auth(), http = HTTP(), transport = try transport(auth: auth, http: http)
    let key = Curve25519.Signing.PrivateKey()
    let recovery: NativeRPCValue = .object([.init("vaultVersion", .string("17")), .init("recoveryVersion", .string("2")),
      .init("recoveryWords", .bool(false)), .init("recoveryPublicJwk", .object([.init("kty", .string("OKP")),
        .init("crv", .string("Ed25519")), .init("x", .string(CloudSecretsCrypto.encode(key.publicKey.rawRepresentation)))]))])
    let answer = try capability().raw
    let arrival = answer["arrival"].setting("unlock", answer["arrival"]["unlock"].setting("recovery", recovery))
    let state = try await transport.arrivalUseCapabilityAnswer(.init(answer.setting("arrival", arrival)))
    guard case .available(let capability) = state else { return XCTFail("Valid recovery facts refused") }
    XCTAssertEqual(capability.unlock.recovery?.vaultVersion.value, 17)
    XCTAssertEqual(capability.unlock.recovery?.recoveryPublicJwk?.crv, "Ed25519")
    let escrow = await transport.hasEscrowCapability()
    XCTAssertFalse(escrow)
  }

  func testUnavailableDescriptorOwnerDoesNotBecomeCompleteEmptyTransferLayout() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = BackendArrivalW7Progress(subject: Self.account, deviceId: Self.device, lifetime: journal.lifetime,
      ports: .init(check: {}, fetch: { _, _, _ in throw Fault.unavailable }, presentation: { _ in .init() },
        sign: { _ in throw Fault.unavailable }, submit: { _ in throw Fault.unavailable }, save: { _ in throw Fault.denied }, load: { nil }))
    let sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testStopCancelsAndDrainsItsInFlightDescriptorPreparation() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1), gate = Gate()
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await parts.pauseDescriptors(gate)
    let preparation = Task { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    await gate.wait()
    let stopping = Task { await sink.stop() }
    await gate.waitForCancellation()
    await gate.release(); await stopping.value
    await expectFailure { try await preparation.value }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await owner.stopAndDrain()
  }

  func testPrePlacementReplayDoesNotRegressAlreadyVerifiedPhysicalEvidence() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    let received = try await catalog.receiver.receive(catalog.index)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: received)
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let reports = journal.lock.withLock { journal.reports }
    XCTAssertTrue(reports.allSatisfy { $0.rows.first?.verifiedRoot == catalog.index.inventory.kinds.first?.root })
    await sink.stop(); await owner.stopAndDrain()
  }

  func testMeasuredSampleIsCountedOnceAcrossAllReportPages() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), owner = journal.owner(parts: parts)
    let rows = (0..<201).map { number in
      ArrivalProgressRow(kind: "memory", projectId: "project-\(number)", targetRoot: String(repeating: "a", count: 64),
        verifiedRoot: nil, arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
        waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero)
    }
    try await owner.measuredReport(generation: .init(1), rows: rows, direction: "upload",
      sample: .init(at: 1500, transferredBytes: .init(4096), activeMilliseconds: 1000))
    let reports = journal.lock.withLock { journal.reports }
    XCTAssertEqual(reports.map { $0.rows.count }, [200, 1])
    XCTAssertEqual(reports.reduce(0) { $0 + $1.sample.transferredBytes.value }, 4096)
    XCTAssertEqual(reports.reduce(0) { $0 + $1.sample.activeMilliseconds }, 1000)
    await owner.stopAndDrain()
  }

  func testTransferAndOriginalCounterOverflowRefusesBeforeSigning() throws {
    XCTAssertThrowsError(try BackendArrivalTransferEvidence.add(Int64.max, 1))
    let row = ArrivalProgressRow(kind: "memory", projectId: nil, targetRoot: String(repeating: "a", count: 64),
      verifiedRoot: nil, arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
      waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero)
    // Expanded cases: overflow inside one partition and across disjoint partitions.
    for secondKind in ["memory", "keys"] {
      let evidence = BackendArrivalTransferEvidence(generation: .zero, root: String(repeating: "b", count: 64), rows: [row], parts: [
        .init(bundleId: "a", partNumber: 1): .init(partition: .init("memory", nil), bytes: Int64.max),
        .init(bundleId: "b", partNumber: 1): .init(partition: .init(secondKind, nil), bytes: 1)])
      XCTAssertThrowsError(try evidence.rows(direction: "download", transferred: [:]))
    }
  }

  func testProtectedWaitingKeepsWholeAccountDenominatorBesideOrdinaryPlacement() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let ordinary = try XCTUnwrap(catalog.entries.first)
    let protected = ArrivalEntry(kind: "keys", recordId: "opaque-protected-original", projectId: nil, rootId: nil,
      versionId: Self.original, parents: [], originDeviceId: Self.device, modifiedAt: 1000, storageClass: .secrets,
      keyEpoch: 1, platforms: [.macos], payloadType: "opaque-protected-reference", payload: .init(.object([])),
      rawBytes: try .init(8192), rawSha256: String(repeating: "c", count: 64), slices: [])
    let inventory = try CloudArrivalAccountCatalog.inventory([ordinary, protected], expectedKinds: ["memory", "keys"], complete: true)
    let received = try await catalog.receiver.receive(catalog.index)
    let rows = try BackendArrivalTransferEvidence.physicalRows(inventory: inventory, entries: [ordinary], result: received,
      unavailable: [.init("keys", nil)])
    XCTAssertEqual(rows.count, 2)
    XCTAssertEqual(rows.reduce(0) { $0 + $1.arrivedBytes.value + $1.waitingBytes.value }, inventory.bytes.value)
    let keys = try XCTUnwrap(rows.first { $0.kind == "keys" })
    XCTAssertEqual(keys.waitingBytes.value, 8192); XCTAssertEqual(keys.reason, "keys"); XCTAssertNil(keys.verifiedRoot)
    XCTAssertEqual(rows.first { $0.kind == "memory" }?.arrivedBytes, ordinary.rawBytes)
  }

  func testWrongDescriptorAuthorCannotTurnAnInputHashIntoTransferProof() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let wrongKey = try CloudSecretsCrypto.publicJWK(P256.Signing.PrivateKey().publicKey.x963Representation)
    await parts.setAuthor(wrongKey)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await sink.record(sample(catalog.bundles[0]))
    await expectFailure { try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil) }
    XCTAssertEqual(journal.lock.withLock { journal.saves }, 0)
    await sink.stop(); await owner.stopAndDrain()
  }

  func testPositiveSubMillisecondTransferRoundsTimeConservatively() async throws {
    let journal = try Journal(); defer { try? journal.cleanup() }
    let parts = try parts(), catalog = try await catalog(parts: parts, directory: journal.directory, count: 1)
    let owner = journal.owner(parts: parts), sink = BackendArrivalTransferSamples(reporter: owner, lifetime: journal.lifetime)
    await sink.record(sample(catalog.bundles[0], elapsed: 1))
    try await sink.report(generation: catalog.index.generation, index: catalog.index, result: nil)
    let measured = journal.lock.withLock { journal.reports.first { $0.sample.transferredBytes.value > 0 } }
    XCTAssertEqual(measured?.sample.activeMilliseconds, 1)
    XCTAssertEqual(measured?.sample.transferredBytes.value, Int64(catalog.bundles[0].ciphertext.count))
    await sink.stop(); await owner.stopAndDrain()
  }
}
