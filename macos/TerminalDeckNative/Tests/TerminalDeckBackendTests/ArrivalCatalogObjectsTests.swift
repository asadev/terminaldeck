import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalCatalogObjectsTests {
  private static let subject = "50000000-0000-4000-8000-000000000001"
  private static let device = "50000000-0000-4000-8000-000000000002"
  private let signer = P256.Signing.PrivateKey()
  private static func key(_ epoch: Int) -> Data { Data(repeating: UInt8(epoch), count: 32) }

  private struct Object: Sendable {
    let bundle: ArrivalSealedBundle
    let answer: ArrivalDescriptorAnswer
    let entry: ArrivalEntry
  }
  private actor IO {
    var objects: [String: Object] = [:]
    var local = Set<String>()
    var remoteCalls = 0
    var roots = 0
    var stopped = false
    var remoteDenied = false
    var corrupt = false
    var revokeOnRead = false
    func add(_ object: Object, local: Bool = true) {
      objects[object.entry.slices[0].bundleId] = object
      if local { self.local.insert(object.entry.slices[0].bundleId) }
    }
    func denyRemote() { remoteDenied = true }
    func corruptBytes() { corrupt = true }
    func revokeAfterRead() { revokeOnRead = true }
    func owner() -> BackendArrivalCatalogObjects {
      .init(subject: ArrivalCatalogObjectsTests.subject, ports: .init(check: { try await self.check() },
        local: { await self.localAnswer($0) }, remote: { try await self.remoteAnswer($0) },
        localPart: { descriptor, _ in try await self.bytes(descriptor.bundleId) },
        remotePart: { descriptor, _ in try await self.bytes(descriptor.bundleId) }, root: { _, epoch in await self.root(epoch) }))
    }
    func check() throws { if stopped { throw CancellationError() } }
    func localAnswer(_ id: String) -> ArrivalDescriptorAnswer? { local.contains(id) ? objects[id]?.answer : nil }
    func remoteAnswer(_ id: String) throws -> ArrivalDescriptorAnswer {
      remoteCalls += 1
      guard !remoteDenied, let value = objects[id] else { throw ArrivalFailure.unavailable }
      return value.answer
    }
    func bytes(_ id: String) throws -> Data {
      guard var bytes = objects[id]?.bundle.ciphertext else { throw ArrivalFailure.unavailable }
      if corrupt { bytes[bytes.count - 1] ^= 1 }
      if revokeOnRead { stopped = true }
      return bytes
    }
    func root(_ epoch: Int) -> Data { roots += 1; return ArrivalCatalogObjectsTests.key(epoch) }
  }

  private func object(_ data: Data, kind: String = "project-folders", storage: CloudStorageClass = .brain,
    epoch: Int = 1, project: String = "project", id: String = "file", version: String = UUID().uuidString.lowercased(),
    payloadType: String = "file", payload: CloudValue = CloudValue(.object([])), path: PortablePath? = nil) async throws -> Object {
    let hash = CloudSyncBytes.hash(data)
    let signing = signer
    let manifest = ArrivalManifestSlice(entryId: id, versionId: version, fileOffset: .zero,
      partOffset: .zero, length: try .init(Int64(data.count)), sha256: hash)
    let bundle = try await CloudArrivalBundle(context: .init(subject: Self.subject, projectId: project, kind: kind,
      storageClass: storage, keyEpoch: epoch, createdBy: Self.device, createdAt: 100)).seal(manifest: [manifest],
        rootKey: Self.key(epoch), signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
        read: { offset, maximum in data.subdata(in: Int(offset)..<min(data.count, Int(offset) + maximum)) })
    let entry = ArrivalEntry(kind: kind, recordId: id, projectId: project, rootId: "root", versionId: version,
      parents: [], originDeviceId: Self.device, modifiedAt: 100, storageClass: storage, keyEpoch: epoch,
      platforms: [.macos], path: path, payloadType: payloadType, payload: payload, rawBytes: try .init(Int64(data.count)),
      rawSha256: hash, slices: [.init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero,
        length: manifest.length, sha256: hash)])
    return .init(bundle: bundle, answer: .init(requestId: UUID().uuidString.lowercased(),
      descriptorHash: try CloudArrivalWire.descriptorHash(bundle.descriptor), descriptor: bundle.descriptor,
      authorSignPublicJwk: try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)), entry: entry)
  }

  private func code(innerEpoch: Int = 1, outerEpoch: Int = 2) async throws -> (Object, Object) {
    let history = try await object(Data("synthetic history bytes".utf8), kind: "code", storage: .secrets, epoch: innerEpoch, id: "history")
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: "root")
    let version = UUID().uuidString.lowercased()
    let facts = CloudArrivalRepositoryFacts(repoId: "repository", projectId: "project", rootId: "root", path: path,
      objectFormat: "sha1", remotes: [], refs: [], head: .init(ref: nil, oid: nil), stashes: [], worktrees: [],
      submodules: [], lfs: [], historyObjects: [], requiredObjectIds: [], snapshotId: version, parents: [], sourceStable: true)
    let file = ArrivalGitCaptureFile(entryId: "history", versionId: history.entry.versionId, role: .history,
      bytes: history.entry.rawBytes, sha256: history.entry.rawSha256, prerequisites: [], full: true,
      storageClass: .secrets, slices: history.entry.slices)
    let bytes = try BackendArrivalW2Code.manifest(.init(facts: facts, files: [file]))
    let outer = try await object(bytes, kind: "code", storage: .secrets, epoch: outerEpoch,
      id: BackendArrivalW2Code.recordId(repoId: facts.repoId), version: version, payloadType: BackendArrivalW2Code.payloadType,
      payload: CloudValue(.object([.init("repoId", .string(facts.repoId))])), path: path)
    return (outer, history)
  }

  @Test func committedLocalObjectDoesNotNeedAnUnindexedServiceRead() async throws {
    let io = IO(), value = try await object(Data("source".utf8))
    await io.add(value); await io.denyRemote()
    let members = try await io.owner().members([value.entry])
    #expect(members == [.init(bundleId: value.bundle.descriptor.bundleId, descriptorHash: value.answer.descriptorHash)])
    #expect(await io.remoteCalls == 0)
  }

  @Test func knownRemoteObjectUsesAuthenticatedHistoricalAuthorMetadata() async throws {
    let io = IO(), value = try await object(Data("known".utf8))
    await io.add(value, local: false)
    #expect(try await io.owner().members([value.entry]).count == 1)
    #expect(await io.remoteCalls == 1)
  }

  @Test func signedCodeManifestIncludesInnerObjectsAndRetainedEpochs() async throws {
    let io = IO(), values = try await code()
    await io.add(values.0); await io.add(values.1); await io.denyRemote()
    let members = try await io.owner().members([values.0.entry])
    #expect(Set(members.map(\.bundleId)) == Set([values.0.bundle.descriptor.bundleId, values.1.bundle.descriptor.bundleId]))
    #expect(await io.remoteCalls == 0)
  }

  @Test func aFutureInnerEpochCannotBecomeCatalogMembership() async throws {
    let io = IO(), values = try await code(innerEpoch: 2, outerEpoch: 1)
    await io.add(values.0); await io.add(values.1)
    await #expect(throws: ArrivalFailure.checksumMismatch) { _ = try await io.owner().members([values.0.entry]) }
  }

  @Test func corruptCodeCiphertextCannotPublishNestedReferences() async throws {
    let io = IO(), values = try await code()
    await io.add(values.0); await io.add(values.1); await io.corruptBytes()
    await #expect(throws: (any Error).self) { _ = try await io.owner().members([values.0.entry]) }
  }

  @Test func accountRevocationDuringManifestReadCannotReturnMembers() async throws {
    let io = IO(), values = try await code()
    await io.add(values.0); await io.add(values.1); await io.revokeAfterRead()
    await #expect(throws: CancellationError.self) { _ = try await io.owner().members([values.0.entry]) }
  }

  @Test func localJournalRequiresTheActualCommittedReceipt() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-objects-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let value = try await object(Data("journal".utf8)), journal = CloudArrivalJournal(directory: directory)
    let part = try #require(value.bundle.descriptor.parts.first)
    try await journal.stage(bundleId: value.bundle.descriptor.bundleId, part: part, ciphertext: value.bundle.ciphertext)
    var record = try await journal.save(account: Self.subject, descriptor: value.bundle.descriptor, priority: .smallFiles)
    let pendingId = record.bundleId
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await BackendArrivalCatalogObjects.localDescriptor(journal: journal, directory: directory,
        subject: Self.subject, deviceId: Self.device, publicKey: value.answer.authorSignPublicJwk, bundleId: pendingId)
    }
    record.state = "committed"
    record.receipt = .init(bundleId: record.bundleId, descriptorHash: record.descriptorHash,
      cipherBytes: record.descriptor.cipherBytes, partsRoot: try CloudArrivalWire.partsRoot(record.descriptor), committedAt: 100, sequence: try .init(1))
    try await journal.update(record)
    let answer = try await BackendArrivalCatalogObjects.localDescriptor(journal: journal, directory: directory,
      subject: Self.subject, deviceId: Self.device, publicKey: value.answer.authorSignPublicJwk, bundleId: record.bundleId)
    #expect(answer?.descriptorHash == value.answer.descriptorHash)
  }
}
