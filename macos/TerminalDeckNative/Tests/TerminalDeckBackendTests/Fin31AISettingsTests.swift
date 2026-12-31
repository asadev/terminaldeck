import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 31 Dec: the rare ways in which older AI settings, or a new Mac's defaults, could stand over his.
@Suite("fin31: his AI settings win in the rare cases too")
struct Fin31AISettingsTests {
  private typealias Store = BackendCloudAISettingsStore
  private static let hour: Int64 = 60 * 60 * 1000
  private struct Mac {
    let store: Store, clock: CloudLeanFixture.Box<Int64>, name: String, f: CloudBootFilesFixture
    func write(_ settings: String) throws { try f.write(name + "/home/.claude/settings.json", settings) }
    func record() async throws -> CloudSecretRecord {
      try #require(try await store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    }
    func read() throws -> NativeRPCValue {
      try NativeRPCValue.parseJSON(Data(try #require(f.text(name + "/home/.claude/settings.json")).utf8))
    }
  }
  private func mac(_ f: CloudBootFilesFixture, _ name: String, at: Int64, level: Bool = false, passedOver: Bool = false,
    keys: CloudSecretsStoreKeys = ReleasedAISettingsArrivalTests.keys()) async throws -> Mac {
    let side = try await ReleasedAISettingsArrivalTests.side(f, name, device: UUID().uuidString.lowercased())
    let clock = CloudLeanFixture.Box<Int64>(at)
    let store = Store(stateRoot: f.url(name + "/clocked"), context: { side.context }, level: { level }, passedOver: { passedOver }, now: { clock.value })
    await store.use(keys: keys)
    return .init(store: store, clock: clock, name: name, f: f)
  }
  /// A Mac that has held its settings for a while: no newcomer.
  private func settled(_ mac: Mac) async throws -> CloudSecretRecord {
    _ = try await mac.record()
    mac.clock.value += 2 * Self.hour
    return try await mac.record()
  }

  /// L6: the key of the saved passwords is replaced. Every setting keeps the time it was really changed, and a file he
  /// deleted by hand on this Mac stays away.
  @Test func aReplacedKeyKeepsWhatThisMacKnew() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let here = try await mac(f, "a", at: 1_800_000_000_000)
    try here.write(#"{"model":"his","theme":"his"}"#)
    try f.write("a/home/.codex/config.toml", "model = \"his\"\n")
    let before = try await here.record()
    let codex = try #require(try await here.store.capture().first { $0.recordId.hasSuffix("/config.toml") })
    try FileManager.default.removeItem(at: f.url("a/home/.codex/config.toml"))
    _ = try await here.store.capture()
    var next = CloudSecretsStoreKeys(epoch: 3, sharedKey: SymmetricKey(data: Data(repeating: 21, count: 32)), local: SymmetricKey(data: Data(repeating: 22, count: 32)))
    // This Mac never held the key in between.
    next.earlier = { epoch in epoch == 1 ? ReleasedAISettingsArrivalTests.keys() : nil }
    here.clock.value += 100 * 24 * Self.hour
    await here.store.use(keys: next)
    #expect(try await here.record() == before, "nothing counts as changed at the moment of the new key")
    _ = try await here.store.merge(codex)
    #expect(!f.exists("a/home/.codex/config.toml"))
    // And it is kept under the new key: a restart finds it without the old one.
    next.earlier = nil
    await here.store.use(keys: nil); await here.store.use(keys: next)
    #expect(try await here.record() == before)
  }
  /// I1: a look at settings nobody changed says so; every change of a file, an arrival and a newcomer's hour asks for a
  /// whole look.
  @Test func settingsNobodyChangedAreNotReadAgain() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let here = try await mac(f, "a", at: 1_800_000_000_000, level: true)
    try here.write(#"{"model":"his"}"#)
    _ = try await here.record()
    let new = try #require(try await here.store.changeMark())
    #expect(try await here.store.changeMark() == new)
    // An hour later the next look counts the file as settled: it is a whole one.
    here.clock.value += 2 * Self.hour
    #expect(try await here.store.changeMark() == nil)
    _ = try await here.record()
    let calm = try #require(try await here.store.changeMark())
    _ = try await here.record()
    #expect(try await here.store.changeMark() == calm, "a look that finds nothing changes nothing")
    // His edit, a file of the same length, a new file and a file that went away.
    try here.write(#"{"model":"new"}"#)
    let edited = try #require(try await here.store.changeMark())
    #expect(edited != calm)
    try f.write("a/home/.codex/config.toml", "model = \"his\"\n")
    _ = try await here.store.capture()
    here.clock.value += 2 * Self.hour
    _ = try await here.store.capture()
    let added = try #require(try await here.store.changeMark())
    #expect(added != edited)
    try FileManager.default.removeItem(at: f.url("a/home/.codex/config.toml"))
    #expect(try await here.store.changeMark() != added)
    // Another key: read whole.
    let gone = try await here.store.changeMark()
    await here.store.use(keys: nil)
    #expect(try await here.store.changeMark() == nil)
    await here.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    #expect(try await here.store.changeMark() != gone)
  }
  @Test func whatCannotBeReadAtTheMomentOfTheNewKeyWaitsAndIsTriedAgain() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let here = try await mac(f, "a", at: 1_800_000_000_000)
    try here.write(#"{"model":"his"}"#)
    let before = try await here.record()
    let busy = CloudLeanFixture.Box(true)
    var next = CloudSecretsStoreKeys(epoch: 2, sharedKey: SymmetricKey(data: Data(repeating: 21, count: 32)), local: SymmetricKey(data: Data(repeating: 22, count: 32)))
    next.earlier = { _ in if busy.value { throw CloudFailure.versionChanged }; return ReleasedAISettingsArrivalTests.keys() }
    here.clock.value += Self.hour
    await here.store.use(keys: next)
    await #expect(throws: (any Error).self) { _ = try await here.store.capture() }
    busy.value = false
    await here.store.use(keys: next)
    #expect(try await here.record() == before)
  }

  /// L6: packs of a replaced key were passed over, so his settings are still missing though the feed is read to its end.
  /// The new Mac stays a newcomer until another Mac has sent them again.
  @Test func aNewMacWaitsForHisSettingsAfterAKeyChange() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let old = try await mac(f, "a", at: 1_800_000_000_000, level: true)
    try old.write(#"{"model":"his","theme":"his"}"#)
    let his = try await settled(old)
    let new = try await mac(f, "b", at: 1_900_000_000_000, level: true, passedOver: true)
    try new.write(#"{"model":"default","theme":"default"}"#)
    _ = try await settled(new)
    _ = try await new.store.merge(his)
    #expect(try new.read()["model"].string == "his" && new.read()["theme"].string == "his")
    // His settings have come again: a file found after that is settled as always, an older record changes nothing in it.
    try f.write("a/home/.codex/config.toml", "model = \"old\"\n")
    try f.write("b/home/.codex/config.toml", "model = \"mine\"\n")
    let late = try #require(try await old.store.capture().first { $0.recordId.hasSuffix("/config.toml") })
    _ = try await new.store.capture()
    new.clock.value += 2 * Self.hour
    _ = try await new.store.capture()
    _ = try await new.store.merge(late)
    #expect(f.text("b/home/.codex/config.toml")?.contains("mine") == true)
  }

  /// Row 102: the feed is read to its end, but this Mac refused a pack of saved passwords, or holds one of a device it does
  /// not trust. His settings may be in it, so the new Mac stays a newcomer and gives way when they come, however late. The
  /// question is asked as the app asks it. Without such a pack the same Mac is settled and an older record changes nothing.
  @Test(arguments: ["refused", "refused past the list", "held", "held past the list", "parked", "nothing", "decided"])
  func aNewMacWaitsForHisSettingsWhileAPackIsRefusedOrHeld(waiting: String) async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let old = try await mac(f, "a", at: 1_800_000_000_000, level: true)
    try old.write(#"{"model":"his","theme":"his"}"#)
    let his = try await settled(old)
    let sync = try CloudSyncStore(root: f.url("b/sync"), subject: .init(issuer: "https://fixture.example.test", sub: "fixture"))
    for position in ["headSeq", "brainSeq", "secretsSeq"] { try sync.set(position, CloudSequence(9)) }
    try sync.set("secretsPending", false)
    let other = UUID().uuidString.lowercased()
    if waiting.hasSuffix("past the list") { sync.refusedRowLimit = 0; sync.heldRowLimit = 0 }
    if waiting.hasPrefix("refused") || waiting == "decided" {
      try sync.recordRefused(seq: CloudSequence(4), storageClass: .secrets, deviceId: other, reason: "fixture")
    }
    if waiting.hasPrefix("held") || waiting == "decided" {
      try sync.hold(deviceId: other, seq: CloudSequence(5), storageClass: .secrets, domains: ["app"], operations: 1)
    }
    if waiting == "parked" {
      try sync.execute("INSERT INTO parked_packs(seq,reason,attempts,nextAt) VALUES (?,?,0,0)", [Data("6".utf8), Data("fixture".utf8)])
    }
    if waiting == "decided" {
      try sync.dropRefused(seq: CloudSequence(4))
      try sync.setHeldPosition(deviceId: other, storageClass: .secrets, to: nil)
    }
    let side = try await ReleasedAISettingsArrivalTests.side(f, "b", device: UUID().uuidString.lowercased())
    let clock = CloudLeanFixture.Box<Int64>(1_900_000_000_000)
    let store = Store(stateRoot: f.url("b/clocked"), context: { side.context }, level: { Store.level(catchingUp: false, sync: sync) },
      passedOver: { sync.savedPasswordsUnderReplacedKey() }, now: { clock.value })
    await store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let new = Mac(store: store, clock: clock, name: "b", f: f)
    try new.write(#"{"model":"default","theme":"default"}"#)
    _ = try await settled(new)
    _ = try await new.store.merge(his)
    let wins = ["nothing", "decided"].contains(waiting) ? "default" : "his"
    #expect(try new.read()["model"].string == wins && new.read()["theme"].string == wins)
  }

  /// 31 Dec: packs no key of the account opens lay parked on his Mac, so no file of it was ever settled and its untouched
  /// settings lost to another Mac's older ones. They count like packs under a replaced key: an hour after his settings were
  /// last heard the files are settled; while they were never heard, this Mac still gives way.
  @Test(arguments: [true, false]) func packsNoKeyOpensDoNotKeepAMacANewcomerForGood(heard: Bool) async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let old = try await mac(f, "a", at: 1_800_000_000_000, level: true)
    try old.write(#"{"model":"his","theme":"his"}"#)
    let his = try await settled(old)
    try f.write("a/home/.codex/config.toml", "model = \"old\"\n")
    let late = try #require(try await old.store.capture().first { $0.recordId.hasSuffix("/config.toml") })
    let sync = try CloudSyncStore(root: f.url("b/sync"), subject: .init(issuer: "https://fixture.example.test", sub: "fixture"))
    for position in ["headSeq", "brainSeq", "secretsSeq"] { try sync.set(position, CloudSequence(9)) }
    try sync.set("secretsPending", false)
    for seq in 1...6 {
      try sync.execute("INSERT INTO parked_packs(seq,reason,attempts,nextAt) VALUES (?,?,74,0)", [Data(String(seq).utf8), Data(CloudSyncStore.lockedPack.utf8)])
    }
    let side = try await ReleasedAISettingsArrivalTests.side(f, "b", device: UUID().uuidString.lowercased())
    let clock = CloudLeanFixture.Box<Int64>(1_900_000_000_000)
    let store = Store(stateRoot: f.url("b/clocked"), context: { side.context }, level: { Store.level(catchingUp: false, sync: sync) },
      passedOver: { sync.savedPasswordsUnderReplacedKey() }, now: { clock.value })
    await store.use(keys: ReleasedAISettingsArrivalTests.keys())
    let new = Mac(store: store, clock: clock, name: "b", f: f)
    try new.write(#"{"model":"default","theme":"default"}"#)
    _ = try await settled(new)
    if heard {
      _ = try await new.store.merge(his)
      #expect(try new.read()["model"].string == "his", "until then it gives way")
    }
    try f.write("b/home/.codex/config.toml", "model = \"mine\"\n")
    _ = try await new.store.capture()
    clock.value += 2 * Self.hour
    _ = try await new.store.capture()
    _ = try await new.store.merge(late)
    #expect(f.text("b/home/.codex/config.toml")?.contains(heard ? "mine" : "old") == true)
  }

  /// L8: this Mac already has the account's settings. A new Mac looked at its own untouched defaults later and sent them
  /// before it had received anything: they change nothing here, and his settings reach the new Mac.
  @Test func aNewMacsDefaultsNeverReplaceHisSettingsOnAMacThatHasThem() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let first = try await mac(f, "a", at: 1_800_000_000_000, level: true), here = try await mac(f, "b", at: 1_850_000_000_000)
    try first.write(#"{"model":"his","theme":"his"}"#)
    _ = try await here.store.merge(try await settled(first))
    let his = try await here.record()
    let new = try await mac(f, "c", at: 1_900_000_000_000)
    try new.write(#"{"model":"default","theme":"default","onlyThere":1}"#)
    let defaults = try await new.record()
    try await here.store.validate(defaults)
    #expect(try await here.store.merge(defaults) == .applied)
    #expect(try await here.store.verify(defaults, outcome: .applied))
    #expect(try here.read()["model"].string == "his" && here.read()["theme"].string == "his")
    #expect(try here.read()["onlyThere"].number == 1, "a setting this Mac does not have still comes")
    #expect(f.text("b/home/.claude/settings.json")?.contains("terminaldeck-new") == false)
    _ = try await new.store.merge(his)
    #expect(try new.read()["model"].string == "his" && new.read()["theme"].string == "his")
    // What he changes on the new Mac after that is newer, and wins.
    new.clock.value += Self.hour
    try new.write(#"{"model":"changed there","theme":"his","onlyThere":1}"#)
    _ = try await here.store.merge(try await new.record())
    #expect(try here.read()["model"].string == "changed there" && here.read()["theme"].string == "his")
  }
  /// The same while he already changed something on the new Mac before his settings came: only that one wins.
  @Test func aChangeMadeOnTheNewMacBeforeHisSettingsCameStillCounts() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let here = try await mac(f, "a", at: 1_800_000_000_000, level: true)
    try here.write(#"{"model":"his","theme":"his"}"#)
    _ = try await settled(here)
    let new = try await mac(f, "b", at: 1_900_000_000_000)
    try new.write(#"{"model":"default","theme":"default"}"#)
    _ = try await new.record()
    new.clock.value += 60_000
    try new.write(#"{"model":"changed there","theme":"default"}"#)
    _ = try await here.store.merge(try await new.record())
    #expect(try here.read()["model"].string == "changed there" && here.read()["theme"].string == "his")
  }
  /// Two Macs set up minutes apart, both new: the one that was there first is right, whichever record comes first.
  @Test(arguments: [true, false]) func ofTwoNewMacsTheFirstOneIsRight(crossing: Bool) async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let first = try await mac(f, "a", at: 1_800_000_000_000), second = try await mac(f, "b", at: 1_800_000_300_000)
    try first.write(#"{"model":"his"}"#); try second.write(#"{"model":"default"}"#)
    let one = try await first.record(), two = try await second.record()
    if crossing { _ = try await first.store.merge(two); _ = try await second.store.merge(one) }
    else { _ = try await second.store.merge(one); _ = try await first.store.merge(try await second.record()) }
    _ = try await first.store.merge(try await second.record()); _ = try await second.store.merge(try await first.record())
    #expect(try first.read()["model"].string == "his" && second.read()["model"].string == "his")
  }

  /// T5: what a Mac wrote while it still ran an older version: names and texts with the mark itself in them. The next look
  /// of this version puts this Mac's folder there, and the record that waited applies.
  @Test func aFileWithTheBareMarkIsRepairedAndTheWaitingRecordApplies() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys()); await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    func codex(_ home: String) -> String {
      "model = \"chosen\"\nnotify = [\"sh\", \"-c\", \"touch \(home)/seen; true\"]\n\n[projects.\"\(home)/work\"]\ntrust_level = \"trusted\"\n"
    }
    try f.write("a/home/.codex/config.toml", codex(a.context.home.path))
    try f.write("b/home/.codex/config.toml", codex("${TD_HOME}"))
    let record = try #require(try await a.store.capture().first { $0.recordId.hasSuffix("/config.toml") })
    _ = try await b.store.capture()
    func values(_ text: String?) throws -> [String: CloudValue] {
      try BackendArrivalAISettingsFields.parse(Data(try #require(text).utf8), format: .toml).values
    }
    let wanted = try values(codex(b.context.home.path))
    #expect(try values(f.text("b/home/.codex/config.toml")) == wanted)
    let outcome = try await b.store.merge(record)
    #expect(try await b.store.verify(record, outcome: outcome))
    #expect(try values(f.text("b/home/.codex/config.toml")) == wanted)
  }

  /// T6: a JSON file keeps its line breaks, its order and its indents when a wrong folder in it is repaired and when a
  /// setting of another Mac arrives.
  @Test func aJSONFileKeepsItsForm() async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let a = try await ReleasedAISettingsArrivalTests.side(f, "a", device: f.deviceA)
    let b = try await ReleasedAISettingsArrivalTests.side(f, "b", device: f.deviceB)
    await a.store.use(keys: ReleasedAISettingsArrivalTests.keys()); await b.store.use(keys: ReleasedAISettingsArrivalTests.keys())
    func text(_ home: String, model: String, end: String) -> String {
      "{\n    \"theme\": \"dark\",\n    \"note\": \"in \(home)/notes, seen\",\n    \"model\": \"\(model)\"\(end)\n}\n"
    }
    let home = b.context.home.path
    try f.write("b/home/.gemini/settings.json", text("${TD_HOME}", model: "mine", end: ""))
    _ = try await b.store.capture()
    #expect(f.text("b/home/.gemini/settings.json") == text(home, model: "mine", end: ""))
    try f.write("a/home/.gemini/settings.json", #"{"model":"arrived","list":[1,"two"]}"#)
    let record = try #require(try await a.store.capture().first { $0.recordId.hasSuffix("/settings.json") })
    #expect(try await b.store.merge(record) == .applied)
    #expect(try await b.store.verify(record, outcome: .applied))
    #expect(f.text("b/home/.gemini/settings.json")
      == text(home, model: "arrived", end: ",\n    \"list\": [\n        1,\n        \"two\"\n    ]"))
    #expect(try await b.store.merge(record) == .alreadyPresent, "nothing differs, nothing is written")
  }
  @Test func onlyWhatDiffersChangesInTheText() {
    let cases: [(before: String, wanted: String, after: String)] = [
    (#"{ "a" : 1 , "b" : 2 }"#, #"{"b":2}"#, #"{ "b" : 2 }"#),
    ("{\n\t\"a\": 1\n}", #"{"a":1,"b":{"x":1}}"#, "{\n\t\"a\": 1,\n\t\"b\": {\n\t\t\"x\": 1\n\t}\n}"),
    ("{\n  \"list\": [\n    {\"id\": 12345678901234567890, \"on\": true}\n  ]\n}\n", #"{"list":[{"id":12345678901234567890,"on":false}]}"#,
      "{\n  \"list\": [\n    {\"id\": 12345678901234567890, \"on\": false}\n  ]\n}\n"),
    (#"{"b": "\/x", "a": 1.0}"#, #"{"a":1,"b":"/x"}"#, #"{"b": "\/x", "a": 1.0}"#),
    ("not JSON", #"{"a":1}"#, #"{"a":1}"#),
    ]
    for row in cases {
      let text = String(decoding: BackendCloudJSONText.keeping(Data(row.before.utf8), now: Data(row.wanted.utf8)), as: UTF8.self)
      #expect(text == row.after)
    }
  }
}
