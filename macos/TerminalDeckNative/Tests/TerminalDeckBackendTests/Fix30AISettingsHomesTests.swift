import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 30 Dec, row 4b: another Mac's home folder never stands in the AI programs' settings of this Mac.
@Suite("fix30: home folders in AI settings")
struct Fix30AISettingsHomesTests {
  /// A home folder that is on no Mac this test runs on.
  static let other = "/Users/td-fixture-other-mac"

  private func codex(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
    try #require(try await store.capture().first { $0.recordId.hasSuffix("/config.toml") })
  }
  private func values(_ f: CloudBootFilesFixture, _ path: String) throws -> [String: CloudValue] {
    try BackendArrivalAISettingsFields.parse(Data(try #require(f.text(path)).utf8), format: .toml).values
  }
  private func name(_ parts: String...) -> String { BackendArrivalAISettingsFields.pointer(parts) }

  /// The trust line of a project folder is NAMED by its full path, and a notify text holds one: both reach the other
  /// Mac under its own home folder. Codex's fingerprints of its own hook file stay on their Mac.
  @Test func codexTrustLinesAndTextsArriveUnderTheReceiversHome() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys()); await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let homeA = a.context.home.path, homeB = b.context.home.path
    let sent = """
    model = "chosen"
    notify = ["sh", "-c", "touch \(homeA)/seen; true"]

    [projects."\(homeA)/work"]
    trust_level = "trusted"

    [hooks.state."\(homeA)/.codex/hooks.json:stop:0:0"]
    trusted_hash = "sha256:a"

    """
    try f.write("a/home/.codex/config.toml", sent)
    try f.write("b/home/.codex/config.toml", """
    # mine
    [hooks.state."\(homeB)/.codex/hooks.json:stop:0:0"]
    trusted_hash = "sha256:b"

    """)
    let record = try await codex(a.store)
    try await b.store.validate(record)
    #expect(try await b.store.merge(record) == .applied)
    #expect(try await b.store.verify(record, outcome: .applied))
    let text = try #require(f.text("b/home/.codex/config.toml")), arrived = try values(f, "b/home/.codex/config.toml")
    #expect(!text.contains(homeA) && !text.contains("TD_HOME"))
    #expect(text.contains("# mine"))
    #expect(arrived[name("projects", homeB + "/work", "trust_level")] != nil)
    #expect(text.contains("touch \(homeB)/seen; true"))
    #expect(arrived[name("hooks", "state", homeB + "/.codex/hooks.json:stop:0:0", "trusted_hash")] != nil, "its own fingerprint stays")
    #expect(arrived.keys.filter { $0.hasPrefix("/hooks/state") }.count == 1, "the other Mac's fingerprint never comes")
    // The way back changes nothing on the first Mac, and the next look changes nothing on either.
    #expect(try await a.store.merge(try await codex(b.store)) == .alreadyPresent)
    #expect(f.text("a/home/.codex/config.toml") == sent)
    #expect(try await b.store.merge(try await codex(a.store)) == .alreadyPresent)
    #expect(f.text("b/home/.codex/config.toml") == text)
  }

  /// What an earlier version wrote on this Mac: the other Mac's folders as names, in the exact form this app adds.
  @Test func theWrongPlacesOfAnEarlierVersionAreRepairedAndHisOwnLinesStay() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let home = b.context.home.path
    try f.write("b/home/.codex/config.toml", """
    "projects"."\(Self.other)/work"."trust_level" = "trusted"
    "projects"."\(Self.other)/both"."trust_level" = "trusted"
    "hooks"."state"."\(Self.other)/.codex/hooks.json:stop:0:0"."trusted_hash" = "sha256:a"
    note = "from \(Self.other)/notes" # his

    [projects."\(home)/both"]
    trust_level = "untrusted"

    [projects."\(Self.other)/typed-by-him"]
    trust_level = "trusted"

    """)
    _ = try await codex(b.store)
    let text = try #require(f.text("b/home/.codex/config.toml")), now = try values(f, "b/home/.codex/config.toml")
    #expect(now[name("projects", home + "/work", "trust_level")] != nil)
    #expect(now.keys.filter { $0.hasSuffix("both/trust_level") } == [name("projects", home + "/both", "trust_level")])
    #expect(text.contains("trust_level = \"untrusted\""), "this Mac's own answer stays")
    #expect(!now.keys.contains { $0.hasPrefix("/hooks/state") })
    #expect(text.contains("note = \"from \(Self.other)/notes\" # his"))
    #expect(text.contains("[projects.\"\(Self.other)/typed-by-him\"]"), "a line this app did not write is not touched")
    // Repaired once: the next look finds nothing to do.
    _ = try await codex(b.store)
    #expect(f.text("b/home/.codex/config.toml") == text)
  }

  /// A record made by an earlier version still names the sender's home folder.
  @Test func aRecordOfAnEarlierVersionIsWrittenWithThisMacsHome() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys()); await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    // The sender's home in this test is another folder, so these names travel raw, as they did before.
    try f.write("a/home/.codex/config.toml", """
    model = "chosen"

    [projects."\(Self.other)/work"]
    trust_level = "trusted"

    """)
    let record = try await codex(a.store)
    #expect(try await b.store.merge(record) == .applied)
    let text = try #require(f.text("b/home/.codex/config.toml"))
    #expect(!text.contains(Self.other))
    #expect(try values(f, "b/home/.codex/config.toml")[name("projects", b.context.home.path + "/work", "trust_level")] != nil)
    _ = try await codex(b.store)
    #expect(f.text("b/home/.codex/config.toml") == text)
  }

  @Test func onlyAWholeHomeFolderIsReplaced() {
    let homes = BackendCloudAISettingsHomes(own: "/Users/ann", gone: { $0 == "/Users/bob" })
    #expect(homes.portable("/Users/ann/x /Users/anna/x file:///Users/ann /x/Users/ann") == "${TD_HOME}/x /Users/anna/x file://${TD_HOME} /x/Users/ann")
    #expect(homes.local("${TD_HOME}/x") == "/Users/ann/x")
    #expect(homes.arriving("/Users/bob/x /Users/carl/x /Users/Shared/x /Users/ann/x") == "${TD_HOME}/x /Users/carl/x /Users/Shared/x /Users/ann/x")
    #expect(homes.foreign(in: "'/Users/bob/Library/Application Support/terminaldeck/hook/hook-endpoint.conf'") == ["/Users/bob"])
  }
}
