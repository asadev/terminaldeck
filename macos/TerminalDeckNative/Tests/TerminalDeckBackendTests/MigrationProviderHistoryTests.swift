import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MigrationProviderHistoryTests {
  /// Recreate the pre-exclusion document shape, using the same field codec on an allowed name.
  static func legacy(place: BackendCloudBootFilesPlace, relative: String, bytes: Data,
    context: BackendCloudAISettingsStore.Context, at: Int64) throws -> CloudSecretRecord {
    let safe = "plugins/history-fixture/" + URL(fileURLWithPath: relative).lastPathComponent
    let captured = try BackendCloudAISettingsDocument.capture(place: place, relative: safe, bytes: bytes,
      context: context, previous: nil, device: context.device, at: at).record
    let id = BackendCloudAISettingsDocument.id(place, relative: relative)
    let record = try BackendArrivalAISettings.makeRecord(id: id, provider: captured.provider, profileId: captured.profileId,
      scope: captured.scope, format: captured.format,
      file: context.paths().export(place.root.appendingPathComponent(relative).path), fields: captured.fields,
      document: captured.document, beforeSession: captured.beforeSession, executable: captured.executable,
      rawBytes: captured.rawBytes, rawSha256: captured.rawSha256, original: captured.original)
    return try BackendCloudSecretsRecords.record("ai-settings", id, .app,
      BackendCloudAISettingsDocument.Document(kind: place.kind, identity: place.identity, relative: relative, record: record))
  }

  @Test func all275OldProviderFilesAnd521SuccessorsAreKeptWithoutTouchingAnyHome() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let places = [f.home(.claude, "source/claude", identity: "fixture"), f.home(.codex, "source/codex", identity: "fixture")]
    let context = BackendCloudAISettingsStore.Context(places: places, home: f.url("source/home"), dataRoot: f.url("source/data"),
      appID: "fixture", device: f.deviceA, commands: [:])
    func wrapper() async -> BackendProjectSecretFilesSavedDeleteOwner {
      let store = BackendCloudAISettingsStore(stateRoot: f.url("state"), context: { throw CloudFailure.unavailable },
        resolveHome: { _, _ in throw CloudFailure.unavailable })
      let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: f.url("keeper"), gate: { true },
        name: { _ in "Old provider settings" }, remove: { try await store.remove($0) })
      await owner.use(keys: ReleasedAISettingsArrivalTests.keys())
      return owner
    }
    let owner = await wrapper()
    var history: [CloudSecretRecord] = [], latest: [String: CloudSecretRecord] = [:]
    for index in 0..<796 {
      let item = index % 275, place = places[item % 2]
      let relative = item % 2 == 0 ? "plugins/.trash/fixture-\(item)/.claude-plugin/plugin.json"
        : "plugins/cache/fixture-\(item)/.codex-plugin/plugin.json"
      #expect(BackendCloudAISettingsDocument.format(place.kind, relative: relative) == nil, "new captures still exclude these files")
      let record = try Self.legacy(place: place, relative: relative,
        bytes: Data("{\"name\":\"fixture\",\"generation\":\(index),\"apiKey\":\"fixture-history-material\"}".utf8), context: context, at: Int64(index + 1))
      try await owner.validate(record)
      #expect(try await owner.merge(record) == .alreadyPresent)
      #expect(try await owner.verify(record, outcome: .alreadyPresent))
      history.append(record); latest[record.recordId] = record
    }
    #expect(latest.count == 275)
    let reopened = await wrapper()
    for record in history { #expect(try await reopened.verify(record, outcome: .alreadyPresent)) }
    for record in latest.values { #expect(await reopened.lastExchanged(record.recordId) == record) }
    #expect(!f.exists("source"), "no provider home is read, created or restored")
    await reopened.use(keys: nil)
    await #expect(throws: CloudFailure.secretsLocked) { _ = try await reopened.verify(history[0], outcome: .alreadyPresent) }
  }

  @Test func excludedPathsDoNotAcceptTraversalCredentialFilesOrExecutableRecords() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    #expect(!BackendCloudAISettingsDocument.providerOwned(.codex, relative: "plugins/cache/../../auth.json"))
    #expect(!BackendCloudAISettingsDocument.providerOwned(.codex, relative: "plugins/cache/auth.json"))
    #expect(!BackendCloudAISettingsDocument.providerOwned(.claude, relative: "plugins/.trash/.credentials.json"))
    let place = f.home(.codex, "source/codex", identity: "fixture")
    let context = BackendCloudAISettingsStore.Context(places: [place], home: f.url("home"), dataRoot: f.url("data"),
      appID: "fixture", device: f.deviceA, commands: [:])
    let record = try Self.legacy(place: place, relative: "plugins/cache/fixture/plugin.json", bytes: Data("{\"name\":\"fixture\"}".utf8), context: context, at: 1)
    let doc = try BackendCloudAISettingsSealed.$whole.withValue(true) {
      try BackendCloudSecretsRecords.decode(BackendCloudAISettingsDocument.Document.self, record, source: "ai-settings", domain: .app)
    }
    let r = doc.record
    let executable = try BackendArrivalAISettings.makeRecord(id: r.recordId, provider: r.provider, profileId: r.profileId,
      scope: r.scope, format: r.format, file: r.files[0], fields: r.fields, document: r.document,
      beforeSession: r.beforeSession, executable: true, rawBytes: r.rawBytes, rawSha256: r.rawSha256, original: nil)
    let forged = try BackendCloudSecretsRecords.record("ai-settings", record.recordId, .app,
      BackendCloudAISettingsDocument.Document(kind: doc.kind, identity: doc.identity, relative: doc.relative, record: executable))
    let owner = BackendCloudAISettingsStore(stateRoot: f.url("state"), context: { throw CloudFailure.unavailable })
    await #expect(throws: CloudFailure.invalidRequest) { try await owner.validate(forged) }
  }
}
