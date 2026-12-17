import CryptoKit
import Foundation
import Synchronization
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Source-only: synthetic service/keys around the real publication journal, receiver and keeper.
final class ArrivalG7Tests: XCTestCase, @unchecked Sendable {
  private static let subject = "71000000-0000-4000-8000-000000000001"
  private static let otherSubject = "71000000-0000-4000-8000-000000000002"
  private static let device = "72000000-0000-4000-8000-000000000001"
  private static let rootKey = Data(repeating: 71, count: 32)
  private enum Fault: Error { case crash, offline }
  private final class Flags: Sendable {
    let current = Mutex(true)
    let exhaustive = Mutex(true)
    let manualReads = Mutex(0)
  }
  private actor Gate {
    private var entered = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true
      for waiter in enterWaiters { waiter.resume() }
      enterWaiters.removeAll()
      await withCheckedContinuation { releaseWaiter = $0 }
    }
    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { enterWaiters.append($0) }
    }
    func release() { releaseWaiter?.resume(); releaseWaiter = nil }
  }
  private actor Bytes {
    var data = Data()
    func append(_ bytes: Data) { data.append(bytes) }
  }
  private actor Parts: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    var objects: [String: (ArrivalDescriptorAnswer, [Int: Data])] = [:]
    func store(_ descriptor: ArrivalDescriptor, key: CloudPublicJWK, parts: [Int: Data]) throws {
      objects[descriptor.bundleId] = (try .init(requestId: UUID().uuidString.lowercased(),
        descriptorHash: CloudArrivalWire.descriptorHash(descriptor), descriptor: descriptor, authorSignPublicJwk: key), parts)
    }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard let value = objects[bundleId] else { throw ArrivalFailure.unavailable }; return value.0
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data {
      guard let bytes = objects[descriptor.bundleId]?.1[partNumber] else { throw ArrivalFailure.unavailable }; return bytes
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw ArrivalFailure.unavailable }
      return ArrivalG7Tests.rootKey
    }
  }
  private struct NoPlacement: ArrivalPlacementPort {
    func stage(entry: ArrivalEntry) throws { throw Fault.crash }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws { throw Fault.crash }
    func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt { throw Fault.crash }
    func abandon(entry: ArrivalEntry) {}
  }
  private actor Service {
    let key = P256.Signing.PrivateKey()
    let parts = Parts()
    var head: ArrivalVerifiedIndex?
    var history: [Int64: ArrivalVerifiedIndex] = [:]
    var receipts: [String: (ArrivalPublishIndexRequest, ArrivalIndexPublished)] = [:]
    var requests: [ArrivalPublishIndexRequest] = []
    var sealedEntries: [String: [ArrivalEntry]] = [:]
    var seals = 0
    var loseReply = false
    var rejectReplay = false
    var afterAcceptance: (@Sendable () -> Void)?
    var sealGate: Gate?
    var obsoleteRequestId: String?
    var cutSeen = false
    var classAnswer: ArrivalIndexAnswer?
    var protectedReferences: [ArrivalEntry] = []
    var protectedMembers: [ArrivalIndexMember] = []
    var dropProtectedMember = false
    func sign(_ bytes: Data) throws -> String { CloudSecretsCrypto.encode(try key.signature(for: bytes).rawRepresentation) }
    func receiver() -> CloudArrivalReceiver {
      CloudArrivalReceiver(subject: ArrivalG7Tests.subject, parts: parts, trust: parts, unlock: Unlock(), placement: NoPlacement())
    }
    func seal(_ entries: [ArrivalEntry], inventory: ArrivalInventory, generation: ArrivalCounter,
      parent: ArrivalCounter) async throws -> BackendArrivalCatalogPublisher.Sealed {
      seals += 1
      cutSeen = BackendArrivalCatalogPublisher.currentClassCut != nil
      if let sealGate { await sealGate.pause() }
      let header = ArrivalIndexHeader(projectId: nil, generation: generation, parentGenerations: [parent], scanComplete: true,
        kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
      var stream = try CloudArrivalWire.encode(header) + Data([10])
      if protectedReferences.isEmpty {
        for entry in CloudArrivalAccountCatalog.ordered(entries) { stream += try CloudArrivalWire.encode(entry) + Data([10]) }
      } else {
        let encoded = Bytes()
        try await ArrivalCatalogClassCodec.encode(ordinaryEntries: entries.filter { $0.storageClass == .brain },
          protectedReferenceEntries: entries.filter { $0.storageClass == .secrets }, emit: { await encoded.append($0) })
        stream += await encoded.data
      }
      let payload = stream, sink = Bytes(), signer = key
      let descriptor = try await CloudArrivalBundle(context: .init(subject: ArrivalG7Tests.subject,
        projectId: nil, kind: "catalog", storageClass: .brain, keyEpoch: 1, createdBy: ArrivalG7Tests.device,
        createdAt: 100, format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: ArrivalG7Tests.rootKey,
          signer: { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) }, read: { offset, maximum in
            guard offset < payload.count else { return Data() }
            return payload.subdata(in: Int(offset)..<min(payload.count, Int(offset) + maximum))
          }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine, emit: { _, bytes in await sink.append(bytes) })
      let bytes = await sink.data
      try await parts.store(descriptor, key: CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation), parts: [1: bytes])
      let hash = try CloudArrivalWire.descriptorHash(descriptor)
      sealedEntries[hash] = entries
      return .init(descriptorHash: hash, indexBundleIds: [descriptor.bundleId], members: dropProtectedMember ? [] : protectedMembers)
    }
    func publish(_ request: ArrivalPublishIndexRequest) async throws -> ArrivalIndexPublished {
      requests.append(request)
      if request.requestId == obsoleteRequestId {
        throw ArrivalFailure.remote(status: 404, detail: .init(code: "not_found", retryable: false, requestId: request.requestId))
      }
      if let saved = receipts[request.requestId] {
        if rejectReplay { throw ArrivalFailure.remote(status: 404, detail: .init(code: "not_found", retryable: false, requestId: request.requestId)) }
        guard saved.0 == request else { throw ArrivalFailure.identityMismatch }
        return saved.1
      }
      guard request.parentGeneration == (classAnswer?.generation ?? head?.generation ?? .zero) else {
        throw ArrivalFailure.remote(status: 409, detail: .init(code: "generation_changed", retryable: false,
          requestId: request.requestId, currentGeneration: head?.generation))
      }
      try CloudSecretsCrypto.verify(request.signature,
        bytes: CloudArrivalWire.indexSignatureMessage(subject: ArrivalG7Tests.subject, request: request),
        key: CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation))
      let generation = try ArrivalCounter(request.parentGeneration.value + 1)
      let receipt = ArrivalIndexPublished(requestId: request.requestId, generation: generation,
        parentGeneration: request.parentGeneration, descriptorHash: request.descriptorHash, inventory: request.inventory,
        sequence: try .init(100 + generation.value), committedAt: 5_000 + generation.value)
      let answer = ArrivalIndexAnswer(requestId: request.requestId, generation: generation, descriptorHash: request.descriptorHash,
        indexBundleIds: request.indexBundleIds, inventory: request.inventory, createdBy: ArrivalG7Tests.device,
        signature: request.signature, members: request.members, deleteIntent: request.deleteIntent,
        publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation), committedAt: receipt.committedAt)
      if protectedReferences.isEmpty {
        let verified = try await receiver().readAccountCatalog(answer)
        head = verified; history[generation.value] = verified
      } else {
        _ = try await receiver().readCatalogClassCut(answer)
        classAnswer = answer
      }
      receipts[request.requestId] = (request, receipt)
      afterAcceptance?()
      if loseReply { loseReply = false; throw Fault.offline }
      return receipt
    }
    func seed(_ entries: [ArrivalEntry]) async throws {
      let inventory = try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: Set(entries.map(\.kind)), complete: true)
      let parent = head?.generation ?? .zero
      let sealed = try await seal(entries, inventory: inventory, generation: .init(parent.value + 1), parent: parent)
      let requestId = UUID().uuidString.lowercased()
      let draft = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: parent,
        descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds, inventory: inventory, signature: "", members: sealed.members)
      let request = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: parent,
        descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds, inventory: inventory,
        signature: try sign(CloudArrivalWire.indexSignatureMessage(subject: ArrivalG7Tests.subject, request: draft)), members: sealed.members)
      _ = try await publish(request)
    }
    func seedProtected(_ ordinary: ArrivalEntry) async throws -> ArrivalEntry {
      let content = Data("synthetic protected original".utf8), recordId = UUID().uuidString.lowercased(), versionId = UUID().uuidString.lowercased()
      let hash = CloudSyncBytes.hash(content), length = try ArrivalCounter(Int64(content.count)), signer = key
      let bundle = try await CloudArrivalBundle(context: .init(subject: ArrivalG7Tests.subject, projectId: nil, kind: "keys",
        storageClass: .secrets, keyEpoch: 1, createdBy: ArrivalG7Tests.device, createdAt: 100)).seal(
          manifest: [.init(entryId: recordId, versionId: versionId, fileOffset: .zero, partOffset: .zero, length: length, sha256: hash)],
          rootKey: Data(repeating: 72, count: 32), signer: { CloudSecretsCrypto.encode(try signer.signature(for: $0).rawRepresentation) },
          read: { offset, maximum in content.subdata(in: Int(offset)..<min(content.count, Int(offset) + maximum)) })
      try await parts.store(bundle.descriptor, key: CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation), parts: [1: bundle.ciphertext])
      // No path or inline secret field. The actual declared codec defines its on-wire reference form.
      let reference = ArrivalEntry(kind: "keys", recordId: recordId, projectId: nil, rootId: nil, versionId: versionId, parents: [],
        originDeviceId: ArrivalG7Tests.device, modifiedAt: 100, storageClass: .secrets, keyEpoch: 1, platforms: [.macos],
        payloadType: "opaque-file", payload: CloudValue(.object([])), rawBytes: length, rawSha256: hash,
        slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero, length: length, sha256: hash)])
      protectedReferences = [reference]
      protectedMembers = [try .init(bundleId: bundle.descriptor.bundleId, descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor))]
      try await seed([ordinary, reference])
      return reference
    }
    func classCut() async throws -> ArrivalCatalogClassCut? {
      guard let answer = classAnswer ?? head?.publication else { return nil }
      return try await receiver().readCatalogClassCut(answer)
    }
    func measureClassCut(_ entries: [ArrivalEntry], kinds: Set<String>) throws -> ArrivalInventory {
      guard BackendArrivalCatalogPublisher.currentClassCut != nil else { throw ArrivalFailure.unavailable }
      return try CloudArrivalAccountCatalog.inventory(entries, expectedKinds: kinds, complete: true)
    }
    func setDropProtectedMember() { dropProtectedMember = true }
    func generation(_ requested: ArrivalCounter?) throws -> BackendArrivalW8Delete.Generation {
      let index: ArrivalVerifiedIndex?
      if let requested { index = history[requested.value] } else { index = head }
      guard let index, let answer = index.publication else { throw ArrivalFailure.unavailable }
      return try .init(answer: answer, verified: index)
    }
    func recovery(_ pending: BackendArrivalCatalogPublisher.Pending) throws -> ArrivalE1PublicationResolution {
      guard let saved = receipts[pending.request.requestId], saved.0 == pending.request else { return .uncommitted }
      return .committed(saved.1)
    }
    func setLoseReply() { loseReply = true }
    func setRejectReplay() { rejectReplay = true }
    func setAfterAcceptance(_ callback: @escaping @Sendable () -> Void) { afterAcceptance = callback }
    func setObsolete(_ id: String) { obsoleteRequestId = id }
    func setSealGate(_ gate: Gate) { sealGate = gate }
  }

  /// Test adapter uses the actual SQLite keeper/action transactions. No production supplier is replaced.
  private actor Keeper: BackendArrivalW8DeleteWriter {
    let root: URL
    let keeper: BackendCloudVersionKeeper
    var failAfterRecord = false
    var recordGate: Gate?
    var recordWrites = 0
    var finished = 0
    init(root: URL) { self.root = root; keeper = BackendCloudVersionKeeper(root: root) }
    func state() throws -> CloudDeleteState { try CloudDeleteState(files: keeper.database(), arrivalScope: ArrivalG7Tests.subject) }
    func prepare(_ pending: BackendArrivalW8Delete.PendingPublication, originals: [ArrivalEntry]) throws {
      try keeper.arrivalRetain(action: BackendArrivalB9KeeperTransactions.actionIdentity(pending), itemKey: "memory:note", kind: "memory", content: Data())
      let state = try state()
      try state.arrivalPrepare(pending, expected: originals)
      try state.arrivalApplied(pending)
    }
    func setFailAfterRecord() { failAfterRecord = true }
    func setRecordGate(_ gate: Gate) { recordGate = gate }
    func actions() throws -> [BackendArrivalW8Delete.PendingPublication] {
      try state().arrivalActions().filter { $0.receipt == nil }.map(\.pending)
    }
    func arrivalW8Perform(_ action: BackendArrivalW8Delete.OwnerAction,
      lease: BackendArrivalW8Delete.Lease) async throws -> BackendArrivalW8Delete.OwnerAnswer {
      if case .recordPublication = action, let recordGate { await recordGate.pause() }
      return try lease.withMutation {
        let state = try state()
        switch action {
        case .pending: return .pending(try actions())
        case .recordPublication(let pending, let receipt):
          try lease.require(pending.entries)
          try state.arrivalRecordPublication(pending, receipt: receipt)
          recordWrites += 1
          if failAfterRecord { failAfterRecord = false; throw Fault.crash }
          return .done
        case .published(let pending, let receipt):
          try lease.require(pending.entries)
          try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: receipt)
          try keeper.arrivalAccept(pending, receipt: receipt)
          _ = try state.arrivalPublished(pending, receipt: receipt)
          finished += 1
          return .done
        default: throw BackendArrivalW8Delete.Failure.unavailable
        }
      }
    }
    func deleteItems(_ items: [CloudDeleteItem], scope: CloudDeleteScope, by: CloudDeleteActor) throws -> CloudBinGroup { throw Fault.crash }
    func bringBack(_ items: [CloudDeleteItem], to: CloudBringBackDestination) throws -> [CloudDeleteItem] { throw Fault.crash }
    func notHere() throws -> [CloudNotHereItem] { throw Fault.crash }
    func binGroups() throws -> [CloudBinGroup] { throw Fault.crash }
    func putBackGroup(_ group: String) throws -> [CloudDeleteItem] { throw Fault.crash }
    func deleteForGood(_ items: [CloudDeleteItem]) throws { throw Fault.crash }
    func canDeleteEverywhere() -> Bool { true }
  }

  private struct RefuseHTTP: BackendCloudAccountHTTP, ArrivalHTTPPort {
    let calls: Flags
    func send(_ request: BackendCloudAccountRequest) throws -> BackendCloudAccountResponse {
      calls.manualReads.withLock { $0 += 1 }; throw Fault.offline
    }
    func send(_ request: URLRequest, maximumResponseBytes: Int) throws -> ArrivalHTTPResponse {
      calls.manualReads.withLock { $0 += 1 }; throw Fault.offline
    }
  }
  private func inactiveNativeContext(root: URL, enabled: Bool, entitled: Bool, calls: Flags) async throws -> NativeArrivalWaveContext {
    let base = try unwrap(URL(string: "https://g7.test/v1")), issuer = "https://g7.test/auth/v1"
    let configuration = try CloudAccountConfiguration(baseURL: base, issuer: issuer,
      websiteStartURL: unwrap(URL(string: "https://g7.test/start")), storeAuthURL: unwrap(URL(string: issuer)),
      publishableKey: "scratch-public", deviceLabel: "Scratch Mac", appVersion: "scratch", environment: .fixture)
    let now: Int64 = 1_800_000_000_000, sessionId = "75000000-0000-4000-8000-000000000001"
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { nil }, write: { _ in }, remove: {}), http: RefuseHTTP(calls: calls), clock: { now })
    let claims = CloudValue(.object([.init("iss", .string(issuer)), .init("sub", .string(Self.subject)),
      .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
      .init("iat", .number(Double(now / 1000))), .init("exp", .number(Double(now / 1000 + 3600))), .init("session_id", .string(sessionId))]))
    let token = "scratch." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".scratch"
    try await identity.install(.init(accessToken: token, refreshToken: "scratch-refresh", expiresAt: now + 3_600_000,
      user: .init(id: Self.subject, displayName: "Scratch"), capabilities: .closed))
    let device = try await identity.deviceRegistration()
    let capabilities = ArrivalCapabilities(requestId: sessionId, protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: enabled ? [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat] : [],
      maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: 10_000, transfersPerDevice: 8,
      transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
      storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: issuer, sub: Self.subject)
    let endpoint = try CloudSyncEndpoint(base: base, environment: .test, objectHosts: ["g7.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: RefuseHTTP(calls: calls))
    let store = BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
      read: { nil }, write: { _ in }, archiveRead: { _ in nil })
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: sessionId, capabilities: capabilities, transport: transport, brain: { _ in throw Fault.crash }, local: store, approved: { false })
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw Fault.crash }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: Self.subject, directory: root, transport: transport, unlock: unlock, records: records)
    let shared = BackendArrivalComposition.AttachmentContext(subject: Self.subject, device: device, directory: root,
      capabilities: capabilities, transport: transport, engine: engine, lifetime: .init(), current: { true })
    return .init(shared: shared, identity: identity, configuration: configuration, dataRoot: root, recordOwners: nil, secretOwners: nil, owners: nil)
  }
  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-g7-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    return root
  }
  private func entry(record: String = "note", version: String = "73000000-0000-4000-8000-000000000001") -> ArrivalEntry {
    .init(kind: "memory", recordId: record, projectId: nil, rootId: nil, versionId: version, parents: [],
      originDeviceId: Self.device, modifiedAt: 200, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "record", payload: CloudValue(.object([])), rawBytes: .zero, rawSha256: CloudSyncBytes.hash(Data()), slices: [])
  }
  private func removal(_ original: ArrivalEntry, group: String = "74000000-0000-4000-8000-000000000001") throws -> BackendArrivalW8Delete.PendingPublication {
    let actor = CloudDeleteActor(by: .ai, mac: Self.device, macName: "Scratch Mac", session: "scratch-session", agent: "Scratch agent", at: 300, group: group)
    let prepared = try BackendArrivalW8Delete.publication([original], scope: .everywhere, actor: actor)
    return .init(entries: prepared.entries, intent: prepared.intent)
  }
  private func publisher(_ service: Service, journal: BackendArrivalPublicationJournal, flags: Flags = Flags(),
    transform: (inout BackendArrivalCatalogPublisher.Ports) -> Void = { _ in },
    journalTransform: (inout BackendArrivalCatalogPublisher.Journal) -> Void = { _ in }) throws -> BackendArrivalCatalogPublisher {
    var ports = BackendArrivalCatalogPublisher.Ports(current: { flags.current.withLock { $0 } }, read: { await service.head },
      exhaustive: { flags.exhaustive.withLock { $0 } }, seal: { try await service.seal($0, inventory: $1, generation: $2, parent: $3) },
      sign: { try await service.sign($0) }, publish: { try await service.publish($0) })
    ports.e1Recover = { try await service.recovery($0) }
    transform(&ports)
    var journalPort = journal.port()
    journalTransform(&journalPort)
    return try .init(subject: Self.subject, deviceId: Self.device, expectedKinds: ["memory"], ports: ports, journal: journalPort)
  }
  private func coordinator(_ service: Service, publisher: BackendArrivalCatalogPublisher?, owners: [String: Keeper],
    lifetime: CloudArrivalWriteLifetime = CloudArrivalWriteLifetime(), flags: Flags = Flags()) -> BackendArrivalW8Delete {
    var ports = BackendArrivalW8Delete.Ports(check: { if !flags.current.withLock({ $0 }) { throw CancellationError() } },
      syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil }, owners: { owners.mapValues { $0 as any CloudDeleteOwning } },
      manuals: { flags.manualReads.withLock { $0 += 1 }; return [] }, history: { _, generation in try await service.generation(generation) },
      publish: { entries, intent in
        guard let publisher else { throw ArrivalFailure.unavailable }
        return try await publisher.publish(entries, intent: intent)
      }, sourceChanged: { _ in }, macName: { _ in "Scratch Mac" })
    if let publisher { ports = ports.withPublicationAcknowledgements(publisher) }
    return .init(subject: Self.subject, deviceId: Self.device, lifetime: lifetime, ports: ports)
  }
  private func recipient(_ owner: String = "w8:memory", _ action: String = "action") -> BackendArrivalCatalogPublisher.Recipient {
    .init(ownerId: owner, actionId: CloudSyncBytes.hash(Data(action.utf8)))
  }
  private func pending(recipients: [BackendArrivalCatalogPublisher.Recipient], requestId: String = UUID().uuidString.lowercased(),
    parent: Int64 = 0) throws -> BackendArrivalCatalogPublisher.Pending {
    let inventory = try CloudArrivalAccountCatalog.inventory([], expectedKinds: ["memory"], complete: true)
    return .init(subject: Self.subject, observationHash: CloudSyncBytes.hash(Data("original-action".utf8)),
      request: .init(requestId: requestId, scope: "account", projectId: nil, parentGeneration: try .init(parent),
        descriptorHash: CloudSyncBytes.hash(Data("sealed-descriptor".utf8)), indexBundleIds: [UUID().uuidString.lowercased()],
        inventory: inventory, signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64)), members: []), recipients: recipients)
  }
  private func receipt(_ pending: BackendArrivalCatalogPublisher.Pending, sequence: Int64 = 179, at: Int64 = 9_000) throws -> ArrivalIndexPublished {
    .init(requestId: pending.request.requestId, generation: try .init(pending.request.parentGeneration.value + 1),
      parentGeneration: pending.request.parentGeneration, descriptorHash: pending.request.descriptorHash,
      inventory: pending.request.inventory, sequence: try .init(sequence), committedAt: at)
  }

  func testCrashAfterServiceAcceptanceBeforeOwnerPersistenceKeepsExactAnswer() async throws {
    let root = try scratch(), service = Service(), flags = Flags()
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let owner = recipient()
    await service.setAfterAcceptance { flags.current.withLock { $0 = false } }
    let first = try publisher(service, journal: journal, flags: flags)
    do { _ = try await first.publish([entry()], recipients: [owner]); XCTFail("Detached caller returned success") }
    catch is CancellationError {}
    let requests = await service.requests
    let request = try unwrap(requests.first)
    let receiptMap = await service.receipts
    let expected = try unwrap(receiptMap[request.requestId]?.1)
    await journal.close()
    let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let replacement = try publisher(service, journal: reopened)
    let actual = try await replacement.acceptedPublication(requestId: request.requestId)
    assertEqual(actual, expected)
    assertNil(try await reopened.load())
    assertEqual(actual?.sequence.value, 101)
    assertEqual(actual?.committedAt, 5_001)
    await reopened.close()
  }

  func testCrashBeforeLocalAcceptanceRecoversOriginalSequenceAcrossChangedAuth() async throws {
    let root = try scratch(), service = Service(), original = entry(), owner = recipient()
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let first = try publisher(service, journal: journal, journalTransform: { port in port.accept = { _, _ in throw Fault.crash } })
    do { _ = try await first.publish([original], recipients: [owner]); XCTFail("Injected crash was ignored") }
    catch Fault.crash {}
    let sent = try unwrap(await journal.load())
    let receiptMap = await service.receipts
    let before = try unwrap(receiptMap[sent.request.requestId]?.1)
    await journal.close()
    await service.setRejectReplay()
    let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let recovered = try await publisher(service, journal: reopened).publish([original], recipients: [owner])
    assertEqual(recovered, before)
    let seals = await service.seals
    assertEqual(seals, 1)
    let record = try unwrap(await reopened.acceptedPublication(requestId: sent.request.requestId))
    assertEqual(record.pending.request.indexBundleIds, sent.request.indexBundleIds)
    assertEqual(record.pending.request.members, sent.request.members)
    await reopened.close()
  }

  func testCrashBetweenAcceptanceRecordAndSendClearDoesNotPostAgain() async throws {
    let root = try scratch(), service = Service()
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let value = try pending(recipients: [recipient()])
    let action = BackendArrivalCatalogPublisher.Pending(subject: value.subject,
      observationHash: try CloudArrivalAccountCatalog.observationHash([]), request: value.request, recipients: value.recipients)
    let answer = try receipt(action)
    try await journal.save(action)
    let sendFile = root.appendingPathComponent("catalog-publication.json")
    let before = try Data(contentsOf: sendFile)
    try await journal.accept(action, receipt: answer)
    // This exact pair of real journal files is the crash cut between acceptance fsync and send retirement.
    try BackendAccountFiles.writeAtomic(before, to: sendFile)
    await journal.close()
    let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let actual = try await publisher(service, journal: reopened).publish([], recipients: [recipient()])
    assertEqual(actual, answer)
    assertNil(try await reopened.load())
    let requests = await service.requests
    assertTrue(requests.isEmpty)
    await reopened.close()
  }

  func testOwnerFsyncBeforeAcknowledgementReplaysAndFinishesWithoutRepublish() async throws {
    let accountLifetime = CloudArrivalWriteLifetime()
    let root = try scratch(), keeperRoot = try scratch(), service = Service(), original = entry()
    try await service.seed([original])
    let pending = try removal(original), keeper = Keeper(root: keeperRoot)
    try await keeper.prepare(pending, originals: [original])
    await keeper.setFailAfterRecord()
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: accountLifetime)
    let publisher = try self.publisher(service, journal: journal)
    let first = coordinator(service, publisher: publisher, owners: ["memory": keeper], lifetime: accountLifetime)
    do { try await first.flushPending(); XCTFail("Owner crash was ignored") } catch Fault.crash {}
    let retained = try unwrap(await keeper.actions().first?.publicationReceipt)
    let common = try unwrap(await journal.acceptedPublication(requestId: retained.requestId))
    assertEqual(common.awaitingOwners, ["w8:memory"])
    await first.stop()
    let replacement = Keeper(root: keeperRoot)
    let replay = coordinator(service, publisher: publisher, owners: ["memory": replacement], lifetime: accountLifetime)
    try await replay.flushPending()
    assertTrue(try await replacement.actions().isEmpty)
    assertNil(try await publisher.acceptedPublication(requestId: retained.requestId))
    let requests = await service.requests
    assertEqual(requests.count, 2)
    let finished = await replacement.finished
    assertEqual(finished, 1)
    await replay.stop(); await journal.close()
  }

  func testTwoOwnersAcknowledgeIndependentlyAcrossJournalRestart() async throws {
    let root = try scratch(), a = recipient("files"), b = recipient("keys")
    let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [a, b]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    try await journal.acknowledgePublication(requestId: answer.requestId, ownerId: a.ownerId)
    await journal.close()
    let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let remaining = try unwrap(await reopened.acceptedPublication(requestId: answer.requestId))
    assertEqual(remaining.receipt, answer)
    assertEqual(remaining.awaitingOwners, [b.ownerId])
    try await reopened.acknowledgePublication(requestId: answer.requestId, ownerId: b.ownerId)
    assertNil(try await reopened.acceptedPublication(requestId: answer.requestId))
    // A duplicate acknowledgement after a lost reply is harmless, including after all owners finish.
    try await reopened.acknowledgePublication(requestId: answer.requestId, ownerId: b.ownerId)
    await reopened.close()
  }

  func testAcknowledgingOldRequestCannotClearNewPendingSend() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let old = try pending(recipients: [recipient()]), answer = try receipt(old)
    try await journal.save(old); try await journal.accept(old, receipt: answer)
    let newer = try pending(recipients: [recipient("another", "new-action")], parent: 1)
    try await journal.save(newer)
    try await journal.acknowledgePublication(requestId: old.request.requestId, ownerId: "w8:memory")
    assertEqual(try await journal.load(), newer)
    await journal.close()
  }

  func testWrongOwnerAndRequestNeverClearAcceptance() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    for (requestId, ownerId) in [(answer.requestId, "unregistered"), (UUID().uuidString.lowercased(), "w8:memory")] {
      do { try await journal.acknowledgePublication(requestId: requestId, ownerId: ownerId); XCTFail("Foreign delivery cleared") }
      catch ArrivalFailure.identityMismatch {}
    }
    assertEqual(try await journal.acceptedPublication(requestId: answer.requestId)?.receipt, answer)
    await journal.close()
  }

  func testWrongParentDescriptorSequenceAndRequestCannotAcceptPending() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action)
    let invalid = [
      ArrivalIndexPublished(requestId: answer.requestId, generation: answer.generation, parentGeneration: try .init(1), descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: answer.sequence, committedAt: answer.committedAt),
      ArrivalIndexPublished(requestId: answer.requestId, generation: answer.generation, parentGeneration: answer.parentGeneration, descriptorHash: String(repeating: "f", count: 64), inventory: answer.inventory, sequence: answer.sequence, committedAt: answer.committedAt),
      ArrivalIndexPublished(requestId: answer.requestId, generation: answer.generation, parentGeneration: answer.parentGeneration, descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: .zero, committedAt: answer.committedAt),
      ArrivalIndexPublished(requestId: UUID().uuidString.lowercased(), generation: answer.generation, parentGeneration: answer.parentGeneration, descriptorHash: answer.descriptorHash, inventory: answer.inventory, sequence: answer.sequence, committedAt: answer.committedAt)
    ]
    for invalidReceipt in invalid {
      do { try await journal.accept(action, receipt: invalidReceipt); XCTFail("Unbound receipt accepted") }
      catch ArrivalFailure.checksumMismatch {}
      assertEqual(try await journal.load(), action)
    }
    await journal.close()
  }

  func testChangedReceiptCannotReplaceFirstAcceptance() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), first = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: first)
    do { try await journal.accept(action, receipt: receipt(action, sequence: 180)); XCTFail("Sequence replaced") }
    catch ArrivalFailure.identityMismatch {}
    do { try await journal.accept(action, receipt: receipt(action, at: 10_000)); XCTFail("Acceptance time replaced") }
    catch ArrivalFailure.identityMismatch {}
    assertEqual(try await journal.acceptedPublication(requestId: first.requestId)?.receipt, first)
    await journal.close()
  }

  func testWrongActionDigestCannotLookUpAnOwnersReceipt() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    assertNil(try await journal.acceptedPublication(recipient: recipient("w8:memory", "different-original")))
    assertEqual(try await journal.acceptedPublication(recipient: recipient())?.receipt, answer)
    await journal.close()
  }

  func testForeignAccountCannotReadOrAcknowledgeStoredReceipt() async throws {
    let root = try scratch(), first = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await first.save(action); try await first.accept(action, receipt: answer); await first.close()
    let other = BackendArrivalPublicationJournal(directory: root, subject: Self.otherSubject, lifetime: CloudArrivalWriteLifetime())
    do { _ = try await other.acceptedPublication(requestId: answer.requestId); XCTFail("Foreign account read") } catch ArrivalFailure.identityMismatch {}
    do { try await other.acknowledgePublication(requestId: answer.requestId, ownerId: "w8:memory"); XCTFail("Foreign account acknowledged") } catch ArrivalFailure.identityMismatch {}
    await other.close()
    assertEqual(try await first.acceptedPublication(requestId: answer.requestId)?.receipt, answer)
    await first.close()
  }

  func testCompletedActionTombstoneRefusesStaleRepublish() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    try await journal.acknowledgePublication(requestId: answer.requestId, ownerId: "w8:memory")
    do { _ = try await journal.acceptedPublication(recipient: recipient()); XCTFail("Completed action resurrected") }
    catch ArrivalFailure.identityMismatch {}
    do { try await journal.save(action); XCTFail("Completed request reused") } catch ArrivalFailure.identityMismatch {}
    await journal.close()
  }

  private func unwrap<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    try XCTUnwrap(value, file: file, line: line)
  }
  private func assertEqual<T: Equatable>(_ left: T, _ right: T, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(left, right, file: file, line: line)
  }
  private func assertNil<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) { XCTAssertNil(value, file: file, line: line) }
  private func assertTrue(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertTrue(value, file: file, line: line) }
  private func assertFalse(_ value: Bool, file: StaticString = #filePath, line: UInt = #line) { XCTAssertFalse(value, file: file, line: line) }

  func testActiveW8UsesActualKeeperAndServiceTimeForRetention() async throws {
    let accountLifetime = CloudArrivalWriteLifetime()
    let service = Service(), original = entry(), owner = Keeper(root: try scratch())
    let action = try removal(original)
    try await service.seed([original]); try await owner.prepare(action, originals: [original])
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: accountLifetime)
    let common = try publisher(service, journal: journal)
    let w8 = coordinator(service, publisher: common, owners: ["memory": owner], lifetime: accountLifetime)
    try await w8.flushPending()
    let requests = await service.requests, finished = await owner.finished
    assertEqual(requests.count, 2)
    assertEqual(requests.last?.deleteIntent, action.intent)
    assertEqual(finished, 1)
    assertTrue(try await owner.actions().isEmpty)
    let id = try unwrap(requests.last?.requestId)
    assertNil(try await common.acceptedPublication(requestId: id))
    let receiptMap = await service.receipts
    let receipt = try unwrap(receiptMap[id]?.1)
    assertEqual(try BackendArrivalW8Delete.retentionEnd(receipt.committedAt), receipt.committedAt + 2_592_000_000)
    assertFalse(receipt.committedAt == action.intent.at)
    await w8.stop(); await journal.close()
  }

  func testGroupedOwnersKeepReceiptUntilTheLastRealKeeperFinishes() async throws {
    let accountLifetime = CloudArrivalWriteLifetime()
    let service = Service(), one = entry(), two = entry(record: "second", version: "73000000-0000-4000-8000-000000000002")
    try await service.seed([one, two])
    let a = Keeper(root: try scratch()), bRoot = try scratch(), b = Keeper(root: bRoot)
    let firstAction = try removal(one), secondAction = try removal(two)
    try await a.prepare(firstAction, originals: [one]); try await b.prepare(secondAction, originals: [two])
    await b.setFailAfterRecord()
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: accountLifetime)
    let common = try publisher(service, journal: journal)
    let w8 = coordinator(service, publisher: common, owners: ["a": a, "b": b], lifetime: accountLifetime)
    do { try await w8.flushPending(); XCTFail("Second keeper crash was ignored") } catch Fault.crash {}
    let receipt = try unwrap(await b.actions().first?.publicationReceipt)
    let delivery = try unwrap(await journal.acceptedPublication(requestId: receipt.requestId))
    assertEqual(delivery.awaitingOwners, ["w8:b"])
    assertEqual(delivery.acknowledgedOwners, ["w8:a"])
    assertTrue(try await a.actions().isEmpty)
    await w8.stop()
    let replacement = Keeper(root: bRoot), resumed = coordinator(service, publisher: common, owners: ["b": replacement], lifetime: accountLifetime)
    try await resumed.flushPending()
    assertNil(try await common.acceptedPublication(requestId: receipt.requestId))
    assertEqual(await service.requests.count, 2)
    await resumed.stop(); await journal.close()
  }

  func testUnboundAcknowledgementPortIsUnavailableBeforeKeeperWrites() async throws {
    let service = Service(), original = entry(), owner = Keeper(root: try scratch()), action = try removal(entry())
    try await owner.prepare(action, originals: [original])
    let w8 = coordinator(service, publisher: nil, owners: ["memory": owner])
    do { try await w8.flushPending(); XCTFail("Missing common owner was acknowledged") }
    catch BackendArrivalW8Delete.Failure.unavailable {}
    assertEqual(await owner.recordWrites, 0)
    assertEqual(try await owner.actions(), [action])
    assertTrue(await service.requests.isEmpty)
    await w8.stop()
  }

  @MainActor func testOffLegacyFreeAndAbsentOwnerNativeFactoriesAreInert() async throws {
    for (enabled, entitled) in [(false, true), (false, false), (true, false), (true, true)] {
      let calls = Flags(), context = try await inactiveNativeContext(root: scratch(), enabled: enabled, entitled: entitled, calls: calls)
      let attachment = try await NativeArrivalW8DeleteFactory.make(context)
      assertEqual(attachment.id, "w8")
      assertTrue(attachment.sourceKinds.isEmpty)
      assertNil(attachment.manual)
      try await attachment.start()
      try await attachment.event("sources.ready")
      await attachment.stop()
      assertEqual(calls.manualReads.withLock { $0 }, 0)
      await context.shared.engine.stop()
    }
  }

  func testFailedInventoryIsNotPublishedAsCompleteZero() async throws {
    let service = Service(), flags = Flags(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    flags.exhaustive.withLock { $0 = false }
    do { _ = try await publisher(service, journal: journal, flags: flags).publish([]); XCTFail("Failed enumeration became zero") }
    catch ArrivalReceiveFailure.incompleteScan {}
    assertEqual(await service.seals, 0)
    assertTrue(await service.requests.isEmpty)
    assertNil(try await journal.load())
    await journal.close()
  }

  func testExhaustiveTrueZeroStillProducesARealSignedReceipt() async throws {
    let service = Service(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let answer = try await publisher(service, journal: journal).publish([], recipients: [recipient()])
    assertEqual(answer.inventory.items, .zero)
    assertTrue(answer.inventory.complete)
    assertEqual(answer.sequence.value, 101)
    assertEqual(try await journal.acceptedPublication(requestId: answer.requestId)?.receipt, answer)
    await journal.close()
  }

  func testLegacyPublishSignatureStillUsesTheSameDurableOwner() async throws {
    let service = Service(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let common = try publisher(service, journal: journal)
    let answer = try await common.publish([entry()])
    assertEqual(await service.requests.count, 1)
    assertEqual(try await common.acceptedPublication(requestId: answer.requestId), answer)
    assertNil(try await journal.load())
    await journal.close()
  }

  func testOldJournalPortCannotPretendToSupportOwnerAcknowledgements() async throws {
    let service = Service()
    let common = try BackendArrivalCatalogPublisher(subject: Self.subject, deviceId: Self.device, expectedKinds: ["memory"],
      ports: .init(current: { true }, read: { nil }, exhaustive: { true },
        seal: { try await service.seal($0, inventory: $1, generation: $2, parent: $3) },
        sign: { try await service.sign($0) }, publish: { try await service.publish($0) }),
      journal: .init(load: { nil }, save: { _ in throw Fault.crash }, clear: { _ in throw Fault.crash }))
    do { _ = try await common.publish([entry()], recipients: [recipient()]); XCTFail("Legacy journal claimed durable delivery") }
    catch ArrivalFailure.unavailable {}
    assertEqual(await service.seals, 0)
    assertTrue(await service.requests.isEmpty)
  }

  func testAccountAndAttachmentRevocationFenceTheFinalAcknowledgement() async throws {
    for retireAccount in [false, true] {
      let root = try scratch(), account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: account)
      let action = try pending(recipients: [recipient()]), answer = try receipt(action)
      try await journal.save(action); try await journal.accept(action, receipt: answer)
      let gate = Gate(), lease = BackendArrivalW8Delete.Lease(account: account, attachment: attachment)
      let common = try publisher(Service(), journal: journal)
      let operation = Task {
        try await BackendArrivalCatalogPublisher.$acknowledgementAuthority.withValue(lease) {
          await gate.pause()
          try await common.acknowledgePublication(requestId: answer.requestId, ownerId: "w8:memory")
        }
      }
      await gate.waitUntilEntered()
      if retireAccount { account.invalidate() } else { attachment.invalidate() }
      await gate.release()
      do { try await operation.value; XCTFail("Revoked final acknowledgement committed") } catch is CancellationError {}
      await journal.close()
      let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
      assertEqual(try await reopened.acceptedPublication(requestId: answer.requestId)?.awaitingOwners, ["w8:memory"])
      await reopened.close()
    }
  }

  func testForeignAccountLeaseCannotAuthorizeAnAcknowledgement() async throws {
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    let lease = BackendArrivalW8Delete.Lease(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())
    do {
      try await BackendArrivalCatalogPublisher.$acknowledgementAuthority.withValue(lease) {
        try await journal.acknowledgePublication(requestId: answer.requestId, ownerId: "w8:memory")
      }
      XCTFail("Foreign lease acknowledged")
    } catch ArrivalFailure.identityMismatch {}
    assertEqual(try await journal.acceptedPublication(requestId: answer.requestId)?.awaitingOwners, ["w8:memory"])
    await journal.close()
  }

  func testStoppedAttachmentAndAccountCancelSuspendedKeeperReceiptCommit() async throws {
    for retireAccount in [false, true] {
      let root = try scratch(), service = Service(), account = CloudArrivalWriteLifetime(), owner = Keeper(root: try scratch()), original = entry()
      try await service.seed([original]); try await owner.prepare(removal(original), originals: [original])
      let gate = Gate()
      await owner.setRecordGate(gate)
      let journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: account)
      let common = try publisher(service, journal: journal)
      let w8 = coordinator(service, publisher: common, owners: ["memory": owner], lifetime: account)
      let operation = Task { try await w8.flushPending() }
      await gate.waitUntilEntered()
      if retireAccount { account.invalidate() } else { await w8.stop() }
      await gate.release()
      do { try await operation.value; XCTFail("Revoked keeper wrote receipt") } catch is CancellationError {}
      assertEqual(await owner.recordWrites, 0)
      assertNil(try await owner.actions().first?.publicationReceipt)
      let id = try unwrap(await service.requests.last?.requestId)
      await journal.close()
      let reopened = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
      assertEqual(try await reopened.acceptedPublication(requestId: id)?.awaitingOwners, ["w8:memory"])
      await w8.stop(); await reopened.close()
    }
  }

  func testPublisherStopCancelsItsWaitingAndSuspendedPublications() async throws {
    let service = Service(), gate = Gate(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    await service.setSealGate(gate)
    let common = try publisher(service, journal: journal), original = entry()
    let first = Task { try await common.publish([original], recipients: [self.recipient()]) }
    await gate.waitUntilEntered()
    let second = Task { try await common.publish([original], recipients: [self.recipient("other")]) }
    await common.stop(); await gate.release()
    do { _ = try await first.value; XCTFail("Suspended publication survived stop") } catch is CancellationError {}
    do { _ = try await second.value; XCTFail("Queued publication survived stop") } catch is CancellationError {}
    assertTrue(await service.requests.isEmpty)
    assertNil(try await journal.load())
    await journal.close()
  }

  func testOldW8StopLeavesNewAttachmentsFenceUsable() async throws {
    let account = CloudArrivalWriteLifetime(), service = Service()
    let old = coordinator(service, publisher: nil, owners: [:], lifetime: account)
    let replacement = coordinator(service, publisher: nil, owners: [:], lifetime: account)
    await old.stop()
    XCTAssertThrowsError(try old.lease.check())
    try replacement.lease.check()
    try await replacement.flushPending()
    await replacement.stop()
    assertTrue(await service.requests.isEmpty)
  }

  func testAIBinRefusalPrecedesManualAndHistoryAccess() async throws {
    let flags = Flags(), w8 = coordinator(Service(), publisher: nil, owners: [:], flags: flags)
    for operation in 0..<4 {
      do {
        switch operation {
        case 0: _ = try await w8.contents(allowBin: false)
        case 1: _ = try await w8.open("opaque", version: nil, allowBin: false)
        case 2: _ = try await w8.retainedGroups(projectId: nil, allowBin: false)
        default: _ = try await w8.putBack("opaque", projectId: nil, allowBin: false)
        }
        XCTFail("AI reached the Bin")
      } catch BackendArrivalW8Delete.Failure.manualOnly {}
    }
    assertEqual(flags.manualReads.withLock { $0 }, 0)
    await w8.stop()
  }

  func testChangedAuthUncommittedResignKeepsSealedObjectsAndRecipients() async throws {
    let service = Service(), original = entry(), owner = recipient(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let inventory = try CloudArrivalAccountCatalog.inventory([original], expectedKinds: ["memory"], complete: true)
    let sealed = try await service.seal([original], inventory: inventory, generation: .init(1), parent: .zero)
    let requestId = UUID().uuidString.lowercased()
    let draft = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: .zero,
      descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds, inventory: inventory, signature: "", members: sealed.members)
    let request = ArrivalPublishIndexRequest(requestId: requestId, scope: "account", projectId: nil, parentGeneration: .zero,
      descriptorHash: sealed.descriptorHash, indexBundleIds: sealed.indexBundleIds, inventory: inventory,
      signature: try await service.sign(CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: draft)), members: sealed.members)
    try await journal.save(.init(subject: Self.subject, observationHash: CloudArrivalAccountCatalog.observationHash([original]), request: request, recipients: [owner]))
    await service.setObsolete(requestId)
    let answer = try await publisher(service, journal: journal).publish([original], recipients: [owner])
    assertFalse(answer.requestId == requestId)
    let retained = try unwrap(await journal.acceptedPublication(requestId: answer.requestId))
    assertEqual(retained.pending.request.indexBundleIds, sealed.indexBundleIds)
    assertEqual(retained.pending.request.members, sealed.members)
    assertEqual(retained.pending.recipients, [owner])
    assertEqual(await service.seals, 1)
    assertEqual(answer.committedAt, 5_001)
    await journal.close()
  }

  func testAuthenticatedClassCutReaderPreservesKnownHeadAndCallbackContext() async throws {
    let service = Service(), original = entry(), added = entry(record: "new", version: "73000000-0000-4000-8000-000000000003")
    try await service.seed([original])
    let before = try unwrap(await service.head?.publication), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let common = try publisher(service, journal: journal, transform: { ports in
      ports = ports.withClassCutReader {
        guard let answer = await service.head?.publication else { return nil }
        return try await service.receiver().readCatalogClassCut(answer)
      }
    })
    let answer = try await common.publish([added], recipients: [recipient()])
    assertEqual(answer.parentGeneration, before.generation)
    assertTrue(await service.cutSeen)
    let entries = try unwrap(await service.sealedEntries[answer.descriptorHash])
    assertTrue(entries.contains(original))
    assertTrue(entries.contains(added))
    assertEqual(try await common.acceptedPublication(requestId: answer.requestId)?.committedAt, answer.committedAt)
    await journal.close()
  }

  func testFailedClassCutReaderCannotFallBackToParentZero() async throws {
    let service = Service(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let common = try publisher(service, journal: journal, transform: { ports in
      ports = ports.withClassCutReader { throw ArrivalReceiveFailure.incompleteScan }
    })
    do { _ = try await common.publish([entry()], recipients: [recipient()]); XCTFail("Failed class cut became an empty account") }
    catch ArrivalReceiveFailure.incompleteScan {}
    assertEqual(await service.seals, 0)
    assertTrue(await service.requests.isEmpty)
    await journal.close()
  }

  func testCorruptAcceptedRecordNeverBecomesMissingOrAReplacementPublication() async throws {
    let root = try scratch(), journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await journal.save(action); try await journal.accept(action, receipt: answer)
    let file = root.appendingPathComponent("catalog-publication-receipts").appendingPathComponent(answer.requestId + ".json")
    try Data("incomplete receipt record".utf8).write(to: file, options: .atomic)
    do { _ = try await journal.acceptedPublication(recipient: recipient()); XCTFail("Unreadable receipt became nil") }
    catch is DecodingError {}
    assertNil(try await journal.load())
    await journal.close()
  }

  func testWriterLeasePreventsASecondJournalFromAcknowledgingConcurrently() async throws {
    let root = try scratch(), first = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let second = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let action = try pending(recipients: [recipient()]), answer = try receipt(action)
    try await first.save(action); try await first.accept(action, receipt: answer)
    do { try await second.acknowledgePublication(requestId: answer.requestId, ownerId: "w8:memory"); XCTFail("Second process writer entered") }
    catch is BackendAccountFailure {}
    assertEqual(try await first.acceptedPublication(requestId: answer.requestId)?.awaitingOwners, ["w8:memory"])
    await first.close(); await second.close()
  }

  func testWrongOriginalNeverRebindsTheDurableOwnerAction() async throws {
    let owner = Keeper(root: try scratch()), original = entry(), action = try removal(entry())
    let different = entry(version: "73000000-0000-4000-8000-000000000009")
    do { try await owner.prepare(action, originals: [different]); XCTFail("Wrong original prepared") }
    catch BackendArrivalW8Delete.Failure.changed {}
    assertTrue(try await owner.actions().isEmpty)
    try await owner.prepare(action, originals: [original])
    let changed = try removal(different)
    do { try await owner.prepare(changed, originals: [different]); XCTFail("Existing group rebound to another original") }
    catch BackendArrivalW8Delete.Failure.changed {}
    assertEqual(try await owner.actions(), [action])
  }

  func testLockedClassCutPreservesProtectedMembersPartitionsAndExactAcceptedTime() async throws {
    let service = Service(), original = entry()
    let reference = try await service.seedProtected(original)
    let cut = try unwrap(await service.classCut())
    assertFalse(cut.protectedVerified)
    let beforeObjects = await service.parts.objects
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let common = try publisher(service, journal: journal, transform: { ports in
      ports = ports.withClassCutReader { try await service.classCut() }
      ports.e1Inventory = { entries, kinds, _ in try await service.measureClassCut(entries, kinds: kinds) }
    })
    let answer = try await common.publish([entry(record: "ordinary-new", version: "73000000-0000-4000-8000-000000000005")], recipients: [recipient()])
    let request = try unwrap(await service.requests.last)
    assertTrue((cut.publication.members ?? []).allSatisfy { request.members?.contains($0) == true })
    assertTrue(cut.protectedPartitions.allSatisfy { answer.inventory.leaves?.contains($0) == true })
    let afterObjects = await service.parts.objects
    let bundleId = try unwrap(reference.slices.first?.bundleId)
    assertEqual(beforeObjects[bundleId]?.1[1], afterObjects[bundleId]?.1[1])
    assertEqual(try await common.acceptedPublication(requestId: answer.requestId)?.committedAt, answer.committedAt)
    assertEqual(answer.parentGeneration, cut.publication.generation)
    await journal.close()
  }

  func testLockedClassCutCannotDropAProtectedMemberOrAcceptProtectedEdits() async throws {
    let service = Service(), original = entry()
    let reference = try await service.seedProtected(original)
    let journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let common = try publisher(service, journal: journal, transform: { ports in
      ports = ports.withClassCutReader { try await service.classCut() }
      ports.e1Inventory = { entries, kinds, _ in try await service.measureClassCut(entries, kinds: kinds) }
    })
    do { _ = try await common.publish([reference], recipients: [recipient()]); XCTFail("Locked protected metadata was writable") }
    catch ArrivalFailure.unavailable {}
    await service.setDropProtectedMember()
    do { _ = try await common.publish([entry(record: "ordinary-new")], recipients: [recipient()]); XCTFail("Protected member omitted") }
    catch ArrivalFailure.checksumMismatch {}
    assertEqual(await service.requests.count, 1)
    assertNil(try await journal.load())
    await journal.close()
  }


  @MainActor func testNativeAttachmentOldStopDoesNotDetachNewPresentation() async throws {
    let service = Service(), oldFlags = Flags(), newFlags = Flags(), presentation = NativeArrivalWavePresentation()
    let old = coordinator(service, publisher: nil, owners: [:], flags: oldFlags)
    let replacement = coordinator(service, publisher: nil, owners: [:], flags: newFlags)
    let oldAttachment = NativeArrivalW8DeleteFactory.attachment(coordinator: old, presentation: presentation)
    let newAttachment = NativeArrivalW8DeleteFactory.attachment(coordinator: replacement, presentation: presentation)
    try await oldAttachment.start(); try await newAttachment.start()
    let before = newFlags.manualReads.withLock { $0 }
    await oldAttachment.stop()
    _ = await presentation.deleteOwners()
    assertEqual(newFlags.manualReads.withLock { $0 }, before + 1)
    await newAttachment.stop()
    _ = await presentation.deleteOwners()
    assertEqual(newFlags.manualReads.withLock { $0 }, before + 1)
    assertTrue(await service.requests.isEmpty)
  }


  func testLegacyPendingSendRegistersExactOwnerBeforeReplayingSameRequest() async throws {
    let service = Service(), original = entry(), journal = BackendArrivalPublicationJournal(directory: try scratch(), subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    await service.setLoseReply()
    do { _ = try await publisher(service, journal: journal).publish([original]); XCTFail("Lost reply ignored") } catch Fault.offline {}
    let old = try unwrap(await journal.load())
    assertTrue(old.recipients.isEmpty)
    let answer = try await publisher(service, journal: journal).publish([original], recipients: [recipient()])
    assertEqual(answer.requestId, old.request.requestId)
    let accepted = try unwrap(await journal.acceptedPublication(requestId: answer.requestId))
    assertEqual(accepted.awaitingOwners, ["w8:memory"])
    assertEqual(accepted.pending.request, old.request)
    assertEqual(await service.seals, 1)
    await journal.close()
  }


  func testDamagedReceiptDirectoryIsNotAnEmptyLookup() async throws {
    let root = try scratch(), journal = BackendArrivalPublicationJournal(directory: root, subject: Self.subject, lifetime: CloudArrivalWriteLifetime())
    let directory = root.appendingPathComponent("catalog-publication-receipts")
    try Data("damaged journal directory".utf8).write(to: directory)
    do { _ = try await journal.acceptedPublication(recipient: recipient()); XCTFail("Damaged directory became empty") }
    catch ArrivalReceiveFailure.diskIO {}
    do { _ = try await journal.acceptedPublication(requestId: UUID().uuidString.lowercased()); XCTFail("Damaged directory became missing receipt") }
    catch ArrivalReceiveFailure.diskIO {}
    await journal.close()
  }

}
