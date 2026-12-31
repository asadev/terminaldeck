import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private actor MigrationCostSecrets: CloudSecretsLogicalStore {
  nonisolated let sourceId = "key-files"
  nonisolated let inventoryRow = "I25"
  nonisolated let domain = CloudSecretsDomain.app
  var rows: [String: CloudSecretRecord] = [:]
  var tries: [String: Int] = [:]
  var fullReads = 0
  var arrivals: [String] = []
  func seed(_ records: [CloudSecretRecord]) { rows = Dictionary(uniqueKeysWithValues: records.map { ($0.recordId, $0) }) }
  func capture() -> [CloudSecretRecord] { fullReads += 1; return Array(rows.values) }
  func drop(_ ids: [String]) { for id in ids { rows[id] = nil } }
  func capture(recordIds: Set<String>) -> [CloudSecretRecord] { recordIds.compactMap { rows[$0] } }
  func validate(_ record: CloudSecretRecord) {}
  func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    tries[record.recordId, default: 0] += 1
    if record.recordId.hasPrefix("parked-") { throw CloudRecordRefusal(reason: "Fixture key files wait") }
    arrivals.append(record.recordId)
    let present = rows[record.recordId] == record
    rows[record.recordId] = record
    return present ? .alreadyPresent : .applied
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { rows[record.recordId] == record }
  func attempts() -> [String: Int] { tries }
  func order() -> [String] { arrivals }
}

private actor MigrationMissingChecks {
  var ids: [String] = []
  func check(_ record: CloudSecretRecord) -> Bool { ids.append(record.recordId); return record.recordId == "missing" }
  func take() -> [String] { let value = ids; ids = []; return value }
}

extension MigrationLiveShapeTests {
  private func costSecret(_ id: String) -> CloudSecretRecord {
    .init(sourceId: "key-files", recordId: id, domain: "app", payload: .init(.object([.init("fixture", .string("value"))])))
  }
  private func costMemory(_ row: String, index: Int, storeID: String) throws -> CloudOperation {
    let key: String, bytes: Data
    if row == "I01" {
      key = "file/hoot/notes/migration-\(index).md"
      bytes = Data("---\nid: migration-\(index)\nseat: hoot\ndate: 1970-01-01T00:16:40Z\ntype: note\n---\n# Arrived note \(index)\nKept words.\n".utf8)
    } else {
      let table = try DeckMemoryCloudSchema.table("diary")
      var cells = [DeckMemorySQL](repeating: .null, count: table.columns.count)
      func set(_ name: String, _ value: DeckMemorySQL) { cells[table.columns.firstIndex(of: name)!] = value }
      set("id", .int(Int64(index + 1))); set("owner", .text("hoot")); set("role", .text("assistant"))
      set("text", .text("Arrived message \(index)")); set("external_id", .text("migration-\(index)"))
      set("at", .real(1000)); set("saved", .real(1000)); set("meta", .text("{}"))
      key = try DeckMemoryCloudSchema.key(table, cells); bytes = try DeckMemoryCloudSchema.encodeRow(table, cells)
    }
    let version = UUID().uuidString.lowercased(), hash = BackendCloudBrainMemoryHash.bytes(bytes)
    let part = CloudBrainMemoryPart(storeId: storeID, inventoryRow: row, key: key, version: version,
      resourceHash: hash, bytes: String(bytes.count), index: 0, count: 1, data: bytes.base64EncodedString())
    let payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(part))
    let id = DeckMemoryStore.cloudOperationId(version: version, index: 0, device: peer)
    return .init(v: 1, opId: id, originDevice: peer, domain: CloudBrainMemoryFormat.domain(row),
      entityId: BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + "\n0"), revision: id, parents: [], kind: .put,
      source: .init(sourceId: "memory/" + row, recordId: key, offset: 0, rawHash: hash), createdAt: 1000,
      payload: payload, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload)))
  }

  @Test func incomingFileChecksOnlyItsOwnRemovalAndAFullCaptureStillChecksEveryFileItDidNotFind() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-missing-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MigrationCostSecrets(), checks = MigrationMissingChecks()
    let records = (0..<400).map { costSecret("file-" + String($0)) } + [costSecret("missing")]
    await store.seed(records)
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: root, gate: { true },
      name: { _ in "Fixture file" }, remove: { _ in false }, locallyMissing: { await checks.check($0) })
    await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
      local: SymmetricKey(data: Data(repeating: 8, count: 32))))
    _ = try await owner.capture()
    _ = await checks.take()
    let began = Date()
    for record in records { _ = try await owner.merge(record) }
    let targeted = await checks.take()
    #expect(targeted.count == 401)
    #expect(Set(targeted).count == 401)
    #expect(await store.attempts()["missing"] == nil, "a locally removed target still stays removed")
    let seconds = Date().timeIntervalSince(began)
    // A full inventory finds the files itself (28 Dec); every unmarked one it did not find is asked for, and only those.
    let gone = (0..<400).filter { $0 % 4 == 0 }.map { "file-" + String($0) }
    await store.drop(gone)
    _ = try await owner.capture()
    let full = await checks.take()
    #expect(full.count == gone.count && Set(full) == Set(gone), "full inventories still check every unmarked file they did not find")
    print("live-shape removal checks: 401 incoming files, 401 checks instead of 160801; \(seconds) seconds")
  }

  @Test func sixThousandProtectedPositionsAndRealMemoryPacksWithParkedKeysDrainInOrder() async throws {
    let f = try CloudBrainMemoryFixture()
    defer { try? FileManager.default.removeItem(at: f.base) }
    try await f.store.cloudResumeCapture(stateRoot: f.stateRoot, rows: ["I01", "I02", "I05"])
    let storeID = UUID().uuidString.lowercased()
    let lookup = try await f.store.migrationCostHistory(storeID: storeID)
    let service = CloudUpgradeFixtureService(device: peer)
    let store = try CloudSyncStore(root: f.base.appendingPathComponent("Sync"), subject: subject)
    let owner = MigrationCostSecrets(), localKeys = CloudSecretsFixtureLocal()
    let now: Int64 = 1_800_000_000_000
    let policy = CloudSecretsPolicy(capabilities: { .init(features: ["cloud"], storageEntitled: true,
      aiSubscriptionsEnabled: false, expiresAt: now + 300_000) }, now: { now })
    let keySubject = CloudSubject(issuer: CloudWire.issuer, sub: subject.sub)
    let recovery = try CloudRecoveryKeys(entropy: Data(repeating: 6, count: 32), sub: subject.sub).publicKey
    try await localKeys.saveVerified(.init(subject: keySubject, deviceId: local, epoch: 1, version: .init(1),
      root: Data(repeating: 3, count: 32), recoveryPublicKey: recovery))
    let protectedContent = CloudSecretsContent(subject: keySubject, deviceId: local, local: localKeys, policy: policy)
    let secretAdapter = CloudSecretsLogicalAdapter(store: owner, content: protectedContent, policy: policy, deviceId: peer,
      keepConflicts: { _ in throw CloudFailure.unavailable }, retainIncomingConflict: { _ in })
    let sync = try CloudSyncEngine(store: store, transport: service, objects: service, content: content(),
      budget: .init(store: store), subject: subject.sub, deviceId: local, epoch: 1,
      brainDomains: ["brain/memory/i01", "brain/memory/i02"], secretsDomains: ["app"], secretsContent: protectedContent,
      signer: { _ in CloudSyncBytes.base64(Data(repeating: 7, count: 64)) }, verifySignature: { _, _ in })
    try await sync.register(adapter: f.adapter("I01")); try await sync.register(adapter: f.adapter("I02"))
    try await sync.register(adapter: secretAdapter)
    let parked = try await secretAdapter.snapshot(records: (0..<300).map { costSecret("parked-" + String($0)) },
      cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:])).operations
    try store.transaction {
      for op in parked {
        try store.execute("INSERT INTO parked_ops(opId,domain,entityId,sourceId,projectId,bytes,origin,reason,conflict,attempts,nextAt,parkedAt) VALUES (?,?,?,?,?,?,?,?,0,0,0,0)",
          [Data(op.opId.utf8), Data(op.domain.utf8), Data(op.entityId.utf8), Data(op.source.sourceId.utf8), Data(),
           try CloudSyncCanonical.encode(op), try CloudSyncCanonical.encode(CloudImportOrigin(deviceId: peer, sequence: .init(1))), Data("Fixture key files wait".utf8)])
      }
    }
    var waiting: [(CloudSequence, String)] = []
    var secretIds: [String] = []
    // Of 6,000 protected-feed positions, only 12 carry passwords. 2,400 memory packs already wait by kind.
    for index in 0..<6_000 {
      let pack: CloudSegment
      if index % 500 == 499 {
        let record = costSecret("arrived-" + String(index)); secretIds.append(record.recordId)
        let operations = try await secretAdapter.snapshot(records: [record], cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:])).operations
        let id = UUID().uuidString.lowercased()
        let envelope = try await protectedContent.seal(CloudSyncPack.encode(operations), blobId: id,
          storageClass: .secrets, purpose: .secret, epoch: 1, codec: .identity)
        let bytes = try CloudSyncCanonical.encode(envelope)
        pack = .init(descriptor: .init(segmentId: id, requestId: UUID().uuidString.lowercased(), storageClass: .secrets,
          purpose: .secret, domains: ["app"], keyEpoch: 1, sha256: CloudSyncBytes.hash(bytes), bytes: Int64(bytes.count),
          opCount: 1, format: "td-ops-1", signature: CloudSyncBytes.base64(Data(repeating: 7, count: 64))), ciphertext: CloudSyncBytes.base64(bytes))
      } else if waiting.count < 2_400 {
        let number = waiting.count, row = number < 1_200 ? "I01" : "I02"
        pack = try await segment([costMemory(row, index: number, storeID: storeID)])
        waiting.append((.init(UInt64(index + 1)), CloudBrainMemoryFormat.domain(row)))
      } else {
        pack = try await segment([memory("I01", entity: "already-read-" + String(index))])
      }
      _ = try await service.commit(pack)
    }
    try store.transaction {
      for (seq, domain) in waiting { try store.waitForKind(seq: seq, storageClass: .brain, deviceId: peer, domains: [domain]) }
      try store.set("brainSeq", CloudSequence(6_000)); try store.set("headSeq", CloudSequence(6_000)); try store.set("baseline", "feed")
    }
    let began = Date()
    _ = try await sync.debugPull(slice: 0, catchupSlice: 0)
    let passwordSeconds = Date().timeIntervalSince(began)
    #expect(try store.value("secretsSeq") as CloudSequence? == .init(6_000), "sparse passwords reach the head before the waiting-memory batch")
    let firstTries = await owner.attempts().filter { $0.key.hasPrefix("parked-") }
    #expect(firstTries.count == 300)
    #expect(firstTries.values.allSatisfy { $0 == 1 })
    #expect(try store.kindWaitingCount() == 2_399)
    for _ in 0..<10 {
      if try store.kindWaitingCount() == 0 { break }
      _ = try await sync.debugPull(slice: 60, catchupSlice: 60)
    }
    let seconds = Date().timeIntervalSince(began)
    #expect(try store.kindWaitingCount() == 0)
    #expect(try store.rows("SELECT opId FROM parked_ops").count == 300)
    #expect(await owner.attempts().filter { $0.key.hasPrefix("arrived-") }.count == 12)
    #expect(await owner.order() == secretIds)
    #expect(try await f.store.migrationCostMemoryResult() == (1_200, 1_200))
    #expect(seconds < 180, "scratch work must drain comfortably inside the one-hour live target")
    await sync.debugClearPullRequested()
    _ = try await sync.debugPull(slice: 0, catchupSlice: 0)
    #expect(await sync.debugPullRequested == false, "future parked retries do not spin an empty queue")
    print("live-shape mixed: 6000 protected positions (12 secret packs) reached head in \(passwordSeconds) s; 2400 REAL memory packs -> \(try store.kindWaitingCount()) in \(seconds) s; 300 parked keys retained; labels old/new 10 reads \(lookup.0)/\(lookup.1) s; message IDs old/new 10 reads \(lookup.2)/\(lookup.3) s")
    await sync.stop(); await f.close()
  }
}

private extension DeckMemoryStore {
  func migrationCostHistory(storeID: String) throws -> (Double, Double, Double, Double) {
    let body = Data("{\"references\":{\"path\":{\"id\":{\"value\":\"fixture/unrelated\"}}}}".utf8)
    try db.transaction {
      for index in 0..<70_000 {
        try db.run("INSERT INTO cloud_memory_versions(store_id,resource_key,revision,content_hash,inventory,body,projection,parents) VALUES (?,?,?,?,?,?,?,?)",
          [.text(storeID), .text("row/notes/filler-" + String(index)), .text("fixture-" + String(index)), .text(String(repeating: "0", count: 64)),
           .text(index < 6_200 ? "I05" : "I02"), .blob(body), index < 6_200 ? .null : .text(""), .blob(Data("[]".utf8))])
      }
      for index in 1...57_316 {
        let keys = try CloudWire.canonical([CloudBrainMemoryCell(type: "integer", value: String(-index))])
        try db.run("INSERT INTO cloud_memory_origins(table_name,native_key,store_id,resource_key,original_keys) VALUES ('diary',?,?,?,?)",
          [.text(String(decoding: keys, as: UTF8.self)), .text(storeID), .text("row/diary/filler-" + String(index)), .blob(keys)])
      }
    }
    _ = try cloudWaitingTable()
    let tail = " WHERE store_id=? AND (projection IS NULL OR projection='history') AND resource_key>='row/' AND resource_key<'row0' AND inventory IN ('I04','I05') AND rowid>? AND json_extract(CAST(body AS TEXT),'$.references.path.id.value')=? ORDER BY rowid LIMIT 1"
    let args: [DeckMemorySQL] = [.text(storeID), .int(0), .text("fixture/no-match")]
    let indexed = "SELECT rowid FROM cloud_memory_versions" + tail
    let plan = try db.rows("EXPLAIN QUERY PLAN " + indexed, args).map { $0.text(3) }
    #expect(plan.contains { $0.contains("cloud_memory_labels_path") })
    #expect(!plan.contains { $0.contains("TEMP B-TREE") })
    let began = Date()
    for _ in 0..<10 { _ = try db.rows("SELECT rowid FROM cloud_memory_versions NOT INDEXED" + tail, args) }
    let old = Date().timeIntervalSince(began), next = Date()
    for _ in 0..<10 { _ = try db.rows(indexed, args) }
    let labels = Date().timeIntervalSince(next)
    let originTail = " WHERE table_name=? AND store_id=? AND resource_key=? ORDER BY rowid DESC LIMIT 1"
    let originArgs: [DeckMemorySQL] = [.text("diary"), .text(storeID), .text("row/diary/no-match")]
    let originQuery = "SELECT native_key FROM cloud_memory_origins" + originTail
    let originPlan = try db.rows("EXPLAIN QUERY PLAN " + originQuery, originArgs).map { $0.text(3) }
    #expect(originPlan.contains { $0.contains("cloud_memory_origins_remote") })
    #expect(!originPlan.contains { $0.contains("TEMP B-TREE") })
    let originBegan = Date()
    for _ in 0..<10 { _ = try db.rows("SELECT native_key FROM cloud_memory_origins INDEXED BY sqlite_autoindex_cloud_memory_origins_1" + originTail, originArgs) }
    let originOld = Date().timeIntervalSince(originBegan), originNext = Date()
    for _ in 0..<10 { _ = try db.rows(originQuery, originArgs) }
    return (old, labels, originOld, Date().timeIntervalSince(originNext))
  }
  func migrationCostMemoryResult() throws -> (Int, Int) {
    let notes = Int(try db.first("SELECT count(*) FROM notes WHERE id LIKE 'migration-%'")?.int(0) ?? 0)
    let diary = try db.rows("SELECT external_id FROM diary WHERE external_id LIKE 'cloud:%:migration-%' ORDER BY id")
      .map { $0.text(0).split(separator: ":").last.map(String.init) ?? "" }
    #expect(diary == (1_200..<2_400).map { "migration-" + String($0) }, "messages keep their original order")
    let files = try db.rows("SELECT resource_key FROM cloud_memory_versions WHERE resource_key LIKE 'file/hoot/notes/migration-%' ORDER BY rowid").map { $0.text(0) }
    #expect(files == (0..<1_200).map { "file/hoot/notes/migration-" + String($0) + ".md" }, "notes keep their original order")
    return (notes, diary.count)
  }
}
