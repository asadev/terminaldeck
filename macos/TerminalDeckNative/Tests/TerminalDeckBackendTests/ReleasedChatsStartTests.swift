import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 15 Dec 2026 (MacBook; notes/review-20261212/final2/SYNC-WRITES.md, parts 9 and 10): the owner of Hoot's chats, job chats, drafts,
/// knowledge and the raw chat histories needs one Cloud read to start. The sync refused it while it was busy, the owner stayed
/// stopped, the whole setup ran again every ten minutes for it, and the log said nothing.
/// What a sync core holds registered, as far as this owner is concerned: a kind cannot be registered twice.
private actor RegisteredKinds: CloudOutboxPort {
  private(set) var now: Set<String> = [], ever: [String] = [], reads = 0
  private var owners: [String: any CloudDomainAdapter] = [:]
  private var fails = false
  func failReads(_ value: Bool) { fails = value }
  func register(adapter: any CloudDomainAdapter) async throws {
    let kinds = (adapter as? any CloudDomainDeclaring)?.declaredDomains ?? []
    guard now.isDisjoint(with: kinds) else { throw CloudFailure.idReused }
    now.formUnion(kinds); ever += kinds.sorted()
    for kind in kinds { owners[kind] = adapter }
  }
  func owner(_ domain: String) -> (any CloudDomainAdapter)? { owners[domain] }
  func withdraw(domains: Set<String>) async {
    now.subtract(domains)
    for kind in domains { owners[kind] = nil }
  }
  func firstRead(owner: String, domains: Set<String>) async throws {
    reads += 1
    guard domains == now else { throw CloudFailure.invalidRequest }
    if fails { throw CloudFailure.unavailable }
  }
  func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt { throw CloudFailure.unsupportedFormat }
  func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
  func flush() async throws -> [CloudReceipt] { [] }
  func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
  func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
  func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
  func pull() async throws -> [CloudImportReceipt] { throw CloudFailure.unavailable }
  func setPaused(_ paused: Bool) async throws {}
}

@Suite("Released chats: the owner starts by itself, the raw archive is off", .serialized)
struct ReleasedChatsStartTests {
  typealias U = CloudUpgradeFromShip0220Tests
  typealias Box = CloudLeanFixture.Box
  static let filesOnly: Set<String> = [CloudBrainFilesFormat.domain("I08"), CloudBrainFilesFormat.domain("I20")]
  static func owner(_ f: CloudBrainFilesFixture, _ outbox: any CloudOutboxPort, raw: Bool = false) throws -> BackendCloudReleasedChats {
    let data = f.url("a/data"), home = f.url("a/home")
    for folder in [data, home] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let roots = BackendCloudReleasedChatHomes.homes(profiles: [], home: home, dataRoot: data, environment: [:])
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    return try BackendCloudReleasedChats(outbox: outbox, content: content, deviceId: f.deviceA, subjectHash: U.subjectHash,
      dataRoot: data, hootRoot: data.appendingPathComponent("hoot"),
      directory: data.appendingPathComponent("cloud/" + U.subjectHash + "/released-chats"),
      ports: .init(homes: { roots }, projects: { [] }, resolveProject: { _, _ in nil }, mayUpload: { false },
        chatCut: { .init(relationships: []) }, isListed: { _, _ in true }), rawArchive: raw)
  }
  static func wait(_ done: () async -> Bool) async throws {
    for _ in 0..<500 { if await done() { return }; try await Task.sleep(nanoseconds: 10_000_000) }
  }

  @Test func anOlderMacHoldsInitialScreenshotSnapshotsAndChangeStreams() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    try f.write("a/data/hoot/screenshots/capture.png", data: Data([0, 0x89, 1]))
    let outbox = RegisteredKinds()
    let owner = try Self.owner(f, outbox)
    let started = Box(false)
    await owner.keepStarting(watch: false, started: { started.value = true })
    try await Self.wait { started.value }
    #expect(started.value)
    let adapter = try #require(await outbox.owner(CloudBrainFilesFormat.domain("I20")))
    #expect(try await adapter.sourceInventory().contains { !$0.complete })
    await #expect(throws: CloudFailure.gateClosed) {
      for try await _ in await adapter.snapshotPages(cut: .init(snapshotId: UUID().uuidString, at: CloudSyncBytes.now(), watermarks: [:])) {}
    }
    var changes = (await adapter.changes(after: nil)).makeAsyncIterator()
    #expect(try await changes.next() == nil)
    await owner.stop()
  }

  @Test func aRefusedFirstReadIsTriedAgainByItselfAndEachTryIsSaid() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = RegisteredKinds(); await outbox.failReads(true)
    let owner = try Self.owner(f, outbox)
    let waits = Box<[UInt64]>([]), started = Box(0), lines = Box<[String]>([])
    CloudSyncDiagnostics.shared.setSink { lines.value.append($0) }
    defer { CloudSyncDiagnostics.shared.setSink(nil) }
    await owner.keepStarting(watch: false, pause: { seconds in
      waits.value.append(seconds)
      // A try that did not start leaves no stopped owner behind.
      if await !outbox.now.isEmpty { lines.value.append("still registered") }
      if waits.value.count == 3 { await outbox.failReads(false) }
    }, started: { started.value += 1 })
    try await Self.wait { started.value > 0 }
    #expect(started.value == 1)
    #expect(waits.value == [30, 60, 120])
    #expect(lines.value.filter { $0.contains("chats and drafts: not started (unavailable)") }.count == 3)
    #expect(lines.value.filter { $0.contains("chats and drafts: started (try 4)") }.count == 1)
    #expect(!lines.value.contains("still registered"))
    let reads = await outbox.reads
    #expect(reads == 4)
    // It runs: the next setup asks again and nothing is started twice.
    await owner.keepStarting(watch: false, started: { started.value += 1 })
    try await Task.sleep(nanoseconds: 50_000_000)
    let after = await outbox.reads
    #expect(started.value == 1 && after == 4)
    await owner.stop()
    let left = await outbox.now
    #expect(left.isEmpty, "a stopped owner is not left registered")
  }

  @Test func aStopEndsTheTriesAndALaterStartWorks() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = RegisteredKinds(); await outbox.failReads(true)
    let owner = try Self.owner(f, outbox)
    let waiting = Box(false), started = Box(0)
    await owner.keepStarting(watch: false, pause: { _ in waiting.value = true; try await Task.sleep(nanoseconds: 60_000_000_000) },
      started: { started.value += 1 })
    try await Self.wait { waiting.value }
    #expect(waiting.value)
    await owner.stop()
    await outbox.failReads(false)
    try await Task.sleep(nanoseconds: 50_000_000)
    let reads = await outbox.reads
    #expect(reads == 1 && started.value == 0, "nothing is tried after a stop")
    await owner.keepStarting(watch: false, started: { started.value += 1 })
    try await Self.wait { started.value > 0 }
    #expect(started.value == 1)
    await owner.stop()
  }

  /// 5.2 GB on the MacBook, with no limit and before newer notes: none of it is registered while the switch is off. Hoot's chats,
  /// job chats, drafts and knowledge are: no kind of his own data is kept out (15 Nov).
  @Test func withTheSwitchOffOnlyTheRawArchiveIsLeftOut() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = RegisteredKinds(), owner = try Self.owner(f, outbox)
    try await owner.start(watch: false)
    let here = await outbox.now, ever = await outbox.ever
    #expect(here == Self.filesOnly)
    #expect(BackendCloudReleasedChats.rawDomains.isDisjoint(with: ever), "nothing of the raw archive is registered at any moment")
    #expect(Self.filesOnly.union(BackendCloudReleasedChats.rawDomains) == BackendCloudReleasedChats.domains)
    await owner.stop()
  }

  @Test func onThenOffInOneRunLeavesNoStoppedOwnerRegistered() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let outbox = RegisteredKinds(), owner = try Self.owner(f, outbox, raw: true), started = Box(0)
    await owner.keepStarting(watch: false, started: { started.value += 1 })
    try await Self.wait { started.value == 1 }
    let on = await outbox.now
    #expect(on == BackendCloudReleasedChats.domains)
    await owner.setRawArchive(false)
    let between = await outbox.now
    #expect(between.isEmpty, "all of it is taken off first")
    await owner.keepStarting(watch: false, started: { started.value += 1 })
    try await Self.wait { started.value == 2 }
    let off = await outbox.now
    #expect(off == Self.filesOnly)
    // And on again: the same kinds can be registered once more.
    await owner.setRawArchive(true)
    await owner.keepStarting(watch: false, started: { started.value += 1 })
    try await Self.wait { started.value == 3 }
    let again = await outbox.now
    #expect(again == BackendCloudReleasedChats.domains)
    await owner.stop()
  }

  @Test func theRawArchiveIsOffUntilTheSwitchIsTurnedOn() throws {
    let name = "td-released-chats-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(!BackendCloudReleasedChats.isOn(defaults))
    defaults.set(true, forKey: BackendCloudReleasedChats.switchKey)
    #expect(BackendCloudReleasedChats.isOn(defaults))
  }

  /// The list is read every 30 s. A history with nothing new was written out and read back in full each time.
  @Test func aHistoryWithNothingNewIsNotMadeAgain() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    func line(_ text: String) -> Data { Data((#"{"type":"user","sessionId":"kept","cwd":"/Users/A/project","message":""# + text + "\"}\n").utf8) }
    let held = Box(line("one"))
    let send: BackendCloudChatsUploader.Send = { _, path, _ in
      let query = URLComponents(string: "https://cloud.test" + path)?.queryItems ?? []
      let from = Int(query.first { $0.name == "from" }?.value ?? "") ?? 0, all = held.value
      if from >= all.count {
        return (200, try NativeRPCValue.object([.init("gen", .number(1)), .init("length", .number(Double(all.count))), .init("done", .bool(true))]).encodedJSON())
      }
      let bytes = Data(all[from...])
      return (200, try NativeRPCValue.object([.init("gen", .number(1)), .init("from", .number(Double(from))), .init("rawLen", .number(Double(bytes.count))),
        .init("sha256", .string(BackendCloudChats.hex(bytes))), .init("gz", .string(try #require(BackendCloudChats.gzip(bytes)).base64EncodedString()))]).encodedJSON())
    }
    let gate = BackendReleasedChatGate(); gate.open()
    let history = try BackendCloudReleasedChatHistory(directory: f.url("b/history"), gate: gate)
    var row = BackendCloudSessionsRead.Row(ref: "old", name: "Kept", lastUsedAt: 1, project: nil, ai: "claude", kind: "terminal", machineName: "A", machineOn: false)
    row.cwd = "/Users/A/project"; row.conversationId = "kept"; row.startedAt = 0
    await history.listed([row], send: send)
    let made = try #require(try FileManager.default.subpathsOfDirectory(atPath: f.url("b/history").path).first { $0.hasSuffix("kept.jsonl") })
    #expect(try Data(contentsOf: f.url("b/history/" + made)) == held.value)
    // Making it again starts by clearing this work file: it is still there when nothing was made.
    let work = "b/history/listed/" + BackendCloudChats.hex(Data("old".utf8)) + "/projected"
    try f.write(work, "left alone")
    await history.listed([row], send: send)
    #expect(try Data(contentsOf: f.url(work)) == Data("left alone".utf8))
    held.value = held.value + line("two")
    await history.listed([row], send: send)
    #expect(try Data(contentsOf: f.url("b/history/" + made)) == held.value)
    #expect(!FileManager.default.fileExists(atPath: f.url(work).path))
    gate.close()
  }
}
