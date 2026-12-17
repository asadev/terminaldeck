import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Write-only evidence: synthetic signatures and service answers, real bundle/journal/placement
/// adapters and isolated files. No installed app, account, provider or Keychain is contacted.
@Suite(.serialized)
struct ArrivalG76Tests {
  private static let subject = "76000000-0000-4000-8000-000000000001"
  private static let device = "76000000-0000-4000-8000-000000000002"
  private static let otherSubject = "76000000-0000-4000-8000-000000000003"
  private static func root(_ epoch: Int) -> Data { Data(repeating: UInt8(epoch), count: 32) }

  private actor Sink {
    var bytes = Data()
    func append(_ data: Data) { bytes.append(data) }
  }
  private actor Samples {
    var values: [ArrivalTransferSample] = []
    func append(_ value: ArrivalTransferSample) { values.append(value) }
    func clear() { values.removeAll() }
  }
  private actor Gate {
    var entered = false
    var released = false
    var waiter: CheckedContinuation<Void, Never>?
    var started: CheckedContinuation<Void, Never>?
    func enter() async {
      entered = true
      started?.resume()
      started = nil
      if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func wait() async { if !entered { await withCheckedContinuation { started = $0 } } }
    func release() { released = true; waiter?.resume(); waiter = nil }
  }
  private actor Parts: ArrivalReceiveMeasuredPartPort, ArrivalReceiveTrustPort {
    let key: CloudPublicJWK
    var bundles: [String: ArrivalSealedBundle] = [:]
    var calls = 0
    var reads = 0
    var corrupt = Set<String>()
    var missing = Set<String>()
    var cached = Set<String>()
    var elapsed: UInt64? = 1_000_000
    var downloadGate: Gate?
    init(key: CloudPublicJWK) { self.key = key }
    func add(_ bundle: ArrivalSealedBundle) { bundles[bundle.descriptor.bundleId] = bundle }
    func configure(corrupt: Set<String> = [], missing: Set<String> = [], cached: Set<String> = [], elapsed: UInt64? = 1_000_000) {
      self.corrupt = corrupt; self.missing = missing; self.cached = cached; self.elapsed = elapsed
    }
    func gate(_ gate: Gate) { downloadGate = gate }
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      calls += 1
      guard !missing.contains(bundleId), let bundle = bundles[bundleId] else { throw ArrivalFailure.unavailable }
      return try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor),
        descriptor: bundle.descriptor, authorSignPublicJwk: key)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      try await downloadMeasured(descriptor: descriptor, partNumber: partNumber).bytes
    }
    func downloadMeasured(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> ArrivalReceiveDownload {
      reads += 1
      if let downloadGate { await downloadGate.enter() }
      guard partNumber == 1, let bundle = bundles[descriptor.bundleId] else { throw ArrivalFailure.unavailable }
      var bytes = bundle.ciphertext
      if corrupt.contains(descriptor.bundleId) { bytes[bytes.count - 1] ^= 1 }
      return .init(bytes: bytes, elapsedNanoseconds: cached.contains(descriptor.bundleId) ? nil : elapsed)
    }
    func authorKey(deviceId: String) throws -> CloudPublicJWK {
      // Historical service metadata is authoritative; a live-roster fallback would be a defect.
      throw ArrivalFailure.invalidSignature
    }
  }
  private actor Unlock: ArrivalUnlockPort {
    var secretReads = 0
    var brainReads = 0
    var locked = false
    func lock() { locked = true }
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) throws -> Data {
      if storageClass == .secrets {
        secretReads += 1
        if locked { throw ArrivalFailure.unavailable }
      } else { brainReads += 1 }
      return ArrivalG76Tests.root(keyEpoch)
    }
  }
  private struct Projection: ArrivalPlacementProjectionPort {
    let root: URL
    func destination(entry: ArrivalEntry) -> ArrivalPlacementDestination { .init(root: root, segments: [entry.recordId]) }
    func project(entry: ArrivalEntry, original: Read, write: Write) throws { throw ArrivalReceiveFailure.unsupportedPlacement }
    func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String { throw ArrivalReceiveFailure.unsupportedPlacement }
  }
  private final class FileOwner: ArrivalPlacementOwnerPort, Sendable {
    let lease: BackendArrivalW8Delete.Lease
    let lock = Mutex(())
    init(lease: BackendArrivalW8Delete.Lease) { self.lease = lease }
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      try lock.withLock { _ in try lease.withMutation { try operation() } }
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      let bytes = try Data(contentsOf: destination)
      return bytes.count == entry.rawBytes.value && CloudSecretsCrypto.hash(bytes) == entry.rawSha256
    }
  }
  enum ReceiptFault: CaseIterable, Sendable { case record, version, raw, normalized }
  enum Revoke: CaseIterable, Sendable { case account, attachment }
  private actor Placement: ArrivalPlacementPort, ArrivalPlacementRecoveryPort {
    let base: CloudArrivalPlacement
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    var staged = Set<String>()
    var abandoned = 0
    var commits = 0
    var receiptFault: ReceiptFault?
    var revoke: Revoke?
    var failWrite = false
    init(root: URL, account: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
      checkpoint: @escaping CloudArrivalPlacement.Checkpoint = { _ in }) {
      self.account = account; self.attachment = attachment
      base = CloudArrivalPlacement(subject: ArrivalG76Tests.subject, projection: Projection(root: root),
        owner: FileOwner(lease: .init(account: account, attachment: attachment)), checkpoint: checkpoint)
    }
    func configure(receiptFault: ReceiptFault? = nil, revoke: Revoke? = nil, failWrite: Bool = false) {
      self.receiptFault = receiptFault; self.revoke = revoke; self.failWrite = failWrite
    }
    func stage(entry: ArrivalEntry) async throws {
      staged.insert(entry.recordId)
      try await base.stage(entry: entry)
    }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await base.write(entry: entry, offset: offset, bytes: bytes)
      if failWrite { throw ArrivalReceiveFailure.diskIO }
      if let revoke {
        switch revoke { case .account: account.invalidate(); case .attachment: attachment.invalidate() }
      }
    }
    func recover(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt? {
      let receipt = try await base.recover(entry: entry)
      if receipt != nil { staged.remove(entry.recordId) }
      return receipt
    }
    func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      let receipt = try await base.verifyAndCommit(entry: entry)
      commits += 1
      staged.remove(entry.recordId)
      guard let receiptFault else { return receipt }
      return .init(recordId: receiptFault == .record ? "wrong-original" : receipt.recordId,
        versionId: receiptFault == .version ? UUID().uuidString.lowercased() : receipt.versionId,
        rawSha256: receiptFault == .raw ? String(repeating: "0", count: 64) : receipt.rawSha256,
        normalizedSha256: receiptFault == .normalized ? String(repeating: "1", count: 64) : receipt.normalizedSha256)
    }
    func abandon(entry: ArrivalEntry) async throws {
      try await base.abandon(entry: entry)
      abandoned += 1
      staged.remove(entry.recordId)
    }
  }
  private struct Object: Sendable {
    let entry: ArrivalEntry
    let bundle: ArrivalSealedBundle
    let bytes: Data
  }
  enum NestedFault: CaseIterable, Sendable {
    case none, duplicateFile, wrongFileVersion, wrongFileHash, wrongRoot, wrongProject, futureEpoch, wrongClass, missingHistoryReference, missingFile
  }
  private struct Lab: Sendable {
    let signing: P256.Signing.PrivateKey
    let parts: Parts
    let unlock = Unlock()
    init() throws {
      let signing = P256.Signing.PrivateKey()
      self.signing = signing
      self.parts = Parts(key: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation))
    }
    var signer: CloudSyncSigner {
      let key = signing
      return { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) }
    }
    func object(_ id: String, bytes: Data, kind: String = "project-folders", storage: CloudStorageClass = .brain,
      epoch: Int = 1, project: String? = "p", version: String = UUID().uuidString.lowercased(),
      payloadType: String = "file", payload: CloudValue = CloudValue(.object([])), path: PortablePath? = nil) async throws -> Object {
      let hash = CloudSecretsCrypto.hash(bytes)
      let manifest = ArrivalManifestSlice(entryId: id, versionId: version, fileOffset: .zero,
        partOffset: .zero, length: try .init(Int64(bytes.count)), sha256: hash)
      let bundle = try await CloudArrivalBundle(context: .init(subject: ArrivalG76Tests.subject, projectId: project,
        kind: kind, storageClass: storage, keyEpoch: epoch, createdBy: ArrivalG76Tests.device, createdAt: 100)).seal(
        manifest: [manifest], rootKey: ArrivalG76Tests.root(epoch), signer: signer, read: ArrivalG76Tests.reader(bytes))
      await parts.add(bundle)
      let entry = ArrivalEntry(kind: kind, recordId: id, projectId: project, rootId: "r", versionId: version,
        parents: [], originDeviceId: ArrivalG76Tests.device, modifiedAt: 100, storageClass: storage, keyEpoch: epoch,
        platforms: [.macos], path: path, payloadType: payloadType, payload: payload,
        rawBytes: try .init(Int64(bytes.count)), rawSha256: hash,
        slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero, length: manifest.length, sha256: hash)])
      return .init(entry: entry, bundle: bundle, bytes: bytes)
    }
    func nested(_ fault: NestedFault = .none, shared: Object? = nil) async throws -> (outer: Object, inner: Object) {
      let inner: Object
      if let shared { inner = shared }
      else {
        inner = try await object("history-original", bytes: Data("retained complete Git pack".utf8), kind: "code",
          storage: fault == .wrongClass ? .brain : .secrets, epoch: fault == .futureEpoch ? 3 : 1,
          project: fault == .wrongProject ? "q" : "p")
      }
      let path = try PortablePath(anchor: .project, projectId: "p", rootId: "r")
      let version = UUID().uuidString.lowercased()
      let facts = CloudArrivalRepositoryFacts(repoId: "repo", projectId: "p", rootId: fault == .wrongRoot ? "wrong-root" : "r",
        path: path, objectFormat: "sha1", remotes: [], refs: [], head: .init(ref: nil, oid: nil), stashes: [],
        worktrees: [], submodules: [], lfs: [], historyObjects: fault == .missingHistoryReference ? [] :
          inner.entry.slices.map { .init(bundleId: $0.bundleId, prerequisites: [], sha256: inner.entry.rawSha256, full: true) },
        requiredObjectIds: [], snapshotId: version,
        parents: [], sourceStable: true)
      let file = ArrivalGitCaptureFile(entryId: inner.entry.recordId,
        versionId: fault == .wrongFileVersion ? UUID().uuidString.lowercased() : inner.entry.versionId,
        role: .history, bytes: inner.entry.rawBytes, sha256: fault == .wrongFileHash ? String(repeating: "a", count: 64) : inner.entry.rawSha256,
        prerequisites: [], full: true, storageClass: fault == .wrongClass ? .brain : .secrets, slices: inner.entry.slices)
      let capture = ArrivalGitCaptureResult(facts: facts, files: fault == .missingFile ? [] : fault == .duplicateFile ? [file, file] : [file])
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let body = try encoder.encode(capture)
      let outer = try await object("git-repository-" + CloudSecretsCrypto.hash(Data("repo".utf8)), bytes: body,
        kind: "code", storage: .secrets, epoch: 2, version: version, payloadType: "td-arrival-code-1",
        payload: CloudValue(.object([.init("repoId", .string("repo"))])), path: path)
      return (outer, inner)
    }
    func members(_ objects: [Object]) throws -> [ArrivalIndexMember] {
      try objects.map { .init(bundleId: $0.bundle.descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash($0.bundle.descriptor)) }
    }
    func index(_ entries: [ArrivalEntry], members: [ArrivalIndexMember]? = nil, complete: Bool = true,
      inventory: ArrivalInventory? = nil, classReferences: [ArrivalEntry]? = nil, suffix: Data = Data()) async throws -> ArrivalIndexAnswer {
      let all = entries + (classReferences ?? [])
      let inventory = try inventory ?? CloudArrivalAccountCatalog.inventory(all, expectedKinds: Set(all.map(\.kind)), complete: complete)
      var body: Data
      if let classReferences {
        let sink = Sink()
        try await ArrivalCatalogClassCodec.encode(ordinaryEntries: entries, protectedReferenceEntries: classReferences,
          emit: { await sink.append($0) })
        let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero],
          scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
        body = try CloudArrivalWire.encode(header) + Data([10]) + (await sink.bytes)
      } else {
        let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero],
          scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: inventory.bytes)
        body = try CloudArrivalWire.encode(header) + Data([10])
        for entry in CloudArrivalAccountCatalog.ordered(entries) { body += try CloudArrivalWire.encode(entry) + Data([10]) }
      }
      body.append(suffix)
      let sink = Sink()
      let indexBytes = body
      let descriptor = try await CloudArrivalBundle(context: .init(subject: ArrivalG76Tests.subject, projectId: nil,
        kind: "catalog", storageClass: .brain, keyEpoch: 1, createdBy: ArrivalG76Tests.device, createdAt: 100,
        format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: ArrivalG76Tests.root(1), signer: signer,
        read: ArrivalG76Tests.reader(indexBytes), validateLine: { _, _ in }, emit: { _, data in await sink.append(data) })
      await parts.add(.init(descriptor: descriptor, ciphertext: await sink.bytes))
      let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
        parentGeneration: .zero, descriptorHash: try CloudArrivalWire.descriptorHash(descriptor),
        indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "", members: members)
      return try await signed(draft)
    }
    func signed(_ draft: ArrivalPublishIndexRequest, account: String = ArrivalG76Tests.subject) async throws -> ArrivalIndexAnswer {
      .init(requestId: draft.requestId, generation: try .init(draft.parentGeneration.value + 1), descriptorHash: draft.descriptorHash,
        indexBundleIds: draft.indexBundleIds, inventory: draft.inventory, createdBy: ArrivalG76Tests.device,
        signature: try await signer(CloudArrivalWire.indexSignatureMessage(subject: account, request: draft)), members: draft.members,
        publisherSignPublicJwk: try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation), committedAt: 12_345)
    }
    func receiver(_ placement: any ArrivalPlacementPort, subject: String = ArrivalG76Tests.subject,
      parts supplied: (any ArrivalReceivePartPort)? = nil,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition = { _ in .required }) -> CloudArrivalReceiver {
      .init(subject: subject, parts: supplied ?? parts, trust: parts, unlock: unlock, placement: placement, disposition: disposition)
    }
  }
  private static func reader(_ bytes: Data) -> CloudArrivalBundle.Read {
    { offset, maximum in
      guard offset >= 0, offset <= bytes.count else { throw ArrivalFailure.invalidLayout }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + maximum))
    }
  }
  private static func scratch() throws -> URL {
    let root = Bundle(for: ArrivalB10CompositionTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g76-" + UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root.resolvingSymlinksInPath()
  }
  private static func placement(_ root: URL) -> Placement {
    .init(root: root, account: .init(), attachment: .init())
  }

  @Test func signedNestedBytesReplaceEnvelopeBytesAndRetainS14Publication() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), capture = try await lab.nested(), placement = Self.placement(root)
    let answer = try await lab.index([capture.outer.entry], members: lab.members([capture.outer, capture.inner]))
    let index = try await lab.receiver(placement).readAccountCatalog(answer)
    #expect(index.publication == answer)
    #expect(index.publication?.committedAt == 12_345)
    #expect(index.sourceInventory?.bytes == capture.inner.entry.rawBytes.value)
    #expect(index.sourceInventory?.bytes != capture.outer.entry.rawBytes.value)
    #expect(index.sourceOriginals?.map(\.recordId) == [capture.inner.entry.recordId])
    #expect(index.inventory == answer.inventory)
    #expect(await placement.commits == 0)
  }

  @Test func twoDistinctOriginalsSharingOneSignedPartKeepDisjointByteRanges() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), original = try await lab.nested(), data = original.inner.bytes
    let version = UUID().uuidString.lowercased(), count = try ArrivalCounter(Int64(data.count))
    let hash = CloudSecretsCrypto.hash(data)
    let manifests = [ArrivalManifestSlice(entryId: original.inner.entry.recordId, versionId: original.inner.entry.versionId,
      fileOffset: .zero, partOffset: .zero, length: count, sha256: hash),
      ArrivalManifestSlice(entryId: "other-history", versionId: version, fileOffset: .zero, partOffset: count, length: count, sha256: hash)]
    let bundle = try await CloudArrivalBundle(context: .init(subject: Self.subject, projectId: "p", kind: "code",
      storageClass: .secrets, keyEpoch: 1, createdBy: Self.device, createdAt: 100)).seal(manifest: manifests,
      rootKey: Self.root(1), signer: lab.signer, read: Self.reader(data + data))
    await lab.parts.add(bundle)
    let files = manifests.map { slice in ArrivalGitCaptureFile(entryId: slice.entryId, versionId: slice.versionId,
      role: .history, bytes: slice.length, sha256: slice.sha256, prerequisites: [], full: true, storageClass: .secrets,
      slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: slice.partOffset, length: slice.length, sha256: slice.sha256)]) }
    let prior = try JSONDecoder().decode(ArrivalGitCaptureResult.self, from: original.outer.bytes)
    let facts = prior.facts.withHistoryObjects(files.map { .init(bundleId: bundle.descriptor.bundleId,
      prerequisites: [], sha256: $0.sha256, full: true) })
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let outer = try await lab.object(original.outer.entry.recordId, bytes: encoder.encode(ArrivalGitCaptureResult(facts: facts, files: files)),
      kind: "code", storage: .secrets, epoch: 2, version: facts.snapshotId, payloadType: "td-arrival-code-1",
      payload: original.outer.entry.payload, path: facts.path)
    let member = ArrivalIndexMember(bundleId: bundle.descriptor.bundleId, descriptorHash: try CloudArrivalWire.descriptorHash(bundle.descriptor))
    let answer = try await lab.index([outer.entry], members: lab.members([outer]) + [member])
    let index = try await lab.receiver(Self.placement(root)).readAccountCatalog(answer)
    #expect(index.sourceInventory?.count == 2)
    #expect(index.sourceInventory?.bytes == Int64(data.count * 2))
    #expect(index.sourceOriginals?.allSatisfy { $0.rawSha256 == hash } == true)
  }

  @Test func sameOriginalSharedAcrossSnapshotsCountsOnce() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), first = try await lab.nested(), second = try await lab.nested(shared: first.inner)
    let members = try lab.members([first.outer, second.outer, first.inner])
    let answer = try await lab.index([first.outer.entry, second.outer.entry], members: members)
    let index = try await lab.receiver(Self.placement(root)).readAccountCatalog(answer)
    #expect(index.sourceInventory?.count == 1)
    #expect(index.sourceInventory?.bytes == first.inner.entry.rawBytes.value)
  }

  @Test(arguments: NestedFault.allCases.filter { $0 != .none })
  func invalidAuthenticatedNestedEvidenceCannotIssueVerifiedIndex(_ fault: NestedFault) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), capture = try await lab.nested(fault), placement = Self.placement(root)
    let answer = try await lab.index([capture.outer.entry], members: lab.members([capture.outer, capture.inner]))
    await #expect(throws: (any Error).self) { _ = try await lab.receiver(placement).readAccountCatalog(answer) }
    #expect(await placement.commits == 0)
  }

  enum MemberFault: CaseIterable, Sendable { case absent, missing, duplicate, mismatch, unrelated }
  @Test(arguments: MemberFault.allCases)
  func signedMemberSetMustBeExactAndDisjoint(_ fault: MemberFault) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), capture = try await lab.nested(), placement = Self.placement(root)
    var members = try lab.members([capture.outer, capture.inner])
    switch fault {
    case .absent: break
    case .missing: members.removeLast()
    case .duplicate: members.append(members[0])
    case .mismatch: members[1] = .init(bundleId: members[1].bundleId, descriptorHash: String(repeating: "a", count: 64))
    case .unrelated:
      let extra = try await lab.object("unrelated", bytes: Data("not referenced".utf8))
      members += try lab.members([extra])
    }
    let answer = try await lab.index([capture.outer.entry], members: fault == .absent ? nil : members)
    await #expect(throws: (any Error).self) { _ = try await lab.receiver(placement).readAccountCatalog(answer) }
    #expect(await placement.staged.isEmpty)
  }

  @Test func missingCurrentDescriptorDoesNotBecomeAnEmptyOriginalSet() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), capture = try await lab.nested()
    let answer = try await lab.index([capture.outer.entry], members: lab.members([capture.outer, capture.inner]))
    await lab.parts.configure(missing: [capture.inner.bundle.descriptor.bundleId])
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await lab.receiver(Self.placement(root)).readAccountCatalog(answer)
    }
  }

  @Test func nestedCiphertextTamperCannotIssueSourceByteProof() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), capture = try await lab.nested(), samples = Samples()
    let answer = try await lab.index([capture.outer.entry], members: lab.members([capture.outer, capture.inner]))
    await lab.parts.configure(corrupt: [capture.inner.bundle.descriptor.bundleId])
    let receiver = lab.receiver(Self.placement(root))
    let token = await receiver.arrivalObserveTransfers { await samples.append($0) }
    await #expect(throws: (any Error).self) { _ = try await receiver.readAccountCatalog(answer) }
    #expect(await samples.values.allSatisfy { $0.bundleId != capture.inner.bundle.descriptor.bundleId })
    await receiver.arrivalRemoveTransferObserver(token)
  }

  @Test func originalAndBranchCountersRejectOverflowWithoutWrapping() throws {
    func huge(_ id: String, bytes: Int64) throws -> ArrivalEntry {
      .init(kind: "memory", recordId: id, projectId: nil, rootId: nil, versionId: UUID().uuidString.lowercased(),
        parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
        payloadType: "record", payload: CloudValue(.object([])), rawBytes: try .init(bytes),
        rawSha256: CloudSecretsCrypto.hash(Data()), slices: [])
    }
    #expect(throws: ArrivalFailure.invalidLayout) { _ = try ArrivalWholeSetProof.records([huge("first", bytes: Int64.max), huge("last", bytes: 1)]) }
    let hash = CloudSecretsCrypto.hash(Data())
    #expect(throws: ArrivalFailure.invalidLayout) {
      _ = try ArrivalWholeSetProof.branches([.init(id: "first", summary: .init(count: Int64.max, bytes: 0, root: hash)),
        .init(id: "last", summary: .init(count: 1, bytes: 0, root: hash))])
    }
  }

  @Test func lockedProtectedPartitionDoesNotRequireSecretIndexOrKeyForOrdinaryProof() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), ordinary = try await lab.object("note", bytes: Data("ordinary".utf8), kind: "memory", project: nil)
    let protected = try await lab.object("opaque-key-id", bytes: Data("synthetic protected material".utf8), kind: "keys", storage: .secrets, project: nil)
    let answer = try await lab.index([ordinary.entry], members: lab.members([ordinary, protected]), classReferences: [protected.entry])
    await lab.unlock.lock()
    await lab.parts.configure(missing: [protected.bundle.descriptor.bundleId])
    let placement = Self.placement(root), receiver = lab.receiver(placement)
    let cut = try await receiver.readCatalogClassCut(answer)
    #expect(cut.ordinaryEntries == [ordinary.entry])
    #expect(cut.protectedReferenceEntries == [protected.entry])
    #expect(cut.protectedPartitions == answer.inventory.leaves?.filter { $0.kind == "keys" })
    #expect(!cut.protectedVerified)
    #expect(cut.publication.members == answer.members)
    #expect(await lab.unlock.secretReads == 0)
    let result = try await receiver.receive(cut)
    #expect(result.receipts.map(\.recordId) == [ordinary.entry.recordId])
    #expect(try Data(contentsOf: root.appendingPathComponent(ordinary.entry.recordId)) == ordinary.bytes)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(protected.entry.recordId).path))
    #expect(await lab.unlock.secretReads == 0)
  }

  @Test func ordinaryCutCannotBePlacedUnderAnotherAccount() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), ordinary = try await lab.object("file", bytes: Data("ordinary account data".utf8))
    let answer = try await lab.index([ordinary.entry], members: lab.members([ordinary]), classReferences: [])
    let placement = Self.placement(root), cut = try await lab.receiver(placement).readCatalogClassCut(answer)
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await lab.receiver(placement, subject: Self.otherSubject).receive(cut)
    }
    #expect(await placement.staged.isEmpty)
    #expect(await placement.commits == 0)
  }

  @Test func mixedKindPartitionRetainsTheProtectedRootAndDoesNotFabricateAFullIndex() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), ordinary = try await lab.object("ordinary-browser", bytes: Data("history".utf8), kind: "browser", project: nil)
    let protected = try await lab.object("opaque-browser", bytes: Data("synthetic cookie".utf8), kind: "browser", storage: .secrets, project: nil)
    let answer = try await lab.index([ordinary.entry], members: lab.members([ordinary, protected]), classReferences: [protected.entry])
    let receiver = lab.receiver(Self.placement(root))
    let cut = try await receiver.readCatalogClassCut(answer)
    #expect(cut.protectedPartitions == answer.inventory.leaves)
    #expect(cut.publication.inventory.bytes.value == ordinary.entry.rawBytes.value + protected.entry.rawBytes.value)
    #expect(!cut.protectedVerified)
    // The legacy full-index decoder must never accept a class cut as a placement capability.
    await #expect(throws: (any Error).self) { _ = try await receiver.readAccountCatalog(answer) }
  }

  @Test func falseSignedPartitionRootFailsOrdinaryConstruction() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), ordinary = try await lab.object("note", bytes: Data("metadata".utf8), kind: "memory", project: nil)
    let inventory = try CloudArrivalAccountCatalog.inventory([ordinary.entry], expectedKinds: ["memory"], complete: true)
    let wrong = ArrivalInventory(complete: true, items: inventory.items, bytes: inventory.bytes, root: inventory.root,
      kinds: inventory.kinds, leaves: [.init(kind: "memory", projectId: nil, items: inventory.items, bytes: inventory.bytes,
        root: String(repeating: "0", count: 64))])
    let answer = try await lab.index([ordinary.entry], members: lab.members([ordinary]), inventory: wrong, classReferences: [])
    await #expect(throws: (any Error).self) { _ = try await lab.receiver(Self.placement(root)).readCatalogClassCut(answer) }
  }

  @Test func authenticatedTrailingFrameCannotTurnAPrefixIntoAClassCut() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), answer = try await lab.index([], members: [], classReferences: [], suffix: Data("{}\n".utf8))
    await #expect(throws: (any Error).self) { _ = try await lab.receiver(Self.placement(root)).readCatalogClassCut(answer) }
  }

  @Test func unopenedReferenceCannotOmitSignedMemberOrProjectLeaf() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), protected = try await lab.object("protected", bytes: Data("protected".utf8), kind: "keys", storage: .secrets)
    let answer = try await lab.index([], members: [], classReferences: [protected.entry])
    await #expect(throws: (any Error).self) { _ = try await lab.receiver(Self.placement(root)).readCatalogClassCut(answer) }
  }

  @Test(arguments: [true, false])
  func explicitZeroAndIncompleteInventoryRemainDifferent(_ complete: Bool) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), receiver = lab.receiver(Self.placement(root))
    let answer = try await lab.index([], members: [], complete: complete)
    let index = try await receiver.readAccountCatalog(answer)
    let result = try await receiver.receive(index)
    #expect(index.sourceInventory?.bytes == 0)
    #expect(index.scanComplete == complete)
    #expect(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result) == complete)
    let cutAnswer = try await lab.index([], members: [], complete: complete, classReferences: [])
    let cut = try await receiver.readCatalogClassCut(cutAnswer)
    #expect(cut.protectedVerified == complete)
  }

  @Test func wrongAccountSignatureFailsBeforeAnyKeyOrPlacementWork() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), placement = Self.placement(root), answer = try await lab.index([])
    await #expect(throws: (any Error).self) {
      _ = try await lab.receiver(placement, subject: Self.otherSubject).readAccountCatalog(answer)
    }
    #expect(await lab.unlock.brainReads == 0)
    #expect(await placement.commits == 0)
  }

  @Test func changedPublicationSignatureDoesNotExposeS14ContextOrEmitATransfer() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), answer = try await lab.index([]), samples = Samples()
    let wrongKey = P256.Signing.PrivateKey()
    let signature = CloudSecretsCrypto.encode(try wrongKey.signature(for: Data("unrelated publication".utf8)).rawRepresentation)
    let changed = ArrivalIndexAnswer(requestId: answer.requestId, generation: answer.generation,
      descriptorHash: answer.descriptorHash, indexBundleIds: answer.indexBundleIds, inventory: answer.inventory,
      createdBy: answer.createdBy, signature: signature, members: answer.members,
      publisherSignPublicJwk: answer.publisherSignPublicJwk, committedAt: answer.committedAt)
    let receiver = lab.receiver(Self.placement(root))
    let token = await receiver.arrivalObserveTransfers { await samples.append($0) }
    await #expect(throws: (any Error).self) { _ = try await receiver.readAccountCatalog(changed) }
    #expect(await lab.parts.reads == 0)
    #expect(await samples.values.isEmpty)
    await receiver.arrivalRemoveTransferObserver(token)
  }

  @Test func verifiedIndexCannotBeReceivedByAnotherAccount() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), placement = Self.placement(root), answer = try await lab.index([])
    let index = try await lab.receiver(placement).readAccountCatalog(answer)
    await #expect(throws: ArrivalFailure.identityMismatch) {
      _ = try await lab.receiver(placement, subject: Self.otherSubject).receive(index)
    }
    #expect(await placement.staged.isEmpty)
  }

  @Test(arguments: ReceiptFault.allCases)
  func wrongOwnerReceiptNeverCountsAsArrived(_ fault: ReceiptFault) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("original bytes".utf8)), placement = Self.placement(root)
    await placement.configure(receiptFault: fault)
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer), result = try await receiver.receive(index)
    #expect(result.receipts.isEmpty)
    #expect(result.retained.map(\.reason) == ["owner_verification"])
    #expect(!ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result))
    #expect(await placement.abandoned == 0)
    #expect(await placement.staged.isEmpty)
    await placement.configure()
    let recovered = try await receiver.receive(index)
    #expect(recovered.receipts.count == 1)
    #expect(try Data(contentsOf: root.appendingPathComponent("file")) == object.bytes)
  }

  @Test func repeatedReceiptCannotSubstituteForAnotherOriginal() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), first = try await lab.object("first", bytes: Data("one".utf8)), second = try await lab.object("second", bytes: Data("two".utf8))
    let receiver = lab.receiver(Self.placement(root)), answer = try await lab.index([first.entry, second.entry], members: lab.members([first, second]))
    let index = try await receiver.readAccountCatalog(answer), result = try await receiver.receive(index)
    #expect(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result))
    let firstReceipt = try #require(result.receipts.first)
    let replay = ArrivalReceiveResult(receipts: [firstReceipt, firstReceipt], retained: [], retryParts: [])
    #expect(!ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: replay))
    #expect(try !ArrivalWholeSetProof.isHere(index: index, localEntries: index.entries, result: replay,
      expectedSources: ["owner"], completedSources: ["owner"], failedScans: 0))
  }

  @Test(arguments: Revoke.allCases)
  func accountAndAttachmentRevocationAreCheckedInsideTheActualFinalWriter(_ revoke: Revoke) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("durable original".utf8)), placement = Self.placement(root)
    await placement.configure(revoke: revoke)
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer)
    await #expect(throws: CancellationError.self) { _ = try await receiver.receive(index) }
    #expect(await placement.commits == 0)
    #expect(await placement.abandoned == 1)
    #expect(await placement.staged.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("file").path))
  }

  @Test func diskFailureAbandonsOnlyItsPrivateStageAndKeepsOtherFiles() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let sentinel = root.appendingPathComponent("existing-local")
    try Data("preserve".utf8).write(to: sentinel)
    let lab = try Lab(), object = try await lab.object("incoming", bytes: Data("partial".utf8)), placement = Self.placement(root)
    await placement.configure(failWrite: true)
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer), result = try await receiver.receive(index)
    #expect(result.receipts.isEmpty)
    #expect(result.retained.count == 1)
    #expect(await placement.abandoned == 1)
    #expect(await placement.staged.isEmpty)
    #expect(try Data(contentsOf: sentinel) == Data("preserve".utf8))
  }

  @Test func lostAcknowledgementAfterRenamePreservesTheActualRecoveryJournal() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("durably renamed original".utf8)), failures = Counter()
    let placement = Placement(root: root, account: .init(), attachment: .init(), checkpoint: { phase in
      if case .renamed = phase, failures.count == 0 {
        failures.increment()
        throw ArrivalReceiveFailure.diskIO
      }
    })
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer), first = try await receiver.receive(index)
    #expect(first.receipts.isEmpty)
    #expect(first.retained.count == 1)
    #expect(await placement.abandoned == 0)
    #expect(try Data(contentsOf: root.appendingPathComponent("file")) == object.bytes)
    let reads = await lab.parts.reads
    let recovered = try await receiver.receive(index)
    #expect(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: recovered))
    #expect(await lab.parts.reads == reads)
    #expect(await placement.staged.isEmpty)
  }

  @Test func actualScratchPlacementFsyncsReadsBackAndRecoversWithoutAnotherTransfer() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("read back this original".utf8)), placement = Self.placement(root)
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer), first = try await receiver.receive(index)
    let reads = await lab.parts.reads
    let second = try await receiver.receive(index)
    #expect(first.receipts == second.receipts)
    #expect(try Data(contentsOf: root.appendingPathComponent("file")) == object.bytes)
    #expect(await lab.parts.reads == reads)
    #expect(await placement.staged.isEmpty)
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice])
  func intentionalAbsenceNeverBecomesPhysicalArrivalOrStartsAStage(_ disposition: ArrivalLocalDisposition) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("kept in Cloud".utf8)), placement = Self.placement(root)
    let receiver = lab.receiver(placement, disposition: { _ in disposition })
    let answer = try await lab.index([object.entry], members: lab.members([object])), index = try await receiver.readAccountCatalog(answer)
    let result = try await receiver.receive(index)
    #expect(result.receipts.isEmpty)
    #expect(result.intentionalAbsences.map(\.reason) == [disposition])
    #expect(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result))
    #expect(try !ArrivalWholeSetProof.isHere(index: index, localEntries: [], result: result,
      expectedSources: ["owner"], completedSources: ["owner"], failedScans: 0))
    #expect(await placement.staged.isEmpty)
  }

  @Test func onlyAuthenticatedSuccessfulTransfersEmitOncePerCipherPart() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("measured".utf8)), placement = Self.placement(root), samples = Samples()
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let token = await receiver.arrivalObserveTransfers { await samples.append($0) }
    let index = try await receiver.readAccountCatalog(answer)
    await samples.clear()
    await lab.parts.configure(corrupt: [object.bundle.descriptor.bundleId])
    let failed = try await receiver.receive(index)
    #expect(failed.receipts.isEmpty)
    #expect(await samples.values.isEmpty)
    await lab.parts.configure()
    let success = try await receiver.receive(index)
    #expect(success.receipts.count == 1)
    _ = try await receiver.receive(index)
    let values = await samples.values
    #expect(values.count == 1)
    #expect(values.first?.bundleId == object.bundle.descriptor.bundleId)
    #expect(values.first?.bytes == object.bundle.descriptor.cipherBytes.value)
    #expect(values.first?.elapsedNanoseconds == 1_000_000)
    #expect(values.allSatisfy { if case .download = $0.direction { return true }; return false })
    await receiver.arrivalRemoveTransferObserver(token)
  }

  @Test(arguments: [UInt64(0), nil])
  func zeroOrUnmeasuredSamplesCannotInventThroughput(_ elapsed: UInt64?) async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), samples = Samples(), receiver = lab.receiver(Self.placement(root))
    let answer = try await lab.index([])
    await lab.parts.configure(elapsed: elapsed)
    let token = await receiver.arrivalObserveTransfers { await samples.append($0) }
    _ = try await receiver.readAccountCatalog(answer)
    #expect(await samples.values.isEmpty)
    await receiver.arrivalRemoveTransferObserver(token)
  }

  @Test func observerRemovalWaitsForItsCallbackAndDoesNotDetachAnotherObserver() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), receiver = lab.receiver(Self.placement(root)), gate = Gate(), samples = Samples()
    let first = try await lab.index([])
    let blocked = await receiver.arrivalObserveTransfers { _ in await gate.enter() }
    let survivor = await receiver.arrivalObserveTransfers { await samples.append($0) }
    let read = Task { try await receiver.readAccountCatalog(first) }
    await gate.wait()
    let drained = Counter()
    let removal = Task { await receiver.arrivalRemoveTransferObserver(blocked); drained.increment() }
    let repeatedRemoval = Task { await receiver.arrivalRemoveTransferObserver(blocked); drained.increment() }
    await Task.yield()
    #expect(drained.count == 0)
    await gate.release()
    _ = try await read.value
    await removal.value
    await repeatedRemoval.value
    #expect(drained.count == 2)
    let before = await samples.values.count
    let next = try await lab.index([])
    _ = try await receiver.readAccountCatalog(next)
    #expect(await samples.values.count == before + 1)
    await receiver.arrivalRemoveTransferObserver(survivor)
  }

  @Test func callerCancellationDuringDownloadDrainsTheOwnedStage() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), placement = Self.placement(root), object = try await lab.object("file", bytes: Data("cancel this request".utf8))
    let receiver = lab.receiver(placement), answer = try await lab.index([object.entry], members: lab.members([object]))
    let index = try await receiver.readAccountCatalog(answer), gate = Gate()
    await lab.parts.gate(gate)
    let task = Task { try await receiver.receive(index) }
    await gate.wait()
    task.cancel()
    await gate.release()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(await placement.staged.isEmpty)
    #expect(await placement.abandoned == 1)
    #expect(await placement.commits == 0)
  }

  @Test func constructionAndObserverRegistrationHaveNoOwnerOrKeyIO() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), receiver = lab.receiver(Self.placement(root))
    let token = await receiver.arrivalObserveTransfers { _ in }
    await receiver.arrivalRemoveTransferObserver(token)
    #expect(await lab.parts.calls == 0)
    #expect(await lab.parts.reads == 0)
    #expect(await lab.unlock.brainReads == 0)
    #expect(await lab.unlock.secretReads == 0)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  enum Activation: CaseIterable, Sendable { case off, legacy, free, absentOwner }
  private actor HTTP: ArrivalHTTPPort {
    let parts: Parts
    var activation: Activation?
    var requests = 0
    var transfers = 0
    init(parts: Parts, activation: Activation? = nil) { self.parts = parts; self.activation = activation }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      requests += 1
      let id = try #require(request.value(forHTTPHeaderField: "X-TD-Request"))
      let url = try #require(request.url), path = url.path
      if path.hasSuffix("/capabilities") {
        if activation == .legacy { return .init(status: 404, body: Data()) }
        let answer = ArrivalCapabilities(requestId: id, protocolName: CloudArrivalWire.protocolName,
          enabled: true, storageEntitled: activation != .free, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
          maxPartBytes: try .init(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: CloudArrivalWire.maximumParts,
          transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: CloudArrivalWire.maximumControlBytes,
          storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
          unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
        return try .init(status: 200, body: CloudArrivalWire.encode(answer))
      }
      let segments = path.split(separator: "/").map(String.init)
      if path.hasSuffix("/descriptor"), segments.count >= 2 {
        let metadata = try await parts.descriptor(bundleId: segments[segments.count - 2])
        let answer = ArrivalDescriptorAnswer(requestId: id, descriptorHash: metadata.descriptorHash,
          descriptor: metadata.descriptor, authorSignPublicJwk: metadata.authorSignPublicJwk)
        return try .init(status: 200, body: CloudArrivalWire.encode(answer))
      }
      if path.hasSuffix("/tickets"), segments.count >= 2 {
        let bundleId = segments[segments.count - 2]
        let body = try #require(request.httpBody)
        let query = try CloudArrivalWire.decode(ArrivalTicketsRequest.self, from: body)
        #expect(query.direction == "download")
        let tickets = query.partNumbers.map { ArrivalTransferTicket(n: $0, url: "https://arrival.test/v1/transfers/" + bundleId,
          method: "GET", headers: [:], expiresAt: 5000) }
        return try .init(status: 200, body: CloudArrivalWire.encode(ArrivalTicketsAnswer(requestId: id, tickets: tickets)))
      }
      if path.hasPrefix("/v1/transfers/"), let bundleId = segments.last {
        transfers += 1
        let metadata = try await parts.descriptor(bundleId: bundleId)
        let bytes = try await parts.download(descriptor: metadata.descriptor, partNumber: 1)
        #expect(bytes.count <= maximumResponseBytes)
        return .init(status: 200, body: bytes)
      }
      throw ArrivalFailure.invalidWire
    }
  }
  private struct Auth: CloudAuthenticationPort, ArrivalTransferProofPort {
    func credentials() -> CloudAuthSession {
      .init(accessToken: "synthetic-access", refreshToken: "synthetic-refresh", expiresAt: 5000,
        user: .init(id: ArrivalG76Tests.subject, displayName: "Synthetic"), capabilities: .init(features: []))
    }
    func deviceRegistration() -> CloudDeviceRegistration {
      let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: "unused", y: "unused")
      return .init(deviceId: ArrivalG76Tests.device, label: "Synthetic", platform: .macos,
        appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) -> CloudRequestProof {
      .init(deviceId: ArrivalG76Tests.device, time: timestamp, requestId: requestId, signature: "synthetic-proof")
    }
    func signTransfer(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) -> CloudRequestProof {
      signRequest(method: method, pathAndQuery: pathAndQuery, body: body, timestamp: timestamp, requestId: requestId)
    }
  }
  private static func transport(_ http: HTTP, enabled: Bool = true) throws -> CloudArrivalTransport {
    let endpoint = try CloudSyncEndpoint(base: #require(URL(string: "https://arrival.test/v1")), environment: .test, objectHosts: ["arrival.test"])
    return try .init(endpoint: endpoint, subject: .init(issuer: "https://auth.test", sub: subject), auth: Auth(),
      transferProof: Auth(), http: http, switches: .init(arrivalV2: enabled), clock: { 1000 })
  }

  @Test func productionDownloadAdapterMeasuresOnlyTheSuccessfulNetworkRequestAndNotCacheReplay() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), object = try await lab.object("file", bytes: Data("real adapter with synthetic IO".utf8))
    let http = HTTP(parts: lab.parts), transport = try Self.transport(http)
    let cache = CloudArrivalJournal(directory: root.appendingPathComponent("cache"))
    let parts = ArrivalReceiveTransport(transport: transport, pump: ArrivalTransferPump(), cache: cache)
    let first = try await parts.downloadMeasured(descriptor: object.bundle.descriptor, partNumber: 1)
    #expect(first.bytes == object.bundle.ciphertext)
    #expect(first.elapsedNanoseconds != nil)
    let second = try await parts.downloadMeasured(descriptor: object.bundle.descriptor, partNumber: 1)
    #expect(second.bytes == first.bytes)
    #expect(second.elapsedNanoseconds == nil)
    #expect(await http.transfers == 1)
    let reopened = ArrivalReceiveTransport(transport: transport, pump: ArrivalTransferPump(),
      cache: CloudArrivalJournal(directory: root.appendingPathComponent("cache")))
    #expect(try await reopened.downloadMeasured(descriptor: object.bundle.descriptor, partNumber: 1).elapsedNanoseconds == nil)
    #expect(await http.transfers == 1)
    await transport.stop()
  }

  @Test func authenticatedSuccessfulSampleFlowsThroughTheRealTransportAndReceiver() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let lab = try Lab(), samples = Samples(), object = try await lab.object("file", bytes: Data("actual transport event".utf8))
    let answer = try await lab.index([object.entry], members: lab.members([object]))
    let http = HTTP(parts: lab.parts), transport = try Self.transport(http)
    let parts = ArrivalReceiveTransport(transport: transport, pump: ArrivalTransferPump(),
      cache: CloudArrivalJournal(directory: root.appendingPathComponent("cache")))
    let destination = root.appendingPathComponent("destination")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let receiver = lab.receiver(Self.placement(destination), parts: parts)
    let token = await receiver.arrivalObserveTransfers { await samples.append($0) }
    let index = try await receiver.readAccountCatalog(answer), result = try await receiver.receive(index)
    #expect(ArrivalWholeSetProof.requiredSetIsComplete(index: index, result: result))
    let transferred = await samples.values
    #expect(transferred.count == 2)
    #expect(Set(transferred.map(\.bundleId)) == Set(answer.indexBundleIds + [object.bundle.descriptor.bundleId]))
    #expect(transferred.first { $0.bundleId == object.bundle.descriptor.bundleId }?.bytes == Int64(object.bundle.ciphertext.count))
    #expect(await http.transfers == 2)
    #expect(try Data(contentsOf: destination.appendingPathComponent("file")) == object.bytes)
    await receiver.arrivalRemoveTransferObserver(token)
    await transport.stop()
  }

  @Test(arguments: Activation.allCases)
  func inactiveDiscoveryDoesNotConstructAReceiverOrReadContent(_ activation: Activation) async throws {
    let lab = try Lab(), http = HTTP(parts: lab.parts, activation: activation)
    let transport = try Self.transport(http, enabled: activation != .off)
    let composition: BackendArrivalComposition
    let made = Counter()
    if activation == .absentOwner {
      composition = BackendArrivalComposition(transport: transport, current: { true })
    } else {
      composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: { _, _ in
        made.increment()
        throw ArrivalFailure.unavailable
      })
    }
    _ = try await composition.discover()
    #expect(await composition.engine == nil)
    #expect(made.count == 0)
    #expect(await lab.parts.calls == 0)
    #expect(await lab.unlock.secretReads == 0)
    #expect(await http.transfers == 0)
    await composition.stop()
  }
  private final class Counter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
  }

  @Test func manualOnlyBinGateRefusesBeforeOwnersHistoryOrProtectedReferences() async throws {
    let reads = Counter()
    let owner = BackendArrivalW8Delete(subject: Self.subject, deviceId: Self.device, lifetime: .init(),
      ports: .init(check: { reads.increment() }, syncEnabled: { _ in reads.increment(); return true },
        mark: { _, _ in reads.increment(); return nil }, target: { _ in reads.increment(); return nil },
        owners: { reads.increment(); return [:] }, manuals: { reads.increment(); return [] },
        history: { _, _ in reads.increment(); throw ArrivalFailure.unavailable },
        publish: { _, _ in reads.increment(); throw ArrivalFailure.unavailable }, sourceChanged: { _ in reads.increment() },
        macName: { _ in reads.increment(); return "Synthetic" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.open("opaque-protected-id", version: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.retainedGroups(projectId: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await owner.putBack("opaque-group", projectId: nil, allowBin: false) }
    #expect(reads.count == 0)
    await owner.stop()
  }
}
