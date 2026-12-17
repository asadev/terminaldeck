import CryptoKit
import Foundation
import Synchronization
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite
struct ArrivalCatalogRunnerTests {
  private static let subject = "33333333-3333-4333-8333-333333333333"
  private static let device = "22222222-2222-4222-8222-222222222222"
  private static let root = Data(repeating: 9, count: 32)

  private actor Placement: ArrivalPlacementPort {
    let blocked: Bool
    var commits = 0
    init(blocked: Bool) { self.blocked = blocked }
    func stage(entry: ArrivalEntry) throws { if blocked { throw ArrivalReceiveFailure.ownerBusy } }
    func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) {}
    func verifyAndCommit(entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      commits += 1
      return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
    }
    func abandon(entry: ArrivalEntry) {}
  }
  private struct Unlock: ArrivalUnlockPort {
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) -> Data { ArrivalCatalogRunnerTests.root }
  }
  private struct Parts: ArrivalReceivePartPort, ArrivalReceiveTrustPort {
    let descriptorValue: ArrivalDescriptorAnswer
    let bytes: Data
    func descriptor(bundleId: String) throws -> ArrivalDescriptorAnswer {
      guard bundleId == descriptorValue.descriptor.bundleId else { throw ArrivalFailure.unavailable }
      return descriptorValue
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) throws -> Data { bytes }
    func authorKey(deviceId: String) throws -> CloudPublicJWK { throw ArrivalFailure.invalidSignature }
  }
  private actor Sink {
    var bytes = Data()
    func set(_ bytes: Data) { self.bytes = bytes }
  }
  private actor Service {
    let answer: ArrivalIndexAnswer
    var calls = 0
    var held: Bool
    var waiter: CheckedContinuation<Void, Never>?
    var observer: CheckedContinuation<Void, Never>?
    var missing = false
    init(answer: ArrivalIndexAnswer, held: Bool) { self.answer = answer; self.held = held }
    func read() async throws -> ArrivalIndexAnswer {
      calls += 1
      observer?.resume(); observer = nil
      if held { await withCheckedContinuation { waiter = $0 } }
      if missing { throw ArrivalFailure.remote(status: 404, detail: .init(code: "not_found", retryable: false, requestId: UUID().uuidString.lowercased())) }
      return answer
    }
    func requested() async { if calls == 0 { await withCheckedContinuation { observer = $0 } } }
    func release() { held = false; waiter?.resume(); waiter = nil }
    func setMissing(_ missing: Bool) { self.missing = missing }
  }
  private final class Current: Sendable { let value = Mutex(true) }
  private struct Fixture: Sendable {
    let runner: BackendArrivalCatalogRunner
    let service: Service
    let placement: Placement
    let current: Current
  }

  private func fixture(held: Bool = false, blocked: Bool = false, complete: Bool = true) async throws -> Fixture {
    let signer = P256.Signing.PrivateKey(), sink = Sink()
    let sign: CloudSyncSigner = { bytes in CloudSecretsCrypto.encode(try signer.signature(for: bytes).rawRepresentation) }
    let payload = CloudValue(.object([])), bytes = try CloudArrivalWire.encode(payload)
    let entry = ArrivalEntry(kind: "memory", recordId: "synthetic-note", projectId: nil, rootId: nil,
      versionId: UUID().uuidString.lowercased(), parents: [], originDeviceId: Self.device, modifiedAt: 1,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "record", payload: payload,
      rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSecretsCrypto.hash(bytes), slices: [])
    let leaf = try ArrivalWholeSetProof.records([entry])
    let root = try ArrivalWholeSetProof.branches([.init(id: "memory", summary: leaf)])
    let inventory = ArrivalInventory(complete: complete, items: try .init(1), bytes: try .init(leaf.bytes), root: root.root,
      kinds: [.init(kind: "memory", items: try .init(1), bytes: try .init(leaf.bytes), root: leaf.root)])
    let header = ArrivalIndexHeader(projectId: nil, generation: try .init(1), parentGenerations: [.zero],
      scanComplete: complete, kindRoots: CloudValue(.object([])), counts: CloudValue(.object([])), bytes: try .init(leaf.bytes))
    let lines = try CloudArrivalWire.encode(header) + Data([10]) + CloudArrivalWire.encode(entry) + Data([10])
    let descriptor = try await CloudArrivalBundle(context: .init(subject: Self.subject, projectId: nil,
      kind: "memory", storageClass: .brain, keyEpoch: 1, createdBy: Self.device, createdAt: 1,
      format: CloudArrivalWire.indexFormat)).sealIndex(rootKey: Self.root, signer: sign,
        read: { offset, maximum in
          guard offset < lines.count else { return Data() }
          return lines.subdata(in: Int(offset)..<min(lines.count, Int(offset) + maximum))
        }, validateLine: CloudArrivalReceiver.validateAccountCatalogLine,
        emit: { _, data in await sink.set(data) })
    let publicKey = try CloudSecretsCrypto.publicJWK(signer.publicKey.x963Representation)
    let hash = try CloudArrivalWire.descriptorHash(descriptor)
    let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: "account", projectId: nil,
      parentGeneration: .zero, descriptorHash: hash, indexBundleIds: [descriptor.bundleId], inventory: inventory, signature: "")
    let signature = try await sign(CloudArrivalWire.indexSignatureMessage(subject: Self.subject, request: draft))
    let answer = ArrivalIndexAnswer(requestId: draft.requestId, generation: try .init(1), descriptorHash: hash,
      indexBundleIds: draft.indexBundleIds, inventory: inventory, createdBy: Self.device, signature: signature,
      publisherSignPublicJwk: publicKey)
    let parts = Parts(descriptorValue: try .init(requestId: UUID().uuidString.lowercased(), descriptorHash: hash,
      descriptor: descriptor, authorSignPublicJwk: publicKey), bytes: await sink.bytes)
    let placement = Placement(blocked: blocked)
    let receiver = CloudArrivalReceiver(subject: Self.subject, parts: parts, trust: parts, unlock: Unlock(), placement: placement)
    let service = Service(answer: answer, held: held), current = Current()
    let runner = BackendArrivalCatalogRunner(ports: .init(read: { try await service.read() }, consume: { answer in
      let index = try await receiver.readAccountCatalog(answer)
      let result = try await receiver.receive(index)
      return .init(index: index, result: result)
    }, current: { current.value.withLock { $0 } }))
    return .init(runner: runner, service: service, placement: placement, current: current)
  }

  @Test func constructionAndIdleDoNotReadTheService() async throws {
    let fixture = try await fixture()
    #expect(await fixture.runner.state == .idle)
    #expect(await fixture.service.calls == 0)
    await fixture.runner.stop()
  }
  @Test func accountCatalogRunsAuthenticatedVerificationAndPlacementForNullProjectRecords() async throws {
    let fixture = try await fixture()
    #expect(try await fixture.runner.refresh() == .current(generation: try .init(1), requiredSetComplete: true, placed: 1, waiting: 0))
    #expect(await fixture.placement.commits == 1)
    #expect(await fixture.runner.applied?.index.projectId == nil)
    await fixture.runner.stop()
  }
  @Test func unknownReadRemainsUnknownWithoutAnEmptyInventoryOrPlacement() async throws {
    let fixture = try await fixture()
    await fixture.service.setMissing(true)
    #expect(try await fixture.runner.refresh() == .unknown)
    #expect(await fixture.runner.applied == nil)
    #expect(await fixture.placement.commits == 0)
    await fixture.runner.stop()
  }
  @Test func ownerBusyKeepsTheRequiredSetWaiting() async throws {
    let fixture = try await fixture(blocked: true)
    #expect(try await fixture.runner.refresh() == .current(generation: try .init(1), requiredSetComplete: false, placed: 0, waiting: 1))
    await fixture.runner.stop()
  }
  @Test func failedCoverageCannotClaimACompleteRequiredSet() async throws {
    let fixture = try await fixture(complete: false)
    let state = try await fixture.runner.refresh()
    guard case .current(_, let complete, _, _) = state else { Issue.record("Expected the verified partial cut"); return }
    #expect(!complete)
    await fixture.runner.stop()
  }
  @Test func signOutDuringTheReadCannotConsumeItsOldAccountAnswer() async throws {
    let fixture = try await fixture(held: true)
    let work = Task { try await fixture.runner.refresh() }
    await fixture.service.requested()
    await fixture.runner.stop()
    await fixture.service.release()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await fixture.placement.commits == 0)
    #expect(await fixture.runner.state == .stopped)
  }
  @Test func accountSwitchDuringTheReadChecksIdentityBeforePlacement() async throws {
    let fixture = try await fixture(held: true)
    let work = Task { try await fixture.runner.refresh() }
    await fixture.service.requested()
    fixture.current.value.withLock { $0 = false }
    await fixture.service.release()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(await fixture.placement.commits == 0)
    await fixture.runner.stop()
  }
  @Test func anExplicitEventRetriesUnknownWithoutPollingOrLosingTheVerifiedCut() async throws {
    let fixture = try await fixture()
    _ = try await fixture.runner.refresh()
    await fixture.service.setMissing(true)
    #expect(try await fixture.runner.refresh() == .unknown)
    #expect(await fixture.runner.applied?.index.generation.value == 1)
    await fixture.service.setMissing(false)
    _ = try await fixture.runner.refresh()
    #expect(await fixture.service.calls == 3)
    await fixture.runner.stop()
  }
}
