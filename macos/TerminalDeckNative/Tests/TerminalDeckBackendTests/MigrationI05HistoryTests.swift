import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MigrationI05HistoryTests {
  @Test func indexesOfHistoryOnlyFilesStayKeptAndResumeWhenTheFileArrives() async throws {
    let a = try CloudBrainMemoryFixture(), b = try CloudBrainMemoryFixture()
    do {
      try await a.seed(); try await b.capture()
      let exported = try await a.snapshot("I05").operations
      let labels = try exported.filter { op in
        let p = try JSONDecoder().decode(CloudBrainMemoryPart.self, from: CloudWire.canonical(op.payload))
        guard p.key.hasPrefix("row/notes/") || p.key.hasPrefix("row/files/"), let data = Data(base64Encoded: p.data),
          let row = try? JSONDecoder().decode(CloudBrainMemoryRow.self, from: data), let path = row.references["path"]?.id.value else { return false }
        return path == "hoot/notes/a.md" || path == "hoot/playbook.md"
      }
      #expect(!labels.isEmpty)
      try await b.store.migrationFixtureHistoryOnlyFiles(labels)
      let receipt = try await b.apply(labels, row: "I05")
      #expect(receipt.results.count == labels.count)
      #expect(try await b.store.migrationFixtureHeldLabels() == labels.count)
      #expect(!FileManager.default.fileExists(atPath: b.root.appendingPathComponent("hoot/notes/a.md").path))
      // A real file arrival uses the existing index writer and reconciles its retained labels.
      let files = try await a.snapshot("I01").operations
      _ = try await b.apply(files, row: "I01")
      #expect(try await b.store.migrationFixtureHeldLabels() == 0)
      #expect(FileManager.default.fileExists(atPath: b.root.appendingPathComponent("hoot/notes/a.md").path))
      await a.close(); await b.close()
    } catch { await a.close(); await b.close(); throw error }
  }
}

extension DeckMemoryStore {
  func migrationFixtureHistoryOnlyFiles(_ operations: [CloudOperation]) throws {
    for op in operations {
      let p = try JSONDecoder().decode(CloudBrainMemoryPart.self, from: CloudWire.canonical(op.payload))
      let data = try #require(Data(base64Encoded: p.data))
      let row = try JSONDecoder().decode(CloudBrainMemoryRow.self, from: data)
      let reference = try #require(row.references["path"]), path = try #require(reference.id.value)
      try db.run("INSERT INTO cloud_memory_versions(store_id,resource_key,revision,content_hash,inventory,body,projection,parents) VALUES (?,?,?,?,?,?,?,?)",
        [.text(reference.storeId), .text("file/" + path), .text(UUID().uuidString.lowercased()), .text(String(repeating: "b", count: 64)),
         .text("I01"), .blob(Data()), .text(""), .blob(Data("[]".utf8))])
    }
  }
  func migrationFixtureHeldLabels() throws -> Int {
    Int(try db.first("SELECT COUNT(*) FROM cloud_memory_versions WHERE inventory='I05' AND projection=?", [.text(Self.cloudLabelAwaitingArchivedFile)])?.int(0) ?? 0)
  }
}
