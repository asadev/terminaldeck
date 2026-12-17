import CryptoKit
import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite(.serialized)
struct ArrivalBatcherTests {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private actor IO {
    var data: [String: Data] = [:]
    var cache: [String: BackendArrivalBatcher.Packed] = [:]
    var bundles: [ArrivalSealedBundle] = []
    var staged: [String: ArrivalSealedBundle] = [:]
    var failNextSend = false
    var priorities: [ArrivalPriority] = []
    var reads = 0
    var current = true
    var oversized = false
    var revokeOnRead = false
    func set(_ entry: ArrivalEntry, _ bytes: Data) { data[entry.recordId] = bytes }
    func read(_ entry: ArrivalEntry, offset: ArrivalCounter, maximum: Int) throws -> Data {
      reads += 1
      if revokeOnRead { current = false }
      if oversized { return Data(repeating: 0, count: maximum + 1) }
      guard let value = data[entry.recordId], offset.value <= value.count else { throw ArrivalFailure.unavailable }
      return value.subdata(in: Int(offset.value)..<min(value.count, Int(offset.value) + maximum))
    }
    func stage(_ bundle: ArrivalSealedBundle) { staged[bundle.descriptor.bundleId] = bundle }
    func failSend() { failNextSend = true }
    func send(_ bundle: ArrivalSealedBundle, _ priority: ArrivalPriority) throws {
      if failNextSend { failNextSend = false; throw ArrivalFailure.unavailable }
      bundles.append(bundle); priorities.append(priority)
    }
    func resume(_ id: String) throws {
      if bundles.contains(where: { $0.descriptor.bundleId == id }) { return }
      guard let bundle = staged[id] else { throw ArrivalFailure.unavailable }
      bundles.append(bundle)
    }
    func save(_ hash: String, _ packed: BackendArrivalBatcher.Packed) { cache[hash] = packed }
    func wrongBytes(_ id: String) { data[id] = Data("bad!".utf8) }
    func oversize() { oversized = true }
    func revoke() { revokeOnRead = true }
  }
  private func entry(_ id: String, text: String, project: String? = "project", kind: String = "rules", storage: CloudStorageClass = .brain) throws -> ArrivalEntry {
    let bytes = Data(text.utf8)
    return .init(kind: kind, recordId: id, projectId: project, rootId: nil, versionId: UUID().uuidString.lowercased(),
      parents: [], originDeviceId: Self.device, modifiedAt: 1, storageClass: storage, keyEpoch: 1, platforms: [.macos],
      payloadType: "file", payload: CloudValue(.object([])), rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
  }
  private func make(_ io: IO, key: P256.Signing.PrivateKey) -> BackendArrivalBatcher {
    BackendArrivalBatcher(subject: Self.subject, deviceId: Self.device, ports: .init(check: {
      guard await io.current else { throw CancellationError() }
    }, key: { _, _ in Data(repeating: 7, count: 32) }, sign: { CloudSecretsCrypto.encode(try key.signature(for: $0).rawRepresentation) },
      read: { try await io.read($0, offset: $1, maximum: $2) }, send: { try await io.send($0, $1) }, stage: { bundle, _ in await io.stage(bundle) }, resume: { try await io.resume($0) },
      cached: { await io.cache[$0] }, save: { await io.save($0, $1) }))
  }
  @Test func smallFilesShareOneVerifiedSameKindProjectClassBundle() async throws {
    let io = IO(), key = P256.Signing.PrivateKey(), packer = make(io, key: key)
    let a = try entry("a", text: "one"), b = try entry("b", text: "two")
    await io.set(a, Data("one".utf8)); await io.set(b, Data("two".utf8))
    let packed = try await packer.pack([a, b], known: [])
    let bundles = await io.bundles
    #expect(bundles.count == 1 && packed.count == 2)
    #expect(packed[0].slices.first?.bundleId == packed[1].slices.first?.bundleId)
    let opened = try CloudArrivalBundle.open(bundles[0].ciphertext, descriptor: bundles[0].descriptor, subject: Self.subject,
      rootKey: Data(repeating: 7, count: 32), authorKey: CloudSecretsCrypto.publicJWK(key.publicKey.x963Representation))
    #expect(opened.manifest.count == 2 && opened.payload == Data("onetwo".utf8))
    #expect(await io.priorities == [.firstUse])
  }
  @Test func projectsKindsAndStorageClassesNeverShareOneBundle() async throws {
    let io = IO(), packer = make(io, key: P256.Signing.PrivateKey())
    let values = try [entry("a", text: "aaaa", project: "a"), entry("b", text: "bbbb", project: "b"),
      entry("c", text: "cccc", project: "a", kind: "keys", storage: .secrets), entry("d", text: "dddd", project: "a", kind: "project-folders")]
    for value in values { await io.set(value, Data(String(repeating: String(value.recordId), count: 4).utf8)) }
    _ = try await packer.pack(values, known: [])
    #expect(await io.bundles.count == 4)
  }
  @Test func aPublicationRetryReusesDurableSliceReferencesWithoutReadingOrSealingAgain() async throws {
    let io = IO(), key = P256.Signing.PrivateKey(), value = try entry("a", text: "content")
    await io.set(value, Data("content".utf8))
    let first = try await make(io, key: key).pack([value], known: [])
    let reads = await io.reads
    let second = try await make(io, key: key).pack([value], known: [])
    #expect(first == second && second.first?.slices.isEmpty == false)
    #expect(await io.reads == reads)
    #expect(await io.bundles.count == 1)
  }
  @Test func aFailedNetworkSendKeepsTheExactStagedNonceAndReferencesForRetry() async throws {
    let io = IO(), key = P256.Signing.PrivateKey(), value = try entry("a", text: "content")
    await io.set(value, Data("content".utf8)); await io.failSend()
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await make(io, key: key).pack([value], known: []) }
    let reads = await io.reads, staged = await io.staged
    #expect(staged.count == 1)
    let result = try await make(io, key: key).pack([value], known: [])
    #expect(await io.reads == reads)
    let sent = await io.bundles
    #expect(sent.count == 1)
    #expect(result.first?.slices.first?.bundleId == sent.first?.descriptor.bundleId)
    #expect(sent.first?.ciphertext == staged.values.first?.ciphertext)
  }
  @Test func knownImmutableVersionsNeedNoDataReadAndNoNewCiphertext() async throws {
    let io = IO(), key = P256.Signing.PrivateKey(), value = try entry("a", text: "content")
    await io.set(value, Data("content".utf8))
    let packed = try await make(io, key: key).pack([value], known: [])
    let reads = await io.reads
    #expect(try await make(io, key: key).pack([value], known: packed) == packed)
    #expect(await io.reads == reads)
    #expect(await io.bundles.count == 1)
  }
  @Test func aCorruptSourceCannotBeSentOrCachedAsTheExpectedVersion() async throws {
    let io = IO(), value = try entry("a", text: "good")
    await io.wrongBytes("a")
    await #expect(throws: (any Error).self) { _ = try await make(io, key: P256.Signing.PrivateKey()).pack([value], known: []) }
    #expect(await io.bundles.isEmpty)
    #expect(await io.cache.isEmpty)
  }
  @Test func oversizedReadsAreRefusedBeforeAnySend() async throws {
    let io = IO(), value = try entry("a", text: "good")
    await io.oversize()
    await #expect(throws: ArrivalFailure.invalidLayout) { _ = try await make(io, key: P256.Signing.PrivateKey()).pack([value], known: []) }
    #expect(await io.bundles.isEmpty)
  }
  @Test func anAccountRevokedDuringAReadCannotSendItsPreparedBytes() async throws {
    let io = IO(), value = try entry("a", text: "good")
    await io.set(value, Data("good".utf8)); await io.revoke()
    await #expect(throws: CancellationError.self) { _ = try await make(io, key: P256.Signing.PrivateKey()).pack([value], known: []) }
    #expect(await io.bundles.isEmpty)
    #expect(await io.cache.isEmpty)
  }
  @Test func opaqueReferenceCacheSurvivesReopeningAndKeepsTheLifetimeFence() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".arrival-packed-scratch/" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let lifetime = CloudArrivalWriteLifetime(), hash = String(repeating: "a", count: 64)
    let packed = BackendArrivalBatcher.Packed(epoch: 1, slices: [.init(bundleId: UUID().uuidString.lowercased(), partNumber: 1,
      offset: .zero, length: try .init(4), sha256: String(repeating: "b", count: 64))])
    let cache = BackendArrivalPackedMap(directory: root, lifetime: lifetime)
    try await cache.save(hash, packed)
    let reopened = BackendArrivalPackedMap(directory: root, lifetime: lifetime)
    #expect(try await reopened.read(hash)?.slices == packed.slices)
    lifetime.invalidate()
    await #expect(throws: CancellationError.self) { try await reopened.save(hash, packed) }
  }
}
