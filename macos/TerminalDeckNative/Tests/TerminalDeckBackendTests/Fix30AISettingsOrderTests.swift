import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 30 Dec, row 4c: a setting of another Mac replaces the one here only when it is newer.
@Suite("fix30: older AI settings never over newer")
struct Fix30AISettingsOrderTests {
  /// A Mac that has been level with the Cloud for a while is no newcomer. An older record of another Mac
  /// (a Mac that was off for weeks) changes nothing here, also not a setting this Mac never changed; a newer one does.
  @Test func anOlderRecordNeverReplacesASettingHere() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    let clockA = CloudLeanFixture.Box<Int64>(1_800_000_000_000), clockB = CloudLeanFixture.Box<Int64>(1_900_000_000_000)
    let away = BackendCloudAISettingsStore(stateRoot: f.url("a/clocked"), context: { a.context }, now: { clockA.value })
    let here = BackendCloudAISettingsStore(stateRoot: f.url("b/clocked"), context: { b.context }, level: { true }, now: { clockB.value })
    await away.use(keys: ReleasedAISettingsArrivalTests.keys()); await here.use(keys: ReleasedAISettingsArrivalTests.keys())
    func record(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    func read(_ side: String) throws -> NativeRPCValue {
      try NativeRPCValue.parseJSON(Data(try #require(f.text(side + "/home/.claude/settings.json")).utf8))
    }
    try f.write("a/home/.claude/settings.json", #"{"model":"old","theme":"old","onlyThere":1}"#)
    let late = try await record(away)
    try f.write("b/home/.claude/settings.json", #"{"model":"mine","theme":"mine"}"#)
    _ = try await record(here)
    clockB.value += 2 * 60 * 60 * 1000
    _ = try await record(here)
    _ = try await here.merge(late)
    #expect(try read("b")["model"].string == "mine" && read("b")["theme"].string == "mine")
    #expect(try read("b")["onlyThere"].number == 1, "a setting this Mac does not have still comes")
    // A change made there after all that is newer, and wins here.
    clockA.value = clockB.value + 1000
    try f.write("a/home/.claude/settings.json", #"{"model":"newer","theme":"old","onlyThere":1}"#)
    _ = try await here.merge(try await record(away))
    #expect(try read("b")["model"].string == "newer")
    #expect(try read("b")["theme"].string == "mine")
    // Both Macs end on the same settings.
    _ = try await away.merge(try await record(here)); _ = try await here.merge(try await record(away))
    _ = try await away.merge(try await record(here))
    #expect(try read("a")["model"].string == "newer" && read("a")["theme"] == read("b")["theme"])
  }

  /// Review of 30 Dec, row 1: the ordinary feed is level, the saved passwords (and his AI settings with them) are hours
  /// behind. The new Mac is still a newcomer: when his older settings arrive at last, they win over its untouched ones.
  /// What he changed on the new Mac meanwhile stays his, and is saved with its own time all along.
  @Test func aNewMacGivesWayHoweverLateTheSavedPasswordsFeedIs() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    let sync = try CloudSyncStore(root: f.url("b/sync"), subject: .init(issuer: "https://fixture.example.test", sub: "fixture"))
    let clockA = CloudLeanFixture.Box<Int64>(1_800_000_000_000), clockB = CloudLeanFixture.Box<Int64>(1_900_000_000_000)
    let old = BackendCloudAISettingsStore(stateRoot: f.url("a/clocked"), context: { a.context }, now: { clockA.value })
    let new = BackendCloudAISettingsStore(stateRoot: f.url("b/clocked"), context: { b.context },
      level: { BackendCloudAISettingsStore.level(catchingUp: false, sync: sync) }, now: { clockB.value })
    await old.use(keys: ReleasedAISettingsArrivalTests.keys()); await new.use(keys: ReleasedAISettingsArrivalTests.keys())
    func record(_ store: BackendCloudAISettingsStore) async throws -> CloudSecretRecord {
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    try f.write("a/home/.claude/settings.json", #"{"model":"his","theme":"his","effort":"his"}"#)
    let his = try await record(old)
    // Ordinary work read to the end, the saved passwords stand still at 3 of 9.
    try sync.set("headSeq", CloudSequence(9)); try sync.set("brainSeq", CloudSequence(9))
    try sync.set("secretsSeq", CloudSequence(3)); try sync.set("secretsPending", true)
    try f.write("b/home/.claude/settings.json", #"{"model":"default","theme":"default","effort":"default"}"#)
    let first = try await record(new)
    clockB.value += 2 * 60 * 60 * 1000
    _ = try await record(new)
    try f.write("b/home/.claude/settings.json", #"{"model":"default","theme":"default","effort":"changed here"}"#)
    #expect(try await record(new) != first, "his change on this Mac is saved and sent while the feed stands still")
    clockB.value += 2 * 60 * 60 * 1000
    _ = try await record(new)
    #expect(try await new.merge(his) == .applied)
    let json = try NativeRPCValue.parseJSON(Data(try #require(f.text("b/home/.claude/settings.json")).utf8))
    #expect(json["model"].string == "his" && json["theme"].string == "his")
    #expect(json["effort"].string == "changed here")
  }
}
