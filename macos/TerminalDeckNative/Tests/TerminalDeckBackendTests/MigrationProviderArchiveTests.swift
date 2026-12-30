import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct MigrationProviderArchiveTests {
  private struct Archive: Decodable { let providerHistory: [String: Data] }
  @Test func completeOldVersionsRemainEncryptedAndVerifyAfterReopening() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let place = f.home(.codex, "source/codex", identity: "fixture")
    let context = BackendCloudAISettingsStore.Context(places: [place], home: f.url("source/home"), dataRoot: f.url("source/data"),
      appID: "fixture", device: f.deviceA, commands: [:])
    let keys = ReleasedAISettingsArrivalTests.keys()
    func open() async -> BackendCloudAISettingsStore {
      let store = BackendCloudAISettingsStore(stateRoot: f.url("state"), context: { throw CloudFailure.unavailable })
      await store.use(keys: keys)
      return store
    }
    let store = await open()
    let first = try MigrationProviderHistoryTests.legacy(place: place, relative: "plugins/cache/fixture/plugin.json",
      bytes: Data("{\"apiKey\":\"fixture-first-private-value\"}".utf8), context: context, at: 1)
    let second = try MigrationProviderHistoryTests.legacy(place: place, relative: "plugins/cache/fixture/plugin.json",
      bytes: Data("{\"apiKey\":\"fixture-second-private-value\"}".utf8), context: context, at: 2)
    for record in [first, second] { #expect(try await store.merge(record) == .alreadyPresent) }
    let files = f.listing("state").filter { $0.hasSuffix(".bin") }
    #expect(files.count == 1)
    let file = f.url("state").appendingPathComponent(try #require(files.first))
    let sealed = try Data(contentsOf: file)
    #expect(sealed.range(of: Data("fixture-first-private-value".utf8)) == nil)
    #expect(sealed.range(of: Data("fixture-second-private-value".utf8)) == nil)
    #expect((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: keys.local)
    let archived = try JSONDecoder().decode(Archive.self, from: plain).providerHistory
    #expect(archived.count == 2)
    #expect(archived.values.contains { $0.range(of: Data("fixture-first-private-value".utf8)) != nil })
    #expect(archived.values.contains { $0.range(of: Data("fixture-second-private-value".utf8)) != nil })
    #expect(archived.allSatisfy { CloudSecretsCrypto.hash($0.value) == $0.key })
    let reopened = await open()
    #expect(try await reopened.verify(first, outcome: .alreadyPresent))
    #expect(try await reopened.verify(second, outcome: .alreadyPresent))
    #expect(!f.exists("source"))
  }
}
