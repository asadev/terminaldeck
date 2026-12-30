import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private struct MigrationParkedIndex: Codable {
  let operation: CloudOperation
  let origin: CloudImportOrigin
}

struct MigrationI05RecoveryTests {
  private func synthetic() throws -> [MigrationParkedIndex] {
    let device = "10000000-0000-4000-8000-00000000000a", store = UUID().uuidString.lowercased()
    let table = try DeckMemoryCloudSchema.table("files"), path = "hoot/playbook.md"
    let values: [DeckMemorySQL] = [.text(path), .text("playbook"), .text("hoot")]
    let body = try CloudWire.canonical(CloudBrainMemoryRow(table: table.name, columns: table.columns,
      cells: values.map(DeckMemoryCloudSchema.cell), references: ["path": .init(storeId: store, table: "file", id: .init(type: "text", value: path))]))
    let key = try DeckMemoryCloudSchema.key(table, values), hash = BackendCloudBrainMemoryHash.bytes(body)
    var previous: String?, previousOp: String?, rows: [MigrationParkedIndex] = []
    for n in 0..<37 {
      let version = UUID().uuidString.lowercased(), parents = previous.map { [$0] } ?? []
      let part = CloudBrainMemoryPart(storeId: store, inventoryRow: "I05", key: key, version: version,
        resourceHash: hash, bytes: String(body.count), index: 0, count: 1, parents: parents, data: body.base64EncodedString())
      let payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(part))
      let id = DeckMemoryStore.cloudOperationId(version: version, index: 0, device: device)
      let op = CloudOperation(v: 1, opId: id, originDevice: device, domain: "brain/memory/i05",
        entityId: BackendCloudBrainMemoryHash.uuid(store + "\n" + key + "\n0"), revision: id,
        parents: previousOp.map { [$0] } ?? [], kind: .put,
        source: .init(sourceId: "memory/I05", recordId: key, offset: 0, rawHash: hash), createdAt: 500 + Int64(n),
        payload: payload, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload)))
      rows.append(.init(operation: op, origin: .init(deviceId: device, sequence: .init(UInt64(n + 1)), committedAt: 500 + Int64(n), late: true)))
      previous = version; previousOp = id
    }
    return rows
  }

  @Test func thirtySevenParkedFileIndexesResumeAfterTheirHistoricalSignerIsRecovered() async throws {
    let rows: [MigrationParkedIndex]
    if let path = ProcessInfo.processInfo.environment["TD_MIG_I05_FIXTURE"] {
      rows = try JSONDecoder().decode([MigrationParkedIndex].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    } else { rows = try synthetic() }
    let first = try #require(rows.first), signer = first.origin.deviceId
    #expect(rows.count == 37)
    #expect(rows.allSatisfy { $0.origin.deviceId == signer })
    let f = try CloudBrainMemoryFixture()
    do {
      try await f.capture()
      try await f.store.migrationFixtureHistoryOnlyFiles(rows.map(\.operation))
      let shape = MigrationLiveShapeTests()
      let store = try CloudSyncStore(root: f.base.appendingPathComponent("sync"), subject: shape.subject)
      let service = CloudUpgradeFixtureService(device: shape.local)
      let trust = BackendCloudTrustStore(subject: shape.subject, slot: CloudTrustFixtureSlot().port(), pressRefused: { false })
      let engine = try CloudSyncEngine(store: store, transport: service, objects: service, content: shape.content(),
        budget: .init(store: store), subject: shape.subject.sub, deviceId: shape.local, epoch: 1,
        brainDomains: ["brain/memory/i05"], signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, trust: trust)
      let owner = try f.adapter("I05")
      try await engine.register(adapter: owner)
      try store.set("baseline", "feed")
      try store.transaction {
        for (n, row) in rows.enumerated() {
          try store.execute("INSERT INTO parked_ops VALUES (?,?,?,?,?,?,?,?,0,CAST(? AS INTEGER),CAST(? AS INTEGER),CAST(? AS INTEGER))", [
            Data(row.operation.opId.utf8), Data(row.operation.domain.utf8), Data(row.operation.entityId.utf8),
            Data(row.operation.source.sourceId.utf8), Data(), try CloudWire.canonical(row.operation), try CloudWire.canonical(row.origin),
            Data((n == 0 ? "invalidRequest" : "Waiting behind an earlier version").utf8), Data(String(n == 0 ? 5 : 0).utf8),
            Data(String(CloudSyncBytes.now() + 21_600_000).utf8), Data(String(n + 1).utf8)])
        }
      }
      #expect(try await engine.heldDevices().isEmpty)
      #expect(try await engine.migrationHistoryDeviceIds() == [signer])
      _ = try await engine.debugPull(slice: 0, catchupSlice: 0)
      #expect(try store.rows("SELECT opId FROM parked_ops").count == 37, "Unknown signers remain waiting")
      let dates = rows.compactMap(\.origin.committedAt), stopped = try #require(dates.max()) + 1
      let raw = P256.Signing.PrivateKey().publicKey.x963Representation
      let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: CloudSyncBytes.base64(Data(raw[1..<33])), y: CloudSyncBytes.base64(Data(raw[33..<65])))
      var retired = CloudDevice(deviceId: signer, label: "Earlier Mac registration", platform: .macos,
        appVersion: "fixture", status: .revoked, secretsApproved: false, lastSeenAt: stopped,
        signPublicJwk: key, wrapPublicJwk: key, registeredAt: try #require(dates.min()) - 1)
      retired.removedAt = stopped
      #expect(try await trust.rememberHistoricalDevices([retired]) == [signer])
      _ = try await engine.releaseHeld(deviceIds: [signer])
      _ = try await engine.debugPull(slice: 60, catchupSlice: 60)
      #expect(try store.rows("SELECT opId FROM parked_ops").isEmpty)
      let retained = try await f.store.migrationFixtureVerifiedIndexes(rows.map(\.operation))
      #expect(retained == 37)
      #expect(await trust.trustedSigningKey(deviceId: signer) == nil)
      #expect(try await engine.migrationHistoryDeviceIds().isEmpty)
      print("mig-fix7 i05: 37 parked -> \(try store.rows("SELECT opId FROM parked_ops").count); \(retained) index versions retained; no current trust granted")
      await engine.stop(); await f.close()
    } catch { await f.close(); throw error }
  }
}


private extension DeckMemoryStore {
  func migrationFixtureVerifiedIndexes(_ operations: [CloudOperation]) throws -> Int {
    var verified = 0
    for operation in operations {
      let part = try JSONDecoder().decode(CloudBrainMemoryPart.self, from: CloudWire.canonical(operation.payload))
      if let bytes = try db.first("SELECT body FROM cloud_memory_versions WHERE store_id=? AND resource_key=? AND revision=?",
        [.text(part.storeId), .text(part.key), .text(part.version)])?.data(0),
        BackendCloudBrainMemoryHash.bytes(bytes) == part.resourceHash { verified += 1 }
    }
    return verified
  }
}
