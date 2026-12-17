import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

struct ReleasedRulesSkillsArrivalTests {
  /// This process's file mask, read without changing it for longer than the two calls.
  static let umask: Int = { let mask = Darwin.umask(0); _ = Darwin.umask(mask); return Int(mask) }()
  static func configuration(_ f: CloudBootFilesFixture, _ mac: String) throws -> BackendAccountConfiguration {
    try .init(dataDirectory: f.url(mac + "/data"), homeDirectory: f.url(mac + "/home"),
      appName: "Fixture", appID: "fixture", helperExecutable: f.url(mac + "/helper"), inheritedEnvironment: [:])
  }
  @Test func rulesAndSkillsArriveInCleanDefaultAndInactiveHomesThroughReleasedI09() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let ca = try Self.configuration(f, "a"), cb = try Self.configuration(f, "b")
    let inactive = BackendAccountProfile(id: "night-reader", name: "Night reader", provider: "codex",
      configDir: ca.profilesRoot.appendingPathComponent("night-reader").path, system: false, color: "", createdAt: 1)
    let aPlaces = BackendCloudBootHomes.places(configuration: ca, profiles: [inactive])
    let bPlaces = BackendCloudBootHomes.places(configuration: cb, profiles: [])
    let bytes = Data((0..<1_100_000).map { UInt8($0 % 251) })
    try f.write("a/home/.claude/CLAUDE.md", "Global rules.\n")
    try f.write("a/home/.claude/settings.json", "{\"model\":\"portable\"}")
    try f.write("a/home/.codex/AGENTS.md", "Codex rules.\n")
    try f.write("a/home/.gemini/commands/go.toml", "prompt = 'Go'\n")
    try f.write("a/data/profiles/night-reader/skills/review/SKILL.md", "Read carefully.\n")
    try f.write("a/data/profiles/night-reader/skills/review/assets/.reference.md", "Hidden reference.\n")
    try f.write("a/data/profiles/night-reader/skills/review/assets/example.bin", data: bytes)
    try f.write("a/data/profiles/night-reader/skills/review/scripts/run.sh", "#!/bin/sh\nexit 0\n")
    try f.write("a/home/.codex/skills/.system/own/SKILL.md", "Built-in skill.\n")
    try f.write("a/home/.claude/plugins/guard/hooks/hooks.json", "{\"hooks\":{}}")
    try f.write("a/home/.claude/plugins/guard/.claude-plugin/plugin.json", "{\"name\":\"guard\"}")
    let a = try await f.mac("a", device: f.deviceA, places: aPlaces)
    let b = try await f.mac("b", device: f.deviceB, places: bPlaces)
    await b.setAutoAccept(true)
    await b.setHomeResolver { kind, id in
      guard let root = BackendCloudBootHomes.destination(kind: kind.rawValue, identity: id, configuration: cb, profiles: []) else { return nil }
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return .init(kind: kind, identity: id, root: root)
    }
    let sent = try await CloudBootFilesFixture.snapshot(a).operations
    #expect(!sent.isEmpty && sent.allSatisfy { $0.domain == CloudBootFilesFormat.domain })
    try await CloudBootFilesFixture.apply(b, sent, device: f.deviceA)
    #expect(f.text("b/home/.claude/CLAUDE.md") == "Global rules.\n")
    #expect(f.text("b/home/.claude/settings.json") == "{\"model\":\"portable\"}")
    #expect(f.text("b/home/.codex/AGENTS.md") == "Codex rules.\n")
    #expect(f.text("b/home/.gemini/commands/go.toml") == "prompt = 'Go'\n")
    #expect(f.text("b/data/profiles/night-reader/skills/review/SKILL.md") == "Read carefully.\n")
    #expect(try Data(contentsOf: f.url("b/data/profiles/night-reader/skills/review/assets/example.bin")) == bytes)
    // Created 0755 before the umask (`BackendCloudBootFilesDisk.stage`): runnable for him whatever the umask (077 on the MacBook).
    #expect(f.mode("b/data/profiles/night-reader/skills/review/scripts/run.sh") == 0o755 & ~Self.umask)
    #expect(f.text("b/data/profiles/night-reader/skills/review/assets/.reference.md") == "Hidden reference.\n")
    #expect(f.text("b/home/.codex/skills/.system/own/SKILL.md") == "Built-in skill.\n")
    #expect(f.text("b/home/.claude/plugins/guard/hooks/hooks.json") == "{\"hooks\":{}}")
    #expect(f.text("b/home/.claude/plugins/guard/.claude-plugin/plugin.json") == "{\"name\":\"guard\"}")
    try await b.refresh()
    #expect(try await CloudBootFilesFixture.local(b).operations.isEmpty)
    #expect(try await b.coverage().allSatisfy(\.complete))
  }

  @Test func redirectedAndConventionalDefaultsBothKeepTheirOwnerIdentity() throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let config = try BackendAccountConfiguration(dataDirectory: f.url("data"), homeDirectory: f.url("home"),
      appName: "Fixture", appID: "fixture", helperExecutable: f.url("helper"),
      inheritedEnvironment: ["CODEX_HOME": f.url("external/codex").path])
    let places = BackendCloudBootHomes.places(configuration: config, profiles: [])
    #expect(places.contains { $0.kind == .codex && $0.identity == BackendAccountProfile.systemID("codex") && $0.root.path == f.url("external/codex").path })
    #expect(places.contains { $0.kind == .codex && $0.identity == "default" && $0.root.path == f.url("home/.codex").path })
    #expect(BackendCloudBootHomes.destination(kind: "codex", identity: "../../outside", configuration: config, profiles: []) == nil)
  }

  @Test func managedProjectSettingsCannotRaceTheSealedSettingsOwner() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    try f.write("a/p/.claude/settings.json", "{\"model\":\"from-a\"}")
    try f.write("a/p/CLAUDE.md", "Rules.\n")
    try f.folder("b/p")
    let a = try await f.mac("a", device: f.deviceA, places: [f.project("p", "a/p")])
    let b = try await f.mac("b", device: f.deviceB, places: [f.project("p", "b/p")])
    await b.setAutoAccept(true)
    await b.setSettingsManaged(true)
    try await CloudBootFilesFixture.apply(b, try await CloudBootFilesFixture.snapshot(a).operations, device: f.deviceA)
    #expect(f.text("b/p/CLAUDE.md") == "Rules.\n")
    #expect(!f.exists("b/p/.claude/settings.json"))
    let before = try await CloudBootFilesFixture.local(a).cursor
    await a.setSettingsManaged(true)
    try f.write("a/p/.claude/settings.json", "{\"model\":\"new-setting\"}")
    try await a.refresh()
    #expect(try await CloudBootFilesFixture.local(a, after: before).operations.isEmpty)
  }
}
