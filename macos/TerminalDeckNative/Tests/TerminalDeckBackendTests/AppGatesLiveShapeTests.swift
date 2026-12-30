import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Three account Macs against the wall clock: this Mac, a registration wiped yesterday, and one off for weeks.
/// All network, keys, stores and files are fixture-owned. The running app and Cloud are never used.
@Suite("App gates — absent Macs and first password request", .serialized)
@MainActor
struct AppGatesLiveShapeTests {
  nonisolated private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
  private static let features: [(String, Int)] = [
    ("native-chat-files", 1), (CloudFolderFormat.feature, CloudFolderFormat.format),
    (CloudArtifactsFormat.feature, CloudArtifactsFormat.format),
    (CloudProjectFoldersRules.feature, CloudProjectFoldersRules.format),
    (CloudTaskFilesRules.feature, CloudTaskFilesRules.format),
    (CloudRoutinesRules.feature, CloudRoutinesRules.format), (CloudDevProcessRules.feature, CloudDevProcessRules.format),
    (BackendProjectSecretFilesRules.feature, BackendProjectSecretFilesRules.format), (CloudDeleteGate.feature, CloudDeleteGate.format)
  ]
  private func memory(_ device: String, account: CloudAccountSnapshot) async throws -> CloudBrainMemoryFixture {
    let f = try CloudBrainMemoryFixture(now: { Date() })
    try await f.store.start()
    try await f.capture()
    await f.store.cloudSetDevice(device)
    await f.store.cloudSetClock { Self.now() }
    await f.store.cloudOneRuleSetAccountMacs(DeckMemoryStore.oneRuleAccountMacs(account))
    return f
  }

  @Test func wipedYesterdayAndOffForWeeksNeverHoldChatsOrOtherKindsAndAnOlderReaderKeepsUnknownKindsAside() async throws {
    typealias C = ReleasedChatsTwoMacTests
    typealias U = CloudUpgradeFromShip0220Tests
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let off = UUID().uuidString.lowercased(), now = Self.now()
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey(), off: P256.Signing.PrivateKey()]
    func row(_ id: String, _ name: String, _ last: Int64) -> CloudDevice {
      var device = CloudDevice(deviceId: id, label: name, platform: .macos, appVersion: "0.23.7", status: .active,
        secretsApproved: true, lastSeenAt: last, signPublicJwk: U.jwk(keys[id]!), wrapPublicJwk: U.jwk(keys[id]!), registeredAt: last)
      device.lastPulledAt = last
      return device
    }
    let account = CloudAccountSnapshot(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true),
      devices: [row(f.deviceA, "Working Mac", now), row(f.deviceB, "Wiped yesterday", now - 86_400_000), row(off, "Off for weeks", now - 28 * 86_400_000)])
    #expect(DeckMemoryStore.oneRuleAccountMacs(account)?.count == 3)
    let working = try await memory(f.deviceA, account: account)
    let wiped = try await memory(f.deviceB, account: account)
    do {
      for (feature, format) in Self.features {
        #expect(!(await working.store.cloudFeatureEveryMacUnderstands(feature, format: format)))
        _ = try await working.store.cloudFeatureAnnounce(feature, format: format)
        #expect(await working.store.cloudFeatureEveryMacUnderstands(feature, format: format), "Feature \(feature)")
        #expect(await working.store.cloudFeatureMacsWaiting(feature, format: format).isEmpty)
        #expect(!(await wiped.store.cloudFeatureEveryMacUnderstands(feature, format: format)), "the wiped reader has not announced")
      }
      #expect(await working.store.cloudDeleteRuleIsOpen())
      _ = try await working.store.cloudOneRuleStep()
      #expect(await working.store.cloudOneRuleSends(), "the safety copy is made locally without waiting for another Mac")
      let event = HootChatEvent(conversationID: "kept-hoot", turnID: "turn-one", sequence: 1, provider: .claude,
        record: .text(.user, "fixture conversation"), at: Double(now))
      let chat = try NativeRPCValue.object([.init("provider", .string("claude")), .init("conversationId", .string("kept-hoot")),
        .init("events", .array([event.wireValue]))]).encodedJSON()
      try f.write("a/data/hoot/chat.json", data: chat)
      try f.write("a/home/.claude/projects/fixture/history.jsonl", "{\"type\":\"user\",\"sessionId\":\"fixture\"}\n")
      let service = CloudUpgradeFixtureService(device: f.deviceA)
      let a = try await C.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service,
        mayUpload: { await working.store.cloudFeatureEveryMacUnderstands("native-chat-files", format: 1) })
      try await C.send(a)
      #expect(await service.segmentCount() > 0, "uploads leave before the wiped Mac starts")
      await a.owner.stop(); await a.engine.stop()
      await service.switchDevice(f.deviceB)
      // The actual 0.23.7 engine with only its old settings adapter: unsupported chats stay in its journal.
      let oldStore = try CloudSyncStore(root: f.url("b/data/cloud/" + U.subjectHash), subject: U.subject)
      let slot = CloudTrustFixtureSlot()
      slot.put(try CloudWire.canonical(BackendCloudTrustedList(subject: U.subject, revision: 1,
        devices: keys.map { CloudSyncJoiningMacTests.entry($0.key, $0.value, how: $0.key == f.deviceB ? "self" : "account") })))
      let old = try U.engine(oldStore, service: service, deviceId: f.deviceB, key: keys[f.deviceB]!,
        trust: BackendCloudTrustStore(subject: U.subject, slot: slot.port(), pressRefused: { false }),
        domains: C.U.domains.union(BackendCloudReleasedChats.domains))
      let oldSettings = try BackendCloudBrainMemory(store: wiped.store, deviceId: f.deviceB,
        inventoryRow: "I05", snapshotRoot: wiped.snapshotRoot)
      try await old.register(adapter: oldSettings)
      _ = try await old.pull()
      #expect(try oldStore.kindWaitingCount() > 0)
      #expect(!f.exists("b/data/hoot/chat.json"), "an unsupported record is never written")
      await old.stop()
      // The same Mac comes back with the supported adapters. Its own announcement is enough on its first start.
      _ = try await wiped.store.cloudFeatureAnnounce("native-chat-files", format: 1)
      let b = try await C.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service,
        mayUpload: { await wiped.store.cloudFeatureEveryMacUnderstands("native-chat-files", format: 1) })
      try await b.owner.refresh()
      let restored = try NativeRPCValue.parseJSON(f.read("b/data/hoot/chat.json"))
      #expect(restored["events"].elements?.count == 1)
      #expect(try !C.nativeFiles(b).isEmpty)
      #expect(try oldStore.kindWaitingCount() == 0)
      await b.owner.stop(); await b.engine.stop()
      // A second gated kind uses the same three-Mac list and the real quiet-file clock.
      _ = try await wiped.store.cloudFeatureAnnounce(CloudFolderFormat.feature, format: CloudFolderFormat.format)
      let folderA = f.url("folder-a"), folderB = f.url("folder-b")
      for root in [folderA, folderB] { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
      let from = try BackendCloudFolder(deviceId: f.deviceA, folder: folderA, stateRoot: f.url("folder-a-state"),
        everyMacUnderstands: { await working.store.cloudFeatureEveryMacUnderstands(CloudFolderFormat.feature, format: CloudFolderFormat.format) },
        freeDisk: { 100_000_000_000 }, now: { Self.now() })
      let to = try BackendCloudFolder(deviceId: f.deviceB, folder: folderB, stateRoot: f.url("folder-b-state"),
        everyMacUnderstands: { await wiped.store.cloudFeatureEveryMacUnderstands(CloudFolderFormat.feature, format: CloudFolderFormat.format) },
        freeDisk: { 100_000_000_000 }, now: { Self.now() })
      try await from.markCloudRead(); try await to.markCloudRead()
      try Data("fixture folder file".utf8).write(to: folderA.appendingPathComponent("plan.md"))
      try await from.look()
      try await Task.sleep(for: .seconds(4))
      try await from.look()
      let operations = try await from.travelOperations(CloudFolderFixture.journal(from))
      #expect(!operations.isEmpty)
      await from.stop()
      let prepared = try await to.validateIncoming(operations, files: [])
      _ = try await to.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
      #expect(try String(contentsOf: folderB.appendingPathComponent("plan.md"), encoding: .utf8) == "fixture folder file")
      await to.stop()
      await working.close(); await wiped.close()
    } catch { await working.close(); await wiped.close(); throw error }
  }

  private struct PasswordMac {
    let client: CloudSecretsFixtureClient
    let graph: BackendCloudSecretsGraph
    let trust: AutoTrustBox
  }
  private func passwords(_ server: CloudSecretsFixtureServer) async throws -> PasswordMac {
    let client = try await CloudSecretsFixtureClient(server: server, now: { Self.now() })
    let trust = AutoTrustBox(on: true)
    let automatic = CloudSecretsAutoTrust(on: { true }, pinned: { trust.pinned($0) })
    await client.coordinator.use(automatic: automatic)
    let graph = try BackendCloudSecretsGraph(recovery: client.coordinator, content: client.content, policy: client.policy,
      local: client.local, deviceId: client.device.deviceId, outbox: AutoOutbox(), stores: [AutoLogins([:])],
      retainConflict: { _ in }, known: nil, restoreLocalStores: {}, turnsOnBySelf: true,
      automatic: automatic, pause: { milliseconds in try? await Task.sleep(for: .milliseconds(milliseconds)) })
    return .init(client: client, graph: graph, trust: trust)
  }
  @Test(arguments: [false, true])
  func theFirstPasswordRequestSurvivesAMissedSignatureWriteOrReplyWithoutAnotherAsk(lostReply: Bool) async throws {
    let server = CloudSecretsFixtureServer(clock: { Self.now() })
    let a = try await passwords(server), b = try await passwords(server)
    await a.graph.catchUp()
    a.trust.trust(b.client.device, name: "New Mac")
    b.trust.trust(a.client.device, name: "Other Mac")
    await server.failNextRequestSignature(lostReply: lostReply)
    let started = Date()
    await b.graph.catchUp()
    let first = try #require(await b.client.coordinator.waitingRequest())
    let event = CloudEvent(v: 1, type: "approval", id: UUID().uuidString.lowercased(), payload: .init(.object([])))
    await a.graph.event(event) // The real five-second retry uses the existing timer and the SAME approval.
    await b.graph.event(.init(v: 1, type: "vault", id: UUID().uuidString.lowercased(), payload: .init(.object([]))))
    #expect(await server.approvals.count == 1)
    #expect(await server.requestSignatures[first.approvalId] != nil)
    #expect(await server.usedApprovals == [first.approvalId])
    #expect(await a.client.local.value?.root == b.client.local.value?.root)
    #expect(await b.client.ui.displays.isEmpty)
    #expect(await a.client.ui.displays.isEmpty)
    #expect(Date().timeIntervalSince(started) < 30, "no ten-minute wait and no repeated ask")
    await a.graph.seal(); await b.graph.seal()
  }
}
