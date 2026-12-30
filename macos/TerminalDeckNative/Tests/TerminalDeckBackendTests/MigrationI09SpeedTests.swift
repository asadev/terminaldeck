import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

extension MigrationLiveShapeTests {
  @Test func fourThousandPacksAcrossSixAccountHomesKeepEveryVersionAndPlaceEachFileOnce() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let kinds: [CloudBootFilesPlaceKind] = [.claude, .claude, .codex, .claude, .claude, .claude]
    let places = try (0..<6).map { home -> BackendCloudBootFilesPlace in
      try f.folder("receiver/home-\(home)")
      // Source-like folders full of unrelated provider files must never be walked per arrival.
      for n in 0..<1_000 { try f.write("receiver/home-\(home)/projects/unrelated-\(n).json", "fixture\n") }
      return f.home(kinds[home], "receiver/home-\(home)", identity: "account-\(home)")
    }
    let receiver = try await f.mac("receiver", device: local, places: places)
    let store = try CloudSyncStore(root: f.url("sync"), subject: subject)
    // The live Mac has 28,326 saved links. The old cycle query sorted ALL of them twice per pack.
    try store.transaction {
      try store.execute("""
        WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<30000)
        INSERT INTO record_links(child,parent) SELECT CAST('unrelated-child-'||x AS BLOB),CAST('unrelated-parent-'||x AS BLOB) FROM n
        """)
    }
    let service = CloudUpgradeFixtureService(device: peer)
    let sync = try engine(store, service, domains: ["brain/files/i09"])
    try await sync.register(adapter: receiver)
    await receiver.setBacklogWaits { seq in try? await sync.backlogWaits(after: seq, domain: "brain/files/i09") }
    let storeID = UUID().uuidString.lowercased(), packCount = 4_307, fileCount = 72
    var packs: [[CloudOperation]] = [], heads: [Int: String] = [:], expected: [Int: String] = [:]
    var allHashes = Set<String>()
    for pack in 0..<packCount {
      let file = pack % fileCount, home = file % 6, relative = "skills/migration-\(file)/SKILL.md"
      let sourceId = places[home].sourceId, key = "file/" + sourceId + "/" + relative
      var operations: [CloudOperation] = []
      for turn in 0..<3 {
        let version = UUID().uuidString.lowercased(), parents = heads[file].map { [$0] } ?? []
        let text = "# Instructions \(file), version \(pack)-\(turn)\n" + String(repeating: "Keep the project rules and prior decisions.\n", count: 20)
        let bytes = Data(text.utf8), hash = BackendCloudBrainMemoryHash.bytes(bytes)
        let part = CloudBrainMemoryPart(storeId: storeID, inventoryRow: "I09", key: key, version: version,
          resourceHash: hash, bytes: String(bytes.count), index: 0, count: 1, parents: parents, data: bytes.base64EncodedString())
        let payload = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(part))
        let id = BackendCloudBrainMemoryHash.operationId(version + "\n0")
        operations.append(.init(v: 1, opId: id, originDevice: peer, domain: "brain/files/i09",
          entityId: BackendCloudBrainMemoryHash.uuid(storeID + "\n" + key + "\n0"), revision: id,
          parents: parents.map { BackendCloudBrainMemoryHash.operationId($0 + "\n0") }, kind: .put,
          source: .init(sourceId: sourceId, recordId: key), createdAt: CloudBootFilesFixture.past + Int64(pack * 3 + turn),
          payload: payload, payloadHash: BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(payload))))
        heads[file] = version; expected[file] = text; allHashes.insert(hash)
      }
      packs.append(operations)
    }
    try await wait(packs, store: store, service: service)
    let began = Date()
    _ = try await sync.debugPull(slice: 0, catchupSlice: 0)
    #expect(f.text("receiver/home-0/skills/migration-0/SKILL.md") == nil)
    for _ in 0..<40 {
      if try store.kindWaitingCount() == 0 { break }
      _ = try await sync.debugPull(slice: 120, catchupSlice: 120)
    }
    let elapsed = Date().timeIntervalSince(began)
    #expect(try store.kindWaitingCount() == 0)
    #expect(try store.rows("SELECT opId FROM parked_ops").isEmpty)
    #expect(try store.rows("SELECT seq FROM parked_packs").isEmpty)
    var kept = Set<String>()
    for file in 0..<fileCount {
      let home = file % 6, relative = "skills/migration-\(file)/SKILL.md"
      #expect(f.text("receiver/home-\(home)/" + relative) == expected[file])
      let versions = try await receiver.keptVersions(place: kinds[home], identity: "account-\(home)", relative: relative)
      kept.formUnion(versions.map(\.hash))
    }
    #expect(kept == allHashes, "Every complete version remains in readable history, including the final one")
    #expect(try await receiver.changedFromOtherDevices().count == fileCount, "One final placement per file")
    // A clean, empty pass stays quiet. This inspects the engine's existing work counters, without a timer.
    _ = try await sync.debugPull(slice: 120, catchupSlice: 120)
    let writes = try await receiver.changedFromOtherDevices().count
    #expect(writes == fileCount)
    let quietReads = await sync.quietReads.kindWaiting, settled = await receiver.settledFiles
    _ = try await sync.debugPull(slice: 120, catchupSlice: 120)
    #expect(await sync.quietReads.kindWaiting == quietReads)
    #expect(await receiver.settledFiles == settled, "An empty pass does no file settling or folder walk")
    #expect(elapsed < 3_600, "The 4,307-pack source-shaped backlog must finish inside one hour")
    print("mig-fix7 live-shape: \(packCount) packs -> \(try store.kindWaitingCount()); \(allHashes.count) versions; 6 homes; \(fileCount) files; \(writes) placements; 30000 saved links; \(elapsed) seconds")
    await sync.stop()
  }
}
