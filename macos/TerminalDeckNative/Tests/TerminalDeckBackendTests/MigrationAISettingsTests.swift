import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MigrationAISettingsTests {
  @Test func settingsReferencesCanNameLinkedCommandsAndMovedProjectsWithoutAllowingLinkedDestinations() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    try f.write("a/home/tools/command", "fixture")
    try f.write("b/home/actual/command", "unchanged target")
    try FileManager.default.createSymbolicLink(atPath: f.url("b/home/tools").path, withDestinationPath: f.url("b/home/actual").path)
    try f.write("a/home/.codex/config.toml", "command = '" + f.url("a/home/tools/command").path + "'\n")
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let record = try #require(await a.store.capture().first { $0.recordId.hasSuffix("config.toml") })
    try await b.store.validate(record)
    #expect(try await b.store.merge(record) == .applied)
    #expect(try await b.store.verify(record, outcome: .applied))
    #expect(f.text("b/home/.codex/config.toml")?.contains(f.url("b/home/tools/command").path) == true)
    #expect(f.text("b/home/actual/command") == "unchanged target")
    // The exact same link stays refused by destination projection.
    let path = try b.context.paths().export(f.url("b/home/tools/command").path)
    #expect(throws: ArrivalPathFailure.unsafeParent) { _ = try b.context.paths().project(path) }
    // A linked settings file never writes through to another folder.
    try FileManager.default.removeItem(at: f.url("b/home/.codex/config.toml"))
    try FileManager.default.createSymbolicLink(atPath: f.url("b/home/.codex/config.toml").path, withDestinationPath: f.url("b/home/actual/command").path)
    await #expect(throws: (any Error).self) { _ = try await b.store.merge(record) }
    #expect(f.text("b/home/actual/command") == "unchanged target")
  }

  @Test func pluginSettingsWithTheParkedFileKindsValidateAndReplayInOrder() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let kinds = [".claude-plugin/plugin.json", ".codex-plugin/plugin.json", ".mcp.json", "hooks/hooks.json"]
    var latest: [String: CloudSecretRecord] = [:]
    for index in 0..<798 { // 271 initial files and 527 later versions, as in the parked settings feed.
      let item = index % 271
      let relative = "plugins/cache/fixture-\(item)/1.0/" + kinds[item % kinds.count]
      let place = try #require(a.context.places.first { $0.kind == .claude })
      let bytes = Data("{\"name\":\"fixture\",\"version\":\"1.0.0\",\"generation\":\(index),\"author\":{\"name\":\"fixture\"}}".utf8)
      let prior = try latest[relative].map { previous in try BackendCloudAISettingsSealed.$whole.withValue(true) {
        try BackendCloudSecretsRecords.decode(BackendCloudAISettingsDocument.Document.self, previous, source: "ai-settings", domain: .app).record
      } }
      let document = try BackendCloudAISettingsDocument.capture(place: place, relative: relative, bytes: bytes,
        context: a.context, previous: prior, device: f.deviceA, at: Int64(index + 1))
      let record = try BackendCloudSecretsRecords.record("ai-settings", document.id, .app, document)
      try await b.store.validate(record)
      _ = try await b.store.merge(record)
      #expect(try await b.store.verify(record, outcome: .applied))
      latest[relative] = record
    }
    #expect(latest.count == 271)
  }
}
